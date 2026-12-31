program SutoRunner;

// Game runner: runs one .lox script in the game window.
//
//   SutoRunner.exe [script.lox] [--exit] [--stdio]
//
//   script.lox  the script to run; without it a file dialog asks for one
//   --exit      close as soon as the script ends (by default the window stays
//               open on the last frame until you close it)
//   --stdio     report errors on stderr, in SutoCli's
//               "file(line): error: message" form, instead of a message box
//
// print output always goes to stdout (when there is one), as UTF-8.
// Exit code: 0 success, 65 compile error, 70 runtime error, the script's own
// code after abort()/halt, 64 bad usage. Closing the window while the script
// runs stops it (exit code 70).
//
// Linked: every native (canvas, sound, widgets, events, the au* audio engine,
// files, SQL, HTTP, processes).
//
// Build: runner\build.ps1 (writes Win64\Release\SutoRunner.exe).

uses
  Winapi.Windows,
  System.SysUtils,
  System.IOUtils,
  System.Classes,
  Vcl.Forms,
  Vcl.Dialogs,
  Vcl.Controls,
  Suto in '..\Core\Suto.pas',
  NativeObjects in '..\Natives\NativeObjects.pas',
  fmGame in '..\Game\fmGame.pas' {frmGame},
  LoxCanvas in '..\Graphics\LoxCanvas.pas',
  LoxEventEngine in '..\Game\LoxEventEngine.pas',
  NativeRegistry in '..\Natives\NativeRegistry.pas',
  ArrayNatives in '..\Natives\ArrayNatives.pas',
  ConversionNatives in '..\Natives\ConversionNatives.pas',
  DictNatives in '..\Natives\DictNatives.pas',
  IntrospectionNatives in '..\Natives\IntrospectionNatives.pas',
  MathNatives in '..\Natives\MathNatives.pas',
  DateTimeNatives in '..\Natives\DateTimeNatives.pas',
  SqlNatives in '..\Natives\SqlNatives.pas',
  ProgressNatives in '..\Natives\ProgressNatives.pas',
  StringNatives in '..\Natives\StringNatives.pas',
  FileNatives in '..\Natives\FileNatives.pas',
  SystemNatives in '..\Natives\SystemNatives.pas',
  CallbackNatives in '..\Natives\CallbackNatives.pas',
  TryCatchNatives in '..\Natives\TryCatchNatives.pas',
  IoNatives in '..\Natives\IoNatives.pas',
  HttpNatives in '..\Natives\HttpNatives.pas',
  HttpTestServerNatives in '..\Natives\HttpTestServerNatives.pas',
  EventNatives in '..\Natives\EventNatives.pas',
  ImportNatives in '..\Natives\ImportNatives.pas',
  SoundConstructorNatives in '..\Natives\SoundConstructorNatives.pas',
  FiberNatives in '..\Natives\FiberNatives.pas',
  WidgetNatives in '..\Natives\WidgetNatives.pas',
  AudioDsp in '..\Audio\AudioDsp.pas',
  AudioMusic in '..\Audio\AudioMusic.pas',
  AudioEffects in '..\Audio\AudioEffects.pas',
  AudioEngine in '..\Audio\AudioEngine.pas',
  AudioCapture in '..\Audio\AudioCapture.pas',
  AudioWasapi in '..\Audio\AudioWasapi.pas',
  AudioNatives in '..\Audio\AudioNatives.pas',
  ProcessNatives in '..\Natives\ProcessNatives.pas',
  ProcessUtils in '..\Natives\ProcessUtils.pas',
  HashNatives in '..\Natives\HashNatives.pas',
  SutoDiagnostics in '..\cli\SutoDiagnostics.pas';

{$R *.res}

type
  TRunner = class
  public
    ScriptPath: string;
    Stdio: Boolean;
    ExitAfterRun: Boolean;
    procedure Print(const Text: string);   // TLoxPrintEvent
    procedure ReportError(const Text: string);
    procedure Run;
  end;

procedure TRunner.Print(const Text: string);
begin
  WriteUtf8Line(GetStdHandle(STD_OUTPUT_HANDLE), Text);
end;

procedure TRunner.ReportError(const Text: string);
var
  line: string;
begin
  if Stdio then
    for line in FormatErrorLines(ScriptPath, Text) do
      WriteUtf8Line(GetStdHandle(STD_ERROR_HANDLE), line)
  else
    MessageDlg(ExtractFileName(ScriptPath) + sLineBreak + sLineBreak + Text, mtError, [mbOK], 0);
end;

procedure TRunner.Run;
var
  IR: TInterpretResult;
  closedByUser: Boolean;
begin
  frmGame.Caption := 'Suto - ' + ExtractFileName(ScriptPath);
  // require() resolves modules against the script's folder first.
  SetScriptBaseDir(ExtractFilePath(ScriptPath));
  try
    IR := frmGame.RunScript(ReadTextFileUtf8(ScriptPath));
  except
    on E: Exception do
    begin
      IR := Default(TInterpretResult);
      IR.code := INTERPRET_RUNTIME_ERROR;
      IR.ErrorStr := 'host exception ' + E.ClassName + ': ' + E.Message;
    end;
  end;
  closedByUser := frmGame.FAbortScript;

  case IR.code of
    INTERPRET_OK:
      System.ExitCode := 0;
    INTERPRET_COMPILE_ERROR:
      begin
        System.ExitCode := EXIT_COMPILE;
        ReportError(IR.ErrorStr);
      end;
    INTERPRET_RUNTIME_ERROR:
      begin
        System.ExitCode := EXIT_RUNTIME;
        // Closing the window is how you stop a game: not worth a message box.
        if Stdio or not closedByUser then
          ReportError(IR.ErrorStr);
      end;
    INTERPRET_HALTED:
      begin
        System.ExitCode := IR.ExitCode;
        if (IR.ErrorStr <> '') and Stdio then
          WriteUtf8Line(GetStdHandle(STD_ERROR_HANDLE),
            'halted (exit code ' + IntToStr(IR.ExitCode) + '): ' + IR.ErrorStr);
      end;
  end;

  if ExitAfterRun or closedByUser or not frmGame.Visible then
    Application.Terminate
  else
    frmGame.Caption := frmGame.Caption + ' (finished)';
end;

function AskForScript: string;
var
  dlg: TOpenDialog;
begin
  Result := '';
  dlg := TOpenDialog.Create(nil);
  try
    dlg.Title := 'Run a Suto script';
    dlg.Filter := 'Suto scripts (*.lox)|*.lox|All files (*.*)|*.*';
    dlg.Options := dlg.Options + [ofFileMustExist];
    if dlg.Execute then
      Result := dlg.FileName;
  finally
    dlg.Free;
  end;
end;

var
  Runner: TRunner;
  Arg: string;
  i: Integer;
begin
  Application.Initialize;
  Application.MainFormOnTaskbar := True;
  Application.Title := 'Suto';

  Runner := TRunner.Create;
  try
    for i := 1 to ParamCount do
    begin
      Arg := ParamStr(i);
      if SameText(Arg, '--exit') then
        Runner.ExitAfterRun := True
      else if SameText(Arg, '--stdio') then
        Runner.Stdio := True
      else if (Runner.ScriptPath = '') and not Arg.StartsWith('--') then
        Runner.ScriptPath := Arg
      else
      begin
        WriteUtf8Line(GetStdHandle(STD_ERROR_HANDLE),
          'usage: SutoRunner [script.lox] [--exit] [--stdio]');
        System.ExitCode := EXIT_USAGE;
        Exit;
      end;
    end;

    if Runner.ScriptPath = '' then
    begin
      Runner.ScriptPath := AskForScript;
      if Runner.ScriptPath = '' then
        Exit;
    end;
    Runner.ScriptPath := TPath.GetFullPath(Runner.ScriptPath);
    if not FileExists(Runner.ScriptPath) then
    begin
      if Runner.Stdio then
        WriteUtf8Line(GetStdHandle(STD_ERROR_HANDLE), Runner.ScriptPath + ': error: file not found')
      else
        MessageDlg('File not found:' + sLineBreak + Runner.ScriptPath, mtError, [mbOK], 0);
      System.ExitCode := EXIT_USAGE;
      Exit;
    end;

    Application.CreateForm(TfrmGame, frmGame);
    frmGame.HostPrint := Runner.Print;

    // execLive and auWait() wait in a loop; keep the window alive meanwhile,
    // and let closing it cancel them.
    ProcessUtils.HostIdle :=
      function: Boolean
      begin
        Application.ProcessMessages;
        Result := Application.Terminated or frmGame.FAbortScript;
      end;
    AudioNatives.AudioHostIdle :=
      function: Boolean
      begin
        Result := ProcessUtils.HostIdle();
      end;

    // Queued: runs from the message loop, once the window exists.
    TThread.ForceQueue(nil, Runner.Run);
    Application.Run;
  finally
    Runner.Free;
  end;
end.
