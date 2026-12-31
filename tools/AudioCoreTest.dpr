program AudioCoreTest;

// Numerical tests for the audio engine core (Audio\*.pas): no device, no VM.
// Checks what the ear would: aliasing, levels, envelope shape and timing,
// sample-accurate scheduling, limiter ceiling and transparency, clicks on
// stop and steal, glides, determinism and render speed.
//
// Build and run (from the repo root):
//   powershell -File tools\audio-test.ps1
//
// Exit code 0 when every check passes.

{$APPTYPE CONSOLE}

uses
  System.SysUtils, System.Math, System.Diagnostics,
  AudioDsp in '..\Audio\AudioDsp.pas',
  AudioMusic in '..\Audio\AudioMusic.pas',
  AudioEffects in '..\Audio\AudioEffects.pas',
  AudioEngine in '..\Audio\AudioEngine.pas',
  AudioCapture in '..\Audio\AudioCapture.pas',
  AudioWasapi in '..\Audio\AudioWasapi.pas',
  System.Classes;

const
  SR = 48000;

var
  Failures: Integer = 0;
  Checks: Integer = 0;

procedure Check(Ok: Boolean; const What: string);
begin
  Inc(Checks);
  if Ok then
    Writeln('  ok    ', What)
  else
  begin
    Inc(Failures);
    Writeln('  FAIL  ', What);
  end;
end;

// ---- helpers --------------------------------------------------------------

type
  TSignal = TArray<Double>;

// In-place radix-2 FFT (N a power of two).
procedure Fft(var Re, Im: TSignal);
var
  N, i, j, k, Len, Half: Integer;
  T, Wr, Wi, Ur, Ui, Xr, Xi, Ang: Double;
begin
  N := Length(Re);
  j := 0;
  for i := 0 to N - 2 do
  begin
    if i < j then
    begin
      T := Re[i]; Re[i] := Re[j]; Re[j] := T;
      T := Im[i]; Im[i] := Im[j]; Im[j] := T;
    end;
    k := N shr 1;
    while (k > 0) and (j and k <> 0) do begin j := j xor k; k := k shr 1; end;
    j := j or k;
  end;
  Len := 2;
  while Len <= N do
  begin
    Half := Len shr 1;
    Ang := -2 * Pi / Len;
    for k := 0 to Half - 1 do
    begin
      Wr := Cos(Ang * k); Wi := Sin(Ang * k);
      i := k;
      while i < N do
      begin
        j := i + Half;
        Xr := Re[j] * Wr - Im[j] * Wi;
        Xi := Re[j] * Wi + Im[j] * Wr;
        Ur := Re[i]; Ui := Im[i];
        Re[i] := Ur + Xr; Im[i] := Ui + Xi;
        Re[j] := Ur - Xr; Im[j] := Ui - Xi;
        Inc(i, Len);
      end;
    end;
    Len := Len shl 1;
  end;
end;

const
  FFT_N = 65536;

// Power in the harmonics of bin M against power on every other bin below
// 20 kHz, in dB. The signal is exactly periodic in the window (F0 = M bins),
// so anything off the harmonics is aliasing.
function AudibleSnrDb(X: TSignal; M: Integer): Double;
var
  Im: TSignal;
  b: Integer;
  P, Harm, Alias: Double;
begin
  SetLength(Im, FFT_N);
  Fft(X, Im);
  Harm := 0; Alias := 0;
  for b := 1 to FFT_N div 2 - 1 do
  begin
    if b * SR / FFT_N > 20000 then Break;
    P := X[b] * X[b] + Im[b] * Im[b];
    if b mod M = 0 then Harm := Harm + P else Alias := Alias + P;
  end;
  Result := 10 * Log10(Harm / Max(1e-300, Alias));
end;
function Naive(Wave: TWaveform; T: Double): Double;
begin
  case Wave of
    wfSaw: Result := 2 * T - 1;
    wfSquare: if T < 0.5 then Result := 1 else Result := -1;
    wfTriangle: Result := 1 - 4 * Abs(T - 0.5);
  else
    Result := 0;
  end;
end;

function OscSignal(Wave: TWaveform; M: Integer; UseNaive: Boolean): TSignal;
var
  Osc: TOscillator;
  i: Integer;
begin
  SetLength(Result, FFT_N);
  Osc.Init(Wave, 0.25, 1);
  Osc.SetFrequency(M * SR / FFT_N, SR);
  for i := 0 to FFT_N - 1 do
    if UseNaive then
      Result[i] := Naive(Wave, Frac(i * M / FFT_N))
    else
      Result[i] := Osc.Next;
end;
function NewEngine: TAudioEngine;
begin
  Result := TAudioEngine.Create(SR);
end;

function Instrument(Wave: TWaveform; GainDb: Double): TInstrument;
begin
  Result := DefaultInstrument;
  Result.Wave := Wave;
  Result.GainDb := GainDb;
end;

function NoteEv(Kind: TEventKind; AtSample: Int64; Voice: Int64; Instr: Integer;
  Pitch: Double; Vel: Double = 1): TAudioEvent;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.Kind := Kind;
  Result.Time := AtSample;
  Result.Voice := Voice;
  Result.Instrument := Instr;
  Result.Pitch := Pitch;
  Result.Velocity := Vel;
end;

// Renders Seconds of audio into a capture, dropping the limiter's latency so
// that capture frame n is engine sample n.
function RenderCapture(E: TAudioEngine; Seconds: Double): TAudioCapture;
var
  Buf: array[0..2 * 1024 - 1] of Single;
  Want, N: Int64;
  Skip: Integer;
begin
  Result := TAudioCapture.Create(SR, 600);
  Skip := E.Latency;
  Want := Round(Seconds * SR) + Skip;
  while Want > 0 do
  begin
    N := Min(Want, 1024);
    E.Render(@Buf[0], N);
    if Skip >= N then
      Dec(Skip, N)
    else
    begin
      Result.Append(@Buf[Skip * 2], N - Skip);
      Skip := 0;
    end;
    Dec(Want, N);
  end;
end;

function FirstNonZero(C: TAudioCapture): Int64;
var
  i: Int64;
begin
  for i := 0 to C.Frames - 1 do
    if (C.Sample(i, 0) <> 0) or (C.Sample(i, 1) <> 0) then Exit(i);
  Result := -1;
end;

function ZeroCrossings(C: TAudioCapture; FromFrame, ToFrame: Int64): Integer;
var
  i: Int64;
begin
  Result := 0;
  for i := FromFrame + 1 to ToFrame - 1 do
    if (C.Sample(i - 1, 0) < 0) <> (C.Sample(i, 0) < 0) then Inc(Result);
end;

// ---- tests ----------------------------------------------------------------

procedure TestAliasing;
const
  Names: array[TWaveform] of string = ('sine', 'triangle', 'saw', 'square', 'pulse', 'noise');
  Pitches: array[0..3] of Integer = (110, 440, 1760, 5000);
var
  W: TWaveform;
  Good, Bad: Double;
  Hz, M: Integer;
begin
  Writeln('Oscillators: signal to audible aliasing (below 20 kHz)');
  for Hz in Pitches do
  begin
    M := Round(Hz * FFT_N / SR);
    for W in [wfSaw, wfSquare, wfTriangle, wfPulse] do
    begin
      Good := AudibleSnrDb(OscSignal(W, M, False), M);
      if W = wfPulse then
        Check(Good > 90, Format('%s at %d Hz: %.0f dB', [Names[W], Hz, Good]))
      else
      begin
        Bad := AudibleSnrDb(OscSignal(W, M, True), M);
        Check(Good > 90, Format('%s at %d Hz: %.0f dB (naive %.0f dB)', [Names[W], Hz, Good, Bad]));
      end;
    end;
  end;
end;
procedure TestLevels;
const
  Names: array[TWaveform] of string = ('sine', 'triangle', 'saw', 'square', 'pulse', 'noise');
var
  W: TWaveform;
  X: TSignal;
  Osc: TOscillator;
  i: Integer;
  Peak, Sum: Double;
begin
  Writeln('Oscillators: peak about 1 (band-limited edges ring), no DC (220 Hz)');
  for W := Low(TWaveform) to High(TWaveform) do
  begin
    Osc.Init(W, 0.25, 7);
    Osc.SetFrequency(220, SR);
    SetLength(X, SR);
    Peak := 0; Sum := 0;
    for i := 0 to SR - 1 do
    begin
      X[i] := Osc.Next;
      Peak := Max(Peak, Abs(X[i]));
      Sum := Sum + X[i];
    end;
    Check((Peak > 0.9) and (Peak < 1.25) and (Abs(Sum / SR) < 0.01),
      Format('%s: peak %.3f, dc %.4f', [Names[W], Peak, Sum / SR]));
  end;
end;

procedure TestEnvelope;
var
  Env: TEnvelope;
  i, AttackEnd, ReleaseEnd: Integer;
  Prev, L, MaxStep: Double;
begin
  Writeln('Envelope');
  Env.Setup(0.010, 0.050, 0.5, 0.100, SR);
  Env.NoteOn;
  AttackEnd := -1;
  Prev := 0; MaxStep := 0;
  for i := 1 to SR do
  begin
    L := Env.Next;
    MaxStep := Max(MaxStep, Abs(L - Prev));
    Prev := L;
    if (AttackEnd < 0) and (Env.Stage <> esAttack) then AttackEnd := i;
  end;
  Check(Abs(AttackEnd - 480) <= 2, Format('10 ms attack peaks at sample %d (480)', [AttackEnd]));
  Check(Abs(Env.Level - 0.5) < 1e-9, Format('settles at sustain: %.6f', [Env.Level]));
  Env.NoteOff;
  ReleaseEnd := -1;
  for i := 1 to SR do
  begin
    L := Env.Next;
    MaxStep := Max(MaxStep, Abs(L - Prev));
    Prev := L;
    if Env.Stage = esIdle then begin ReleaseEnd := i; Break; end;
  end;
  // From 0.5 the exponential release reaches zero a little sooner than from 1.
  Check((ReleaseEnd > 4000) and (ReleaseEnd <= 4800),
    Format('100 ms release ends at sample %d and reaches exactly %g', [ReleaseEnd, Env.Level]));
  Check(MaxStep < 0.01, Format('no step bigger than %.4f', [MaxStep]));

  Env.Setup(0.010, 0.050, 0.8, 0.100, SR);
  Env.NoteOn;
  for i := 1 to 100 do Env.Next;
  L := Env.Level;
  Env.NoteOff;
  Check(Abs(Env.Next - L) < 0.01, 'release mid-attack starts from the current level');
end;

procedure TestTiming;
var
  E: TAudioEngine;
  C: TAudioCapture;
  On1: TArray<Int64>;
begin
  Writeln('Scheduler');
  E := NewEngine;
  // Noise: its first sample is non-zero (a band-limited saw starts at 0).
  E.DefineInstrument(1, Instrument(wfNoise, -12));
  E.Schedule(NoteEv(ekNoteOn, 12345, 1, 1, 60));
  E.Schedule(NoteEv(ekNoteOff, 12345 + 4800, 1, 1, 0));
  E.Schedule(NoteEv(ekNoteOn, 40000, 2, 1, 67));
  E.Schedule(NoteEv(ekNoteOff, 40001, 2, 1, 0));
  C := RenderCapture(E, 2);
  Check(FirstNonZero(C) = 12345, Format('note scheduled at sample 12345 starts at %d', [FirstNonZero(C)]));
  On1 := C.Onsets(-100, 2000);
  Check((Length(On1) = 2) and (On1[1] >= 40000) and (On1[1] <= 40002),
    Format('second note found at %d', [IfThen(Length(On1) > 1, On1[High(On1)], -1)]));
  Check(E.Stats.ActiveVoices = 0, 'both notes ended and freed their voices');
  Check(Abs(C.Analyze(SR + 1000, -1).Peak) = 0, 'silence after the release');
  E.Schedule(NoteEv(ekNoteOn, 10, 3, 1, 60));
  Check(E.Stats.LateEvents = 1, 'an event in the past counts as late');
  E.Free; C.Free;
end;

procedure TestLimiter;
var
  E, E2: TAudioEngine;
  C, C2: TAudioCapture;
  i: Integer;
  A: TAudioAnalysis;
  Same: Boolean;
  F: Int64;
begin
  Writeln('Master limiter');
  E := NewEngine;
  E.DefineInstrument(1, Instrument(wfSaw, 0));
  for i := 0 to 31 do
    E.Schedule(NoteEv(ekNoteOn, 100 + i * 37, i + 1, 1, 40 + i));
  C := RenderCapture(E, 1);
  A := C.Analyze(0, -1);
  Check(A.Peak <= DbToGain(-1) + 1e-6, Format('32 loud saws peak at %.4f (ceiling %.4f)', [A.Peak, DbToGain(-1)]));
  Check(E.Stats.LimiterMinGain < 0.2, Format('gain reduction reached %.1f dB', [GainToDb(E.Stats.LimiterMinGain)]));
  E.Free; C.Free;

  E := NewEngine;
  E2 := NewEngine;
  E2.SetLimiterEnabled(False);
  E.DefineInstrument(1, Instrument(wfSquare, -20));
  E2.DefineInstrument(1, Instrument(wfSquare, -20));
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 60));
  E2.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 60));
  C := RenderCapture(E, 0.5);
  C2 := RenderCapture(E2, 0.5);
  Same := True;
  for F := 0 to C.Frames - 1 do
    if C.Sample(F, 0) <> C2.Sample(F, 0) then begin Same := False; Break; end;
  Check(Same, 'below the ceiling the limiter is bit-transparent');
  E.Free; E2.Free; C.Free; C2.Free;
end;

procedure TestNoClicks;
var
  Ins: TInstrument;
  E: TAudioEngine;
  C: TAudioCapture;
  i: Integer;
  Ev: TAudioEvent;
  A: TAudioAnalysis;
begin
  Writeln('Clicks');
  E := NewEngine;
  E.SetPolyphony(4);
  E.DefineInstrument(1, Instrument(wfSine, -6));
  for i := 0 to 7 do
    E.Schedule(NoteEv(ekNoteOn, 1000 + i * 4801, i + 1, 1, 57 + i * 2));
  Ev := NoteEv(ekStop, 2 * SR + 77, 8, 1, 0);
  E.Schedule(Ev);
  Ev := NoteEv(ekStopAll, 3 * SR, 0, 0, 0);
  E.Schedule(Ev);
  C := RenderCapture(E, 4);
  A := C.Analyze(0, -1);
  // Four of these sines together move at most ~0.06 per sample; a hard cut
  // of one voice would jump by up to 0.35.
  Check(A.MaxStep < 0.08, Format('stealing and stopping: largest step %.4f', [A.MaxStep]));
  Check(E.Stats.VoicesStolen = 4, Format('4 voices stolen (%d)', [E.Stats.VoicesStolen]));
  Check(C.Analyze(3 * SR + 300, -1).Peak = 0, 'stop-all fades to silence within 5 ms');
  E.Free; C.Free;

  // A voice slot freed mid-note (here by a stop) starts its next note's attack
  // from 0, not from where the old note was.
  E := NewEngine;
  Ins := Instrument(wfSine, -6);
  Ins.Attack := 0.05;
  Ins.Sustain := 1;
  E.DefineInstrument(1, Ins);
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 69));
  E.Schedule(NoteEv(ekStop, SR div 10, 1, 1, 0));
  E.Schedule(NoteEv(ekNoteOn, SR div 5, 2, 1, 69));
  C := RenderCapture(E, 0.5);
  Check(C.Analyze(SR div 5, SR div 5 + SR div 200).Peak < 0.25 * C.Analyze(SR div 20, SR div 10).Peak,
    'a reused voice starts its attack from silence');
  E.Free; C.Free;
end;

procedure TestGlide;
var
  E: TAudioEngine;
  C: TAudioCapture;
  Ev: TAudioEvent;
  Z1, Z2: Integer;
begin
  Writeln('Parameter ramps');
  E := NewEngine;
  E.DefineInstrument(1, Instrument(wfSine, -6));
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 57));     // 220 Hz
  Ev := NoteEv(ekSet, SR, 1, 0, 0);
  Ev.Param := vpPitch;
  Ev.Value := 69;                                  // 440 Hz
  Ev.RampSec := 1;
  E.Schedule(Ev);
  C := RenderCapture(E, 3);
  Z1 := ZeroCrossings(C, SR div 2, SR div 2 + SR div 10);
  Z2 := ZeroCrossings(C, 2 * SR + SR div 2, 2 * SR + SR div 2 + SR div 10);
  Check(Abs(Z1 - 44) <= 1, Format('220 Hz before the glide (%d crossings in 0.1 s)', [Z1]));
  Check(Abs(Z2 - 88) <= 1, Format('440 Hz after it (%d crossings)', [Z2]));
  Check(C.Analyze(0, -1).MaxStep < 0.04, 'glide is smooth');
  E.Free; C.Free;
end;

procedure TestDeterminism;
var
  C1, C2: TAudioCapture;
  i: Integer;
  F: Int64;
  Same: Boolean;

  function Run: TAudioCapture;
  var
    E: TAudioEngine;
    j: Integer;
  begin
    E := NewEngine;
    E.DefineInstrument(1, Instrument(wfNoise, -12));
    E.DefineInstrument(2, Instrument(wfPulse, -12));
    for j := 0 to 19 do
      E.Schedule(NoteEv(ekNoteOn, j * 2400, j + 1, 1 + (j mod 2), 50 + j, 0.7));
    Result := RenderCapture(E, 1.5);
    E.Free;
  end;

begin
  Writeln('Determinism');
  C1 := Run;
  C2 := Run;
  Same := C1.Frames = C2.Frames;
  for F := 0 to C1.Frames - 1 do
    for i := 0 to 1 do
      if C1.Sample(F, i) <> C2.Sample(F, i) then Same := False;
  Check(Same, 'two renders of the same events are identical');
  C1.Free; C2.Free;
end;

procedure TestBadInput;
var
  E: TAudioEngine;
  C: TAudioCapture;
  Ins: TInstrument;
  Ev: TAudioEvent;
begin
  Writeln('Bad input');
  E := NewEngine;
  Ins := Instrument(wfSaw, NaN);
  Ins.Attack := NaN; Ins.Release := -5; Ins.Pan := Infinity; Ins.Width := NaN;
  E.DefineInstrument(1, Ins);
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, NaN, NaN));
  E.Schedule(NoteEv(ekNoteOn, 0, 2, 1, 1e300, 1));
  E.Schedule(NoteEv(ekNoteOn, 0, 3, 99, 60, 1));    // undefined instrument
  Ev := NoteEv(ekSet, 100, 2, 0, 0);
  Ev.Param := vpPitch; Ev.Value := -1e300; Ev.RampSec := NaN;
  E.Schedule(Ev);
  C := RenderCapture(E, 0.5);
  Check(E.Stats.BadSamples = 0, Format('no NaN reached the bus (%d)', [E.Stats.BadSamples]));
  Check(C.Analyze(0, -1).Peak <= 1, 'output stays in range');
  E.Free; C.Free;
end;

// ---- instruments (M3) -----------------------------------------------------

// RMS in dB of a held note of Ins at Hz, measured after it settles.
function ToneDb(const Ins: TInstrument; Hz: Double): Double;
var
  E: TAudioEngine;
  C: TAudioCapture;
begin
  E := NewEngine;
  E.DefineInstrument(1, Ins);
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, HzToMidi(Hz)));
  C := RenderCapture(E, 0.5);
  Result := GainToDb(C.Analyze(SR div 5, SR * 9 div 20).Rms);
  E.Free; C.Free;
end;

function Held(Wave: TWaveform; GainDb: Double): TInstrument;
begin
  Result := Instrument(Wave, GainDb);
  Result.Sustain := 1;
end;

function Filtered(Mode: TFilterMode; Cutoff, Res: Double): TInstrument;
begin
  Result := Instrument(wfSine, -30);
  Result.Sustain := 1;
  Result.Filter := Mode;
  Result.Cutoff := Cutoff;
  Result.Resonance := Res;
end;

procedure TestFilter;
var
  Dry, Lo, Hi: Double;
  E: TAudioEngine;
  C: TAudioCapture;
  Ins: TInstrument;
  Ev: TAudioEvent;
  Early, Late: Double;
begin
  Writeln('Filter');
  Dry := ToneDb(Held(wfSine, -30), 250);
  Lo := ToneDb(Filtered(fmLowpass, 1000, 0), 250);
  Hi := ToneDb(Filtered(fmLowpass, 1000, 0), 4000);
  Check(Abs(Lo - Dry) < 1, Format('lowpass 1 kHz passes 250 Hz (%.2f dB)', [Lo - Dry]));
  Check(Hi - Dry < -20, Format('lowpass 1 kHz cuts 4 kHz by %.1f dB', [Dry - Hi]));
  Lo := ToneDb(Filtered(fmHighpass, 1000, 0), 250);
  Hi := ToneDb(Filtered(fmHighpass, 1000, 0), 4000);
  Check(Abs(Hi - Dry) < 1, Format('highpass 1 kHz passes 4 kHz (%.2f dB)', [Hi - Dry]));
  Check(Lo - Dry < -20, Format('highpass 1 kHz cuts 250 Hz by %.1f dB', [Dry - Lo]));
  Hi := ToneDb(Filtered(fmBandpass, 1000, 0.5), 1000);
  Lo := ToneDb(Filtered(fmBandpass, 1000, 0.5), 8000);
  Check(Hi - Lo > 15, Format('bandpass: %.1f dB between centre and 3 octaves up', [Hi - Lo]));
  Lo := ToneDb(Filtered(fmNotch, 1000, 0), 1000);
  Check(Lo - Dry < -30, Format('notch removes its centre (%.1f dB)', [Lo - Dry]));
  Hi := ToneDb(Filtered(fmLowpass, 1000, 0.9), 1000);
  Check(Hi - Dry > 10, Format('resonance 0.9 peaks %.1f dB at the cutoff', [Hi - Dry]));

  // Full resonance, cutoff thrown across the range in a few ms: stays sane.
  E := NewEngine;
  Ins := Instrument(wfSaw, -6);
  Ins.Sustain := 1; Ins.Filter := fmLowpass; Ins.Cutoff := 200; Ins.Resonance := 1;
  E.DefineInstrument(1, Ins);
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 36));
  Ev := NoteEv(ekSet, SR div 10, 1, 0, 0);
  Ev.Param := vpCutoff; Ev.Value := 15000; Ev.RampSec := 0.005;
  E.Schedule(Ev);
  Ev.Time := SR div 4; Ev.Value := 20; Ev.RampSec := 0.002;
  E.Schedule(Ev);
  C := RenderCapture(E, 0.6);
  Check((E.Stats.BadSamples = 0) and (C.Analyze(0, -1).Peak <= 1),
    Format('fast sweeps at full resonance stay finite and in range (peak %.3f)', [C.Analyze(0, -1).Peak]));
  E.Free; C.Free;

  // The filter envelope opens the filter, then it closes.
  E := NewEngine;
  Ins := Instrument(wfSaw, -12);
  Ins.Sustain := 1; Ins.Filter := fmLowpass; Ins.Cutoff := 100;
  Ins.FilterEnvOct := 6; Ins.FilterEnv := DefaultEnv(0.001, 0.2, 0, 0.1);
  E.DefineInstrument(1, Ins);
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 48));
  C := RenderCapture(E, 1);
  Early := GainToDb(C.Analyze(SR div 100, SR div 25).Rms);
  Late := GainToDb(C.Analyze(SR * 7 div 10, SR * 9 div 10).Rms);
  Check(Early - Late > 6, Format('filter envelope: %.1f dB brighter at the start', [Early - Late]));
  E.Free; C.Free;
end;

procedure TestLfo;
var
  E: TAudioEngine;
  C: TAudioCapture;
  Ins: TInstrument;
  i, Z, ZMin, ZMax: Integer;
  Db, DMin, DMax: Double;
begin
  Writeln('LFOs');
  E := NewEngine;
  Ins := Instrument(wfSine, -12);
  Ins.Sustain := 1;
  Ins.Lfo[0].Rate := 4; Ins.Lfo[0].GainDb := 6;
  E.DefineInstrument(1, Ins);
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 69));
  C := RenderCapture(E, 1.5);
  DMin := 0; DMax := -200;
  for i := 0 to 99 do
  begin
    Db := GainToDb(C.Analyze(SR div 2 + i * 480, SR div 2 + i * 480 + 480).Rms);
    if (i = 0) or (Db < DMin) then DMin := Db;
    if Db > DMax then DMax := Db;
  end;
  Check((DMax - DMin > 4.5) and (DMax - DMin < 6.5), Format('6 dB tremolo swings %.1f dB', [DMax - DMin]));
  E.Free; C.Free;

  E := NewEngine;
  Ins := Instrument(wfSine, -12);
  Ins.Sustain := 1;
  Ins.Lfo[1].Rate := 2; Ins.Lfo[1].PitchCents := 100;
  E.DefineInstrument(1, Ins);
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 69));
  C := RenderCapture(E, 1.6);
  ZMin := MaxInt; ZMax := 0;
  for i := 0 to 19 do
  begin
    Z := ZeroCrossings(C, SR div 2 + i * 2400, SR div 2 + i * 2400 + 2400);
    ZMin := Min(ZMin, Z); ZMax := Max(ZMax, Z);
  end;
  Check((ZMin <= 42) and (ZMax >= 46), Format('one-semitone vibrato: %d to %d crossings in 50 ms (44 without)', [ZMin, ZMax]));
  E.Free; C.Free;
end;

procedure TestVoiceModes;
var
  E: TAudioEngine;
  C: TAudioCapture;
  Ins: TInstrument;
  Z1, Z2, Z3: Integer;
  Mono, Legato: Double;

  function Retrigger(Mode: TVoiceMode): Double;
  var
    E: TAudioEngine;
    C: TAudioCapture;
  begin
    E := NewEngine;
    Ins := Instrument(wfSine, -12);
    Ins.Mode := Mode; Ins.Sustain := 0.05; Ins.Decay := 0.05;
    E.DefineInstrument(1, Ins);
    E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 60));
    E.Schedule(NoteEv(ekNoteOn, SR div 2, 2, 1, 64));
    C := RenderCapture(E, 0.8);
    Result := GainToDb(C.Analyze(SR div 2 + 240, SR div 2 + 480).Rms);
    E.Free; C.Free;
  end;

begin
  Writeln('Mono, legato and polyphony');
  E := NewEngine;
  Ins := Instrument(wfSine, -12);
  Ins.Mode := vmMono; Ins.Sustain := 1;
  E.DefineInstrument(1, Ins);
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 60));
  E.Schedule(NoteEv(ekNoteOn, SR div 2, 2, 1, 72));
  E.Schedule(NoteEv(ekNoteOff, SR, 2, 0, 0));
  C := RenderCapture(E, 1.5);
  Z1 := ZeroCrossings(C, SR div 5, SR * 3 div 10);
  Z2 := ZeroCrossings(C, SR * 7 div 10, SR * 8 div 10);
  Z3 := ZeroCrossings(C, SR * 12 div 10, SR * 13 div 10);
  Check((Abs(Z1 - 52) <= 1) and (Abs(Z2 - 105) <= 1) and (Abs(Z3 - 52) <= 1),
    Format('mono: C4, C5, then back to the held C4 (%d, %d, %d crossings)', [Z1, Z2, Z3]));
  Check(E.Stats.PeakVoices = 1, Format('mono plays one voice (peak %d)', [E.Stats.PeakVoices]));
  Check(C.Analyze(0, -1).MaxStep < 0.05, 'mono note changes are smooth');
  E.Free; C.Free;

  Mono := Retrigger(vmMono);
  Legato := Retrigger(vmLegato);
  Check(Mono - Legato > 20, Format('mono retriggers, legato does not (%.1f dB apart: %.1f, %.1f)', [Mono - Legato, Mono, Legato]));

  E := NewEngine;
  Ins := Instrument(wfSine, -12);
  Ins.Mode := vmLegato; Ins.Glide := 0.1; Ins.Sustain := 1;
  E.DefineInstrument(1, Ins);
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 57));
  E.Schedule(NoteEv(ekNoteOn, SR div 2, 2, 1, 69));
  C := RenderCapture(E, 1);
  Z1 := ZeroCrossings(C, SR div 2 + SR div 40, SR div 2 + SR * 3 div 40);
  Z2 := ZeroCrossings(C, SR * 8 div 10, SR * 9 div 10);
  Check((Z1 > 24) and (Z1 < 42) and (Abs(Z2 - 88) <= 1),
    Format('glide passes between the notes (%d crossings in 50 ms mid-glide: 22 to 44; %d in 100 ms after)', [Z1, Z2]));
  E.Free; C.Free;

  E := NewEngine;
  Ins := Instrument(wfSine, -12);
  Ins.Polyphony := 2; Ins.Sustain := 1;
  E.DefineInstrument(1, Ins);
  E.DefineInstrument(2, Instrument(wfSine, -12));
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 60));
  E.Schedule(NoteEv(ekNoteOn, 100, 2, 1, 64));
  E.Schedule(NoteEv(ekNoteOn, 200, 3, 1, 67));
  E.Schedule(NoteEv(ekNoteOn, 300, 4, 1, 72));
  E.Schedule(NoteEv(ekNoteOn, 400, 5, 2, 48));
  C := RenderCapture(E, 0.3);
  Check((E.Stats.VoicesStolen = 2) and (E.Stats.ActiveVoices = 3),
    Format('polyphony 2: 2 stolen, other instruments untouched (%d stolen, %d playing)',
      [E.Stats.VoicesStolen, E.Stats.ActiveVoices]));
  E.Free; C.Free;
end;

// Power at the fundamental bin M against everything else below 20 kHz, dB.
function PurityDb(C: TAudioCapture; From: Int64; M: Integer): Double;
var
  Re, Im: TSignal;
  i: Integer;
  P, Fund, Rest: Double;
begin
  SetLength(Re, FFT_N); SetLength(Im, FFT_N);
  for i := 0 to FFT_N - 1 do Re[i] := C.Sample(From + i, 0);
  Fft(Re, Im);
  Fund := 0; Rest := 0;
  for i := 1 to FFT_N div 2 - 1 do
  begin
    if i * SR / FFT_N > 20000 then Break;
    P := Re[i] * Re[i] + Im[i] * Im[i];
    if i = M then Fund := Fund + P else Rest := Rest + P;
  end;
  Result := 10 * Log10(Fund / Max(1e-300, Rest));
end;

procedure TestFm;
const
  M = 601;   // 440.2 Hz: exactly periodic in the FFT window
var
  E: TAudioEngine;
  C: TAudioCapture;
  Ins: TInstrument;
  Pure, Rich, Lvl: Double;

  function Run(Alg: Integer; ModLevel: Double): TAudioCapture;
  var
    k: Integer;
  begin
    E := NewEngine;
    Ins := DefaultInstrument;
    Ins.Kind := ikFm; Ins.GainDb := -6; Ins.Sustain := 1;
    Ins.FmAlgorithm := Alg;
    for k := 0 to FM_OPS - 1 do
    begin
      Ins.FmOps[k].Ratio := 1;
      Ins.FmOps[k].Level := ModLevel;
      Ins.FmOps[k].Env := DefaultEnv(0.001, 0, 1, 0.2);
    end;
    Ins.FmOps[FM_OPS - 1].Level := 1;   // the last operator is a carrier in every algorithm
    E.DefineInstrument(1, Ins);
    E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, HzToMidi(M * SR / FFT_N)));
    Result := RenderCapture(E, 1.6);
    E.Free;
  end;

begin
  Writeln('FM');
  C := Run(7, 0);
  Pure := PurityDb(C, SR div 10, M);
  Lvl := GainToDb(C.Analyze(SR div 10, SR div 2).Rms);
  Check(Pure > 80, Format('one carrier, no modulation: a pure sine (%.0f dB)', [Pure]));
  Check(Abs(Lvl - ToneDb(Held(wfSine, -6), 440)) < 0.1,
    Format('a lone carrier plays at the sine level (%.2f dB)', [Lvl]));
  C.Free;
  C := Run(0, 0.5);
  Rich := PurityDb(C, SR div 10, M);
  Check(Rich < 0, Format('a modulator chain adds sidebands (fundamental %.1f dB over the rest)', [Rich]));
  Check(C.Analyze(0, -1).Peak <= 1, 'FM output stays in range');
  C.Free;
end;

procedure TestUnison;
var
  E: TAudioEngine;
  C: TAudioCapture;
  Ins: TInstrument;
  F: Int64;
  Diff, Sum: Double;
begin
  Writeln('Unison and oscillator stacks');
  E := NewEngine;
  Ins := Instrument(wfSaw, -12);
  Ins.Unison := 5; Ins.Sustain := 1;
  E.DefineInstrument(1, Ins);
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 48));
  C := RenderCapture(E, 0.5);
  Diff := 0; Sum := 0;
  for F := SR div 10 to SR * 4 div 10 do
  begin
    Diff := Diff + Abs(C.Sample(F, 0) - C.Sample(F, 1));
    Sum := Sum + Abs(C.Sample(F, 0));
  end;
  Check(Diff > 0.2 * Sum, Format('5-voice unison is wide (L-R is %.0f%% of L)', [100 * Diff / Sum]));
  Check(E.Stats.PeakVoices = 1, Format('and counts as one voice (peak %d)', [E.Stats.PeakVoices]));
  E.Free; C.Free;

  E := NewEngine;
  Ins := Instrument(wfSaw, -12);
  Ins.OscCount := 2;
  Ins.Osc[0].Wave := wfSaw; Ins.Osc[0].Width := 0.5;
  Ins.Osc[1].Wave := wfSine; Ins.Osc[1].Width := 0.5; Ins.Osc[1].Semis := -12;
  E.DefineInstrument(1, Ins);
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 60));
  C := RenderCapture(E, 0.5);
  Check((C.Analyze(0, -1).Peak > 0.05) and (C.Analyze(0, -1).Peak <= 1) and (E.Stats.BadSamples = 0),
    'two-oscillator stack renders in range');
  E.Free; C.Free;
end;

procedure TestInstrumentDeterminism;
var
  C1, C2: TAudioCapture;
  F: Int64;
  Same: Boolean;

  function Run: TAudioCapture;
  var
    E: TAudioEngine;
    Ins: TInstrument;
    j: Integer;
  begin
    E := NewEngine;
    Ins := Instrument(wfSaw, -18);
    Ins.Unison := 3; Ins.Filter := fmLowpass; Ins.Cutoff := 800; Ins.Resonance := 0.5;
    Ins.Lfo[0].Wave := lwRandom; Ins.Lfo[0].Rate := 8; Ins.Lfo[0].CutoffOct := 1;
    E.DefineInstrument(1, Ins);
    Ins := DefaultInstrument;
    Ins.Kind := ikFm; Ins.FmFeedback := 0.7; Ins.GainDb := -18;
    E.DefineInstrument(2, Ins);
    for j := 0 to 15 do
      E.Schedule(NoteEv(ekNoteOn, j * 3000, j + 1, 1 + (j mod 2), 48 + j, 0.8));
    Result := RenderCapture(E, 1.5);
    E.Free;
  end;

begin
  C1 := Run;
  C2 := Run;
  Same := C1.Frames = C2.Frames;
  for F := 0 to C1.Frames - 1 do
    if (C1.Sample(F, 0) <> C2.Sample(F, 0)) or (C1.Sample(F, 1) <> C2.Sample(F, 1)) then Same := False;
  Check(Same, 'unison, random LFO and FM feedback render identically twice');
  C1.Free; C2.Free;
end;
// ---- music (M4) -----------------------------------------------------------

procedure TestTempoMap;
var
  M: TTempoMap;
  i: Integer;
  B, Worst: Double;
begin
  Writeln('Tempo map');
  M.Init(SR);
  Check(M.BeatToSample(4) = 96000, Format('120 BPM: beat 4 is sample %.0f (96000)', [M.BeatToSample(4)]));
  M.SetTempo(8, 60);
  Check(M.BeatToSample(10) = 288000, Format('60 BPM from beat 8: beat 10 is %.0f (288000)', [M.BeatToSample(10)]));
  M.SetTempo(4, 240);
  Check(M.BeatToSample(10) = 240000,
    Format('a change inserted earlier moves the later ones: beat 10 is %.0f (240000)', [M.BeatToSample(10)]));
  M.SetTempo(4, 180);
  Check((M.Count = 3) and (Abs(M.BpmAt(5) - 180) < 1e-9), 'a second change on the same beat replaces it');
  Worst := 0;
  for i := 0 to 1000 do
  begin
    B := i * 0.037;
    Worst := Max(Worst, Abs(M.SampleToBeat(M.BeatToSample(B)) - B));
  end;
  Check(Worst < 1e-9, Format('beats and samples convert both ways (worst %.1e beats)', [Worst]));
  B := M.BeatToSample(10);
  M.Forget(M.BeatToSample(9));
  Check((M.Count = 1) and (M.BeatToSample(10) = B), 'forgetting the past keeps later beats where they were');
end;

function RenderChunked(E: TAudioEngine; Seconds: Double; Chunk: Integer): TAudioCapture;
var
  Buf: array of Single;
  Want, N: Int64;
  Skip: Integer;
begin
  SetLength(Buf, 2 * Chunk);
  Result := TAudioCapture.Create(SR, 600);
  Skip := E.Latency;
  Want := Round(Seconds * SR) + Skip;
  while Want > 0 do
  begin
    N := Min(Want, Chunk);
    E.Render(@Buf[0], N);
    if Skip >= N then
      Dec(Skip, N)
    else
    begin
      Result.Append(@Buf[Skip * 2], N - Skip);
      Skip := 0;
    end;
    Dec(Want, N);
  end;
end;

function MakePattern(const Beats: array of Double; Len: Double): TPatternData;
var
  i: Integer;
begin
  Result := TPatternData.Create;
  SetLength(Result.Notes, Length(Beats));
  for i := 0 to High(Beats) do
  begin
    Result.Notes[i].Beat := Beats[i];
    Result.Notes[i].Length := 0.05;
    Result.Notes[i].Pitch := 60;
    Result.Notes[i].Velocity := 1;
  end;
  Result.Length := Len;
  Result.NeedsInstrument := True;
end;

procedure PlayPattern(E: TAudioEngine; Slot: Integer; Id: Int64; Pat: TPatternData; StartBeat: Double; Repeats: Integer);
var
  C: TAudioCommand;
begin
  FillChar(C, SizeOf(C), 0);
  C.Kind := ckPlayPattern;
  C.Slot := Slot;
  C.PlayerId := Id;
  C.Player.Pattern := Pat;
  C.Player.StartBeat := StartBeat;
  C.Player.Repeats := Repeats;
  C.Player.Instrument := 1;
  C.Player.Velocity := 1;
  E.Execute(C);
end;

function OnsetsMatch(const Got: TArray<Int64>; const Want: array of Int64; out Worst: Int64): Boolean;
var
  i: Integer;
begin
  Worst := 0;
  Result := Length(Got) = Length(Want);
  if Result then
    for i := 0 to High(Want) do
      Worst := Max(Worst, Abs(Got[i] - Want[i]));
  Result := Result and (Worst <= 1);
end;

procedure TestPatterns;
var
  E: TAudioEngine;
  C, C2: TAudioCapture;
  Pat, Empty: TPatternData;
  Cmd: TAudioCommand;
  Got: TArray<Int64>;
  Worst, F: Int64;
  Same: Boolean;
  Ins: TInstrument;

  function NewMusicEngine: TAudioEngine;
  begin
    Result := NewEngine;
    Ins := Instrument(wfNoise, -12);
    Ins.Attack := 0; Ins.Decay := 0.01; Ins.Sustain := 0; Ins.Release := 0;
    Result.DefineInstrument(1, Ins);
  end;

begin
  Writeln('Patterns');
  Pat := MakePattern([0, 1, 1.5, 3], 4);
  Empty := TPatternData.Create;
  Empty.Length := 2;
  try
    // Two loops from beat 1 at 120 BPM (24000 samples a beat).
    E := NewMusicEngine;
    PlayPattern(E, 0, 1, Pat, 1, 2);
    C := RenderChunked(E, 5, 1024);
    Got := C.Onsets(-100, 2000);
    Check(OnsetsMatch(Got, [24000, 48000, 60000, 96000, 120000, 144000, 156000, 192000], Worst),
      Format('two loops land on their beats (%d notes, worst %d samples off)', [Length(Got), Worst]));
    Check(E.Stats.Players = 0, 'the player ends after its repeats');
    // The same with tiny render calls: identical samples.
    E.Free;
    E := NewMusicEngine;
    PlayPattern(E, 0, 1, Pat, 1, 2);
    C2 := RenderChunked(E, 5, 7);
    Same := C.Frames = C2.Frames;
    for F := 0 to C.Frames - 1 do
      if C.Sample(F, 0) <> C2.Sample(F, 0) then Same := False;
    Check(Same, 'patterns render the same whatever the buffer size');
    E.Free; C.Free; C2.Free;

    // A tempo change at beat 4 (to 60 BPM: 48000 a beat) moves the second loop.
    E := NewMusicEngine;
    PlayPattern(E, 0, 1, Pat, 0, 2);
    FillChar(Cmd, SizeOf(Cmd), 0);
    Cmd.Kind := ckTempo; Cmd.Beat := 4; Cmd.Bpm := 60;
    E.Execute(Cmd);
    C := RenderChunked(E, 6, 1024);
    Got := C.Onsets(-100, 2000);
    Check(OnsetsMatch(Got, [0, 24000, 36000, 72000, 96000, 144000, 168000, 240000], Worst),
      Format('a tempo change moves the notes after it (worst %d samples off)', [Worst]));
    E.Free; C.Free;

    // Stopped now (beat 2), it plays nothing more; a player stopped by
    // auStopAll's event stops, one starting after it plays.
    E := NewMusicEngine;
    PlayPattern(E, 0, 1, Pat, 0, 0);
    C := RenderChunked(E, 1, 1024);
    FillChar(Cmd, SizeOf(Cmd), 0);
    Cmd.Kind := ckStopPattern; Cmd.Slot := 0; Cmd.PlayerId := 1; Cmd.Beat := -1;
    E.Execute(Cmd);
    C.Free;
    C := RenderChunked(E, 3, 1024);
    Check(C.Analyze(0, -1).Peak = 0, 'a stopped pattern plays nothing more');
    Check(E.Stats.Players = 0, 'and its player is free');
    E.Free; C.Free;

    E := NewMusicEngine;
    PlayPattern(E, 0, 1, Pat, 0, 0);
    PlayPattern(E, 1, 2, Pat, 4, 1);
    E.Schedule(NoteEv(ekStopAll, 48000, 0, 0, 0));
    C := RenderChunked(E, 4, 1024);
    Got := C.Onsets(-100, 2000);
    Check(OnsetsMatch(Got, [0, 24000, 36000, 96000, 120000, 132000, 168000], Worst),
      Format('stop-all stops the running pattern, not the one starting later (%d notes, worst %d)', [Length(Got), Worst]));
    E.Free; C.Free;

    // A wrong player id does not stop anyone; an empty pattern just ends.
    E := NewMusicEngine;
    PlayPattern(E, 0, 7, Pat, 0, 1);
    PlayPattern(E, 1, 8, Empty, 0, 3);
    Cmd.Kind := ckStopPattern; Cmd.Slot := 0; Cmd.PlayerId := 6; Cmd.Beat := -1;
    E.Execute(Cmd);
    C := RenderChunked(E, 4, 1024);
    Check((Length(C.Onsets(-100, 2000)) = 4) and (E.Stats.Players = 0),
      'a stale player id is ignored; an empty pattern ends after its repeats');
    E.Free; C.Free;
  finally
    Pat.Free;
    Empty.Free;
  end;
end;
// ---- mixer and effects (M5) -----------------------------------------------

type
  TStereo = record
    L, R: TArray<Double>;
  end;

// Runs Fx over In (mono into both sides) and Pad samples of silence after it.
function RunFx(Fx: TAudioEffect; const Input: TArray<Double>; Pad: Integer): TStereo;
var
  BufL, BufR: TDoubleArray;
  Ctx: TFxContext;
  Total, Pos, N, i: Integer;
begin
  FillChar(Ctx, SizeOf(Ctx), 0);
  Ctx.SamplesPerBeat := SR / 2;
  Total := Length(Input) + Pad;
  SetLength(Result.L, Total);
  SetLength(Result.R, Total);
  Pos := 0;
  while Pos < Total do
  begin
    N := Min(FX_MAX_BLOCK, Total - Pos);
    for i := 0 to N - 1 do
    begin
      if Pos + i < Length(Input) then BufL[i] := Input[Pos + i] else BufL[i] := 0;
      BufR[i] := BufL[i];
    end;
    Fx.Process(@BufL, @BufR, N, Ctx);
    for i := 0 to N - 1 do
    begin
      Result.L[Pos + i] := BufL[i];
      Result.R[Pos + i] := BufR[i];
    end;
    Inc(Pos, N);
  end;
end;

function Impulse: TArray<Double>;
begin
  SetLength(Result, 1);
  Result[0] := 1;
end;

function SineSignal(Hz, Amp: Double; Samples: Integer): TArray<Double>;
var
  i: Integer;
begin
  SetLength(Result, Samples);
  for i := 0 to Samples - 1 do Result[i] := Amp * Sin(2 * Pi * Hz * i / SR);
end;

function RmsDb(const X: TArray<Double>; FromS, ToS: Integer): Double;
var
  i: Integer;
  S: Double;
begin
  S := 0;
  for i := FromS to ToS - 1 do S := S + X[i] * X[i];
  Result := 10 * Log10(Max(1e-30, S / Max(1, ToS - FromS)));
end;

// Decay time from a reverb's impulse response: Schroeder backward
// integration, the slope from -5 to -25 dB, extrapolated to 60 dB.
function MeasureT60(const X: TArray<Double>): Double;
var
  E: TArray<Double>;
  i, I5, I25: Integer;
  Total: Double;
begin
  SetLength(E, Length(X));
  Total := 0;
  for i := High(X) downto 0 do
  begin
    Total := Total + X[i] * X[i];
    E[i] := Total;
  end;
  I5 := -1; I25 := -1;
  for i := 0 to High(E) do
  begin
    if (I5 < 0) and (10 * Log10(E[i] / E[0]) <= -5) then I5 := i;
    if (I25 < 0) and (10 * Log10(E[i] / E[0]) <= -25) then begin I25 := i; Break; end;
  end;
  if (I5 < 0) or (I25 < 0) then Exit(-1);
  Result := (I25 - I5) / SR * 3;
end;

procedure TestEffects;
var
  Fx: TAudioEffect;
  Y: TStereo;
  T60, Want, Diff, Sum, A1, A2, Db, Red: Double;
  i, Peak1, Peak2: Integer;
  Same: Boolean;
  X: TArray<Double>;
begin
  Writeln('Effects');
  for Want in [1.0, 3.0] do
  begin
    Fx := CreateEffect(fxReverb, SR);
    Fx.SetParam(RV_DECAY, Want, 0);
    Fx.SetParam(RV_PREDELAY, 0, 0);
    Fx.SetParam(RV_DAMPING, 0, 0);
    Fx.SetParam(RV_LOWCUT, 20, 0);
    Y := RunFx(Fx, Impulse, Round(Want * 2 * SR));
    T60 := MeasureT60(Y.L);
    Check(Abs(T60 - Want) < 0.1 * Want, Format('reverb set to %.0f s decays in %.2f s', [Want, T60]));
    Fx.Free;
  end;
  Diff := 0; Sum := 0;
  for i := SR div 10 to SR do
  begin
    Diff := Diff + Abs(Y.L[i] - Y.R[i]);
    Sum := Sum + Abs(Y.L[i]);
  end;
  Check(Diff > 0.5 * Sum, Format('the reverb is wide: left and right differ by %.0f%%', [100 * Diff / Sum]));
  // Longest decay, no damping, loud noise in: stays finite and bounded.
  Fx := CreateEffect(fxReverb, SR);
  Fx.SetParam(RV_DECAY, 30, 0);
  Fx.SetParam(RV_DAMPING, 0, 0);
  SetLength(X, SR);
  RandSeed := 7;
  for i := 0 to High(X) do X[i] := 2 * Random - 1;
  Y := RunFx(Fx, X, 4 * SR);
  A1 := 0;
  for i := 0 to High(Y.L) do A1 := Max(A1, Abs(Y.L[i]));
  Check(IsFiniteNum(A1) and (A1 < 4), Format('a 30 s reverb on full-scale noise stays bounded (peak %.2f)', [A1]));
  Fx.Free;

  // Delay: echoes on the sample, each feedback times the last.
  Fx := CreateEffect(fxDelay, SR);
  Fx.SetParam(DL_TIME, 0.1, 0);
  Fx.SetParam(DL_FEEDBACK, 0.5, 0);
  Fx.SetParam(DL_TONE, 20000, 0);
  Fx.SetParam(DL_LOWCUT, 20, 0);
  Y := RunFx(Fx, Impulse, SR);
  Peak1 := 0; Peak2 := 0;
  for i := 1 to 7000 do if Abs(Y.L[i]) > Abs(Y.L[Peak1]) then Peak1 := i;
  for i := 7000 to 12000 do if Abs(Y.L[i]) > Abs(Y.L[Peak2]) then Peak2 := i;
  A1 := 0; A2 := 0;
  for i := Peak1 - 3 to Peak1 + 3 do A1 := A1 + Y.L[i];
  for i := Peak2 - 3 to Peak2 + 3 do A2 := A2 + Y.L[i];
  Check((Abs(Peak1 - 4800) <= 1) and (Abs(Peak2 - 9600) <= 2),
    Format('delay 0.1 s: echoes at samples %d and %d (4800, 9600)', [Peak1, Peak2]));
  Check(Abs(A2 / A1 - 0.5) < 0.05, Format('feedback 0.5: the second echo is %.2f of the first', [A2 / A1]));
  Fx.Free;
  Fx := CreateEffect(fxDelay, SR);
  Fx.SetParam(DL_BEATS, 0.75, 0);   // the context says 120 BPM
  Fx.SetParam(DL_FEEDBACK, 0, 0);
  Y := RunFx(Fx, Impulse, SR);
  Peak1 := 1;
  for i := 1 to High(Y.L) do if Abs(Y.L[i]) > Abs(Y.L[Peak1]) then Peak1 := i;
  Check(Abs(Peak1 - 18000) <= 1, Format('a 0.75-beat delay at 120 BPM echoes at %d (18000)', [Peak1]));
  Fx.Free;

  // Compressor: 10 dB over a -20 dB threshold at 4:1 takes 7.5 dB off.
  Fx := CreateEffect(fxCompressor, SR);
  Fx.SetParam(CP_THRESHOLD, -20, 0);
  Fx.SetParam(CP_RATIO, 4, 0);
  Fx.SetParam(CP_KNEE, 0, 0);
  X := SineSignal(220, DbToGain(-10), SR);
  Y := RunFx(Fx, X, 0);
  Red := RmsDb(X, SR div 2, SR) - RmsDb(Y.L, SR div 2, SR);
  Check(Abs(Red - 7.5) < 0.6, Format('compressor 4:1, 10 dB over: %.2f dB off (7.5)', [Red]));
  Check(Abs(Fx.Meter - 7.5) < 0.6, Format('and its meter reads %.2f dB', [Fx.Meter]));
  Fx.Free;

  // EQ: a +6 dB bell at 1 kHz, a flat EQ is bit-transparent.
  Fx := CreateEffect(fxEq, SR);
  Fx.SetParam(EQ_MIDFREQ, 1000, 0);
  Fx.SetParam(EQ_MIDGAIN, 6, 0);
  X := SineSignal(1000, 0.1, SR div 2);
  Y := RunFx(Fx, X, 0);
  Db := RmsDb(Y.L, SR div 4, SR div 2) - RmsDb(X, SR div 4, SR div 2);
  Check(Abs(Db - 6) < 0.2, Format('EQ bell +6 dB at its centre: %.2f dB', [Db]));
  Fx.Free;
  Fx := CreateEffect(fxEq, SR);
  Y := RunFx(Fx, X, 0);
  Same := True;
  for i := 0 to High(X) do if Y.L[i] <> X[i] then Same := False;
  Check(Same, 'a flat EQ leaves the signal untouched');
  Fx.Free;

  // Filter effect: lowpass 500 Hz takes 4 kHz down.
  Fx := CreateEffect(fxFilter, SR);
  Fx.SetParam(FL_CUTOFF, 500, 0);
  X := SineSignal(4000, 0.1, SR div 2);
  Y := RunFx(Fx, X, 0);
  Db := RmsDb(Y.L, SR div 4, SR div 2) - RmsDb(X, SR div 4, SR div 2);
  Check(Db < -30, Format('filter effect: lowpass 500 Hz cuts 4 kHz by %.0f dB', [-Db]));
  Fx.Free;

  // A ramped setting moves smoothly: halfway, halfway (log scale for Hz).
  Fx := CreateEffect(fxFilter, SR);
  Fx.SetParam(FL_CUTOFF, 100, 0);
  Fx.SetParam(FL_CUTOFF, 10000, SR);
  RunFx(Fx, SineSignal(100, 0.1, SR div 2), 0);
  Check(Abs(Fx.Param(FL_CUTOFF) - 1000) < 20,
    Format('a cutoff ramp from 100 Hz to 10 kHz is at %.0f Hz halfway (1000)', [Fx.Param(FL_CUTOFF)]));
  Fx.Free;
end;

// ---- plucked strings and drive -------------------------------------------------

// The frequency of the strongest peak within 5% of Hz, from a Hann-windowed
// FFT starting at frame From, with parabolic interpolation between bins.
function PeakHz(C: TAudioCapture; From: Int64; Hz: Double): Double;
var
  Re, Im, Mag: TSignal;
  i, Lo, Hi, Best: Integer;
  W, A, B, G, P: Double;
begin
  SetLength(Re, FFT_N); SetLength(Im, FFT_N); SetLength(Mag, FFT_N div 2);
  for i := 0 to FFT_N - 1 do
  begin
    W := 0.5 - 0.5 * Cos(2 * Pi * i / (FFT_N - 1));
    Re[i] := C.Sample(From + i, 0) * W;
  end;
  Fft(Re, Im);
  for i := 0 to FFT_N div 2 - 1 do Mag[i] := Ln(Max(1e-30, Sqrt(Re[i] * Re[i] + Im[i] * Im[i])));
  Lo := Max(2, Floor(Hz * 0.95 * FFT_N / SR));
  Hi := Min(FFT_N div 2 - 2, Ceil(Hz * 1.05 * FFT_N / SR));
  Best := Lo;
  for i := Lo to Hi do if Mag[i] > Mag[Best] then Best := i;
  A := Mag[Best - 1]; B := Mag[Best]; G := Mag[Best + 1];
  P := 0.5 * (A - G) / (A - 2 * B + G);
  Result := (Best + P) * SR / FFT_N;
end;

function Pluck(Decay, Damping, Bright: Double): TInstrument;
begin
  Result := DefaultInstrument;
  Result.Kind := ikPluck;
  Result.GainDb := -6;
  Result.Attack := 0; Result.Decay := 0; Result.Sustain := 1; Result.Release := 0.08;
  Result.StrDecay := Decay;
  Result.StrDamping := Damping;
  Result.StrBright := Bright;
end;

// RMS of the first difference over the RMS: higher is brighter.
function Brightness(C: TAudioCapture; FromS, ToS: Int64): Double;
var
  i: Int64;
  D, S, X, Last: Double;
begin
  D := 0; S := 0; Last := C.Sample(FromS, 0);
  for i := FromS + 1 to ToS - 1 do
  begin
    X := C.Sample(i, 0);
    D := D + Sqr(X - Last);
    S := S + Sqr(X);
    Last := X;
  end;
  Result := Sqrt(D / Max(1e-30, S));
end;

procedure TestPluck;
const
  Notes: array[0..3] of Double = (40, 45, 64, 81);   // E2, A2, E4, A5
var
  E: TAudioEngine;
  C: TAudioCapture;
  i: Integer;
  Hz, Got, Cents, Drop, Soft, Hard, Peak: Double;
  St: TAudioStats;
  Ok: Boolean;
begin
  Writeln('Plucked strings');
  for i := 0 to High(Notes) do
  begin
    E := NewEngine;
    E.DefineInstrument(1, Pluck(6, 0.3, 0.6));
    E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, Notes[i]));
    C := RenderCapture(E, 1.6);
    Hz := MidiToHz(Notes[i]);
    Got := PeakHz(C, SR div 10, Hz);
    Cents := 1200 * Log2(Got / Hz);
    Check(Abs(Cents) < 3, Format('MIDI %.0f plays %.2f Hz (%.2f; %.1f cents)', [Notes[i], Got, Hz, Cents]));
    E.Free; C.Free;
  end;

  // No damping: every harmonic decays alike, at the set time (60 dB in 2 s
  // at 110 Hz, so 30 dB in a second).
  E := NewEngine;
  E.DefineInstrument(1, Pluck(2, 0, 0.6));
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 45));
  C := RenderCapture(E, 1.5);
  Drop := GainToDb(C.Analyze(SR div 5, SR * 3 div 10).Rms) - GainToDb(C.Analyze(SR * 6 div 5, SR * 13 div 10).Rms);
  Check(Abs(Drop - 30) < 2, Format('decay 2 s at 110 Hz: down %.1f dB a second later (30)', [Drop]));
  Check(C.Analyze(0, -1).Peak < 1, Format('a full-velocity pluck at -6 dB peaks at %.2f', [C.Analyze(0, -1).Peak]));
  E.Free; C.Free;

  // A held note ends by itself once the string has died away.
  E := NewEngine;
  E.DefineInstrument(1, Pluck(0.3, 0.4, 0.6));
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 52));
  C := RenderCapture(E, 3);
  St := E.Stats;
  Check(St.ActiveVoices = 0, Format('a held pluck frees its voice once silent (%d playing)', [St.ActiveVoices]));
  E.Free; C.Free;

  // Velocity: a soft pick is darker.
  E := NewEngine;
  E.DefineInstrument(1, Pluck(3, 0.3, 0.6));
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 52, 0.2));
  C := RenderCapture(E, 0.4);
  Soft := Brightness(C, 100, SR div 5);
  E.Free; C.Free;
  E := NewEngine;
  E.DefineInstrument(1, Pluck(3, 0.3, 0.6));
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 52, 1));
  C := RenderCapture(E, 0.4);
  Hard := Brightness(C, 100, SR div 5);
  Check(Hard > Soft * 1.3, Format('a hard pick is brighter than a soft one (%.3f against %.3f)', [Hard, Soft]));
  E.Free; C.Free;

  // Legato: the string slides to the new note without being picked again.
  E := NewEngine;
  begin
    var Ins := Pluck(8, 0.2, 0.6);
    Ins.Mode := vmLegato;
    Ins.Glide := 0.05;
    E.DefineInstrument(1, Ins);
  end;
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 45));
  E.Schedule(NoteEv(ekNoteOn, SR div 2, 2, 1, 50));
  C := RenderCapture(E, 2.2);
  Got := PeakHz(C, SR * 6 div 10, MidiToHz(50));
  Cents := 1200 * Log2(Got / MidiToHz(50));
  Check(Abs(Cents) < 5, Format('legato slides the string up to %.1f Hz (%.1f; %.1f cents)', [Got, MidiToHz(50), Cents]));
  Ok := C.Analyze(SR div 2, SR div 2 + SR div 20).Peak < C.Analyze(SR div 2 - SR div 20, SR div 2).Peak * 1.1;
  Check(Ok, 'and is not picked again (no new attack)');
  E.Free; C.Free;

  // Mono: a new note picks the ringing string again.
  E := NewEngine;
  begin
    var Ins := Pluck(8, 0.2, 0.6);
    Ins.Mode := vmMono;
    E.DefineInstrument(1, Ins);
  end;
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 45));
  E.Schedule(NoteEv(ekNoteOn, SR div 2, 2, 1, 50));
  C := RenderCapture(E, 1);
  Ok := C.Analyze(SR div 2, SR div 2 + SR div 50).Peak > C.Analyze(SR div 2 - SR div 50, SR div 2).Peak * 1.3;
  Check(Ok, 'mono: a new note picks the string again');
  E.Free; C.Free;

  // The extremes stay finite and bounded.
  E := NewEngine;
  E.DefineInstrument(1, Pluck(60, 0, 1));
  for i := 0 to 127 do E.Schedule(NoteEv(ekNoteOn, i * 7, i + 1, 1, i));
  C := RenderCapture(E, 2);
  Peak := C.Analyze(0, -1).Peak;
  Check(IsFiniteNum(Peak) and (E.Stats.BadSamples = 0), Format('every note, longest decay, no damping: finite (peak %.2f)', [Peak]));
  E.Free; C.Free;
end;

// Power at harmonic H of bin M over the fundamental's, dB, for a signal
// exactly periodic in the FFT window.
function HarmonicDb(const X: TArray<Double>; From, M, H: Integer): Double;
var
  Re, Im: TSignal;
  i: Integer;
begin
  SetLength(Re, FFT_N); SetLength(Im, FFT_N);
  for i := 0 to FFT_N - 1 do Re[i] := X[From + i];
  Fft(Re, Im);
  Result := 10 * Log10(Max(1e-300, Sqr(Re[H * M]) + Sqr(Im[H * M])) /
    Max(1e-300, Sqr(Re[M]) + Sqr(Im[M])));
end;

function DriveFx(Drive: Double; Curve: Integer): TAudioEffect;
begin
  Result := CreateEffect(fxDrive, SR);
  Result.SetParam(DR_DRIVE, Drive, 0);
  Result.SetParam(DR_TYPE, Curve, 0);
  Result.SetParam(DR_LOWCUT, 20, 0);
  Result.SetParam(DR_TONE, 20000, 0);
end;

procedure TestDrive;
const
  M = 2001;      // 1465.6 Hz, exactly periodic in the window
var
  Fx: TAudioEffect;
  X, Naive: TArray<Double>;
  Y: TStereo;
  i: Integer;
  Hz, Db, H2, H3, Mx, Adaa, Plain, Off, OnDb: Double;
begin
  Writeln('Drive');
  Fx := DriveFx(36, 0);
  SetLength(X, SR);
  Y := RunFx(Fx, X, 0);
  Mx := 0;
  for i := 0 to High(Y.L) do Mx := Max(Mx, Abs(Y.L[i]));
  Check(Mx = 0, 'silence in, silence out');
  Fx.Free;

  Hz := M * SR / FFT_N;
  Fx := DriveFx(0, 0);
  X := SineSignal(Hz, 0.05, FFT_N + SR div 2);
  Y := RunFx(Fx, X, 0);
  Db := RmsDb(Y.L, SR div 2, Length(X)) - RmsDb(X, SR div 2, Length(X));
  H3 := HarmonicDb(Y.L, SR div 2, M, 3);
  Check(Abs(Db) < 1, Format('no drive, a quiet signal: level %.2f dB, 3rd harmonic %.0f dB', [Db, H3]));
  Fx.Free;

  Fx := DriveFx(36, 0);
  X := SineSignal(Hz, 0.3, FFT_N + SR div 2);
  Y := RunFx(Fx, X, 0);
  Db := RmsDb(Y.L, SR div 2, Length(X)) - RmsDb(X, SR div 2, Length(X));
  H2 := HarmonicDb(Y.L, SR div 2, M, 2);
  H3 := HarmonicDb(Y.L, SR div 2, M, 3);
  Check(H3 > -15, Format('soft, 36 dB of drive: 3rd harmonic at %.0f dB', [H3]));
  Check(H2 < -80, Format('soft is symmetric: no 2nd harmonic (%.0f dB)', [H2]));
  Check(Abs(Db) < 3, Format('and the level stays put (%.1f dB)', [Db]));
  Fx.Free;

  Fx := DriveFx(24, 2);
  Y := RunFx(Fx, X, 0);
  H2 := HarmonicDb(Y.L, SR div 2, M, 2);
  Check(H2 > -30, Format('tube is asymmetric: 2nd harmonic at %.0f dB', [H2]));
  Fx.Free;

  // Anti-aliasing: hard clipping, against the same curve applied plainly.
  Fx := DriveFx(30, 1);
  Y := RunFx(Fx, X, 0);
  SetLength(Naive, FFT_N);
  for i := 0 to FFT_N - 1 do Naive[i] := Max(-1, Min(1, X[SR div 2 + i] * DbToGain(30)));
  Adaa := AudibleSnrDb(Copy(Y.L, SR div 2, FFT_N), M);
  Plain := AudibleSnrDb(Naive, M);
  Check(Adaa > Plain + 6, Format('hard clip at 1.5 kHz: harmonics over aliasing %.0f dB (plain clipping %.0f dB)', [Adaa, Plain]));
  Fx.Free;

  // The cabinet rolls off the fizz.
  X := SineSignal(9000, 0.05, SR);
  Fx := DriveFx(0, 0);
  Y := RunFx(Fx, X, 0);
  Off := RmsDb(Y.L, SR div 2, SR);
  Fx.Free;
  Fx := DriveFx(0, 0);
  Fx.SetParam(DR_CABINET, 1, 0);
  Y := RunFx(Fx, X, 0);
  OnDb := RmsDb(Y.L, SR div 2, SR);
  Check(Off - OnDb > 15, Format('the cabinet takes %.0f dB off 9 kHz', [Off - OnDb]));
  Fx.Free;
end;
procedure TestMixer;
var
  E: TAudioEngine;
  C: TAudioCapture;
  Cmd: TAudioCommand;
  Ins: TInstrument;
  Fx: TAudioEffect;
  Ev: TAudioEvent;
  Dry, Bused, Muted, Sent: Double;
  Got: TArray<Int64>;
  i, B: Integer;
  SW: TStopwatch;
  Factor: Double;
  Fxs: array[0..4] of TAudioEffect;

  procedure MakeBus(Id: Integer; GainDb: Double; const Ids: array of Integer);
  var
    k: Integer;
  begin
    FillChar(Cmd, SizeOf(Cmd), 0);
    Cmd.Kind := ckBus;
    Cmd.BusId := Id;
    Cmd.BusGainDb := GainDb;
    Cmd.BusFxCount := Length(Ids);
    for k := 0 to High(Ids) do Cmd.BusFx[k] := Ids[k];
    E.Execute(Cmd);
  end;

  procedure AddEffect(Id: Integer; F: TAudioEffect);
  begin
    FillChar(Cmd, SizeOf(Cmd), 0);
    Cmd.Kind := ckEffect;
    Cmd.EffectId := Id;
    Cmd.Effect := F;
    E.Execute(Cmd);
  end;

begin
  Writeln('Mixer');
  // Instrument 1 straight to the master, 2 into bus 1 at -6 dB, 3 sending to
  // bus 2 (muted output bus... no: sending only, its own output muted).
  E := NewEngine;
  Ins := Instrument(wfSine, -20);
  Ins.Sustain := 1;
  E.DefineInstrument(1, Ins);
  Ins.Bus := 1;
  E.DefineInstrument(2, Ins);
  MakeBus(1, -6, []);
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 69));
  E.Schedule(NoteEv(ekNoteOff, SR div 2, 1, 0, 0));
  E.Schedule(NoteEv(ekNoteOn, SR, 2, 2, 69));
  Ev := NoteEv(ekBusSet, 2 * SR, 1, 0, 0);
  Ev.Param := vpMute; Ev.Value := 1;
  E.Schedule(Ev);
  C := RenderCapture(E, 3);
  Dry := GainToDb(C.Analyze(SR div 5, SR * 2 div 5).Rms);
  Bused := GainToDb(C.Analyze(SR + SR div 5, SR + SR * 4 div 5).Rms);
  Muted := C.Analyze(2 * SR + SR div 50, -1).Peak;
  Check(Abs(Bused - Dry + 6) < 0.01, Format('a bus at -6 dB plays its instrument %.2f dB down', [Dry - Bused]));
  Check(Muted = 0, Format('muting a bus silences it within 10 ms (peak after: %g)', [Muted]));
  Check(C.Analyze(2 * SR - 10, 2 * SR + SR div 50).MaxStep < 0.01, 'and the mute does not click');
  E.Free; C.Free;

  // A send: the instrument on the master at full level, and again through a
  // send at -6 dB into bus 1 (no effects): the sum is the two added.
  E := NewEngine;
  MakeBus(1, 0, []);
  Ins := Instrument(wfSine, -20);
  Ins.Sustain := 1;
  Ins.SendCount := 1; Ins.SendBus[0] := 1; Ins.SendDb[0] := -6;
  E.DefineInstrument(1, Ins);
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 69));
  C := RenderCapture(E, 0.5);
  Sent := GainToDb(C.Analyze(SR div 5, SR * 2 div 5).Rms);
  Check(Abs(Sent - (Dry + GainToDb(1 + DbToGain(-6)))) < 0.01,
    Format('a -6 dB send adds %.2f dB (%.2f expected)', [Sent - Dry, GainToDb(1 + DbToGain(-6))]));
  E.Free; C.Free;

  // A 1.5 s delay on a bus: the echo comes though the bus input went quiet
  // long before (the quiet-bus skip respects tails).
  E := NewEngine;
  Fx := CreateEffect(fxDelay, SR);
  Fx.SetParam(DL_TIME, 1.5, 0);
  Fx.SetParam(DL_FEEDBACK, 0, 0);
  Fx.SetParam(DL_MIX, 0.5, 0);
  AddEffect(1, Fx);
  MakeBus(1, 0, [1]);
  Ins := Instrument(wfNoise, -6);
  Ins.Attack := 0; Ins.Decay := 0.005; Ins.Sustain := 0; Ins.Release := 0;
  Ins.Bus := 1;
  E.DefineInstrument(1, Ins);
  E.Schedule(NoteEv(ekNoteOn, 0, 1, 1, 60));
  C := RenderCapture(E, 2.5);
  Got := C.Onsets(-60, 2400);
  Check((Length(Got) = 2) and (Abs(Got[1] - 72000) <= 2),
    Format('a bus keeps running for its delay''s tail: echo at %d (72000)', [IfThen(Length(Got) > 1, Got[High(Got)], -1)]));
  E.Free; C.Free; Fx.Free;

  // Speed: 64 voices through reverb, delay, chorus, compressor and EQ.
  E := NewEngine;
  Fxs[0] := CreateEffect(fxChorus, SR);
  Fxs[1] := CreateEffect(fxCompressor, SR);
  Fxs[2] := CreateEffect(fxEq, SR);
  Fxs[3] := CreateEffect(fxReverb, SR);
  Fxs[4] := CreateEffect(fxDelay, SR);
  for B := 0 to 4 do AddEffect(B + 1, Fxs[B]);
  MakeBus(1, 0, [1, 2, 3]);
  MakeBus(2, -6, [4]);
  MakeBus(3, -6, [5]);
  Ins := Instrument(wfSaw, -30);
  Ins.Bus := 1;
  Ins.SendCount := 2; Ins.SendBus[0] := 2; Ins.SendDb[0] := -10; Ins.SendBus[1] := 3; Ins.SendDb[1] := -14;
  E.DefineInstrument(1, Ins);
  for i := 0 to 63 do
    E.Schedule(NoteEv(ekNoteOn, i, i + 1, 1, 36 + i));
  SW := TStopwatch.StartNew;
  C := RenderCapture(E, 10);
  Factor := 10 / SW.Elapsed.TotalSeconds;
  {$IFOPT O+}
  Check(Factor > 8, Format('64 saws, 3 buses, 5 effects: %.0fx real time', [Factor]));
  {$ELSE}
  Writeln(Format('        64 saws, 3 buses, 5 effects: %.0fx real time (unoptimised build: not checked)', [Factor]));
  {$ENDIF}
  Check(E.Stats.BadSamples = 0, 'and no bad samples');
  E.Free; C.Free;
  for B := 0 to 4 do Fxs[B].Free;
end;
procedure TestQueue;
const
  N = 1000000;
var
  Q: TCommandQueue;
  Producer: TThread;
  C: TAudioCommand;
  Expected: Int64;
  InOrder: Boolean;
  SW: TStopwatch;
begin
  Writeln('Command queue (one producer thread, one consumer thread)');
  Q := TCommandQueue.Create(1024);
  Producer := TThread.CreateAnonymousThread(
    procedure
    var
      i: Int64;
      Cmd: TAudioCommand;
    begin
      FillChar(Cmd, SizeOf(Cmd), 0);
      for i := 0 to N - 1 do
      begin
        Cmd.Event.Voice := i;
        Cmd.Value := i * 0.5;
        while not Q.TryPush(Cmd) do TThread.Yield;
      end;
    end);
  Producer.FreeOnTerminate := False;
  SW := TStopwatch.StartNew;
  Producer.Start;
  Expected := 0;
  InOrder := True;
  while Expected < N do
    if Q.TryPop(C) then
    begin
      if (C.Event.Voice <> Expected) or (C.Value <> Expected * 0.5) then InOrder := False;
      Inc(Expected);
    end
    else
      TThread.Yield;
  Producer.WaitFor;
  Producer.Free;
  Check(InOrder and (Q.Count = 0), Format('%d commands through a 1024-slot queue, in order, none lost or torn (%d ms)',
    [N, SW.ElapsedMilliseconds]));
  Q.Free;
end;
procedure TestSpeed;
const
  Names: array[TWaveform] of string = ('sine', 'triangle', 'saw', 'square', 'pulse', 'noise');
var
  E: TAudioEngine;
  C: TAudioCapture;
  i: Integer;
  SW: TStopwatch;
  Factor: Double;
  W: TWaveform;
begin
  Writeln('Speed (64 voices, 10 s)');
  for W := Low(TWaveform) to High(TWaveform) do
  begin
    E := NewEngine;
    E.DefineInstrument(1, Instrument(W, -30));
    for i := 0 to 63 do
      E.Schedule(NoteEv(ekNoteOn, i, i + 1, 1, 36 + i));
    SW := TStopwatch.StartNew;
    C := RenderCapture(E, 10);
    Factor := 10 / SW.Elapsed.TotalSeconds;
    {$IFOPT O+}
    Check(Factor > 10, Format('%s: %.0fx real time', [Names[W], Factor]));
    {$ELSE}
    Writeln(Format('        %s: %.0fx real time (unoptimised build: not checked)', [Names[W], Factor]));
    {$ENDIF}
    E.Free; C.Free;
  end;
end;

var
  BuildWatch: TStopwatch;
begin
  BuildWatch := TStopwatch.StartNew;
  EnsureWavetables;
  Writeln(Format('Wavetables built in %d ms', [BuildWatch.ElapsedMilliseconds]));
  try
    TestAliasing;
    TestLevels;
    TestEnvelope;
    TestTiming;
    TestLimiter;
    TestNoClicks;
    TestGlide;
    TestDeterminism;
    TestBadInput;
    TestFilter;
    TestLfo;
    TestVoiceModes;
    TestFm;
    TestUnison;
    TestInstrumentDeterminism;
    TestTempoMap;
    TestPatterns;
    TestEffects;
    TestMixer;
    TestPluck;
    TestDrive;
    TestQueue;
    TestSpeed;
  except
    on Ex: Exception do
    begin
      Writeln('EXCEPTION ', Ex.ClassName, ': ', Ex.Message);
      Inc(Failures);
    end;
  end;
  Writeln;
  Writeln(Format('%d checks, %d failed', [Checks, Failures]));
  ExitCode := IfThen(Failures = 0, 0, 1);
end.
