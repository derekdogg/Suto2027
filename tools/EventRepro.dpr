program EventRepro;

// Headless .lox runner for the REAL event engine (LoxEventEngine +
// EventNatives), for event/input/widget tests. TryRepro can't run these:
// it uses ReplayHarness's stand-in event natives. Wiring mirrors
// the game window's:
// InitVM -> canvas (+ widget) natives -> engine natives + GC roots ->
// run -> unregister roots -> FreeVM. There is no host window, so
// present() doesn't wait on the display and runGameLoop runs unpaced.
//
// Output format matches TryRepro, so tools\run-tests.ps1 works with
// -Exe pointing at this exe.
//
// Build (from tools\):
//   dcc64 -B -Q -E..\Win64\Release -N0..\Win64\Release\dcu-eventrepro "-NSSystem;Vcl;Winapi;System.Win" EventRepro.dpr
//
// Usage: EventRepro.exe path\to\script.lox

{$APPTYPE CONSOLE}

uses
  System.SysUtils,
  System.IOUtils,
  Vcl.Forms,
  Suto in '..\Core\Suto.pas',
  NativeRegistry in '..\Natives\NativeRegistry.pas',
  CallbackNatives in '..\Natives\CallbackNatives.pas',
  TryCatchNatives in '..\Natives\TryCatchNatives.pas',
  IoNatives in '..\Natives\IoNatives.pas',
  HttpNatives in '..\Natives\HttpNatives.pas',
  HttpTestServerNatives in '..\Natives\HttpTestServerNatives.pas',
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
  NativeObjects in '..\Natives\NativeObjects.pas',
  GfxCore in '..\Graphics\GfxCore.pas',
  GfxRaster in '..\Graphics\GfxRaster.pas',
  GfxText in '..\Graphics\GfxText.pas',
  GfxNatives in '..\Graphics\GfxNatives.pas',
  LoxCanvas in '..\Graphics\LoxCanvas.pas',
  LoxWidgets in '..\Game\LoxWidgets.pas',
  WidgetNatives in '..\Natives\WidgetNatives.pas',
  LoxEventEngine in '..\Game\LoxEventEngine.pas',
  EventNatives in '..\Natives\EventNatives.pas',
  HashNatives in '..\Natives\HashNatives.pas';

var
  path: string;
  src: AnsiString;
  ir: TInterpretResult;
  engine: TLoxEventEngine;
begin
  Application.Initialize;
  try
    path := TPath.GetFullPath(ParamStr(1));
    SetScriptBaseDir(ExtractFilePath(path));
    src := ReadTextFileUtf8(path);
    InitVM;
    try
      RegisterCanvasNatives;
      if Pos('\widgets\', LowerCase(path)) > 0 then
        RegisterWidgetNatives;
      engine := TLoxEventEngine.Create;
      try
        engine.RegisterNatives;
        engine.RegisterGCRoots;
        try
          ir := CompileAndRun(PAnsiChar(src));
        finally
          engine.UnregisterGCRoots;
        end;
      finally
        engine.Free;
      end;
    finally
      FreeVM;
      // The GUI frees the canvas when its form closes; there's no form here.
      FreeCanvas;
    end;
    case ir.code of
      INTERPRET_OK:            WriteLn('CODE: OK');
      INTERPRET_COMPILE_ERROR: WriteLn('CODE: COMPILE_ERROR');
      INTERPRET_RUNTIME_ERROR: WriteLn('CODE: RUNTIME_ERROR');
      INTERPRET_HALTED:        WriteLn('CODE: HALTED exit=', ir.ExitCode);
    end;
    if ir.ErrorStr <> '' then
      WriteLn('ERROR: ', ir.ErrorStr);
    WriteLn('--- output ---');
    WriteLn(ir.OutputStr);
  except
    on E: Exception do
      WriteLn('HOST EXCEPTION: ', E.ClassName, ': ', E.Message);
  end;
end.
