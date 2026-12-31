unit AudioCapture;

// Holds rendered audio (interleaved stereo 32-bit floats), measures it and
// writes it out as a WAV file. Used by offline rendering (auOffline/auRender)
// and by the tests, which check levels, clicks and timing through Analyze and
// Onsets rather than by listening.

interface

{$Q-}{$R-}

uses
  System.SysUtils, System.Classes;

type
  TAudioAnalysis = record
    Frames: Int64;
    Peak: Double;       // largest |sample|, either channel
    Rms: Double;        // over both channels
    MaxStep: Double;    // largest jump between neighbouring samples: clicks
    Clipped: Int64;     // samples at or beyond full scale
    Dc: Double;         // mean, both channels
  end;

  TAudioCapture = class
  private
    FData: TArray<Single>;
    FFrames: Int64;
    FSampleRate: Integer;
    FMaxFrames: Int64;
    procedure ClampRange(var FromFrame, ToFrame: Int64);
  public
    constructor Create(SampleRate: Integer; MaxSeconds: Double);
    // Appends Frames stereo frames; returns False (and appends nothing) when
    // the capture would grow past MaxSeconds.
    function Append(Src: PSingle; Frames: Integer): Boolean;
    procedure Clear;
    function Analyze(FromFrame, ToFrame: Int64): TAudioAnalysis;
    // Start frames of sounds: where the level first rises above ThresholdDb
    // after at least MinGapFrames below it.
    function Onsets(ThresholdDb: Double; MinGapFrames: Int64): TArray<Int64>;
    // Bits: 16 or 24 (PCM, TPDF-dithered) or 32 (IEEE float).
    procedure SaveWav(const FileName: string; Bits: Integer);
    function Sample(Frame: Int64; Channel: Integer): Single;
    property Frames: Int64 read FFrames;
    property SampleRate: Integer read FSampleRate;
  end;

implementation

uses
  System.Math, AudioDsp;

constructor TAudioCapture.Create(SampleRate: Integer; MaxSeconds: Double);
begin
  inherited Create;
  FSampleRate := SampleRate;
  FMaxFrames := Round(MaxSeconds * SampleRate);
end;

procedure TAudioCapture.Clear;
begin
  FData := nil;
  FFrames := 0;
end;

function TAudioCapture.Append(Src: PSingle; Frames: Integer): Boolean;
var
  Need, Cap: Int64;
begin
  Result := FFrames + Frames <= FMaxFrames;
  if (not Result) or (Frames <= 0) then Exit;
  Need := (FFrames + Frames) * 2;
  if Need > Length(FData) then
  begin
    Cap := Max(Need, Int64(Length(FData)) * 2);
    Cap := Max(Cap, 65536);
    SetLength(FData, Cap);
  end;
  Move(Src^, FData[FFrames * 2], Frames * 2 * SizeOf(Single));
  Inc(FFrames, Frames);
end;

function TAudioCapture.Sample(Frame: Int64; Channel: Integer): Single;
begin
  if (Frame < 0) or (Frame >= FFrames) then Exit(0);
  Result := FData[Frame * 2 + (Channel and 1)];
end;

procedure TAudioCapture.ClampRange(var FromFrame, ToFrame: Int64);
begin
  if FromFrame < 0 then FromFrame := 0;
  if (ToFrame < 0) or (ToFrame > FFrames) then ToFrame := FFrames;
  if ToFrame < FromFrame then ToFrame := FromFrame;
end;

function TAudioCapture.Analyze(FromFrame, ToFrame: Int64): TAudioAnalysis;
var
  i: Int64;
  c: Integer;
  S, Prev, Sum, SumSq, A: Double;
begin
  ClampRange(FromFrame, ToFrame);
  FillChar(Result, SizeOf(Result), 0);
  Result.Frames := ToFrame - FromFrame;
  if Result.Frames = 0 then Exit;
  Sum := 0;
  SumSq := 0;
  for c := 0 to 1 do
  begin
    Prev := FData[FromFrame * 2 + c];
    for i := FromFrame to ToFrame - 1 do
    begin
      S := FData[i * 2 + c];
      A := Abs(S);
      if A > Result.Peak then Result.Peak := A;
      if A >= 0.99999 then Inc(Result.Clipped);
      if Abs(S - Prev) > Result.MaxStep then Result.MaxStep := Abs(S - Prev);
      Prev := S;
      Sum := Sum + S;
      SumSq := SumSq + S * S;
    end;
  end;
  Result.Rms := Sqrt(SumSq / (2 * Result.Frames));
  Result.Dc := Sum / (2 * Result.Frames);
end;

function TAudioCapture.Onsets(ThresholdDb: Double; MinGapFrames: Int64): TArray<Int64>;
var
  Thr: Double;
  i, QuietRun: Int64;
  Count: Integer;
  A: Double;
begin
  Thr := DbToGain(ThresholdDb);
  SetLength(Result, 16);
  Count := 0;
  QuietRun := MinGapFrames;   // silence before the start counts as a gap
  for i := 0 to FFrames - 1 do
  begin
    A := Max(Abs(FData[i * 2]), Abs(FData[i * 2 + 1]));
    if A > Thr then
    begin
      if QuietRun >= MinGapFrames then
      begin
        if Count = Length(Result) then SetLength(Result, Count * 2);
        Result[Count] := i;
        Inc(Count);
      end;
      QuietRun := 0;
    end
    else
      Inc(QuietRun);
  end;
  SetLength(Result, Count);
end;

procedure TAudioCapture.SaveWav(const FileName: string; Bits: Integer);
var
  F: TFileStream;
  DataBytes, BytesPerSample: Integer;
  i: Int64;
  Seed: UInt32;
  Buf: TBytes;
  BufPos: Integer;

  procedure W32(V: UInt32); begin F.WriteBuffer(V, 4); end;
  procedure W16(V: Word); begin F.WriteBuffer(V, 2); end;
  procedure Tag(const S: AnsiString); begin F.WriteBuffer(S[1], 4); end;

  function Rand: Double;   // uniform [0, 1)
  begin
    Seed := Seed xor (Seed shl 13);
    Seed := Seed xor (Seed shr 17);
    Seed := Seed xor (Seed shl 5);
    Result := Seed / 4294967296.0;
  end;

  procedure Flush;
  begin
    if BufPos > 0 then F.WriteBuffer(Buf[0], BufPos);
    BufPos := 0;
  end;

  procedure PutSample(S: Single);
  var
    Scale, D: Double;
    V: Integer;
  begin
    if BufPos + 4 > Length(Buf) then Flush;
    case Bits of
      32:
        begin
          PSingle(@Buf[BufPos])^ := S;
          Inc(BufPos, 4);
        end;
      24:
        begin
          Scale := 8388607;
          D := S * Scale + (Rand - Rand);       // TPDF dither, +-1 LSB
          V := Round(Clamp(D, -8388608, 8388607));
          Buf[BufPos] := V and $FF;
          Buf[BufPos + 1] := (V shr 8) and $FF;
          Buf[BufPos + 2] := (V shr 16) and $FF;
          Inc(BufPos, 3);
        end;
    else
      begin
        Scale := 32767;
        D := S * Scale + (Rand - Rand);
        V := Round(Clamp(D, -32768, 32767));
        PSmallInt(@Buf[BufPos])^ := SmallInt(V);
        Inc(BufPos, 2);
      end;
    end;
  end;

begin
  if not (Bits in [16, 24, 32]) then Bits := 16;
  BytesPerSample := Bits div 8;
  if FFrames * 2 * BytesPerSample > High(Integer) - 64 then
    raise EInOutError.Create('auSaveWav(): the capture is too long for a WAV file.');
  DataBytes := FFrames * 2 * BytesPerSample;
  Seed := $2545F491;   // fixed: the same render always writes the same file
  F := TFileStream.Create(FileName, fmCreate);
  try
    Tag('RIFF');
    if Bits = 32 then W32(4 + 26 + 12 + 8 + DataBytes) else W32(4 + 24 + 8 + DataBytes);
    Tag('WAVE');
    Tag('fmt ');
    if Bits = 32 then
    begin
      W32(18);
      W16(3);            // WAVE_FORMAT_IEEE_FLOAT
    end
    else
    begin
      W32(16);
      W16(1);            // WAVE_FORMAT_PCM
    end;
    W16(2);
    W32(FSampleRate);
    W32(FSampleRate * 2 * BytesPerSample);
    W16(2 * BytesPerSample);
    W16(Bits);
    if Bits = 32 then
    begin
      W16(0);            // cbSize
      Tag('fact');
      W32(4);
      W32(FFrames);
    end;
    Tag('data');
    W32(DataBytes);
    SetLength(Buf, 65536);
    BufPos := 0;
    for i := 0 to FFrames * 2 - 1 do
      PutSample(FData[i]);
    Flush;
  finally
    F.Free;
  end;
end;

end.
