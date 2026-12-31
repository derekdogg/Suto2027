unit IoNatives;

// ============================================================
// Operations that run off the script's thread, and the handles scripts use
// to collect their results.
//
//   ioPoll(handle)            -> nil while the operation is running, then
//                                its result. A handle gives its result once;
//                                after that it is gone.
//   ioWait(handles, ms)       -> true once at least one of handles (an
//                                array, or one handle) is finished, false if
//                                ms (0..10000) passed first. Checks about
//                                every millisecond, and never waits past
//                                the earliest operation deadline.
//   ioCancel(handle)          -> nil. Stops the operation and forgets the
//                                handle; its result is thrown away.
//   ioPending()               -> number of handles not yet collected
//
// Natives that start work (httpStart in HttpNatives) create a TIoOp and
// call AddIoOp. The worker thread never touches VM objects: it fills in the
// op's own Delphi fields, and Finish builds the Lox result on the VM thread
// when ioPoll collects it.
//
// A failed operation does not raise: Finish returns a result the script can
// test (for HTTP, a response with "ok": false and an "error" message). A
// task that waits through lib/scheduler.lox can't use pcall around the
// wait, because a fiber can't yield inside a native call, so errors have to
// come back as values.
// ============================================================

interface

uses
  System.SysUtils, System.Types, System.Generics.Collections, Suto;

type
  TIoOp = class
  public
    // True once Finish may be called: the work is done, failed, or past its
    // deadline.
    function Ready: Boolean; virtual; abstract;
    // Milliseconds until the op's own deadline (0 if past), or -1 for none.
    function MsUntilDeadline: Int64; virtual;
    // VM thread, called once, when Ready: the result as a Lox value.
    function Finish: TValue; virtual; abstract;
    // Stop the work; the result will never be collected.
    procedure Cancel; virtual; abstract;
    // True once no worker thread uses this object, so it can be freed.
    function CanFree: Boolean; virtual; abstract;
  end;

// Takes ownership of op and returns its handle (a number).
function AddIoOp(op: TIoOp): TValue;

// A failure result: ["ok": false, "status": 0, "error": message].
function IoErrorResult(const msg: string): TValue;

// dict[key] := val, keeping val rooted while the key string is allocated.
procedure IoDictSet(dict: pObjDictionary; const key: AnsiString; const val: TValue);

implementation

uses
  System.Classes, NativeRegistry;

const
  MAX_WAIT_MS = 10000;

var
  Ops: TDictionary<Integer, TIoOp>;
  // Ops that were finished or cancelled while a worker still held them:
  // freed by Sweep once their worker lets go.
  Graveyard: TList<TIoOp>;
  NextId: Integer = 1;

function TIoOp.MsUntilDeadline: Int64;
begin
  Result := -1;
end;

procedure Retire(op: TIoOp);
begin
  if op.CanFree then
    op.Free
  else
    Graveyard.Add(op);
end;

procedure Sweep;
var
  i: Integer;
begin
  for i := Graveyard.Count - 1 downto 0 do
    if Graveyard[i].CanFree then
    begin
      Graveyard[i].Free;
      Graveyard.Delete(i);
    end;
end;

function AddIoOp(op: TIoOp): TValue;
var
  id: Integer;
begin
  id := NextId;
  Inc(NextId);
  Ops.Add(id, op);
  Result := CreateNumber(id);
end;

procedure IoDictSet(dict: pObjDictionary; const key: AnsiString; const val: TValue);
var
  k: TValue;
begin
  pushStack(VM.Stack, val);
  k := CreateStringValue(key);
  pushStack(VM.Stack, k);
  DictSet(dict, k, val, VM.MemTracker);
  Dec(VM.Stack.StackTop, 2);
end;

function IoErrorResult(const msg: string): TValue;
var
  d: pObjDictionary;
begin
  d := newDictionary(VM.MemTracker);
  Result := CreateObject(pObj(d));
  pushStack(VM.Stack, Result);
  IoDictSet(d, 'ok', CreateBoolean(False));
  IoDictSet(d, 'status', CreateNumber(0));
  IoDictSet(d, 'error', CreateStringValueW(msg));
  Dec(VM.Stack.StackTop);
end;

// The op behind a handle value; nil (with a runtime error) if there is none.
function LookupOp(const handle: TValue; const fn: string; out id: Integer): TIoOp;
begin
  Result := nil;
  if not isNumber(handle) then
  begin
    RuntimeError(fn + '() handle must be a number, as httpStart() returns.');
    Exit;
  end;
  id := AsInteger(handle);
  if not Ops.TryGetValue(id, Result) then
    RuntimeError(fn + '(): no operation with handle ' + IntToStr(id) +
      ' (already collected or cancelled?).');
end;

// ioPoll(handle) -> nil | result
function ioPollNative(argCount: integer; args: pValue): TValue;
var
  op: TIoOp;
  id: Integer;
begin
  Result := CreateNilValue;
  Sweep;
  op := LookupOp(args[0], 'ioPoll', id);
  if op = nil then Exit;
  if not op.Ready then Exit;
  Ops.Remove(id);
  try
    Result := op.Finish;
  finally
    Retire(op);
  end;
end;

// ioWait(handles, ms) -> true if one is done, false on timeout
function ioWaitNative(argCount: integer; args: pValue): TValue;
var
  ids: array of TValue;
  arr: pObjArray;
  i, id, waitMs: Integer;
  op: TIoOp;
  ms: Int64;
  deadline: UInt64;
  anyReady: Boolean;
begin
  Result := CreateNilValue;
  Sweep;
  if isArray(args[0]) then
  begin
    arr := pObjArray(GetObject(args[0]));
    SetLength(ids, arr^.Count);
    for i := 0 to arr^.Count - 1 do
      ids[i] := arr^.Elements[i];
  end
  else
  begin
    SetLength(ids, 1);
    ids[0] := args[0];
  end;
  if not isNumber(args[1]) or (GetNumber(args[1]) < 0) or (GetNumber(args[1]) > MAX_WAIT_MS) then
  begin
    RuntimeError('ioWait() timeout must be 0 to ' + IntToStr(MAX_WAIT_MS) + ' milliseconds.');
    Exit;
  end;
  waitMs := Round(GetNumber(args[1]));

  anyReady := False;
  for i := 0 to High(ids) do
  begin
    op := LookupOp(ids[i], 'ioWait', id);
    if op = nil then Exit;
    if op.Ready then
      anyReady := True
    else
    begin
      ms := op.MsUntilDeadline;
      if (ms >= 0) and (ms < waitMs) then
        waitMs := Integer(ms);
    end;
  end;
  if anyReady or (Length(ids) = 0) then
    Exit(CreateBoolean(anyReady));

  // Check every millisecond or so until one is ready or the time is up.
  // (TMultiWaitEvent.WaitForAny over the requests' AsyncWaitEvents would
  // avoid the polling, but repeated timed-out waits on several of them
  // crash inside the RTL, so it is not used.)
  deadline := TThread.GetTickCount64 + UInt64(waitMs);
  repeat
    for i := 0 to High(ids) do
      if Ops.TryGetValue(AsInteger(ids[i]), op) and op.Ready then
        Exit(CreateBoolean(True));
    if TThread.GetTickCount64 >= deadline then
      Break;
    Sleep(1);
  until False;
  Result := CreateBoolean(False);
end;

// ioCancel(handle) -> nil
function ioCancelNative(argCount: integer; args: pValue): TValue;
var
  op: TIoOp;
  id: Integer;
begin
  Result := CreateNilValue;
  op := LookupOp(args[0], 'ioCancel', id);
  if op = nil then Exit;
  Ops.Remove(id);
  op.Cancel;
  Retire(op);
end;

// ioPending() -> number
function ioPendingNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(Ops.Count);
end;

// End of a script run: cancel what is left. Ops whose worker never lets go
// are leaked rather than freed under it.
procedure ShutdownIo;
var
  op: TIoOp;
  deadline: UInt64;
begin
  for op in Ops.Values do
  begin
    op.Cancel;
    Graveyard.Add(op);
  end;
  Ops.Clear;
  deadline := TThread.GetTickCount64 + 2000;
  while (Graveyard.Count > 0) and (TThread.GetTickCount64 < deadline) do
  begin
    Sweep;
    if Graveyard.Count > 0 then
      Sleep(1);
  end;
  Graveyard.Clear;
  NextId := 1;
end;

procedure RegisterIoNatives;
begin
  defineNative('ioPoll',    ioPollNative,    1);
  defineNative('ioWait',    ioWaitNative,    2);
  defineNative('ioCancel',  ioCancelNative,  1);
  defineNative('ioPending', ioPendingNative, 0);
end;

initialization
  Ops := TDictionary<Integer, TIoOp>.Create;
  Graveyard := TList<TIoOp>.Create;
  RegisterNativeModule(RegisterIoNatives);
  RegisterNativeShutdown(ShutdownIo);

finalization
  Ops.Free;
  Graveyard.Free;

end.
