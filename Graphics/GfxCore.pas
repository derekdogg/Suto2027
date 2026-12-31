unit GfxCore;

// Core pixel storage for the Suto graphics engine.
//
// TPixelBuffer is a plain 32-bit BGRA image: Width x Height pixels, rows
// stored TOP-DOWN and contiguous (stride = Width pixels), reached through a
// raw pointer. It replaces VCL TBitmap for everything the rasterisers touch:
// TBitmap.ScanLine is a property call with GDI bookkeeping behind it, and the
// old engine paid that cost per pixel in its line/circle/triangle paths.
//
// GDI interop is optional and lazy. A buffer starts as heap memory (sprites
// never need GDI, and a DIB section per sprite would burn GDI handles). The
// first call to DC moves the pixels into a top-down DIB section and selects
// it into a memory DC, so GDI (the widget engine, StretchBlt at present
// time) can draw on or read from the same pixels. After that the buffer
// stays DIB-backed. RULES when mixing the two:
//   * Bits/ScanLine pointers are invalidated by SetSize and by the FIRST
//     call to DC. Don't cache them across those calls.
//   * GDI batches drawing per thread. Call GdiFlush after GDI drawing and
//     before touching the pixels directly again (MSDN DIB-section rules).
//
// No VCL dependency: this unit (and the rasterisers built on it) can run
// headless.

interface

uses
  Winapi.Windows;

type
  TPixelBuffer = class
  private
    FWidth, FHeight: Integer;
    FBits: PCardinal;     // first pixel of the top row
    FHeap: Boolean;       // FBits is AllocMem'd (else owned by FDIB)
    FDIB: HBITMAP;
    FDC: HDC;
    FOldBmp: HGDIOBJ;
    procedure FreeStorage;
    function GetScanLine(y: Integer): Pointer; inline;
  public
    // Contents start zeroed (transparent black).
    constructor Create(AWidth, AHeight: Integer);
    destructor Destroy; override;
    // Resize. Contents are reset to zero, even if the size is unchanged.
    procedure SetSize(AWidth, AHeight: Integer);
    // Memory DC with the pixels selected as a DIB section (see unit notes).
    function DC: HDC;
    function HasDC: Boolean; inline;
    // Fill every pixel with Pixel (default zero).
    procedure Clear(Pixel: Cardinal = 0);
    // Pixel count and byte size of the whole image.
    function PixelCount: NativeInt; inline;
    property Width: Integer read FWidth;
    property Height: Integer read FHeight;
    property Bits: PCardinal read FBits;
    // Address of row y (0 = top). No bounds check.
    property ScanLine[y: Integer]: Pointer read GetScanLine;
  end;

// Fill Count 32-bit values at Dest with Value (rep stosd).
procedure FillDWord(var Dest; Count: Integer; Value: LongWord);

// BITMAPINFO describing a top-down 32bpp image of the given size, for
// CreateDIBSection / StretchDIBits.
procedure MakeTopDownBitmapInfo(AWidth, AHeight: Integer; out Info: TBitmapInfo);

implementation

{$POINTERMATH ON}

{$IFDEF CPUX64}
procedure FillDWord(var Dest; Count: Integer; Value: LongWord);
asm
  // Win64 ABI: RCX=@Dest, EDX=Count, R8D=Value
  PUSH RDI
  MOV  RDI, RCX
  MOV  EAX, R8D
  MOV  ECX, EDX
  TEST ECX, ECX
  JLE  @@done
  REP  STOSD
@@done:
  POP  RDI
end;
{$ELSE}
procedure FillDWord(var Dest; Count: Integer; Value: LongWord);
asm
  // Win32 register convention: EAX=@Dest, EDX=Count, ECX=Value.
  PUSH EDI
  MOV  EDI, EAX
  MOV  EAX, ECX
  MOV  ECX, EDX
  TEST ECX, ECX
  JLE  @@done
  REP  STOSD
@@done:
  POP  EDI
end;
{$ENDIF}

procedure MakeTopDownBitmapInfo(AWidth, AHeight: Integer; out Info: TBitmapInfo);
begin
  FillChar(Info, SizeOf(Info), 0);
  Info.bmiHeader.biSize := SizeOf(TBitmapInfoHeader);
  Info.bmiHeader.biWidth := AWidth;
  Info.bmiHeader.biHeight := -AHeight;   // negative = top-down rows
  Info.bmiHeader.biPlanes := 1;
  Info.bmiHeader.biBitCount := 32;
  Info.bmiHeader.biCompression := BI_RGB;
end;

{ TPixelBuffer }

constructor TPixelBuffer.Create(AWidth, AHeight: Integer);
begin
  inherited Create;
  SetSize(AWidth, AHeight);
end;

destructor TPixelBuffer.Destroy;
begin
  FreeStorage;
  inherited;
end;

procedure TPixelBuffer.FreeStorage;
begin
  if FDC <> 0 then
  begin
    SelectObject(FDC, FOldBmp);
    DeleteDC(FDC);
    FDC := 0;
  end;
  if FDIB <> 0 then
  begin
    DeleteObject(FDIB);
    FDIB := 0;
  end;
  if FHeap and (FBits <> nil) then
    FreeMem(FBits);
  FBits := nil;
  FHeap := False;
end;

procedure TPixelBuffer.SetSize(AWidth, AHeight: Integer);
var
  hadDC: Boolean;
begin
  if AWidth < 0 then AWidth := 0;
  if AHeight < 0 then AHeight := 0;
  hadDC := FDC <> 0;
  FreeStorage;
  FWidth := AWidth;
  FHeight := AHeight;
  if PixelCount > 0 then
  begin
    FBits := AllocMem(PixelCount * SizeOf(Cardinal));
    FHeap := True;
    // A buffer that was already GDI-backed (back/front buffers) keeps
    // being GDI-backed, so its next DC call doesn't pay for a copy.
    if hadDC then
      DC;
  end;
end;

function TPixelBuffer.HasDC: Boolean;
begin
  Result := FDC <> 0;
end;

function TPixelBuffer.DC: HDC;
var
  info: TBitmapInfo;
  dibBits: Pointer;
begin
  if FDC <> 0 then
    Exit(FDC);
  if PixelCount = 0 then
    Exit(0);
  MakeTopDownBitmapInfo(FWidth, FHeight, info);
  dibBits := nil;
  FDIB := CreateDIBSection(0, info, DIB_RGB_COLORS, dibBits, 0, 0);
  if (FDIB = 0) or (dibBits = nil) then
  begin
    if FDIB <> 0 then DeleteObject(FDIB);
    FDIB := 0;
    Exit(0);   // GDI out of resources: callers treat 0 as "no GDI path"
  end;
  FDC := CreateCompatibleDC(0);
  FOldBmp := SelectObject(FDC, FDIB);
  // Move the current pixels into the section, then drop the heap copy.
  if FBits <> nil then
  begin
    Move(FBits^, dibBits^, PixelCount * SizeOf(Cardinal));
    if FHeap then
      FreeMem(FBits);
  end;
  FBits := dibBits;
  FHeap := False;
  Result := FDC;
end;

procedure TPixelBuffer.Clear(Pixel: Cardinal);
begin
  if PixelCount = 0 then Exit;
  if FDC <> 0 then
    GdiFlush;  // pending GDI ops must land before we overwrite the bits
  if Pixel = 0 then
    FillChar(FBits^, PixelCount * SizeOf(Cardinal), 0)
  else
    FillDWord(FBits^, PixelCount, Pixel);
end;

function TPixelBuffer.PixelCount: NativeInt;
begin
  Result := NativeInt(FWidth) * FHeight;
end;

function TPixelBuffer.GetScanLine(y: Integer): Pointer;
begin
  Result := FBits + NativeInt(y) * FWidth;
end;

end.
