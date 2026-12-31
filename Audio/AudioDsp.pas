unit AudioDsp;

// Signal-processing building blocks for the Suto audio engine (AudioEngine.pas).
// Nothing here knows about the VM, the device or the clock: every routine is a
// pure function of its inputs and its own state, so it can be tested on its
// own (tools\AudioCoreTest.dpr) and run on any thread.
//
//   TOscillator  band-limited sine, triangle, saw, square, pulse and noise,
//                read from mip-mapped wavetables (see "Wavetables" below):
//                no audible aliasing at any pitch, smooth through glides.
//                Waveforms have no DC offset and peak at about +-1 (sharp
//                edges ring by up to ~18%, as band-limited edges do).
//   TEnvelope    ADSR with exponential decay and release (the curve analogue
//                synths have) and a gently curved attack. Every segment is
//                continuous, so the envelope can be retriggered or released
//                at any moment without a click, and it ends at exactly 0 in
//                a finite, predictable time.
//   TLimiter     look-ahead brick-wall peak limiter for the master bus. The
//                gain reaches its target before the peak arrives, so the
//                output never exceeds the ceiling; below the ceiling it is
//                bit-transparent (gain exactly 1).
//   TRamp        linear per-sample parameter ramp (glides, fades, pans).
//   TSvf         zero-delay-feedback state-variable filter (Simper/Cytomic):
//                lowpass, highpass, bandpass, notch; 12 dB/octave, resonance
//                from flat (Butterworth) to near self-oscillation, stable
//                however fast the cutoff moves.
//   TLfo         low-frequency oscillator: sine, triangle, saw, square, random
//                (sample and hold), with a delay and a fade-in.
//
// Units: time in seconds, levels as linear gain unless a name ends in Db,
// pitch in MIDI note numbers (60 = C4, 69 = A4 = 440 Hz; fractions allowed).

interface

{$Q-}{$R-}

type
  TWaveform = (wfSine, wfTriangle, wfSaw, wfSquare, wfPulse, wfNoise);

  TWavetable = record
    Data: TArray<Single>;
    Size, Mask: Integer;
  end;
  PWavetable = ^TWavetable;

  TOscillator = record
  private
    FPhase: Double;      // [0, 1)
    FInc: Double;        // cycles per sample, clamped to [0, 0.49]
    FWidth: Double;      // pulse width, (0, 1)
    FPulseScale: Double; // 1 / peak of the centred pulse
    FNoise: UInt32;      // xorshift32 state, never 0
    FWave: TWaveform;
    FTableA, FTableB: PWavetable;  // the two mip levels being blended
    FBlend: Single;             // weight of FTableB
    function Lookup(Ph: Double): Double; inline;
  public
    procedure Init(Wave: TWaveform; Width: Double; Seed: UInt32);
    procedure SetFrequency(Hz, SampleRate: Double);
    procedure SetPhase(P: Double);
    function Next: Double;
    // Fills Dest[0 .. N-1]: the same samples N calls to Next would give.
    procedure Render(Dest: PDouble; N: Integer);
    property Wave: TWaveform read FWave;
    property Phase: Double read FPhase;
  end;

  TEnvStage = (esIdle, esAttack, esDecay, esSustain, esRelease);

  TEnvelope = record
  private
    FStage: TEnvStage;
    FLevel: Double;
    FAttackCoef, FAttackBase: Double;
    FDecayCoef, FDecayBase: Double;
    FReleaseCoef, FReleaseBase: Double;
    FSustain: Double;
  public
    // Prepares a new note, idle at level 0. Times in seconds (attack and
    // release are raised to the click-free minimums below), sustain as a level
    // in [0, 1].
    procedure Setup(Attack, Decay, Sustain, Release, SampleRate: Double);
    procedure NoteOn;      // starts the attack from the current level
    procedure NoteOff;     // starts the release from the current level
    function Next: Double;
    // Fills Dest[0 .. N-1] like N calls to Next. Returns how many samples it
    // rendered before the envelope went idle (N if it did not); the rest are 0.
    function Render(Dest: PDouble; N: Integer): Integer;
    property Stage: TEnvStage read FStage;
    property Level: Double read FLevel;
  end;

  TRamp = record
    Value: Double;
    Step: Double;
    Left: Integer;
    Target: Double;          // where it ends: reached exactly
    procedure SetNow(V: Double);
    procedure RampTo(Target: Double; Samples: Integer);
    function Next: Double; inline;
    // Moves the ramp on by N samples (no further than its end).
    procedure Advance(N: Integer);
    function Moving: Boolean; inline;
  end;

  TFilterMode = (fmOff, fmLowpass, fmHighpass, fmBandpass, fmNotch);

  TSvf = record
  private
    FIc1, FIc2: Double;     // integrator states
    FG, FGStep: Double;     // tan(pi fc / fs), ramped per sample
    FK: Double;             // damping: sqrt(2) flat .. ~0 at full resonance
    FMode: TFilterMode;
  public
    procedure Init(Mode: TFilterMode);
    // Resonance 0 (flat) .. 1 (just short of self-oscillation).
    procedure SetResonance(Resonance: Double);
    // Moves the cutoff to Hz over the next Samples samples (0: at once).
    procedure SetCutoff(Hz, SampleRate: Double; Samples: Integer);
    procedure Process(Buf: PDouble; N: Integer);
    property Mode: TFilterMode read FMode;
  end;

  TLfoWave = (lwSine, lwTriangle, lwSaw, lwSquare, lwRandom);

  TLfo = record
  private
    FPhase, FInc: Double;
    FWave: TLfoWave;
    FHold: Double;          // random: the value held this cycle
    FSeed: UInt32;
    FDelay, FFade, FAge: Integer;   // samples
  public
    procedure Init(Wave: TLfoWave; RateHz, DelaySec, FadeSec, SampleRate: Double; Seed: UInt32);
    // Moves N samples on; returns the value (-1 .. 1, scaled by the fade-in)
    // at the new position.
    function Advance(N: Integer): Double;
  end;

  TLimiter = record
  private
    FLookahead: Integer;        // L: window length in samples
    FCeiling: Double;
    FReleaseCoef: Double;
    FEnabled: Boolean;
    FDelayL, FDelayR: array of Double;   // L-1 sample delay line (ring)
    FDelayPos: Integer;
    // Sliding-window minimum of the required gain (monotonic deque in a ring).
    FDequeVal: array of Double;
    FDequeIdx: array of Int64;
    FDequeHead, FDequeCount: Integer;
    // Box filter over the release-smoothed minimum.
    FBox: array of Double;
    FBoxPos: Integer;
    FBoxSum: Double;
    FBelow: Integer;             // box entries below 1
    FSmoothed: Double;
    FIndex: Int64;
    FMinGain: Double;            // lowest gain applied since ResetMinGain
    procedure PushRequired(G: Double);
  public
    procedure Init(SampleRate, LookaheadSec, ReleaseSec, CeilingDb: Double);
    procedure SetCeilingDb(Db: Double);
    procedure SetEnabled(On: Boolean);
    // Processes one stereo frame in place. Output is delayed by Latency frames.
    procedure Process(var L, R: Double);
    function Latency: Integer;
    procedure ResetMinGain;
    property MinGain: Double read FMinGain;
    property Ceiling: Double read FCeiling;
  end;

const
  MIN_ATTACK_SEC  = 0.001;   // 1 ms: shortest attack that does not click
  MIN_RELEASE_SEC = 0.004;   // 4 ms
  KILL_FADE_SEC   = 0.005;   // fade used to stop or steal a voice
  SILENCE         = 1.0e-9;

function DbToGain(Db: Double): Double;
function GainToDb(G: Double): Double;
function MidiToHz(Note: Double): Double;
function HzToMidi(Hz: Double): Double;
// Constant-power pan: Pan in [-1, 1]; centre gives cos(pi/4) on each side.
procedure PanGains(Pan: Double; out GL, GR: Double);
function IsFiniteNum(X: Double): Boolean;
function Clamp(X, Lo, Hi: Double): Double;

// Builds the wavetables. Called by TAudioEngine.Create; safe to call again.
procedure EnsureWavetables;
// sin(2 pi Phase) from the sine table (Phase any real number). For FM
// operators, where it is called millions of times a second.
function SineAt(Phase: Double): Double;

implementation

uses
  System.Math;

function IsFiniteNum(X: Double): Boolean;
begin
  Result := not (IsNan(X) or IsInfinite(X));
end;

function Clamp(X, Lo, Hi: Double): Double;
begin
  // Written so that NaN gives Lo.
  if X >= Lo then
  begin
    if X <= Hi then Result := X else Result := Hi;
  end
  else
    Result := Lo;
end;

function DbToGain(Db: Double): Double;
begin
  if not (Db > -200) then Exit(0);   // also NaN
  if Db > 200 then Db := 200;
  Result := Exp(Db * (Ln(10) / 20));
end;

function GainToDb(G: Double): Double;
begin
  if G <= 1.0e-10 then Exit(-200);
  Result := 20 * Log10(G);
end;

function MidiToHz(Note: Double): Double;
begin
  Result := 440.0 * Exp((Note - 69.0) * (Ln(2) / 12));
end;

function HzToMidi(Hz: Double): Double;
begin
  if Hz <= 0 then Exit(-200);
  Result := 69.0 + 12.0 * Log2(Hz / 440.0);
end;

procedure PanGains(Pan: Double; out GL, GR: Double);
var
  A: Double;
begin
  A := (Clamp(Pan, -1, 1) + 1) * (Pi / 4);
  GL := Cos(A);
  GR := Sin(A);
end;

{ Wavetables }

// Each band-limited waveform is stored as WT_LEVELS single-cycle tables.
// Level j holds the waveform's first H(j) = 1024 / 2^(j/2) harmonics (1024,
// 724, 512, ... 1): half an octave apart. A note blends the two richest levels
// whose top harmonic, at that pitch, folds back no lower than 20 kHz: every
// alias lands where nobody hears it, high notes keep their brightness up to
// about 17-20 kHz, and the blend weight moves smoothly with pitch so glides
// never switch tables audibly. Tables hold at least 16 samples per top
// harmonic (4096 minimum) and are read with 4-point Hermite interpolation,
// which keeps the interpolation error more than 100 dB down.
//
// Square and pulse are the difference of two phase-shifted saws, so they need
// no tables of their own and the pulse width can be anything.

const
  WT_LEVELS = 21;
  WT_MAX_HARMONICS = 1024;
  WT_MIN_SIZE = 4096;
  INAUDIBLE_HZ = 20000.0;

type
  TWtKind = (wtTriangle, wtSaw);

var
  // Each table is Size + 3 samples: data[0] is the last sample of the cycle,
  // data[1 .. Size] the cycle, data[Size + 1], data[Size + 2] its first two.
  GTables: array[TWtKind, 0..WT_LEVELS - 1] of TWavetable;
  GSine: TWavetable;
  GTablesReady: Boolean = False;

function LevelHarmonics(Level: Integer): Integer;
begin
  Result := Trunc(WT_MAX_HARMONICS / Power(2, Level / 2) + 1e-9);
  if Result < 1 then Result := 1;
end;

function TableSizeFor(Harmonics: Integer): Integer;
begin
  Result := WT_MIN_SIZE;
  while Result < 16 * Harmonics do Result := Result * 2;
end;

procedure BuildTable(var T: TWavetable; Kind: Integer; Harmonics: Integer);
var
  SinT, Acc: array of Double;
  N, Mask, k, i, Idx: Integer;
  A: Double;
begin
  N := TableSizeFor(Harmonics);
  Mask := N - 1;
  SetLength(SinT, N);
  for i := 0 to N - 1 do SinT[i] := Sin(2 * Pi * i / N);
  SetLength(Acc, N);
  for i := 0 to N - 1 do Acc[i] := 0;
  case Kind of
    0: // sine
      for i := 0 to N - 1 do Acc[i] := SinT[i];
    1: // triangle: 1 - 4|t - 1/2| = -(8/pi^2) * sum over odd k of cos(2 pi k t) / k^2
      begin
        k := 1;
        while k <= Harmonics do
        begin
          A := -8 / (Pi * Pi * k * k);
          Idx := N div 4;   // cos = sin a quarter cycle on
          for i := 0 to N - 1 do
          begin
            Acc[i] := Acc[i] + A * SinT[Idx];
            Idx := (Idx + k) and Mask;
          end;
          Inc(k, 2);
        end;
      end;
  else // saw: 2t - 1 = -(2/pi) * sum sin(2 pi k t) / k
    for k := 1 to Harmonics do
    begin
      A := -2 / (Pi * k);
      Idx := 0;
      for i := 0 to N - 1 do
      begin
        Acc[i] := Acc[i] + A * SinT[Idx];
        Idx := (Idx + k) and Mask;
      end;
    end;
  end;
  T.Size := N;
  T.Mask := Mask;
  SetLength(T.Data, N + 3);
  T.Data[0] := Acc[N - 1];
  for i := 0 to N - 1 do T.Data[i + 1] := Acc[i];
  T.Data[N + 1] := Acc[0];
  T.Data[N + 2] := Acc[1];
end;

procedure EnsureWavetables;
var
  Level: Integer;
begin
  if GTablesReady then Exit;
  BuildTable(GSine, 0, 1);
  for Level := 0 to WT_LEVELS - 1 do
  begin
    BuildTable(GTables[wtTriangle, Level], 1, LevelHarmonics(Level));
    BuildTable(GTables[wtSaw, Level], 2, LevelHarmonics(Level));
  end;
  GTablesReady := True;
end;

// 4-point, 3rd-order Hermite (Catmull-Rom) interpolation.
function TableRead(const T: TWavetable; Phase: Double): Double; inline;
var
  X, F, Ym1, Y0, Y1, Y2, C1, C2, C3: Double;
  i: Integer;
  P: PSingle;
begin
  X := Phase * T.Size;
  i := Trunc(X);
  F := X - i;
  P := @T.Data[i and T.Mask];
  Ym1 := P^; Inc(P);
  Y0 := P^;  Inc(P);
  Y1 := P^;  Inc(P);
  Y2 := P^;
  C1 := 0.5 * (Y1 - Ym1);
  C2 := Ym1 - 2.5 * Y0 + 2 * Y1 - 0.5 * Y2;
  C3 := 0.5 * (Y2 - Ym1) + 1.5 * (Y0 - Y1);
  Result := ((C3 * F + C2) * F + C1) * F + Y0;
end;

{ TOscillator }

procedure TOscillator.Init(Wave: TWaveform; Width: Double; Seed: UInt32);
begin
  EnsureWavetables;
  FWave := Wave;
  FPhase := 0;
  FInc := 0;
  FWidth := Clamp(Width, 0.01, 0.99);
  // Pulse = saw(t) - saw(t - (1 - w)) is 2 - 2w for a fraction w of the cycle
  // and -2w for the rest: no DC. Scale its larger side to 1.
  FPulseScale := 1 / (1 + Abs(2 * FWidth - 1));
  if Seed = 0 then Seed := $9E3779B9;
  FNoise := Seed;
  FBlend := 0;
  case Wave of
    wfTriangle: FTableA := @GTables[wtTriangle, 0];
    wfSaw, wfSquare, wfPulse: FTableA := @GTables[wtSaw, 0];
  else
    FTableA := @GSine;
  end;
  FTableB := FTableA;
end;

procedure TOscillator.SetPhase(P: Double);
begin
  P := P - Floor(P);
  if (P < 0) or (P >= 1) then P := 0;
  FPhase := P;
end;

function SineAt(Phase: Double): Double;
begin
  Phase := Phase - Floor(Phase);
  if Phase >= 1 then Phase := 0;
  Result := TableRead(GSine, Phase);
end;

procedure TOscillator.SetFrequency(Hz, SampleRate: Double);
var
  Limit, Allowed, P: Double;
  J: Integer;
  Kind: TWtKind;
begin
  if (not IsFiniteNum(Hz)) or (Hz < 0) then Hz := 0;
  FInc := Hz / SampleRate;
  if FInc > 0.49 then FInc := 0.49;
  case FWave of
    wfTriangle: Kind := wtTriangle;
    wfSaw, wfSquare, wfPulse: Kind := wtSaw;
  else
    Exit;   // sine has one table; noise has none
  end;
  // Highest harmonic number allowed: k * f < SampleRate - 20 kHz, so the
  // aliases fold back above 20 kHz (strictly below Nyquist at low rates).
  Limit := Max(0.5, 1 - INAUDIBLE_HZ / SampleRate);
  if FInc * WT_MAX_HARMONICS <= Limit then
  begin
    FTableA := @GTables[Kind, 0];
    FTableB := FTableA;
    FBlend := 0;
    Exit;
  end;
  Allowed := Limit / FInc;
  P := 2 * Log2(WT_MAX_HARMONICS / Allowed);   // >= 0 here
  J := Trunc(P);
  // Levels J+1 and J+2 both fit under Allowed; blend by the fraction.
  FBlend := P - J;
  if J + 1 >= WT_LEVELS - 1 then
  begin
    FTableA := @GTables[Kind, WT_LEVELS - 1];
    FTableB := FTableA;
    FBlend := 0;
  end
  else
  begin
    FTableA := @GTables[Kind, J + 1];
    FTableB := @GTables[Kind, J + 2];
  end;
end;
function TOscillator.Lookup(Ph: Double): Double;
var
  X, F, W, Ym1, Y0, Y1, Y2: Double;
  i: Integer;
  PA, PB: PSingle;
begin
  if (FBlend = 0) or (FTableA^.Size <> FTableB^.Size) then
  begin
    Result := TableRead(FTableA^, Ph);
    if FBlend > 0 then
      Result := Result + (TableRead(FTableB^, Ph) - Result) * FBlend;
    Exit;
  end;
  // Same size: blend the four points, then interpolate once (Hermite is
  // linear in the points).
  X := Ph * FTableA^.Size;
  i := Trunc(X);
  F := X - i;
  i := i and FTableA^.Mask;
  PA := @FTableA^.Data[i];
  PB := @FTableB^.Data[i];
  W := FBlend;
  Ym1 := PA^ + (PB^ - PA^) * W; Inc(PA); Inc(PB);
  Y0  := PA^ + (PB^ - PA^) * W; Inc(PA); Inc(PB);
  Y1  := PA^ + (PB^ - PA^) * W; Inc(PA); Inc(PB);
  Y2  := PA^ + (PB^ - PA^) * W;
  Result := (((0.5 * (Y2 - Ym1) + 1.5 * (Y0 - Y1)) * F
            + (Ym1 - 2.5 * Y0 + 2 * Y1 - 0.5 * Y2)) * F
            + 0.5 * (Y1 - Ym1)) * F + Y0;
end;
function TOscillator.Next: Double;
var
  T, T2: Double;
begin
  T := FPhase;
  case FWave of
    wfSine, wfTriangle, wfSaw:
      Result := Lookup(T);
    wfSquare, wfPulse:
      begin
        T2 := T + FWidth;     // = T - (1 - width), wrapped
        if T2 >= 1 then T2 := T2 - 1;
        Result := (Lookup(T) - Lookup(T2)) * FPulseScale;
      end;
  else // wfNoise
    begin
      FNoise := FNoise xor (FNoise shl 13);
      FNoise := FNoise xor (FNoise shr 17);
      FNoise := FNoise xor (FNoise shl 5);
      Result := (FNoise / 2147483648.0) - 1;
    end;
  end;
  T := T + FInc;
  if T >= 1 then T := T - 1;
  FPhase := T;
end;

procedure TOscillator.Render(Dest: PDouble; N: Integer);
var
  T, T2, Inc_, W, Scale: Double;
  i: Integer;
  S: UInt32;
begin
  T := FPhase;
  Inc_ := FInc;
  case FWave of
    wfSine, wfTriangle, wfSaw:
      for i := 0 to N - 1 do
      begin
        Dest^ := Lookup(T);
        Inc(Dest);
        T := T + Inc_;
        if T >= 1 then T := T - 1;
      end;
    wfSquare, wfPulse:
      begin
        W := FWidth;
        Scale := FPulseScale;
        for i := 0 to N - 1 do
        begin
          T2 := T + W;
          if T2 >= 1 then T2 := T2 - 1;
          Dest^ := (Lookup(T) - Lookup(T2)) * Scale;
          Inc(Dest);
          T := T + Inc_;
          if T >= 1 then T := T - 1;
        end;
      end;
  else
    begin
      S := FNoise;
      for i := 0 to N - 1 do
      begin
        S := S xor (S shl 13);
        S := S xor (S shr 17);
        S := S xor (S shl 5);
        Dest^ := (S / 2147483648.0) - 1;
        Inc(Dest);
      end;
      FNoise := S;
    end;
  end;
  FPhase := T;
end;

{ TEnvelope }

const
  ATTACK_RATIO = 0.3;      // attack aims past 1 by this much: a gentle curve
  DECAY_RATIO  = 0.0001;   // decay/release aim this far past the target

function EnvCoef(Samples, Ratio: Double): Double;
begin
  if Samples <= 0 then Exit(0);
  Result := Exp(-Ln((1 + Ratio) / Ratio) / Samples);
end;

procedure TEnvelope.Setup(Attack, Decay, Sustain, Release, SampleRate: Double);
begin
  // A new note: idle at 0 (NoteOn alone, without Setup, retriggers from the
  // current level instead).
  FStage := esIdle;
  FLevel := 0;
  if (not IsFiniteNum(Attack)) or (Attack < MIN_ATTACK_SEC) then Attack := MIN_ATTACK_SEC;
  if (not IsFiniteNum(Decay)) or (Decay < 0) then Decay := 0;
  if (not IsFiniteNum(Release)) or (Release < MIN_RELEASE_SEC) then Release := MIN_RELEASE_SEC;
  if not IsFiniteNum(Sustain) then Sustain := 1;
  FSustain := Clamp(Sustain, 0, 1);
  FAttackCoef := EnvCoef(Attack * SampleRate, ATTACK_RATIO);
  FAttackBase := (1 + ATTACK_RATIO) * (1 - FAttackCoef);
  FDecayCoef := EnvCoef(Decay * SampleRate, DECAY_RATIO);
  FDecayBase := (FSustain - DECAY_RATIO) * (1 - FDecayCoef);
  FReleaseCoef := EnvCoef(Release * SampleRate, DECAY_RATIO);
  FReleaseBase := -DECAY_RATIO * (1 - FReleaseCoef);
end;

procedure TEnvelope.NoteOn;
begin
  FStage := esAttack;
end;

procedure TEnvelope.NoteOff;
begin
  if FStage <> esIdle then FStage := esRelease;
end;

function TEnvelope.Next: Double;
begin
  case FStage of
    esAttack:
      begin
        FLevel := FAttackBase + FLevel * FAttackCoef;
        if FLevel >= 1 then
        begin
          FLevel := 1;
          FStage := esDecay;
        end;
      end;
    esDecay:
      begin
        FLevel := FDecayBase + FLevel * FDecayCoef;
        if FLevel <= FSustain then
        begin
          FLevel := FSustain;
          if FSustain <= 0 then FStage := esIdle else FStage := esSustain;
        end;
      end;
    esRelease:
      begin
        FLevel := FReleaseBase + FLevel * FReleaseCoef;
        if FLevel <= 0 then
        begin
          FLevel := 0;
          FStage := esIdle;
        end;
      end;
  end;
  Result := FLevel;
end;

function TEnvelope.Render(Dest: PDouble; N: Integer): Integer;
var
  i: Integer;
  L: Double;
begin
  i := 0;
  L := FLevel;
  while i < N do
  begin
    case FStage of
      esAttack:
        while i < N do
        begin
          L := FAttackBase + L * FAttackCoef;
          if L >= 1 then
          begin
            L := 1;
            FStage := esDecay;
            Dest^ := L; Inc(Dest); Inc(i);
            Break;
          end;
          Dest^ := L; Inc(Dest); Inc(i);
        end;
      esDecay:
        while i < N do
        begin
          L := FDecayBase + L * FDecayCoef;
          if L <= FSustain then
          begin
            L := FSustain;
            if FSustain <= 0 then FStage := esIdle else FStage := esSustain;
            Dest^ := L; Inc(Dest); Inc(i);
            Break;
          end;
          Dest^ := L; Inc(Dest); Inc(i);
        end;
      esSustain:
        while i < N do
        begin
          Dest^ := L; Inc(Dest); Inc(i);
        end;
      esRelease:
        while i < N do
        begin
          L := FReleaseBase + L * FReleaseCoef;
          if L <= 0 then
          begin
            L := 0;
            FStage := esIdle;
            Dest^ := L; Inc(Dest); Inc(i);
            Break;
          end;
          Dest^ := L; Inc(Dest); Inc(i);
        end;
    else // idle
      begin
        FLevel := 0;
        Result := i;
        while i < N do
        begin
          Dest^ := 0; Inc(Dest); Inc(i);
        end;
        Exit;
      end;
    end;
  end;
  FLevel := L;
  Result := N;
end;

{ TRamp }

procedure TRamp.SetNow(V: Double);
begin
  Value := V;
  Target := V;
  Step := 0;
  Left := 0;
end;

procedure TRamp.RampTo(Target: Double; Samples: Integer);
begin
  if Samples <= 0 then
    SetNow(Target)
  else
  begin
    Step := (Target - Value) / Samples;
    Left := Samples;
    Self.Target := Target;
  end;
end;

function TRamp.Next: Double;
begin
  if Left > 0 then
  begin
    Dec(Left);
    if Left = 0 then Value := Target else Value := Value + Step;
  end;
  Result := Value;
end;

procedure TRamp.Advance(N: Integer);
begin
  if Left <= 0 then Exit;
  if N >= Left then
  begin
    Value := Target;
    Left := 0;
  end
  else
  begin
    Value := Value + Step * N;
    Dec(Left, N);
  end;
end;

function TRamp.Moving: Boolean;
begin
  Result := Left > 0;
end;

{ TSvf }

procedure TSvf.Init(Mode: TFilterMode);
begin
  FMode := Mode;
  FIc1 := 0;
  FIc2 := 0;
  FG := 0;
  FGStep := 0;
  FK := Sqrt(2);
end;

procedure TSvf.SetResonance(Resonance: Double);
begin
  FK := Sqrt(2) * (1 - 0.985 * Clamp(Resonance, 0, 1));
end;

procedure TSvf.SetCutoff(Hz, SampleRate: Double; Samples: Integer);
var
  G: Double;
begin
  if not IsFiniteNum(Hz) then Hz := 1000;
  Hz := Clamp(Hz, 10, 0.45 * SampleRate);
  G := Tan(Pi * Hz / SampleRate);
  if (Samples <= 0) or (FG = 0) then
  begin
    FG := G;
    FGStep := 0;
  end
  else
    FGStep := (G - FG) / Samples;
end;

procedure TSvf.Process(Buf: PDouble; N: Integer);
var
  i: Integer;
  G, K, A1, A2, A3, V0, V1, V2, V3, Ic1, Ic2: Double;
begin
  if FMode = fmOff then Exit;
  G := FG;
  K := FK;
  Ic1 := FIc1;
  Ic2 := FIc2;
  for i := 0 to N - 1 do
  begin
    G := G + FGStep;
    A1 := 1 / (1 + G * (G + K));
    A2 := G * A1;
    A3 := G * A2;
    V0 := Buf^;
    V3 := V0 - Ic2;
    V1 := A1 * Ic1 + A2 * V3;
    V2 := Ic2 + A2 * Ic1 + A3 * V3;
    Ic1 := 2 * V1 - Ic1;
    Ic2 := 2 * V2 - Ic2;
    case FMode of
      fmLowpass:  Buf^ := V2;
      fmHighpass: Buf^ := V0 - K * V1 - V2;
      fmBandpass: Buf^ := V1;
    else          Buf^ := V0 - K * V1;   // notch = low + high
    end;
    Inc(Buf);
  end;
  // Silence decays to denormals: snap it to zero.
  if Abs(Ic1) < 1e-20 then Ic1 := 0;
  if Abs(Ic2) < 1e-20 then Ic2 := 0;
  FG := G;
  FGStep := 0;
  FIc1 := Ic1;
  FIc2 := Ic2;
end;

{ TLfo }

procedure TLfo.Init(Wave: TLfoWave; RateHz, DelaySec, FadeSec, SampleRate: Double; Seed: UInt32);
begin
  FWave := Wave;
  FPhase := 0;
  FInc := Clamp(RateHz, 0, 200) / SampleRate;
  FDelay := Round(Clamp(DelaySec, 0, 60) * SampleRate);
  FFade := Round(Clamp(FadeSec, 0, 60) * SampleRate);
  FAge := 0;
  if Seed = 0 then Seed := $2545F491;
  FSeed := Seed;
  FHold := 0;
end;

function TLfo.Advance(N: Integer): Double;
var
  Wrapped: Boolean;
  Fade: Double;
begin
  Inc(FAge, N);
  FPhase := FPhase + FInc * N;
  Wrapped := FPhase >= 1;
  if Wrapped then FPhase := FPhase - Floor(FPhase);
  case FWave of
    lwSine:     Result := SineAt(FPhase);
    lwTriangle: Result := 1 - 4 * Abs(FPhase - 0.5);
    lwSaw:      Result := 2 * FPhase - 1;
    lwSquare:   if FPhase < 0.5 then Result := 1 else Result := -1;
  else
    begin
      if Wrapped or (FAge = N) then
      begin
        FSeed := FSeed xor (FSeed shl 13);
        FSeed := FSeed xor (FSeed shr 17);
        FSeed := FSeed xor (FSeed shl 5);
        FHold := FSeed / 2147483648.0 - 1;
      end;
      Result := FHold;
    end;
  end;
  if FAge <= FDelay then
    Result := 0
  else if (FFade > 0) and (FAge - FDelay < FFade) then
  begin
    Fade := (FAge - FDelay) / FFade;
    Result := Result * Fade;
  end;
end;

{ TLimiter }

// How it works. For each input frame the gain needed to bring its peak down to
// the ceiling is g = min(1, ceiling/peak). With a window of L samples:
//   m[n] = min(g[n-L+1 .. n])         sliding minimum (instant attack)
//   r[n] = m[n] if m[n] < r[n-1], else r[n-1] eased towards m[n] (release)
//   b[n] = mean(r[n-L+1 .. n])          box filter (smooth attack)
// and frame n-(L-1) is output with gain b[n]. Every r inside the box is a
// minimum over a window that contains that frame, so b[n] <= its g: the peak
// can never pass the ceiling, and a frame with no peak near it gets exactly 1.

procedure TLimiter.Init(SampleRate, LookaheadSec, ReleaseSec, CeilingDb: Double);
var
  i: Integer;
begin
  FLookahead := Max(2, Round(LookaheadSec * SampleRate));
  FReleaseCoef := 1 - Exp(-1 / (Max(0.001, ReleaseSec) * SampleRate));
  SetLength(FDelayL, FLookahead - 1);
  SetLength(FDelayR, FLookahead - 1);
  for i := 0 to FLookahead - 2 do
  begin
    FDelayL[i] := 0;
    FDelayR[i] := 0;
  end;
  FDelayPos := 0;
  SetLength(FDequeVal, FLookahead);
  SetLength(FDequeIdx, FLookahead);
  FDequeHead := 0;
  FDequeCount := 0;
  SetLength(FBox, FLookahead);
  for i := 0 to FLookahead - 1 do FBox[i] := 1;
  FBoxPos := 0;
  FBoxSum := FLookahead;
  FBelow := 0;
  FSmoothed := 1;
  FIndex := 0;
  FMinGain := 1;
  FEnabled := True;
  SetCeilingDb(CeilingDb);
end;

procedure TLimiter.SetCeilingDb(Db: Double);
begin
  FCeiling := DbToGain(Clamp(Db, -60, 0));
end;

procedure TLimiter.SetEnabled(On: Boolean);
begin
  FEnabled := On;
end;

function TLimiter.Latency: Integer;
begin
  Result := FLookahead - 1;
end;

procedure TLimiter.ResetMinGain;
begin
  FMinGain := 1;
end;

procedure TLimiter.PushRequired(G: Double);
var
  Tail: Integer;
begin
  // Drop entries that left the window, then entries no smaller than G.
  while (FDequeCount > 0) and (FDequeIdx[FDequeHead] <= FIndex - FLookahead) do
  begin
    FDequeHead := (FDequeHead + 1) mod FLookahead;
    Dec(FDequeCount);
  end;
  while FDequeCount > 0 do
  begin
    Tail := (FDequeHead + FDequeCount - 1) mod FLookahead;
    if FDequeVal[Tail] >= G then Dec(FDequeCount) else Break;
  end;
  Tail := (FDequeHead + FDequeCount) mod FLookahead;
  FDequeVal[Tail] := G;
  FDequeIdx[Tail] := FIndex;
  Inc(FDequeCount);
end;

procedure TLimiter.Process(var L, R: Double);
var
  Peak, G, M, B, OutL, OutR: Double;
begin
  Peak := Abs(L);
  if Abs(R) > Peak then Peak := Abs(R);
  if FEnabled and (Peak > FCeiling) then G := FCeiling / Peak else G := 1;
  PushRequired(G);
  M := FDequeVal[FDequeHead];

  if M < FSmoothed then
    FSmoothed := M
  else
  begin
    FSmoothed := FSmoothed + (M - FSmoothed) * FReleaseCoef;
    if 1 - FSmoothed < SILENCE then FSmoothed := 1;
    if FSmoothed > M then FSmoothed := M;
  end;

  if FBox[FBoxPos] < 1 then Dec(FBelow);
  if FSmoothed < 1 then Inc(FBelow);
  FBoxSum := FBoxSum - FBox[FBoxPos] + FSmoothed;
  FBox[FBoxPos] := FSmoothed;
  FBoxPos := (FBoxPos + 1) mod FLookahead;
  // Re-sum once per window so rounding cannot accumulate.
  if FBoxPos = 0 then
  begin
    FBoxSum := 0;
    for G in FBox do FBoxSum := FBoxSum + G;
  end;
  // Exactly 1 when nothing in the window is limited: transparent.
  if FBelow = 0 then B := 1 else B := Min(1.0, FBoxSum / FLookahead);

  OutL := FDelayL[FDelayPos];
  OutR := FDelayR[FDelayPos];
  FDelayL[FDelayPos] := L;
  FDelayR[FDelayPos] := R;
  FDelayPos := (FDelayPos + 1) mod (FLookahead - 1);

  if B < 1 then
  begin
    OutL := OutL * B;
    OutR := OutR * B;
    if B < FMinGain then FMinGain := B;
  end;
  // Guard against the last ulp of rounding in the mean.
  if FEnabled then
  begin
    if OutL > FCeiling then OutL := FCeiling else if OutL < -FCeiling then OutL := -FCeiling;
    if OutR > FCeiling then OutR := FCeiling else if OutR < -FCeiling then OutR := -FCeiling;
  end;
  L := OutL;
  R := OutR;
  Inc(FIndex);
end;

end.
