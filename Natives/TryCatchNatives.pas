unit TryCatchNatives;

interface

procedure RegisterTryCatchNatives;

implementation

uses
  System.SysUtils, Suto, NativeRegistry;

// ---- Script-level error recovery ----
//
// tryCatch(body, handler) — runs body(); on success yields its return value,
// on a runtime error rewinds the VM to the call point and yields
// handler(err) instead. pcall(body) is the result-dictionary flavour of the
// same machinery.
//
// Not catchable by design: ELoxHalt (halt() must never be interceptable) and
// ELoxRuntimeError (VM-internal aborts, e.g. a full value stack — the frame
// state is not safe to resume on). Running out of call frames is not one of
// these: the call reports an ordinary runtime error before pushing a frame
// (FrameRoomOrError), so it is caught here like any other. Both unwind straight through these
// natives because there is no try/except here; CallNativeChecked re-raises
// them past the dispatch loop.

// Parses a trailing ' [line N]' tag (appended by runtimeErrorAtIp) out of a
// runtime error message. Errors that never got tagged yield line = -1.
function SplitLineTag(var msg: string): Integer;
var
  i, num: Integer;
begin
  Result := -1;
  if (msg = '') or (msg[Length(msg)] <> ']') then
    Exit;
  for i := Length(msg) - 1 downto 1 do
    if Copy(msg, i, 7) = ' [line ' then
    begin
      if TryStrToInt(Copy(msg, i + 7, Length(msg) - (i + 7)), num) then
      begin
        Result := num;
        msg := Copy(msg, 1, i - 1);
      end;
      Exit;
    end;
end;

// Adds dict[key] := val for an AnsiString key. The key allocation can
// trigger a collection, so callers must keep `val` GC-reachable (on the
// stack) if it is a fresh object.
procedure DictSetAnsiKey(dict: pObjDictionary; const key: AnsiString; const val: TValue);
var
  keyStr: pObjString;
begin
  keyStr := CreateString(key, VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), val, VM.MemTracker);
  Dec(VM.Stack.StackTop);
end;

// Builds the error payload dictionary:
//   message : error text, with any ' [line N]' tag stripped
//   line    : the stripped tag's N, or -1 for untagged errors
//   function: '' (reserved — populated when error-handling-review Phase 2 lands)
// The dict is left pushed on the value stack as a GC guard; the CALLER pops it.
function BuildErrorDict(const rawMsg: string): TValue;
var
  msg: string;
  lineNum: Integer;
  dict: pObjDictionary;
  valStr: pObjString;
begin
  msg := rawMsg;
  lineNum := SplitLineTag(msg);

  dict := newDictionary(VM.MemTracker);
  Result := CreateObject(pObj(dict));
  pushStack(VM.Stack, Result); // guard — stays pushed for the caller

  valStr := CreateString(AnsiString(msg), VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(valStr)));
  DictSetAnsiKey(dict, 'message', CreateObject(pObj(valStr)));
  Dec(VM.Stack.StackTop);

  DictSetAnsiKey(dict, 'line', CreateNumber(lineNum));

  valStr := CreateString('', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(valStr)));
  DictSetAnsiKey(dict, 'function', CreateObject(pObj(valStr)));
  Dec(VM.Stack.StackTop);
end;

// Validates a protected-call closure argument; flags a runtime error and
// returns false on the first problem so tryCatch/pcall fail cleanly BEFORE
// the body runs.
function CheckClosureArg(const v: TValue; expectedArity: Integer;
  const what: string): Boolean;
begin
  Result := False;
  if not isClosure(v) then
  begin
    RuntimeError(what + ' must be a function.');
    Exit;
  end;
  if pObjClosure(GetObject(v))^.func^.arity <> expectedArity then
  begin
    if expectedArity = 0 then
      RuntimeError(what + ' must take no arguments.')
    else
      RuntimeError(what + ' must take exactly 1 argument (err).');
    Exit;
  end;
  Result := True;
end;

// tryCatch(body, handler) — one protected call. Body's return value on
// success; handler(errDict)'s return value on error. Handler errors
// propagate as a normal fatal runtime error (or an enclosing tryCatch's
// problem) — no retry, no swallowing.
function tryCatchNative(argCount: integer; args: pValue): TValue;
var
  point: TVMRestorePoint;
  outcome: TInterpretResult;
  body, handler, ret, errDict: TValue;
  errMsg: string;
begin
  Result := CreateNilValue;
  // Copy the closure values out of the arg slots NOW: `args` points into the
  // value stack, and any stack growth during the body run reallocs it —
  // reading args[1] after the run would dereference the freed buffer. The
  // copies stay GC-rooted through the original arg slots, which sit below
  // the restore point.
  body := args[0];
  handler := args[1];
  if not CheckClosureArg(body, 0, 'tryCatch() body') then Exit;
  if not CheckClosureArg(handler, 1, 'tryCatch() handler') then Exit;

  point := CaptureVMRestorePoint;
  outcome := InvokeCallback(body, [], ret);
  if outcome.code = INTERPRET_OK then
    Exit(ret);

  // A host exception (AV, host stack overflow, ...) escaped the dispatch
  // loop: the VM state is suspect and must not be resumed on. Leave the
  // error flagged and let it stay fatal (plan decision 2).
  if VM.HostFaulted then
    Exit;

  // -- error path: rewind to the call point, then run the handler --
  errMsg := VM.RuntimeErrorStr;
  RestoreVMToPoint(point);            // also clears the pending-error flag
  errDict := BuildErrorDict(errMsg);  // leaves the dict GC-guarded on the stack

  outcome := InvokeCallback(handler, [errDict], ret);
  if outcome.code = INTERPRET_OK then
  begin
    Dec(VM.Stack.StackTop);           // pop the dict guard
    Exit(ret);
  end;

  // Handler itself failed: restore the VM shape again (the guard slot goes
  // with the cut) but re-flag the handler's error so it keeps propagating.
  errMsg := VM.RuntimeErrorStr;
  RestoreVMToPoint(point);
  RuntimeError(errMsg);
end;

// pcall(body) — protected call returning a result dictionary:
//   success: { "ok": true,  "value": <body's return value> }
//   error:   { "ok": false, "error": <same payload dict as tryCatch> }
function pcallNative(argCount: integer; args: pValue): TValue;
var
  point: TVMRestorePoint;
  outcome: TInterpretResult;
  body, ret, errDict: TValue;
  errMsg: string;
  dict: pObjDictionary;
begin
  Result := CreateNilValue;
  // Same arg-slot copy as tryCatch: `args` can dangle after a stack realloc.
  body := args[0];
  if not CheckClosureArg(body, 0, 'pcall() body') then Exit;

  point := CaptureVMRestorePoint;
  outcome := InvokeCallback(body, [], ret);

  if outcome.code = INTERPRET_OK then
  begin
    pushStack(VM.Stack, ret); // root the return value across the dict allocation
    dict := newDictionary(VM.MemTracker);
    Result := CreateObject(pObj(dict));
    pushStack(VM.Stack, Result);
    DictSetAnsiKey(dict, 'ok', CreateBoolean(True));
    DictSetAnsiKey(dict, 'value', ret);
    Dec(VM.Stack.StackTop, 2); // dict guard + ret guard
    Exit;
  end;

  // Host exceptions stay fatal — same rule as tryCatch.
  if VM.HostFaulted then
    Exit;

  errMsg := VM.RuntimeErrorStr;
  RestoreVMToPoint(point);
  errDict := BuildErrorDict(errMsg); // leaves errDict guarded on the stack
  dict := newDictionary(VM.MemTracker);
  Result := CreateObject(pObj(dict));
  pushStack(VM.Stack, Result);
  DictSetAnsiKey(dict, 'ok', CreateBoolean(False));
  DictSetAnsiKey(dict, 'error', errDict);
  Dec(VM.Stack.StackTop, 2); // dict guard + errDict guard
end;

// error(message) — raises a runtime error with exactly this message, which
// tryCatch/pcall catch like any other (the line is added as usual). A
// non-string message is written the way str() writes it. Unlike abort(),
// which halts the run and can't be caught.
function errorNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNilValue;
  if isString(args[0]) then
    RuntimeError(AsWideString(args[0]))
  else
    RuntimeError(ValueToStr(args[0]));
end;

procedure RegisterTryCatchNatives;
begin
  defineNative('error', errorNative, 1);
  defineNative('tryCatch', tryCatchNative, 2);
  defineNative('pcall', pcallNative, 1);
end;

initialization
  RegisterNativeModule(RegisterTryCatchNatives);

end.
