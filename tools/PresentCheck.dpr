program PresentCheck;

{$APPTYPE CONSOLE}

// Visual check of the real window present path (WM_PAINT -> PresentScaled),
// which the headless golden tests can't reach. Hosts the game canvas on a
// form, runs a tiny drawing script that calls present(), then reads the
// window's client pixels back at 1x and 2x integer scale and compares them
// with the back-buffer frame. Prints PASS/FAIL per case; exit code 0 = pass.
//
// Build (from tools\):
//   dcc64 -B -Q "-NSSystem;Vcl;Winapi;System.Win" PresentCheck.dpr

uses
  Winapi.Windows, System.Types, System.SysUtils, Vcl.Forms, Vcl.Graphics,
  Suto in '..\Core\Suto.pas',
  NativeRegistry in '..\Natives\NativeRegistry.pas',
  ImportNatives in '..\Natives\ImportNatives.pas',
  GfxCore in '..\Graphics\GfxCore.pas',
  GfxRaster in '..\Graphics\GfxRaster.pas',
  GfxText in '..\Graphics\GfxText.pas',
  GfxNatives in '..\Graphics\GfxNatives.pas',
  LoxCanvas in '..\Graphics\LoxCanvas.pas';

const
  SCRIPT =
    'setCanvasSize(64, 48);' +
    'clearCanvas(0, 0, 200);' +
    'setColor(255, 0, 0); fillRect(0, 0, 8, 8);' +
    'setColor(0, 255, 0); fillRect(56, 40, 8, 8);' +
    'setColor(255, 255, 0); drawLine(0, 47, 63, 0);' +
    'present();';

// Render the game canvas into an off-screen bitmap through its own
// WM_PAINT handler (TWinControl.PaintTo passes the DC in the message), i.e.
// exactly the PresentScaled path a real frame takes, and return one client
// pixel as $RRGGBB like the script's getPixel. Screen read-back (GetPixel on
// the window DC, PrintWindow) is unreliable under DWM in automation.
function ClientPixel(Form: TForm; X, Y: Integer): Cardinal;
var
  bmp: TBitmap;
  c: TColor;
begin
  bmp := TBitmap.Create;
  try
    bmp.PixelFormat := pf32bit;
    bmp.SetSize(GameCanvas.ClientWidth, GameCanvas.ClientHeight);
    // Fill with a sentinel so unpainted areas can't pass as black bars.
    bmp.Canvas.Brush.Color := $7F7F7F;
    bmp.Canvas.FillRect(Rect(0, 0, bmp.Width, bmp.Height));
    GameCanvas.PaintTo(bmp.Canvas.Handle, 0, 0);
    c := bmp.Canvas.Pixels[X, Y];
  finally
    bmp.Free;
  end;
  Result := ((c and $FF) shl 16) or (c and $FF00) or ((c shr 16) and $FF);
end;
function CheckScale(Form: TForm; Scale: Integer): Boolean;
type
  TProbe = record X, Y: Integer; Want: Cardinal; end;
const
  // Logical-pixel probes: corners and background.
  PROBES: array[0..4] of TProbe = (
    (X: 1;  Y: 1;  Want: $FF0000),
    (X: 60; Y: 44; Want: $00FF00),
    (X: 30; Y: 10; Want: $0000C8),
    (X: 0;  Y: 47; Want: $FFFF00),
    (X: 63; Y: 0;  Want: $FFFF00));
var
  i, ox, oy: Integer;
  got: Cardinal;
begin
  Result := True;
  Form.ClientWidth := 64 * Scale;
  Form.ClientHeight := 48 * Scale;
  Application.ProcessMessages;
  RedrawWindow(GameCanvas.Handle, nil, 0, RDW_INVALIDATE or RDW_UPDATENOW);
  Application.ProcessMessages;
  Sleep(100);
  // Canvas is alClient at the form's origin, so client coords line up.
  ox := (Form.ClientWidth - 64 * Scale) div 2;
  oy := (Form.ClientHeight - 48 * Scale) div 2;
  for i := Low(PROBES) to High(PROBES) do
  begin
    // Sample the centre of the scaled logical pixel.
    got := ClientPixel(Form, ox + PROBES[i].X * Scale + Scale div 2,
      oy + PROBES[i].Y * Scale + Scale div 2);
    if got <> PROBES[i].Want then
    begin
      WriteLn(Format('  scale %d probe (%d,%d): want %.6x got %.6x',
        [Scale, PROBES[i].X, PROBES[i].Y, PROBES[i].Want, got]));
      Result := False;
    end;
  end;
end;

var
  form: TForm;
  ir: TInterpretResult;
  ok: Boolean;
begin
  Application.Initialize;
  form := TForm.CreateNew(nil);
  try
    form.BorderStyle := bsSingle;
    form.Position := poScreenCenter;
    form.ClientWidth := 64;
    form.ClientHeight := 48;
    form.Show;
    Application.ProcessMessages;
    InitCanvas(form);
    InitVM;
    try
      RegisterCanvasNatives;
      ir := CompileAndRun(PAnsiChar(WideToUtf8(SCRIPT)));
      if ir.code <> INTERPRET_OK then
      begin
        WriteLn('FAIL script: ', ir.ErrorStr);
        Halt(2);
      end;
      ok := CheckScale(form, 1);
      if ok then WriteLn('scale 1: PASS') else WriteLn('scale 1: FAIL');
      if CheckScale(form, 2) then WriteLn('scale 2: PASS')
      else begin WriteLn('scale 2: FAIL'); ok := False; end;
      // Odd host size: forces letterbox bars on both axes at scale 2.
      form.ClientWidth := 64 * 2 + 7;
      form.ClientHeight := 48 * 2 + 5;
      Application.ProcessMessages;
      RedrawWindow(GameCanvas.Handle, nil, 0, RDW_INVALIDATE or RDW_UPDATENOW);
      Application.ProcessMessages;
      Sleep(100);
      if (ClientPixel(form, 0, 0) <> 0) or
         (ClientPixel(form, form.ClientWidth - 1, form.ClientHeight - 1) <> 0) or
         (ClientPixel(form, 3 + 2, 2 + 2) <> $FF0000) then
      begin
        WriteLn('letterbox: FAIL');
        ok := False;
      end
      else
        WriteLn('letterbox: PASS');
    finally
      FreeVM;
    end;
    DetachCanvasFromHost;
    FreeCanvas;
  finally
    form.Free;
  end;
  if not ok then Halt(1);
end.
