unit SystemNatives;

// ============================================================
// System Natives — core built-in functions available to every Lox script.
//
// Registered functions:
//
//   clock() -> number
//     Returns elapsed seconds since VM startup. Monotonic, high-resolution.
//     Typical use: delta-time calculation in game loops.
//       var t0 = clock();
//       // ... work ...
//       var elapsed = clock() - t0;
//
//   sleepMs(ms) -> nil
//     Blocks the thread for ms milliseconds (0..10000). Console scripts only:
//     in a window it also stops repainting.
//
//   collectGarbage() -> nil
//     Forces an immediate GC cycle. Useful for benchmarking or testing
//     GC behaviour. Not normally needed in production scripts.
//
//   assert(condition, [message]) -> nil
//     Halts with a runtime error if condition is falsey.
//     Optional message string is included in the error.
//
//   bytesAllocated() -> number
//     Current VM heap usage in bytes (tracked allocations only, which
//     include the pixels of images and fonts).
//
//   processMemoryBytes() -> number
//     Current process working set in bytes (same "RAM used" number Task
//     Manager shows for the Suto exe). Includes Delphi runtime,
//     canvas back-buffer, VM heap, GDI resources -- everything. Use
//     bytesAllocated() instead if you only care about the VM's tracked heap.
//
//   objectsAllocated() -> number
//     Count of live heap objects (walks the object linked list).
//
//   vmStackDepth() -> number
//     Current value stack depth (number of slots in use).
//
//   vmStackCapacity() -> number
//     Total allocated stack slots (not bytes).
//
//   vmCallDepth() -> number
//     Current call frame depth (how deep the call stack is).
//
//   vmOpenUpvalues() -> number
//     Count of currently open (not yet closed) upvalues.
//
//   vmFramesMax() -> number
//     Maximum call frame depth before stack overflow.
//
//   vmStackMax() -> number
//     Maximum value stack slots (compile-time constant).
//
//   gcNextThreshold() -> number
//     Script memory, in bytes, at which the next GC cycle will trigger. Images
//     and fonts, which bytesAllocated() includes, have a threshold of their own.
//
//   gcCollectionCount() -> number
//     Total number of GC cycles that have run this session.
//
//   internTableStats() -> dictionary
//     Returns { "liveStrings": n, "slots": n, "tombstones": n }
//     describing the string interning table's state.
//
//   env(name) -> string | nil
//     Reads an environment variable.
//     Returns nil if the variable does not exist.
//     Returns "" (empty string) if the variable exists but is empty.
//
//   loadEnv([path]) -> nil
//     Loads a .env file (KEY=VALUE lines) into the process environment.
//     Existing variables are overwritten.
//     Defaults to ".env" next to the executable if no path given.
//
//   abort(message, [exitCode]) -> never
//     Immediately halts the VM with ELoxHalt. Default exit code is 1.
//
//   getCwd() -> string
//     Returns the current working directory.
//
//   chdir(path) -> true
//     Changes the working directory. Runtime error if path doesn't exist.
//
//   setClipboard(text) -> bool
//     Puts text on the Windows clipboard. False if the clipboard is busy.
//
//   getClipboard() -> string
//     The clipboard's text, or "" if it holds none.
// ============================================================

interface

procedure RegisterSystemNatives;

implementation

uses
  System.SysUtils, System.Math, Classes, Windows, PsAPI, Vcl.Clipbrd, Suto, NativeRegistry;

var
  // QueryPerformanceCounter state — initialized once at startup.
  // QPCFrequency is the counter frequency in counts-per-second.
  // QPCStart is captured once so clock() returns elapsed time relative
  // to initialization rather than large absolute counter values
  // (avoids float64 precision loss).
  QPCFrequency: Int64;
  QPCStart: Int64;

// clock() -> number
// Returns elapsed seconds since VM startup using a high-resolution
// monotonic timer (QueryPerformanceCounter).
function clockNative(argCount: integer; args: pValue): TValue;
var
  now: Int64;
begin
  QueryPerformanceCounter(now);
  Result := CreateNumber((now - QPCStart) / QPCFrequency);
end;

// sleepMs(ms) -> nil
// Blocks the script's thread for ms milliseconds (0..10000; 0 just gives up
// the time slice). For console scripts that wait on a timer, such as
// lib/scheduler.lox's run(). In a game window it also stops the
// window repainting, so games should not call it.
function sleepMsNative(argCount: integer; args: pValue): TValue;
var
  ms : Double;
begin
  Result := CreateNilValue;
  if not isNumber(args[0]) then
  begin
    RuntimeError('sleepMs() argument must be a number.');
    Exit;
  end;
  ms := GetNumber(args[0]);
  if IsNan(ms) or (ms < 0) or (ms > 10000) then
  begin
    RuntimeError('sleepMs() takes 0 to 10000 milliseconds.');
    Exit;
  end;
  Sleep(Round(ms));
end;

function collectGarbageNative(argCount: integer; args: pValue): TValue;
begin
  CollectGarbage;
  Result := CreateNilValue;
end;

function assertNative(argCount: integer; args: pValue): TValue;
begin
  if (argCount < 1) or (argCount > 2) then
  begin
    RuntimeError('assert() takes 1 or 2 arguments.');
    Result := CreateNilValue;
    Exit;
  end;
  if IsFalsey(args[0]) then
  begin
    if (argCount = 2) and IsString(args[1]) then
      RuntimeError('Assertion failed: ' + AsWideString(args[1]))
    else
      RuntimeError('Assertion failed.');
    Result := CreateNilValue;
    Exit;
  end;
  Result := CreateNilValue;
end;

function bytesAllocatedNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(VM.MemTracker.BytesAllocated + VM.MemTracker.NativeBytes);
end;

// Returns 0 if the psapi call fails rather than raising -- a meter script
// polling every frame shouldn't die because one sample missed.
function processMemoryBytesNative(argCount: integer; args: pValue): TValue;
var
  pmc: PROCESS_MEMORY_COUNTERS;
begin
  FillChar(pmc, SizeOf(pmc), 0);
  pmc.cb := SizeOf(pmc);
  if GetProcessMemoryInfo(GetCurrentProcess, @pmc, SizeOf(pmc)) then
    Result := CreateNumber(pmc.WorkingSetSize)
  else
    Result := CreateNumber(0);
end;

function objectsAllocatedNative(argCount: integer; args: pValue): TValue;
var
  obj: pObj;
  count: integer;
begin
  count := 0;
  obj := VM.MemTracker.CreatedObjects;
  while obj <> nil do
  begin
    count := count + 1;
    obj := obj.Next;
  end;
  Result := CreateNumber(count);
end;

function vmStackDepthNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber( (NativeUInt(VM.Stack.StackTop) - NativeUInt(VM.Stack.Values)) div SizeOf(TValue) );
end;

function vmStackCapacityNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(VM.Stack.CapacityEnd - VM.Stack.Values);
end;

function vmCallDepthNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(VM.FrameCount);
end;

function vmOpenUpvaluesNative(argCount: integer; args: pValue): TValue;
var
  upval: pObjUpvalue;
  count: integer;
begin
  count := 0;
  upval := VM.OpenUpvalues;
  while upval <> nil do
  begin
    count := count + 1;
    upval := upval^.next;
  end;
  Result := CreateNumber(count);
end;

function vmFramesMaxNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(FRAMES_HARD_MAX);
end;

function vmStackMaxNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(STACK_MAX);
end;

function gcNextThresholdNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(VM.MemTracker.NextGC);
end;

function gcCollectionCountNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(VM.MemTracker.GCCollections);
end;

function internTableStatsNative(argCount: integer; args: pValue): TValue;
var
  dict: pObjDictionary;
  liveCount, capacity, tombstones, i: integer;
  keyStr: pObjString;
  dictVal: TValue;
begin
  capacity := VM.Strings.CurrentCapacity;
  // Count live entries and tombstones separately
  liveCount := 0;
  tombstones := 0;
  if (VM.Strings.Entries <> nil) and (capacity > 0) then
    for i := 0 to capacity - 1 do
      if VM.Strings.Entries[i].key <> nil then
        Inc(liveCount)
      else if not isNill(VM.Strings.Entries[i].value) then
        Inc(tombstones);
  // Create dictionary and push onto stack to protect from GC during allocations
  dict := newDictionary(VM.MemTracker);
  dictVal := CreateObject(pObj(dict));
  pushStack(VM.Stack, dictVal);
  // Root each key string before DictSet ? DictGrow can trigger GC
  keyStr := CreateString('liveStrings', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(liveCount), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  keyStr := CreateString('slots', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(capacity), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  keyStr := CreateString('tombstones', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(tombstones), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  // Pop the dict protection slot ? caller will push result onto stack
  Dec(VM.Stack.StackTop);
  Result := dictVal;
end;

function envNative(argCount: integer; args: pValue): TValue;
var
  nameW: string;
  len: DWORD;
  buf: string;
begin
  if argCount <> 1 then
  begin
    RuntimeError('env() takes exactly 1 argument.');
    Exit(CreateNilValue);
  end;
  if not isString(args[0]) then
  begin
    RuntimeError('env() argument must be a string.');
    Exit(CreateNilValue);
  end;
  nameW := AsWideString(args[0]);
  // Use Win32 API directly to distinguish missing vs empty.
  // GetEnvironmentVariableW returns 0 + ERROR_ENVVAR_NOT_FOUND if missing,
  // or 0 with no error if the variable exists but is empty.
  len := Windows.GetEnvironmentVariable(PChar(nameW), nil, 0);
  if len = 0 then
  begin
    if GetLastError = ERROR_ENVVAR_NOT_FOUND then
      Exit(CreateNilValue);
    // Variable exists but is empty string
    Result := CreateStringValue('');
  end
  else
  begin
    SetLength(buf, len - 1);
    Windows.GetEnvironmentVariable(PChar(nameW), PChar(buf), len);
    Result := CreateStringValueW(buf);
  end;
end;

function loadEnvNative(argCount: integer; args: pValue): TValue;
var
  filePath : string;
  envText : AnsiString;
  lines : TStringList;
  i, eqPos : integer;
  line, key, value : string;
begin
  if argCount > 1 then
  begin
    RuntimeError('loadEnv() takes 0 or 1 arguments.');
    Exit(CreateNilValue);
  end;

  if argCount = 1 then
  begin
    if not ArgPath(args[0], 'loadEnv', filePath) then Exit(CreateNilValue);
  end
  else
    filePath := ExtractFilePath(ParamStr(0)) + '.env';

  if not FileExists(filePath) then
  begin
    RuntimeError('loadEnv() file not found: ' + filePath);
    Exit(CreateNilValue);
  end;

  lines := TStringList.Create;
  try
    envText := ReadTextFileUtf8(filePath);
    lines.Text := Utf8BytesToWide(PAnsiChar(envText), Length(envText));
    for i := 0 to lines.Count - 1 do
    begin
      line := Trim(lines[i]);
      if (line = '') or (line[1] = '#') then
        Continue;
      eqPos := Pos('=', line);
      if eqPos = 0 then
        Continue;
      key := Trim(Copy(line, 1, eqPos - 1));
      value := Trim(Copy(line, eqPos + 1, MaxInt));
      // Strip surrounding quotes if present
      if (Length(value) >= 2) and
         ((value[1] = '"') or (value[1] = '''')) and
         (value[Length(value)] = value[1]) then
        value := Copy(value, 2, Length(value) - 2);
      SetEnvironmentVariable(PChar(key), PChar(value));
    end;
  finally
    lines.Free;
  end;
  Result := CreateNilValue;
end;

// abort(message) or abort(message, exitCode)
// Immediately halts the VM. Default exit code is 1.
function abortNative(argCount: integer; args: pValue): TValue;
var
  msg: string;
  code: Integer;
begin
  if (argCount < 1) or (argCount > 2) then
  begin
    RuntimeError('abort() takes 1 or 2 arguments (message, [exitCode]).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isString(args[0]) then
  begin
    RuntimeError('abort() first argument must be a string.');
    Result := CreateNilValue;
    Exit;
  end;
  msg := AsWideString(args[0]);
  code := 1;
  if (argCount = 2) and not ArgWhole(args[1], 'abort() exit code', code) then
    Exit(CreateNilValue);
  raise ELoxHalt.Create(msg, code);
end;

// getCwd() -> current working directory as string
function getCwdNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateStringValueW(GetCurrentDir);
end;

// chdir(path) -> true on success, runtime error on failure
function chdirNative(argCount: integer; args: pValue): TValue;
var
  path: string;
begin
  if argCount <> 1 then
  begin
    RuntimeError('chdir() takes exactly 1 argument (path).');
    Result := CreateNilValue;
    Exit;
  end;
  if not ArgPath(args[0], 'chdir', path) then Exit(CreateNilValue);
  if not DirectoryExists(path) then
  begin
    RuntimeError('chdir(): directory does not exist: ' + path);
    Result := CreateNilValue;
    Exit;
  end;
  // The folder can exist without being open to this user.
  if not SetCurrentDir(path) then
  begin
    RuntimeError('chdir(): could not change to ' + path + ': ' + SysErrorMessage(GetLastError));
    Exit(CreateNilValue);
  end;
  Result := CreateBoolean(True);
end;

function setClipboardNative(argCount: integer; args: pValue): TValue;
begin
  if not isString(args[0]) then
  begin
    RuntimeError('setClipboard() argument must be a string.');
    Exit(CreateNilValue);
  end;
  try
    Clipboard.AsText := AsWideString(args[0]);
    Result := CreateBoolean(True);
  except
    // Another program has the clipboard open.
    Result := CreateBoolean(False);
  end;
end;

function getClipboardNative(argCount: integer; args: pValue): TValue;
var
  s: string;
begin
  s := '';
  try
    if Clipboard.HasFormat(CF_UNICODETEXT) or Clipboard.HasFormat(CF_TEXT) then
      s := Clipboard.AsText;
  except
    s := '';
  end;
  Result := CreateStringValueW(s);
end;

procedure RegisterSystemNatives;
begin
  defineNative('clock', clockNative, 0);
  defineNative('sleepMs', sleepMsNative, 1);
  defineNative('setClipboard', setClipboardNative, 1);
  defineNative('getClipboard', getClipboardNative, 0);
  defineNative('collectGarbage', collectGarbageNative, 0);
  defineNative('assert', assertNative);           // 1-2 args, self-validates
  defineNative('bytesAllocated', bytesAllocatedNative, 0);
  defineNative('processMemoryBytes', processMemoryBytesNative, 0);
  defineNative('objectsAllocated', objectsAllocatedNative, 0);
  defineNative('vmStackDepth', vmStackDepthNative, 0);
  defineNative('vmStackCapacity', vmStackCapacityNative, 0);
  defineNative('vmCallDepth', vmCallDepthNative, 0);
  defineNative('vmOpenUpvalues', vmOpenUpvaluesNative, 0);
  defineNative('vmFramesMax', vmFramesMaxNative, 0);
  defineNative('vmStackMax', vmStackMaxNative, 0);
  defineNative('gcNextThreshold', gcNextThresholdNative, 0);
  defineNative('gcCollectionCount', gcCollectionCountNative, 0);
  defineNative('internTableStats', internTableStatsNative, 0);
  defineNative('env', envNative, 1);
  defineNative('loadEnv', loadEnvNative, -1);
  defineNative('abort', abortNative, -1);       // 1-2 args, self-validates
  defineNative('getCwd', getCwdNative, 0);
  defineNative('chdir', chdirNative, 1);
end;

initialization
  QueryPerformanceFrequency(QPCFrequency);
  QueryPerformanceCounter(QPCStart);
  RegisterNativeModule(RegisterSystemNatives);

end.
