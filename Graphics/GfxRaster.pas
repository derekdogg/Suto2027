unit GfxRaster;

// Rasterisers for the Suto graphics engine, drawing into a TPixelBuffer.
//
// PIXEL FORMAT. Every buffer holds 32-bit PREMULTIPLIED BGRA:
//   bits 24..31 alpha, 16..23 red, 8..15 green, 0..7 blue,
// with each colour channel already multiplied by alpha (so c <= a).
// Fully transparent is 0. Fully opaque colours look exactly like the
// engine's old non-premultiplied format ($FFRRGGBB), which is why opaque
// drawing stays bit-identical to the original engine.
//
// Premultiplied alpha keeps "source over destination" to one multiply per
// channel (out = src + dst * (255 - srcA) / 255) and makes averaging
// samples (rotation supersampling) correct at transparent edges.
//
// TARGETS AND CLIPPING. A TRaster names the buffer plus a clip rectangle
// [ClipX1, ClipX2) x [ClipY1, ClipY2), which must lie inside the buffer.
// Every routine clips to it; callers apply camera offsets themselves.
//
// PAINT. Primitives take a TPaint (MakePaint): a premultiplied colour and
// a blend mode. Solid paints (opaque colour, normal blend) take plain-store
// fast paths; anything else blends per pixel.
//
// BLITS. Image draws take a TBlit (MakeBlit): global opacity, a tint
// multiplied into the source colour, a blend mode, and flips.

interface

uses
  GfxCore;

type
  TBlendMode = (bmNormal, bmAdd, bmMultiply);

  TRaster = record
    Buf: TPixelBuffer;
    ClipX1, ClipY1, ClipX2, ClipY2: Integer;
  end;

  TPaint = record
    Color: Cardinal;     // premultiplied BGRA
    Blend: TBlendMode;
    Solid: Boolean;      // alpha 255 and bmNormal: plain stores
  end;

  TBlit = record
    Alpha: Integer;      // 0..255 opacity multiplier
    Tint: Cardinal;      // $00RRGGBB multiplier, $FFFFFF = no tint
    Blend: TBlendMode;
    FlipX, FlipY: Boolean;
    Plain: Boolean;      // no opacity, no tint, normal blend
  end;

// Full-buffer raster (clip = whole buffer).
function RasterFor(Buf: TPixelBuffer): TRaster;
// Intersect the raster's clip with a rectangle (x, y, w, h).
procedure ClipRaster(var R: TRaster; X, Y, W, H: Integer);

// $AARRGGBB (straight alpha) <-> premultiplied BGRA.
function Premultiply(ARGB: Cardinal): Cardinal;
function Unpremultiply(P: Cardinal): Cardinal;

function MakePaint(ARGB: Cardinal; Opacity: Integer = 255;
  Blend: TBlendMode = bmNormal): TPaint;
function MakeBlit(Opacity: Integer = 255; Tint: Cardinal = $FFFFFF;
  Blend: TBlendMode = bmNormal; FlipX: Boolean = False;
  FlipY: Boolean = False): TBlit;

// Combine premultiplied source S onto destination D.
function BlendPixel(D, S: Cardinal; Mode: TBlendMode): Cardinal;
// Premultiplied source-over, and BlendPixel with the normal mode inlined.
function Over(D, S: Cardinal): Cardinal; inline;
function BlendFast(D, S: Cardinal; Mode: TBlendMode): Cardinal; inline;
// N pixels at D := Over(D, S) for one translucent colour S.
procedure SpanOver(D: PCardinal; N: Integer; S: Cardinal);
// Scale every channel of premultiplied P by A/255.
function ScalePixel(P: Cardinal; A: Integer): Cardinal; inline;

// True when no pixel of Buf has alpha < 255.
function IsFullyOpaque(Buf: TPixelBuffer): Boolean;
// True when no pixel of the rectangle (inside Buf) has alpha < 255.
function IsRectOpaque(Buf: TPixelBuffer; X, Y, W, H: Integer): Boolean;

// -- Primitives (integer coordinates in target pixels) --
procedure PutPixel(const R: TRaster; X, Y: Integer; const P: TPaint); inline;
procedure HSpan(const R: TRaster; X1, X2, Y: Integer; const P: TPaint); inline;  // inclusive X1..X2
procedure FillRect(const R: TRaster; X, Y, W, H: Integer; const P: TPaint);
procedure DrawRect(const R: TRaster; X, Y, W, H: Integer; const P: TPaint);
procedure DrawLine(const R: TRaster; X1, Y1, X2, Y2: Integer; const P: TPaint);
procedure DrawLineAA(const R: TRaster; FX1, FY1, FX2, FY2: Single; const P: TPaint);
procedure DrawCircle(const R: TRaster; CX, CY, Radius: Integer; const P: TPaint);
procedure FillCircle(const R: TRaster; CX, CY, Radius: Integer; const P: TPaint);
procedure DrawTriangle(const R: TRaster; X1, Y1, X2, Y2, X3, Y3: Integer; const P: TPaint);
procedure DrawTriangleAA(const R: TRaster; X1, Y1, X2, Y2, X3, Y3: Single; const P: TPaint);
procedure FillTriangle(const R: TRaster; X0, Y0, X1, Y1, X2, Y2: Integer; const P: TPaint);

// -- Image blits. (SX, SY, SW, SH) is the source region in Src. --
// 1:1 copy with its top-left at (DX, DY). SrcOpaque enables a row-copy
// fast path when the blit is also Plain.
procedure Blit(const R: TRaster; Src: TPixelBuffer; SX, SY, SW, SH,
  DX, DY: Integer; const B: TBlit; SrcOpaque: Boolean = False);
// Nearest-neighbour stretch of the region onto (DX, DY, DW, DH).
procedure BlitScaled(const R: TRaster; Src: TPixelBuffer; SX, SY, SW, SH,
  DX, DY, DW, DH: Integer; const B: TBlit);
// Rotate/scale the region about (OriginX, OriginY), given in region
// pixels, and place that origin at (X, Y). AngleDeg is clockwise.
// Axis-aligned angles sample nearest-neighbour; other angles take 2x2
// supersamples so rotated edges are antialiased.
procedure BlitTransformed(const R: TRaster; Src: TPixelBuffer;
  SX, SY, SW, SH: Integer; X, Y: Integer; ScaleX, ScaleY, AngleDeg,
  OriginX, OriginY: Double; const B: TBlit);

implementation

{$POINTERMATH ON}

uses
  System.Math;

const
  OPAQUE = Cardinal($FF000000);

// Exact round(x / 255) for 0 <= x <= 255*255.
function Div255(X: Cardinal): Cardinal; inline;
begin
  Inc(X, 128);
  Result := (X + (X shr 8)) shr 8;
end;

function RasterFor(Buf: TPixelBuffer): TRaster;
begin
  Result.Buf := Buf;
  Result.ClipX1 := 0;
  Result.ClipY1 := 0;
  Result.ClipX2 := Buf.Width;
  Result.ClipY2 := Buf.Height;
end;

procedure ClipRaster(var R: TRaster; X, Y, W, H: Integer);
begin
  if X > R.ClipX1 then R.ClipX1 := X;
  if Y > R.ClipY1 then R.ClipY1 := Y;
  // Int64: setClipRect(0, 0, 2147483647, ...) wrapped round to an empty clip.
  if Int64(X) + W < R.ClipX2 then R.ClipX2 := Integer(Max(Int64(X) + W, Int64(Low(Integer))));
  if Int64(Y) + H < R.ClipY2 then R.ClipY2 := Integer(Max(Int64(Y) + H, Int64(Low(Integer))));
  if R.ClipX2 < R.ClipX1 then R.ClipX2 := R.ClipX1;
  if R.ClipY2 < R.ClipY1 then R.ClipY2 := R.ClipY1;
end;

function Premultiply(ARGB: Cardinal): Cardinal;
var
  a: Cardinal;
begin
  a := ARGB shr 24;
  if a = 255 then Exit(ARGB);
  if a = 0 then Exit(0);
  Result := (a shl 24) or
            (Div255(((ARGB shr 16) and $FF) * a) shl 16) or
            (Div255(((ARGB shr 8) and $FF) * a) shl 8) or
             Div255((ARGB and $FF) * a);
end;

function Unpremultiply(P: Cardinal): Cardinal;
var
  a: Cardinal;
  function Ch(c: Cardinal): Cardinal;
  begin
    Result := (c * 255 + a div 2) div a;
    if Result > 255 then Result := 255;
  end;
begin
  a := P shr 24;
  if a = 255 then Exit(P);
  if a = 0 then Exit(0);
  Result := (a shl 24) or (Ch((P shr 16) and $FF) shl 16) or
            (Ch((P shr 8) and $FF) shl 8) or Ch(P and $FF);
end;

function ScalePixel(P: Cardinal; A: Integer): Cardinal;
var
  rb, ag: Cardinal;
begin
  if A >= 255 then Exit(P);
  if A <= 0 then Exit(0);
  // Two channels per multiply ("SWAR"): red+blue, then alpha+green.
  rb := (P and $00FF00FF) * Cardinal(A) + $00800080;
  rb := ((rb + ((rb shr 8) and $00FF00FF)) shr 8) and $00FF00FF;
  ag := ((P shr 8) and $00FF00FF) * Cardinal(A) + $00800080;
  ag := (ag + ((ag shr 8) and $00FF00FF)) and $FF00FF00;
  Result := rb or ag;
end;

function MakePaint(ARGB: Cardinal; Opacity: Integer; Blend: TBlendMode): TPaint;
begin
  if Opacity < 0 then Opacity := 0 else if Opacity > 255 then Opacity := 255;
  Result.Color := ScalePixel(Premultiply(ARGB), Opacity);
  Result.Blend := Blend;
  Result.Solid := (Result.Color shr 24 = 255) and (Blend = bmNormal);
end;

function MakeBlit(Opacity: Integer; Tint: Cardinal; Blend: TBlendMode;
  FlipX, FlipY: Boolean): TBlit;
begin
  if Opacity < 0 then Opacity := 0 else if Opacity > 255 then Opacity := 255;
  Result.Alpha := Opacity;
  Result.Tint := Tint and $FFFFFF;
  Result.Blend := Blend;
  Result.FlipX := FlipX;
  Result.FlipY := FlipY;
  Result.Plain := (Opacity = 255) and (Result.Tint = $FFFFFF) and (Blend = bmNormal);
end;

// Premultiplied source-over: S + D * (255 - Sa) / 255, two channels per
// multiply.
function Over(D, S: Cardinal): Cardinal; inline;
var
  ia, rb, ag: Cardinal;
begin
  ia := 255 - (S shr 24);
  rb := (D and $00FF00FF) * ia + $00800080;
  rb := ((rb + ((rb shr 8) and $00FF00FF)) shr 8) and $00FF00FF;
  ag := ((D shr 8) and $00FF00FF) * ia + $00800080;
  ag := (ag + ((ag shr 8) and $00FF00FF)) and $FF00FF00;
  Result := S + (rb or ag);
end;

function BlendPixel(D, S: Cardinal; Mode: TBlendMode): Cardinal;
var
  sa: Cardinal;
  sc, dc, da, i: Cardinal;
  shift: Integer;
begin
  case Mode of
    bmNormal:
      begin
        if S >= OPAQUE then Exit(S);
        if S = 0 then Exit(D);
        Result := Over(D, S);
      end;
    bmAdd:
      begin
        // Saturating add, two channels per add: a lane that overflows has
        // bit 8 set, which becomes an all-ones lane.
        sc := (D and $00FF00FF) + (S and $00FF00FF);
        sc := (sc or (((sc and $01000100) shr 8) * $FF)) and $00FF00FF;
        dc := ((D shr 8) and $00FF00FF) + ((S shr 8) and $00FF00FF);
        dc := (dc or (((dc and $01000100) shr 8) * $FF)) and $00FF00FF;
        Result := sc or (dc shl 8);
      end;
  else // bmMultiply: S*D + S*(1-Da) + D*(1-Sa), alpha = Sa + Da - Sa*Da
    begin
      sa := S shr 24;
      da := D shr 24;
      Result := (sa + da - Div255(sa * da)) shl 24;
      for i := 0 to 2 do
      begin
        shift := i * 8;
        sc := (S shr shift) and $FF;
        dc := (D shr shift) and $FF;
        sc := Div255(sc * dc) + Div255(sc * (255 - da)) + Div255(dc * (255 - sa));
        if sc > 255 then sc := 255;
        Result := Result or (sc shl shift);
      end;
    end;
  end;
end;

// BlendPixel with the normal mode inlined (the hot case in every loop).
function BlendFast(D, S: Cardinal; Mode: TBlendMode): Cardinal; inline;
begin
  if Mode = bmNormal then
  begin
    if S >= $FF000000 then Result := S
    else if S = 0 then Result := D
    else Result := Over(D, S);
  end
  else
    Result := BlendPixel(D, S, Mode);
end;

function IsFullyOpaque(Buf: TPixelBuffer): Boolean;
begin
  if Buf = nil then Exit(False);
  Result := IsRectOpaque(Buf, 0, 0, Buf.Width, Buf.Height);
end;

function IsRectOpaque(Buf: TPixelBuffer; X, Y, W, H: Integer): Boolean;
var
  p, e: PCardinal;
  row: Integer;
begin
  if (Buf = nil) or (W <= 0) or (H <= 0) then Exit(False);
  for row := Y to Y + H - 1 do
  begin
    p := PCardinal(Buf.ScanLine[row]) + X;
    e := p + W;
    while p < e do
    begin
      if p^ < OPAQUE then Exit(False);
      Inc(p);
    end;
  end;
  Result := True;
end;

// Floor and truncation for |X| < 2^31 in two SSE2 instructions. Win64
// Trunc/Floor are RTL calls (System.@Trunc), which dominated the AA line
// and the rotated blit. Same results as Math.Floor / Trunc in that range.
function FastFloor(X: Double): Integer;
asm
  .NOFRAME
  cvttsd2si eax, xmm0
  cvtsi2sd  xmm1, eax
  comisd    xmm1, xmm0     // truncated > X only for negative non-integers
  jbe       @done
  dec       eax
@done:
end;

function FastTrunc(X: Double): Integer;
asm
  .NOFRAME
  cvttsd2si eax, xmm0
end;

{ ---- Primitives ---------------------------------------------------------- }

procedure PlotUnchecked(const R: TRaster; X, Y: Integer; const P: TPaint); inline;
var
  d: PCardinal;
begin
  d := PCardinal(R.Buf.ScanLine[Y]) + X;
  if P.Solid then d^ := P.Color
  else d^ := BlendFast(d^, P.Color, P.Blend);
end;

procedure PutPixel(const R: TRaster; X, Y: Integer; const P: TPaint);
begin
  if (X >= R.ClipX1) and (X < R.ClipX2) and (Y >= R.ClipY1) and (Y < R.ClipY2) then
    PlotUnchecked(R, X, Y, P);
end;

// N pixels at D := Over(D, S) for a constant translucent S, two pixels per
// 64-bit operation. Each 16-bit lane does exactly what Over does per
// channel (products <= 255*255+128+254 fit a lane), so results match.
procedure SpanOver(D: PCardinal; N: Integer; S: Cardinal);
const
  M = UInt64($00FF00FF00FF00FF);
  HALF = UInt64($0080008000800080);
var
  ia: UInt64;
  s64, d64, rb, ag: UInt64;
  p: PUInt64;
begin
  if S = 0 then Exit;
  ia := 255 - (S shr 24);
  s64 := UInt64(S) or (UInt64(S) shl 32);
  p := PUInt64(D);
  while N >= 2 do
  begin
    d64 := p^;
    rb := (d64 and M) * ia + HALF;
    rb := ((rb + ((rb shr 8) and M)) shr 8) and M;
    ag := ((d64 shr 8) and M) * ia + HALF;
    ag := (ag + ((ag shr 8) and M)) and not M;
    p^ := s64 + (rb or ag);
    Inc(p);
    Dec(N, 2);
  end;
  if N = 1 then
    PCardinal(p)^ := Over(PCardinal(p)^, S);
end;

procedure SpanUnchecked(const R: TRaster; X1, X2, Y: Integer; const P: TPaint); inline;
var
  d, e: PCardinal;
begin
  d := PCardinal(R.Buf.ScanLine[Y]) + X1;
  if P.Solid then
    FillDWord(d^, X2 - X1 + 1, P.Color)
  else if P.Blend = bmNormal then
    SpanOver(d, X2 - X1 + 1, P.Color)
  else
  begin
    e := d + (X2 - X1 + 1);
    while d < e do
    begin
      d^ := BlendFast(d^, P.Color, P.Blend);
      Inc(d);
    end;
  end;
end;

procedure HSpan(const R: TRaster; X1, X2, Y: Integer; const P: TPaint);
begin
  if (Y < R.ClipY1) or (Y >= R.ClipY2) then Exit;
  if X1 < R.ClipX1 then X1 := R.ClipX1;
  if X2 >= R.ClipX2 then X2 := R.ClipX2 - 1;
  if X1 > X2 then Exit;
  SpanUnchecked(R, X1, X2, Y, P);
end;

// Coordinates arrive as any 32-bit value (huge numbers saturate to
// +-2^31), so X + W and the like are worked out in Int64, and loops only
// run over the rows and columns inside the clip rectangle. Without that,
// sums wrapped round and a 2^31-pixel rectangle or circle took seconds or
// hung (fuzzer: drawLine / drawLineAA / fillCircle with huge values).

// v clamped to just outside the clip range on either side: enough for
// HSpan's own clipping, and always a valid Integer.
function ClampX(const R: TRaster; v: Int64): Integer; inline;
begin
  if v < R.ClipX1 - 1 then Result := R.ClipX1 - 1
  else if v > R.ClipX2 then Result := R.ClipX2
  else Result := Integer(v);
end;

procedure FillRect(const R: TRaster; X, Y, W, H: Integer; const P: TPaint);
var
  x1, y1, x2, y2: Int64;
  py: Integer;
begin
  x1 := X; y1 := Y; x2 := Int64(X) + W; y2 := Int64(Y) + H;
  if x1 < R.ClipX1 then x1 := R.ClipX1;
  if y1 < R.ClipY1 then y1 := R.ClipY1;
  if x2 > R.ClipX2 then x2 := R.ClipX2;
  if y2 > R.ClipY2 then y2 := R.ClipY2;
  if (x1 >= x2) or (y1 >= y2) then Exit;
  for py := Integer(y1) to Integer(y2) - 1 do
    SpanUnchecked(R, Integer(x1), Integer(x2) - 1, py, P);
end;

procedure DrawRect(const R: TRaster; X, Y, W, H: Integer; const P: TPaint);
var
  py, pyFrom, pyTo: Integer;
  right, bottom: Int64;
begin
  if (W <= 0) or (H <= 0) then Exit;
  right := Int64(X) + W - 1;
  bottom := Int64(Y) + H - 1;
  HSpan(R, ClampX(R, X), ClampX(R, right), Y, P);
  if (H > 1) and (bottom < R.ClipY2) then
    HSpan(R, ClampX(R, X), ClampX(R, right), Integer(bottom), P);
  // Side edges exclude the corner rows already drawn, so blended colours
  // never double up at the corners. Only the rows inside the clip.
  if (Int64(Y) + 1 > R.ClipY2 - 1) or (bottom - 1 < R.ClipY1) then Exit;
  pyFrom := R.ClipY1;
  if Int64(Y) + 1 > pyFrom then pyFrom := Integer(Int64(Y) + 1);
  pyTo := R.ClipY2 - 1;
  if bottom - 1 < pyTo then pyTo := Integer(bottom - 1);
  for py := pyFrom to pyTo do
  begin
    PutPixel(R, X, py, P);
    if (W > 1) and (right < R.ClipX2) then
      PutPixel(R, Integer(right), py, P);
  end;
end;

const
  CS_INSIDE = 0;
  CS_LEFT   = 1;
  CS_RIGHT  = 2;
  CS_BOTTOM = 4;
  CS_TOP    = 8;

function CSOutCode(x, y, xmin, ymin, xmax, ymax: Integer): Integer; inline;
begin
  Result := CS_INSIDE;
  if x < xmin then Result := Result or CS_LEFT
  else if x > xmax then Result := Result or CS_RIGHT;
  if y < ymin then Result := Result or CS_TOP
  else if y > ymax then Result := Result or CS_BOTTOM;
end;

// Cohen-Sutherland: trims the segment to the inclusive rectangle in place.
// False when nothing is left. Runs once before Bresenham, so the stepping
// loop needs no per-pixel clip test.
// The intersection maths is in Double: with an endpoint near +-2^31 (a
// coordinate of 1e308 saturates to that) the Integer differences overflowed
// and wrapped, the clipped points came out anywhere, and the loop could
// bounce between edges forever (fuzzer finding 23740c32, a hang). Each pass
// moves one endpoint onto an edge, so a few passes always suffice; the cap is
// only a backstop.
function ClipLine(var x1, y1, x2, y2: Integer;
  xmin, ymin, xmax, ymax: Integer): Boolean;
const
  MAX_PASSES = 8;
var
  outcode0, outcode1, outcodeOut, pass: Integer;
  x, y: Double;
begin
  outcode0 := CSOutCode(x1, y1, xmin, ymin, xmax, ymax);
  outcode1 := CSOutCode(x2, y2, xmin, ymin, xmax, ymax);
  for pass := 1 to MAX_PASSES do
  begin
    if (outcode0 or outcode1) = 0 then Exit(True);
    if (outcode0 and outcode1) <> 0 then Exit(False);
    if outcode0 <> 0 then outcodeOut := outcode0 else outcodeOut := outcode1;
    if (outcodeOut and CS_TOP) <> 0 then
    begin
      x := x1 + (Double(x2) - x1) * (Double(ymin) - y1) / (Double(y2) - y1);
      y := ymin;
    end
    else if (outcodeOut and CS_BOTTOM) <> 0 then
    begin
      x := x1 + (Double(x2) - x1) * (Double(ymax) - y1) / (Double(y2) - y1);
      y := ymax;
    end
    else if (outcodeOut and CS_RIGHT) <> 0 then
    begin
      y := y1 + (Double(y2) - y1) * (Double(xmax) - x1) / (Double(x2) - x1);
      x := xmax;
    end
    else
    begin
      y := y1 + (Double(y2) - y1) * (Double(xmin) - x1) / (Double(x2) - x1);
      x := xmin;
    end;
    // The other coordinate lands within the clip range up to rounding; keep
    // it there so the point doesn't step back outside.
    if x < xmin - 1 then x := xmin - 1 else if x > xmax + 1 then x := xmax + 1;
    if y < ymin - 1 then y := ymin - 1 else if y > ymax + 1 then y := ymax + 1;
    if outcodeOut = outcode0 then
    begin
      x1 := Round(x); y1 := Round(y);
      outcode0 := CSOutCode(x1, y1, xmin, ymin, xmax, ymax);
    end
    else
    begin
      x2 := Round(x); y2 := Round(y);
      outcode1 := CSOutCode(x2, y2, xmin, ymin, xmax, ymax);
    end;
  end;
  Result := (outcode0 or outcode1) = 0;
end;

procedure DrawLine(const R: TRaster; X1, Y1, X2, Y2: Integer; const P: TPaint);
var
  dx, dy, sx, sy, err, e2: Integer;
begin
  if (R.ClipX2 <= R.ClipX1) or (R.ClipY2 <= R.ClipY1) then Exit;
  if not ClipLine(X1, Y1, X2, Y2, R.ClipX1, R.ClipY1, R.ClipX2 - 1, R.ClipY2 - 1) then
    Exit;
  dx := Abs(X2 - X1);
  dy := -Abs(Y2 - Y1);
  if X1 < X2 then sx := 1 else sx := -1;
  if Y1 < Y2 then sy := 1 else sy := -1;
  err := dx + dy;
  while True do
  begin
    PlotUnchecked(R, X1, Y1, P);
    if (X1 = X2) and (Y1 = Y2) then Break;
    e2 := 2 * err;
    if e2 >= dy then begin err := err + dy; X1 := X1 + sx; end;
    if e2 <= dx then begin err := err + dx; Y1 := Y1 + sy; end;
  end;
end;

// Coverage-weighted plot for the antialiased line. For a solid paint this
// is the original engine's blend (a = Trunc(intensity * 256), result alpha
// forced opaque), so AA output stays bit-identical; other paints scale the
// premultiplied colour by the coverage and blend normally.
procedure PlotCoverage(const R: TRaster; X, Y: Integer; Intensity: Single;
  const P: TPaint);
var
  dst: PCardinal;
  d, a, ia: Cardinal;
begin
  if (X < R.ClipX1) or (X >= R.ClipX2) or (Y < R.ClipY1) or (Y >= R.ClipY2) then Exit;
  if Intensity <= 0 then Exit;
  dst := PCardinal(R.Buf.ScanLine[Y]) + X;
  if Intensity >= 1.0 then
  begin
    if P.Solid then dst^ := P.Color
    else dst^ := BlendFast(dst^, P.Color, P.Blend);
    Exit;
  end;
  a := FastTrunc(Intensity * 256);
  if a = 0 then Exit;
  if P.Solid then
  begin
    ia := 256 - a;
    d := dst^;
    dst^ := ((((P.Color and $FF) * a + (d and $FF) * ia) shr 8)) or
            ((((P.Color shr 8) and $FF) * a + ((d shr 8) and $FF) * ia) shr 8) shl 8 or
            ((((P.Color shr 16) and $FF) * a + ((d shr 16) and $FF) * ia) shr 8) shl 16 or
            OPAQUE;
  end
  else
    dst^ := BlendFast(dst^, ScalePixel(P.Color, Integer(a) - Integer(a shr 8)), P.Blend);
end;

// Liang-Barsky clip of a float segment to [xmin, xmax] x [ymin, ymax]. True
// with the segment trimmed, or untouched when it is already inside; False
// when nothing is left or a coordinate is nan.
function ClipLineF(var x1, y1, x2, y2: Single; xmin, ymin, xmax, ymax: Double): Boolean;
var
  t0, t1, dx, dy, t: Double;
  p, q: array[0..3] of Double;
  k: Integer;
  nx1, ny1: Double;
begin
  if IsNan(x1) or IsNan(y1) or IsNan(x2) or IsNan(y2) then Exit(False);
  // inf (1e308 as a Single) would make 0 * inf = nan below.
  x1 := EnsureRange(x1, -1e30, 1e30); y1 := EnsureRange(y1, -1e30, 1e30);
  x2 := EnsureRange(x2, -1e30, 1e30); y2 := EnsureRange(y2, -1e30, 1e30);
  if (x1 >= xmin) and (x1 <= xmax) and (x2 >= xmin) and (x2 <= xmax) and
     (y1 >= ymin) and (y1 <= ymax) and (y2 >= ymin) and (y2 <= ymax) then
    Exit(True);
  dx := Double(x2) - x1;
  dy := Double(y2) - y1;
  p[0] := -dx; q[0] := Double(x1) - xmin;
  p[1] :=  dx; q[1] := xmax - x1;
  p[2] := -dy; q[2] := Double(y1) - ymin;
  p[3] :=  dy; q[3] := ymax - y1;
  t0 := 0; t1 := 1;
  for k := 0 to 3 do
    if p[k] = 0 then
    begin
      if q[k] < 0 then Exit(False);
    end
    else
    begin
      t := q[k] / p[k];
      if p[k] < 0 then
      begin
        if t > t1 then Exit(False);
        if t > t0 then t0 := t;
      end
      else
      begin
        if t < t0 then Exit(False);
        if t < t1 then t1 := t;
      end;
    end;
  nx1 := x1 + t0 * dx; ny1 := y1 + t0 * dy;
  x2 := x1 + t1 * dx;  y2 := y1 + t1 * dy;
  x1 := nx1;           y1 := ny1;
  Result := True;
end;

const
  AA_CLIP_MARGIN = 1024;

// Xiaolin Wu's antialiased line (the original engine's implementation).
procedure DrawLineAA(const R: TRaster; FX1, FY1, FX2, FY2: Single; const P: TPaint);
var
  steep: Boolean;
  dx, dy, gradient, intery, xend, yend, xgap, tmp: Single;
  xpx1, ypx1, xpx2, ypx2, x: Integer;

  function FPart(v: Single): Single; inline;
  begin
    Result := v - FastFloor(v);
  end;

  function RFPart(v: Single): Single; inline;
  begin
    Result := 1.0 - (v - FastFloor(v));
  end;

begin
  // Reject lines wholly more than 1px past one clip edge (an AA endpoint
  // can still cover the first pixel inside from up to 1px away).
  if ((FX1 < R.ClipX1 - 1) and (FX2 < R.ClipX1 - 1)) or
     ((FX1 >= R.ClipX2 + 1) and (FX2 >= R.ClipX2 + 1)) or
     ((FY1 < R.ClipY1 - 1) and (FY2 < R.ClipY1 - 1)) or
     ((FY1 >= R.ClipY2 + 1) and (FY2 >= R.ClipY2 + 1)) then
    Exit;
  // An endpoint far outside (1e30, or nan) made the stepping loop below run
  // over billions of columns (fuzzer: drawLineAA / drawTriangleAA hung).
  // Trim the segment to the clip rectangle plus a wide margin first: a line
  // whose ends are within the margin is left exactly as it was, so drawings
  // that run a little off-canvas keep their pixels.
  if not ClipLineF(FX1, FY1, FX2, FY2, R.ClipX1 - AA_CLIP_MARGIN, R.ClipY1 - AA_CLIP_MARGIN,
    R.ClipX2 + AA_CLIP_MARGIN, R.ClipY2 + AA_CLIP_MARGIN) then
    Exit;
  steep := Abs(FY2 - FY1) > Abs(FX2 - FX1);
  if steep then
  begin
    tmp := FX1; FX1 := FY1; FY1 := tmp;
    tmp := FX2; FX2 := FY2; FY2 := tmp;
  end;
  if FX1 > FX2 then
  begin
    tmp := FX1; FX1 := FX2; FX2 := tmp;
    tmp := FY1; FY1 := FY2; FY2 := tmp;
  end;
  dx := FX2 - FX1;
  dy := FY2 - FY1;
  if dx = 0 then gradient := 1.0 else gradient := dy / dx;

  xend := Round(FX1);
  yend := FY1 + gradient * (xend - FX1);
  xgap := RFPart(FX1 + 0.5);
  xpx1 := Trunc(xend);
  ypx1 := FastFloor(yend);
  if steep then
  begin
    PlotCoverage(R, ypx1,     xpx1, RFPart(yend) * xgap, P);
    PlotCoverage(R, ypx1 + 1, xpx1, FPart(yend)  * xgap, P);
  end
  else
  begin
    PlotCoverage(R, xpx1, ypx1,     RFPart(yend) * xgap, P);
    PlotCoverage(R, xpx1, ypx1 + 1, FPart(yend)  * xgap, P);
  end;
  intery := yend + gradient;

  xend := Round(FX2);
  yend := FY2 + gradient * (xend - FX2);
  xgap := FPart(FX2 + 0.5);
  xpx2 := Trunc(xend);
  ypx2 := FastFloor(yend);
  if steep then
  begin
    PlotCoverage(R, ypx2,     xpx2, RFPart(yend) * xgap, P);
    PlotCoverage(R, ypx2 + 1, xpx2, FPart(yend)  * xgap, P);
  end
  else
  begin
    PlotCoverage(R, xpx2, ypx2,     RFPart(yend) * xgap, P);
    PlotCoverage(R, xpx2, ypx2 + 1, FPart(yend)  * xgap, P);
  end;

  if steep then
    for x := xpx1 + 1 to xpx2 - 1 do
    begin
      PlotCoverage(R, FastFloor(intery),     x, RFPart(intery), P);
      PlotCoverage(R, FastFloor(intery) + 1, x, FPart(intery), P);
      intery := intery + gradient;
    end
  else
    for x := xpx1 + 1 to xpx2 - 1 do
    begin
      PlotCoverage(R, x, FastFloor(intery),     RFPart(intery), P);
      PlotCoverage(R, x, FastFloor(intery) + 1, FPart(intery), P);
      intery := intery + gradient;
    end;
end;

// A circle bigger than any canvas (radius past BIG_RADIUS) is drawn row by
// row over the clip rectangle only: the midpoint loops below step once per
// unit of radius, which for a 2^31 radius is billions of steps. Smaller
// circles keep the midpoint algorithm and its exact pixels.
const
  BIG_RADIUS = 4096;

function CircleOffClip(const R: TRaster; CX, CY, Radius: Integer): Boolean; inline;
begin
  Result := (Int64(CX) + Radius < R.ClipX1) or (Int64(CX) - Radius >= R.ClipX2) or
            (Int64(CY) + Radius < R.ClipY1) or (Int64(CY) - Radius >= R.ClipY2);
end;

// Filled (Outline = False) or outlined big circle. For row dy the outline
// covers |x| from sqrt(r^2 - (|dy|+1)^2) to sqrt(r^2 - dy^2).
procedure BigCircle(const R: TRaster; CX, CY, Radius: Integer; Outline: Boolean;
  const P: TPaint);
var
  py: Integer;
  dy, outer, inner, rr: Double;
  yFrom, yTo: Int64;
begin
  rr := Double(Radius) * Radius;
  yFrom := Int64(CY) - Radius; if yFrom < R.ClipY1 then yFrom := R.ClipY1;
  yTo := Int64(CY) + Radius;   if yTo > R.ClipY2 - 1 then yTo := R.ClipY2 - 1;
  for py := Integer(yFrom) to Integer(yTo) do
  begin
    dy := Abs(Double(py) - CY);
    outer := Sqrt(Max(0.0, rr - dy * dy));
    if not Outline then
      HSpan(R, ClampX(R, Int64(CX) - Round(outer)), ClampX(R, Int64(CX) + Round(outer)), py, P)
    else
    begin
      inner := Sqrt(Max(0.0, rr - (dy + 1) * (dy + 1)));
      HSpan(R, ClampX(R, Int64(CX) - Round(outer)), ClampX(R, Int64(CX) - Round(inner)), py, P);
      HSpan(R, ClampX(R, Int64(CX) + Round(inner)), ClampX(R, Int64(CX) + Round(outer)), py, P);
    end;
  end;
end;

procedure DrawCircle(const R: TRaster; CX, CY, Radius: Integer; const P: TPaint);
var
  x, y, d: Integer;
  rp: PCardinal;
begin
  if Radius < 0 then Exit;
  if CircleOffClip(R, CX, CY, Radius) then Exit;
  if Radius > BIG_RADIUS then
  begin
    BigCircle(R, CX, CY, Radius, True, P);
    Exit;
  end;
  x := 0;
  y := Radius;
  d := 1 - Radius;
  if P.Solid and (CX - Radius >= R.ClipX1) and (CX + Radius < R.ClipX2) and
     (CY - Radius >= R.ClipY1) and (CY + Radius < R.ClipY2) then
  begin
    // Fully inside, opaque: plain stores with no clip tests (repeated
    // symmetric pixels are harmless here).
    while x <= y do
    begin
      rp := PCardinal(R.Buf.ScanLine[CY + y]) + CX;  rp[x] := P.Color; rp[-x] := P.Color;
      rp := PCardinal(R.Buf.ScanLine[CY - y]) + CX;  rp[x] := P.Color; rp[-x] := P.Color;
      rp := PCardinal(R.Buf.ScanLine[CY + x]) + CX;  rp[y] := P.Color; rp[-y] := P.Color;
      rp := PCardinal(R.Buf.ScanLine[CY - x]) + CX;  rp[y] := P.Color; rp[-y] := P.Color;
      Inc(x);
      if d < 0 then
        d := d + 2 * x + 1
      else
      begin
        Dec(y);
        d := d + 2 * (x - y) + 1;
      end;
    end;
    Exit;
  end;
  while x <= y do
  begin
    // Midpoint circle, 8-way symmetry. When a symmetric partner lands on
    // the same pixel (x = 0 or x = y) it is skipped, so translucent
    // outlines don't get double-blended spots.
    PutPixel(R, CX + x, CY + y, P);
    PutPixel(R, CX + x, CY - y, P);
    if x <> 0 then
    begin
      PutPixel(R, CX - x, CY + y, P);
      PutPixel(R, CX - x, CY - y, P);
    end;
    if x <> y then
    begin
      PutPixel(R, CX + y, CY + x, P);
      PutPixel(R, CX - y, CY + x, P);
      if x <> 0 then
      begin
        PutPixel(R, CX + y, CY - x, P);
        PutPixel(R, CX - y, CY - x, P);
      end;
    end;
    Inc(x);
    if d < 0 then
      d := d + 2 * x + 1
    else
    begin
      Dec(y);
      d := d + 2 * (x - y) + 1;
    end;
  end;
end;

procedure FillCircle(const R: TRaster; CX, CY, Radius: Integer; const P: TPaint);
var
  x, y, d: Integer;
begin
  if Radius < 0 then Exit;
  if CircleOffClip(R, CX, CY, Radius) then Exit;
  if Radius > BIG_RADIUS then
  begin
    BigCircle(R, CX, CY, Radius, False, P);
    Exit;
  end;
  // Midpoint circle filled with horizontal spans; each row is filled once.
  x := 0;
  y := Radius;
  d := 1 - Radius;
  HSpan(R, CX - Radius, CX + Radius, CY, P);
  while x < y do
  begin
    Inc(x);
    if d < 0 then
      d := d + 2 * x + 1
    else
    begin
      HSpan(R, CX - x + 1, CX + x - 1, CY - y, P);
      HSpan(R, CX - x + 1, CX + x - 1, CY + y, P);
      Dec(y);
      d := d + 2 * (x - y) + 1;
    end;
    if x <= y then
    begin
      HSpan(R, CX - y, CX + y, CY - x, P);
      HSpan(R, CX - y, CX + y, CY + x, P);
    end;
  end;
end;

procedure DrawTriangle(const R: TRaster; X1, Y1, X2, Y2, X3, Y3: Integer; const P: TPaint);
begin
  DrawLine(R, X1, Y1, X2, Y2, P);
  DrawLine(R, X2, Y2, X3, Y3, P);
  DrawLine(R, X3, Y3, X1, Y1, P);
end;

procedure DrawTriangleAA(const R: TRaster; X1, Y1, X2, Y2, X3, Y3: Single; const P: TPaint);
begin
  DrawLineAA(R, X1, Y1, X2, Y2, P);
  DrawLineAA(R, X2, Y2, X3, Y3, P);
  DrawLineAA(R, X3, Y3, X1, Y1, P);
end;

procedure FillTriangle(const R: TRaster; X0, Y0, X1, Y1, X2, Y2: Integer; const P: TPaint);
var
  minX, maxX, ay0, ay1, ay, loopStart, loopEnd: Integer;
  xa, xb, dxLong, dxTop, dxBottom: Double;

  procedure SwapI(var a, b: Integer); inline;
  var
    t: Integer;
  begin
    t := a; a := b; b := t;
  end;

  procedure FillSpan(fa, fb: Double; hy: Integer);
  var
    lx, rx: Integer;
  begin
    // Just outside the clip rectangle is as good as far away, and fits.
    fa := EnsureRange(fa, R.ClipX1 - 1, R.ClipX2);
    fb := EnsureRange(fb, R.ClipX1 - 1, R.ClipX2);
    if fa <= fb then begin lx := Round(fa); rx := Round(fb); end
    else begin lx := Round(fb); rx := Round(fa); end;
    if lx <= rx then
      HSpan(R, lx, rx, hy, P);
  end;

begin
  // Collinear / degenerate: nothing to fill. Coordinates can be 2^32 apart, so
  // differences are Int64, and the products need Double.
  if Double(Int64(X1) - X0) * (Int64(Y2) - Y0) = Double(Int64(Y1) - Y0) * (Int64(X2) - X0) then
    Exit;
  if Y0 > Y1 then begin SwapI(X0, X1); SwapI(Y0, Y1); end;
  if Y1 > Y2 then begin SwapI(X1, X2); SwapI(Y1, Y2); end;
  if Y0 > Y1 then begin SwapI(X0, X1); SwapI(Y0, Y1); end;
  minX := Min(X0, Min(X1, X2));
  maxX := Max(X0, Max(X1, X2));
  if (maxX < R.ClipX1) or (minX >= R.ClipX2) or (Y2 < R.ClipY1) or (Y0 >= R.ClipY2) then
    Exit;
  ay0 := Y0; if ay0 < R.ClipY1 then ay0 := R.ClipY1;
  ay1 := Y2; if ay1 >= R.ClipY2 then ay1 := R.ClipY2 - 1;
  // Edge slopes computed once; spans stepped by addition (the original
  // engine's scanline order, kept so output is identical).
  dxLong := (Int64(X2) - X0) / (Int64(Y2) - Y0);
  if Y1 > Y0 then dxTop := (Int64(X1) - X0) / (Int64(Y1) - Y0) else dxTop := 0;
  if Y2 > Y1 then dxBottom := (Int64(X2) - X1) / (Int64(Y2) - Y1) else dxBottom := 0;

  if Y1 > ay0 then
  begin
    loopEnd := Min(Y1 - 1, ay1);
    xa := X0 + dxLong * (Int64(ay0) - Y0);
    xb := X0 + dxTop * (Int64(ay0) - Y0);
    for ay := ay0 to loopEnd do
    begin
      FillSpan(xa, xb, ay);
      xa := xa + dxLong;
      xb := xb + dxTop;
    end;
  end;
  if (Y1 >= ay0) and (Y1 <= ay1) then
  begin
    xa := X0 + dxLong * (Int64(Y1) - Y0);
    if Y2 = Y1 then xb := X2 else xb := X1;
    FillSpan(xa, xb, Y1);
  end;
  if Y1 < ay1 then
  begin
    loopStart := Max(Y1 + 1, ay0);
    xa := X0 + dxLong * (Int64(loopStart) - Y0);
    xb := X1 + dxBottom * (Int64(loopStart) - Y1);
    for ay := loopStart to ay1 do
    begin
      FillSpan(xa, xb, ay);
      xa := xa + dxLong;
      xb := xb + dxBottom;
    end;
  end;
end;

{ ---- Blits ----------------------------------------------------------------- }

// Apply tint and opacity to a premultiplied source pixel.
function ModulateSrc(Px: Cardinal; const B: TBlit): Cardinal; inline;
var
  r, g, bl: Cardinal;
begin
  if B.Tint <> $FFFFFF then
  begin
    r := Div255(((Px shr 16) and $FF) * ((B.Tint shr 16) and $FF));
    g := Div255(((Px shr 8) and $FF) * ((B.Tint shr 8) and $FF));
    bl := Div255((Px and $FF) * (B.Tint and $FF));
    Px := (Px and $FF000000) or (r shl 16) or (g shl 8) or bl;
  end;
  Result := ScalePixel(Px, B.Alpha);
end;

// Plain source-over for one pixel: opaque stored, transparent skipped,
// translucent blended. (The old colour-keyed sprites only ever take the
// first two branches.)
procedure PutPlain(Dst: PCardinal; Px: Cardinal); inline;
begin
  if Px >= OPAQUE then Dst^ := Px
  else if Px <> 0 then Dst^ := Over(Dst^, Px);
end;

procedure Blit(const R: TRaster; Src: TPixelBuffer; SX, SY, SW, SH,
  DX, DY: Integer; const B: TBlit; SrcOpaque: Boolean);
var
  x0, x1, y0, y1, row, srow, n: Integer;
  s, d, e: PCardinal;
  sstep: Integer;
begin
  if (Src = nil) or (SW <= 0) or (SH <= 0) then Exit;
  // Visible part of the region, in region coordinates.
  x0 := R.ClipX1 - DX; if x0 < 0 then x0 := 0;
  y0 := R.ClipY1 - DY; if y0 < 0 then y0 := 0;
  x1 := R.ClipX2 - DX; if x1 > SW then x1 := SW;
  y1 := R.ClipY2 - DY; if y1 > SH then y1 := SH;
  if (x0 >= x1) or (y0 >= y1) then Exit;
  n := x1 - x0;
  for row := y0 to y1 - 1 do
  begin
    if B.FlipY then srow := SY + SH - 1 - row else srow := SY + row;
    d := PCardinal(R.Buf.ScanLine[DY + row]) + DX + x0;
    if B.FlipX then
    begin
      s := PCardinal(Src.ScanLine[srow]) + SX + (SW - 1 - x0);
      sstep := -1;
    end
    else
    begin
      s := PCardinal(Src.ScanLine[srow]) + SX + x0;
      sstep := 1;
      if SrcOpaque and B.Plain then
      begin
        Move(s^, d^, n * SizeOf(Cardinal));
        Continue;
      end;
    end;
    e := d + n;
    if B.Plain then
      while d < e do
      begin
        PutPlain(d, s^);
        Inc(d);
        Inc(s, sstep);
      end
    else
      while d < e do
      begin
        // A transparent source leaves the destination unchanged in every mode.
        if s^ <> 0 then
          d^ := BlendFast(d^, ModulateSrc(s^, B), B.Blend);
        Inc(d);
        Inc(s, sstep);
      end;
  end;
end;

procedure BlitScaled(const R: TRaster; Src: TPixelBuffer; SX, SY, SW, SH,
  DX, DY, DW, DH: Integer; const B: TBlit);
var
  x0, x1, y0, y1, row, srow, scol0, frac0, scol, frac: Integer;
  s, d, e: PCardinal;
  px: Cardinal;
begin
  if (Src = nil) or (SW <= 0) or (SH <= 0) or (DW <= 0) or (DH <= 0) then Exit;
  x0 := R.ClipX1 - DX; if x0 < 0 then x0 := 0;
  y0 := R.ClipY1 - DY; if y0 < 0 then y0 := 0;
  x1 := R.ClipX2 - DX; if x1 > DW then x1 := DW;
  y1 := R.ClipY2 - DY; if y1 > DH then y1 := DH;
  if (x0 >= x1) or (y0 >= y1) then Exit;
  // Nearest source column/row: floor(dest * src / dest-size), stepped
  // with a remainder counter instead of a division per pixel. For an
  // integer scale k this is dest div k, the original engine's mapping.
  scol0 := (Int64(x0) * SW) div DW;
  frac0 := (Int64(x0) * SW) mod DW;
  for row := y0 to y1 - 1 do
  begin
    srow := (Int64(row) * SH) div DH;
    if B.FlipY then srow := SH - 1 - srow;
    s := PCardinal(Src.ScanLine[SY + srow]) + SX;
    d := PCardinal(R.Buf.ScanLine[DY + row]) + DX + x0;
    e := d + (x1 - x0);
    scol := scol0;
    frac := frac0;
    if B.Plain and not B.FlipX then
    begin
      while d < e do
      begin
        PutPlain(d, s[scol]);
        Inc(d);
        Inc(frac, SW);
        while frac >= DW do
        begin
          Dec(frac, DW);
          Inc(scol);
        end;
      end;
      Continue;
    end;
    while d < e do
    begin
      if B.FlipX then px := s[SW - 1 - scol] else px := s[scol];
      if B.Plain then
        PutPlain(d, px)
      else if px <> 0 then
        d^ := BlendFast(d^, ModulateSrc(px, B), B.Blend);
      Inc(d);
      Inc(frac, SW);
      while frac >= DW do
      begin
        Dec(frac, DW);
        Inc(scol);
      end;
    end;
  end;
end;
type
  // Everything BlitTransformed's per-sample lookup needs, passed by
  // reference so the inlined sampler doesn't pin the caller's locals.
  TSampleCtx = record
    Src: TPixelBuffer;
    SX, SY, SW, SH: Integer;
    IntSX, IntSY: Integer;   // integral scale factors, or 0
    ScW, ScH, ScaleX, ScaleY: Double;
    B: TBlit;
    // Lookup tables, when the scaled size is modest: MapX[ifx] is the
    // source column and MapY[ify] the source row offset, both already
    // clamped and flipped. NX/NY = number of valid ifx/ify (Ceil(ScW/ScH)).
    UseMap: Boolean;
    NX, NY: Integer;
    Bits: PCardinal;
    MapX, MapY: array of Integer;
  end;

// The source column/row for scaled coordinate I (0 <= I < scaled size):
// floor of the unscaled coordinate, integral scales by exact div (the
// original engine's mapping).
function MapCoord(I, IntS, N: Integer; Scale: Double; Flip: Boolean): Integer; inline;
begin
  if IntS > 0 then Result := I div IntS else Result := Trunc(I / Scale);
  if Result >= N then Result := N - 1;
  if Flip then Result := N - 1 - Result;
end;

procedure BuildSampleMaps(var C: TSampleCtx);
var
  i: Integer;
begin
  C.NX := Ceil(C.ScW);
  C.NY := Ceil(C.ScH);
  C.UseMap := (C.NX <= 65536) and (C.NY <= 65536);
  if not C.UseMap then Exit;
  C.Bits := C.Src.Bits;
  SetLength(C.MapX, C.NX);
  SetLength(C.MapY, C.NY);
  for i := 0 to C.NX - 1 do
    C.MapX[i] := C.SX + MapCoord(i, C.IntSX, C.SW, C.ScaleX, C.B.FlipX);
  for i := 0 to C.NY - 1 do
    C.MapY[i] := (C.SY + MapCoord(i, C.IntSY, C.SH, C.ScaleY, C.B.FlipY)) * C.Src.Width;
end;

// Source pixel for scaled-region coords (ifx, ify), or False if outside.
function SampleAt(const C: TSampleCtx; ifx, ify: Integer; out P: Cardinal): Boolean; inline;
var
  tx, ty: Integer;
begin
  if C.UseMap then
  begin
    // Unsigned compares fold the >= 0 checks in.
    Result := (Cardinal(ifx) < Cardinal(C.NX)) and (Cardinal(ify) < Cardinal(C.NY));
    if not Result then Exit;
    P := C.Bits[C.MapY[ify] + C.MapX[ifx]];
    if not C.B.Plain then P := ModulateSrc(P, C.B);
    Exit;
  end;
  Result := (ifx >= 0) and (ify >= 0) and (ifx < C.ScW) and (ify < C.ScH);
  if not Result then Exit;
  // Floor of the unscaled coordinate. Integral scales use exact div (the
  // original engine's ifx div scale mapping).
  if C.IntSX > 0 then tx := ifx div C.IntSX else tx := Trunc(ifx / C.ScaleX);
  if C.IntSY > 0 then ty := ify div C.IntSY else ty := Trunc(ify / C.ScaleY);
  if tx >= C.SW then tx := C.SW - 1;
  if ty >= C.SH then ty := C.SH - 1;
  if C.B.FlipX then tx := C.SW - 1 - tx;
  if C.B.FlipY then ty := C.SH - 1 - ty;
  P := PCardinal(C.Src.ScanLine[C.SY + ty])[C.SX + tx];
  if not C.B.Plain then P := ModulateSrc(P, C.B);
end;

// Column range [Lo, Hi] within [First, Last] where a pixel's samples can
// touch the scaled image: u(k) = U0 + (k - First) * DU must lie in
// [-M, UMax + M] and likewise v. M is generous (samples are within 0.36
// of the pixel centre); an empty range comes back as Lo > Hi.
procedure RowSpan(U0, DU, UMax, V0, DV, VMax: Double; First, Last: Integer;
  out Lo, Hi: Integer);
const
  M = 1.5;
  procedure Clip(P0, D, PMax: Double; var L, H: Double);
  var
    a, b, t: Double;
  begin
    if Abs(D) < 1e-12 then
    begin
      if (P0 < -M) or (P0 > PMax + M) then
      begin
        L := 1; H := 0;
      end;
      Exit;
    end;
    a := (-M - P0) / D;
    b := (PMax + M - P0) / D;
    if a > b then
    begin
      t := a; a := b; b := t;
    end;
    if a > L then L := a;
    if b < H then H := b;
  end;
var
  l, h: Double;
begin
  l := 0;
  h := Last - First;
  Clip(U0, DU, UMax, l, h);
  Clip(V0, DV, VMax, l, h);
  if l > h then
  begin
    Lo := First + 1; Hi := First;
    Exit;
  end;
  Lo := First + Floor(l) - 1;
  Hi := First + Ceil(h) + 1;
  if Lo < First then Lo := First;
  if Hi > Last then Hi := Last;
end;

procedure BlitTransformed(const R: TRaster; Src: TPixelBuffer;
  SX, SY, SW, SH: Integer; X, Y: Integer; ScaleX, ScaleY, AngleDeg,
  OriginX, OriginY: Double; const B: TBlit);
var
  spanLo, spanHi: Integer;
  angle, cosA, sinA, scW, scH, ox, oy, boxCx, boxCy: Double;
  isAxisAligned: Boolean;
  dw, dh, baseX, baseY, dx0, dx1, dy0, dy1, dx, dy, i: Integer;
  fxc, fyc, fxcRow, fycRow: Double;
  fxOff, fyOff: array[0..3] of Double;
  ifx, ify: Integer;
  px, dstPx: Cardinal;
  sumA, sumR, sumG, sumB, rest: Cardinal;
  dstRow: PCardinal;
  ctx: TSampleCtx;
begin
  if (Src = nil) or (SW <= 0) or (SH <= 0) or (ScaleX <= 0) or (ScaleY <= 0) then Exit;
  // Normalise so accumulated spin can't lose Sin/Cos precision.
  AngleDeg := AngleDeg - Floor(AngleDeg / 360.0) * 360.0;
  angle := AngleDeg * Pi / 180.0;
  cosA := Cos(angle);
  sinA := Sin(angle);
  // Detect 0/90/180/270 on the degree value, then snap cos/sin to exact
  // 0/+-1 so axis-aligned stepping is integer-exact (no seams).
  isAxisAligned := Abs(AngleDeg - 90.0 * Round(AngleDeg / 90.0)) < 1e-6;
  if isAxisAligned then
  begin
    cosA := Round(cosA);
    sinA := Round(sinA);
  end;
  scW := SW * ScaleX;          // scaled region size
  scH := SH * ScaleY;
  ctx.Src := Src; ctx.SX := SX; ctx.SY := SY; ctx.SW := SW; ctx.SH := SH;
  ctx.ScW := scW; ctx.ScH := scH; ctx.ScaleX := ScaleX; ctx.ScaleY := ScaleY;
  ctx.B := B;
  if Frac(ScaleX) = 0 then ctx.IntSX := Trunc(ScaleX) else ctx.IntSX := 0;
  if Frac(ScaleY) = 0 then ctx.IntSY := Trunc(ScaleY) else ctx.IntSY := 0;
  BuildSampleMaps(ctx);
  ox := OriginX * ScaleX;      // scaled origin
  oy := OriginY * ScaleY;
  // Destination box: the rotated extent, padded by 2, centred on where the
  // region's centre lands (for a centred origin that is exactly (X, Y),
  // matching the original drawSpriteRotated box and DDA start).
  dw := Ceil(Abs(scW * cosA) + Abs(scH * sinA)) + 2;
  dh := Ceil(Abs(scW * sinA) + Abs(scH * cosA)) + 2;
  boxCx := X + (scW / 2.0 - ox) * cosA - (scH / 2.0 - oy) * sinA;
  boxCy := Y + (scW / 2.0 - ox) * sinA + (scH / 2.0 - oy) * cosA;
  // Far outside any target, or nan from a huge origin: Round would wrap.
  if not ((Abs(boxCx) < 1e9) and (Abs(boxCy) < 1e9)) then Exit;
  baseX := Round(boxCx) - dw div 2;
  baseY := Round(boxCy) - dh div 2;
  dx0 := R.ClipX1 - baseX; if dx0 < 0 then dx0 := 0;
  dy0 := R.ClipY1 - baseY; if dy0 < 0 then dy0 := 0;
  dx1 := R.ClipX2 - baseX; if dx1 > dw then dx1 := dw;
  dy1 := R.ClipY2 - baseY; if dy1 > dh then dy1 := dh;
  if (dx0 >= dx1) or (dy0 >= dy1) then Exit;
  // Inverse mapping, stepped incrementally: per column {cosA, -sinA},
  // per row {sinA, cosA}.
  fxcRow := (baseX + dx0 - X) * cosA + (baseY + dy0 - Y) * sinA + ox;
  fycRow := -(baseX + dx0 - X) * sinA + (baseY + dy0 - Y) * cosA + oy;

  if isAxisAligned then
  begin
    for dy := dy0 to dy1 - 1 do
    begin
      dstRow := PCardinal(R.Buf.ScanLine[baseY + dy]) + baseX;
      fxc := fxcRow;
      fyc := fycRow;
      for dx := dx0 to dx1 - 1 do
      begin
        if SampleAt(ctx, FastFloor(fxc), FastFloor(fyc), px) and (px <> 0) then
        begin
          if B.Plain and (px >= OPAQUE) then dstRow[dx] := px
          else dstRow[dx] := BlendFast(dstRow[dx], px, B.Blend);
        end;
        fxc := fxc + cosA;
        fyc := fyc - sinA;
      end;
      fxcRow := fxcRow + sinA;
      fycRow := fycRow + cosA;
    end;
    Exit;
  end;

  // 2x2 supersampling at (+-0.25, +-0.25) destination offsets.
  fxOff[0] := -0.25 * cosA - 0.25 * sinA; fyOff[0] :=  0.25 * sinA - 0.25 * cosA;
  fxOff[1] :=  0.25 * cosA - 0.25 * sinA; fyOff[1] := -0.25 * sinA - 0.25 * cosA;
  fxOff[2] := -0.25 * cosA + 0.25 * sinA; fyOff[2] :=  0.25 * sinA + 0.25 * cosA;
  fxOff[3] :=  0.25 * cosA + 0.25 * sinA; fyOff[3] := -0.25 * sinA + 0.25 * cosA;
  for dy := dy0 to dy1 - 1 do
  begin
    dstRow := PCardinal(R.Buf.ScanLine[baseY + dy]) + baseX;
    fxc := fxcRow;
    fyc := fycRow;
    // Columns whose samples all miss the image leave the pixel alone, so
    // only [spanLo, spanHi] is sampled. Outside it the coordinates still
    // step one add at a time, keeping every sample bit-identical to the
    // full scan.
    RowSpan(fxcRow, cosA, scW, fycRow, -sinA, scH, dx0, dx1 - 1, spanLo, spanHi);
    for dx := dx0 to dx1 - 1 do
    begin
      if (dx < spanLo) or (dx > spanHi) then
      begin
        fxc := fxc + cosA;
        fyc := fyc - sinA;
        Continue;
      end;
      sumA := 0; sumR := 0; sumG := 0; sumB := 0;
      for i := 0 to 3 do
      begin
        ifx := FastFloor(fxc + fxOff[i]);
        ify := FastFloor(fyc + fyOff[i]);
        if SampleAt(ctx, ifx, ify, px) and (px <> 0) then
        begin
          Inc(sumA, px shr 24);
          Inc(sumR, (px shr 16) and $FF);
          Inc(sumG, (px shr 8) and $FF);
          Inc(sumB, px and $FF);
        end;
      end;
      if sumA <> 0 then
      begin
        if B.Blend = bmNormal then
        begin
          // Average the 4 premultiplied samples and composite over the
          // destination in "sum of 4" space:
          //   out = (sum + dst * (4*255 - sumA) / 255) / 4
          // For opaque-or-transparent samples this is exactly the old
          // engine's (sum + dst * missing) shr 2.
          if sumA = 4 * 255 then
            dstRow[dx] := ((sumR shr 2) shl 16) or ((sumG shr 2) shl 8) or
              (sumB shr 2) or OPAQUE
          else
          begin
            dstPx := dstRow[dx];
            rest := 4 * 255 - sumA;
            dstRow[dx] :=
              (((sumA + ((dstPx shr 24) * rest + 127) div 255) shr 2) shl 24) or
              (((sumR + (((dstPx shr 16) and $FF) * rest + 127) div 255) shr 2) shl 16) or
              (((sumG + (((dstPx shr 8) and $FF) * rest + 127) div 255) shr 2) shl 8) or
               ((sumB + ((dstPx and $FF) * rest + 127) div 255) shr 2);
          end;
        end
        else
          dstRow[dx] := BlendFast(dstRow[dx],
            ((sumA shr 2) shl 24) or ((sumR shr 2) shl 16) or
            ((sumG shr 2) shl 8) or (sumB shr 2), B.Blend);
      end;
      fxc := fxc + cosA;
      fyc := fyc - sinA;
    end;
    fxcRow := fxcRow + sinA;
    fycRow := fycRow + cosA;
  end;
end;

end.
