unit GfxSystemFont;

// Builds a GfxText mask font from an installed Windows font, so scripts
// can draw smooth text at any size instead of the 5x7 bitmap font.
//
// Each printable ASCII character (32..126) is drawn once with GDI,
// greyscale anti-aliased, white on black, into the font's atlas; the grey
// level becomes the glyph's alpha. After that the font is an ordinary
// TBitmapFont: it draws through the software raster like any other.

interface

uses
  GfxText;

// Face is the font family ("Segoe UI", "Consolas"). SizePx is the height in
// pixels. Returns nil and sets Err if Windows has no font with that face name
// (it would otherwise substitute one silently) or no handles left to draw it.
function CreateSystemFont(const Face: string; SizePx: Integer; Bold: Boolean;
  out Err: string): TBitmapFont;

implementation

{$POINTERMATH ON}

uses
  Winapi.Windows, System.SysUtils, System.Math, GfxCore;

const
  FIRST_CH = 32;
  LAST_CH = 126;
  ATLAS_MAX_W = 1024;
  NO_HANDLES = 'Windows has no graphics handles left';

function CreateSystemFont(const Face: string; SizePx: Integer; Bold: Boolean;
  out Err: string): TBitmapFont;
var
  DC, Atlas: HDC;
  F, OldF, OldF2: HFONT;
  TM: TTextMetric;
  Weight, c, x, y, cellW, rowH, atlasW, atlasH, i, a: Integer;
  Adv, Extra: array[FIRST_CH..LAST_CH] of Integer;
  PosX, PosY: array[FIRST_CH..LAST_CH] of Integer;
  Sz: TSize;
  ABC: TABC;
  Ch: WideChar;
  Got: array[0..LF_FACESIZE] of Char;
  Work, Buf: TPixelBuffer;
  Src, P: PCardinal;
  g: TGlyph;
begin
  Result := nil;
  Err := '';
  if Bold then Weight := FW_BOLD else Weight := FW_NORMAL;
  F := CreateFont(-SizePx, 0, 0, 0, Weight, 0, 0, 0, DEFAULT_CHARSET,
    OUT_TT_PRECIS, CLIP_DEFAULT_PRECIS, ANTIALIASED_QUALITY,
    DEFAULT_PITCH or FF_DONTCARE, PChar(Face));
  if F = 0 then
  begin
    Err := 'could not create font "' + Face + '"';
    Exit;
  end;
  Work := nil;
  try
    DC := CreateCompatibleDC(0);
    if DC = 0 then
    begin
      Err := NO_HANDLES;
      Exit;
    end;
    OldF := SelectObject(DC, F);
    try
      GetTextFace(DC, Length(Got), @Got[0]);
      if not SameText(string(PChar(@Got[0])), Face) then
      begin
        Err := 'font "' + Face + '" is not installed';
        Exit;
      end;
      GetTextMetrics(DC, TM);
      rowH := TM.tmHeight;
      // Measure every glyph and lay them out in rows of the atlas.
      x := 0;
      y := 0;
      atlasW := 0;
      for c := FIRST_CH to LAST_CH do
      begin
        Ch := WideChar(c);
        GetTextExtentPoint32W(DC, @Ch, 1, Sz);
        Adv[c] := Sz.cx;
        Extra[c] := 0;
        // Right overhang (italic and some lowercase glyphs) beyond the advance.
        if GetCharABCWidthsW(DC, c, c, ABC) and (ABC.abcC < 0) then
          Extra[c] := -ABC.abcC;
        cellW := Adv[c] + Extra[c] + 1;
        if (x > 0) and (x + cellW > ATLAS_MAX_W) then
        begin
          x := 0;
          Inc(y, rowH);
        end;
        PosX[c] := x;
        PosY[c] := y;
        Inc(x, cellW);
        atlasW := Max(atlasW, x);
      end;
      atlasH := y + rowH;
    finally
      SelectObject(DC, OldF);
      DeleteDC(DC);
    end;

    // Drawn in a buffer of its own: one that GDI has used keeps two Windows
    // handles, and a script can make thousands of fonts.
    Work := TPixelBuffer.Create(atlasW, atlasH);
    Atlas := Work.DC;
    if Atlas = 0 then
    begin
      Err := NO_HANDLES;
      Exit;
    end;
    OldF2 := SelectObject(Atlas, F);
    SetBkMode(Atlas, TRANSPARENT);
    SetTextColor(Atlas, RGB(255, 255, 255));
    SetTextAlign(Atlas, TA_LEFT or TA_TOP);
    for c := FIRST_CH + 1 to LAST_CH do
    begin
      Ch := WideChar(c);
      TextOutW(Atlas, PosX[c], PosY[c], @Ch, 1);
    end;
    GdiFlush;
    SelectObject(Atlas, OldF2);

    // Grey level -> premultiplied white at that alpha, as mask fonts store it.
    Buf := TPixelBuffer.Create(atlasW, atlasH);
    Src := Work.Bits;
    P := Buf.Bits;
    for i := 0 to Buf.PixelCount - 1 do
    begin
      a := (Src[i] shr 8) and $FF;
      P[i] := Cardinal(a) * $01010101;
    end;

    Result := TBitmapFont.Create;
    Result.Atlas := Buf;
    Result.GlyphH := rowH;
    Result.LineHeight := rowH + TM.tmExternalLeading;
    Result.Colored := False;
    Result.MissingAdvance := Adv[Ord('?')];
    for c := FIRST_CH to LAST_CH do
    begin
      g.X := PosX[c];
      g.Y := PosY[c];
      g.W := Adv[c] + Extra[c];
      if c = FIRST_CH then g.W := 0;
      g.Advance := Adv[c];
      g.Present := True;
      Result.Glyphs[AnsiChar(c)] := g;
    end;
  finally
    Work.Free;
    DeleteObject(F);
  end;
end;

end.
