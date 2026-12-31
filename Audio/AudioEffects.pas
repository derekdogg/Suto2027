unit AudioEffects;

// Effects for the audio engine's buses: reverb, delay, chorus, compressor,
// equaliser, filter and drive. Each processes a stereo block of doubles in place.
//
// Threading. An effect is made, with all its memory, on the script's thread
// (CreateEffect), then handed to the engine; from then on only the audio
// thread touches it, and Process and SetParam never allocate. The script
// side frees effects only after the engine is gone.
//
// Parameters. Every effect has a fixed list of numbered parameters
// (FxParamDefs gives names, ranges and defaults for the script API). A change
// can ramp over a number of samples; ramps advance once per block, and
// frequencies ramp on a log scale. Effects recompute coefficients only when a
// parameter has moved.

interface

{$Q-}{$R-}

uses
  AudioDsp;

const
  MAX_FX_PARAMS = 10;
  FX_MAX_BLOCK = 128;

type
  TEffectKind = (fxReverb, fxDelay, fxChorus, fxCompressor, fxEq, fxFilter, fxDrive);

  TFxParamKind = (pkNumber, pkLog, pkBool, pkChoice, pkBus);

  TFxParamDef = record
    Name: string;
    Kind: TFxParamKind;
    Lo, Hi, Default: Double;
    Choices: string;           // pkChoice: comma-separated names, stored as their index
    Help: string;
  end;

  TDoubleArray = array[0..FX_MAX_BLOCK - 1] of Double;
  PDoubleArray = ^TDoubleArray;

  TFxContext = record
    SamplesPerBeat: Double;    // at the block's start, from the tempo map
    KeyL, KeyR: PDoubleArray;  // compressor sidechain input; nil: none
  end;

  TAudioEffect = class
  protected
    FSR: Integer;
    FKind: TEffectKind;
    FCount: Integer;
    FLog: array[0..MAX_FX_PARAMS - 1] of Boolean;
    FCur, FTarget, FStep: array[0..MAX_FX_PARAMS - 1] of Double;
    FLeft: array[0..MAX_FX_PARAMS - 1] of Integer;
    // Recompute whatever depends on the parameters.
    procedure Changed; virtual;
    procedure DoProcess(L, R: PDoubleArray; N: Integer; const Ctx: TFxContext); virtual; abstract;
  public
    Meter: Double;             // compressor: gain reduction in dB (>= 0)
    constructor Create(AKind: TEffectKind; ASampleRate: Integer); virtual;
    // Audio thread (or before the effect is handed over).
    procedure SetParam(Index: Integer; Value: Double; RampSamples: Integer);
    function Param(Index: Integer): Double; inline;
    procedure Process(L, R: PDoubleArray; N: Integer; const Ctx: TFxContext);
    // How long the effect keeps sounding after its input stops, in samples.
    function TailSamples(const Ctx: TFxContext): Int64; virtual;
    // The bus a compressor listens to (0: its own input).
    function KeyBus: Integer; virtual;
    property Kind: TEffectKind read FKind;
  end;

function FxParamDefs(Kind: TEffectKind): TArray<TFxParamDef>;
function FxKindName(Kind: TEffectKind): string;
function CreateEffect(Kind: TEffectKind; SampleRate: Integer): TAudioEffect;

const
  // Parameter numbers.
  RV_SIZE = 0; RV_DECAY = 1; RV_DAMPING = 2; RV_PREDELAY = 3; RV_MIX = 4; RV_WIDTH = 5;
  RV_LOWCUT = 6; RV_MOD = 7;
  DL_TIME = 0; DL_BEATS = 1; DL_FEEDBACK = 2; DL_MIX = 3; DL_PINGPONG = 4; DL_TONE = 5; DL_LOWCUT = 6;
  CH_RATE = 0; CH_DEPTH = 1; CH_DELAY = 2; CH_MIX = 3; CH_WIDTH = 4; CH_VOICES = 5; CH_FEEDBACK = 6;
  CP_THRESHOLD = 0; CP_RATIO = 1; CP_ATTACK = 2; CP_RELEASE = 3; CP_KNEE = 4; CP_MAKEUP = 5;
  CP_KEY = 6; CP_MIX = 7;
  EQ_LOWFREQ = 0; EQ_LOWGAIN = 1; EQ_MIDFREQ = 2; EQ_MIDGAIN = 3; EQ_MIDQ = 4; EQ_HIGHFREQ = 5;
  EQ_HIGHGAIN = 6; EQ_LOWCUT = 7; EQ_HIGHCUT = 8;
  FL_TYPE = 0; FL_CUTOFF = 1; FL_RESONANCE = 2; FL_MIX = 3;
  DR_DRIVE = 0; DR_TYPE = 1; DR_BIAS = 2; DR_LOWCUT = 3; DR_TONE = 4; DR_CABINET = 5; DR_LEVEL = 6; DR_MIX = 7;

implementation

uses
  System.Math;

const
  TWO_PI = 2 * Pi;

function Def(const Name: string; Kind: TFxParamKind; Lo, Hi, Default: Double; const Help: string;
  const Choices: string = ''): TFxParamDef;
begin
  Result.Name := Name;
  Result.Kind := Kind;
  Result.Lo := Lo;
  Result.Hi := Hi;
  Result.Default := Default;
  Result.Help := Help;
  Result.Choices := Choices;
end;

function FxParamDefs(Kind: TEffectKind): TArray<TFxParamDef>;
begin
  case Kind of
    fxReverb: Result := [
      Def('size', pkNumber, 0, 1, 0.6, 'room size, 0 to 1'),
      Def('decay', pkNumber, 0.1, 30, 2.5, 'seconds to fall 60 dB'),
      Def('damping', pkNumber, 0, 1, 0.4, 'how much faster highs die away, 0 to 1'),
      Def('predelay', pkNumber, 0, 0.5, 0.02, 'seconds before the reverb starts'),
      Def('mix', pkNumber, 0, 1, 1, 'wet share, 0 to 1 (1 on a send bus)'),
      Def('width', pkNumber, 0, 1, 1, 'stereo width, 0 to 1'),
      Def('lowcut', pkLog, 20, 2000, 120, 'Hz: lows below this stay dry'),
      Def('modulation', pkNumber, 0, 1, 0.3, 'slow movement that smooths the tail, 0 to 1')];
    fxDelay: Result := [
      Def('time', pkNumber, 0.001, 4, 0.375, 'seconds'),
      Def('beats', pkNumber, 0, 16, 0, 'beats on the tempo map; overrides time when above 0'),
      Def('feedback', pkNumber, 0, 0.95, 0.35, 'how much of each echo comes back, 0 to 0.95'),
      Def('mix', pkNumber, 0, 1, 1, 'wet share, 0 to 1 (1 on a send bus)'),
      Def('pingpong', pkBool, 0, 1, 0, 'echoes alternate left and right'),
      Def('tone', pkLog, 500, 20000, 6000, 'Hz: echoes get darker above this'),
      Def('lowcut', pkLog, 20, 2000, 100, 'Hz: echoes lose the lows below this')];
    fxChorus: Result := [
      Def('rate', pkNumber, 0.01, 5, 0.6, 'Hz'),
      Def('depth', pkNumber, 0, 10, 3, 'milliseconds of sweep'),
      Def('delay', pkNumber, 1, 30, 12, 'milliseconds, the centre of the sweep'),
      Def('mix', pkNumber, 0, 1, 0.5, 'wet share, 0 to 1'),
      Def('width', pkNumber, 0, 1, 1, 'stereo width, 0 to 1'),
      Def('voices', pkNumber, 1, 3, 2, 'sweeping copies, 1 to 3'),
      Def('feedback', pkNumber, 0, 0.7, 0, '0 to 0.7 (a flanger with short delays)')];
    fxCompressor: Result := [
      Def('threshold', pkNumber, -60, 0, -18, 'dBFS where it starts'),
      Def('ratio', pkNumber, 1, 20, 4, 'dB in for each dB out above the threshold'),
      Def('attack', pkNumber, 0.0001, 0.5, 0.005, 'seconds'),
      Def('release', pkNumber, 0.005, 3, 0.15, 'seconds'),
      Def('knee', pkNumber, 0, 24, 6, 'dB of soft knee'),
      Def('makeup', pkNumber, 0, 24, 0, 'dB of gain after'),
      Def('key', pkBus, 0, 15, 0, 'a bus to listen to instead of its own input (ducking)'),
      Def('mix', pkNumber, 0, 1, 1, 'compressed share, 0 to 1 (parallel compression)')];
    fxEq: Result := [
      Def('lowFreq', pkLog, 20, 1000, 120, 'Hz, low shelf'),
      Def('lowGain', pkNumber, -24, 24, 0, 'dB'),
      Def('midFreq', pkLog, 100, 10000, 1000, 'Hz, mid bell'),
      Def('midGain', pkNumber, -24, 24, 0, 'dB'),
      Def('midQ', pkNumber, 0.2, 10, 0.8, 'bandwidth: higher is narrower'),
      Def('highFreq', pkLog, 1000, 20000, 8000, 'Hz, high shelf'),
      Def('highGain', pkNumber, -24, 24, 0, 'dB'),
      Def('lowCut', pkLog, 10, 2000, 10, 'Hz: a 12 dB/octave highpass (10 is off)'),
      Def('highCut', pkLog, 1000, 22000, 22000, 'Hz: a 12 dB/octave lowpass (22000 is off)')];
    fxFilter: Result := [
      Def('type', pkChoice, 0, 3, 0, 'lowpass, highpass, bandpass or notch', 'lowpass,highpass,bandpass,notch'),
      Def('cutoff', pkLog, 20, 20000, 1000, 'Hz'),
      Def('resonance', pkNumber, 0, 1, 0.2, '0 to 1'),
      Def('mix', pkNumber, 0, 1, 1, 'filtered share, 0 to 1')];
    fxDrive: Result := [
      Def('drive', pkNumber, 0, 60, 18, 'dB of gain into the clipper'),
      Def('type', pkChoice, 0, 2, 0, 'soft, hard or tube (asymmetric: even harmonics)', 'soft,hard,tube'),
      Def('bias', pkNumber, 0, 0.9, 0, 'offset into the clipper: more even harmonics, 0 to 0.9'),
      Def('lowcut', pkLog, 20, 1000, 80, 'Hz: lows taken out before clipping (tighter)'),
      Def('tone', pkLog, 500, 20000, 6000, 'Hz: a 12 dB/octave lowpass after clipping'),
      Def('cabinet', pkBool, 0, 1, 0, 'a guitar speaker cabinet after the clipper'),
      Def('level', pkNumber, -24, 24, 0, 'dB of output'),
      Def('mix', pkNumber, 0, 1, 1, 'driven share, 0 to 1')];
  end;
end;

function FxKindName(Kind: TEffectKind): string;
const
  NAMES: array[TEffectKind] of string = ('reverb', 'delay', 'chorus', 'compressor', 'eq', 'filter', 'drive');
begin
  Result := NAMES[Kind];
end;

{ TAudioEffect }

constructor TAudioEffect.Create(AKind: TEffectKind; ASampleRate: Integer);
var
  Defs: TArray<TFxParamDef>;
  i: Integer;
begin
  inherited Create;
  FKind := AKind;
  FSR := ASampleRate;
  Defs := FxParamDefs(AKind);
  FCount := Length(Defs);
  for i := 0 to FCount - 1 do
  begin
    FLog[i] := Defs[i].Kind = pkLog;
    if FLog[i] then FCur[i] := Log2(Defs[i].Default) else FCur[i] := Defs[i].Default;
    FTarget[i] := FCur[i];
  end;
end;

procedure TAudioEffect.Changed;
begin
end;

procedure TAudioEffect.SetParam(Index: Integer; Value: Double; RampSamples: Integer);
begin
  if (Index < 0) or (Index >= FCount) or not IsFiniteNum(Value) then Exit;
  if FLog[Index] then Value := Log2(Max(Value, 1e-3));
  FTarget[Index] := Value;
  if RampSamples <= 0 then
  begin
    FCur[Index] := Value;
    FLeft[Index] := 0;
    Changed;
  end
  else
  begin
    FStep[Index] := (Value - FCur[Index]) / RampSamples;
    FLeft[Index] := RampSamples;
  end;
end;

function TAudioEffect.Param(Index: Integer): Double;
begin
  if FLog[Index] then Result := Power(2, FCur[Index]) else Result := FCur[Index];
end;

procedure TAudioEffect.Process(L, R: PDoubleArray; N: Integer; const Ctx: TFxContext);
var
  i: Integer;
  Moved: Boolean;
begin
  Moved := False;
  for i := 0 to FCount - 1 do
    if FLeft[i] > 0 then
    begin
      Moved := True;
      if FLeft[i] <= N then
      begin
        FCur[i] := FTarget[i];
        FLeft[i] := 0;
      end
      else
      begin
        FCur[i] := FCur[i] + FStep[i] * N;
        Dec(FLeft[i], N);
      end;
    end;
  if Moved then Changed;
  DoProcess(L, R, N, Ctx);
end;

function TAudioEffect.TailSamples(const Ctx: TFxContext): Int64;
begin
  Result := FSR div 20;
end;

function TAudioEffect.KeyBus: Integer;
begin
  Result := 0;
end;

// ---- building blocks ---------------------------------------------------------------

type
  // A delay line of doubles with a power-of-two buffer, read at a fractional
  // distance behind the write point.
  TDelayLine = record
    Buf: TArray<Double>;
    Mask, Pos: Integer;
    procedure Init(MaxSamples: Integer);
    procedure Write(X: Double); inline;
    function Read(Delay: Double): Double; inline;     // Delay >= 1
    function ReadInt(Delay: Integer): Double; inline;
  end;

  TOnePole = record
    Y, A: Double;                        // y += a * (x - y)
    procedure SetLowpass(Hz, SR: Double);
    function Lowpass(X: Double): Double; inline;
    function Highpass(X: Double): Double; inline;
  end;

  TBiquad = record
    B0, B1, B2, A1, A2: Double;
    Z1L, Z2L, Z1R, Z2R: Double;
    Active: Boolean;
    procedure Bypass;
    procedure LowShelf(Hz, Db, SR: Double);
    procedure HighShelf(Hz, Db, SR: Double);
    procedure Peak(Hz, Db, Q, SR: Double);
    procedure Highpass(Hz, SR: Double);
    procedure Lowpass(Hz, SR: Double);
    procedure Run(L, R: PDoubleArray; N: Integer);
  end;

procedure TDelayLine.Init(MaxSamples: Integer);
var
  Size: Integer;
begin
  Size := 4;
  while Size < MaxSamples + 4 do Size := Size * 2;
  SetLength(Buf, Size);
  Mask := Size - 1;
  Pos := 0;
end;

procedure TDelayLine.Write(X: Double);
begin
  Buf[Pos] := X;
  Pos := (Pos + 1) and Mask;
end;

function TDelayLine.Read(Delay: Double): Double;
var
  D: Integer;
  F, A, B: Double;
begin
  D := Trunc(Delay);
  F := Delay - D;
  A := Buf[(Pos - D) and Mask];
  B := Buf[(Pos - D - 1) and Mask];
  Result := A + (B - A) * F;
end;

function TDelayLine.ReadInt(Delay: Integer): Double;
begin
  Result := Buf[(Pos - Delay) and Mask];
end;

procedure TOnePole.SetLowpass(Hz, SR: Double);
begin
  A := 1 - Exp(-TWO_PI * Min(Hz, SR * 0.49) / SR);
end;

function TOnePole.Lowpass(X: Double): Double;
begin
  Y := Y + A * (X - Y);
  Result := Y;
end;

function TOnePole.Highpass(X: Double): Double;
begin
  Y := Y + A * (X - Y);
  Result := X - Y;
end;

procedure TBiquad.Bypass;
begin
  Active := False;
end;

// RBJ cookbook filters, normalised by a0.
procedure SetBiquad(var F: TBiquad; b0, b1, b2, a0, a1, a2: Double);
begin
  F.B0 := b0 / a0; F.B1 := b1 / a0; F.B2 := b2 / a0;
  F.A1 := a1 / a0; F.A2 := a2 / a0;
  F.Active := True;
end;

procedure TBiquad.LowShelf(Hz, Db, SR: Double);
var
  A, W, C, S, Al, Sq: Double;
begin
  if Abs(Db) < 0.01 then begin Active := False; Exit; end;
  A := Power(10, Db / 40);
  W := TWO_PI * Min(Hz, SR * 0.45) / SR;
  C := Cos(W); S := Sin(W);
  Al := S / 2 * Sqrt(2);                    // shelf slope 1
  Sq := 2 * Sqrt(A) * Al;
  SetBiquad(Self, A * ((A + 1) - (A - 1) * C + Sq), 2 * A * ((A - 1) - (A + 1) * C), A * ((A + 1) - (A - 1) * C - Sq),
    (A + 1) + (A - 1) * C + Sq, -2 * ((A - 1) + (A + 1) * C), (A + 1) + (A - 1) * C - Sq);
end;

procedure TBiquad.HighShelf(Hz, Db, SR: Double);
var
  A, W, C, S, Al, Sq: Double;
begin
  if Abs(Db) < 0.01 then begin Active := False; Exit; end;
  A := Power(10, Db / 40);
  W := TWO_PI * Min(Hz, SR * 0.45) / SR;
  C := Cos(W); S := Sin(W);
  Al := S / 2 * Sqrt(2);
  Sq := 2 * Sqrt(A) * Al;
  SetBiquad(Self, A * ((A + 1) + (A - 1) * C + Sq), -2 * A * ((A - 1) + (A + 1) * C), A * ((A + 1) + (A - 1) * C - Sq),
    (A + 1) - (A - 1) * C + Sq, 2 * ((A - 1) - (A + 1) * C), (A + 1) - (A - 1) * C - Sq);
end;

procedure TBiquad.Peak(Hz, Db, Q, SR: Double);
var
  A, W, C, Al: Double;
begin
  if Abs(Db) < 0.01 then begin Active := False; Exit; end;
  A := Power(10, Db / 40);
  W := TWO_PI * Min(Hz, SR * 0.45) / SR;
  C := Cos(W);
  Al := Sin(W) / (2 * Q);
  SetBiquad(Self, 1 + Al * A, -2 * C, 1 - Al * A, 1 + Al / A, -2 * C, 1 - Al / A);
end;

procedure TBiquad.Highpass(Hz, SR: Double);
var
  W, C, Al: Double;
begin
  W := TWO_PI * Min(Hz, SR * 0.45) / SR;
  C := Cos(W);
  Al := Sin(W) / Sqrt(2);
  SetBiquad(Self, (1 + C) / 2, -(1 + C), (1 + C) / 2, 1 + Al, -2 * C, 1 - Al);
end;

procedure TBiquad.Lowpass(Hz, SR: Double);
var
  W, C, Al: Double;
begin
  W := TWO_PI * Min(Hz, SR * 0.45) / SR;
  C := Cos(W);
  Al := Sin(W) / Sqrt(2);
  SetBiquad(Self, (1 - C) / 2, 1 - C, (1 - C) / 2, 1 + Al, -2 * C, 1 - Al);
end;

// Transposed direct form II, both channels.
procedure TBiquad.Run(L, R: PDoubleArray; N: Integer);
var
  i: Integer;
  X, Y: Double;
begin
  if not Active then Exit;
  for i := 0 to N - 1 do
  begin
    X := L[i];
    Y := B0 * X + Z1L;
    Z1L := B1 * X - A1 * Y + Z2L;
    Z2L := B2 * X - A2 * Y;
    L[i] := Y;
    X := R[i];
    Y := B0 * X + Z1R;
    Z1R := B1 * X - A1 * Y + Z2R;
    Z2R := B2 * X - A2 * Y;
    R[i] := Y;
  end;
end;

// ---- reverb ------------------------------------------------------------------------

// An 8-line feedback delay network: predelay, four allpass diffusers a side,
// then eight delay lines mixed through a Hadamard matrix, each with a damping
// lowpass and a gain that sets the decay time. The line lengths drift slowly
// (modulation), which smooths the tail and keeps it from ringing metallic.
const
  FDN_LINES = 8;
  FDN_MS: array[0..FDN_LINES - 1] of Double = (29.7, 37.1, 41.1, 43.7, 47.9, 53.3, 59.3, 67.1);
  DIFF_MS: array[0..3] of Double = (4.77, 3.59, 12.73, 9.30);
  MOD_HZ: array[0..FDN_LINES - 1] of Double = (0.53, 0.71, 0.89, 0.61, 0.97, 0.79, 1.13, 0.67);
  MAX_SIZE_SCALE = 2.0;
  MOD_SAMPLES = 12;

type
  TReverb = class(TAudioEffect)
  private
    Pre: array[0..1] of TDelayLine;
    Diff: array[0..1, 0..3] of TDelayLine;
    DiffLen: array[0..3] of Integer;
    Lines: array[0..FDN_LINES - 1] of TDelayLine;
    Len, Gain: array[0..FDN_LINES - 1] of Double;
    Damp: array[0..FDN_LINES - 1] of TOnePole;
    LowCut: array[0..1] of TOnePole;
    ModPhase, ModInc: array[0..FDN_LINES - 1] of Double;
    PreSamples: Integer;
    Wet, Dry, WidthMid, WidthSide, ModDepth: Double;
  protected
    procedure Changed; override;
    procedure DoProcess(L, R: PDoubleArray; N: Integer; const Ctx: TFxContext); override;
  public
    constructor Create(AKind: TEffectKind; ASampleRate: Integer); override;
    function TailSamples(const Ctx: TFxContext): Int64; override;
  end;

constructor TReverb.Create(AKind: TEffectKind; ASampleRate: Integer);
var
  i, c: Integer;
begin
  inherited;
  for c := 0 to 1 do
  begin
    Pre[c].Init(Round(0.5 * FSR) + 2);
    for i := 0 to 3 do
    begin
      DiffLen[i] := Max(1, Round(DIFF_MS[i] * FSR / 1000));
      Diff[c, i].Init(DiffLen[i] + 2);
    end;
  end;
  for i := 0 to FDN_LINES - 1 do
  begin
    Lines[i].Init(Round(FDN_MS[i] * MAX_SIZE_SCALE * FSR / 1000) + MOD_SAMPLES + 4);
    ModPhase[i] := i / FDN_LINES;
    ModInc[i] := MOD_HZ[i] / FSR;
  end;
  Changed;
end;

procedure TReverb.Changed;
var
  i: Integer;
  Scale, Decay, DampHz, W: Double;
begin
  Scale := 0.35 + (MAX_SIZE_SCALE - 0.35) * Param(RV_SIZE);
  // Measured decay comes out about 13% short of the loop gains' figure (the
  // diffusers and the taps spread energy early): calibrated by measurement.
  Decay := Param(RV_DECAY) * 1.15;
  // Damping: the loop lowpass, from 20 kHz (none) down to about 1.5 kHz.
  DampHz := 20000 * Power(1500 / 20000, Param(RV_DAMPING));
  for i := 0 to FDN_LINES - 1 do
  begin
    Len[i] := FDN_MS[i] * Scale * FSR / 1000;
    Gain[i] := Power(10, -3 * Len[i] / (Decay * FSR));
    Damp[i].SetLowpass(DampHz, FSR);
  end;
  PreSamples := Max(1, Round(Param(RV_PREDELAY) * FSR));
  Wet := Param(RV_MIX);
  Dry := 1 - Wet;
  W := Param(RV_WIDTH);
  WidthMid := 1;
  WidthSide := W;
  LowCut[0].SetLowpass(Param(RV_LOWCUT), FSR);
  LowCut[1].SetLowpass(Param(RV_LOWCUT), FSR);
  ModDepth := MOD_SAMPLES * Param(RV_MOD);
end;

procedure TReverb.DoProcess(L, R: PDoubleArray; N: Integer; const Ctx: TFxContext);
const
  DIFF_G = 0.7;
  NORM = 0.35355339059327373;   // 1 / sqrt(8)
var
  s, i, c: Integer;
  X: array[0..1] of Double;
  V, D, Y: Double;
  O: array[0..FDN_LINES - 1] of Double;
  A0, A1, A2, A3, B0, B1, B2, B3: Double;
  OutL, OutR, M, S2: Double;
begin
  for s := 0 to N - 1 do
  begin
    // Predelay and diffusion, each side.
    X[0] := L[s];
    X[1] := R[s];
    for c := 0 to 1 do
    begin
      Pre[c].Write(X[c]);
      V := Pre[c].ReadInt(PreSamples);
      for i := 0 to 3 do
      begin
        D := Diff[c, i].ReadInt(DiffLen[i]);
        Y := D - DIFF_G * V;
        Diff[c, i].Write(V + DIFF_G * Y);
        V := Y;
      end;
      X[c] := V;
    end;
    // Read the lines (modulated), damp them.
    for i := 0 to FDN_LINES - 1 do
    begin
      ModPhase[i] := ModPhase[i] + ModInc[i];
      if ModPhase[i] >= 1 then ModPhase[i] := ModPhase[i] - 1;
      D := Len[i] + ModDepth * (1 + SineAt(ModPhase[i])) * 0.5;
      O[i] := Damp[i].Lowpass(Lines[i].Read(Max(1, D))) * Gain[i];
    end;
    // Hadamard 8x8 by three butterfly stages.
    A0 := O[0] + O[1]; A1 := O[0] - O[1]; A2 := O[2] + O[3]; A3 := O[2] - O[3];
    B0 := O[4] + O[5]; B1 := O[4] - O[5]; B2 := O[6] + O[7]; B3 := O[6] - O[7];
    O[0] := A0 + A2; O[2] := A0 - A2; O[1] := A1 + A3; O[3] := A1 - A3;
    O[4] := B0 + B2; O[6] := B0 - B2; O[5] := B1 + B3; O[7] := B1 - B3;
    for i := 0 to 3 do
    begin
      A0 := O[i];
      O[i] := (A0 + O[i + 4]) * NORM;
      O[i + 4] := (A0 - O[i + 4]) * NORM;
    end;
    // Inputs: left into the even lines, right into the odd ones.
    for i := 0 to FDN_LINES - 1 do
      Lines[i].Write(O[i] + X[i and 1] * 0.5);
    // Taps: different sign patterns make the two sides uncorrelated.
    OutL := (O[0] - O[2] + O[4] - O[6] + O[1] + O[5]) * 0.4;
    OutR := (O[1] - O[3] + O[5] - O[7] + O[2] + O[6]) * 0.4;
    // Width, then keep the lows out of the wet signal.
    M := (OutL + OutR) * 0.5 * WidthMid;
    S2 := (OutL - OutR) * 0.5 * WidthSide;
    OutL := LowCut[0].Highpass(M + S2);
    OutR := LowCut[1].Highpass(M - S2);
    L[s] := L[s] * Dry + OutL * Wet;
    R[s] := R[s] * Dry + OutR * Wet;
  end;
end;

function TReverb.TailSamples(const Ctx: TFxContext): Int64;
begin
  Result := Round((Param(RV_DECAY) * 1.5 + Param(RV_PREDELAY) + 0.1) * FSR);
end;

// ---- delay -------------------------------------------------------------------------

type
  TDelay = class(TAudioEffect)
  private
    Line: array[0..1] of TDelayLine;
    Tone, Low: array[0..1] of TOnePole;
    Current: Double;          // the delay in samples, gliding to the target
    Wet, Dry, Fb: Double;
    PingPong: Boolean;
    function TargetSamples(const Ctx: TFxContext): Double;
  protected
    procedure Changed; override;
    procedure DoProcess(L, R: PDoubleArray; N: Integer; const Ctx: TFxContext); override;
  public
    constructor Create(AKind: TEffectKind; ASampleRate: Integer); override;
    function TailSamples(const Ctx: TFxContext): Int64; override;
  end;

constructor TDelay.Create(AKind: TEffectKind; ASampleRate: Integer);
begin
  inherited;
  Line[0].Init(4 * FSR + 8);
  Line[1].Init(4 * FSR + 8);
  Current := -1;
  Changed;
end;

procedure TDelay.Changed;
var
  c: Integer;
begin
  Wet := Param(DL_MIX);
  Dry := 1 - Wet;
  Fb := Param(DL_FEEDBACK);
  PingPong := Param(DL_PINGPONG) >= 0.5;
  for c := 0 to 1 do
  begin
    Tone[c].SetLowpass(Param(DL_TONE), FSR);
    Low[c].SetLowpass(Param(DL_LOWCUT), FSR);
  end;
end;

function TDelay.TargetSamples(const Ctx: TFxContext): Double;
begin
  if (Param(DL_BEATS) > 0) and (Ctx.SamplesPerBeat > 0) then
    Result := Param(DL_BEATS) * Ctx.SamplesPerBeat
  else
    Result := Param(DL_TIME) * FSR;
  Result := Max(1, Min(4 * FSR, Result));
end;

procedure TDelay.DoProcess(L, R: PDoubleArray; N: Integer; const Ctx: TFxContext);
var
  s: Integer;
  Target, YL, YR, InL, InR: Double;
begin
  Target := TargetSamples(Ctx);
  if Current < 0 then Current := Target;
  for s := 0 to N - 1 do
  begin
    // A changed time glides over about 50 ms, like tape, rather than jumping.
    Current := Current + (Target - Current) * 0.0005;
    YL := Line[0].Read(Current);
    YR := Line[1].Read(Current);
    InL := L[s];
    InR := R[s];
    if PingPong then
    begin
      Line[0].Write(Low[0].Highpass(Tone[0].Lowpass((InL + InR) * 0.5 + Fb * YR)));
      Line[1].Write(Low[1].Highpass(Tone[1].Lowpass(Fb * YL)));
    end
    else
    begin
      Line[0].Write(Low[0].Highpass(Tone[0].Lowpass(InL + Fb * YL)));
      Line[1].Write(Low[1].Highpass(Tone[1].Lowpass(InR + Fb * YR)));
    end;
    L[s] := InL * Dry + YL * Wet;
    R[s] := InR * Dry + YR * Wet;
  end;
end;

function TDelay.TailSamples(const Ctx: TFxContext): Int64;
var
  Echoes: Double;
begin
  if Fb < 0.001 then Echoes := 1 else Echoes := Ln(1e-4) / Ln(Fb);
  Result := Round(TargetSamples(Ctx) * (Echoes + 2));
end;

// ---- chorus ------------------------------------------------------------------------

type
  TChorus = class(TAudioEffect)
  private
    Line: array[0..1] of TDelayLine;
    Phase, Inc, DelayS, DepthS, Wet, Dry, Spread, Fb: Double;
    Voices: Integer;
    LastL, LastR: Double;
  protected
    procedure Changed; override;
    procedure DoProcess(L, R: PDoubleArray; N: Integer; const Ctx: TFxContext); override;
  public
    constructor Create(AKind: TEffectKind; ASampleRate: Integer); override;
  end;

constructor TChorus.Create(AKind: TEffectKind; ASampleRate: Integer);
begin
  inherited;
  Line[0].Init(Round(0.05 * FSR));
  Line[1].Init(Round(0.05 * FSR));
  Changed;
end;

procedure TChorus.Changed;
begin
  Inc := Param(CH_RATE) / FSR;
  DelayS := Param(CH_DELAY) * FSR / 1000;
  DepthS := Min(Param(CH_DEPTH) * FSR / 1000, DelayS - 1);
  Wet := Param(CH_MIX);
  Dry := 1 - Wet;
  Spread := 0.25 * Param(CH_WIDTH);
  Voices := Max(1, Min(3, Round(Param(CH_VOICES))));
  Fb := Param(CH_FEEDBACK);
end;

procedure TChorus.DoProcess(L, R: PDoubleArray; N: Integer; const Ctx: TFxContext);
var
  s, v: Integer;
  YL, YR, Off: Double;
begin
  for s := 0 to N - 1 do
  begin
    Phase := Phase + Inc;
    if Phase >= 1 then Phase := Phase - 1;
    Line[0].Write(L[s] + Fb * LastL);
    Line[1].Write(R[s] + Fb * LastR);
    YL := 0;
    YR := 0;
    for v := 0 to Voices - 1 do
    begin
      Off := v / Voices;
      YL := YL + Line[0].Read(DelayS + DepthS * SineAt(Phase + Off));
      YR := YR + Line[1].Read(DelayS + DepthS * SineAt(Phase + Off + Spread));
    end;
    YL := YL / Voices;
    YR := YR / Voices;
    LastL := YL;
    LastR := YR;
    L[s] := L[s] * Dry + YL * Wet;
    R[s] := R[s] * Dry + YR * Wet;
  end;
end;

// ---- compressor --------------------------------------------------------------------

type
  TCompressor = class(TAudioEffect)
  private
    Env: Double;              // gain reduction, dB, smoothed
    Held: Double;             // the key's level: peaks, held and falling over ~30 ms
    HoldCoef: Double;
    AttackCoef, ReleaseCoef, Threshold, Ratio, Knee, Makeup, Wet, Dry: Double;
    function Reduction(LevelDb: Double): Double; inline;
  protected
    procedure Changed; override;
    procedure DoProcess(L, R: PDoubleArray; N: Integer; const Ctx: TFxContext); override;
  public
    constructor Create(AKind: TEffectKind; ASampleRate: Integer); override;
    function KeyBus: Integer; override;
    function TailSamples(const Ctx: TFxContext): Int64; override;
  end;

constructor TCompressor.Create(AKind: TEffectKind; ASampleRate: Integer);
begin
  inherited;
  Changed;
end;

procedure TCompressor.Changed;
begin
  AttackCoef := 1 - Exp(-1 / (Param(CP_ATTACK) * FSR));
  HoldCoef := Exp(-1 / (0.03 * FSR));
  ReleaseCoef := 1 - Exp(-1 / (Param(CP_RELEASE) * FSR));
  Threshold := Param(CP_THRESHOLD);
  Ratio := Param(CP_RATIO);
  Knee := Param(CP_KNEE);
  Makeup := Param(CP_MAKEUP);
  Wet := Param(CP_MIX);
  Dry := 1 - Wet;
end;

function TCompressor.KeyBus: Integer;
begin
  Result := Round(Param(CP_KEY));
end;

// The static curve: how many dB to take off a signal at LevelDb (soft knee).
function TCompressor.Reduction(LevelDb: Double): Double;
var
  Over: Double;
begin
  Over := LevelDb - Threshold;
  if (Knee > 0) and (Abs(Over) <= Knee / 2) then
    Result := (1 - 1 / Ratio) * Sqr(Over + Knee / 2) / (2 * Knee)
  else if Over > 0 then
    Result := (1 - 1 / Ratio) * Over
  else
    Result := 0;
end;

procedure TCompressor.DoProcess(L, R: PDoubleArray; N: Integer; const Ctx: TFxContext);
var
  s: Integer;
  Level, Target, G, KL, KR: Double;
begin
  for s := 0 to N - 1 do
  begin
    if Ctx.KeyL <> nil then
    begin
      KL := Ctx.KeyL[s];
      KR := Ctx.KeyR[s];
    end
    else
    begin
      KL := L[s];
      KR := R[s];
    end;
    // Follow peaks, so a steady tone reads as its peak level, not as the
    // waveform swinging through zero.
    Level := Max(Abs(KL), Abs(KR));
    Held := Held * HoldCoef;
    if Level > Held then Held := Level;
    Level := Held;
    if Level > 1e-6 then Target := Reduction(8.685889638065036 * Ln(Level)) else Target := 0;
    if Target > Env then Env := Env + (Target - Env) * AttackCoef
    else Env := Env + (Target - Env) * ReleaseCoef;
    G := Exp((Makeup - Env) * 0.11512925464970229);
    L[s] := L[s] * (Dry + Wet * G);
    R[s] := R[s] * (Dry + Wet * G);
  end;
  Meter := Env;
end;

function TCompressor.TailSamples(const Ctx: TFxContext): Int64;
begin
  Result := Round(Param(CP_RELEASE) * 5 * FSR);
end;

// ---- equaliser ---------------------------------------------------------------------

type
  TEq = class(TAudioEffect)
  private
    Bands: array[0..4] of TBiquad;
  protected
    procedure Changed; override;
    procedure DoProcess(L, R: PDoubleArray; N: Integer; const Ctx: TFxContext); override;
  public
    constructor Create(AKind: TEffectKind; ASampleRate: Integer); override;
  end;

constructor TEq.Create(AKind: TEffectKind; ASampleRate: Integer);
begin
  inherited;
  Changed;
end;

procedure TEq.Changed;
begin
  // Coefficients change; the filter state carries on (no clicks).
  Bands[0].LowShelf(Param(EQ_LOWFREQ), Param(EQ_LOWGAIN), FSR);
  Bands[1].Peak(Param(EQ_MIDFREQ), Param(EQ_MIDGAIN), Param(EQ_MIDQ), FSR);
  Bands[2].HighShelf(Param(EQ_HIGHFREQ), Param(EQ_HIGHGAIN), FSR);
  if Param(EQ_LOWCUT) > 10.5 then Bands[3].Highpass(Param(EQ_LOWCUT), FSR) else Bands[3].Bypass;
  if Param(EQ_HIGHCUT) < 21000 then Bands[4].Lowpass(Param(EQ_HIGHCUT), FSR) else Bands[4].Bypass;
end;

procedure TEq.DoProcess(L, R: PDoubleArray; N: Integer; const Ctx: TFxContext);
var
  b: Integer;
begin
  for b := 0 to High(Bands) do Bands[b].Run(L, R, N);
end;

// ---- filter ------------------------------------------------------------------------

type
  TFxFilter = class(TAudioEffect)
  private
    FL, FR: TSvf;
    Mode: Integer;
    Dry: TDoubleArray;
    DryR: TDoubleArray;
  protected
    procedure Changed; override;
    procedure DoProcess(L, R: PDoubleArray; N: Integer; const Ctx: TFxContext); override;
  public
    constructor Create(AKind: TEffectKind; ASampleRate: Integer); override;
  end;

constructor TFxFilter.Create(AKind: TEffectKind; ASampleRate: Integer);
begin
  inherited;
  Mode := -1;
  Changed;
  FL.SetCutoff(Param(FL_CUTOFF), FSR, 0);
  FR.SetCutoff(Param(FL_CUTOFF), FSR, 0);
end;

procedure TFxFilter.Changed;
var
  M: Integer;
begin
  M := Max(0, Min(3, Round(Param(FL_TYPE))));
  if M <> Mode then
  begin
    Mode := M;
    FL.Init(TFilterMode(M + 1));
    FR.Init(TFilterMode(M + 1));
  end;
  FL.SetResonance(Param(FL_RESONANCE));
  FR.SetResonance(Param(FL_RESONANCE));
end;

procedure TFxFilter.DoProcess(L, R: PDoubleArray; N: Integer; const Ctx: TFxContext);
var
  s: Integer;
  W: Double;
begin
  W := Param(FL_MIX);
  if W < 1 then
    for s := 0 to N - 1 do
    begin
      Dry[s] := L[s];
      DryR[s] := R[s];
    end;
  // The cutoff glides per sample across the block.
  FL.SetCutoff(Param(FL_CUTOFF), FSR, N);
  FR.SetCutoff(Param(FL_CUTOFF), FSR, N);
  FL.Process(@L[0], N);
  FR.Process(@R[0], N);
  if W < 1 then
    for s := 0 to N - 1 do
    begin
      L[s] := Dry[s] * (1 - W) + L[s] * W;
      R[s] := DryR[s] * (1 - W) + R[s] * W;
    end;
end;

// ---- drive -------------------------------------------------------------------------

// Overdrive and distortion: a lowcut, gain, a static clipping curve, a DC
// blocker, a tone lowpass and an optional speaker cabinet. The curve is
// applied with first-order antiderivative anti-aliasing (ADAA): each output
// is the curve's mean over the line between two inputs, which takes out most
// of the aliasing hard clipping would fold back, at no oversampling cost.
// Curves:
//   soft  tanh;
//   hard  a clip at +-1;
//   tube  tanh above zero, a softer, wider curve below (even harmonics).
// The output is scaled so a signal peaking near 0.3 keeps roughly its level
// however much drive there is.
const
  TUBE_NEG = 1.6;

type
  TDrive = class(TAudioEffect)
  private
    PreCut, Tone, CabLow1, CabLow2, CabPeak, CabDip, CabHigh: TBiquad;
    Dc: array[0..1] of TOnePole;
    XPrev, FPrev: array[0..1] of Double;
    Gain, OutGain, Bias, SBias: Double;
    Curve: Integer;
    Cab: Boolean;
    Dry, DryR: TDoubleArray;
    function Shape(U: Double): Double; inline;
    function Anti(U: Double): Double; inline;
    function Clip(X: Double; Ch: Integer): Double; inline;
  protected
    procedure Changed; override;
    procedure DoProcess(L, R: PDoubleArray; N: Integer; const Ctx: TFxContext); override;
  public
    constructor Create(AKind: TEffectKind; ASampleRate: Integer); override;
  end;

// ln(cosh(x)), without overflow.
function LogCosh(X: Double): Double; inline;
begin
  X := Abs(X);
  Result := X + Ln(1 + Exp(-2 * X)) - Ln(2);
end;

function FastTanh(X: Double): Double; inline;
var
  E: Double;
begin
  if X > 20 then Exit(1);
  if X < -20 then Exit(-1);
  E := Exp(2 * X);
  Result := (E - 1) / (E + 1);
end;

constructor TDrive.Create(AKind: TEffectKind; ASampleRate: Integer);
var
  c: Integer;
begin
  inherited;
  for c := 0 to 1 do Dc[c].SetLowpass(8, FSR);
  CabLow1.Lowpass(4800, FSR);
  CabLow2.Lowpass(5600, FSR);
  CabPeak.Peak(1900, 3, 1.1, FSR);
  CabDip.Peak(420, -3, 0.9, FSR);
  CabHigh.Highpass(85, FSR);
  Curve := -1;
  Changed;
end;

procedure TDrive.Changed;
var
  c: Integer;
begin
  Gain := DbToGain(Param(DR_DRIVE));
  // Unity for small signals at low drive, falling to 0.3 / tanh(0.3 G).
  OutGain := 0.3 / FastTanh(0.3 * Gain) * DbToGain(Param(DR_LEVEL));
  Curve := Max(0, Min(2, Round(Param(DR_TYPE))));
  Bias := Param(DR_BIAS);
  if Curve = 2 then Bias := Bias + 0.15;
  SBias := Shape(Bias);
  Cab := Param(DR_CABINET) >= 0.5;
  PreCut.Highpass(Param(DR_LOWCUT), FSR);
  Tone.Lowpass(Param(DR_TONE), FSR);
  // The anti-aliasing memory, recomputed for the (maybe new) curve and bias.
  for c := 0 to 1 do
    FPrev[c] := Anti(XPrev[c] + Bias) - SBias * XPrev[c];
end;

function TDrive.Shape(U: Double): Double;
begin
  case Curve of
    1: if U > 1 then Result := 1 else if U < -1 then Result := -1 else Result := U;
    2: if U >= 0 then Result := FastTanh(U) else Result := TUBE_NEG * FastTanh(U / TUBE_NEG);
  else
    Result := FastTanh(U);
  end;
end;

// The antiderivative of Shape.
function TDrive.Anti(U: Double): Double;
begin
  case Curve of
    1: if Abs(U) <= 1 then Result := U * U / 2 else Result := Abs(U) - 0.5;
    2: if U >= 0 then Result := LogCosh(U) else Result := TUBE_NEG * TUBE_NEG * LogCosh(U / TUBE_NEG);
  else
    Result := LogCosh(U);
  end;
end;

// f(x) = Shape(x + Bias) - Shape(Bias), so silence stays silence; its
// antiderivative is Anti(x + Bias) - Shape(Bias) * x.
function TDrive.Clip(X: Double; Ch: Integer): Double;
var
  F, D: Double;
begin
  F := Anti(X + Bias) - SBias * X;
  D := X - XPrev[Ch];
  if Abs(D) > 1e-6 then
    Result := (F - FPrev[Ch]) / D
  else
    Result := Shape((X + XPrev[Ch]) / 2 + Bias) - SBias;
  XPrev[Ch] := X;
  FPrev[Ch] := F;
end;

procedure TDrive.DoProcess(L, R: PDoubleArray; N: Integer; const Ctx: TFxContext);
var
  s: Integer;
  W: Double;
begin
  W := Param(DR_MIX);
  if W < 1 then
    for s := 0 to N - 1 do
    begin
      Dry[s] := L[s];
      DryR[s] := R[s];
    end;
  PreCut.Run(L, R, N);
  for s := 0 to N - 1 do
  begin
    L[s] := Dc[0].Highpass(Clip(L[s] * Gain, 0));
    R[s] := Dc[1].Highpass(Clip(R[s] * Gain, 1));
  end;
  Tone.Run(L, R, N);
  if Cab then
  begin
    CabHigh.Run(L, R, N);
    CabDip.Run(L, R, N);
    CabPeak.Run(L, R, N);
    CabLow1.Run(L, R, N);
    CabLow2.Run(L, R, N);
  end;
  for s := 0 to N - 1 do
  begin
    L[s] := L[s] * OutGain;
    R[s] := R[s] * OutGain;
  end;
  if W < 1 then
    for s := 0 to N - 1 do
    begin
      L[s] := Dry[s] * (1 - W) + L[s] * W;
      R[s] := DryR[s] * (1 - W) + R[s] * W;
    end;
end;

function CreateEffect(Kind: TEffectKind; SampleRate: Integer): TAudioEffect;
begin
  case Kind of
    fxDrive: Result := TDrive.Create(Kind, SampleRate);
    fxReverb: Result := TReverb.Create(Kind, SampleRate);
    fxDelay: Result := TDelay.Create(Kind, SampleRate);
    fxChorus: Result := TChorus.Create(Kind, SampleRate);
    fxCompressor: Result := TCompressor.Create(Kind, SampleRate);
    fxEq: Result := TEq.Create(Kind, SampleRate);
  else
    Result := TFxFilter.Create(Kind, SampleRate);
  end;
end;

end.
