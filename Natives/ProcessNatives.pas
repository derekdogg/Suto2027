unit ProcessNatives;

interface

procedure RegisterProcessNatives;

implementation

uses
  System.SysUtils, System.Classes, Suto, ProcessUtils, NativeRegistry;

// exec(commandLine) -> output string, or nil on failure
function execNative(argCount: integer; args: pValue): TValue;
var
  cmd: string;
  r: TProcessResult;
begin
  if argCount <> 1 then
  begin
    RuntimeError('exec() takes exactly 1 argument (command line string).');
    Exit(CreateNilValue);
  end;
  if not isString(args[0]) then
  begin
    RuntimeError('exec() argument must be a string.');
    Exit(CreateNilValue);
  end;
  cmd := AsWideString(args[0]);
  r := RunProcess(cmd);
  if not r.Success then
  begin
    RuntimeError('exec() failed: ' + r.ErrorMsg);
    Exit(CreateNilValue);
  end;
  Result := CreateStringValueW(r.Output);
end;

// execResult(commandLine) -> dict { "output": string, "exitCode": number, "success": bool }
// Non-zero exit is NOT a runtime error — caller decides what to do
function execResultNative(argCount: integer; args: pValue): TValue;
var
  cmd: string;
  r: TProcessResult;
  dict: pObjDictionary;
  dictVal: TValue;
  keyStr, valStr: pObjString;
begin
  if argCount <> 1 then
  begin
    RuntimeError('execResult() takes exactly 1 argument (command line string).');
    Exit(CreateNilValue);
  end;
  if not isString(args[0]) then
  begin
    RuntimeError('execResult() argument must be a string.');
    Exit(CreateNilValue);
  end;
  cmd := AsWideString(args[0]);
  r := RunProcess(cmd);

  dict := newDictionary(VM.MemTracker);
  dictVal := CreateObject(pObj(dict));
  pushStack(VM.Stack, dictVal);

  // "output"
  keyStr := CreateString('output', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  valStr := CreateString(WideToUtf8(r.Output), VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(valStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateObject(pObj(valStr)), VM.MemTracker);
  Dec(VM.Stack.StackTop);
  Dec(VM.Stack.StackTop);

  // "exitCode"
  keyStr := CreateString('exitCode', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(r.ExitCode), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  // "success"
  keyStr := CreateString('success', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateBoolean(r.Success), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  Dec(VM.Stack.StackTop); // pop dict guard
  Result := dictVal;
end;

// vsInstallPath() -> string path or nil
function vsInstallPathNative(argCount: integer; args: pValue): TValue;
var
  r: TProcessResult;
begin
  if argCount <> 0 then
  begin
    RuntimeError('vsInstallPath() takes no arguments.');
    Exit(CreateNilValue);
  end;
  r := GetVSInstallPath;
  if not r.Success then
  begin
    RuntimeError('vsInstallPath(): ' + r.ErrorMsg);
    Exit(CreateNilValue);
  end;
  Result := CreateStringValueW(r.Output);
end;

const
  // A long step can be silent for minutes (e.g. the website precompile). After this much silence
  // a "still running" status line is printed so it is obvious the script has not hung.
  HEARTBEAT_SECONDS = 30;

function FormatDuration(Seconds: Cardinal): string;
begin
  if Seconds >= 3600 then
    Result := Format('%dh %.2dm %.2ds', [Seconds div 3600, (Seconds mod 3600) div 60, Seconds mod 60])
  else if Seconds >= 60 then
    Result := Format('%dm %.2ds', [Seconds div 60, Seconds mod 60])
  else
    Result := Format('%ds', [Seconds]);
end;

// Shared by execLive / execLiveTimeout. Runs the command, passing each line of output to OnPrint
// as the process produces it (stdout and stderr merged), then mirrors the whole output into
// PrintBuilder exactly as print does. Returns the exit code.
//
// If the process is killed (timeout, or the host asked to cancel) the whole process tree is
// terminated, a "[execLive] ..." line says why, and the exit code is 1223 (ERROR_CANCELLED).
function RunLive(const cmd: string; timeoutSeconds: Cardinal): TValue;
var
  r: TProcessResult;
  streamed: TStringBuilder;
  emit: TProcessLineProc;
  heartbeat: TProcessHeartbeatProc;
begin
  streamed := TStringBuilder.Create;
  try
    emit :=
      procedure(const Line: string)
      begin
        if Line = '' then
          Exit;  // blank lines were never forwarded to OnPrint
        if streamed.Length > 0 then
          streamed.Append(sLineBreak);
        streamed.Append(Line);
        if Assigned(VM.OnPrint) then
          VM.OnPrint(Line);
      end;
    // Status only: shown live but not recorded in PrintBuilder, so captured output stays the process's own.
    heartbeat :=
      procedure(ElapsedSeconds, SilentSeconds: Cardinal)
      var
        limit: string;
      begin
        if not Assigned(VM.OnPrint) then
          Exit;
        if timeoutSeconds > 0 then
          limit := ' (limit ' + FormatDuration(timeoutSeconds) + ')'
        else
          limit := '';
        VM.OnPrint(Format('[execLive] still running - %s elapsed, no output for %s%s',
          [FormatDuration(ElapsedSeconds), FormatDuration(SilentSeconds), limit]));
      end;
    r := RunProcessStreaming(cmd, emit, timeoutSeconds, HEARTBEAT_SECONDS, heartbeat);
    if r.TimedOut or r.Cancelled then
      emit('[execLive] ' + r.ErrorMsg);
    if streamed.Length > 0 then
    begin
      if VM.PrintBuilder.Length > 0 then
        VM.PrintBuilder.Append(sLineBreak);
      VM.PrintBuilder.Append(streamed.ToString);
    end;
    Result := CreateNumber(r.ExitCode);
  finally
    streamed.Free;
  end;
end;

// execLive(commandLine) -> exitCode as number
// Streams process output through OnPrint as it is produced, with no time limit.
function execLiveNative(argCount: integer; args: pValue): TValue;
begin
  if argCount <> 1 then
  begin
    RuntimeError('execLive() takes exactly 1 argument (command line string).');
    Exit(CreateNilValue);
  end;
  if not isString(args[0]) then
  begin
    RuntimeError('execLive() argument must be a string.');
    Exit(CreateNilValue);
  end;
  Result := RunLive(AsWideString(args[0]), 0);
end;

// execLiveTimeout(commandLine, seconds) -> exitCode as number
// Like execLive, but the process and every child it started are terminated if it is still
// running after `seconds` (a whole number > 0). A killed run returns 1223 (ERROR_CANCELLED).
function execLiveTimeoutNative(argCount: integer; args: pValue): TValue;
var
  seconds: Double;
begin
  if argCount <> 2 then
  begin
    RuntimeError('execLiveTimeout() takes exactly 2 arguments (command line string, timeout in seconds).');
    Exit(CreateNilValue);
  end;
  if not isString(args[0]) then
  begin
    RuntimeError('execLiveTimeout() first argument must be a string.');
    Exit(CreateNilValue);
  end;
  if not isNumber(args[1]) then
  begin
    RuntimeError('execLiveTimeout() second argument must be a number of seconds.');
    Exit(CreateNilValue);
  end;
  seconds := GetNumber(args[1]);
  if (seconds < 1) or (seconds > 86400) or (Frac(seconds) <> 0) then
  begin
    RuntimeError('execLiveTimeout() seconds must be a whole number from 1 to 86400.');
    Exit(CreateNilValue);
  end;
  Result := RunLive(AsWideString(args[0]), Cardinal(Trunc(seconds)));
end;

procedure RegisterProcessNatives;
begin
  defineNative('exec', execNative, 1);
  defineNative('execResult', execResultNative, 1);
  defineNative('execLive', execLiveNative, 1);
  defineNative('execLiveTimeout', execLiveTimeoutNative, 2);
  defineNative('vsInstallPath', vsInstallPathNative, 0);
end;

initialization
  RegisterNativeModule(RegisterProcessNatives);

end.
