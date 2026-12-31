program TryRepro;

// Headless .lox runner for quick interpreter checks without a window.
// Runs a script through the real Suto.pas + native modules and prints the
// interpret code, error string, and print output.
//
// Build: tools\build.ps1 (Win64 only: GfxRaster has x64 assembly). tools\run-tests.ps1 uses it for the graphics tests.
//
// Usage: TryRepro.exe path\to\script.lox

{$APPTYPE CONSOLE}

uses
  System.SysUtils,
  System.IOUtils,
  System.Classes,
  Winapi.Windows,
  Suto in '..\Core\Suto.pas',
  NativeRegistry in '..\Natives\NativeRegistry.pas',
  CallbackNatives in '..\Natives\CallbackNatives.pas',
  TryCatchNatives in '..\Natives\TryCatchNatives.pas',
  IoNatives in '..\Natives\IoNatives.pas',
  HttpNatives in '..\Natives\HttpNatives.pas',
  HttpTestServerNatives in '..\Natives\HttpTestServerNatives.pas',
  HashNatives in '..\Natives\HashNatives.pas',
  ConversionNatives in '..\Natives\ConversionNatives.pas',
  ArrayNatives in '..\Natives\ArrayNatives.pas',
  DictNatives in '..\Natives\DictNatives.pas',
  StringNatives in '..\Natives\StringNatives.pas',
  MathNatives in '..\Natives\MathNatives.pas',
  DateTimeNatives in '..\Natives\DateTimeNatives.pas',
  SystemNatives in '..\Natives\SystemNatives.pas',
  FileNatives in '..\Natives\FileNatives.pas',
  FiberNatives in '..\Natives\FiberNatives.pas',
  ImportNatives in '..\Natives\ImportNatives.pas',
  SoundConstructorNatives in '..\Natives\SoundConstructorNatives.pas',
  AudioDsp in '..\Audio\AudioDsp.pas',
  AudioMusic in '..\Audio\AudioMusic.pas',
  AudioEffects in '..\Audio\AudioEffects.pas',
  AudioEngine in '..\Audio\AudioEngine.pas',
  AudioCapture in '..\Audio\AudioCapture.pas',
  AudioWasapi in '..\Audio\AudioWasapi.pas',
  AudioNatives in '..\Audio\AudioNatives.pas',
  NativeObjects in '..\Natives\NativeObjects.pas',
  GfxCore in '..\Graphics\GfxCore.pas',
  GfxRaster in '..\Graphics\GfxRaster.pas',
  GfxText in '..\Graphics\GfxText.pas',
  GfxNatives in '..\Graphics\GfxNatives.pas',
  LoxCanvas in '..\Graphics\LoxCanvas.pas',
  ReplayHarness in 'ReplayHarness.pas';

var
  src: AnsiString;
  ir: TInterpretResult;
  StdOut: THandleStream;

// Console output is written as raw UTF-8 bytes (no BOM, no code-page conversion).
// Suto strings are UTF-8, and run-tests.ps1 decodes stdout as UTF-8.
procedure Emit(const S: string);
var
  B: AnsiString;
begin
  B := WideToUtf8(S + sLineBreak);
  StdOut.WriteBuffer(B[1], Length(B));
end;

begin
  SetConsoleOutputCP(CP_UTF8);
  StdOut := THandleStream.Create(GetStdHandle(STD_OUTPUT_HANDLE));
  // Canvas natives draw into an off-screen back buffer when there is no
  // host window, so graphics scripts (test\gfx golden-image tests, the
  // gfx benchmarks) run headless here too. present() skips vsync pacing.
  RegisterNativeModule(RegisterCanvasNatives);
  // SUTO_REPLAY=<frames>: deterministic headless run (see ReplayHarness).
  RegisterReplayHarness;
  try
    // require() resolves module paths against the script's own directory,
    // as SutoCli does.
    SetScriptBaseDir(ExtractFilePath(TPath.GetFullPath(ParamStr(1))));
    src := ReadTextFileUtf8(ParamStr(1));
    ir := InterpretResult(PAnsiChar(src));
    case ir.code of
      INTERPRET_OK:            Emit('CODE: OK');
      INTERPRET_COMPILE_ERROR: Emit('CODE: COMPILE_ERROR');
      INTERPRET_RUNTIME_ERROR: Emit('CODE: RUNTIME_ERROR');
      INTERPRET_HALTED:        Emit('CODE: HALTED exit=' + IntToStr(ir.ExitCode));
    end;
    if ir.ErrorStr <> '' then
      Emit('ERROR: ' + ir.ErrorStr);
    Emit('--- output ---');
    Emit(ir.OutputStr);
  except
    on E: Exception do
      Emit('HOST EXCEPTION: ' + E.ClassName + ': ' + E.Message);
  end;
end.
