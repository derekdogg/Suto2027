unit ReplayHarness;

// Deterministic replay mode for TryRepro, used to check that a ported
// demo still draws exactly what it drew before.
//
// Enabled by the SUTO_REPLAY environment variable (number of frames to
// run). Then:
//   - clock() returns virtual time: presented frames / 60.
//   - The random generator is seeded with a fixed value.
//   - onFrame/runGameLoop run the frame callback with dt = 1/60, and
//     processMessages/processEvents are cheap ticks, all without a window.
//   - A fixed schedule of key presses, mouse moves and clicks is fed in
//     through the canvas's simulated-input queue and the onKey*/onMouse*
//     callbacks.
//   - Frames 1-10 and every 10th after print "F<n> <hash>" (FNV-1a of the
//     frame's RGB) to stdout; after SUTO_REPLAY frames the run stops
//     with the runtime error "replay finished".
//   - Natives that need a window, the sound device or the widget engine
//     are stubbed to return nil.
//
// Two builds that print the same lines drew the same frames.

interface

procedure RegisterReplayHarness;
function ReplayEnabled: Boolean;

implementation

uses
  System.SysUtils, Suto, NativeRegistry, NativeObjects, GfxCore, LoxCanvas;

var
  MaxFrames: Integer = 0;
  Ticks: Int64 = 0;
  FrameCb: TValue;
  KeyPressedCb, KeyReleasedCb, MouseDownCb, MouseUpCb, MouseMoveCb: TValue;
  LoopStop: Boolean;
  LastTickFrame: Int64 = -1;
  // The 'events' queue the game window injects (fmGame.pas), fed with the
  // same 'keydown:<name>' / 'mousedown:<b>:<x>:<y>' strings.
  EventQueue: TLoxQueue = nil;
  LastHash: Cardinal = 0;

function ReplayEnabled: Boolean;
begin
  Result := StrToIntDef(GetEnvironmentVariable('SUTO_REPLAY'), 0) > 0;
end;

function FrameHash: Cardinal;
var
  buf: TPixelBuffer;
  p, e: PCardinal;
  h, px: Cardinal;
begin
  buf := CanvasEnsureBackBuffer;
  {$Q-}
  h := 2166136261;
  p := buf.Bits;
  e := p;
  Inc(e, buf.PixelCount);
  while NativeUInt(p) < NativeUInt(e) do
  begin
    px := p^;
    h := (h xor (px and $FF)) * 16777619;
    h := (h xor ((px shr 8) and $FF)) * 16777619;
    h := (h xor ((px shr 16) and $FF)) * 16777619;
    Inc(p);
  end;
  Result := h;
end;

procedure Fire(const Cb: TValue; const Args: array of TValue);
var
  dummy: TValue;
begin
  if isClosure(Cb) and (VM.RuntimeErrorStr = '') then
    InvokeCallback(Cb, Args, dummy);
end;

procedure KeyEvent(const Name: string; Down: Boolean);
var
  s: pObjString;
begin
  CanvasSimulateKey(Name, Down);
  if Down then EventQueue.Enqueue('keydown:' + Name)
  else EventQueue.Enqueue('keyup:' + Name);
  s := CreateString(AnsiString(Name), VM.MemTracker);
  if Down then Fire(KeyPressedCb, [StringToValue(s)])
  else Fire(KeyReleasedCb, [StringToValue(s)]);
end;

// The input schedule, a 120-frame cycle.
procedure ScheduledInput(F: Int64);
var
  m: Integer;
  mx, my: Integer;
begin
  m := F mod 120;
  case m of
    5: KeyEvent('enter', True);
    7: KeyEvent('enter', False);
    10: KeyEvent('space', True);
    12: KeyEvent('space', False);
    15: KeyEvent('right', True);
    45: KeyEvent('right', False);
    50: KeyEvent('left', True);
    80: KeyEvent('left', False);
    85: KeyEvent('up', True);
    90: KeyEvent('up', False);
    95: KeyEvent('down', True);
    100: KeyEvent('down', False);
    105: KeyEvent('z', True);
    107: KeyEvent('z', False);
    110: KeyEvent('x', True);
    112: KeyEvent('x', False);
  end;
  if m mod 30 = 20 then
  begin
    mx := 60 + (F * 7) mod 200;
    my := 40 + (F * 3) mod 160;
    CanvasSimulateMouseMove(mx, my);
    EventQueue.Enqueue(Format('mousemove:%d:%d', [mx, my]));
    Fire(MouseMoveCb, [CreateNumber(mx), CreateNumber(my)]);
  end;
  if m mod 30 = 22 then
  begin
    CanvasSimulateMouseButton(0, True, CanvasMouseLogicalX, CanvasMouseLogicalY);
    EventQueue.Enqueue(Format('mousedown:0:%d:%d', [CanvasMouseLogicalX, CanvasMouseLogicalY]));
    Fire(MouseDownCb, [CreateNumber(0), CreateNumber(CanvasMouseLogicalX), CreateNumber(CanvasMouseLogicalY)]);
  end;
  if m mod 30 = 24 then
  begin
    CanvasSimulateMouseButton(0, False, CanvasMouseLogicalX, CanvasMouseLogicalY);
    EventQueue.Enqueue(Format('mouseup:0:%d:%d', [CanvasMouseLogicalX, CanvasMouseLogicalY]));
    Fire(MouseUpCb, [CreateNumber(0), CreateNumber(CanvasMouseLogicalX), CreateNumber(CanvasMouseLogicalY)]);
  end;
end;

// One input tick: at most one per presented frame, so scripts that pump
// several times per frame see each scheduled event once.
procedure Tick;
var
  f: Int64;
begin
  Inc(Ticks);
  if Ticks > Int64(MaxFrames) * 50 + 1000 then
  begin
    WriteLn('LAST ', LastHash);
    RuntimeError('replay: too many ticks without present()');
    Exit;
  end;
  f := CanvasPresentCount;
  if f = LastTickFrame then Exit;
  LastTickFrame := f;
  ScheduledInput(f);
  ClearFrameEdges;
end;

procedure PresentHook;
var
  f: Int64;
begin
  f := CanvasPresentCount + 1;   // the frame being presented
  LastHash := FrameHash;
  if (f <= 10) or (f mod 10 = 0) then
    WriteLn('F', f, ' ', LastHash);
  if f >= MaxFrames then
    RuntimeError('replay finished');
end;

function clockNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(CanvasPresentCount / 60.0);
end;

function tickNative(argCount: integer; args: pValue): TValue;
begin
  Tick;
  Result := CreateNilValue;
end;

function stubNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNilValue;
end;

function zeroNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(0);
end;

function refreshHzNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(60);
end;

function LastArgClosure(argCount: integer; args: pValue): TValue;
begin
  if argCount > 0 then Result := args[argCount - 1] else Result := CreateNilValue;
end;

function onFrameNative(argCount: integer; args: pValue): TValue;
begin
  FrameCb := LastArgClosure(argCount, args);
  Result := CreateNilValue;
end;

function onKeyPressedNative(argCount: integer; args: pValue): TValue;
begin
  KeyPressedCb := LastArgClosure(argCount, args);
  Result := CreateNilValue;
end;

function onKeyReleasedNative(argCount: integer; args: pValue): TValue;
begin
  KeyReleasedCb := LastArgClosure(argCount, args);
  Result := CreateNilValue;
end;

function onMouseDownNative(argCount: integer; args: pValue): TValue;
begin
  MouseDownCb := LastArgClosure(argCount, args);
  Result := CreateNilValue;
end;

function onMouseUpNative(argCount: integer; args: pValue): TValue;
begin
  MouseUpCb := LastArgClosure(argCount, args);
  Result := CreateNilValue;
end;

function onMouseMoveNative(argCount: integer; args: pValue): TValue;
begin
  MouseMoveCb := LastArgClosure(argCount, args);
  Result := CreateNilValue;
end;

function runGameLoopNative(argCount: integer; args: pValue): TValue;
var
  dummy: TValue;
begin
  Result := CreateNilValue;
  LoopStop := False;
  while (not LoopStop) and (VM.RuntimeErrorStr = '') do
  begin
    Tick;
    if VM.RuntimeErrorStr <> '' then Exit;
    if isClosure(FrameCb) then
      InvokeCallback(FrameCb, [CreateNumber(1 / 60)], dummy)
    else
      Exit;
  end;
end;

function stopGameLoopNative(argCount: integer; args: pValue): TValue;
begin
  LoopStop := True;
  Result := CreateNilValue;
end;

procedure RegisterReplayNatives;
const
  STUBS: array[0..42] of AnsiString = (
    'onKeyHeld', 'setProgress', 'abort',
    'playTone', 'playNoise', 'playSweep', 'playSequence', 'stopSequence',
    'makePatch', 'makeOperator', 'synthPatch', 'synthSetPatch',
    'synthNoteOn', 'synthNoteOff', 'synthChannelFreq', 'soundStats',
    'createButton', 'createCombo', 'createEdit', 'createRadioGroup',
    'addComboItem', 'addRadioItem', 'drawWidgets', 'updateWidgets',
    'focusWidget', 'focusedWidget', 'getComboIndex', 'getComboText',
    'getEditText', 'getRadioIndex', 'getRadioText', 'setComboIndex',
    'setComboOnChange', 'setEditMaxLength', 'setEditOnChange',
    'setEditOnSubmit', 'setEditText', 'setRadioIndex', 'setRadioOnChange',
    'setWidgetCaption', 'setWidgetEnabled', 'loadEnv', 'env');
  ZEROS: array[0..4] of AnsiString = (
    'dwmFramesDropped', 'dwmFramesLate', 'dwmFramesMissed',
    'lastCallbackMs', 'loopOverheadMs');
var
  i: Integer;
begin
  RandSeed := 20261221;
  Ticks := 0;
  LastTickFrame := -1;
  FrameCb := CreateNilValue;
  KeyPressedCb := CreateNilValue;
  KeyReleasedCb := CreateNilValue;
  MouseDownCb := CreateNilValue;
  MouseUpCb := CreateNilValue;
  MouseMoveCb := CreateNilValue;
  // The callbacks are often anonymous functions held only here.
  RegisterGCRoot(FrameCb);
  RegisterGCRoot(KeyPressedCb);
  RegisterGCRoot(KeyReleasedCb);
  RegisterGCRoot(MouseDownCb);
  RegisterGCRoot(MouseUpCb);
  RegisterGCRoot(MouseMoveCb);
  for i := Low(STUBS) to High(STUBS) do
    defineNative(STUBS[i], stubNative, -1);
  for i := Low(ZEROS) to High(ZEROS) do
    defineNative(ZEROS[i], zeroNative, 0);
  defineNative('displayRefreshHz', refreshHzNative, 0);
  if EventQueue = nil then EventQueue := TLoxQueue.Create;
  EventQueue.clear;
  registerNativeClassRTTI('LoxQueue', TLoxQueue);
  InjectNativeObject('events', Pointer(EventQueue), 'LoxQueue');
  defineNative('clock', clockNative, 0);
  defineNative('processMessages', tickNative, 0);
  defineNative('processEvents', tickNative, 0);
  defineNative('onFrame', onFrameNative, -1);
  defineNative('onKeyPressed', onKeyPressedNative, -1);
  defineNative('onKeyReleased', onKeyReleasedNative, -1);
  defineNative('onMouseDown', onMouseDownNative, -1);
  defineNative('onMouseUp', onMouseUpNative, -1);
  defineNative('onMouseMove', onMouseMoveNative, -1);
  defineNative('runGameLoop', runGameLoopNative, -1);
  defineNative('stopGameLoop', stopGameLoopNative, 0);
end;

procedure RegisterReplayHarness;
begin
  MaxFrames := StrToIntDef(GetEnvironmentVariable('SUTO_REPLAY'), 0);
  if MaxFrames <= 0 then Exit;
  CanvasPresentHook := PresentHook;
  RegisterNativeModule(RegisterReplayNatives);
end;

end.
