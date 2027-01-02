unit GfxNatives;

// Script-facing drawing API for the Suto graphics engine.
//
// LoxCanvas owns the window, the back/front buffers, present() and input.
// This unit owns everything a script draws with:
//   - draw state: pen colour, global alpha, blend mode, tint, camera,
//     clip rectangle and the current target (canvas or an image);
//   - primitives and text, through GfxRaster / GfxText;
//   - Image objects (sprites, render targets, PNGs) and Tilemap objects.
//
// Images and tilemaps are native objects collected by the GC; there are
// no handles to free. An image can be held by several owners at once
// (its script wrapper, tilemaps, the current target), so TGfxImage is
// reference-counted and freed when the last owner lets go.
//
// Colour numbers: 0..0xFFFFFF is an opaque 0xRRGGBB; a non-zero top byte
// makes it 0xAARRGGBB; any negative number is fully transparent.

interface

uses
  Winapi.Windows, Suto, GfxCore;   // Suto after Windows: GetObject is Suto's

// Registers the drawing natives and the Image/Tilemap classes, and resets
// the draw state. Called by LoxCanvas.RegisterCanvasNatives.
procedure RegisterGfxNatives;

// The canvas size changed: drop the clip rectangle and target the canvas.
procedure GfxCanvasResized;

implementation

{$POINTERMATH ON}

uses
  System.SysUtils, System.Math, System.IOUtils,
  System.Generics.Collections, Vcl.Graphics, Vcl.Imaging.pngimage,
  GfxRaster, GfxText, GfxSystemFont, LoxCanvas, ImportNatives, NativeRegistry;

const
  OPAQUE_ALPHA = $FF000000;
  OPAQUE_WHITE = $FFFFFFFF;

type
  // An image, or a region of one. A region shares its root's pixels (Buf)
  // and keeps the root alive; (RX, RY, W, H) is its rectangle in Buf.
  TGfxImage = class
  private
    FOpaque: Boolean;
    FOpaqueStamp: Integer;       // root Version when FOpaque was computed
    FTracked: NativeInt;         // root only: bytes given to TrackNativeMemory
  public
    Buf: TPixelBuffer;           // owned by the root image
    Parent: TGfxImage;           // root image of a region (one reference), or nil
    RX, RY, W, H: Integer;
    Version: Integer;            // root only: bumped on every write
    RefCount: Integer;
    Wrapper: pObjNativeObject;   // live script wrapper, or nil
    constructor Create(AW, AH: Integer);
    constructor CreateRegion(Src: TGfxImage; X, Y, AW, AH: Integer);
    destructor Destroy; override;
    function Root: TGfxImage; inline;
    procedure Changed; inline;    // pixels written: opacity unknown again
    function Opaque: Boolean;     // every pixel of the rectangle has alpha 255
  end;

  TGfxTilemap = class
  public
    Cols, Rows, TileW, TileH: Integer;
    Cells: array of Integer;      // index into Images, -1 = empty
    Images: TList<TGfxImage>;     // distinct tile images, one reference each;
                                  // nil = free slot
    UseCount: TList<Integer>;     // cells showing each image
    Slots: TDictionary<TGfxImage, Integer>;  // image -> index
    FreeSlots: TStack<Integer>;
    constructor Create(ACols, ARows, ATileW, ATileH: Integer);
    destructor Destroy; override;
    // The index to store in a cell for Img (nil: -1). Counts as one use until
    // it is given to DropUse, which lets go of an image nothing shows.
    function AddUse(Img: TGfxImage): Integer;
    procedure DropUse(Idx: Integer);
    procedure SetCell(Cell, Idx: Integer);
    function CellBytes: NativeInt;
  end;

var
  GImageClass: pNativeClassInfo;
  GTilemapClass: pNativeClassInfo;

  // -- Draw state --
  FTargetImage: TGfxImage;      // nil = the canvas back buffer
  FCameraX, FCameraY: Integer;
  FClipActive: Boolean;
  FClipX1, FClipY1, FClipX2, FClipY2: Integer;  // x2/y2 exclusive
  FColorARGB: Cardinal;         // pen colour, straight alpha
  FAlpha: Integer;              // global opacity 0..255
  FBlend: TBlendMode;
  FTint: Cardinal;              // image tint $RRGGBB, $FFFFFF = none
  FPaint: TPaint;               // pen colour with FAlpha/FBlend applied
  FPenPixel: Cardinal;          // premultiplied pen colour

function isNil(v: TValue): Boolean; inline;
begin
  Result := v = CreateNilValue;
end;

{ ---- Images and tilemaps ------------------------------------------------- }

constructor TGfxImage.Create(AW, AH: Integer);
begin
  inherited Create;
  Buf := TPixelBuffer.Create(AW, AH);
  W := AW;
  H := AH;
  FOpaqueStamp := -1;
end;

procedure ImageAddRef(Img: TGfxImage); inline;
begin
  Inc(Img.RefCount);
end;

// A region of Src (itself possibly a region): (X, Y) is relative to Src
// and the rectangle must lie inside it.
constructor TGfxImage.CreateRegion(Src: TGfxImage; X, Y, AW, AH: Integer);
begin
  inherited Create;
  Parent := Src.Root;
  ImageAddRef(Parent);
  Buf := Parent.Buf;
  RX := Src.RX + X;
  RY := Src.RY + Y;
  W := AW;
  H := AH;
  FOpaqueStamp := -1;
end;

procedure ImageRelease(Img: TGfxImage); forward;

destructor TGfxImage.Destroy;
begin
  if Parent <> nil then
    ImageRelease(Parent)
  else
  begin
    Buf.Free;
    if FTracked > 0 then
      TrackNativeMemory(-FTracked);
  end;
  inherited;
end;

function TGfxImage.Root: TGfxImage;
begin
  if Parent <> nil then Result := Parent else Result := Self;
end;

procedure TGfxImage.Changed;
begin
  Inc(Root.Version);
end;

function TGfxImage.Opaque: Boolean;
var
  v: Integer;
begin
  v := Root.Version;
  if FOpaqueStamp <> v then
  begin
    FOpaque := IsRectOpaque(Buf, RX, RY, W, H);
    FOpaqueStamp := v;
  end;
  Result := FOpaque;
end;

procedure ImageRelease(Img: TGfxImage);
begin
  if Img = nil then Exit;
  Dec(Img.RefCount);
  if Img.RefCount <= 0 then
    Img.Free;
end;

constructor TGfxTilemap.Create(ACols, ARows, ATileW, ATileH: Integer);
var
  i: Integer;
begin
  inherited Create;
  Cols := ACols;
  Rows := ARows;
  TileW := ATileW;
  TileH := ATileH;
  SetLength(Cells, Cols * Rows);
  for i := 0 to High(Cells) do
    Cells[i] := -1;
  Images := TList<TGfxImage>.Create;
  UseCount := TList<Integer>.Create;
  Slots := TDictionary<TGfxImage, Integer>.Create;
  FreeSlots := TStack<Integer>.Create;
end;

destructor TGfxTilemap.Destroy;
var
  img: TGfxImage;
begin
  for img in Images do
    ImageRelease(img);
  Images.Free;
  UseCount.Free;
  Slots.Free;
  FreeSlots.Free;
  inherited;
end;

function TGfxTilemap.AddUse(Img: TGfxImage): Integer;
begin
  if Img = nil then Exit(-1);
  if not Slots.TryGetValue(Img, Result) then
  begin
    if FreeSlots.Count > 0 then
    begin
      Result := FreeSlots.Pop;
      Images[Result] := Img;
    end
    else
    begin
      Result := Images.Add(Img);
      UseCount.Add(0);
    end;
    Slots.Add(Img, Result);
    ImageAddRef(Img);
  end;
  UseCount[Result] := UseCount[Result] + 1;
end;

procedure TGfxTilemap.DropUse(Idx: Integer);
var
  img: TGfxImage;
begin
  if Idx < 0 then Exit;
  UseCount[Idx] := UseCount[Idx] - 1;
  if UseCount[Idx] > 0 then Exit;
  img := Images[Idx];
  Images[Idx] := nil;
  Slots.Remove(img);
  FreeSlots.Push(Idx);
  ImageRelease(img);
end;

// Idx comes from AddUse, and the caller still holds that use.
procedure TGfxTilemap.SetCell(Cell, Idx: Integer);
var
  old: Integer;
begin
  old := Cells[Cell];
  if old = Idx then Exit;
  if Idx >= 0 then
    UseCount[Idx] := UseCount[Idx] + 1;
  Cells[Cell] := Idx;
  DropUse(old);
end;

function TGfxTilemap.CellBytes: NativeInt;
begin
  Result := NativeInt(Length(Cells)) * SizeOf(Integer);
end;

// GC sweep of an image wrapper: the script no longer holds it.
procedure ImageDestroy(instance: Pointer);
begin
  TGfxImage(instance).Wrapper := nil;
  ImageRelease(TGfxImage(instance));
end;

procedure TilemapDestroy(instance: Pointer);
begin
  TrackNativeMemory(-TGfxTilemap(instance).CellBytes);
  TGfxTilemap(instance).Free;
end;

// The script value for Img, creating its wrapper (which takes a
// reference) if it has none.
function WrapImage(Img: TGfxImage): TValue;
begin
  if Img.Wrapper = nil then
  begin
    Img.Wrapper := newNativeObject(Img, GImageClass, VM.MemTracker, True);
    ImageAddRef(Img);
    if (Img.Parent = nil) and (Img.FTracked = 0) then
    begin
      Img.FTracked := Img.Buf.PixelCount * SizeOf(Cardinal);
      TrackNativeMemory(Img.FTracked);
    end;
  end;
  Result := CreateObject(pObj(Img.Wrapper));
end;

// A new image owned only by its new wrapper.
function NewImageValue(Img: TGfxImage): TValue;
begin
  Result := WrapImage(Img);
end;

function ValueToImage(v: TValue; out Img: TGfxImage): Boolean;
var
  o: pObjNativeObject;
begin
  Img := nil;
  if not isNativeObject(v) then Exit(False);
  o := pObjNativeObject(GetObject(v));
  if (o^.classInfo <> GImageClass) or (o^.instance = nil) then Exit(False);
  Img := TGfxImage(o^.instance);
  Result := True;
end;

function ArgImage(args: pValue; Idx: Integer; const Name: string;
  out Img: TGfxImage): Boolean;
begin
  Result := ValueToImage(args[Idx], Img);
  if not Result then
    RuntimeError(Name + '() argument ' + IntToStr(Idx + 1) + ' must be an Image.');
end;

function ArgTilemap(args: pValue; Idx: Integer; const Name: string;
  out Map: TGfxTilemap): Boolean;
var
  o: pObjNativeObject;
begin
  Result := False;
  Map := nil;
  if isNativeObject(args[Idx]) then
  begin
    o := pObjNativeObject(GetObject(args[Idx]));
    if (o^.classInfo = GTilemapClass) and (o^.instance <> nil) then
    begin
      Map := TGfxTilemap(o^.instance);
      Exit(True);
    end;
  end;
  RuntimeError(Name + '() argument ' + IntToStr(Idx + 1) + ' must be a Tilemap.');
end;

{ ---- Draw state ----------------------------------------------------------- }

procedure RebuildPaint;
begin
  FPaint := MakePaint(FColorARGB, FAlpha, FBlend);
  FPenPixel := Premultiply(FColorARGB);
end;

procedure ResetDrawState;
begin
  FColorARGB := OPAQUE_WHITE;
  FAlpha := 255;
  FBlend := bmNormal;
  FTint := $FFFFFF;
  RebuildPaint;
end;

procedure SetTargetImage(Img: TGfxImage);
begin
  if Img = FTargetImage then Exit;
  if Img <> nil then ImageAddRef(Img);
  ImageRelease(FTargetImage);
  FTargetImage := Img;
  FClipActive := False;
end;

procedure GfxCanvasResized;
begin
  FClipActive := False;
end;

function TargetBuf: TPixelBuffer; inline;
begin
  if FTargetImage <> nil then
    Result := FTargetImage.Buf
  else
    Result := CanvasEnsureBackBuffer;
end;

// The current target with the current clip rectangle. Every draw goes
// through here, which also marks an image target as changed.
function CurRaster: TRaster;
begin
  Result := RasterFor(TargetBuf);
  if FClipActive then
    ClipRaster(Result, FClipX1, FClipY1, FClipX2 - FClipX1, FClipY2 - FClipY1);
  if FTargetImage <> nil then
    FTargetImage.Changed;
end;

function CurBlit: TBlit; inline;
begin
  Result := MakeBlit(FAlpha, FTint, FBlend);
end;

{ ---- Argument helpers ------------------------------------------------------ }

// Script text as a Delphi string. It is UTF-8, which string(S) would misread.
function WideText(const S: AnsiString): string;
begin
  Result := Utf8BytesToWide(PAnsiChar(S), Length(S));
end;

function NumArgs(args: pValue; First, Count: Integer): Boolean;
var
  i: Integer;
begin
  for i := First to First + Count - 1 do
    if not isNumber(args[i]) then Exit(False);
  Result := True;
end;

function ValueToARGB(v: TValue; out ARGB: Cardinal): Boolean;
var
  n: Double;
begin
  ARGB := 0;
  if not isNumber(v) then Exit(False);
  n := GetNumber(v);
  // nan would reach Trunc below and give an arbitrary colour.
  if IsNan(n) then Exit(False);
  if n < 0 then Exit(True);
  if n > 4294967295.0 then Exit(False);
  ARGB := Cardinal(Trunc(n));
  if ARGB <= $FFFFFF then ARGB := ARGB or OPAQUE_ALPHA;
  Result := True;
end;

// A straight-alpha ARGB colour as a script colour number (the inverse of
// ValueToARGB): opaque -> 0xRRGGBB, transparent -> -1, else 0xAARRGGBB.
function ARGBToValue(ARGB: Cardinal): TValue;
begin
  if ARGB shr 24 = 255 then
    Result := CreateNumber(ARGB and $FFFFFF)
  else if ARGB shr 24 = 0 then
    Result := CreateNumber(-1)
  else
    Result := CreateNumber(ARGB);
end;

function ArgColor(args: pValue; Idx: Integer; const Name: string;
  out ARGB: Cardinal): Boolean;
begin
  Result := ValueToARGB(args[Idx], ARGB);
  if not Result then
    RuntimeError(Name + '() color must be a number (0xRRGGBB or 0xAARRGGBB), got ' +
      ValueToStr(args[Idx]) + '.');
end;

// Paint for one call: the optional colour argument args[Idx], when
// present, replaces the pen colour for this call only.
function ArgPaint(argCount, Idx: Integer; args: pValue; const Name: string;
  out P: TPaint): Boolean;
var
  c: Cardinal;
begin
  if argCount <= Idx then
  begin
    P := FPaint;
    Exit(True);
  end;
  if not ArgColor(args, Idx, Name, c) then Exit(False);
  P := MakePaint(c, FAlpha, FBlend);
  Result := True;
end;

function Plural(N: Integer): string;
begin
  if N = 1 then Result := '' else Result := 's';
end;

function CheckArgs(argCount, Min, Max: Integer; const Name, Usage: string): Boolean;
begin
  Result := (argCount >= Min) and (argCount <= Max);
  if not Result then
    if Min = Max then
      RuntimeError(Format('%s() takes %d argument%s (%s).',
        [Name, Min, Plural(Min), Usage]))
    else
      RuntimeError(Format('%s() takes %d to %d arguments (%s).', [Name, Min, Max, Usage]));
end;

function ArgNums(args: pValue; First, Count: Integer; const Name: string): Boolean;
begin
  Result := NumArgs(args, First, Count);
  if not Result then
    RuntimeError(Name + '() arguments must be numbers.');
end;

// Whole numbers args[First..]: cells, frames and sizes, where a fraction is
// more likely a mistake. Labels names them, for the error: 'col,row'.
function ArgWholes(args: pValue; First: Integer; const Name, Labels: string;
  out N: array of Integer): Boolean;
var
  i: Integer;
  d: Double;
begin
  if not ArgNums(args, First, Length(N), Name) then Exit(False);
  for i := 0 to High(N) do
  begin
    d := GetNumber(args[First + i]);
    if IsNan(d) or IsInfinite(d) or (Frac(d) <> 0) then
      Exit(ArgWhole(args[First + i], Name + '() ' + Labels.Split([','])[i], N[i]));
    N[i] := AsInteger(args[First + i]);
  end;
  Result := True;
end;

// The pixel (args[0], args[1]) to read or write. Games move things by parts of
// a pixel, so a fraction rounds down: -0.5 is outside, not pixel 0.
function ArgPixel(args: pValue; const Name: string; out X, Y: Integer): Boolean;

  function Pixel(v: TValue): Integer;
  begin
    Result := Floor(EnsureRange(GetNumber(v), Low(Integer), High(Integer)));
  end;

begin
  if not ArgNums(args, 0, 2, Name) then Exit(False);
  Result := not (IsNan(GetNumber(args[0])) or IsNan(GetNumber(args[1])));
  if Result then
  begin
    X := Pixel(args[0]);
    Y := Pixel(args[1]);
  end
  else
    RuntimeError(Name + '() x and y must be numbers, got nan.');
end;

// The characters of a UTF-8 string, as code points.
function TextChars(const S: AnsiString): TArray<Cardinal>;
var
  i, n: Integer;
  w: string;
begin
  w := WideText(S);
  SetLength(Result, Length(w));
  n := 0;
  i := 1;
  while i <= Length(w) do
  begin
    Result[n] := Ord(w[i]);
    if (Result[n] shr 10 = $D800 shr 10) and (i < Length(w)) and
       (Ord(w[i + 1]) shr 10 = $DC00 shr 10) then
    begin
      Inc(i);
      Result[n] := $10000 + (Result[n] - $D800) shl 10 + (Ord(w[i]) - $DC00);
    end;
    Inc(n);
    Inc(i);
  end;
  SetLength(Result, n);
end;

function CharText(C: Cardinal): string;
begin
  if C < $10000 then
    Result := Char(C)
  else
    Result := Char($D800 + (C - $10000) shr 10) + Char($DC00 + (C - $10000) and $3FF);
end;

// A text scale: whole, 1..MAX_TEXT_SCALE (nan is 1). Larger scales
// overflowed the layout maths: measureText("abc", 1e308) gave 0.
const
  MAX_TEXT_SCALE = 256;
  MAX_FONT_GAP = 8192.0;     // createFont()'s spacing options, in pixels
  MAX_TEXT_SIZE = 1e6;       // the "width" and "lineHeight" options, in pixels

function TextScale(d: Double): Integer;
begin
  if IsNan(d) or (d < 1) then Result := 1
  else if d > MAX_TEXT_SCALE then Result := MAX_TEXT_SCALE
  else Result := Trunc(d);
end;

function ArgString(args: pValue; Idx: Integer; const Name: string;
  out S: AnsiString): Boolean;
begin
  Result := isString(args[Idx]);
  if Result then
    S := ObjStringToAnsiString(pObjString(GetObject(args[Idx])))
  else
    RuntimeError(Name + '() argument ' + IntToStr(Idx + 1) + ' must be a string.');
end;

// Bitmap fonts are indexed by one byte per glyph. Suto strings are UTF-8, so
// text is decoded to code points and mapped onto that byte index: code points
// 0..255 (ASCII and Latin-1) select the glyph with that number, anything else
// becomes '?'. ASCII text is returned untouched.
function Utf8ToGlyphBytes(const U: AnsiString): AnsiString;
var
  i, n: Integer;
  ascii: Boolean;
  w: string;
  c: Integer;
begin
  ascii := True;
  for i := 1 to Length(U) do
    if Ord(U[i]) >= 128 then
    begin
      ascii := False;
      Break;
    end;
  if ascii then Exit(U);
  w := Utf8BytesToWide(PAnsiChar(U), Length(U));
  SetLength(Result, Length(w));
  n := 0;
  i := 1;
  while i <= Length(w) do
  begin
    c := Ord(w[i]);
    if (c >= $D800) and (c <= $DBFF) and (i < Length(w)) then
    begin
      c := $10000;                 // surrogate pair: one code point, no glyph
      Inc(i);
    end;
    Inc(n);
    if c < 256 then Result[n] := AnsiChar(c) else Result[n] := '?';
    Inc(i);
  end;
  SetLength(Result, n);
end;

// Like ArgString, but for text that will be drawn or measured with a font.
function ArgGlyphString(args: pValue; Idx: Integer; const Name: string;
  out S: AnsiString): Boolean;
begin
  Result := ArgString(args, Idx, Name, S);
  if Result then S := Utf8ToGlyphBytes(S);
end;
// Integer-coordinate primitives: NumCoords numbers, then an optional
// colour. The first NumXY coordinates are x/y pairs and get the camera.
function PrimArgs(argCount: Integer; args: pValue; const Name, Usage: string;
  NumCoords, NumXY: Integer; out C: array of Integer; out P: TPaint): Boolean;
var
  i: Integer;
begin
  Result := False;
  if not CheckArgs(argCount, NumCoords, NumCoords + 1, Name, Usage + ' [, color]') then Exit;
  if not ArgNums(args, 0, NumCoords, Name) then Exit;
  if not ArgPaint(argCount, NumCoords, args, Name, P) then Exit;
  for i := 0 to NumCoords - 1 do
  begin
    C[i] := AsInteger(args[i]);
    if i < NumXY then
      if Odd(i) then C[i] := EnsureRange(Int64(C[i]) - FCameraY, Low(Integer), High(Integer))
      else C[i] := EnsureRange(Int64(C[i]) - FCameraX, Low(Integer), High(Integer));
  end;
  Result := True;
end;

// Float-coordinate (antialiased) primitives.
function PrimArgsF(argCount: Integer; args: pValue; const Name, Usage: string;
  NumCoords: Integer; out C: array of Single; out P: TPaint): Boolean;
var
  i: Integer;
begin
  Result := False;
  if not CheckArgs(argCount, NumCoords, NumCoords + 1, Name, Usage + ' [, color]') then Exit;
  if not ArgNums(args, 0, NumCoords, Name) then Exit;
  if not ArgPaint(argCount, NumCoords, args, Name, P) then Exit;
  for i := 0 to NumCoords - 1 do
    if Odd(i) then C[i] := GetNumber(args[i]) - FCameraY
    else C[i] := GetNumber(args[i]) - FCameraX;
  Result := True;
end;

// floor(A / B) for B > 0 (div truncates toward zero).
function FloorDiv(A, B: Integer): Integer; inline;
begin
  Result := A div B;
  if (A < 0) and (A mod B <> 0) then
    Dec(Result);
end;

{ ---- Draw state natives ---------------------------------------------------- }

function ArgChannels(argCount: integer; args: pValue; const Name: string;
  out ch: array of Integer): Boolean;
var
  i: Integer;
begin
  Result := False;
  if not ArgNums(args, 0, argCount, Name) then Exit;
  for i := 0 to argCount - 1 do
  begin
    // Fractions truncate (rgb(255 * t, ...) is the usual shape), but nan
    // would quietly become 0: rgb(0/0, 1, 1) gave 257.
    if IsNan(GetNumber(args[i])) then ch[i] := -1 else ch[i] := AsInteger(args[i]);
    if (ch[i] < 0) or (ch[i] > 255) then
    begin
      RuntimeError(Name + '() values must be in the range 0..255.');
      Exit;
    end;
  end;
  Result := True;
end;

// clearCanvas() clears the target to transparent black; clearCanvas(color)
// and clearCanvas(r, g, b) fill it. A plain store: the clip rectangle,
// global alpha and blend mode don't apply.
function clearCanvasNative(argCount: integer; args: pValue): TValue;
var
  c: Cardinal;
  buf: TPixelBuffer;
  ch: array[0..2] of Integer;
begin
  Result := CreateNilValue;
  buf := TargetBuf;
  if FTargetImage <> nil then FTargetImage.Changed;
  case argCount of
    0: buf.Clear;
    1: if ArgColor(args, 0, 'clearCanvas', c) then buf.Clear(Premultiply(c));
    3:
      if ArgChannels(3, args, 'clearCanvas', ch) then
        buf.Clear(Cardinal(ch[0] shl 16) or Cardinal(ch[1] shl 8) or Cardinal(ch[2]) or
          OPAQUE_ALPHA);
  else
    RuntimeError('clearCanvas() takes 0, 1 or 3 arguments ([color] or r, g, b).');
  end;
end;

// setColor(color) | setColor(r, g, b) | setColor(r, g, b, a)
function setColorNative(argCount: integer; args: pValue): TValue;
var
  ch: array[0..3] of Integer;
  c: Cardinal;
begin
  Result := CreateNilValue;
  if argCount = 1 then
  begin
    if not ArgColor(args, 0, 'setColor', c) then Exit;
    FColorARGB := c;
  end
  else
  begin
    if not CheckArgs(argCount, 3, 4, 'setColor', 'color, or r, g, b [, a]') then Exit;
    ch[3] := 255;
    if not ArgChannels(argCount, args, 'setColor', ch) then Exit;
    FColorARGB := Cardinal(ch[3] shl 24) or Cardinal(ch[0] shl 16) or
      Cardinal(ch[1] shl 8) or Cardinal(ch[2]);
  end;
  RebuildPaint;
end;

// rgb(r, g, b) -> 0xRRGGBB
function rgbNative(argCount: integer; args: pValue): TValue;
var
  ch: array[0..2] of Integer;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 3, 3, 'rgb', 'r, g, b') then Exit;
  if ArgChannels(3, args, 'rgb', ch) then
    Result := CreateNumber(ch[0] * 65536 + ch[1] * 256 + ch[2]);
end;

// rgba(r, g, b, a) -> 0xAARRGGBB; alpha 0 gives -1 (fully transparent).
function rgbaNative(argCount: integer; args: pValue): TValue;
var
  ch: array[0..3] of Integer;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 4, 4, 'rgba', 'r, g, b, a') then Exit;
  if not ArgChannels(4, args, 'rgba', ch) then Exit;
  if ch[3] = 0 then
    Result := CreateNumber(-1)
  else
    Result := CreateNumber(ch[3] * 16777216.0 + ch[0] * 65536 + ch[1] * 256 + ch[2]);
end;

function setAlphaNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 1, 1, 'setAlpha', 'alpha 0..255') then Exit;
  if not ArgNums(args, 0, 1, 'setAlpha') then Exit;
  // Out-of-range alphas clamp, but nan would quietly make drawing invisible.
  if IsNan(GetNumber(args[0])) then
  begin
    RuntimeError('setAlpha() alpha must be a number 0..255, got nan.');
    Exit;
  end;
  FAlpha := EnsureRange(AsInteger(args[0]), 0, 255);
  RebuildPaint;
end;

function setBlendModeNative(argCount: integer; args: pValue): TValue;
var
  s: AnsiString;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 1, 1, 'setBlendMode', '"normal", "add" or "multiply"') then Exit;
  if not ArgString(args, 0, 'setBlendMode', s) then Exit;
  if s = 'normal' then FBlend := bmNormal
  else if s = 'add' then FBlend := bmAdd
  else if s = 'multiply' then FBlend := bmMultiply
  else
  begin
    RuntimeError('setBlendMode() mode must be "normal", "add" or "multiply".');
    Exit;
  end;
  RebuildPaint;
end;

function setTintNative(argCount: integer; args: pValue): TValue;
var
  c: Cardinal;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 0, 1, 'setTint', '[color]') then Exit;
  if argCount = 0 then
    FTint := $FFFFFF
  else if ArgColor(args, 0, 'setTint', c) then
    FTint := c and $FFFFFF;
end;

function resetDrawStateNative(argCount: integer; args: pValue): TValue;
begin
  ResetDrawState;
  Result := CreateNilValue;
end;

function setCameraNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 2, 2, 'setCamera', 'x, y') then Exit;
  if not ArgNums(args, 0, 2, 'setCamera') then Exit;
  FCameraX := AsInteger(args[0]);
  FCameraY := AsInteger(args[1]);
end;

// setClipRect(x, y, w, h): target pixels (no camera), clamped to the
// target. Reset by clearClipRect(), setTarget() and setCanvasSize().
//
// Bounds checks in this unit subtract rather than add: x + w can pass 2^31 and
// come out negative, which let rectangles outside an image through.
function setClipRectNative(argCount: integer; args: pValue): TValue;
var
  buf: TPixelBuffer;
  x, y, w, h: Integer;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 4, 4, 'setClipRect', 'x, y, w, h') then Exit;
  if not ArgNums(args, 0, 4, 'setClipRect') then Exit;
  buf := TargetBuf;
  x := AsInteger(args[0]);
  y := AsInteger(args[1]);
  w := AsInteger(args[2]);
  h := AsInteger(args[3]);
  if (x < 0) and (w > 0) then begin w := w + x; x := 0; end;
  if (y < 0) and (h > 0) then begin h := h + y; y := 0; end;
  if w > buf.Width - x then w := buf.Width - x;
  if h > buf.Height - y then h := buf.Height - y;
  if (w <= 0) or (h <= 0) then
  begin
    FClipX1 := 0; FClipY1 := 0; FClipX2 := 0; FClipY2 := 0;
  end
  else
  begin
    FClipX1 := x; FClipY1 := y; FClipX2 := x + w; FClipY2 := y + h;
  end;
  FClipActive := True;
end;

function clearClipRectNative(argCount: integer; args: pValue): TValue;
begin
  FClipActive := False;
  Result := CreateNilValue;
end;

// getPixel(x, y) -> the target's visible colour 0xRRGGBB (alpha
// dropped), or -1 outside it. Target pixels, no camera.
function getPixelNative(argCount: integer; args: pValue): TValue;
var
  buf: TPixelBuffer;
  x, y: Integer;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 2, 2, 'getPixel', 'x, y') then Exit;
  if not ArgPixel(args, 'getPixel', x, y) then Exit;
  buf := TargetBuf;
  if (x < 0) or (y < 0) or (x >= buf.Width) or (y >= buf.Height) then
    Exit(CreateNumber(-1));
  Result := CreateNumber(PCardinal(buf.ScanLine[y])[x] and $00FFFFFF);
end;

// canvasHash() -> 32-bit FNV-1a over the R, G, B bytes of the target,
// row-major (alpha ignored). For golden-image tests: call before
// present(), which clears the canvas.
function canvasHashNative(argCount: integer; args: pValue): TValue;
var
  buf: TPixelBuffer;
  p, e: PCardinal;
  h, px: Cardinal;
begin
  buf := TargetBuf;
  {$IFOPT Q+}{$DEFINE GFXHASH_Q_ON}{$Q-}{$ENDIF}
  h := 2166136261;
  p := PCardinal(buf.Bits);
  e := p + buf.PixelCount;
  while p < e do
  begin
    px := p^;
    h := (h xor (px and $FF)) * 16777619;
    h := (h xor ((px shr 8) and $FF)) * 16777619;
    h := (h xor ((px shr 16) and $FF)) * 16777619;
    Inc(p);
  end;
  {$IFDEF GFXHASH_Q_ON}{$Q+}{$UNDEF GFXHASH_Q_ON}{$ENDIF}
  Result := CreateNumber(h);
end;

procedure SaveBufferPNG(Buf: TPixelBuffer; const Path: string; KeepAlpha: Boolean);
var
  png: TPngImage;
  bmp24: Vcl.Graphics.TBitmap;
  info: TBitmapInfo;
  x, y: Integer;
  src: PCardinal;
  alpha: PByteArray;
  px: Cardinal;
begin
  bmp24 := Vcl.Graphics.TBitmap.Create;
  try
    bmp24.PixelFormat := pf24bit;
    bmp24.SetSize(Buf.Width, Buf.Height);
    MakeTopDownBitmapInfo(Buf.Width, Buf.Height, info);
    if KeepAlpha then
    begin
      // Straight-alpha colours for the PNG, then its alpha channel below.
      png := TPngImage.CreateBlank(COLOR_RGBALPHA, 8, Buf.Width, Buf.Height);
      try
        for y := 0 to Buf.Height - 1 do
        begin
          src := Buf.ScanLine[y];
          alpha := png.AlphaScanline[y];
          for x := 0 to Buf.Width - 1 do
          begin
            px := Unpremultiply(src[x]);
            png.Pixels[x, y] := RGB((px shr 16) and $FF, (px shr 8) and $FF, px and $FF);
            alpha[x] := px shr 24;
          end;
        end;
        png.SaveToFile(Path);
      finally
        png.Free;
      end;
      Exit;
    end;
    SetDIBitsToDevice(bmp24.Canvas.Handle, 0, 0, Buf.Width, Buf.Height,
      0, 0, 0, Buf.Height, Buf.Bits, info, DIB_RGB_COLORS);
    png := TPngImage.Create;
    try
      png.Assign(bmp24);
      png.SaveToFile(Path);
    finally
      png.Free;
    end;
  finally
    bmp24.Free;
  end;
end;

// saveCanvasPNG(path): the target as an opaque PNG (screenshots). Call
// before present(). Relative paths resolve against the script's folder.
function saveCanvasPNGNative(argCount: integer; args: pValue): TValue;
var
  path: string;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 1, 1, 'saveCanvasPNG', 'path') then Exit;
  if not ArgPath(args[0], 'saveCanvasPNG', path) then Exit;
  path := ResolveScriptRelativePath(path);
  try
    SaveBufferPNG(TargetBuf, path, False);
  except
    on E: Exception do
      RuntimeError('saveCanvasPNG() could not write ' + path + ': ' + E.Message);
  end;
end;

{ ---- Primitives ------------------------------------------------------------ }

function fillRectNative(argCount: integer; args: pValue): TValue;
var
  c: array[0..3] of Integer;
  P: TPaint;
begin
  Result := CreateNilValue;
  if PrimArgs(argCount, args, 'fillRect', 'x, y, w, h', 4, 2, c, P) then
    GfxRaster.FillRect(CurRaster, c[0], c[1], c[2], c[3], P);
end;

function drawRectNative(argCount: integer; args: pValue): TValue;
var
  c: array[0..3] of Integer;
  P: TPaint;
begin
  Result := CreateNilValue;
  if PrimArgs(argCount, args, 'drawRect', 'x, y, w, h', 4, 2, c, P) then
    DrawRect(CurRaster, c[0], c[1], c[2], c[3], P);
end;

function drawLineNative(argCount: integer; args: pValue): TValue;
var
  c: array[0..3] of Integer;
  P: TPaint;
begin
  Result := CreateNilValue;
  if PrimArgs(argCount, args, 'drawLine', 'x1, y1, x2, y2', 4, 4, c, P) then
    DrawLine(CurRaster, c[0], c[1], c[2], c[3], P);
end;

function drawLineAANative(argCount: integer; args: pValue): TValue;
var
  c: array[0..3] of Single;
  P: TPaint;
begin
  Result := CreateNilValue;
  if PrimArgsF(argCount, args, 'drawLineAA', 'x1, y1, x2, y2', 4, c, P) then
    DrawLineAA(CurRaster, c[0], c[1], c[2], c[3], P);
end;

function drawCircleNative(argCount: integer; args: pValue): TValue;
var
  c: array[0..2] of Integer;
  P: TPaint;
begin
  Result := CreateNilValue;
  if PrimArgs(argCount, args, 'drawCircle', 'x, y, radius', 3, 2, c, P) then
    DrawCircle(CurRaster, c[0], c[1], c[2], P);
end;

function fillCircleNative(argCount: integer; args: pValue): TValue;
var
  c: array[0..2] of Integer;
  P: TPaint;
begin
  Result := CreateNilValue;
  if PrimArgs(argCount, args, 'fillCircle', 'x, y, radius', 3, 2, c, P) then
    FillCircle(CurRaster, c[0], c[1], c[2], P);
end;

function drawTriangleNative(argCount: integer; args: pValue): TValue;
var
  c: array[0..5] of Integer;
  P: TPaint;
begin
  Result := CreateNilValue;
  if PrimArgs(argCount, args, 'drawTriangle', 'x1, y1, x2, y2, x3, y3', 6, 6, c, P) then
    DrawTriangle(CurRaster, c[0], c[1], c[2], c[3], c[4], c[5], P);
end;

function drawTriangleAANative(argCount: integer; args: pValue): TValue;
var
  c: array[0..5] of Single;
  P: TPaint;
begin
  Result := CreateNilValue;
  if PrimArgsF(argCount, args, 'drawTriangleAA', 'x1, y1, x2, y2, x3, y3', 6, c, P) then
    DrawTriangleAA(CurRaster, c[0], c[1], c[2], c[3], c[4], c[5], P);
end;

function fillTriangleNative(argCount: integer; args: pValue): TValue;
var
  c: array[0..5] of Integer;
  P: TPaint;
begin
  Result := CreateNilValue;
  if PrimArgs(argCount, args, 'fillTriangle', 'x1, y1, x2, y2, x3, y3', 6, 6, c, P) then
    FillTriangle(CurRaster, c[0], c[1], c[2], c[3], c[4], c[5], P);
end;

function drawPixelNative(argCount: integer; args: pValue): TValue;
var
  c: array[0..1] of Integer;
  P: TPaint;
begin
  Result := CreateNilValue;
  if PrimArgs(argCount, args, 'drawPixel', 'x, y', 2, 2, c, P) then
    PutPixel(CurRaster, c[0], c[1], P);
end;

// drawPixels(xs, ys [, colorOrColors]): plot many pixels in one call. The
// optional third argument is one colour for all, or an array with a
// colour per pixel. Mismatched lengths use the shortest; entries that
// aren't numbers are skipped.
function drawPixelsNative(argCount: integer; args: pValue): TValue;
var
  xs, ys, cs: pObjArray;
  n, i: Integer;
  P: TPaint;
  ras: TRaster;
  c: Cardinal;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 2, 3, 'drawPixels', 'xs, ys [, color or colors]') then Exit;
  if (not isArray(args[0])) or (not isArray(args[1])) then
  begin
    RuntimeError('drawPixels() xs and ys must be arrays.');
    Exit;
  end;
  xs := pObjArray(GetObject(args[0]));
  ys := pObjArray(GetObject(args[1]));
  n := Min(xs^.Count, ys^.Count);
  cs := nil;
  P := FPaint;
  if argCount = 3 then
  begin
    if isArray(args[2]) then
    begin
      cs := pObjArray(GetObject(args[2]));
      n := Min(n, cs^.Count);
    end
    else if not ArgPaint(argCount, 2, args, 'drawPixels', P) then
      Exit;
  end;
  if n <= 0 then Exit;
  ras := CurRaster;
  for i := 0 to n - 1 do
  begin
    if not (isNumber(xs^.Elements[i]) and isNumber(ys^.Elements[i])) then Continue;
    if cs <> nil then
    begin
      if not ValueToARGB(cs^.Elements[i], c) then Continue;
      P := MakePaint(c, FAlpha, FBlend);
    end;
    PutPixel(ras, AsInteger(xs^.Elements[i]) - FCameraX,
      AsInteger(ys^.Elements[i]) - FCameraY, P);
  end;
end;

{ ---- Images ---------------------------------------------------------------- }

// Pixel rows for createImage: a string of w*h characters, or an array of
// h strings of w characters. Reports its own errors.
function ArgPixelRows(v: TValue; W, H: Integer; out Chars: TArray<Cardinal>): Boolean;
var
  rows: pObjArray;
  row: TArray<Cardinal>;
  y: Integer;
begin
  Result := False;
  if isString(v) then
  begin
    Chars := TextChars(ObjStringToAnsiString(pObjString(GetObject(v))));
    Result := Length(Chars) = W * H;
    if not Result then
      RuntimeError(Format('createImage() pixel string has %d characters, expected %d (width * height).',
        [Length(Chars), W * H]));
    Exit;
  end;
  if not isArray(v) then
  begin
    RuntimeError('createImage() pixels must be a string or an array of row strings.');
    Exit;
  end;
  rows := pObjArray(GetObject(v));
  if rows^.Count <> H then
  begin
    RuntimeError(Format('createImage() has %d pixel rows, expected height %d.', [rows^.Count, H]));
    Exit;
  end;
  SetLength(Chars, W * H);
  for y := 0 to H - 1 do
  begin
    if not isString(rows^.Elements[y]) then
    begin
      RuntimeError(Format('createImage() pixel row %d must be a string.', [y]));
      Exit;
    end;
    row := TextChars(ObjStringToAnsiString(pObjString(GetObject(rows^.Elements[y]))));
    if Length(row) <> W then
    begin
      RuntimeError(Format('createImage() pixel row %d has %d characters, expected width %d.',
        [y, Length(row), W]));
      Exit;
    end;
    Move(row[0], Chars[y * W], W * SizeOf(Cardinal));
  end;
  Result := True;
end;

// The palette dictionary of createImage as premultiplied colours by character.
// Reports its own errors.
function ArgPalette(v: TValue; Palette: TDictionary<Cardinal, Cardinal>): Boolean;
var
  dict: pObjDictionary;
  e: pDictEntry;
  i: Integer;
  key: TArray<Cardinal>;
  c: Cardinal;
begin
  Result := False;
  if not isDictionary(v) then
  begin
    RuntimeError('createImage() palette must be a dictionary of character -> color.');
    Exit;
  end;
  dict := pObjDictionary(GetObject(v));
  e := dict^.Entries;
  for i := 0 to dict^.Capacity - 1 do
  begin
    if e^.occupied and not e^.tombstone then
    begin
      if not isString(e^.key) then
      begin
        RuntimeError('createImage() palette keys must be 1-character strings.');
        Exit;
      end;
      key := TextChars(ObjStringToAnsiString(pObjString(GetObject(e^.key))));
      if (Length(key) <> 1) or not ValueToARGB(e^.value, c) then
      begin
        RuntimeError('createImage() palette entries must map a 1-character string to a color.');
        Exit;
      end;
      Palette.AddOrSetValue(key[0], Premultiply(c));
    end;
    Inc(e);
  end;
  Result := True;
end;

// createImage(w, h)                     transparent image (also a target)
// createImage(w, h, pixels)             '.' transparent, others pen colour
// createImage(w, h, pixels, palette)    palette: dict of 1-char string -> colour
function createImageNative(argCount: integer; args: pValue): TValue;
var
  w, h, i: Integer;
  chars: TArray<Cardinal>;
  img: TGfxImage;
  p: PCardinal;
  palette: TDictionary<Cardinal, Cardinal>;
  last, color: Cardinal;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 2, 4, 'createImage', 'w, h [, pixels [, palette]]') then Exit;
  if not ArgWhole(args[0], 'createImage() width', w) then Exit;
  if not ArgWhole(args[1], 'createImage() height', h) then Exit;
  if (w <= 0) or (h <= 0) or (w > 8192) or (h > 8192) then
  begin
    RuntimeError('createImage() width and height must be 1..8192.');
    Exit;
  end;
  if argCount >= 3 then
    if not ArgPixelRows(args[2], w, h, chars) then Exit;
  img := nil;
  palette := TDictionary<Cardinal, Cardinal>.Create;
  try
    if argCount = 4 then
      if not ArgPalette(args[3], palette) then Exit;
    img := TGfxImage.Create(w, h);
    p := PCardinal(img.Buf.Bits);
    last := Ord('.');
    color := FPenPixel;
    for i := 0 to High(chars) do
    begin
      if chars[i] <> Ord('.') then
      begin
        // Neighbours are mostly the same character: look each run up once.
        if (argCount = 4) and (chars[i] <> last) then
        begin
          if not palette.TryGetValue(chars[i], color) then
          begin
            FreeAndNil(img);
            RuntimeError('createImage() character ''' + CharText(chars[i]) + ''' is not in the palette.');
            Exit;
          end;
          last := chars[i];
        end;
        p^ := color;
      end;
      Inc(p);
    end;
  finally
    palette.Free;
  end;
  Result := NewImageValue(img);
end;

// The palette of a PNG as premultiplied pixels, or False if it has none.
// TPngImage leaves out the palette's transparency, and its Pixels reads the
// wrong entries from 2-bit files.
function ReadPalette(Png: TPngImage; out Pal: array of Cardinal): Boolean;
var
  i, j: Integer;
  a: Cardinal;
  colors, alphas: TChunk;
  rgb: PByte;
begin
  Result := Png.Header.ColorType = COLOR_PALETTE;
  if not Result then Exit;
  colors := nil;
  alphas := nil;
  for i := 0 to Png.Chunks.Count - 1 do
    if Png.Chunks.Item[i] is TChunkPLTE then colors := Png.Chunks.Item[i]
    else if Png.Chunks.Item[i] is TChunkTRNS then alphas := Png.Chunks.Item[i];
  for i := 0 to High(Pal) do
  begin
    Pal[i] := OPAQUE_ALPHA;      // an entry the file doesn't have: black
    if (colors = nil) or (i * 3 + 2 >= Integer(colors.DataSize)) then Continue;
    a := 255;
    if (alphas <> nil) and (i < Integer(alphas.DataSize)) then
      a := PByte(alphas.Data)[i];
    rgb := PByte(colors.Data);
    j := i * 3;
    // GammaTable is the file's gamma correction, which Pixels applies too.
    Pal[i] := Premultiply((a shl 24) or (Cardinal(Png.GammaTable[rgb[j]]) shl 16) or
      (Cardinal(Png.GammaTable[rgb[j + 1]]) shl 8) or Png.GammaTable[rgb[j + 2]]);
  end;
end;

// The palette index of pixel X of a row. TPngImage keeps rows of 1, 4 or 8
// bits a pixel, and stores 2-bit ones as 4.
function PaletteIndex(Row: PByte; X, BitDepth: Integer): Integer;
begin
  case BitDepth of
    1: Result := (Row[X shr 3] shr (7 - X and 7)) and 1;
    2, 4: Result := (Row[X shr 1] shr (4 * (1 - X and 1))) and 15;
  else
    Result := Row[X];
  end;
end;

// Load a PNG (or a region of it) with its alpha channel, premultiplied.
function LoadPng(const APath: string; sx, sy, sw, sh: Integer; UseRegion: Boolean;
  out ErrMsg: string): TGfxImage;
var
  png: TPngImage;
  x, y: Integer;
  row: PCardinal;
  alphaScan: PByteArray;
  c: TColor;
  a: Cardinal;
  pal: array[0..255] of Cardinal;
  hasPal: Boolean;
  palRow: PByte;
begin
  Result := nil;
  ErrMsg := '';
  if not FileExists(APath) then
  begin
    ErrMsg := 'PNG file not found: ' + APath;
    Exit;
  end;
  png := TPngImage.Create;
  try
    try
      png.LoadFromFile(APath);
    except
      on E: Exception do
      begin
        ErrMsg := 'Failed to load PNG (' + APath + '): ' + E.Message;
        Exit;
      end;
    end;
    if not UseRegion then
    begin
      sx := 0; sy := 0;
      sw := png.Width; sh := png.Height;
    end;
    if (sw <= 0) or (sh <= 0) then
    begin
      ErrMsg := 'PNG region width/height must be positive.';
      Exit;
    end;
    if (sx < 0) or (sy < 0) or (sw > png.Width - sx) or (sh > png.Height - sy) then
    begin
      ErrMsg := Format('PNG region (%d,%d %dx%d) outside image bounds (%dx%d).',
        [sx, sy, sw, sh, png.Width, png.Height]);
      Exit;
    end;
    hasPal := ReadPalette(png, pal);
    Result := TGfxImage.Create(sw, sh);
    for y := 0 to sh - 1 do
    begin
      row := Result.Buf.ScanLine[y];
      palRow := PByte(png.Scanline[sy + y]);
      if png.TransparencyMode = ptmPartial then
        alphaScan := PByteArray(png.AlphaScanline[sy + y])
      else
        alphaScan := nil;
      for x := 0 to sw - 1 do
      begin
        if hasPal then
        begin
          row[x] := pal[PaletteIndex(palRow, sx + x, png.Header.BitDepth)];
          Continue;
        end;
        c := png.Pixels[sx + x, sy + y]; // TColor: $00BBGGRR
        if alphaScan <> nil then
          a := alphaScan[sx + x]
        else if (png.TransparencyMode = ptmBit) and (c = png.TransparentColor) then
          a := 0
        else
          a := 255;
        row[x] := Premultiply((a shl 24) or (Cardinal(c and $FF) shl 16) or
          Cardinal(c and $FF00) or ((Cardinal(c) shr 16) and $FF));
      end;
    end;
  finally
    png.Free;
  end;
end;

// loadImage(path [, x, y, w, h]): a PNG, or a region of it. Relative
// paths resolve against the script's folder.
function loadImageNative(argCount: integer; args: pValue): TValue;
var
  path, err: string;
  img: TGfxImage;
  n: array[0..3] of Integer;
begin
  Result := CreateNilValue;
  if (argCount <> 1) and (argCount <> 5) then
  begin
    RuntimeError('loadImage() takes 1 or 5 arguments (path [, x, y, w, h]).');
    Exit;
  end;
  if not ArgPath(args[0], 'loadImage', path) then Exit;
  path := ResolveScriptRelativePath(path);
  if argCount = 5 then
  begin
    if not ArgWholes(args, 1, 'loadImage', 'x,y,w,h', n) then Exit;
    img := LoadPng(path, n[0], n[1], n[2], n[3], True, err);
  end
  else
    img := LoadPng(path, 0, 0, 0, 0, False, err);
  if img = nil then
  begin
    RuntimeError('loadImage(): ' + err);
    Exit;
  end;
  Result := NewImageValue(img);
end;

const
  // Larger scales would overflow the 32-bit sizes the blits work with.
  MAX_IMAGE_SCALE = 65536;
  // Further off than the largest image (8192 pixels) at the largest scale.
  FAR_AWAY = 1e9;

function CheckNotTarget(Img: TGfxImage; const Name: string): Boolean;
begin
  Result := Img.Root <> FTargetImage;
  if not Result then
    RuntimeError(Name + '() cannot draw an image onto itself (it, or its parent, is the current target).');
end;

// drawImage(img, x, y)
function drawImageNative(argCount: integer; args: pValue): TValue;
var
  img: TGfxImage;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 3, 3, 'drawImage', 'image, x, y') then Exit;
  if not ArgImage(args, 0, 'drawImage', img) then Exit;
  if not ArgNums(args, 1, 2, 'drawImage') then Exit;
  if not CheckNotTarget(img, 'drawImage') then Exit;
  Blit(CurRaster, img.Buf, img.RX, img.RY, img.W, img.H,
    AsInteger(args[1]) - FCameraX, AsInteger(args[2]) - FCameraY, CurBlit, img.Opaque);
end;

// drawImageScaled(img, x, y, scale): nearest-neighbour, integer scale >= 1.
function drawImageScaledNative(argCount: integer; args: pValue): TValue;
var
  img: TGfxImage;
  n: array[0..0] of Integer;
  scale: Integer;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 4, 4, 'drawImageScaled', 'image, x, y, scale') then Exit;
  if not ArgImage(args, 0, 'drawImageScaled', img) then Exit;
  if not ArgNums(args, 1, 3, 'drawImageScaled') then Exit;
  if not ArgWholes(args, 3, 'drawImageScaled', 'scale', n) then Exit;
  if not CheckNotTarget(img, 'drawImageScaled') then Exit;
  scale := n[0];
  if (scale < 1) or (scale > MAX_IMAGE_SCALE) then
  begin
    RuntimeError(Format('drawImageScaled() scale must be from 1 to %d.', [MAX_IMAGE_SCALE]));
    Exit;
  end;
  BlitScaled(CurRaster, img.Buf, img.RX, img.RY, img.W, img.H,
    AsInteger(args[1]) - FCameraX, AsInteger(args[2]) - FCameraY,
    img.W * scale, img.H * scale, CurBlit);
end;

// drawImageRotated(img, x, y, scale, angle): (x, y) is the centre; angle
// in degrees, clockwise; edges 2x2 supersampled.
function drawImageRotatedNative(argCount: integer; args: pValue): TValue;
var
  img: TGfxImage;
  scale: Integer;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 5, 5, 'drawImageRotated', 'image, x, y, scale, angle') then Exit;
  if not ArgImage(args, 0, 'drawImageRotated', img) then Exit;
  if not ArgNums(args, 1, 4, 'drawImageRotated') then Exit;
  if not CheckNotTarget(img, 'drawImageRotated') then Exit;
  scale := EnsureRange(AsInteger(args[3]), 1, MAX_IMAGE_SCALE);
  BlitTransformed(CurRaster, img.Buf, img.RX, img.RY, img.W, img.H,
    AsInteger(args[1]) - FCameraX, AsInteger(args[2]) - FCameraY,
    scale, scale, GetNumber(args[4]),
    img.W / 2.0, img.H / 2.0, CurBlit);
end;

{ drawImageEx(img, x, y, options) ------------------------------------------- }

type
  // Resolved drawImageEx options. Origin is in image pixels; (x, y) is
  // where the origin lands. Negative scales mirror.
  TDrawOpts = record
    ScaleX, ScaleY, Angle, OriginX, OriginY: Double;
    FlipX, FlipY: Boolean;
    Alpha: Integer;          // multiplies the global alpha
    Tint: Cardinal;          // $RRGGBB, replaces the global tint
    Blend: TBlendMode;
  end;

function DefaultDrawOpts: TDrawOpts;
begin
  Result.ScaleX := 1;
  Result.ScaleY := 1;
  Result.Angle := 0;
  Result.OriginX := 0;
  Result.OriginY := 0;
  Result.FlipX := False;
  Result.FlipY := False;
  Result.Alpha := 255;
  Result.Tint := FTint;
  Result.Blend := FBlend;
end;

function KeyName(v: TValue): AnsiString;
begin
  if isString(v) then
    Result := ObjStringToAnsiString(pObjString(GetObject(v)))
  else
    Result := '';
end;

function OptNumber(const Name: string; const Key: AnsiString; v: TValue; out N: Double): Boolean;
begin
  Result := isNumber(v);
  if not Result then
  begin
    RuntimeError(Name + '() option "' + WideText(Key) + '" must be a number.');
    Exit;
  end;
  N := GetNumber(v);
  Result := not (IsNan(N) or IsInfinite(N));
  if not Result then
    RuntimeError(Name + '() option "' + WideText(Key) + '" must be a finite number, got ' + ValueToStr(v) + '.');
end;

// x and y of a draw with options.
function ArgDrawPos(args: pValue; First: Integer; const Name: string;
  out X, Y: Double): Boolean;
begin
  if not ArgNums(args, First, 2, Name) then Exit(False);
  X := GetNumber(args[First]);
  Y := GetNumber(args[First + 1]);
  Result := not (IsNan(X) or IsInfinite(X) or IsNan(Y) or IsInfinite(Y));
  if Result then
  begin
    X := X - FCameraX;
    Y := Y - FCameraY;
  end
  else
    RuntimeError(Name + '() x and y must be finite numbers.');
end;

function OptScale(const Name: string; const Key: AnsiString; v: TValue; out N: Double): Boolean;
begin
  Result := OptNumber(Name, Key, v, N);
  if Result and (Abs(N) > MAX_IMAGE_SCALE) then
  begin
    RuntimeError(Format('%s() option "%s" must be from -%d to %d.',
      [Name, WideText(Key), MAX_IMAGE_SCALE, MAX_IMAGE_SCALE]));
    Result := False;
  end;
end;

function OptBool(const Name: string; const Key: AnsiString; v: TValue; out B: Boolean): Boolean;
begin
  Result := isBoolean(v);
  if Result then
    B := GetBoolean(v)
  else
    RuntimeError(Name + '() option "' + WideText(Key) + '" must be true or false.');
end;

function ParseBlendName(const S: AnsiString; out B: TBlendMode): Boolean;
begin
  Result := True;
  if S = 'normal' then B := bmNormal
  else if S = 'add' then B := bmAdd
  else if S = 'multiply' then B := bmMultiply
  else Result := False;
end;

// Reads an options dictionary into O (which holds the defaults). Origin
// may be a number pair (originX/originY) or origin: "center". scaleX, scaleY,
// originX and originY win over scale and origin, in whichever order they come.
function ParseDrawOpts(v: TValue; Img: TGfxImage; const Name: string;
  var O: TDrawOpts): Boolean;
var
  dict: pObjDictionary;
  e: pDictEntry;
  i: Integer;
  key, s: AnsiString;
  n: Double;
  c: Cardinal;
  ownScaleX, ownScaleY, ownOriginX, ownOriginY: Boolean;
begin
  Result := False;
  if isNil(v) then Exit(True);
  ownScaleX := False; ownScaleY := False;
  ownOriginX := False; ownOriginY := False;
  if not isDictionary(v) then
  begin
    RuntimeError(Name + '() options must be a dictionary.');
    Exit;
  end;
  dict := pObjDictionary(GetObject(v));
  e := dict^.Entries;
  for i := 0 to dict^.Capacity - 1 do
  begin
    if e^.occupied and not e^.tombstone then
    begin
      key := KeyName(e^.key);
      if key = 'scale' then
      begin
        if not OptScale(Name, key, e^.value, n) then Exit;
        if not ownScaleX then O.ScaleX := n;
        if not ownScaleY then O.ScaleY := n;
      end
      else if key = 'scaleX' then
      begin
        if not OptScale(Name, key, e^.value, O.ScaleX) then Exit;
        ownScaleX := True;
      end
      else if key = 'scaleY' then
      begin
        if not OptScale(Name, key, e^.value, O.ScaleY) then Exit;
        ownScaleY := True;
      end
      else if key = 'angle' then
      begin
        if not OptNumber(Name, key, e^.value, O.Angle) then Exit;
      end
      else if key = 'originX' then
      begin
        if not OptNumber(Name, key, e^.value, O.OriginX) then Exit;
        ownOriginX := True;
      end
      else if key = 'originY' then
      begin
        if not OptNumber(Name, key, e^.value, O.OriginY) then Exit;
        ownOriginY := True;
      end
      else if key = 'origin' then
      begin
        if KeyName(e^.value) <> 'center' then
        begin
          RuntimeError(Name + '() option "origin" must be "center" (or use originX/originY).');
          Exit;
        end;
        if not ownOriginX then O.OriginX := Img.W / 2.0;
        if not ownOriginY then O.OriginY := Img.H / 2.0;
      end
      else if key = 'flipX' then
      begin
        if not OptBool(Name, key, e^.value, O.FlipX) then Exit;
      end
      else if key = 'flipY' then
      begin
        if not OptBool(Name, key, e^.value, O.FlipY) then Exit;
      end
      else if key = 'alpha' then
      begin
        if not OptNumber(Name, key, e^.value, n) then Exit;
        O.Alpha := Round(EnsureRange(n, 0.0, 255.0));
      end
      else if key = 'tint' then
      begin
        if not ValueToARGB(e^.value, c) then
        begin
          RuntimeError(Name + '() option "tint" must be a color.');
          Exit;
        end;
        O.Tint := c and $FFFFFF;
      end
      else if key = 'blend' then
      begin
        s := KeyName(e^.value);
        if not ParseBlendName(s, O.Blend) then
        begin
          RuntimeError(Name + '() option "blend" must be "normal", "add" or "multiply".');
          Exit;
        end;
      end
      else
      begin
        RuntimeError(Name + '() unknown option "' + WideText(key) + '" (scale, scaleX, scaleY, ' +
          'angle, origin, originX, originY, flipX, flipY, alpha, tint, blend).');
        Exit;
      end;
    end;
    Inc(e);
  end;
  Result := True;
end;

// Draws Img with resolved options; (X, Y) are target pixels (camera
// already applied). Picks the cheapest blit that gives the same pixels.
procedure DrawImageWithOpts(Img: TGfxImage; X, Y: Double; const O: TDrawOpts);
var
  blt: TBlit;
  sx, sy, ax, ay, ox, oy: Double;
  dw, dh, dx, dy: Integer;
  left, top: Double;
begin
  sx := O.ScaleX;
  sy := O.ScaleY;
  if (sx = 0) or (sy = 0) then Exit;
  blt := MakeBlit((FAlpha * O.Alpha + 127) div 255, O.Tint, O.Blend,
    O.FlipX xor (sx < 0), O.FlipY xor (sy < 0));
  ax := Abs(sx);
  ay := Abs(sy);
  if Frac(O.Angle / 360.0) = 0 then
  begin
    // No rotation: the origin lands at (X, Y). A mirrored axis mirrors
    // around the origin, so its box extends the other way.
    if sx > 0 then left := X - O.OriginX * ax
    else left := X - (Img.W - O.OriginX) * ax;
    if sy > 0 then top := Y - O.OriginY * ay
    else top := Y - (Img.H - O.OriginY) * ay;
    // Far outside any target: nothing to draw, and it may not fit an Integer.
    if (left > FAR_AWAY) or (left < -FAR_AWAY) or (top > FAR_AWAY) or (top < -FAR_AWAY) then
      Exit;
    dx := Round(left);
    dy := Round(top);
    if (ax = 1) and (ay = 1) then
      Blit(CurRaster, Img.Buf, Img.RX, Img.RY, Img.W, Img.H, dx, dy, blt,
        Img.Opaque)
    else
    begin
      dw := Round(Img.W * ax);
      dh := Round(Img.H * ay);
      BlitScaled(CurRaster, Img.Buf, Img.RX, Img.RY, Img.W, Img.H, dx, dy, dw, dh, blt);
    end;
    Exit;
  end;
  if (Abs(X) > FAR_AWAY) or (Abs(Y) > FAR_AWAY) then Exit;
  // Rotated: a negative scale mirrors around the origin, so the origin
  // moves to the matching point of the mirrored picture.
  ox := O.OriginX;
  oy := O.OriginY;
  if sx < 0 then ox := Img.W - ox;
  if sy < 0 then oy := Img.H - oy;
  BlitTransformed(CurRaster, Img.Buf, Img.RX, Img.RY, Img.W, Img.H,
    Round(X), Round(Y), ax, ay, O.Angle, ox, oy, blt);
end;

function drawImageExNative(argCount: integer; args: pValue): TValue;
var
  img: TGfxImage;
  o: TDrawOpts;
  x, y: Double;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 3, 4, 'drawImageEx', 'image, x, y [, options]') then Exit;
  if not ArgImage(args, 0, 'drawImageEx', img) then Exit;
  if not ArgDrawPos(args, 1, 'drawImageEx', x, y) then Exit;
  if not CheckNotTarget(img, 'drawImageEx') then Exit;
  o := DefaultDrawOpts;
  if argCount = 4 then
    if not ParseDrawOpts(args[3], img, 'drawImageEx', o) then Exit;
  DrawImageWithOpts(img, x, y, o);
end;

{ drawNineSlice(img, x, y, w, h, left, top, right, bottom) ------------------ }

// Corners are drawn 1:1, edges stretched along one axis and the centre in
// both. When (w, h) is smaller than the two borders, the borders shrink in
// proportion and the centre vanishes.
function drawNineSliceNative(argCount: integer; args: pValue): TValue;
var
  img: TGfxImage;
  x, y, w, h, l, t, r, b, dl, dr, dt, db, cw, ch, scw, sch: Integer;
  ras: TRaster;
  blt: TBlit;
  sxs, dxs, sws, dws, sys, dys, shs, dhs: array[0..2] of Integer;
  n: array[0..3] of Integer;
  i, j: Integer;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 9, 9, 'drawNineSlice',
    'image, x, y, w, h, left, top, right, bottom') then Exit;
  if not ArgImage(args, 0, 'drawNineSlice', img) then Exit;
  if not ArgNums(args, 1, 8, 'drawNineSlice') then Exit;
  if not ArgWholes(args, 5, 'drawNineSlice', 'left,top,right,bottom', n) then Exit;
  for i := 1 to 4 do
    if IsNan(GetNumber(args[i])) then
    begin
      RuntimeError('drawNineSlice() x, y, w and h must be numbers, got nan.');
      Exit;
    end;
  if not CheckNotTarget(img, 'drawNineSlice') then Exit;
  x := AsInteger(args[1]) - FCameraX;
  y := AsInteger(args[2]) - FCameraY;
  w := AsInteger(args[3]);
  h := AsInteger(args[4]);
  l := n[0];
  t := n[1];
  r := n[2];
  b := n[3];
  if (l < 0) or (t < 0) or (r < 0) or (b < 0) or
     (l > img.W - r) or (t > img.H - b) then
  begin
    RuntimeError('drawNineSlice() borders must be >= 0 and fit inside the image.');
    Exit;
  end;
  if (w <= 0) or (h <= 0) then Exit;
  dl := l; dr := r;
  if l + r > w then
  begin
    dl := (Int64(w) * l) div (l + r);
    dr := w - dl;
  end;
  dt := t; db := b;
  if t + b > h then
  begin
    dt := (Int64(h) * t) div (t + b);
    db := h - dt;
  end;
  cw := w - dl - dr;
  ch := h - dt - db;
  scw := img.W - l - r;
  sch := img.H - t - b;
  // Columns and rows: source start/size, destination start/size.
  sxs[0] := 0;       sws[0] := l;   dxs[0] := 0;       dws[0] := dl;
  sxs[1] := l;       sws[1] := scw; dxs[1] := dl;      dws[1] := cw;
  sxs[2] := l + scw; sws[2] := r;   dxs[2] := dl + cw; dws[2] := dr;
  sys[0] := 0;       shs[0] := t;   dys[0] := 0;       dhs[0] := dt;
  sys[1] := t;       shs[1] := sch; dys[1] := dt;      dhs[1] := ch;
  sys[2] := t + sch; shs[2] := b;   dys[2] := dt + ch; dhs[2] := db;
  ras := CurRaster;
  blt := CurBlit;
  for j := 0 to 2 do
    for i := 0 to 2 do
    begin
      if (sws[i] <= 0) or (shs[j] <= 0) or (dws[i] <= 0) or (dhs[j] <= 0) then Continue;
      if (sws[i] = dws[i]) and (shs[j] = dhs[j]) then
        Blit(ras, img.Buf, img.RX + sxs[i], img.RY + sys[j], sws[i], shs[j],
          x + dxs[i], y + dys[j], blt)
      else
        BlitScaled(ras, img.Buf, img.RX + sxs[i], img.RY + sys[j], sws[i], shs[j],
          x + dxs[i], y + dys[j], dws[i], dhs[j], blt);
    end;
end;

// setTarget(img) draws into an image from now on; setTarget(nil) returns
// to the canvas. Either resets the clip rectangle.
function setTargetNative(argCount: integer; args: pValue): TValue;
var
  img: TGfxImage;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 1, 1, 'setTarget', 'image or nil') then Exit;
  if isNil(args[0]) then
    SetTargetImage(nil)
  else if ArgImage(args, 0, 'setTarget', img) then
  begin
    if img.Parent <> nil then
    begin
      RuntimeError('setTarget() needs a whole image, not a region (draw into its parent).');
      Exit;
    end;
    SetTargetImage(img);
  end;
end;

{ Image methods }

function ImgOf(instance: Pointer): TGfxImage; inline;
begin
  Result := TGfxImage(instance);
end;

function Image_width(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(ImgOf(instance).W);
end;

function Image_height(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(ImgOf(instance).H);
end;

// img.getPixel(x, y) -> colour number (0xRRGGBB opaque, 0xAARRGGBB
// translucent, -1 transparent), or nil outside the image.
function Image_getPixel(instance: Pointer; argCount: integer; args: pValue): TValue;
var
  img: TGfxImage;
  x, y: Integer;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 2, 2, 'getPixel', 'x, y') then Exit;
  if not ArgPixel(args, 'getPixel', x, y) then Exit;
  img := ImgOf(instance);
  if (x < 0) or (y < 0) or (x >= img.W) or (y >= img.H) then Exit;
  Result := ARGBToValue(Unpremultiply(PCardinal(img.Buf.ScanLine[img.RY + y])[img.RX + x]));
end;

// img.setPixel(x, y, color): stores the colour as-is (no blending). On a
// region this writes the shared pixels.
function Image_setPixel(instance: Pointer; argCount: integer; args: pValue): TValue;
var
  img: TGfxImage;
  x, y: Integer;
  c: Cardinal;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 3, 3, 'setPixel', 'x, y, color') then Exit;
  if not ArgPixel(args, 'setPixel', x, y) then Exit;
  if not ArgColor(args, 2, 'setPixel', c) then Exit;
  img := ImgOf(instance);
  if (x < 0) or (y < 0) or (x >= img.W) or (y >= img.H) then Exit;
  PCardinal(img.Buf.ScanLine[img.RY + y])[img.RX + x] := Premultiply(c);
  img.Changed;
end;

// img.clear([color]): fill with a colour, transparent by default.
function Image_clear(instance: Pointer; argCount: integer; args: pValue): TValue;
var
  c, px: Cardinal;
  img: TGfxImage;
  y, x: Integer;
  row: PCardinal;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 0, 1, 'clear', '[color]') then Exit;
  c := 0;
  if (argCount = 1) and not ArgColor(args, 0, 'clear', c) then Exit;
  img := ImgOf(instance);
  px := Premultiply(c);
  if img.Parent = nil then
    img.Buf.Clear(px)
  else
    for y := img.RY to img.RY + img.H - 1 do
    begin
      row := PCardinal(img.Buf.ScanLine[y]) + img.RX;
      for x := 0 to img.W - 1 do
        row[x] := px;
    end;
  img.Changed;
end;

// A new standalone image holding a copy of Img's pixels.
function CopyImage(Img: TGfxImage): TGfxImage;
var
  y: Integer;
begin
  Result := TGfxImage.Create(Img.W, Img.H);
  for y := 0 to Img.H - 1 do
    Move((PCardinal(Img.Buf.ScanLine[Img.RY + y]) + Img.RX)^,
      Result.Buf.ScanLine[y]^, Img.W * SizeOf(Cardinal));
end;

function Image_copy(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := NewImageValue(CopyImage(ImgOf(instance)));
end;

// img.region(x, y, w, h) -> an Image that shares this image's pixels.
// Drawing it draws that rectangle; writing to it writes the parent.
function Image_region(instance: Pointer; argCount: integer; args: pValue): TValue;
var
  img: TGfxImage;
  x, y, w, h: Integer;
  n: array[0..3] of Integer;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 4, 4, 'region', 'x, y, w, h') then Exit;
  if not ArgWholes(args, 0, 'region', 'x,y,w,h', n) then Exit;
  img := ImgOf(instance);
  x := n[0];
  y := n[1];
  w := n[2];
  h := n[3];
  if (w <= 0) or (h <= 0) or (x < 0) or (y < 0) or
     (w > img.W - x) or (h > img.H - y) then
  begin
    RuntimeError(Format('region() rectangle (%d, %d, %d, %d) must be non-empty and inside the %dx%d image.',
      [x, y, w, h, img.W, img.H]));
    Exit;
  end;
  Result := NewImageValue(TGfxImage.CreateRegion(img, x, y, w, h));
end;

// img.isRegion() -> true for an image made by region() or a sprite sheet.
function Image_isRegion(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := CreateBoolean(ImgOf(instance).Parent <> nil);
end;

// img.flipped("h" | "v") -> a new, mirrored image.
function Image_flipped(instance: Pointer; argCount: integer; args: pValue): TValue;
var
  src, dst: TGfxImage;
  s: AnsiString;
  x, y, w, h: Integer;
  sr, dr: PCardinal;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 1, 1, 'flipped', '"h" or "v"') then Exit;
  if not ArgString(args, 0, 'flipped', s) then Exit;
  if (s <> 'h') and (s <> 'v') then
  begin
    RuntimeError('flipped() direction must be "h" or "v".');
    Exit;
  end;
  src := ImgOf(instance);
  w := src.W;
  h := src.H;
  dst := TGfxImage.Create(w, h);
  for y := 0 to h - 1 do
  begin
    sr := PCardinal(src.Buf.ScanLine[src.RY + y]) + src.RX;
    if s = 'v' then
      Move(sr^, dst.Buf.ScanLine[h - 1 - y]^, w * SizeOf(Cardinal))
    else
    begin
      dr := dst.Buf.ScanLine[y];
      for x := 0 to w - 1 do
        dr[x] := sr[w - 1 - x];
    end;
  end;
  Result := NewImageValue(dst);
end;

// img.save(path): PNG with alpha. Relative paths: the script's folder.
function Image_save(instance: Pointer; argCount: integer; args: pValue): TValue;
var
  s: AnsiString;
  path: string;
  img, tmp: TGfxImage;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 1, 1, 'save', 'path') then Exit;
  if not ArgPath(args[0], 'save', path) then Exit;
  path := ResolveScriptRelativePath(path);
  img := ImgOf(instance);
  tmp := nil;
  if img.Parent <> nil then
  begin
    tmp := CopyImage(img);
    img := tmp;
  end;
  try
    try
      SaveBufferPNG(img.Buf, path, True);
    except
      on E: Exception do
        RuntimeError('save() could not write ' + path + ': ' + E.Message);
    end;
  finally
    tmp.Free;
  end;
end;

{ ---- Tilemaps -------------------------------------------------------------- }

// createTilemap(cols, rows, tileW, tileH): every cell empty (nil).
function createTilemapNative(argCount: integer; args: pValue): TValue;
var
  cols, rows, tw, th: Integer;
  map: TGfxTilemap;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 4, 4, 'createTilemap', 'cols, rows, tileW, tileH') then Exit;
  if not ArgWhole(args[0], 'createTilemap() cols', cols) then Exit;
  if not ArgWhole(args[1], 'createTilemap() rows', rows) then Exit;
  if not ArgWhole(args[2], 'createTilemap() tileW', tw) then Exit;
  if not ArgWhole(args[3], 'createTilemap() tileH', th) then Exit;
  // A tile bigger than the largest canvas is a mistake, and 2147483647-pixel
  // tiles overflowed the drawing maths. Contract-sweep finding.
  if (cols <= 0) or (rows <= 0) or (tw <= 0) or (th <= 0) or
     (tw > 4096) or (th > 4096) or (Int64(cols) * rows > 16 * 1024 * 1024) then
  begin
    RuntimeError('createTilemap() arguments must be positive (tiles at most 4096 pixels, at most 16M cells).');
    Exit;
  end;
  map := TGfxTilemap.Create(cols, rows, tw, th);
  Result := CreateObject(pObj(newNativeObject(map, GTilemapClass, VM.MemTracker, True)));
  TrackNativeMemory(map.CellBytes);
end;

function MapOf(instance: Pointer): TGfxTilemap; inline;
begin
  Result := TGfxTilemap(instance);
end;

// A tile argument: an Image, or nil for empty.
function ArgTile(v: TValue; const Name: string; out Img: TGfxImage): Boolean;
begin
  Img := nil;
  if isNil(v) then Exit(True);
  Result := ValueToImage(v, Img);
  if not Result then
    RuntimeError(Name + '() tile must be an Image or nil.');
end;

function TileValue(Map: TGfxTilemap; Idx: Integer): TValue;
begin
  if Idx < 0 then
    Result := CreateNilValue
  else
    Result := WrapImage(Map.Images[Idx]);
end;

// map.set(col, row, tile): out-of-range cells are an error.
function Tilemap_set(instance: Pointer; argCount: integer; args: pValue): TValue;
var
  m: TGfxTilemap;
  c, r, idx: Integer;
  n: array[0..1] of Integer;
  img: TGfxImage;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 3, 3, 'set', 'col, row, tile') then Exit;
  if not ArgWholes(args, 0, 'set', 'col,row', n) then Exit;
  m := MapOf(instance);
  c := n[0];
  r := n[1];
  if (c < 0) or (c >= m.Cols) or (r < 0) or (r >= m.Rows) then
  begin
    RuntimeError(Format('set() cell (%d, %d) is outside the %dx%d tilemap.', [c, r, m.Cols, m.Rows]));
    Exit;
  end;
  if not ArgTile(args[2], 'set', img) then Exit;
  idx := m.AddUse(img);
  m.SetCell(r * m.Cols + c, idx);
  m.DropUse(idx);
end;

// map.get(col, row) -> Image or nil (also nil outside the map).
function Tilemap_get(instance: Pointer; argCount: integer; args: pValue): TValue;
var
  m: TGfxTilemap;
  c, r: Integer;
  n: array[0..1] of Integer;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 2, 2, 'get', 'col, row') then Exit;
  if not ArgWholes(args, 0, 'get', 'col,row', n) then Exit;
  m := MapOf(instance);
  c := n[0];
  r := n[1];
  if (c >= 0) and (c < m.Cols) and (r >= 0) and (r < m.Rows) then
    Result := TileValue(m, m.Cells[r * m.Cols + c]);
end;

// map.fill(c0, r0, c1, r1, tile): inclusive rectangle, clamped to the map.
function Tilemap_fill(instance: Pointer; argCount: integer; args: pValue): TValue;
var
  m: TGfxTilemap;
  c0, r0, c1, r1, c, r, idx: Integer;
  n: array[0..3] of Integer;
  img: TGfxImage;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 5, 5, 'fill', 'c0, r0, c1, r1, tile') then Exit;
  if not ArgWholes(args, 0, 'fill', 'c0,r0,c1,r1', n) then Exit;
  m := MapOf(instance);
  if not ArgTile(args[4], 'fill', img) then Exit;
  c0 := Max(0, Min(n[0], n[2]));
  c1 := Min(m.Cols - 1, Max(n[0], n[2]));
  r0 := Max(0, Min(n[1], n[3]));
  r1 := Min(m.Rows - 1, Max(n[1], n[3]));
  idx := m.AddUse(img);
  for r := r0 to r1 do
    for c := c0 to c1 do
      m.SetCell(r * m.Cols + c, idx);
  m.DropUse(idx);
end;

// map.tileAt(px, py) -> the tile under a world pixel, or nil.
function Tilemap_tileAt(instance: Pointer; argCount: integer; args: pValue): TValue;
var
  m: TGfxTilemap;
  px, py, c, r: Integer;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 2, 2, 'tileAt', 'px, py') then Exit;
  if not ArgPixel(args, 'tileAt', px, py) then Exit;
  m := MapOf(instance);
  c := FloorDiv(px, m.TileW);
  r := FloorDiv(py, m.TileH);
  if (c >= 0) and (c < m.Cols) and (r >= 0) and (r < m.Rows) then
    Result := TileValue(m, m.Cells[r * m.Cols + c]);
end;

function Tilemap_cols(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(MapOf(instance).Cols);
end;

function Tilemap_rows(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(MapOf(instance).Rows);
end;

function Tilemap_tileWidth(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(MapOf(instance).TileW);
end;

function Tilemap_tileHeight(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(MapOf(instance).TileH);
end;

// drawTilemap(map, scrollX, scrollY): world pixel (scrollX + camera X,
// scrollY + camera Y) lands at the target's top-left. Tiles whose image
// is not the tile size are stretched to fit.
function drawTilemapNative(argCount: integer; args: pValue): TValue;
var
  m: TGfxTilemap;
  scrollX, scrollY, startCol, startRow, endCol, endRow, c, r, idx, dx, dy: Integer;
  img: TGfxImage;
  ras: TRaster;
  blt: TBlit;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 3, 3, 'drawTilemap', 'map, scrollX, scrollY') then Exit;
  if not ArgTilemap(args, 0, 'drawTilemap', m) then Exit;
  if not ArgNums(args, 1, 2, 'drawTilemap') then Exit;
  ras := CurRaster;
  blt := CurBlit;
  scrollX := AsInteger(args[1]) + FCameraX;
  scrollY := AsInteger(args[2]) + FCameraY;
  startCol := Max(0, FloorDiv(scrollX, m.TileW));
  startRow := Max(0, FloorDiv(scrollY, m.TileH));
  endCol := Min(m.Cols - 1, FloorDiv(scrollX + ras.Buf.Width, m.TileW));
  endRow := Min(m.Rows - 1, FloorDiv(scrollY + ras.Buf.Height, m.TileH));
  for r := startRow to endRow do
  begin
    dy := r * m.TileH - scrollY;
    for c := startCol to endCol do
    begin
      idx := m.Cells[r * m.Cols + c];
      if idx < 0 then Continue;
      img := m.Images[idx];
      if img.Root = FTargetImage then Continue;
      dx := c * m.TileW - scrollX;
      if (img.W = m.TileW) and (img.H = m.TileH) then
        Blit(ras, img.Buf, img.RX, img.RY, m.TileW, m.TileH, dx, dy, blt, img.Opaque)
      else
        BlitScaled(ras, img.Buf, img.RX, img.RY, img.W, img.H,
          dx, dy, m.TileW, m.TileH, blt);
    end;
  end;
end;

{ ---- Sprite sheets ---------------------------------------------------------- }

type
  // A grid of equal frames cut from one image. Frame regions are made on
  // first use and kept, so sheet.frame(i) is the same Image every time.
  TGfxSheet = class
  public
    Image: TGfxImage;            // one reference
    FrameW, FrameH, Cols, Rows, Margin, Spacing: Integer;
    Frames: array of TGfxImage;  // nil until used; one reference each
    destructor Destroy; override;
    function FrameBytes: NativeInt;
    function Count: Integer; inline;
    function Frame(I: Integer): TGfxImage;
  end;

  TAnimMode = (amLoop, amOnce, amPingPong);

  // Frames played at a fixed rate. Time only moves in update(dt).
  TGfxAnim = class
  public
    Frames: array of TGfxImage;  // one reference each
    Fps, Time: Double;
    Mode: TAnimMode;
    Playing: Boolean;
    destructor Destroy; override;
    function Step: Int64;        // whole frames elapsed
    function Index: Integer;
    function Finished: Boolean;
  end;

var
  GSheetClass: pNativeClassInfo;
  GAnimClass: pNativeClassInfo;

destructor TGfxSheet.Destroy;
var
  i: Integer;
begin
  for i := 0 to High(Frames) do
    ImageRelease(Frames[i]);
  ImageRelease(Image);
  inherited;
end;

function TGfxSheet.FrameBytes: NativeInt;
begin
  Result := NativeInt(Length(Frames)) * SizeOf(Pointer);
end;

function TGfxSheet.Count: Integer;
begin
  Result := Cols * Rows;
end;

function TGfxSheet.Frame(I: Integer): TGfxImage;
begin
  if Frames[I] = nil then
  begin
    Frames[I] := TGfxImage.CreateRegion(Image,
      Margin + (I mod Cols) * (FrameW + Spacing),
      Margin + (I div Cols) * (FrameH + Spacing), FrameW, FrameH);
    ImageAddRef(Frames[I]);
  end;
  Result := Frames[I];
end;

destructor TGfxAnim.Destroy;
var
  i: Integer;
begin
  for i := 0 to High(Frames) do
    ImageRelease(Frames[i]);
  inherited;
end;

function TGfxAnim.Step: Int64;
begin
  // A tiny epsilon so time = k / fps lands on frame k despite rounding. The
  // limit keeps a very long time in range.
  Result := Trunc(EnsureRange(Time * Fps + 1e-9, 0.0, 9e15));
end;

function TGfxAnim.Index: Integer;
var
  n, period: Integer;
  k: Int64;
begin
  n := Length(Frames);
  k := Step;
  case Mode of
    amOnce:
      if k >= n then Result := n - 1 else Result := k;
    amPingPong:
      if n = 1 then Result := 0
      else
      begin
        period := 2 * n - 2;
        Result := k mod period;
        if Result >= n then Result := period - Result;
      end;
  else
    Result := k mod n;
  end;
end;

function TGfxAnim.Finished: Boolean;
begin
  Result := (Mode = amOnce) and (Step >= Length(Frames));
end;

function SheetOf(instance: Pointer): TGfxSheet; inline;
begin
  Result := TGfxSheet(instance);
end;

function AnimOf(instance: Pointer): TGfxAnim; inline;
begin
  Result := TGfxAnim(instance);
end;

function ValueToSheet(v: TValue; out Sheet: TGfxSheet): Boolean;
var
  o: pObjNativeObject;
begin
  Sheet := nil;
  if not isNativeObject(v) then Exit(False);
  o := pObjNativeObject(GetObject(v));
  if (o^.classInfo <> GSheetClass) or (o^.instance = nil) then Exit(False);
  Sheet := TGfxSheet(o^.instance);
  Result := True;
end;

procedure SheetDestroy(instance: Pointer);
begin
  TrackNativeMemory(-TGfxSheet(instance).FrameBytes);
  TGfxSheet(instance).Free;
end;

procedure AnimDestroy(instance: Pointer);
begin
  TGfxAnim(instance).Free;
end;

// createSpriteSheet(image, frameW, frameH [, margin [, spacing]]): frames
// left to right, top to bottom. margin is the border around the grid,
// spacing the gap between frames.
function createSpriteSheetNative(argCount: integer; args: pValue): TValue;
var
  img: TGfxImage;
  sh: TGfxSheet;
  fw, fh, margin, spacing, cols, rows: Integer;
  size, gap: array[0..1] of Integer;
  one: array[0..0] of Integer;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 3, 5, 'createSpriteSheet',
    'image, frameW, frameH [, margin [, spacing]]') then Exit;
  if not ArgImage(args, 0, 'createSpriteSheet', img) then Exit;
  if not ArgWholes(args, 1, 'createSpriteSheet', 'frameW,frameH', size) then Exit;
  gap[0] := 0;
  gap[1] := 0;
  if argCount = 4 then
  begin
    if not ArgWholes(args, 3, 'createSpriteSheet', 'margin', one) then Exit;
    gap[0] := one[0];
  end
  else if argCount = 5 then
    if not ArgWholes(args, 3, 'createSpriteSheet', 'margin,spacing', gap) then Exit;
  fw := size[0];
  fh := size[1];
  margin := gap[0];
  spacing := gap[1];
  if (fw <= 0) or (fh <= 0) or (margin < 0) or (spacing < 0) then
  begin
    RuntimeError('createSpriteSheet() frame size must be positive and margin/spacing >= 0.');
    Exit;
  end;
  if (fw > img.W - 2 * Int64(margin)) or (fh > img.H - 2 * Int64(margin)) then
  begin
    RuntimeError(Format('createSpriteSheet() no %dx%d frame fits in the %dx%d image.',
      [fw, fh, img.W, img.H]));
    Exit;
  end;
  cols := (img.W - 2 * margin + Int64(spacing)) div (Int64(fw) + spacing);
  rows := (img.H - 2 * margin + Int64(spacing)) div (Int64(fh) + spacing);
  sh := TGfxSheet.Create;
  sh.Image := img;
  ImageAddRef(img);
  sh.FrameW := fw;
  sh.FrameH := fh;
  sh.Cols := cols;
  sh.Rows := rows;
  sh.Margin := margin;
  sh.Spacing := spacing;
  SetLength(sh.Frames, cols * rows);
  Result := CreateObject(pObj(newNativeObject(sh, GSheetClass, VM.MemTracker, True)));
  TrackNativeMemory(sh.FrameBytes);
end;

// A frame argument at args[Idx] (index) or args[Idx], args[Idx+1] (col, row).
function ArgFrameIndex(Sh: TGfxSheet; argCount, Idx: Integer; args: pValue;
  const Name: string; out I: Integer): Boolean;
var
  c, r: Integer;
  cell: array[0..1] of Integer;
  one: array[0..0] of Integer;
begin
  Result := False;
  if argCount - Idx = 2 then
  begin
    if not ArgWholes(args, Idx, Name, 'col,row', cell) then Exit;
    c := cell[0];
    r := cell[1];
    if (c < 0) or (c >= Sh.Cols) or (r < 0) or (r >= Sh.Rows) then
    begin
      RuntimeError(Format('%s() frame (%d, %d) is outside the %dx%d sheet.',
        [Name, c, r, Sh.Cols, Sh.Rows]));
      Exit;
    end;
    I := r * Sh.Cols + c;
  end
  else
  begin
    if not ArgWholes(args, Idx, Name, 'index', one) then Exit;
    I := one[0];
    if (I < 0) or (I >= Sh.Count) then
    begin
      RuntimeError(Format('%s() frame %d is outside 0..%d.', [Name, I, Sh.Count - 1]));
      Exit;
    end;
  end;
  Result := True;
end;

// sheet.frame(i) or sheet.frame(col, row) -> Image (a region).
function Sheet_frame(instance: Pointer; argCount: integer; args: pValue): TValue;
var
  i: Integer;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 1, 2, 'frame', 'index, or col, row') then Exit;
  if ArgFrameIndex(SheetOf(instance), argCount, 0, args, 'frame', i) then
    Result := WrapImage(SheetOf(instance).Frame(i));
end;

function Sheet_count(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(SheetOf(instance).Count);
end;

function Sheet_cols(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(SheetOf(instance).Cols);
end;

function Sheet_rows(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(SheetOf(instance).Rows);
end;

function Sheet_frameWidth(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(SheetOf(instance).FrameW);
end;

function Sheet_frameHeight(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(SheetOf(instance).FrameH);
end;

function Sheet_image(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := WrapImage(SheetOf(instance).Image);
end;

{ ---- Animations ------------------------------------------------------------- }

function ParseAnimMode(v: TValue; const Name: string; out M: TAnimMode): Boolean;
var
  s: AnsiString;
begin
  s := KeyName(v);
  Result := True;
  if s = 'loop' then M := amLoop
  else if s = 'once' then M := amOnce
  else if s = 'pingpong' then M := amPingPong
  else
  begin
    RuntimeError(Name + '() mode must be "loop", "once" or "pingpong".');
    Result := False;
  end;
end;

function ArgFps(v: TValue; const Name: string; out Fps: Double): Boolean;
begin
  Fps := GetNumber(v);
  Result := False;
  if not (Fps > 0) then   // nan too
    RuntimeError(Name + '() fps must be > 0.')
  else if IsInfinite(Fps) then
    RuntimeError(Name + '() fps must be a finite number.')
  else
    Result := True;
end;

function NewAnim(const Frames: array of TGfxImage; Fps: Double; Mode: TAnimMode): TValue;
var
  a: TGfxAnim;
  i: Integer;
begin
  a := TGfxAnim.Create;
  SetLength(a.Frames, Length(Frames));
  for i := 0 to High(Frames) do
  begin
    a.Frames[i] := Frames[i];
    ImageAddRef(Frames[i]);
  end;
  a.Fps := Fps;
  a.Mode := Mode;
  a.Playing := True;
  Result := CreateObject(pObj(newNativeObject(a, GAnimClass, VM.MemTracker, True)));
end;

// createAnimation(frames, fps [, mode]): frames is an array of Images or
// a SpriteSheet (all its frames); mode "loop" (default), "once" or
// "pingpong".
// createAnimation(sheet, fps, mode, first, last): frames first..last of a
// sheet (inclusive; last < first plays them backwards).
function createAnimationNative(argCount: integer; args: pValue): TValue;
var
  frames: array of TGfxImage;
  arr: pObjArray;
  sh: TGfxSheet;
  fps: Double;
  mode: TAnimMode;
  i, first, last, n: Integer;
  ends: array[0..1] of Integer;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 2, 5, 'createAnimation',
    'frames or sheet, fps [, mode [, first, last]]') then Exit;
  if argCount = 4 then
  begin
    RuntimeError('createAnimation() takes both first and last, or neither.');
    Exit;
  end;
  if not ArgNums(args, 1, 1, 'createAnimation') then Exit;
  if not ArgFps(args[1], 'createAnimation', fps) then Exit;
  mode := amLoop;
  if argCount >= 3 then
    if not ParseAnimMode(args[2], 'createAnimation', mode) then Exit;
  if ValueToSheet(args[0], sh) then
  begin
    first := 0;
    last := sh.Count - 1;
    if argCount = 5 then
    begin
      if not ArgWholes(args, 3, 'createAnimation', 'first,last', ends) then Exit;
      first := ends[0];
      last := ends[1];
      if (first < 0) or (last < 0) or (first >= sh.Count) or (last >= sh.Count) then
      begin
        RuntimeError(Format('createAnimation() frames %d..%d must be inside 0..%d.',
          [first, last, sh.Count - 1]));
        Exit;
      end;
    end;
    n := Abs(last - first) + 1;
    SetLength(frames, n);
    for i := 0 to n - 1 do
      if last >= first then frames[i] := sh.Frame(first + i)
      else frames[i] := sh.Frame(first - i);
  end
  else if isArray(args[0]) then
  begin
    if argCount = 5 then
    begin
      RuntimeError('createAnimation() first/last only apply to a SpriteSheet.');
      Exit;
    end;
    arr := pObjArray(GetObject(args[0]));
    if arr^.Count = 0 then
    begin
      RuntimeError('createAnimation() needs at least one frame.');
      Exit;
    end;
    SetLength(frames, arr^.Count);
    for i := 0 to arr^.Count - 1 do
      if not ValueToImage(arr^.Elements[i], frames[i]) then
      begin
        RuntimeError(Format('createAnimation() frame %d is not an Image.', [i]));
        Exit;
      end;
  end
  else
  begin
    RuntimeError('createAnimation() frames must be an array of Images or a SpriteSheet.');
    Exit;
  end;
  Result := NewAnim(frames, fps, mode);
end;

// anim.update(dt): advance by dt seconds (ignored while paused).
function Anim_update(instance: Pointer; argCount: integer; args: pValue): TValue;
var
  a: TGfxAnim;
  dt: Double;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 1, 1, 'update', 'dt') then Exit;
  if not ArgNums(args, 0, 1, 'update') then Exit;
  dt := GetNumber(args[0]);
  if IsNan(dt) or IsInfinite(dt) then
  begin
    RuntimeError('update() dt must be a finite number.');
    Exit;
  end;
  a := AnimOf(instance);
  if a.Playing then
    a.Time := a.Time + dt;
end;

function Anim_frame(instance: Pointer; argCount: integer; args: pValue): TValue;
var
  a: TGfxAnim;
begin
  a := AnimOf(instance);
  Result := WrapImage(a.Frames[a.Index]);
end;

function Anim_index(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(AnimOf(instance).Index);
end;

// anim.setIndex(i): jump to the start of frame i.
function Anim_setIndex(instance: Pointer; argCount: integer; args: pValue): TValue;
var
  a: TGfxAnim;
  i: Integer;
  n: array[0..0] of Integer;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 1, 1, 'setIndex', 'index') then Exit;
  if not ArgWholes(args, 0, 'setIndex', 'index', n) then Exit;
  a := AnimOf(instance);
  i := n[0];
  if (i < 0) or (i >= Length(a.Frames)) then
  begin
    RuntimeError(Format('setIndex() index %d is outside 0..%d.', [i, High(a.Frames)]));
    Exit;
  end;
  a.Time := i / a.Fps;
end;

function Anim_count(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(Length(AnimOf(instance).Frames));
end;

function Anim_reset(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  AnimOf(instance).Time := 0;
  AnimOf(instance).Playing := True;
  Result := CreateNilValue;
end;

function Anim_play(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  AnimOf(instance).Playing := True;
  Result := CreateNilValue;
end;

function Anim_pause(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  AnimOf(instance).Playing := False;
  Result := CreateNilValue;
end;

function Anim_isPlaying(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := CreateBoolean(AnimOf(instance).Playing);
end;

// anim.finished() -> true once a "once" animation has shown its last
// frame for a full frame time. Always false for loop and pingpong.
function Anim_finished(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := CreateBoolean(AnimOf(instance).Finished);
end;

function Anim_fps(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(AnimOf(instance).Fps);
end;

// anim.setFps(fps): keeps the current frame.
function Anim_setFps(instance: Pointer; argCount: integer; args: pValue): TValue;
var
  a: TGfxAnim;
  f: Double;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 1, 1, 'setFps', 'fps') then Exit;
  if not ArgNums(args, 0, 1, 'setFps') then Exit;
  if not ArgFps(args[0], 'setFps', f) then Exit;
  a := AnimOf(instance);
  a.Time := a.Time * a.Fps / f;
  a.Fps := f;
end;

function Anim_setMode(instance: Pointer; argCount: integer; args: pValue): TValue;
var
  m: TAnimMode;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 1, 1, 'setMode', '"loop", "once" or "pingpong"') then Exit;
  if ParseAnimMode(args[0], 'setMode', m) then
    AnimOf(instance).Mode := m;
end;

// anim.draw(x, y [, options]): the current frame, as drawImageEx.
function Anim_draw(instance: Pointer; argCount: integer; args: pValue): TValue;
var
  a: TGfxAnim;
  img: TGfxImage;
  o: TDrawOpts;
  x, y: Double;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 2, 3, 'draw', 'x, y [, options]') then Exit;
  if not ArgDrawPos(args, 0, 'draw', x, y) then Exit;
  a := AnimOf(instance);
  img := a.Frames[a.Index];
  if not CheckNotTarget(img, 'draw') then Exit;
  o := DefaultDrawOpts;
  if argCount = 3 then
    if not ParseDrawOpts(args[2], img, 'draw', o) then Exit;
  DrawImageWithOpts(img, x, y, o);
end;

{ ---- Text ------------------------------------------------------------------ }

type
  TGfxFont = class
  public
    Font: TBitmapFont;
    RefCount: Integer;
    function AtlasBytes: NativeInt;
    destructor Destroy; override;
  end;

  TTextAlign = (taLeft, taCenter, taRight);
  TTextVAlign = (tvTop, tvMiddle, tvBottom);

  // A text draw or measure: style plus colour and placement.
  TTextOpts = record
    St: TTextStyle;
    FontObj: TGfxFont;       // the font chosen (nil = built-in)
    Color: Cardinal;         // straight ARGB
    Align: TTextAlign;
    VAlign: TTextVAlign;
    BoxW: Integer;           // alignment box width; 0 = the wrap width
  end;

var
  GFontClass: pNativeClassInfo;
  FFont: TGfxFont;           // setFont() font, nil = built-in (one reference)

function TGfxFont.AtlasBytes: NativeInt;
begin
  Result := Font.Atlas.PixelCount * SizeOf(Cardinal);
end;

destructor TGfxFont.Destroy;
begin
  TrackNativeMemory(-AtlasBytes);
  Font.Free;
  inherited;
end;

procedure FontRelease(F: TGfxFont);
begin
  if F = nil then Exit;
  Dec(F.RefCount);
  if F.RefCount <= 0 then F.Free;
end;

procedure FontDestroy(instance: Pointer);
begin
  FontRelease(TGfxFont(instance));
end;

// The script value of a new font, which takes over Font.
function NewFontValue(Font: TBitmapFont): TValue;
var
  f: TGfxFont;
begin
  f := TGfxFont.Create;
  f.Font := Font;
  f.RefCount := 1;   // the wrapper's
  Result := CreateObject(pObj(newNativeObject(f, GFontClass, VM.MemTracker, True)));
  TrackNativeMemory(f.AtlasBytes);
end;

procedure SetCurrentFont(F: TGfxFont);
begin
  if F = FFont then Exit;
  if F <> nil then Inc(F.RefCount);
  FontRelease(FFont);
  FFont := F;
end;

function ValueToFont(v: TValue; out F: TGfxFont): Boolean;
var
  o: pObjNativeObject;
begin
  F := nil;
  if not isNativeObject(v) then Exit(False);
  o := pObjNativeObject(GetObject(v));
  if (o^.classInfo <> GFontClass) or (o^.instance = nil) then Exit(False);
  F := TGfxFont(o^.instance);
  Result := True;
end;

function DefaultTextOpts: TTextOpts;
begin
  Result.FontObj := FFont;
  if FFont <> nil then Result.St.Font := FFont.Font else Result.St.Font := nil;
  Result.St.Scale := 1;
  Result.St.LineHeight := 0;
  Result.St.WrapWidth := 0;
  Result.Color := FColorARGB;
  Result.Align := taLeft;
  Result.VAlign := tvTop;
  Result.BoxW := 0;
end;

// Text options dictionary: font, scale, color, align, valign, width,
// lineHeight.
function ParseTextOpts(v: TValue; const Name: string; var O: TTextOpts): Boolean;
var
  dict: pObjDictionary;
  e: pDictEntry;
  i: Integer;
  key, s: AnsiString;
  n: Double;
begin
  Result := False;
  if isNil(v) then Exit(True);
  if not isDictionary(v) then
  begin
    RuntimeError(Name + '() options must be a dictionary.');
    Exit;
  end;
  dict := pObjDictionary(GetObject(v));
  e := dict^.Entries;
  for i := 0 to dict^.Capacity - 1 do
  begin
    if e^.occupied and not e^.tombstone then
    begin
      key := KeyName(e^.key);
      if key = 'font' then
      begin
        if isNil(e^.value) then
        begin
          O.FontObj := nil;
          O.St.Font := nil;
        end
        else if ValueToFont(e^.value, O.FontObj) then
          O.St.Font := O.FontObj.Font
        else
        begin
          RuntimeError(Name + '() option "font" must be a Font or nil.');
          Exit;
        end;
      end
      else if key = 'scale' then
      begin
        if not OptNumber(Name, key, e^.value, n) then Exit;
        O.St.Scale := TextScale(n);
      end
      else if key = 'color' then
      begin
        if not ValueToARGB(e^.value, O.Color) then
        begin
          RuntimeError(Name + '() option "color" must be a color.');
          Exit;
        end;
      end
      else if key = 'align' then
      begin
        s := KeyName(e^.value);
        if s = 'left' then O.Align := taLeft
        else if s = 'center' then O.Align := taCenter
        else if s = 'right' then O.Align := taRight
        else
        begin
          RuntimeError(Name + '() option "align" must be "left", "center" or "right".');
          Exit;
        end;
      end
      else if key = 'valign' then
      begin
        s := KeyName(e^.value);
        if s = 'top' then O.VAlign := tvTop
        else if s = 'middle' then O.VAlign := tvMiddle
        else if s = 'bottom' then O.VAlign := tvBottom
        else
        begin
          RuntimeError(Name + '() option "valign" must be "top", "middle" or "bottom".');
          Exit;
        end;
      end
      else if key = 'width' then
      begin
        if not OptNumber(Name, key, e^.value, n) then Exit;
        O.St.WrapWidth := Round(EnsureRange(n, 0.0, MAX_TEXT_SIZE));
      end
      else if key = 'lineHeight' then
      begin
        if not OptNumber(Name, key, e^.value, n) then Exit;
        O.St.LineHeight := Round(EnsureRange(n, 0.0, MAX_TEXT_SIZE));
      end
      else
      begin
        RuntimeError(Name + '() unknown option "' + WideText(key) +
          '" (font, scale, color, align, valign, width, lineHeight).');
        Exit;
      end;
    end;
    Inc(e);
  end;
  Result := True;
end;

function TextBlockHeight(const St: TTextStyle; LineCount: Integer): Int64;
begin
  if LineCount <= 0 then Exit(0);
  Result := Int64(LineCount - 1) * StyleLineStep(St) + StyleGlyphHeight(St);
end;

function MaxLineWidth(const St: TTextStyle; const L: TTextLines): Integer;
var
  i: Integer;
begin
  Result := 0;
  for i := 0 to High(L) do
    Result := Max(Result, TextLineWidth(St, L[i]));
end;

function HasNewline(const S: AnsiString): Boolean;
var
  i: Integer;
begin
  for i := 1 to Length(S) do
    if S[i] = #10 then Exit(True);
  Result := False;
end;

// Lays out and draws S. (X, Y) are target pixels. Horizontal alignment
// is within the wrap width when one is set, else about X; vertical
// alignment is about Y.
procedure DrawTextBlock(X, Y: Integer; const S: AnsiString; const O: TTextOpts);
var
  lines: TTextLines;
  i, lx, lw, step, box: Integer;
  ly: Int64;                 // many tall lines can pass 2^31
  ras: TRaster;
  p: TPaint;
  mask, col: TBlit;
begin
  // The common case, one unwrapped line, skips layout allocations.
  if (O.St.WrapWidth = 0) and (O.VAlign = tvTop) and (O.Align = taLeft) and
     not HasNewline(S) then
  begin
    DrawTextLine(CurRaster, O.St, X, Y, S, MakePaint(O.Color, FAlpha, FBlend),
      MakeBlit((FAlpha * Integer(O.Color shr 24) + 127) div 255, O.Color and $FFFFFF, FBlend),
      MakeBlit(FAlpha, FTint, FBlend));
    Exit;
  end;
  lines := LayoutText(O.St, S);
  step := StyleLineStep(O.St);
  case O.VAlign of
    tvMiddle: ly := Y - TextBlockHeight(O.St, Length(lines)) div 2;
    tvBottom: ly := Y - TextBlockHeight(O.St, Length(lines));
  else
    ly := Y;
  end;
  ras := CurRaster;
  p := MakePaint(O.Color, FAlpha, FBlend);
  mask := MakeBlit((FAlpha * Integer(O.Color shr 24) + 127) div 255,
    O.Color and $FFFFFF, FBlend);
  col := MakeBlit(FAlpha, FTint, FBlend);
  box := O.BoxW;
  if box = 0 then box := O.St.WrapWidth;
  for i := 0 to High(lines) do
  begin
    if ly >= ras.ClipY2 then Break;
    if ly + StyleGlyphHeight(O.St) <= ras.ClipY1 then
    begin
      Inc(ly, step);
      Continue;
    end;
    lx := X;
    if O.Align <> taLeft then
    begin
      lw := TextLineWidth(O.St, lines[i]);
      if box > 0 then
      begin
        if O.Align = taCenter then lx := X + (box - lw) div 2
        else lx := X + box - lw;
      end
      else if O.Align = taCenter then lx := X - lw div 2
      else lx := X - lw;
    end;
    DrawTextLine(ras, O.St, lx, ly, lines[i], p, mask, col);
    Inc(ly, step);
  end;
end;

// drawText(x, y, text [, scale [, color]]): the current font (built-in
// 5x7 unless setFont() chose one). Newlines start a new line.
function drawTextNative(argCount: integer; args: pValue): TValue;
var
  s: AnsiString;
  o: TTextOpts;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 3, 5, 'drawText', 'x, y, text [, scale [, color]]') then Exit;
  if not ArgNums(args, 0, 2, 'drawText') then Exit;
  if not ArgGlyphString(args, 2, 'drawText', s) then Exit;
  o := DefaultTextOpts;
  if argCount >= 4 then
  begin
    if not ArgNums(args, 3, 1, 'drawText') then Exit;
    o.St.Scale := TextScale(GetNumber(args[3]));
  end;
  if argCount = 5 then
    if not ArgColor(args, 4, 'drawText', o.Color) then Exit;
  DrawTextBlock(AsInteger(args[0]) - FCameraX, AsInteger(args[1]) - FCameraY, s, o);
end;

// drawTextEx(x, y, text [, options])
function drawTextExNative(argCount: integer; args: pValue): TValue;
var
  s: AnsiString;
  o: TTextOpts;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 3, 4, 'drawTextEx', 'x, y, text [, options]') then Exit;
  if not ArgNums(args, 0, 2, 'drawTextEx') then Exit;
  if not ArgGlyphString(args, 2, 'drawTextEx', s) then Exit;
  o := DefaultTextOpts;
  if argCount = 4 then
    if not ParseTextOpts(args[3], 'drawTextEx', o) then Exit;
  DrawTextBlock(AsInteger(args[0]) - FCameraX, AsInteger(args[1]) - FCameraY, s, o);
end;

// Shared by measureText and textSize: text, then a scale or options.
function MeasureArgs(argCount: integer; args: pValue; const Name: string;
  out S: AnsiString; out O: TTextOpts): Boolean;
begin
  Result := False;
  if not CheckArgs(argCount, 1, 2, Name, 'text [, scale or options]') then Exit;
  if not ArgGlyphString(args, 0, Name, S) then Exit;
  O := DefaultTextOpts;
  if argCount = 2 then
  begin
    if isNumber(args[1]) then
      O.St.Scale := TextScale(GetNumber(args[1]))
    else if not ParseTextOpts(args[1], Name, O) then
      Exit;
  end;
  Result := True;
end;

// measureText(text [, scale or options]) -> width of the widest line.
function measureTextNative(argCount: integer; args: pValue): TValue;
var
  s: AnsiString;
  o: TTextOpts;
begin
  Result := CreateNilValue;
  if MeasureArgs(argCount, args, 'measureText', s, o) then
    Result := CreateNumber(MaxLineWidth(o.St, LayoutText(o.St, s)));
end;

procedure DictPutNumber(Dict: pObjDictionary; const Key: AnsiString; N: Double);
var
  k: TValue;
begin
  k := CreateStringValue(Key);
  pushStack(VM.Stack, k);
  DictSet(Dict, k, CreateNumber(N), VM.MemTracker);
  Dec(VM.Stack.StackTop);
end;

// textSize(text [, scale or options]) -> ["width": w, "height": h,
// "lines": n], after wrapping.
function textSizeNative(argCount: integer; args: pValue): TValue;
var
  s: AnsiString;
  o: TTextOpts;
  lines: TTextLines;
  dict: pObjDictionary;
begin
  Result := CreateNilValue;
  if not MeasureArgs(argCount, args, 'textSize', s, o) then Exit;
  lines := LayoutText(o.St, s);
  dict := newDictionary(VM.MemTracker);
  Result := CreateObject(pObj(dict));
  pushStack(VM.Stack, Result);   // keep it alive while the keys allocate
  DictPutNumber(dict, 'width', MaxLineWidth(o.St, lines));
  DictPutNumber(dict, 'height', TextBlockHeight(o.St, Length(lines)));
  DictPutNumber(dict, 'lines', Length(lines));
  Dec(VM.Stack.StackTop);
end;

// drawTextCentered(y, text [, scale [, color]]): each line centred
// horizontally on the current target.
function drawTextCenteredNative(argCount: integer; args: pValue): TValue;
var
  s: AnsiString;
  o: TTextOpts;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 2, 4, 'drawTextCentered', 'y, text [, scale [, color]]') then Exit;
  if not ArgNums(args, 0, 1, 'drawTextCentered') then Exit;
  if not ArgGlyphString(args, 1, 'drawTextCentered', s) then Exit;
  o := DefaultTextOpts;
  if argCount >= 3 then
  begin
    if not ArgNums(args, 2, 1, 'drawTextCentered') then Exit;
    o.St.Scale := TextScale(GetNumber(args[2]));
  end;
  if argCount = 4 then
    if not ArgColor(args, 3, 'drawTextCentered', o.Color) then Exit;
  o.Align := taCenter;
  o.BoxW := TargetBuf.Width;
  DrawTextBlock(0, AsInteger(args[0]) - FCameraY, s, o);
end;

// createFont(image, glyphW, glyphH, chars [, options]): options are
// spacing (1), proportional (false), spaceWidth (glyphW / 2),
// lineHeight (glyphH + 2) and colored (false).
function createFontNative(argCount: integer; args: pValue): TValue;
var
  img: TGfxImage;
  chars, key: AnsiString;
  gw, gh, spacing, spaceW, lineH, i: Integer;
  size: array[0..1] of Integer;
  prop, colored: Boolean;
  dict: pObjDictionary;
  e: pDictEntry;
  n: Double;
  err: string;
  bf: TBitmapFont;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 4, 5, 'createFont', 'image, glyphW, glyphH, chars [, options]') then Exit;
  if not ArgImage(args, 0, 'createFont', img) then Exit;
  if not ArgWholes(args, 1, 'createFont', 'glyphW,glyphH', size) then Exit;
  if not ArgGlyphString(args, 3, 'createFont', chars) then Exit;
  gw := size[0];
  gh := size[1];
  if (gw <= 0) or (gh <= 0) or (chars = '') then
  begin
    RuntimeError('createFont() needs a positive glyph size and at least one character.');
    Exit;
  end;
  spacing := 1;
  prop := False;
  spaceW := Max(1, gw div 2);
  lineH := 0;
  colored := False;
  if argCount = 5 then
  begin
    if not isDictionary(args[4]) then
    begin
      RuntimeError('createFont() options must be a dictionary.');
      Exit;
    end;
    dict := pObjDictionary(GetObject(args[4]));
    e := dict^.Entries;
    for i := 0 to dict^.Capacity - 1 do
    begin
      if e^.occupied and not e^.tombstone then
      begin
        key := KeyName(e^.key);
        if key = 'spacing' then
        begin
          if not OptNumber('createFont', key, e^.value, n) then Exit;
          spacing := Round(EnsureRange(n, -MAX_FONT_GAP, MAX_FONT_GAP));
        end
        else if key = 'spaceWidth' then
        begin
          if not OptNumber('createFont', key, e^.value, n) then Exit;
          spaceW := Round(EnsureRange(n, 0.0, MAX_FONT_GAP));
        end
        else if key = 'lineHeight' then
        begin
          if not OptNumber('createFont', key, e^.value, n) then Exit;
          lineH := Round(EnsureRange(n, 1.0, MAX_FONT_GAP));
        end
        else if key = 'proportional' then
        begin
          if not OptBool('createFont', key, e^.value, prop) then Exit;
        end
        else if key = 'colored' then
        begin
          if not OptBool('createFont', key, e^.value, colored) then Exit;
        end
        else
        begin
          RuntimeError('createFont() unknown option "' + WideText(key) +
            '" (spacing, proportional, spaceWidth, lineHeight, colored).');
          Exit;
        end;
      end;
      Inc(e);
    end;
  end;
  bf := CreateBitmapFont(img.Buf, img.RX, img.RY, img.W, img.H, gw, gh, chars,
    spacing, prop, spaceW, lineH, colored, err);
  if bf = nil then
  begin
    RuntimeError('createFont(): ' + err + '.');
    Exit;
  end;
  Result := NewFontValue(bf);
end;

// systemFont(face, sizePx [, options]): an installed Windows font
// ("Segoe UI", "Consolas") rendered anti-aliased at sizePx (4 to 512)
// pixels high, as a Font for setFont / drawTextEx. Options: bold (false).
// Runtime error if the font isn't installed. Printable ASCII only.
function systemFontNative(argCount: integer; args: pValue): TValue;
var
  face, key: AnsiString;
  bold: Boolean;
  dict: pObjDictionary;
  e: pDictEntry;
  i: Integer;
  err: string;
  bf: TBitmapFont;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 2, 3, 'systemFont', 'face, sizePx [, options]') then Exit;
  if not ArgString(args, 0, 'systemFont', face) then Exit;
  if not ArgNums(args, 1, 1, 'systemFont') then Exit;
  if (AsInteger(args[1]) < 4) or (AsInteger(args[1]) > 512) then
  begin
    RuntimeError('systemFont() size must be from 4 to 512 pixels.');
    Exit;
  end;
  bold := False;
  if argCount = 3 then
  begin
    if not isDictionary(args[2]) then
    begin
      RuntimeError('systemFont() options must be a dictionary.');
      Exit;
    end;
    dict := pObjDictionary(GetObject(args[2]));
    e := dict^.Entries;
    for i := 0 to dict^.Capacity - 1 do
    begin
      if e^.occupied and not e^.tombstone then
      begin
        key := KeyName(e^.key);
        if key = 'bold' then
        begin
          if not OptBool('systemFont', key, e^.value, bold) then Exit;
        end
        else
        begin
          RuntimeError('systemFont() unknown option "' + WideText(key) + '" (bold).');
          Exit;
        end;
      end;
      Inc(e);
    end;
  end;
  bf := CreateSystemFont(Utf8BytesToWide(PAnsiChar(face), Length(face)), AsInteger(args[1]), bold, err);
  if bf = nil then
  begin
    RuntimeError('systemFont(): ' + err + '.');
    Exit;
  end;
  Result := NewFontValue(bf);
end;

// setFont(font | nil): the font drawText, drawTextEx and the measures use
// by default. nil is the built-in 5x7 font.
function setFontNative(argCount: integer; args: pValue): TValue;
var
  f: TGfxFont;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 1, 1, 'setFont', 'font or nil') then Exit;
  if isNil(args[0]) then
    SetCurrentFont(nil)
  else if ValueToFont(args[0], f) then
    SetCurrentFont(f)
  else
    RuntimeError('setFont() argument must be a Font or nil.');
end;

function FontOf(instance: Pointer): TBitmapFont; inline;
begin
  Result := TGfxFont(instance).Font;
end;

function Font_height(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(FontOf(instance).GlyphH);
end;

function Font_lineHeight(instance: Pointer; argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(FontOf(instance).LineHeight);
end;

// font.has(ch) -> true if the font has a glyph for the first character.
function Font_has(instance: Pointer; argCount: integer; args: pValue): TValue;
var
  s: AnsiString;
  ch: TArray<Cardinal>;
begin
  Result := CreateNilValue;
  if not CheckArgs(argCount, 1, 1, 'has', 'character') then Exit;
  if not ArgString(args, 0, 'has', s) then Exit;
  ch := TextChars(Copy(s, 1, 4));   // the first character is at most 4 bytes
  Result := CreateBoolean((ch <> nil) and (ch[0] < 256) and
    FontOf(instance).Glyphs[AnsiChar(ch[0])].Present);
end;

{ ---- Registration ---------------------------------------------------------- }

function Method(const Name: AnsiString; Fn: TNativeMethodFn): TNativeMethod;
begin
  Result.name := Name;
  Result.fn := Fn;
end;

// The end of a run, while its VM still exists: nothing else lets go of an image
// or font that is in use here, and its memory is counted in that VM.
procedure GfxShutdown;
begin
  SetTargetImage(nil);
  SetCurrentFont(nil);
end;

procedure RegisterGfxNatives;
begin
  FCameraX := 0;
  FCameraY := 0;
  FClipActive := False;
  ResetDrawState;

  registerNativeClass('Image', [
    Method('width', Image_width), Method('height', Image_height),
    Method('getPixel', Image_getPixel), Method('setPixel', Image_setPixel),
    Method('clear', Image_clear), Method('copy', Image_copy),
    Method('flipped', Image_flipped), Method('save', Image_save),
    Method('region', Image_region), Method('isRegion', Image_isRegion)], ImageDestroy);
  registerNativeClass('SpriteSheet', [
    Method('frame', Sheet_frame), Method('count', Sheet_count),
    Method('cols', Sheet_cols), Method('rows', Sheet_rows),
    Method('frameWidth', Sheet_frameWidth), Method('frameHeight', Sheet_frameHeight),
    Method('image', Sheet_image)], SheetDestroy);
  registerNativeClass('Animation', [
    Method('update', Anim_update), Method('frame', Anim_frame),
    Method('index', Anim_index), Method('setIndex', Anim_setIndex),
    Method('count', Anim_count), Method('reset', Anim_reset),
    Method('play', Anim_play), Method('pause', Anim_pause),
    Method('isPlaying', Anim_isPlaying), Method('finished', Anim_finished),
    Method('fps', Anim_fps), Method('setFps', Anim_setFps),
    Method('setMode', Anim_setMode), Method('draw', Anim_draw)], AnimDestroy);
  registerNativeClass('Font', [
    Method('height', Font_height), Method('lineHeight', Font_lineHeight),
    Method('has', Font_has)], FontDestroy);
  registerNativeClass('Tilemap', [
    Method('set', Tilemap_set), Method('get', Tilemap_get),
    Method('fill', Tilemap_fill), Method('tileAt', Tilemap_tileAt),
    Method('cols', Tilemap_cols), Method('rows', Tilemap_rows),
    Method('tileWidth', Tilemap_tileWidth), Method('tileHeight', Tilemap_tileHeight)],
    TilemapDestroy);
  GImageClass := findNativeClass('Image');
  GTilemapClass := findNativeClass('Tilemap');
  GSheetClass := findNativeClass('SpriteSheet');
  GAnimClass := findNativeClass('Animation');
  GFontClass := findNativeClass('Font');

  // Draw state
  defineNative('clearCanvas', clearCanvasNative, -1);
  defineNative('setColor', setColorNative, -1);
  defineNative('rgb', rgbNative, 3);
  defineNative('rgba', rgbaNative, 4);
  defineNative('setAlpha', setAlphaNative, 1);
  defineNative('setBlendMode', setBlendModeNative, 1);
  defineNative('setTint', setTintNative, -1);
  defineNative('resetDrawState', resetDrawStateNative, 0);
  defineNative('setCamera', setCameraNative, 2);
  defineNative('setClipRect', setClipRectNative, 4);
  defineNative('clearClipRect', clearClipRectNative, 0);
  defineNative('setTarget', setTargetNative, 1);
  defineNative('getPixel', getPixelNative, 2);
  defineNative('canvasHash', canvasHashNative, 0);
  defineNative('saveCanvasPNG', saveCanvasPNGNative, 1);
  // Primitives
  defineNative('fillRect', fillRectNative, -1);
  defineNative('drawRect', drawRectNative, -1);
  defineNative('drawLine', drawLineNative, -1);
  defineNative('drawLineAA', drawLineAANative, -1);
  defineNative('drawCircle', drawCircleNative, -1);
  defineNative('fillCircle', fillCircleNative, -1);
  defineNative('drawTriangle', drawTriangleNative, -1);
  defineNative('drawTriangleAA', drawTriangleAANative, -1);
  defineNative('fillTriangle', fillTriangleNative, -1);
  defineNative('drawPixel', drawPixelNative, -1);
  defineNative('drawPixels', drawPixelsNative, -1);
  // Text
  defineNative('drawText', drawTextNative, -1);
  defineNative('drawTextCentered', drawTextCenteredNative, -1);
  defineNative('measureText', measureTextNative, -1);
  defineNative('drawTextEx', drawTextExNative, -1);
  defineNative('textSize', textSizeNative, -1);
  defineNative('createFont', createFontNative, -1);
  defineNative('systemFont', systemFontNative, -1);
  defineNative('setFont', setFontNative, 1);
  // Images and tilemaps
  defineNative('createImage', createImageNative, -1);
  defineNative('loadImage', loadImageNative, -1);
  defineNative('drawImage', drawImageNative, 3);
  defineNative('drawImageScaled', drawImageScaledNative, 4);
  defineNative('drawImageRotated', drawImageRotatedNative, 5);
  defineNative('drawImageEx', drawImageExNative, -1);
  defineNative('drawNineSlice', drawNineSliceNative, 9);
  defineNative('createSpriteSheet', createSpriteSheetNative, -1);
  defineNative('createAnimation', createAnimationNative, -1);
  defineNative('createTilemap', createTilemapNative, 4);
  defineNative('drawTilemap', drawTilemapNative, 3);
end;

initialization
  RegisterNativeShutdown(GfxShutdown);

end.
