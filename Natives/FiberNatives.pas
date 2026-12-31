unit FiberNatives;

// ============================================================
// Fiber natives -- Wren-style cooperative coroutines.
//
//   newFiber(fn)          -> fiber   (fn takes 0 or 1 parameters)
//   fiberResume(f)        -> value   (starts / continues f; returns what
//   fiberResume(f, v)                 f yields or returns; v is delivered
//                                     as f's parameter on first resume, or
//                                     as the result of f's fiberYield())
//   fiberYield()          -> value   (suspends the current fiber; returns
//   fiberYield(v)                     the value passed to the next resume)
//   fiberStatus(f)        -> string  ("new"|"suspended"|"running"|
//                                     "blocked"|"done")
//   fiberIsDone(f)        -> bool
//
// The natives themselves never switch contexts -- RunLoop caches the
// execution registers in locals, so a switch performed here would leave
// the dispatch loop running on stale state. Instead they validate, then
// park the request in VM.PendingFiberOp/PendingFiber/PendingTransfer;
// OP_CALL's native arm consumes it immediately after the call returns
// (see PerformPendingFiberSwitch in Suto.pas).
//
// Error semantics (deliberate MVP choice, matching the rest of the VM):
// a runtime error inside a fiber aborts the whole script, exactly like an
// error anywhere else. There is no protected-resume variant yet; if that
// is ever wanted, Wren's Fiber.try is the model.
// ============================================================

interface

procedure RegisterFiberNatives;

implementation

uses
  System.SysUtils, Suto, NativeRegistry;

// newFiber(fn) -> fiber
// The function's arity is checked here, once, so every resume can install
// the entry frame without re-validating.
function newFiberNative(argCount: integer; args: pValue): TValue;
var
  c : pObjClosure;
begin
  if not isClosure(args[0]) then
  begin
    RuntimeError('newFiber() argument must be a function.');
    Exit(CreateNilValue);
  end;
  c := pObjClosure(GetObject(args[0]));
  if c^.func^.arity > 1 then
  begin
    RuntimeError('newFiber() function must take 0 or 1 parameters.');
    Exit(CreateNilValue);
  end;
  // GC-safe: the closure is rooted as a stack arg while newFiber allocates,
  // and nothing allocates after the fiber object is created.
  Result := CreateObject(pObj(newFiber(c, VM.MemTracker)));
end;

// fiberResume(f [, v]) -> value yielded/returned by f
function fiberResumeNative(argCount: integer; args: pValue): TValue;
var
  f : pObjFiber;
begin
  Result := CreateNilValue;  // placeholder; overwritten when control returns
  if (argCount < 1) or (argCount > 2) then
  begin
    RuntimeError('fiberResume() takes 1 or 2 arguments (fiber, optional value).');
    Exit;
  end;
  if not isFiber(args[0]) then
  begin
    RuntimeError('fiberResume() first argument must be a fiber.');
    Exit;
  end;
  f := pObjFiber(GetObject(args[0]));
  case f^.Status of
    fsRunning:
    begin
      RuntimeError('Cannot resume the currently running fiber.');
      Exit;
    end;
    fsBlocked:
    begin
      RuntimeError('Cannot resume a fiber that is waiting on another fiber.');
      Exit;
    end;
    fsDone:
    begin
      RuntimeError('Cannot resume a finished fiber.');
      Exit;
    end;
  end;
  VM.PendingFiberOp := pfResume;
  VM.PendingFiber := f;
  if argCount = 2 then
    VM.PendingTransfer := args[1]
  else
    VM.PendingTransfer := CreateNilValue;
end;

// fiberYield([v]) -> value passed to the next fiberResume of this fiber
function fiberYieldNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNilValue;  // placeholder; overwritten on the next resume
  if argCount > 1 then
  begin
    RuntimeError('fiberYield() takes at most 1 argument.');
    Exit;
  end;
  // Root fiber has no caller -- there's no one to yield to.
  if VM.CurrentFiber^.Caller = nil then
  begin
    RuntimeError('Cannot yield from the main script.');
    Exit;
  end;
  // A fiber may only yield inside the same Run() invocation that resumed
  // it. Yielding from inside a nested Run (a native that re-entered the VM
  // via InvokeCallback -- event handlers, widget callbacks) would suspend
  // Lox frames interleaved with live Delphi native frames, which cannot be
  // parked in the fiber object.
  if VM.CurrentFiber^.RunDepthAtResume <> VM.RunDepth then
  begin
    RuntimeError('Cannot yield across a native call boundary.');
    Exit;
  end;
  VM.PendingFiberOp := pfYield;
  if argCount = 1 then
    VM.PendingTransfer := args[0]
  else
    VM.PendingTransfer := CreateNilValue;
end;

// fiberStatus(f) -> "new" | "suspended" | "running" | "blocked" | "done"
function fiberStatusNative(argCount: integer; args: pValue): TValue;
begin
  if not isFiber(args[0]) then
  begin
    RuntimeError('fiberStatus() argument must be a fiber.');
    Exit(CreateNilValue);
  end;
  case pObjFiber(GetObject(args[0]))^.Status of
    fsNew:       Result := CreateStringValue('new');
    fsSuspended: Result := CreateStringValue('suspended');
    fsRunning:   Result := CreateStringValue('running');
    fsBlocked:   Result := CreateStringValue('blocked');
  else
    Result := CreateStringValue('done');
  end;
end;

// fiberIsDone(f) -> bool. Loop-scheduler convenience:
//   while (!fiberIsDone(f)) fiberResume(f);
function fiberIsDoneNative(argCount: integer; args: pValue): TValue;
begin
  if not isFiber(args[0]) then
  begin
    RuntimeError('fiberIsDone() argument must be a fiber.');
    Exit(CreateNilValue);
  end;
  Result := CreateBoolean(pObjFiber(GetObject(args[0]))^.Status = fsDone);
end;

procedure RegisterFiberNatives;
begin
  defineNative('newFiber',    newFiberNative,    1);
  defineNative('fiberResume', fiberResumeNative, -1);  // 1..2, checked inline
  defineNative('fiberYield',  fiberYieldNative,  -1);  // 0..1, checked inline
  defineNative('fiberStatus', fiberStatusNative, 1);
  defineNative('fiberIsDone', fiberIsDoneNative, 1);
end;

initialization
  RegisterNativeModule(RegisterFiberNatives);

end.
