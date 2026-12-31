unit LoxCanvas;

interface

uses
  Winapi.Windows, Winapi.Messages, Vcl.Controls, Vcl.Forms, Vcl.Graphics, Classes, Suto, GfxCore, GfxRaster;

type
  // Fired by the game canvas when a recognised key is pressed/released
  // while the canvas has focus. KeyName uses the same vocabulary as
  // the keyHeld() native: 'left','right','up','down','space','enter',
  // 'escape','a'..'z'. Empty string is never sent.
  TGameKeyEvent = procedure(Sender: TObject; const KeyName: string) of object;

  // Fired by the game canvas on mouse activity. Button is 0=left, 1=right,
  // 2=middle. LX/LY are in LOGICAL coordinates (0..319 / 0..239), with the
  // host-to-logical scale and letterbox offset already applied and clamped
  // to the visible playfield. For mouse-move, Button is ignored (-1).
  TGameMouseEvent = procedure(Sender: TObject; Button: Integer;
    LX, LY: Integer) of object;

  // Runtime-created control that hosts the software-rendered game frame.
  // Owns its own keyboard input (focusable, consumes game keys) and
  // its own repaint fallback (re-blits the last presented frame on
  // WM_PAINT when the game loop is idle). Not registered with the IDE
  // component palette � instantiate from code via InitCanvas().
  TLoxGameCanvas = class(TCustomControl)
  private
    FOnGameKeyDown: TGameKeyEvent;
    FOnGameKeyUp: TGameKeyEvent;
    FOnGameMouseDown: TGameMouseEvent;
    FOnGameMouseUp: TGameMouseEvent;
    FOnGameMouseMove: TGameMouseEvent;
    function MapVKToName(Key: Word): string;
    // Translate a host client-coord point to logical (320x240) space,
    // inverting the present-time integer scale + letterbox offset.
    // Returns clamped logical coords; LX is in [0..LOGICAL_W-1] and
    // LY is in [0..LOGICAL_H-1]. Inside is True when the raw host
    // point landed inside the presented playfield rectangle BEFORE
    // clamping — i.e. False when the pointer sat in a letterbox or
    // pillarbox bar. Callers use Inside to distinguish real playfield
    // input from edge-clamped bar coordinates.
    procedure HostToLogical(HX, HY: Integer; out LX, LY: Integer;
      out Inside: Boolean);
  protected
    procedure WMPaint(var Msg: TWMPaint); message WM_PAINT;
    procedure WMEraseBkgnd(var Msg: TWMEraseBkgnd); message WM_ERASEBKGND;
    procedure WMGetDlgCode(var Msg: TWMGetDlgCode); message WM_GETDLGCODE;
    procedure WMKillFocus(var Msg: TWMKillFocus); message WM_KILLFOCUS;
    procedure KeyDown(var Key: Word; Shift: TShiftState); override;
    procedure KeyUp(var Key: Word; Shift: TShiftState); override;
    procedure KeyPress(var Key: Char); override;
    procedure MouseDown(Button: TMouseButton; Shift: TShiftState;
      X, Y: Integer); override;
    procedure MouseUp(Button: TMouseButton; Shift: TShiftState;
      X, Y: Integer); override;
    procedure MouseMove(Shift: TShiftState; X, Y: Integer); override;
  public
    constructor Create(AOwner: TComponent); override;
    property OnGameKeyDown: TGameKeyEvent read FOnGameKeyDown write FOnGameKeyDown;
    property OnGameKeyUp: TGameKeyEvent read FOnGameKeyUp write FOnGameKeyUp;
    property OnGameMouseDown: TGameMouseEvent
      read FOnGameMouseDown write FOnGameMouseDown;
    property OnGameMouseUp: TGameMouseEvent
      read FOnGameMouseUp write FOnGameMouseUp;
    property OnGameMouseMove: TGameMouseEvent
      read FOnGameMouseMove write FOnGameMouseMove;
  end;

procedure InitCanvas(AParent: TWinControl);
procedure FreeCanvas;
procedure DetachCanvasFromHost;
procedure RegisterCanvasNatives;
procedure SetKeyState(const KeyName: string; Down: Boolean);
procedure ClearAllKeyState;
// Reset the per-frame edge-trigger state (FKeysPressed,
// FMouseBtnClicked). Called by processMessagesNative immediately before
// pumping Windows messages so that keyPressed() / mouseClicked() report
// only transitions that occurred during the current frame's pump.
procedure ClearFrameEdges;
function GameCanvas: TLoxGameCanvas;

// -- Public accessors for host-side add-ons (widget engine, overlays, etc.) --
// Return the fixed logical canvas dimensions.
function CanvasLogicalWidth: Integer;
function CanvasLogicalHeight: Integer;
// Ensure the back buffer exists and return it directly, regardless of
// what a script has selected as the current render target. Widget
// rendering uses this so its output always lands on the buffer that
// present() actually blits, even while an off-screen surface is bound
// via setRenderTarget().
function CanvasEnsureBackBuffer: TPixelBuffer;
// Monotonic counter incremented once per successful present() call.
// The engine's game loop reads this before and after invoking
// onFrame() to decide whether the frame actually presented — only
// presenting frames are vsynced to the compositor, so only they get
// their dt snapped to a whole number of refresh periods.
// Test-harness hook: when set, present() calls it first, while the frame
// is still in the back buffer (tools\ReplayHarness uses it to hash frames
// and drive scripted input). A runtime error raised in it aborts present().
var
  CanvasPresentHook: procedure = nil;

function CanvasPresentCount: Int64;
// Latest logical mouse coords (already clamped to the 320x240 playfield,
// updated by TLoxGameCanvas.MouseMove).
function CanvasMouseLogicalX: Integer;
function CanvasMouseLogicalY: Integer;
// Currently-held state for a mouse button. Button: 0=left, 1=right, 2=middle.
function CanvasMouseButtonHeld(Button: Integer): Boolean;
// True while the raw (pre-clamp) mouse position sits inside the
// presented logical playfield. False when the pointer is in a
// letterbox / pillarbox bar. Widget input uses this to ignore bar
// clicks even though CanvasMouseLogicalX/Y still return clamped
// in-playfield coordinates.
function CanvasMouseInPlayfield: Boolean;
// True on the frame the button transitioned up->down. Cleared by
// ClearFrameEdges (i.e. at the top of every processMessages() tick).
function CanvasMouseButtonClickedEdge(Button: Integer): Boolean;
// True on the frame the button transitioned down->up. Cleared by
// ClearFrameEdges. Fires even when the matching press occurred in the
// same pump, so consumers see press+release edges as a pair rather
// than losing the release when held-state sampling misses it.
function CanvasMouseButtonReleasedEdge(Button: Integer): Boolean;
// True on the frame the named key transitioned up->down (same edge set
// the keyPressed() native reads). Cleared by ClearFrameEdges.
function CanvasKeyPressedEdge(const KeyName: string): Boolean;

// -- Simulated input (scripted testing) --------------------------------
// Queue synthetic input that becomes visible to the POLL state (keyHeld/
// keyPressed/mouseX/mouseDown/mouseClicked, and therefore the widget
// engine) at the NEXT frame-edge reset — i.e. the next ClearFrameEdges,
// exactly the phase where real pumped input lands. The event engine's
// simulate* natives call these alongside their own queueing so one
// simulateKeyDown() drives callbacks AND polls AND widgets coherently.
// CanvasSimulateKey synthesizes the key's WM_CHAR the way
// TranslateMessage would (letters/digits/space/enter/backspace/tab/
// escape), so a simulated Enter reaches an edit box's char stream just
// like a physical keystroke. Entries are applied in queue order, so a
// down+up queued in the same frame produces both edges that frame —
// same as a real same-pump press+release.
procedure CanvasSimulateKey(const KeyName: string; Down: Boolean);
procedure CanvasSimulateMouseButton(Btn: Integer; Down: Boolean; X, Y: Integer);
procedure CanvasSimulateMouseMove(X, Y: Integer);
procedure CanvasSimulateChars(const Text: string);
// Simulated focus loss: at the next frame-edge reset, every held key and
// mouse button is released in the poll state, exactly as WM_KILLFOCUS
// on the real canvas does (see TLoxGameCanvas.WMKillFocus).
procedure CanvasSimulateFocusLost;
// Characters typed since the last ClearFrameEdges, in arrival order —
// the WM_CHAR stream, so shift state, keyboard layout and autorepeat
// are already applied. Control chars are included (#8 backspace,
// #13 enter, #9 tab, #27 escape); consumers filter what they want.
function CanvasTypedChars: string;

implementation

{$POINTERMATH ON}

uses
  SysUtils, Types, Generics.Collections, Math, Winapi.DwmApi, Winapi.DXGI, Winapi.MultiMon,
  GfxNatives;


const
  SRCCOPY = $00CC0020;
  COLORONCOLOR = 3;  // StretchBlt mode: nearest-neighbor for color bitmaps

  // Logical resolution. All Lox draw calls operate in this coordinate
  // space. Defaults to 320x240 but a script can mutate it at startup
  // via setCanvasSize(w, h). At present() time the back buffer is scaled
  // by the largest integer factor that fits the host control, centered,
  // with black letterbox/pillarbox bars filling any remainder.
  //
  // These are intentionally module-level vars (not consts) so that
  // setCanvasSize can change them between frames; EnsureBackBuffer +
  // present's swap path both check and resize the underlying bitmaps
  // to match on the next frame.

// (moved out of const block - see var block below)

function SetStretchBltMode(DC: HDC; iStretchMode: Integer): Integer; stdcall;
  external 'gdi32.dll' name 'SetStretchBltMode';
function StretchBlt(DestDC: HDC; X, Y, W, H: Integer; SrcDC: HDC;
  XSrc, YSrc, WSrc, HSrc: Integer; Rop: DWORD): LongBool; stdcall;
  external 'gdi32.dll' name 'StretchBlt';
function BitBlt(DestDC: HDC; X, Y, W, H: Integer; SrcDC: HDC;
  XSrc, YSrc: Integer; Rop: DWORD): LongBool; stdcall;
  external 'gdi32.dll' name 'BitBlt';
function PatBlt(DC: HDC; X, Y, W, H: Integer; Rop: DWORD): LongBool; stdcall;
  external 'gdi32.dll' name 'PatBlt';

const
  BLACKNESS = $00000042;  // PatBlt: fill with black

// -- Pixel constants. Buffers hold premultiplied BGRA; transparent is 0. --

  // Alpha byte of an opaque pixel.
  OPAQUE_ALPHA      = $FF000000;

  // Default pen colour before any setColor() call: opaque white.
  OPAQUE_WHITE      = $FFFFFFFF;

// DwmFlush blocks until the Desktop Window Manager has finished compositing
// queued updates for the next refresh cycle. Used after present() to pace
// frames with the monitor refresh rate. Returns S_OK on success; we ignore
// the return code since failure (e.g. DWM disabled) is non-fatal.
function DwmFlush: Integer; stdcall;
  external 'dwmapi.dll' name 'DwmFlush';

var
  LOGICAL_W: Integer = 320;
  LOGICAL_H: Integer = 240;
  FGameSurface: TLoxGameCanvas;
  FBackBuffer: TPixelBuffer;
  FFrontBuffer: TPixelBuffer;   // presented frame — never partially drawn
  FHasFrontFrame: Boolean;  // true once present() has been called at least once
  // Monotonic present tick, incremented once per successful present().
  // Exposed via CanvasPresentCount so the engine's game loop can tell
  // whether the last frame actually presented (i.e. was paced by
  // DwmFlush) and only then snap dt to a refresh multiple.
  FPresentCount: Int64;
  // TEMPORARY diagnostic instrumentation:
  // split timing of
  // present()'s two phases, so a script can tell whether cost is in
  // the GDI InvalidateRect/UpdateWindow (WM_PAINT) delivery or in the
  // GdiFlush/DwmFlush wait. Exposed via presentGdiMs()/presentFlushMs().
  FLastPresentGdiMs: Double;
  FLastPresentFlushMs: Double;
  // presentFlushMs() split in two: the GdiFlush retry loop, and the
  // display wait (DwmFlush or WaitForVBlank) after it.
  FLastPresentGdiFlushMs: Double;
  FLastPresentWaitMs: Double;
  // DwmFlush's return HRESULT was previously discarded entirely, and
  // even now that it's captured, a non-S_OK value is ACTED ON (see
  // presentNative: falls back to a short sleep so a persistent
  // failure can't leave the loop unthrottled), not just recorded.
  // Also exposed to scripts via presentFlushResult()/presentFlushFailed()
  // for diagnostics.
  FLastDwmFlushResult: Integer;
  // GdiFlush's return BOOL was previously discarded entirely, and even
  // now that it's captured, a False result is ACTED ON (see
  // presentNative: a bounded retry loop, since GdiFlush exists
  // specifically to guarantee this frame's drawing is fully committed
  // to the redirection surface BEFORE DwmFlush waits — leaving it
  // unaddressed risks DwmFlush sampling a STALE/partial frame, the
  // documented cause of "skips/judder on fast-moving objects"), not
  // just recorded. Also exposed via presentGdiFlushFailed() for
  // diagnostics.
  FLastGdiFlushOk: Boolean;
  // Diagnostic: the compositor's last-vblank QPC timestamp, read right
  // after DwmFlush returns, and how many whole refreshes it advanced
  // since the previous present(). A clean vsynced loop advances by
  // exactly 1 every present. 0 = two presents returned inside the same
  // refresh, so one of the two frames was never displayed (a dropped
  // frame — visible as a skip). 2+ = a refresh went by with no new
  // frame (a repeated frame). -1 = unavailable (no timing info yet).
  // Unlike dt, this is never snapped, so it can't hide either case.
  FLastVBlankQpc: Int64;
  FLastVBlankDelta: Integer = -1;
  FLastVBlankPhaseMs: Double;   // ms between that vblank and DwmFlush returning
  // DWM's own composition-pass counter (DWM_TIMING_INFO.cFrame) and how
  // far it advanced since the previous present(). Compared with the
  // vblank delta during a long DwmFlush stall: if compositions kept
  // pace with vblanks, DWM was running and only this window was held
  // up; if compositions stopped too, the compositor itself stalled
  // (system-wide: GPU, driver or another app). -1 = unavailable.
  FLastComposeFrame: UInt64;
  FLastComposeDelta: Integer = -1;
  // EXPERIMENT (2026-12-22): how present() waits for the display.
  // False = DwmFlush (the original path). True = DXGI
  // IDXGIOutput.WaitForVBlank on the monitor the window is on, falling
  // back to DwmFlush if no output can be found. Measured on a 60Hz
  // system: DwmFlush in this process blocked for 250-450ms about once
  // every 20-30s while a separate watcher process's own DwmFlush loop
  // ran uninterrupted, i.e. DWM kept compositing and only this
  // process's flush was held up. WaitForVBlank waits on the display's
  // vblank directly, independent of this process's pending updates.
  // Selected per script with setPresentWait("dwm" | "vblank").
  FPresentWaitVBlank: Boolean = False;
  FDxgiFactory: IDXGIFactory1;
  FDxgiOutput: IDXGIOutput;
  FDxgiMonitor: HMONITOR;
  FKeysHeld: TDictionary<string, Boolean>;
  // Edge-trigger set: keys that transitioned from up -> down since the
  // last ClearFrameEdges. Cleared at the top of each processMessages()
  // tick so keyPressed(name) returns true exactly once per physical
  // key press, no matter how many times the script polls it within
  // that frame.
  FKeysPressed: TDictionary<string, Boolean>;
  // WM_CHAR stream for the current frame, appended by
  // TLoxGameCanvas.KeyPress and cleared by ClearFrameEdges. Capped (see
  // KeyPress) so autorepeat can't grow it unboundedly within one frame.
  FTypedChars: string;

type
  // Simulated-input queue entry (see the CanvasSimulate* interface
  // docs). Drained by ClearFrameEdges.
  TSimInputKind = (sikKey, sikMouseButton, sikMouseMove, sikChars, sikFocusLost);
  TSimInput = record
    Kind: TSimInputKind;
    KeyName: string;
    Text: string;
    Down: Boolean;
    Btn, X, Y: Integer;
  end;

var
  FPendingSim: TList<TSimInput> = nil;
  // Latest known mouse position in LOGICAL pixel coords (clamped to the
  // 320x240 playfield) and held state for the three primary buttons.
  // Updated by TLoxGameCanvas.MouseMove/Down/Up and queried by the
  // mouseX/mouseY/mouseDown natives.
  FMouseX: Integer;
  FMouseY: Integer;
  // True when the last host mouse event landed inside the presented
  // playfield rectangle (before FMouseX/FMouseY were clamped into
  // logical range). Consumers that care about bar clicks vs
  // playfield clicks read this via CanvasMouseInPlayfield.
  FMouseInPlayfield: Boolean;
  FMouseBtn: array[0..2] of Boolean;
  // Edge-trigger flags for the three mouse buttons. Set in MouseDown
  // when the button transitions from up -> down; cleared in
  // ClearFrameEdges. mouseClicked(btn) reads these.
  FMouseBtnClicked: array[0..2] of Boolean;
  // Companion release-edge flags. Set in MouseUp when the button
  // transitions from down -> up; cleared in ClearFrameEdges. Widget
  // input reads these so that a same-pump press+release pair produces
  // both edges (held-state sampling would collapse them).
  FMouseBtnReleased: array[0..2] of Boolean;

procedure EnsureBackBuffer;
begin
  // Back buffer is always the fixed logical resolution. We never resize
  // it to match the host control: that's what the present() scale step
  // is for. This guarantees pixel-perfect art and stable fill cost.
  if FBackBuffer = nil then
    FBackBuffer := TPixelBuffer.Create(LOGICAL_W, LOGICAL_H);
  if (FBackBuffer.Width <> LOGICAL_W) or (FBackBuffer.Height <> LOGICAL_H) then
  begin
    FBackBuffer.SetSize(LOGICAL_W, LOGICAL_H);
    FBackBuffer.Clear;
  end;
end;

// PresentScaled draws FFrontBuffer (always LOGICAL_W x LOGICAL_H) onto the
// supplied DC, integer-scaled to fit the host control, centered, with
// black letterbox/pillarbox bars on any leftover area.
//
// Scale rule: the largest positive integer N such that N*LOGICAL_W <= cw
// AND N*LOGICAL_H <= ch. If the host is smaller than the logical size on
// any axis, we still use scale=1 and clip � the result is acceptable for
// a tiny window and avoids the visual disaster of fractional scaling.
//
// Pixel-art invariants (please preserve when changing this routine):
//   1. All drawing into FBackBuffer/FFrontBuffer happens at integer
//      logical coordinates. Every native (drawSprite, fillRect, etc.)
//      Trunc()s its Lox-double arguments before writing, so there is no
//      sub-pixel sampling anywhere upstream of this point.
//   2. The scale step uses StretchDIBits with SetStretchBltMode(COLORONCOLOR),
//      which on Windows is nearest-neighbor for 32-bit blits. HALFTONE
//      would smooth � DO NOT use it. The final stage->client copy is a
//      1:1 BitBlt, so no resampling happens there.
//   3. cw/ch should be PHYSICAL client pixels. Callers pass values from
//      Windows.GetClientRect (true device pixels) rather than
//      TControl.ClientWidth, so per-monitor DPI virtualization can't
//      insert a hidden resample between us and the screen. The EXE's
//      DPI-awareness in the manifest still matters: if Windows is auto-
//      scaling a non-DPI-aware app, it bitmap-stretches our output AFTER
//      we deliver it. For pixel-art crispness, declare the EXE
//      per-monitor DPI-aware (or System DPI aware) in the manifest, and
//      either set the host form's Scaled := False or leave it on with
//      integer scale factors only.
procedure PresentScaled(DC: HDC; cw, ch: Integer);
var
  scale, dw, dh, dx, dy, sw, sh: Integer;
  info: TBitmapInfo;
begin
  if (FFrontBuffer = nil) or (FFrontBuffer.Bits = nil) or (cw <= 0) or (ch <= 0) then Exit;
  sw := FFrontBuffer.Width;
  sh := FFrontBuffer.Height;
  scale := cw div sw;
  if (ch div sh) < scale then scale := ch div sh;
  if scale < 1 then scale := 1;
  dw := sw * scale;
  dh := sh * scale;
  dx := (cw - dw) div 2;
  dy := (ch - dh) div 2;
  // Letterbox / pillarbox bars: paint only the strips the image won't
  // cover. They never overlap the image, so painting them straight onto
  // the window DC can't flicker (and DWM composes the window off-screen
  // anyway). Gate on the covered size, not dx/dy: a 1px leftover gives
  // dx = 0 but still leaves an uncovered column.
  if dy > 0 then PatBlt(DC, 0, 0, cw, dy, BLACKNESS);
  if dy + dh < ch then PatBlt(DC, 0, dy + dh, cw, ch - (dy + dh), BLACKNESS);
  if dx > 0 then PatBlt(DC, 0, dy, dx, dh, BLACKNESS);
  if dx + dw < cw then PatBlt(DC, dx + dw, dy, cw - (dx + dw), dh, BLACKNESS);
  // One nearest-neighbour stretch straight from the frame's pixels to the
  // window. COLORONCOLOR is required for pixel-art crispness; HALFTONE
  // would smooth. (The old path went through a client-sized staging
  // TBitmap and a second BitBlt; StretchDIBits reads our top-down buffer
  // directly, so neither is needed.)
  SetStretchBltMode(DC, COLORONCOLOR);
  MakeTopDownBitmapInfo(sw, sh, info);
  StretchDIBits(DC, dx, dy, dw, dh, 0, 0, sw, sh, FFrontBuffer.Bits, info,
    DIB_RGB_COLORS, SRCCOPY);
end;
{ TLoxGameCanvas }

constructor TLoxGameCanvas.Create(AOwner: TComponent);
begin
  inherited Create(AOwner);
  // Opaque: tells VCL we paint every pixel, so it skips background prep.
  ControlStyle := ControlStyle + [csOpaque, csCaptureMouse];
  TabStop := True;          // allow keyboard focus / tab traversal
  DoubleBuffered := False;  // we manage our own buffering
end;

function TLoxGameCanvas.MapVKToName(Key: Word): string;
begin
  case Key of
    VK_LEFT:   Result := 'left';
    VK_RIGHT:  Result := 'right';
    VK_UP:     Result := 'up';
    VK_DOWN:   Result := 'down';
    VK_SPACE:  Result := 'space';
    VK_RETURN: Result := 'enter';
    VK_ESCAPE: Result := 'escape';
    VK_BACK:   Result := 'backspace';
    VK_TAB:    Result := 'tab';
    VK_DELETE: Result := 'delete';
    VK_HOME:   Result := 'home';
    VK_END:    Result := 'end';
  else
    if (Key >= Ord('A')) and (Key <= Ord('Z')) then
      Result := LowerCase(Char(Key))
    else if (Key >= Ord('0')) and (Key <= Ord('9')) then
      Result := Chr(Key)
    else
      Result := '';
  end;
end;

procedure TLoxGameCanvas.WMGetDlgCode(var Msg: TWMGetDlgCode);
begin
  // Tell the dialog manager we want all keys ourselves � including
  // arrows and Tab � so they don't trigger focus traversal or other
  // default UI behaviour while a game is running.
  Msg.Result := DLGC_WANTARROWS or DLGC_WANTCHARS or DLGC_WANTALLKEYS;
end;

procedure TLoxGameCanvas.HostToLogical(HX, HY: Integer; out LX, LY: Integer;
  out Inside: Boolean);
var
  cw, ch, scale, dw, dh, dx, dy: Integer;
begin
  cw := ClientWidth;
  ch := ClientHeight;
  if (cw <= 0) or (ch <= 0) then
  begin
    LX := 0; LY := 0; Inside := False; Exit;
  end;
  // Mirror PresentScaled's geometry exactly so a click on a presented
  // pixel returns that same logical pixel.
  scale := cw div LOGICAL_W;
  if (ch div LOGICAL_H) < scale then scale := ch div LOGICAL_H;
  if scale < 1 then scale := 1;
  dw := LOGICAL_W * scale;
  dh := LOGICAL_H * scale;
  dx := (cw - dw) div 2;
  dy := (ch - dh) div 2;
  // Inside is computed from the RAW host coordinates against the
  // rendered viewport rect [dx..dx+dw) x [dy..dy+dh). Doing this
  // before the div-by-scale is important: Pascal's div truncates
  // toward zero, so for scale > 1 host points in (dx - scale, dx) all
  // divide down to 0 and would otherwise be misreported as Inside=True
  // even though they sit in the left/top bar. The right/bottom edges
  // don't suffer the same rounding, but checking both here keeps the
  // playfield definition in one place.
  Inside := (HX >= dx) and (HX < dx + dw) and
            (HY >= dy) and (HY < dy + dh);
  LX := (HX - dx) div scale;
  LY := (HY - dy) div scale;
  if LX < 0 then LX := 0
  else if LX > LOGICAL_W - 1 then LX := LOGICAL_W - 1;
  if LY < 0 then LY := 0
  else if LY > LOGICAL_H - 1 then LY := LOGICAL_H - 1;
end;

function MouseTButtonToIndex(Button: TMouseButton): Integer;
begin
  case Button of
    mbLeft:   Result := 0;
    mbRight:  Result := 1;
    mbMiddle: Result := 2;
  else
    Result := -1;
  end;
end;

procedure TLoxGameCanvas.MouseDown(Button: TMouseButton; Shift: TShiftState;
  X, Y: Integer);
var
  btnIdx, lx, ly: Integer;
  inside: Boolean;
begin
  if CanFocus then SetFocus;
  HostToLogical(X, Y, lx, ly, inside);
  FMouseX := lx;
  FMouseY := ly;
  FMouseInPlayfield := inside;
  btnIdx := MouseTButtonToIndex(Button);
  if (btnIdx >= 0) and (btnIdx <= 2) then
  begin
    // Edge-detect: only the up->down transition counts as a click.
    // Spurious repeat-downs (e.g. WM_LBUTTONDOWN delivered twice) won't
    // re-fire mouseClicked() within the same frame.
    if not FMouseBtn[btnIdx] then
      FMouseBtnClicked[btnIdx] := True;
    FMouseBtn[btnIdx] := True;
  end;
  if Assigned(FOnGameMouseDown) and (btnIdx >= 0) then
    FOnGameMouseDown(Self, btnIdx, lx, ly);
  inherited;
end;

procedure TLoxGameCanvas.MouseUp(Button: TMouseButton; Shift: TShiftState;
  X, Y: Integer);
var
  btnIdx, lx, ly: Integer;
  inside: Boolean;
begin
  HostToLogical(X, Y, lx, ly, inside);
  FMouseX := lx;
  FMouseY := ly;
  FMouseInPlayfield := inside;
  btnIdx := MouseTButtonToIndex(Button);
  if (btnIdx >= 0) and (btnIdx <= 2) then
  begin
    // Edge-detect the down->up transition, mirroring MouseDown. A
    // second WM_LBUTTONUP without an intervening down won't re-fire
    // the release edge within the same frame.
    if FMouseBtn[btnIdx] then
      FMouseBtnReleased[btnIdx] := True;
    FMouseBtn[btnIdx] := False;
  end;
  if Assigned(FOnGameMouseUp) and (btnIdx >= 0) then
    FOnGameMouseUp(Self, btnIdx, lx, ly);
  inherited;
end;

procedure TLoxGameCanvas.MouseMove(Shift: TShiftState; X, Y: Integer);
var
  lx, ly: Integer;
  inside: Boolean;
begin
  HostToLogical(X, Y, lx, ly, inside);
  FMouseX := lx;
  FMouseY := ly;
  FMouseInPlayfield := inside;
  if Assigned(FOnGameMouseMove) then
    FOnGameMouseMove(Self, -1, lx, ly);
  inherited;
end;

procedure TLoxGameCanvas.KeyDown(var Key: Word; Shift: TShiftState);
var
  KeyName: string;
begin
  KeyName := MapVKToName(Key);
  if KeyName <> '' then
  begin
    SetKeyState(KeyName, True);
    if Assigned(FOnGameKeyDown) then FOnGameKeyDown(Self, KeyName);
    Key := 0;  // consume so it doesn't bubble to the form / editor
  end else
    inherited;
end;

procedure TLoxGameCanvas.KeyUp(var Key: Word; Shift: TShiftState);
var
  KeyName: string;
begin
  KeyName := MapVKToName(Key);
  if KeyName <> '' then
  begin
    SetKeyState(KeyName, False);
    if Assigned(FOnGameKeyUp) then FOnGameKeyUp(Self, KeyName);
    Key := 0;
  end else
    inherited;
end;

// Releases every held key and mouse button in the poll state, with the
// normal release edges, and reports each release to the given handlers
// (nil for none). Shared by the real focus-loss path (WMKillFocus) and
// the simulated one (sikFocusLost).
procedure ReleaseAllHeldInput(Sender: TObject; OnKeyUp: TGameKeyEvent;
  OnMouseUp: TGameMouseEvent);
var
  pair: TPair<string, Boolean>;
  held: TList<string>;
  KeyName: string;
  btn: Integer;
begin
  if FKeysHeld <> nil then
  begin
    // Collect first: SetKeyState writes to FKeysHeld. Sorted so the
    // release order is stable (the dictionary's order isn't).
    held := TList<string>.Create;
    try
      for pair in FKeysHeld do
        if pair.Value then
          held.Add(pair.Key);
      held.Sort;
      for KeyName in held do
      begin
        SetKeyState(KeyName, False);
        if Assigned(OnKeyUp) then OnKeyUp(Sender, KeyName);
      end;
    finally
      held.Free;
    end;
  end;
  for btn := 0 to High(FMouseBtn) do
    if FMouseBtn[btn] then
    begin
      FMouseBtn[btn] := False;
      FMouseBtnReleased[btn] := True;
      if Assigned(OnMouseUp) then OnMouseUp(Sender, btn, FMouseX, FMouseY);
    end;
end;

// Losing focus (Alt-Tab, clicking another window or control) means the
// key-up for any key still held, and the button-up for a mouse button
// held mid-drag, go to whichever window has focus now, never to us.
// Without this, they stayed "down" for the rest of the run: keyHeld()
// and mouseDown() stayed true, onKeyHeld kept firing, and pressing the
// key again never fired keyPressed()/onKeyPressed, because both sides
// thought it was already down. Release everything here through the
// same handlers a real release takes, so poll state, the event engine
// and the legacy event queue all see an ordinary release.
procedure TLoxGameCanvas.WMKillFocus(var Msg: TWMKillFocus);
begin
  inherited;
  // A focused window gets WM_KILLFOCUS while it's being destroyed too.
  // The host's handlers may already be on their way out then, so only
  // reset the poll state.
  if csDestroying in ComponentState then
    ReleaseAllHeldInput(Self, nil, nil)
  else
    ReleaseAllHeldInput(Self, FOnGameKeyUp, FOnGameMouseUp);
end;

procedure TLoxGameCanvas.KeyPress(var Key: Char);
begin
  // Collect the WM_CHAR stream for the widget engine (edit boxes).
  // WM_CHAR gives shift/layout-correct characters plus key autorepeat
  // for free — none of which the VK-name path in KeyDown can provide.
  // Note KeyDown consuming a key (Key := 0) does NOT suppress its
  // WM_CHAR: TranslateMessage queued it before KeyDown ever ran.
  if Length(FTypedChars) < 64 then
    FTypedChars := FTypedChars + Key;
  Key := #0;
end;

procedure TLoxGameCanvas.WMPaint(var Msg: TWMPaint);
var
  PS: TPaintStruct;
  DC: HDC;
begin
  // THE presentation path. presentNative pushes each frame through
  // here via InvalidateRect + UpdateWindow so every pixel reaches the
  // window inside BeginPaint/EndPaint — the update protocol DWM
  // tracks; direct GetDC blits made the compositor apply updates
  // partially (frame "trails"). Also serves as the repaint fallback
  // (uncover, restore, alt-tab, resize) by re-blitting the last
  // presented frame when the script is paused or finished.
  // A caller-supplied DC (TWinControl.PaintTo, WM_PRINTCLIENT-style
  // captures) means "render into this DC" — no BeginPaint/EndPaint.
  if Msg.DC <> 0 then
    DC := Msg.DC
  else
    DC := BeginPaint(Handle, PS);
  try
    if FHasFrontFrame and (FFrontBuffer <> nil) then
    begin
      // Use physical client pixels (see PresentScaled docs, invariant #3).
      var rc: TRect;
      Winapi.Windows.GetClientRect(Handle, rc);
      PresentScaled(DC, rc.Right - rc.Left, rc.Bottom - rc.Top);
    end
    else
    begin
      // No frame yet � fill black so we don't show garbage. Use the
      // BeginPaint DC directly (not the VCL Canvas wrapper, which can
      // lazily acquire its own DC and drift from the paint lifecycle).
      Winapi.Windows.FillRect(DC, ClientRect, HBRUSH(GetStockObject(BLACK_BRUSH)));
    end;
  finally
    if Msg.DC = 0 then
      EndPaint(Handle, PS);
  end;
end;

procedure TLoxGameCanvas.WMEraseBkgnd(var Msg: TWMEraseBkgnd);
begin
  Msg.Result := 1;  // suppress background erase entirely (no flicker)
end;

function GameCanvas: TLoxGameCanvas;
begin
  Result := FGameSurface;
end;

procedure InitCanvas(AParent: TWinControl);
var
  hostW, hostH: Integer;
begin
  FreeAndNil(FGameSurface);
  // Adopt the host's current client size as the logical canvas
  // resolution. Resize the host (e.g. the game form) before pressing
  // Run to change resolution. Clamp to sane bounds.
  hostW := AParent.ClientWidth;
  hostH := AParent.ClientHeight;
  if hostW < 32   then hostW := 32;
  if hostH < 32   then hostH := 32;
  if hostW > 4096 then hostW := 4096;
  if hostH > 4096 then hostH := 4096;
  LOGICAL_W := hostW;
  LOGICAL_H := hostH;
  // Owner = nil so FreeCanvas owns lifetime; otherwise the host form
  // would destroy FGameSurface first and leave a dangling pointer for
  // FreeCanvas (Form4.OnDestroy runs AFTER frmGame on shutdown).
  FGameSurface := TLoxGameCanvas.Create(nil);
  FGameSurface.Parent := AParent;
  FGameSurface.Align := alClient;
  FreeAndNil(FBackBuffer);
  FBackBuffer := TPixelBuffer.Create(LOGICAL_W, LOGICAL_H);
  FBackBuffer.Clear;
  GfxCanvasResized;
  FHasFrontFrame := False;
  FreeAndNil(FKeysHeld);
  FKeysHeld := TDictionary<string, Boolean>.Create;
  FreeAndNil(FKeysPressed);
  FKeysPressed := TDictionary<string, Boolean>.Create;
end;

procedure DetachCanvasFromHost;
begin
  // Drop the parent pointer so the canvas can outlive the host form.
  // Application destroys frmGame BEFORE Form4, but FGameSurface is freed
  // by Form4.OnDestroy (FreeCanvas). Without this, FGameSurface.FParent
  // would dangle and FreeAndNil would AV inside the inherited
  // TWinControl destructor.
  if Assigned(FGameSurface) then
    FGameSurface.Parent := nil;
end;

procedure FreeCanvas;
begin
  FreeAndNil(FFrontBuffer);
  FreeAndNil(FBackBuffer);
  FreeAndNil(FKeysHeld);
  FreeAndNil(FKeysPressed);
  FreeAndNil(FPendingSim);
  FreeAndNil(FGameSurface);
  FDxgiOutput := nil;
  FDxgiFactory := nil;
  FDxgiMonitor := 0;
end;

// -- Native functions exposed to Lox --

function canvasWidthNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(LOGICAL_W);
end;

function canvasHeightNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(LOGICAL_H);
end;

// setCanvasSize(w, h) - change the logical drawing surface dimensions.
// Sizes are clamped to [32..4096] in each axis. Safe to call between
// frames; the back buffer is resized on the next EnsureBackBuffer pass
// and the front buffer is resized lazily on the next present(). All
// existing sprites, surfaces, and tilemaps are preserved unchanged.
// Typical use: call once at the top of a script before reading
// canvasWidth()/canvasHeight().
function setCanvasSizeNative(argCount: integer; args: pValue): TValue;
var
  newW, newH: Integer;
  host: TWinControl;
  hostForm: TCustomForm;
begin
  Result := CreateNilValue;
  if argCount < 2 then Exit;
  if not ArgWhole(args[0], 'setCanvasSize() width', newW) then Exit;
  if not ArgWhole(args[1], 'setCanvasSize() height', newH) then Exit;
  if newW < 32 then newW := 32 else if newW > 4096 then newW := 4096;
  if newH < 32 then newH := 32 else if newH > 4096 then newH := 4096;
  LOGICAL_W := newW;
  LOGICAL_H := newH;
  // Resize the host window (the game form) so the visible area matches
  // the new logical dimensions. The canvas itself is alClient and will
  // follow automatically. We walk up to the parent form rather than
  // resizing FGameSurface directly so window chrome stays correct.
  if FGameSurface <> nil then
  begin
    host := FGameSurface.Parent;
    if host <> nil then
    begin
      hostForm := GetParentForm(host);
      if hostForm <> nil then
      begin
        hostForm.ClientWidth  := newW;
        hostForm.ClientHeight := newH;
      end
      else
      begin
        host.Width  := newW;
        host.Height := newH;
      end;
    end;
  end;
  // Recreate / resize the back buffer immediately so subsequent draw
  // calls in the same frame see the new dimensions.
  EnsureBackBuffer;
  // Resize front buffer too if it exists; present() will allocate one
  // at the right size if it doesn't.
  if (FFrontBuffer <> nil) and (FFrontBuffer <> FBackBuffer) and
     ((FFrontBuffer.Width <> LOGICAL_W) or (FFrontBuffer.Height <> LOGICAL_H)) then
    FFrontBuffer.SetSize(LOGICAL_W, LOGICAL_H);
  // Drop any user clip rect; old coordinates may be out of bounds.
  GfxCanvasResized;
end;

procedure SetKeyState(const KeyName: string; Down: Boolean);
var
  was: Boolean;
begin
  if FKeysHeld = nil then
    FKeysHeld := TDictionary<string, Boolean>.Create;
  was := False;
  FKeysHeld.TryGetValue(KeyName, was);
  FKeysHeld.AddOrSetValue(KeyName, Down);
  // Edge-detect up->down so that auto-repeat (Windows resends WM_KEYDOWN
  // while a key is held) doesn't keep re-flagging keyPressed.
  if Down and not was then
  begin
    if FKeysPressed = nil then
      FKeysPressed := TDictionary<string, Boolean>.Create;
    FKeysPressed.AddOrSetValue(KeyName, True);
  end;
end;

procedure ClearAllKeyState;
var
  i: Integer;
begin
  if FKeysHeld <> nil then
    FKeysHeld.Clear;
  if FKeysPressed <> nil then
    FKeysPressed.Clear;
  FTypedChars := '';
  if FPendingSim <> nil then
    FPendingSim.Clear;  // drop leftover simulated input between runs
  for i := 0 to High(FMouseBtn) do
  begin
    FMouseBtn[i] := False;
    FMouseBtnClicked[i] := False;
    FMouseBtnReleased[i] := False;
  end;
end;

// The WM_CHAR TranslateMessage would produce for a simulated key-down,
// #0 for keys with no char (arrows, home/end/delete...).
function SimKeyToChar(const KeyName: string): Char;
begin
  Result := #0;
  if Length(KeyName) = 1 then
  begin
    // 'a'..'z', '0'..'9' — the key name IS the typed char.
    if CharInSet(KeyName[1], ['a'..'z', '0'..'9']) then
      Result := KeyName[1];
  end
  else if KeyName = 'space' then Result := ' '
  else if KeyName = 'enter' then Result := #13
  else if KeyName = 'backspace' then Result := #8
  else if KeyName = 'tab' then Result := #9
  else if KeyName = 'escape' then Result := #27;
end;

procedure AppendTypedChars(const S: string);
begin
  // Same cap as TLoxGameCanvas.KeyPress.
  if Length(FTypedChars) + Length(S) <= 64 then
    FTypedChars := FTypedChars + S;
end;

// Apply one queued simulated input, mirroring exactly what the VCL
// handlers (KeyDown/KeyPress/MouseDown/MouseUp/MouseMove) do for the
// real thing.
procedure ApplySimInput(const Si: TSimInput);
var
  ch: Char;
begin
  case Si.Kind of
    sikKey:
      begin
        SetKeyState(Si.KeyName, Si.Down);
        if Si.Down then
        begin
          ch := SimKeyToChar(Si.KeyName);
          if ch <> #0 then
            AppendTypedChars(ch);
        end;
      end;
    sikMouseButton:
      begin
        FMouseX := Si.X;
        FMouseY := Si.Y;
        // Simulated coords are logical-space, definitionally inside
        // the playfield — without this the letterbox suppression in
        // WidgetsUpdate would discard all simulated widget input
        // (FMouseInPlayfield starts False until a real mouse event).
        FMouseInPlayfield := True;
        if (Si.Btn >= 0) and (Si.Btn <= High(FMouseBtn)) then
        begin
          if Si.Down then
          begin
            if not FMouseBtn[Si.Btn] then
              FMouseBtnClicked[Si.Btn] := True;
            FMouseBtn[Si.Btn] := True;
          end
          else
          begin
            if FMouseBtn[Si.Btn] then
              FMouseBtnReleased[Si.Btn] := True;
            FMouseBtn[Si.Btn] := False;
          end;
        end;
      end;
    sikMouseMove:
      begin
        FMouseX := Si.X;
        FMouseY := Si.Y;
        FMouseInPlayfield := True;  // see sikMouseButton note
      end;
    sikChars:
      AppendTypedChars(Si.Text);
    sikFocusLost:
      // Poll state only: the simulateFocusLost native queues the event
      // engine's releases itself, like every other simulate* native.
      ReleaseAllHeldInput(nil, nil, nil);
  end;
end;

procedure QueueSimInput(const Si: TSimInput);
begin
  if FPendingSim = nil then
    FPendingSim := TList<TSimInput>.Create;
  FPendingSim.Add(Si);
end;

procedure CanvasSimulateKey(const KeyName: string; Down: Boolean);
var
  si: TSimInput;
begin
  if KeyName = '' then Exit;
  si := Default(TSimInput);
  si.Kind := sikKey;
  si.KeyName := KeyName;
  si.Down := Down;
  QueueSimInput(si);
end;

procedure CanvasSimulateMouseButton(Btn: Integer; Down: Boolean; X, Y: Integer);
var
  si: TSimInput;
begin
  si := Default(TSimInput);
  si.Kind := sikMouseButton;
  si.Btn := Btn;
  si.Down := Down;
  si.X := X;
  si.Y := Y;
  QueueSimInput(si);
end;

procedure CanvasSimulateMouseMove(X, Y: Integer);
var
  si: TSimInput;
begin
  si := Default(TSimInput);
  si.Kind := sikMouseMove;
  si.X := X;
  si.Y := Y;
  QueueSimInput(si);
end;

procedure CanvasSimulateChars(const Text: string);
var
  si: TSimInput;
begin
  if Text = '' then Exit;
  si := Default(TSimInput);
  si.Kind := sikChars;
  si.Text := Text;
  QueueSimInput(si);
end;

procedure CanvasSimulateFocusLost;
var
  si: TSimInput;
begin
  si := Default(TSimInput);
  si.Kind := sikFocusLost;
  QueueSimInput(si);
end;

procedure ClearFrameEdges;
var
  i: Integer;
begin
  if FKeysPressed <> nil then
    FKeysPressed.Clear;
  for i := 0 to High(FMouseBtnClicked) do
    FMouseBtnClicked[i] := False;
  for i := 0 to High(FMouseBtnReleased) do
    FMouseBtnReleased[i] := False;
  FTypedChars := '';
  // Apply simulated input queued since the last reset. This runs in
  // the same frame phase where the message pump delivers real input
  // (right after the edge wipe), so simulated edges live for exactly
  // one frame like physical ones.
  if (FPendingSim <> nil) and (FPendingSim.Count > 0) then
  begin
    for i := 0 to FPendingSim.Count - 1 do
      ApplySimInput(FPendingSim[i]);
    FPendingSim.Clear;
  end;
end;

function keyHeldNative(argCount: integer; args: pValue): TValue;
var
  name: string;
  held: Boolean;
begin
  if argCount <> 1 then
  begin
    RuntimeError('keyHeld() takes 1 argument (key name).');
    Exit(CreateNilValue);
  end;
  if not isString(args[0]) then
  begin
    RuntimeError('keyHeld() argument must be a string.');
    Exit(CreateNilValue);
  end;
  name := ObjStringToWideStr(pObjString(GetObject(args[0])));
  held := False;
  if (FKeysHeld <> nil) then
    FKeysHeld.TryGetValue(name, held);
  Result := CreateBoolean(held);
end;

function keyPressedNative(argCount: integer; args: pValue): TValue;
var
  name: string;
  pressed: Boolean;
begin
  if argCount <> 1 then
  begin
    RuntimeError('keyPressed() takes 1 argument (key name).');
    Exit(CreateNilValue);
  end;
  if not isString(args[0]) then
  begin
    RuntimeError('keyPressed() argument must be a string.');
    Exit(CreateNilValue);
  end;
  name := ObjStringToWideStr(pObjString(GetObject(args[0])));
  pressed := False;
  if (FKeysPressed <> nil) then
    FKeysPressed.TryGetValue(name, pressed);
  Result := CreateBoolean(pressed);
end;

function mouseXNative(argCount: integer; args: pValue): TValue;
begin
  if argCount <> 0 then
  begin
    RuntimeError('mouseX() takes no arguments.');
    Exit(CreateNilValue);
  end;
  Result := CreateNumber(FMouseX);
end;

function mouseYNative(argCount: integer; args: pValue): TValue;
begin
  if argCount <> 0 then
  begin
    RuntimeError('mouseY() takes no arguments.');
    Exit(CreateNilValue);
  end;
  Result := CreateNumber(FMouseY);
end;

function mouseDownNative(argCount: integer; args: pValue): TValue;
var
  btn: Integer;
begin
  if argCount <> 1 then
  begin
    RuntimeError('mouseDown() takes 1 argument (button 0=left, 1=right, 2=middle).');
    Exit(CreateNilValue);
  end;
  if not isNumber(args[0]) then
  begin
    RuntimeError('mouseDown() argument must be a number.');
    Exit(CreateNilValue);
  end;
  if not ArgWhole(args[0], 'mouseDown() button', btn) then Exit(CreateNilValue);
  if (btn < 0) or (btn > 2) then
  begin
    RuntimeError('mouseDown() button must be 0..2.');
    Exit(CreateNilValue);
  end;
  Result := CreateBoolean(FMouseBtn[btn]);
end;

function mouseClickedNative(argCount: integer; args: pValue): TValue;
var
  btn: Integer;
begin
  if argCount <> 1 then
  begin
    RuntimeError('mouseClicked() takes 1 argument (button 0=left, 1=right, 2=middle).');
    Exit(CreateNilValue);
  end;
  if not isNumber(args[0]) then
  begin
    RuntimeError('mouseClicked() argument must be a number.');
    Exit(CreateNilValue);
  end;
  if not ArgWhole(args[0], 'mouseClicked() button', btn) then Exit(CreateNilValue);
  if (btn < 0) or (btn > 2) then
  begin
    RuntimeError('mouseClicked() button must be 0..2.');
    Exit(CreateNilValue);
  end;
  Result := CreateBoolean(FMouseBtnClicked[btn]);
end;

// Reads DWM's last-vblank timestamp after DwmFlush and updates
// FLastVBlankDelta / FLastVBlankPhaseMs (see their declarations).
// Uses the game window's top-level form handle so timing follows the
// monitor the window is on, falling back to the desktop-wide query when
// that fails, the same way EventNatives.DisplayRefreshTicks does.
procedure SampleVBlank(qNow, qFreq: Int64);
var
  ti: DWM_TIMING_INFO;
  wnd: HWND;
  frm: TCustomForm;
  period, vb: Int64;
  ok: Boolean;
begin
  FillChar(ti, SizeOf(ti), 0);
  ti.cbSize := SizeOf(ti);
  wnd := 0;
  if (FGameSurface <> nil) and FGameSurface.HandleAllocated then
  begin
    frm := GetParentForm(FGameSurface);
    if (frm <> nil) and frm.HandleAllocated then
      wnd := frm.Handle;
  end;
  ok := (wnd <> 0) and Succeeded(DwmGetCompositionTimingInfo(wnd, ti)) and
        (ti.qpcRefreshPeriod > 0) and (ti.qpcVBlank > 0);
  if not ok then
  begin
    FillChar(ti, SizeOf(ti), 0);
    ti.cbSize := SizeOf(ti);
    ok := Succeeded(DwmGetCompositionTimingInfo(0, ti)) and
          (ti.qpcRefreshPeriod > 0) and (ti.qpcVBlank > 0);
  end;
  if not ok then
  begin
    FLastVBlankDelta := -1;
    FLastComposeDelta := -1;
    Exit;
  end;
  if FLastComposeFrame > 0 then
    FLastComposeDelta := Integer(ti.cFrame - FLastComposeFrame)
  else
    FLastComposeDelta := -1;
  FLastComposeFrame := ti.cFrame;
  period := Int64(ti.qpcRefreshPeriod);
  vb := Int64(ti.qpcVBlank);
  if FLastVBlankQpc > 0 then
    FLastVBlankDelta := (vb - FLastVBlankQpc + period div 2) div period
  else
    FLastVBlankDelta := -1;
  FLastVBlankQpc := vb;
  if qFreq > 0 then
    FLastVBlankPhaseMs := (qNow - vb) * 1000.0 / qFreq;
end;

// Finds the DXGI output (monitor) the game window is on. Cached; looked
// up again only when the window moves to another monitor.
function DxgiOutputForWindow: IDXGIOutput;
var
  mon: HMONITOR;
  adapter: IDXGIAdapter1;
  output: IDXGIOutput;
  desc: TDXGIOutputDesc;
  a, o: UINT;
begin
  Result := nil;
  if (FGameSurface = nil) or not FGameSurface.HandleAllocated then Exit;
  mon := MonitorFromWindow(FGameSurface.Handle, MONITOR_DEFAULTTONEAREST);
  if (FDxgiOutput <> nil) and (mon = FDxgiMonitor) then Exit(FDxgiOutput);
  FDxgiOutput := nil;
  FDxgiMonitor := 0;
  if FDxgiFactory = nil then
    if not Succeeded(CreateDXGIFactory1(IDXGIFactory1, FDxgiFactory)) then
    begin
      FDxgiFactory := nil;
      Exit;
    end;
  a := 0;
  while Succeeded(FDxgiFactory.EnumAdapters1(a, adapter)) do
  begin
    o := 0;
    while Succeeded(adapter.EnumOutputs(o, output)) do
    begin
      if Succeeded(output.GetDesc(desc)) and (desc.Monitor = mon) then
      begin
        FDxgiOutput := output;
        FDxgiMonitor := mon;
        Exit(output);
      end;
      Inc(o);
    end;
    Inc(a);
  end;
end;

function presentNative(argCount: integer; args: pValue): TValue;
var
  Temp: TPixelBuffer;
  qFreq, qStart, qMid, qGdiDone, qEnd: Int64;
  gdiFlushAttempts: Integer;
begin
  EnsureBackBuffer;
  if Assigned(CanvasPresentHook) then
  begin
    CanvasPresentHook;
    if VM.RuntimeErrorStr <> '' then Exit(CreateNilValue);
  end;
  // Swap buffers: promote back buffer to front, reuse old front as new back.
  if FFrontBuffer = nil then
  begin
    FFrontBuffer := TPixelBuffer.Create(FBackBuffer.Width, FBackBuffer.Height);
  end;
  Temp := FFrontBuffer;
  FFrontBuffer := FBackBuffer;
  FBackBuffer := Temp;
  // Ensure new back buffer matches dimensions and is cleared
  if (FBackBuffer.Width <> FFrontBuffer.Width) or
     (FBackBuffer.Height <> FFrontBuffer.Height) then
    FBackBuffer.SetSize(FFrontBuffer.Width, FFrontBuffer.Height);
  FBackBuffer.Clear;
  FHasFrontFrame := True;
  Inc(FPresentCount);
  // Present through the real WM_PAINT protocol rather than blitting a
  // raw GetDC. The old direct-DC + ValidateRect path bypassed the
  // update tracking DWM uses to decide what to recompose; the
  // compositor could then apply our updates PARTIALLY — visible as
  // nested outline "trails" of recent frames behind fast-moving
  // shapes, especially at larger window sizes and after resizes.
  // InvalidateRect + UpdateWindow delivers the frame synchronously
  // through BeginPaint/EndPaint (WMPaint blits FFrontBuffer scaled),
  // which marks the update complete atomically for the compositor.
  // TEMPORARY diagnostic split-timing:
  // measure the GDI
  // redraw phase separately from the GdiFlush+DwmFlush wait phase, so
  // a script can tell which one is costing time when dt jitter shows up.
  QueryPerformanceFrequency(qFreq);
  QueryPerformanceCounter(qStart);
  if (FGameSurface <> nil) and FGameSurface.HandleAllocated then
  begin
    InvalidateRect(FGameSurface.Handle, nil, False);
    UpdateWindow(FGameSurface.Handle);
  end;
  QueryPerformanceCounter(qMid);
  // Drain the thread's GDI batch so the paint above is fully on the
  // redirection surface before we wait on composition — without this
  // the DwmFlush below can wait out a pass that samples the PREVIOUS
  // frame (skips/judder on fast-moving objects). GdiFlush is cheap
  // when there's nothing left to flush, so — rather than just
  // recording a False result for diagnostics and moving on regardless
  // — retry a bounded few times when it reports the batch wasn't
  // fully flushed, actually acting on the result instead of only
  // observing it. FLastGdiFlushOk still reflects the final outcome,
  // exposed via presentGdiFlushFailed().
  FLastGdiFlushOk := GdiFlush;
  gdiFlushAttempts := 1;
  while (not FLastGdiFlushOk) and (gdiFlushAttempts < 3) do
  begin
    FLastGdiFlushOk := GdiFlush;
    Inc(gdiFlushAttempts);
  end;
  QueryPerformanceCounter(qGdiDone);
  // Headless (no host control, e.g. TryRepro / golden-image tests): there
  // is nothing to composite, so don't wait on DWM — a test that presents
  // in a loop would otherwise be paced to the monitor refresh rate.
  if FGameSurface = nil then
  begin
    FLastDwmFlushResult := 0;
    Exit(CreateNilValue);
  end;
  // Pace presentation to the display. See FPresentWaitVBlank for the
  // vblank experiment; DwmFlush is the default and the fallback.
  if FPresentWaitVBlank and (DxgiOutputForWindow <> nil) and
     Succeeded(FDxgiOutput.WaitForVBlank) then
    FLastDwmFlushResult := 0
  else
    FLastDwmFlushResult := DwmFlush;
  if FLastDwmFlushResult <> 0 then
  begin
    // DwmFlush did not report a successful wait. This is the only
    // pacing mechanism this engine relies on for vsync — if it's ever
    // genuinely failing (not just observed for diagnostics, see
    // presentFlushFailed()), leaving the loop to run completely
    // unthrottled would peg a CPU core and produce a near-zero dt.
    // Fall back to a short sleep so a persistent failure degrades to
    // a slow, bounded loop instead of a runaway spin. Not a
    // substitute for real vsync — just a floor.
    Sleep(1);
  end;
  QueryPerformanceCounter(qEnd);
  if qFreq > 0 then
  begin
    FLastPresentFlushMs := (qEnd - qMid) * 1000.0 / qFreq;
    FLastPresentGdiMs := (qMid - qStart) * 1000.0 / qFreq;
    FLastPresentGdiFlushMs := (qGdiDone - qMid) * 1000.0 / qFreq;
    FLastPresentWaitMs := (qEnd - qGdiDone) * 1000.0 / qFreq;
  end;
  SampleVBlank(qEnd, qFreq);
  Result := CreateNilValue;
end;

// TEMPORARY diagnostic natives
// — return the last present() call's two phase timings in
// milliseconds: presentGdiMs() is InvalidateRect+UpdateWindow (synchronous
// WM_PAINT delivery), presentFlushMs() is GdiFlush+DwmFlush (the vsync wait).
function presentGdiMsNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(FLastPresentGdiMs);
end;

function presentFlushMsNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(FLastPresentFlushMs);
end;

// The two parts of presentFlushMs(): GdiFlush, then the display wait.
function presentGdiFlushMsNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(FLastPresentGdiFlushMs);
end;

function presentWaitMsNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(FLastPresentWaitMs);
end;

// TEMPORARY diagnostic natives:
// presentFlushResult() returns the raw HRESULT DwmFlush returned on the
// last present() call (0 = S_OK = success); presentFlushFailed() is the
// convenience boolean (True when the result was NOT S_OK, i.e. DwmFlush
// did not report a successful wait for that frame).
function presentFlushResultNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(FLastDwmFlushResult);
end;

function presentFlushFailedNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateBoolean(FLastDwmFlushResult <> 0);
end;

// TEMPORARY diagnostic native:
// True when the last present() call's GdiFlush returned False, i.e. the
// thread's GDI batch was NOT fully flushed before DwmFlush waited —
// per the comment at GdiFlush's call site, this is a documented
// mechanism for DwmFlush sampling a stale/partial frame.
function presentGdiFlushFailedNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateBoolean(not FLastGdiFlushOk);
end;

// Diagnostic natives for the vblank sample taken after each present()'s
// DwmFlush (see FLastVBlankDelta). presentVBlankDelta(): whole refreshes
// since the previous present (1 = clean, 0 = dropped frame, 2+ =
// repeated frame, -1 = unavailable). presentVBlankPhaseMs(): ms from
// that vblank to DwmFlush returning.
function presentVBlankDeltaNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(FLastVBlankDelta);
end;

function presentVBlankPhaseMsNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(FLastVBlankPhaseMs);
end;

// presentComposeDelta(): DWM composition passes since the previous
// present() (see FLastComposeDelta). -1 = unavailable.
function presentComposeDeltaNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(FLastComposeDelta);
end;

// setPresentWait("dwm" | "vblank") — EXPERIMENT, see FPresentWaitVBlank.
// presentWaitMode() — "dwm", "vblank", or "vblank-unavailable" when
// vblank was asked for but no DXGI output was found for the window (in
// which case present() is using DwmFlush).
function setPresentWaitNative(argCount: integer; args: pValue): TValue;
var
  mode: string;
begin
  Result := CreateNilValue;
  if (argCount <> 1) or not isString(args[0]) then
  begin
    RuntimeError('setPresentWait() takes 1 string argument: "dwm" or "vblank".');
    Exit;
  end;
  mode := LowerCase(string(AsAnsiString(args[0])));
  if mode = 'dwm' then
    FPresentWaitVBlank := False
  else if mode = 'vblank' then
    FPresentWaitVBlank := True
  else
    RuntimeError('setPresentWait() mode must be "dwm" or "vblank".');
end;

function presentWaitModeNative(argCount: integer; args: pValue): TValue;
begin
  if not FPresentWaitVBlank then
    Result := CreateStringValue('dwm')
  else if DxgiOutputForWindow <> nil then
    Result := CreateStringValue('vblank')
  else
    Result := CreateStringValue('vblank-unavailable');
end;

procedure RegisterCanvasNatives;
begin
  // Each run starts on the original DwmFlush path.
  FPresentWaitVBlank := False;
  FPresentCount := 0;
  FLastVBlankQpc := 0;
  FLastVBlankDelta := -1;
  FLastComposeFrame := 0;
  FLastComposeDelta := -1;
  ClearAllKeyState;
  defineNative('canvasWidth', canvasWidthNative, 0);
  defineNative('canvasHeight', canvasHeightNative, 0);
  defineNative('setCanvasSize', setCanvasSizeNative, 2);
  defineNative('present', presentNative, 0);
  defineNative('presentGdiMs', presentGdiMsNative, 0);
  defineNative('presentFlushMs', presentFlushMsNative, 0);
  defineNative('presentGdiFlushMs', presentGdiFlushMsNative, 0);
  defineNative('presentWaitMs', presentWaitMsNative, 0);
  defineNative('presentFlushResult', presentFlushResultNative, 0);
  defineNative('presentFlushFailed', presentFlushFailedNative, 0);
  defineNative('presentGdiFlushFailed', presentGdiFlushFailedNative, 0);
  defineNative('presentVBlankDelta', presentVBlankDeltaNative, 0);
  defineNative('presentVBlankPhaseMs', presentVBlankPhaseMsNative, 0);
  defineNative('presentComposeDelta', presentComposeDeltaNative, 0);
  defineNative('setPresentWait', setPresentWaitNative, 1);
  defineNative('presentWaitMode', presentWaitModeNative, 0);
  defineNative('keyHeld', keyHeldNative, 1);
  defineNative('keyPressed', keyPressedNative, 1);
  defineNative('mouseX', mouseXNative, 0);
  defineNative('mouseY', mouseYNative, 0);
  defineNative('mouseDown', mouseDownNative, 1);
  defineNative('mouseClicked', mouseClickedNative, 1);
  // Drawing, images and tilemaps.
  RegisterGfxNatives;
end;

// -- Public accessors --------------------------------------------------
// Thin wrappers around the internal state used by the canvas natives.
// Kept here so host-side add-ons (e.g. LoxWidgets) don't have to reach
// into implementation-section variables. All accessors are safe to call
// before InitCanvas: they either return sensible defaults (0, False,
// nil) or, in CanvasEnsureRenderTarget's case, lazily create the back
// buffer so the caller can draw immediately after startup.

function CanvasLogicalWidth: Integer;
begin
  Result := LOGICAL_W;
end;

function CanvasLogicalHeight: Integer;
begin
  Result := LOGICAL_H;
end;

function CanvasEnsureBackBuffer: TPixelBuffer;
begin
  // Same setup as CanvasEnsureRenderTarget, but returns the back
  // buffer explicitly — does not touch or observe FRenderTarget, so
  // the script-selected render target is preserved.
  EnsureBackBuffer;
  Result := FBackBuffer;
end;

function CanvasPresentCount: Int64;
begin
  Result := FPresentCount;
end;

function CanvasMouseLogicalX: Integer;
begin
  Result := FMouseX;
end;

function CanvasMouseLogicalY: Integer;
begin
  Result := FMouseY;
end;

function CanvasMouseButtonHeld(Button: Integer): Boolean;
begin
  if (Button < 0) or (Button > High(FMouseBtn)) then
    Result := False
  else
    Result := FMouseBtn[Button];
end;

function CanvasMouseInPlayfield: Boolean;
begin
  Result := FMouseInPlayfield;
end;

function CanvasMouseButtonClickedEdge(Button: Integer): Boolean;
begin
  if (Button < 0) or (Button > High(FMouseBtnClicked)) then
    Result := False
  else
    Result := FMouseBtnClicked[Button];
end;

function CanvasMouseButtonReleasedEdge(Button: Integer): Boolean;
begin
  if (Button < 0) or (Button > High(FMouseBtnReleased)) then
    Result := False
  else
    Result := FMouseBtnReleased[Button];
end;

function CanvasKeyPressedEdge(const KeyName: string): Boolean;
var
  pressed: Boolean;
begin
  pressed := False;
  if FKeysPressed <> nil then
    FKeysPressed.TryGetValue(KeyName, pressed);
  Result := pressed;
end;

function CanvasTypedChars: string;
begin
  Result := FTypedChars;
end;

end.
