unit ProcessUtils;

interface

type
  TProcessResult = record
    Output: string;
    ExitCode: Cardinal;
    Success: Boolean;
    ErrorMsg: string;
    TimedOut: Boolean;   // RunProcessStreaming only: killed because TimeoutSeconds elapsed
    Cancelled: Boolean;  // RunProcessStreaming only: killed because HostIdle asked to stop
  end;

  // Called once per line of output, on the thread that called RunProcessStreaming.
  TProcessLineProc = reference to procedure(const Line: string);

  // Called (on the calling thread) each time a streamed process has printed nothing for the
  // requested number of seconds, so a long silent step can still show it is alive.
  TProcessHeartbeatProc = reference to procedure(ElapsedSeconds, SilentSeconds: Cardinal);

  // Host hook, called roughly every 25 ms while a streamed process runs (whether or not it is
  // printing). A GUI host uses it to pump its message queue so the window stays responsive during
  // a long build; return True to cancel the process. Left nil in headless hosts.
  THostIdleFunc = reference to function: Boolean;

var
  HostIdle: THostIdleFunc;

// Runs the command to completion and returns all of its output at once. Blocks the caller.
function RunProcess(const CommandLine: string): TProcessResult;

// Runs the command and delivers output line by line as it is produced (stdout and stderr merged).
//  * The command runs on a worker thread; OnLine and HostIdle always run on the calling thread.
//  * stdin is redirected from NUL, so a tool that prompts fails instead of waiting forever.
//  * The process and every child it starts are placed in a Job Object. If TimeoutSeconds elapses
//    (0 = no limit) or HostIdle returns True, the WHOLE tree is terminated, not just cmd.exe, so
//    no orphaned msbuild/devenv is left holding file locks. If the host itself dies the job is
//    closed and the tree is killed too.
//  * If HeartbeatSeconds > 0 and OnHeartbeat is set, OnHeartbeat is called every HeartbeatSeconds
//    for as long as the process stays silent (it is not called while output is flowing).
function RunProcessStreaming(const CommandLine: string; const OnLine: TProcessLineProc;
  TimeoutSeconds: Cardinal = 0; HeartbeatSeconds: Cardinal = 0;
  const OnHeartbeat: TProcessHeartbeatProc = nil): TProcessResult;

function GetVSInstallPath: TProcessResult;

implementation

uses
  System.SysUtils, System.Classes, System.SyncObjs, Winapi.Windows, JclSysUtils, JclSynch;

const
  IDLE_POLL_MS = 25;
  ABORT_EXIT   = 1223;  // ERROR_CANCELLED, the same code JCL reports for an aborted process

// JCL decodes child output with the ANSI code page. Tools such as git write UTF-8, which then
// arrives as mojibake (an e-acute shows as two characters). Re-encode to the original bytes (lossless for a single-byte
// ANSI code page) and, if those bytes are valid UTF-8, decode them as UTF-8 instead. Pure ASCII
// is returned unchanged; text that is not valid UTF-8 (genuine ANSI output) is left as decoded.
function RecoverUtf8(const S: string): string;
var
  i, wideLen: Integer;
  bytes: TBytes;
  hasHigh: Boolean;
begin
  Result := S;
  hasHigh := False;
  for i := 1 to Length(S) do
    if Ord(S[i]) > $7F then
    begin
      hasHigh := True;
      Break;
    end;
  if not hasHigh then
    Exit;
  bytes := TEncoding.ANSI.GetBytes(S);
  if Length(bytes) = 0 then
    Exit;
  wideLen := MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, PAnsiChar(@bytes[0]), Length(bytes), nil, 0);
  if wideLen <= 0 then
    Exit;  // not UTF-8: keep the ANSI reading
  SetLength(Result, wideLen);
  MultiByteToWideChar(CP_UTF8, 0, PAnsiChar(@bytes[0]), Length(bytes), PChar(Result), wideLen);
end;

function RunProcess(const CommandLine: string): TProcessResult;
begin
  Result.Output := '';
  Result.ErrorMsg := '';
  Result.TimedOut := False;
  Result.Cancelled := False;
  Result.ExitCode := Execute('cmd.exe /S /c "' + CommandLine + '"', Result.Output);
  Result.Success := (Result.ExitCode = 0);
  Result.Output := Trim(RecoverUtf8(Result.Output));
  if not Result.Success then
    Result.ErrorMsg := 'Process exited with code ' + IntToStr(Result.ExitCode);
end;

type
  // Owns one child process on a worker thread. JCL's wait loop blocks (INFINITE), so it cannot
  // share a thread with a UI that must keep repainting.
  TStreamRunner = class(TThread)
  private
    FCommandLine: string;
    FLock: TCriticalSection;
    FPending: TStringList;   // lines produced but not yet taken by the consumer
    FAbortEvent: TJclEvent;
    FJob: THandle;
    FAborted: Boolean;
    FExitCode: Cardinal;
    FFailure: string;
    procedure HandleOutputLine(const Line: string);
    procedure HandleBeforeResume(const ProcessInfo: TProcessInformation);
    procedure ReleaseJob;
  protected
    procedure Execute; override;
  public
    constructor Create(const ACommandLine: string);
    destructor Destroy; override;
    procedure TakeLines(Dest: TStrings);
    procedure RequestAbort;
    property ExitCode: Cardinal read FExitCode;
    property Failure: string read FFailure;
  end;

constructor TStreamRunner.Create(const ACommandLine: string);
begin
  FCommandLine := ACommandLine;
  FLock := TCriticalSection.Create;
  FPending := TStringList.Create;
  // Manual-reset: JCL resets this event once the process has started, so RequestAbort keeps
  // signalling it until the thread finishes rather than relying on a single SetEvent.
  FAbortEvent := TJclEvent.Create(nil, True, False, '');
  FExitCode := $FFFFFFFF;
  inherited Create(False);
  FreeOnTerminate := False;
end;

destructor TStreamRunner.Destroy;
begin
  ReleaseJob;
  FAbortEvent.Free;
  FPending.Free;
  FLock.Free;
  inherited;
end;

procedure TStreamRunner.HandleOutputLine(const Line: string);
begin
  FLock.Enter;
  try
    FPending.Add(RecoverUtf8(Line));  // per line is safe: a UTF-8 sequence never spans a line feed
  finally
    FLock.Leave;
  end;
end;

procedure TStreamRunner.TakeLines(Dest: TStrings);
begin
  FLock.Enter;
  try
    Dest.AddStrings(FPending);
    FPending.Clear;
  finally
    FLock.Leave;
  end;
end;

// Runs while the new process is still suspended, so nothing it starts can escape the job.
procedure TStreamRunner.HandleBeforeResume(const ProcessInfo: TProcessInformation);
var
  Job: THandle;
  Limits: TJobObjectExtendedLimitInformation;
  KillNow: Boolean;
begin
  Job := CreateJobObject(nil, nil);
  if Job = 0 then
    Exit;  // no tree-kill available; the process still runs and cmd.exe can still be terminated
  FillChar(Limits, SizeOf(Limits), 0);
  Limits.BasicLimitInformation.LimitFlags := JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
  if not (SetInformationJobObject(Job, JobObjectExtendedLimitInformation, @Limits, SizeOf(Limits)) and
          AssignProcessToJobObject(Job, ProcessInfo.hProcess)) then
  begin
    CloseHandle(Job);
    Exit;
  end;
  FLock.Enter;
  try
    FJob := Job;
    KillNow := FAborted;  // abort was requested before the job existed
  finally
    FLock.Leave;
  end;
  if KillNow then
    TerminateJobObject(Job, ABORT_EXIT);
end;

procedure TStreamRunner.RequestAbort;
begin
  FLock.Enter;
  try
    FAborted := True;
    if FJob <> 0 then
      TerminateJobObject(FJob, ABORT_EXIT);
  finally
    FLock.Leave;
  end;
  FAbortEvent.SetEvent;
end;

procedure TStreamRunner.ReleaseJob;
var
  Limits: TJobObjectExtendedLimitInformation;
begin
  FLock.Enter;
  try
    if FJob = 0 then
      Exit;
    if not FAborted then
    begin
      // Normal completion: do not kill background processes the command deliberately left running
      // (e.g. a shared build server). KILL_ON_JOB_CLOSE only has to cover a crash of this host.
      FillChar(Limits, SizeOf(Limits), 0);
      SetInformationJobObject(FJob, JobObjectExtendedLimitInformation, @Limits, SizeOf(Limits));
    end;
    CloseHandle(FJob);
    FJob := 0;
  finally
    FLock.Leave;
  end;
end;

procedure TStreamRunner.Execute;
var
  Options: TJclExecuteCmdProcessOptions;
begin
  try
    Options := TJclExecuteCmdProcessOptions.Create(FCommandLine);
    try
      Options.AutoConvertOem := False;   // same decoding as the buffered RunProcess
      Options.MergeError := True;        // stderr interleaved with stdout, and no unread stderr pipe
      Options.OutputLineCallback := HandleOutputLine;
      Options.AbortEvent := FAbortEvent;
      Options.BeforeResume := HandleBeforeResume;
      if not ExecuteCmdProcess(Options) then
        FFailure := 'Could not start the process: ' + SysErrorMessage(GetLastError);
      FExitCode := Options.ExitCode;
    finally
      Options.Free;
    end;
  except
    on E: Exception do
    begin
      FFailure := E.Message;
      FExitCode := $FFFFFFFF;
    end;
  end;
  ReleaseJob;
end;

// A tool that prompts (nuget, devenv, "Terminate batch job (Y/N)?") must fail, not wait forever.
// JCL hands the child GetStdHandle(STD_INPUT_HANDLE), i.e. whatever stdin this host happens to
// have (a console or pipe when launched from a terminal). Point it at NUL for the
// duration of the run. Rewriting the command line instead ("... <nul") is not safe: a suffix
// leaks its space into "echo text" or turns "/m:4<nul" into a handle redirect, and a prefix is
// illegal before for/if/( in cmd.
function SwapStdinForNul(out Saved: THandle; out Nul: THandle): Boolean;
var
  Security: TSecurityAttributes;
begin
  Security.nLength := SizeOf(Security);
  Security.lpSecurityDescriptor := nil;
  Security.bInheritHandle := True;
  Nul := CreateFile('NUL', GENERIC_READ, FILE_SHARE_READ or FILE_SHARE_WRITE, @Security,
    OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0);
  Result := Nul <> INVALID_HANDLE_VALUE;
  if Result then
  begin
    Saved := GetStdHandle(STD_INPUT_HANDLE);
    SetStdHandle(STD_INPUT_HANDLE, Nul);
  end;
end;

function RunProcessStreaming(const CommandLine: string; const OnLine: TProcessLineProc;
  TimeoutSeconds: Cardinal; HeartbeatSeconds: Cardinal;
  const OnHeartbeat: TProcessHeartbeatProc): TProcessResult;
var
  Runner: TStreamRunner;
  Batch: TStringList;
  Full: TStringBuilder;
  Started, LastOutput, LastBeat, Tick, QuietSince: UInt64;
  SavedStdin, NulStdin: THandle;
  StdinSwapped: Boolean;

  procedure Deliver;
  var
    i: Integer;
  begin
    Runner.TakeLines(Batch);
    if Batch.Count > 0 then
      LastOutput := GetTickCount64;
    for i := 0 to Batch.Count - 1 do
    begin
      if Full.Length > 0 then
        Full.Append(sLineBreak);
      Full.Append(Batch[i]);
      if Assigned(OnLine) then
        OnLine(Batch[i]);
    end;
    Batch.Clear;
  end;

begin
  Result := Default(TProcessResult);
  Batch := TStringList.Create;
  Full := TStringBuilder.Create;
  SavedStdin := 0;
  NulStdin := INVALID_HANDLE_VALUE;
  StdinSwapped := SwapStdinForNul(SavedStdin, NulStdin);
  Runner := TStreamRunner.Create('cmd.exe /S /c "' + CommandLine + '"');
  try
    Started := GetTickCount64;
    LastOutput := Started;
    LastBeat := Started;
    try
      while WaitForSingleObject(Runner.Handle, IDLE_POLL_MS) = WAIT_TIMEOUT do
      begin
        Deliver;
        if not (Result.TimedOut or Result.Cancelled) then
        begin
          if (TimeoutSeconds > 0) and (GetTickCount64 - Started >= UInt64(TimeoutSeconds) * 1000) then
            Result.TimedOut := True
          else if Assigned(HostIdle) and HostIdle() then
            Result.Cancelled := True
          else if (HeartbeatSeconds > 0) and Assigned(OnHeartbeat) then
          begin
            Tick := GetTickCount64;
            if LastOutput > LastBeat then QuietSince := LastOutput else QuietSince := LastBeat;
            if Tick - QuietSince >= UInt64(HeartbeatSeconds) * 1000 then
            begin
              LastBeat := Tick;
              OnHeartbeat(Cardinal((Tick - Started) div 1000), Cardinal((Tick - LastOutput) div 1000));
            end;
          end;
        end;
        if Result.TimedOut or Result.Cancelled then
          Runner.RequestAbort;  // repeated every poll until the thread ends (see FAbortEvent)
      end;
      Deliver;  // anything that arrived between the last poll and the exit
    except
      // OnLine or HostIdle raised: never leave the child running behind an exception.
      Runner.RequestAbort;
      Runner.WaitFor;
      raise;
    end;

    Result.Output := Trim(Full.ToString);
    Result.ExitCode := Runner.ExitCode;
    Result.Success := (Result.ExitCode = 0) and (Runner.Failure = '') and
                      not (Result.TimedOut or Result.Cancelled);
    if Result.TimedOut then
      Result.ErrorMsg := Format('Timed out after %d seconds; the process and its children were terminated',
        [TimeoutSeconds])
    else if Result.Cancelled then
      Result.ErrorMsg := 'Cancelled by the host; the process and its children were terminated'
    else if Runner.Failure <> '' then
      Result.ErrorMsg := Runner.Failure
    else if Result.ExitCode <> 0 then
      Result.ErrorMsg := 'Process exited with code ' + IntToStr(Result.ExitCode);
  finally
    Runner.WaitFor;
    Runner.Free;
    if StdinSwapped then
    begin
      SetStdHandle(STD_INPUT_HANDLE, SavedStdin);
      CloseHandle(NulStdin);
    end;
    Full.Free;
    Batch.Free;
  end;
end;

function GetVSInstallPath: TProcessResult;
var
  ProgramFiles, VsWhere: string;
begin
  ProgramFiles := GetEnvironmentVariable('ProgramFiles(x86)');
  if ProgramFiles = '' then
    ProgramFiles := GetEnvironmentVariable('ProgramFiles');

  VsWhere := ProgramFiles + '\Microsoft Visual Studio\Installer\vswhere.exe';

  if not FileExists(VsWhere) then
  begin
    Result := Default(TProcessResult);
    Result.ErrorMsg := 'vswhere.exe not found at: ' + VsWhere;
    Exit;
  end;

  Result := RunProcess('"' + VsWhere + '" -latest -property installationPath');
end;

end.
