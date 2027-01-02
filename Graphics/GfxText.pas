unit GfxText;

// Text rendering for the Suto graphics engine.
//
// The built-in font is the engine's original 5x7 bitmap font (printable
// ASCII 32..126, 6px advance). Glyphs draw through GfxRaster's paint, so
// text gets colour alpha and blend modes like every other primitive.
// Characters outside 32..126 render as a space.
//
// Bitmap fonts (TBitmapFont) are cut from an image grid. LayoutText splits
// text into lines (newlines and word wrap); alignment is the caller's.

interface

uses
  GfxCore, GfxRaster;

const
  FONT5X7_W = 5;
  FONT5X7_H = 7;
  FONT5X7_ADVANCE = 6;  // 5px glyph + 1px spacing

// Draw S with its top-left at (X, Y) in target pixels; each font pixel
// becomes a Scale x Scale block.
procedure DrawText5x7(const R: TRaster; X, Y: Integer; const S: AnsiString;
  Scale: Integer; const P: TPaint);

// Width in pixels of Len characters at Scale (includes the trailing 1px
// spacing of the last glyph, matching the original measureText()).
function TextWidth5x7(Len, Scale: Integer): Integer; inline;

type
  TGlyph = record
    X, Y, W: Integer;     // rectangle in the atlas (height = font GlyphH)
    Advance: Integer;     // pen advance, spacing included
    Present: Boolean;
  end;

  // A bitmap font cut from an image grid. Mask fonts keep only alpha
  // (stored as premultiplied white) and draw in the pen colour; coloured
  // fonts keep their pixels and take the image tint.
  TBitmapFont = class
  public
    Atlas: TPixelBuffer;
    GlyphH: Integer;
    LineHeight: Integer;  // default line step, unscaled
    Colored: Boolean;
    Glyphs: array[AnsiChar] of TGlyph;
    MissingAdvance: Integer;
    destructor Destroy; override;
  end;

  // Font settings for one draw or measure. Font = nil is the built-in 5x7.
  TTextStyle = record
    Font: TBitmapFont;
    Scale: Integer;
    LineHeight: Integer;  // pixels, scaled; 0 = the font's default
    WrapWidth: Integer;   // pixels; 0 = no wrapping
  end;

  TTextLines = array of AnsiString;

// Builds a font from SrcBuf's rectangle (SX, SY, SW, SH): a grid of GW x GH
// cells holding Chars in order, left to right then top to bottom.
// Proportional fonts trim each glyph to its painted columns; SpaceWidth
// then sets the width of ' ' (and of characters with no pixels).
function CreateBitmapFont(SrcBuf: TPixelBuffer; SX, SY, SW, SH, GW, GH: Integer;
  const Chars: AnsiString; Spacing: Integer; Proportional: Boolean;
  SpaceWidth, LineHeight: Integer; Colored: Boolean; out Err: string): TBitmapFont;

function StyleLineStep(const St: TTextStyle): Integer;
function StyleGlyphHeight(const St: TTextStyle): Integer;
function TextLineWidth(const St: TTextStyle; const S: AnsiString): Integer;
// Splits at newlines and, with a wrap width, at spaces (or inside a word
// that is wider than the line).
function LayoutText(const St: TTextStyle; const S: AnsiString): TTextLines;

// Draws one line with its top-left at (X, Y). P paints the built-in font
// and mask fonts' coverage colour comes from MaskBlit's tint; coloured
// fonts use ColorBlit.
procedure DrawTextLine(const R: TRaster; const St: TTextStyle; X, Y: Integer;
  const S: AnsiString; const P: TPaint; const MaskBlit, ColorBlit: TBlit);

implementation

{$POINTERMATH ON}

uses
  System.SysUtils;

const
  FONT_FIRST = 32;
  FONT_LAST  = 126;
  // Each glyph = 7 bytes (rows top-to-bottom), bit4 = leftmost column.
  FONT_DATA: array[0..664] of Byte = (
  // 32 space
  $00,$00,$00,$00,$00,$00,$00,
  // 33 !
  $04,$04,$04,$04,$00,$04,$00,
  // 34 "
  $0A,$0A,$00,$00,$00,$00,$00,
  // 35 #
  $0A,$1F,$0A,$0A,$1F,$0A,$00,
  // 36 $
  $04,$0E,$14,$0E,$05,$0E,$04,
  // 37 %
  $18,$19,$02,$04,$08,$13,$03,
  // 38 &
  $0C,$12,$0C,$0A,$11,$12,$0D,
  // 39 '
  $04,$04,$00,$00,$00,$00,$00,
  // 40 (
  $02,$04,$08,$08,$08,$04,$02,
  // 41 )
  $08,$04,$02,$02,$02,$04,$08,
  // 42 *
  $00,$04,$15,$0E,$15,$04,$00,
  // 43 +
  $00,$04,$04,$1F,$04,$04,$00,
  // 44 ,
  $00,$00,$00,$00,$00,$04,$08,
  // 45 -
  $00,$00,$00,$1F,$00,$00,$00,
  // 46 .
  $00,$00,$00,$00,$00,$04,$00,
  // 47 /
  $01,$02,$02,$04,$08,$08,$10,
  // 48 0
  $0E,$11,$13,$15,$19,$11,$0E,
  // 49 1
  $04,$0C,$04,$04,$04,$04,$0E,
  // 50 2
  $0E,$11,$01,$02,$04,$08,$1F,
  // 51 3
  $0E,$11,$01,$06,$01,$11,$0E,
  // 52 4
  $02,$06,$0A,$12,$1F,$02,$02,
  // 53 5
  $1F,$10,$1E,$01,$01,$11,$0E,
  // 54 6
  $06,$08,$10,$1E,$11,$11,$0E,
  // 55 7
  $1F,$01,$02,$04,$04,$04,$04,
  // 56 8
  $0E,$11,$11,$0E,$11,$11,$0E,
  // 57 9
  $0E,$11,$11,$0F,$01,$02,$0C,
  // 58 :
  $00,$00,$04,$00,$04,$00,$00,
  // 59 ;
  $00,$00,$04,$00,$04,$04,$08,
  // 60 <
  $02,$04,$08,$10,$08,$04,$02,
  // 61 =
  $00,$00,$1F,$00,$1F,$00,$00,
  // 62 >
  $08,$04,$02,$01,$02,$04,$08,
  // 63 ?
  $0E,$11,$01,$06,$04,$00,$04,
  // 64 @
  $0E,$11,$17,$15,$17,$10,$0E,
  // 65 A
  $04,$0A,$11,$11,$1F,$11,$11,
  // 66 B
  $1E,$11,$11,$1E,$11,$11,$1E,
  // 67 C
  $0E,$11,$10,$10,$10,$11,$0E,
  // 68 D
  $1E,$11,$11,$11,$11,$11,$1E,
  // 69 E
  $1F,$10,$10,$1E,$10,$10,$1F,
  // 70 F
  $1F,$10,$10,$1C,$10,$10,$10,
  // 71 G
  $0E,$11,$10,$17,$11,$11,$0E,
  // 72 H
  $11,$11,$11,$1F,$11,$11,$11,
  // 73 I
  $0E,$04,$04,$04,$04,$04,$0E,
  // 74 J
  $01,$01,$01,$01,$01,$11,$0E,
  // 75 K
  $11,$12,$14,$18,$14,$12,$11,
  // 76 L
  $10,$10,$10,$10,$10,$10,$1F,
  // 77 M
  $11,$1B,$15,$11,$11,$11,$11,
  // 78 N
  $11,$19,$15,$13,$11,$11,$11,
  // 79 O
  $0E,$11,$11,$11,$11,$11,$0E,
  // 80 P
  $1E,$11,$11,$1E,$10,$10,$10,
  // 81 Q
  $0E,$11,$11,$11,$15,$12,$0D,
  // 82 R
  $1E,$11,$11,$1E,$14,$12,$11,
  // 83 S
  $0E,$11,$10,$0E,$01,$11,$0E,
  // 84 T
  $1F,$04,$04,$04,$04,$04,$04,
  // 85 U
  $11,$11,$11,$11,$11,$11,$0E,
  // 86 V
  $11,$11,$11,$11,$0A,$0A,$04,
  // 87 W
  $11,$11,$11,$11,$15,$15,$0A,
  // 88 X
  $11,$11,$0A,$04,$0A,$11,$11,
  // 89 Y
  $11,$11,$0A,$04,$04,$04,$04,
  // 90 Z
  $1F,$01,$02,$04,$08,$10,$1F,
  // 91 [
  $0E,$08,$08,$08,$08,$08,$0E,
  // 92 backslash
  $10,$08,$08,$04,$02,$02,$01,
  // 93 ]
  $0E,$02,$02,$02,$02,$02,$0E,
  // 94 ^
  $04,$0A,$11,$00,$00,$00,$00,
  // 95 _
  $00,$00,$00,$00,$00,$00,$1F,
  // 96 `
  $08,$04,$00,$00,$00,$00,$00,
  // 97 a
  $00,$00,$0E,$01,$0F,$11,$0F,
  // 98 b
  $10,$10,$1E,$11,$11,$11,$1E,
  // 99 c
  $00,$00,$0E,$11,$10,$11,$0E,
  // 100 d
  $01,$01,$0F,$11,$11,$11,$0F,
  // 101 e
  $00,$00,$0E,$11,$1F,$10,$0E,
  // 102 f
  $06,$08,$08,$1C,$08,$08,$08,
  // 103 g
  $00,$00,$0F,$11,$0F,$01,$0E,
  // 104 h
  $10,$10,$1E,$11,$11,$11,$11,
  // 105 i
  $04,$00,$0C,$04,$04,$04,$0E,
  // 106 j
  $02,$00,$02,$02,$02,$12,$0C,
  // 107 k
  $10,$10,$12,$14,$18,$14,$12,
  // 108 l
  $0C,$04,$04,$04,$04,$04,$0E,
  // 109 m
  $00,$00,$1A,$15,$15,$15,$15,
  // 110 n
  $00,$00,$1E,$11,$11,$11,$11,
  // 111 o
  $00,$00,$0E,$11,$11,$11,$0E,
  // 112 p
  $00,$00,$1E,$11,$1E,$10,$10,
  // 113 q
  $00,$00,$0F,$11,$0F,$01,$01,
  // 114 r
  $00,$00,$16,$19,$10,$10,$10,
  // 115 s
  $00,$00,$0E,$10,$0E,$01,$1E,
  // 116 t
  $08,$08,$1C,$08,$08,$08,$06,
  // 117 u
  $00,$00,$11,$11,$11,$11,$0F,
  // 118 v
  $00,$00,$11,$11,$0A,$0A,$04,
  // 119 w
  $00,$00,$11,$11,$15,$15,$0A,
  // 120 x
  $00,$00,$11,$0A,$04,$0A,$11,
  // 121 y
  $00,$00,$11,$11,$0F,$01,$0E,
  // 122 z
  $00,$00,$1F,$02,$04,$08,$1F,
  // 123 {
  $02,$04,$04,$08,$04,$04,$02,
  // 124 |
  $04,$04,$04,$04,$04,$04,$04,
  // 125 }
  $08,$04,$04,$02,$04,$04,$08,
  // 126 ~
  $00,$00,$08,$15,$02,$00,$00
  );

var
  // Per glyph row: how many columns are set, and which. Built once.
  GGlyphCount: array[FONT_FIRST..FONT_LAST, 0..FONT5X7_H - 1] of Byte;
  GGlyphCol: array[FONT_FIRST..FONT_LAST, 0..FONT5X7_H - 1, 0..FONT5X7_W - 1] of Byte;
  GGlyphCacheBuilt: Boolean;

procedure BuildGlyphCache;
var
  i, gy, gx: Integer;
  rowBits, cnt: Byte;
begin
  for i := FONT_FIRST to FONT_LAST do
    for gy := 0 to FONT5X7_H - 1 do
    begin
      rowBits := FONT_DATA[(i - FONT_FIRST) * FONT5X7_H + gy];
      cnt := 0;
      for gx := 0 to FONT5X7_W - 1 do
        if (rowBits and ($10 shr gx)) <> 0 then
        begin
          GGlyphCol[i, gy, cnt] := gx;
          Inc(cnt);
        end;
      GGlyphCount[i, gy] := cnt;
    end;
  GGlyphCacheBuilt := True;
end;

function TextWidth5x7(Len, Scale: Integer): Integer;
begin
  Result := Len * FONT5X7_ADVANCE * Scale;
end;

procedure DrawText5x7(const R: TRaster; X, Y: Integer; const S: AnsiString;
  Scale: Integer; const P: TPaint);
var
  i, gy, k, ch, cnt, cx: Integer;
  row: PCardinal;
begin
  if Scale < 1 then Scale := 1;
  if not GGlyphCacheBuilt then BuildGlyphCache;
  // Whole line outside the clip rows: nothing to do.
  if (Y + FONT5X7_H * Scale <= R.ClipY1) or (Y >= R.ClipY2) then Exit;
  // Fast path: solid paint, scale 1, line entirely inside the clip. Plain
  // stores, which is exactly what PutPixel does for a solid paint.
  if P.Solid and (Scale = 1) and (X >= R.ClipX1) and (Y >= R.ClipY1) and
     (Y + FONT5X7_H <= R.ClipY2) and
     (Int64(X) + Int64(Length(S)) * FONT5X7_ADVANCE <= R.ClipX2) then
  begin
    for gy := 0 to FONT5X7_H - 1 do
    begin
      row := PCardinal(R.Buf.ScanLine[Y + gy]) + X;
      for i := 1 to Length(S) do
      begin
        ch := Ord(S[i]);
        if (ch < FONT_FIRST) or (ch > FONT_LAST) then ch := FONT_FIRST;
        for k := 0 to GGlyphCount[ch, gy] - 1 do
          row[GGlyphCol[ch, gy, k]] := P.Color;
        Inc(row, FONT5X7_ADVANCE);
      end;
    end;
    Exit;
  end;
  cx := X;
  for i := 1 to Length(S) do
  begin
    if cx >= R.ClipX2 then Break;
    if cx + FONT5X7_W * Scale > R.ClipX1 then
    begin
      ch := Ord(S[i]);
      if (ch < FONT_FIRST) or (ch > FONT_LAST) then ch := FONT_FIRST;
      for gy := 0 to FONT5X7_H - 1 do
      begin
        cnt := GGlyphCount[ch, gy];
        // Both calls clip, and glyph blocks never overlap, so blended
        // colours are applied exactly once per covered pixel.
        if Scale = 1 then
          for k := 0 to cnt - 1 do
            PutPixel(R, cx + GGlyphCol[ch, gy, k], Y + gy, P)
        else
          for k := 0 to cnt - 1 do
            FillRect(R, cx + GGlyphCol[ch, gy, k] * Scale, Y + gy * Scale,
              Scale, Scale, P);
      end;
    end;
    Inc(cx, FONT5X7_ADVANCE * Scale);
  end;
end;

{ ---- Bitmap fonts ----------------------------------------------------------- }

destructor TBitmapFont.Destroy;
begin
  Atlas.Free;
  inherited;
end;

function CreateBitmapFont(SrcBuf: TPixelBuffer; SX, SY, SW, SH, GW, GH: Integer;
  const Chars: AnsiString; Spacing: Integer; Proportional: Boolean;
  SpaceWidth, LineHeight: Integer; Colored: Boolean; out Err: string): TBitmapFont;
var
  cols, rows, i, x, y, cx, cy, first, last, a: Integer;
  s, d: PCardinal;
  px: Cardinal;
  ch: AnsiChar;
  g: TGlyph;
begin
  Result := nil;
  Err := '';
  cols := SW div GW;
  rows := SH div GH;
  if (cols <= 0) or (rows <= 0) then
  begin
    Err := Format('no %dx%d glyph cell fits in the %dx%d image', [GW, GH, SW, SH]);
    Exit;
  end;
  if Length(Chars) > cols * rows then
  begin
    Err := Format('%d characters but the image holds only %d cells', [Length(Chars), cols * rows]);
    Exit;
  end;
  Result := TBitmapFont.Create;
  Result.GlyphH := GH;
  Result.Colored := Colored;
  if LineHeight > 0 then Result.LineHeight := LineHeight
  else Result.LineHeight := GH + 2;
  // Copy the cells into a private atlas (same layout), as mask or colour.
  Result.Atlas := TPixelBuffer.Create(cols * GW, rows * GH);
  for y := 0 to rows * GH - 1 do
  begin
    s := PCardinal(SrcBuf.ScanLine[SY + y]) + SX;
    d := Result.Atlas.ScanLine[y];
    for x := 0 to cols * GW - 1 do
    begin
      px := s[x];
      if not Colored then
      begin
        a := px shr 24;
        px := Cardinal(a) * $01010101;   // premultiplied white at alpha a
      end;
      d[x] := px;
    end;
  end;
  if Proportional then
    Result.MissingAdvance := SpaceWidth + Spacing
  else
    Result.MissingAdvance := GW + Spacing;
  for i := 1 to Length(Chars) do
  begin
    ch := Chars[i];
    cx := ((i - 1) mod cols) * GW;
    cy := ((i - 1) div cols) * GH;
    g.X := cx;
    g.Y := cy;
    g.W := GW;
    g.Present := True;
    if Proportional then
    begin
      // Painted column range of the cell.
      first := GW;
      last := -1;
      for y := 0 to GH - 1 do
      begin
        d := PCardinal(Result.Atlas.ScanLine[cy + y]) + cx;
        for x := 0 to GW - 1 do
          if d[x] <> 0 then
          begin
            if x < first then first := x;
            if x > last then last := x;
          end;
      end;
      if last < 0 then
      begin
        g.W := 0;
        g.Advance := SpaceWidth + Spacing;
      end
      else
      begin
        g.X := cx + first;
        g.W := last - first + 1;
        g.Advance := g.W + Spacing;
      end;
    end
    else
      g.Advance := GW + Spacing;
    Result.Glyphs[ch] := g;
  end;
end;

function GlyphAdvance(const St: TTextStyle; Ch: AnsiChar): Integer; inline;
begin
  if St.Font = nil then
    Result := FONT5X7_ADVANCE * St.Scale
  else if St.Font.Glyphs[Ch].Present then
    Result := St.Font.Glyphs[Ch].Advance * St.Scale
  else
    Result := St.Font.MissingAdvance * St.Scale;
end;

function StyleGlyphHeight(const St: TTextStyle): Integer;
begin
  if St.Font = nil then Result := FONT5X7_H * St.Scale
  else Result := St.Font.GlyphH * St.Scale;
end;

function StyleLineStep(const St: TTextStyle): Integer;
begin
  if St.LineHeight > 0 then Result := St.LineHeight
  else if St.Font = nil then Result := (FONT5X7_H + 2) * St.Scale
  else Result := St.Font.LineHeight * St.Scale;
end;

function TextLineWidth(const St: TTextStyle; const S: AnsiString): Integer;
var
  i: Integer;
begin
  Result := 0;
  for i := 1 to Length(S) do
    Inc(Result, GlyphAdvance(St, S[i]));
end;

procedure AddLine(var L: TTextLines; var N: Integer; const S: AnsiString);
begin
  if N = Length(L) then SetLength(L, N * 2 + 4);
  L[N] := S;
  Inc(N);
end;

function LayoutText(const St: TTextStyle; const S: AnsiString): TTextLines;
var
  n, p, q, q2, len, lineStart, lastSpace, i, w, adv: Integer;
  para: AnsiString;
begin
  Result := nil;
  n := 0;
  p := 1;
  len := Length(S);
  repeat
    // One paragraph: up to the next newline (a CR before it is dropped).
    q := p;
    while (q <= len) and (S[q] <> #10) do Inc(q);
    para := Copy(S, p, q - p);
    if (Length(para) > 0) and (para[Length(para)] = #13) then
      SetLength(para, Length(para) - 1);
    if St.WrapWidth <= 0 then
      AddLine(Result, n, para)
    else
    begin
      lineStart := 1;
      lastSpace := 0;
      w := 0;
      i := 1;
      while i <= Length(para) do
      begin
        adv := GlyphAdvance(St, para[i]);
        if (w + adv > St.WrapWidth) and (i > lineStart) and (para[i] <> ' ') then
        begin
          if lastSpace >= lineStart then
          begin
            // Break at the last space, dropping the run of spaces before it.
            q2 := lastSpace;
            while (q2 > lineStart) and (para[q2 - 1] = ' ') do Dec(q2);
            AddLine(Result, n, Copy(para, lineStart, q2 - lineStart));
            lineStart := lastSpace + 1;
          end
          else
          begin
            AddLine(Result, n, Copy(para, lineStart, i - lineStart));
            lineStart := i;
          end;
          // Spaces at the start of a wrapped line are dropped.
          while (lineStart <= Length(para)) and (para[lineStart] = ' ') do
            Inc(lineStart);
          lastSpace := 0;
          w := 0;
          i := lineStart;
          Continue;
        end;
        if para[i] = ' ' then lastSpace := i;
        Inc(w, adv);
        Inc(i);
      end;
      // The rest, without trailing spaces that only overflowed.
      para := Copy(para, lineStart, MaxInt);
      w := TextLineWidth(St, para);
      i := Length(para);
      while (i > 0) and (para[i] = ' ') and (w > St.WrapWidth) do
      begin
        Dec(w, GlyphAdvance(St, ' '));
        Dec(i);
      end;
      SetLength(para, i);
      AddLine(Result, n, para);
    end;
    p := q + 1;
  until q > len;
  SetLength(Result, n);
end;

procedure DrawTextLine(const R: TRaster; const St: TTextStyle; X, Y: Integer;
  const S: AnsiString; const P: TPaint; const MaskBlit, ColorBlit: TBlit);
var
  i, cx, sc, gh: Integer;
  g: TGlyph;
  F: TBitmapFont;
begin
  F := St.Font;
  if F = nil then
  begin
    DrawText5x7(R, X, Y, S, St.Scale, P);
    Exit;
  end;
  sc := St.Scale;
  gh := F.GlyphH;
  if (Y + gh * sc <= R.ClipY1) or (Y >= R.ClipY2) then Exit;
  cx := X;
  for i := 1 to Length(S) do
  begin
    if cx >= R.ClipX2 then Break;
    g := F.Glyphs[S[i]];
    if g.Present then
    begin
      if (g.W > 0) and (cx + g.W * sc > R.ClipX1) then
        if F.Colored then
        begin
          if sc = 1 then Blit(R, F.Atlas, g.X, g.Y, g.W, gh, cx, Y, ColorBlit)
          else BlitScaled(R, F.Atlas, g.X, g.Y, g.W, gh, cx, Y, g.W * sc, gh * sc, ColorBlit);
        end
        else
        begin
          if sc = 1 then Blit(R, F.Atlas, g.X, g.Y, g.W, gh, cx, Y, MaskBlit)
          else BlitScaled(R, F.Atlas, g.X, g.Y, g.W, gh, cx, Y, g.W * sc, gh * sc, MaskBlit);
        end;
      Inc(cx, g.Advance * sc);
    end
    else
      Inc(cx, F.MissingAdvance * sc);
  end;
end;

end.