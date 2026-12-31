unit AudioEngine;

// The Suto audio engine core: instruments, voices, a sample-accurate event
// scheduler, the stereo mix bus and the master chain (gain, look-ahead limiter).
//
// The engine is device-independent. Render() fills a buffer of interleaved
// stereo 32-bit floats and advances the engine clock; whoever calls it decides
// where the audio goes: an offline capture (AudioNatives.pas, used by
// auOffline/auRender/auSaveWav and the tests) or the sound device (the audio
// thread in AudioWasapi.pas).
// Everything in this unit runs on the thread that calls Render(), so it uses no
// locks and allocates nothing in Render().
//
// Time. Position is the engine clock in samples. Every event carries the
// sample it takes effect at, and Render() splits its work at event boundaries,
// so an event lands on exactly that sample whatever the buffer size. Events
// for a time already past are applied at once and counted as late.
//
// Instruments come in three kinds, sharing everything after the sound source:
//
//   subtractive  up to 3 oscillators (wave, pulse width, gain, octave/semitone
//                offset, detune), each stacked up to 7 times in unison with a
//                detune and stereo spread;
//   fm           4 sine operators in one of the 8 classic 4-operator
//                connections (YM2151 order, operator 1 has feedback), each
//                with its own ratio or fixed frequency, level, velocity
//                sensitivity and envelope;
//   pluck        a plucked string (extended Karplus-Strong): a period of
//                shaped noise, set by pick brightness and position, rings
//                round a tuned delay line with a lowpass and a gain for its
//                decay time; pitch moves (glide, vibrato) bend the string, and
//                a mono re-trigger picks it again while it rings;
//
// then a resonant state-variable filter (lowpass/highpass/bandpass/notch) with
// its own envelope, key tracking and velocity, two LFOs (to pitch, cutoff,
// gain and pan), the amplitude envelope, gain and pan. Modulation runs at a
// control rate of one update every 16 samples (3 kHz at 48 kHz), with the
// filter cutoff and tremolo interpolated per sample in between.
//
// Voices. A note-on takes a voice from a fixed pool. When Polyphony voices are
// already playing, the quietest released voice is stolen, else the oldest; a
// stolen or stopped voice fades out over KILL_FADE_SEC rather than cutting
// off, so nothing clicks. Fading voices do not count towards Polyphony. An
// instrument can also limit its own polyphony, or play mono (each note
// retriggers the one voice) or legato (overlapping notes glide without
// retriggering); both keep a stack of held notes, so releasing the top note
// returns to the one held under it.
//
// Levels. Every oscillator peaks at +-1. A voice's gain is the instrument gain
// (dB) times its velocity curve times its envelope, panned at constant power
// (-3 dB in the centre). The master chain applies the master gain, then the
// limiter, which keeps every sample at or below the ceiling (-1 dBFS by
// default) and leaves audio below it untouched. The limiter delays the output
// by Latency frames.
//
// Music. The engine keeps the tempo map (AudioMusic.pas) and plays patterns
// itself: each active player turns its pattern's notes into note-on events
// just before the block they fall in, at the sample their beat lands on under
// the tempo map at that moment. A pattern keeps perfect time however busy the
// script is, and a tempo change moves every note not yet played. Pattern
// voices get negative ids (the script's are positive) that carry the player's
// slot, so stopping a player can take back its notes not yet started.

interface

{$Q-}{$R-}

uses
  AudioDsp, AudioMusic, AudioEffects;

const
  MAX_VOICES        = 256;
  DEFAULT_POLYPHONY = 64;
  MAX_POLYPHONY     = 192;
  MAX_INSTRUMENTS   = 1024;
  RENDER_BLOCK      = 128;
  CONTROL_BLOCK     = 16;        // samples between modulation updates
  LIMITER_LOOKAHEAD_SEC = 0.0015;
  LIMITER_RELEASE_SEC   = 0.080;
  DEFAULT_CEILING_DB    = -1.0;
  // An event time meaning "as soon as possible": the start of the next block
  // rendered after the event arrives. Never counted as late.
  TIME_NOW = -1;

  MAX_OSC_SPECS = 3;
  MAX_UNISON    = 7;
  MAX_VOICE_OSC = MAX_OSC_SPECS * MAX_UNISON;
  FM_OPS        = 4;
  FM_ALGORITHMS = 8;
  LFO_COUNT     = 2;
  MONO_STACK    = 16;
  MAX_PLAYERS   = 256;       // patterns playing at once
  MAX_BUSES     = 16;        // 0 is the master bus
  MAX_BUS_FX    = 8;         // effects on one bus
  MAX_EFFECTS   = 64;        // effect ids 1 .. MAX_EFFECTS
  MAX_SENDS     = 4;         // sends from one instrument
  MASTER_BUS    = 0;
  STRING_BUF    = 4096;      // a plucked string's delay line (power of two)
type
  TInstrumentKind = (ikSubtractive, ikFm, ikPluck);
  TVoiceMode = (vmPoly, vmMono, vmLegato);

  TEnvSpec = record
    Attack, Decay, Sustain, Release: Double;
  end;

  TOscSpec = record
    Wave: TWaveform;
    Width: Double;
    GainDb: Double;
    Semis: Double;          // octave * 12 + semitones
    DetuneCents: Double;
  end;

  TLfoSpec = record
    Wave: TLfoWave;
    Rate, Delay, Fade: Double;   // Hz, seconds, seconds
    PitchCents: Double;          // vibrato depth
    CutoffOct: Double;           // filter sweep depth, octaves
    GainDb: Double;              // tremolo depth: dips by this much
    PanAmount: Double;           // auto-pan depth, 0 .. 1
  end;

  TFmOpSpec = record
    Ratio: Double;               // of the note frequency
    FixedHz: Double;             // > 0: a fixed frequency instead
    DetuneCents: Double;
    Level: Double;               // 0 .. 1 (output, or modulation depth)
    Velocity: Double;            // 0 .. 1: how much velocity scales Level
    Env: TEnvSpec;
  end;

  TInstrument = record
    Kind: TInstrumentKind;
    // A single oscillator, used when OscCount = 0 (the simple settings).
    Wave: TWaveform;
    Width: Double;
    DetuneCents: Double;
    OscCount: Integer;
    Osc: array[0..MAX_OSC_SPECS - 1] of TOscSpec;
    Unison: Integer;             // 1 .. 7 copies of each oscillator
    UnisonDetune: Double;        // cents between the outermost copies
    UnisonWidth: Double;         // stereo spread of the copies, 0 .. 1
    // Amplitude envelope.
    Attack, Decay: Double;
    Sustain: Double;
    Release: Double;
    GainDb: Double;
    Pan: Double;
    VelocitySens: Double;        // 0: velocity ignored .. 1: level = velocity^2
    // Filter.
    Filter: TFilterMode;
    Cutoff: Double;              // Hz
    Resonance: Double;           // 0 .. 1
    KeyTrack: Double;            // 0 .. 1: cutoff follows the pitch
    FilterEnvOct: Double;        // envelope depth, octaves (may be negative)
    FilterVelOct: Double;        // velocity 1 opens the cutoff this many octaves
    FilterEnv: TEnvSpec;
    Lfo: array[0..LFO_COUNT - 1] of TLfoSpec;
    // Voice handling.
    Mode: TVoiceMode;
    Glide: Double;               // seconds, mono/legato
    Polyphony: Integer;          // 0: only the engine's limit
    // FM.
    FmAlgorithm: Integer;        // 0 .. 7
    FmFeedback: Double;          // 0 .. 1, on operator 1
    FmOps: array[0..FM_OPS - 1] of TFmOpSpec;
    // Plucked string.
    StrDecay: Double;            // seconds to fall 60 dB, for a note at 110 Hz
    StrDamping: Double;          // 0 .. 1: how much faster the highs die
    StrPick: Double;             // 0.02 .. 0.5: where along the string it is picked
    StrBright: Double;           // 0 .. 1: how hard and bright the pick is
    // Mixing: the bus it plays into, and sends to other buses.
    Bus: Integer;
    SendCount: Integer;
    SendBus: array[0..MAX_SENDS - 1] of Integer;
    SendDb: array[0..MAX_SENDS - 1] of Double;
  end;

  TVoiceParam = (vpPitch, vpGain, vpPan, vpCutoff, vpMute);
  // ekBusSet: Voice is the bus; ekFxSet: Voice is the effect, Index its
  // parameter; ekSendSet: Instrument sends to bus Index at Value dB.
  TEventKind = (ekNoteOn, ekNoteOff, ekStop, ekStopAll, ekSet, ekBusSet, ekFxSet, ekSendSet);

  TAudioEvent = record
    Time: Int64;            // sample
    Seq: Int64;             // tie-break: events at one sample keep their order
    Kind: TEventKind;
    Voice: Int64;           // voice id (note-on assigns it; the caller picks it)
    Instrument: Integer;
    Pitch: Double;          // MIDI note
    Velocity: Double;       // 0 .. 1
    Param: TVoiceParam;
    Value: Double;
    RampSec: Double;
    HasGate: Boolean;       // note-on: release Gate samples after it starts
    Gate: Int64;
    Index: Integer;
  end;

  TMasterSetting = (msGain, msCeiling, msLimiter, msPolyphony, msResetPeaks);
  TCommandKind = (ckEvent, ckInstrument, ckMaster, ckTempo, ckPlayPattern, ckStopPattern, ckEffect, ckBus);

  // Everything a script can ask of the engine, as one value: the offline host
  // executes commands at once; the live host passes them to the audio thread
  // through a lock-free queue.
  TAudioCommand = record
    Kind: TCommandKind;
    Event: TAudioEvent;          // ckEvent
    InstrumentId: Integer;       // ckInstrument
    Instrument: TInstrument;
    Setting: TMasterSetting;     // ckMaster
    Value: Double;
    Beat, Bpm: Double;           // ckTempo; ckStopPattern: Beat < 0 is now
    Slot: Integer;               // ckPlayPattern, ckStopPattern
    PlayerId: Int64;
    Player: TPlayerSpec;         // ckPlayPattern
    Effect: TAudioEffect;        // ckEffect: installed as EffectId
    EffectId: Integer;
    BusId: Integer;              // ckBus
    BusChainOnly: Boolean;       // only replace the effect chain
    BusGainDb, BusPan: Double;
    BusMute: Boolean;
    BusFxCount: Integer;
    BusFx: array[0..MAX_BUS_FX - 1] of Integer;   // effect ids, in order
  end;

  TSend = record
    Bus: Integer;
    Gain: TRamp;
    G0, G1: Double;              // this block's gain at its start and end
  end;

  TRoute = record
    Bus: Integer;
    Count: Integer;
    Sends: array[0..MAX_SENDS - 1] of TSend;
  end;

  TBus = record
    Active: Boolean;
    Gain, Pan, Mute: TRamp;      // linear gain; balance -1..1; 1 open .. 0 muted
    FxCount: Integer;
    Fx: array[0..MAX_BUS_FX - 1] of TAudioEffect;
    FxId: array[0..MAX_BUS_FX - 1] of Integer;
    BufL, BufR: TDoubleArray;    // what plays into it this block
    KeyL, KeyR: TDoubleArray;    // a copy, for compressors keyed on it
    Quiet: Int64;                // samples since its input last had signal
    Peak: Double;
  end;

  TPlayer = record
    Active: Boolean;
    Id: Int64;
    Spec: TPlayerSpec;
    StopBeat: Double;            // plays no note at or after this beat
    Iter: Int64;                 // the loop being played
    Index: Integer;              // its next note
  end;

  TVoiceState = (vsFree, vsPlaying, vsKilling);

  TVoice = record
    State: TVoiceState;
    Id: Int64;
    Order: Int64;                // allocation order, for oldest-first stealing
    Instrument: Integer;
    Ins: TInstrument;            // a copy: redefining it never disturbs this note
    Velocity: Double;
    // Subtractive sources.
    NumOsc: Integer;
    Osc: array[0..MAX_VOICE_OSC - 1] of TOscillator;
    OscPitch: array[0..MAX_VOICE_OSC - 1] of Double;   // semitones from the note
    OscGainL, OscGainR: array[0..MAX_VOICE_OSC - 1] of Double;
    Stereo: Boolean;             // the sources are spread: two filters
    // FM sources.
    OpPhase, OpInc, OpLevel: array[0..FM_OPS - 1] of Double;
    OpEnv: array[0..FM_OPS - 1] of TEnvelope;
    Fb1, Fb2: Double;
    // Plucked string: its delay line is FStrings[StrBuf].
    StrBuf: Integer;
    StrW: Integer;               // write position
    StrD, StrDTarget: Double;    // read distance, samples (glides per sample)
    StrG, StrA, StrLp: Double;   // loop gain, loop lowpass coefficient and state
    StrQuiet: Integer;           // samples the string has been silent
    // Shared.
    Env: TEnvelope;
    FilterEnv: TEnvelope;
    FilterL, FilterR: TSvf;
    Lfo: array[0..LFO_COUNT - 1] of TLfo;
    LfoOn: array[0..LFO_COUNT - 1] of Boolean;
    Pitch: TRamp;                // the note, semitones (glides ramp it)
    Gain: TRamp;                 // linear, set by auSet "gain"
    Pan: TRamp;
    CutoffLog: TRamp;            // log2 of the base cutoff in Hz
    Trem: Double;                // tremolo gain at the end of the last block
    LastP, LastPan: Double;      // pitch and pan last applied (skip unchanged)
    PanL, PanR: Double;
    Amp: Double;                 // instrument gain * velocity curve
    Kill: TRamp;                 // 1 -> 0 while fading out
  end;

  TMonoState = record
    Slot: Integer;               // the instrument's voice, or -1
    Count: Integer;
    Ids: array[0..MONO_STACK - 1] of Int64;
    Pitches: array[0..MONO_STACK - 1] of Double;
    Vels: array[0..MONO_STACK - 1] of Double;
  end;

  TAudioStats = record
    ActiveVoices: Integer;  // playing (not fading)
    PeakVoices: Integer;
    VoicesStolen: Int64;
    HardSteals: Int64;      // pool exhausted: a fading voice was cut
    LateEvents: Int64;
    PendingEvents: Integer;
    BadSamples: Int64;      // NaN/Inf caught before the master bus
    LimiterMinGain: Double; // lowest limiter gain since the last ResetPeaks
    Players: Integer;       // patterns playing
    BusPeak: array[0..MAX_BUSES - 1] of Single;   // peak meters, decaying (0: master output)
    FxMeter: array[0..MAX_EFFECTS] of Single;     // compressors: gain reduction, dB
  end;

  TAudioEngine = class
  private
    FSampleRate: Integer;
    FPosition: Int64;
    FSeq: Int64;
    FAllocOrder: Int64;
    FInstruments: array of TInstrument;
    FDefined: array of Boolean;
    FMono: array of TMonoState;
    FVoices: array[0..MAX_VOICES - 1] of TVoice;
    FHeap: array of TAudioEvent;
    FHeapCount: Integer;
    FPolyphony: Integer;
    FMixL, FMixR: array[0..RENDER_BLOCK - 1] of Double;
    FBufL, FBufR, FTmp, FEnvBuf: array[0..CONTROL_BLOCK - 1] of Double;
    FOpEnvBuf: array[0..FM_OPS - 1, 0..CONTROL_BLOCK - 1] of Double;
    FMasterGain, FMasterTarget, FMasterCoef, FMasterDb: Double;
    FLimiter: TLimiter;
    FLimiterOn: Boolean;
    FStats: TAudioStats;
    FTempo: TTempoMap;
    FPlayers: array[0..MAX_PLAYERS - 1] of TPlayer;
    FPatternNotes: Int64;
    FRoutes: array of TRoute;
    FBuses: array[0..MAX_BUSES - 1] of TBus;
    FEffects: array[0..MAX_EFFECTS] of TAudioEffect;
    FVoiceL, FVoiceR: TDoubleArray;
    FDstL, FDstR: PDoubleArray;  // where RenderVoice mixes to
    FMasterPeak: Double;
    FStrings: array[0..MAX_VOICES - 1] of TArray<Double>;   // STRING_BUF each
    FExc: array[0..STRING_BUF - 1] of Double;
    procedure Excite(var V: TVoice; NotePitch, Velocity: Double; Add: Boolean);
    procedure MixBuses(N: Integer);    procedure SiftDown(i: Integer);
    procedure PurgePlayerNotes(Slot: Integer; FromSample: Int64);
    procedure StopPlayer(Slot: Integer; AtBeat: Double);
    procedure EmitPlayer(Slot: Integer; Horizon: Int64);
    procedure SetTempo(Beat, Bpm: Double);
    function HeapLess(const A, B: TAudioEvent): Boolean; inline;
    procedure HeapPush(const E: TAudioEvent);
    procedure HeapPop(out E: TAudioEvent);
    procedure Apply(const E: TAudioEvent);
    function FindVoice(Id: Int64): Integer;
    function AllocateVoice: Integer;
    procedure LimitInstrument(Instrument, Limit: Integer);
    procedure StartKill(var V: TVoice);
    procedure StartVoice(Slot: Integer; const E: TAudioEvent; NotePitch, NoteVelocity: Double);
    procedure Retarget(var V: TVoice; NewId: Int64; Pitch, Velocity: Double; Retrigger: Boolean);
    procedure NoteOn(const E: TAudioEvent);
    procedure NoteOff(Id: Int64);
    procedure MonoNoteOn(const E: TAudioEvent);
    function MonoNoteOff(Id: Int64): Boolean;
    procedure SetVelocity(var V: TVoice; Velocity: Double);
    procedure UpdatePitch(var V: TVoice; P: Double);
    procedure RenderVoice(var V: TVoice; Frames: Integer);
    procedure RenderSources(var V: TVoice; N: Integer);
    function SecToSamples(Sec: Double): Integer;
  public
    constructor Create(SampleRate: Integer);
    procedure DefineInstrument(Id: Integer; const Instrument: TInstrument);
    function InstrumentDefined(Id: Integer): Boolean;
    // Queues an event; Seq is assigned here. Time TIME_NOW (or any negative
    // time) means the current position.
    procedure Schedule(E: TAudioEvent);
    procedure Execute(const C: TAudioCommand);
    // Renders Frames stereo frames (2*Frames Singles) and advances Position.
    procedure Render(Output: PSingle; Frames: Integer);
    procedure SetMasterGainDb(Db: Double);
    procedure SetCeilingDb(Db: Double);
    procedure SetLimiterEnabled(On: Boolean);
    procedure SetPolyphony(N: Integer);
    function Stats: TAudioStats;
    procedure ResetPeaks;
    function Latency: Integer;
    // Beats on the engine's tempo map (tests and the offline host read it).
    function BeatToSample(Beat: Double): Double;
    function SampleToBeat(Sample: Double): Double;
    property SampleRate: Integer read FSampleRate;
    property Position: Int64 read FPosition;
    property Polyphony: Integer read FPolyphony;
    property MasterGainDb: Double read FMasterDb;
  end;

function DefaultInstrument: TInstrument;
function DefaultEnv(Attack, Decay, Sustain, Release: Double): TEnvSpec;

const
  // FM connections, in YM2151 (OPM) order: operator 1 (index 0) has the
  // feedback. FM_ROUTE[a][j][k]: operator j modulates operator k; only lower
  // operators modulate higher ones, so they can be computed in order.
  //   0: 1 > 2 > 3 > 4                 4: (1 > 2) + (3 > 4)
  //   1: (1 + 2) > 3 > 4               5: 1 > (2, 3, 4)
  //   2: (1 + (2 > 3)) > 4             6: (1 > 2) + 3 + 4
  //   3: ((1 > 2) + 3) > 4             7: 1 + 2 + 3 + 4
  FM_ROUTE: array[0..FM_ALGORITHMS - 1, 0..FM_OPS - 1, 0..FM_OPS - 1] of Byte = (
    ((0,1,0,0), (0,0,1,0), (0,0,0,1), (0,0,0,0)),
    ((0,0,1,0), (0,0,1,0), (0,0,0,1), (0,0,0,0)),
    ((0,0,0,1), (0,0,1,0), (0,0,0,1), (0,0,0,0)),
    ((0,1,0,0), (0,0,0,1), (0,0,0,1), (0,0,0,0)),
    ((0,1,0,0), (0,0,0,0), (0,0,0,1), (0,0,0,0)),
    ((0,1,1,1), (0,0,0,0), (0,0,0,0), (0,0,0,0)),
    ((0,1,0,0), (0,0,0,0), (0,0,0,0), (0,0,0,0)),
    ((0,0,0,0), (0,0,0,0), (0,0,0,0), (0,0,0,0)));
  // Operators heard (the rest only modulate).
  FM_CARRIER: array[0..FM_ALGORITHMS - 1, 0..FM_OPS - 1] of Byte = (
    (0,0,0,1), (0,0,0,1), (0,0,0,1), (0,0,0,1),
    (0,1,0,1), (0,1,1,1), (0,1,1,1), (1,1,1,1));

implementation

{$WARN SYMBOL_PLATFORM OFF}   // Get/SetMXCSR: this unit is Win64 only

uses
  System.Math;

type
  TStringLine = array[0..STRING_BUF - 1] of Double;
  PStringLine = ^TStringLine;

const
  FM_MOD_CYCLES = 1.0;    // a full-level modulator deviates the phase by 1 cycle
  FM_FB_CYCLES  = 0.5;    // full feedback: half a cycle

function DefaultEnv(Attack, Decay, Sustain, Release: Double): TEnvSpec;
begin
  Result.Attack := Attack;
  Result.Decay := Decay;
  Result.Sustain := Sustain;
  Result.Release := Release;
end;

function DefaultInstrument: TInstrument;
var
  i: Integer;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.Kind := ikSubtractive;
  Result.Wave := wfSine;
  Result.Width := 0.25;
  Result.OscCount := 0;
  for i := 0 to MAX_OSC_SPECS - 1 do
  begin
    Result.Osc[i].Wave := wfSaw;
    Result.Osc[i].Width := 0.5;
  end;
  Result.Unison := 1;
  Result.UnisonDetune := 20;
  Result.UnisonWidth := 0.6;
  Result.Attack := 0.005;
  Result.Decay := 0.1;
  Result.Sustain := 0.8;
  Result.Release := 0.2;
  Result.GainDb := -12;
  Result.VelocitySens := 1;
  Result.Filter := fmOff;
  Result.Cutoff := 20000;
  Result.FilterEnv := DefaultEnv(0.005, 0.3, 0, 0.3);
  for i := 0 to LFO_COUNT - 1 do
  begin
    Result.Lfo[i].Wave := lwSine;
    Result.Lfo[i].Rate := 5;
  end;
  Result.Mode := vmPoly;
  for i := 0 to FM_OPS - 1 do
  begin
    Result.FmOps[i].Ratio := 1;
    Result.FmOps[i].Level := 1;
    Result.FmOps[i].Env := DefaultEnv(0.001, 0, 1, 0.2);
  end;
  Result.StrDecay := 4;
  Result.StrDamping := 0.35;
  Result.StrPick := 0.14;
  Result.StrBright := 0.6;
end;

{ TAudioEngine }

constructor TAudioEngine.Create(SampleRate: Integer);
var
  i: Integer;
begin
  inherited Create;
  EnsureWavetables;   // never on the render path
  FSampleRate := SampleRate;
  FPolyphony := DEFAULT_POLYPHONY;
  FTempo.Init(SampleRate);
  // Sized up front so the render thread does not allocate in normal use.
  SetLength(FHeap, 16384);
  SetLength(FInstruments, MAX_INSTRUMENTS);
  SetLength(FDefined, MAX_INSTRUMENTS);
  SetLength(FMono, MAX_INSTRUMENTS);
  SetLength(FRoutes, MAX_INSTRUMENTS);
  FBuses[MASTER_BUS].Active := True;
  for i := 0 to MAX_INSTRUMENTS - 1 do
    FMono[i].Slot := -1;
  for i := 0 to MAX_VOICES - 1 do
  begin
    FVoices[i].State := vsFree;
    SetLength(FStrings[i], STRING_BUF);
  end;
  FMasterGain := 1;
  FMasterTarget := 1;
  FMasterDb := 0;
  FMasterCoef := 1 - Exp(-1 / (0.010 * SampleRate));
  FLimiter.Init(SampleRate, LIMITER_LOOKAHEAD_SEC, LIMITER_RELEASE_SEC, DEFAULT_CEILING_DB);
  FLimiterOn := True;
  FStats.LimiterMinGain := 1;
end;

function TAudioEngine.SecToSamples(Sec: Double): Integer;
begin
  if (not IsFiniteNum(Sec)) or (Sec <= 0) then Exit(0);
  if Sec > 3600 then Sec := 3600;
  Result := Round(Sec * FSampleRate);
end;

function Finite(X, Default: Double): Double;
begin
  if IsFiniteNum(X) then Result := X else Result := Default;
end;

function SanitizeEnv(const E, D: TEnvSpec): TEnvSpec;
begin
  Result.Attack := Clamp(Finite(E.Attack, D.Attack), 0, 60);
  Result.Decay := Clamp(Finite(E.Decay, D.Decay), 0, 60);
  Result.Sustain := Clamp(Finite(E.Sustain, D.Sustain), 0, 1);
  Result.Release := Clamp(Finite(E.Release, D.Release), 0, 60);
end;

function SanitizeInstrument(const I: TInstrument): TInstrument;
var
  D: TInstrument;
  k: Integer;
begin
  D := DefaultInstrument;
  Result := I;
  if not (I.Kind in [Low(TInstrumentKind)..High(TInstrumentKind)]) then Result.Kind := ikSubtractive;
  if not (I.Wave in [Low(TWaveform)..High(TWaveform)]) then Result.Wave := wfSine;
  Result.Width := Clamp(Finite(I.Width, D.Width), 0.01, 0.99);
  Result.DetuneCents := Clamp(Finite(I.DetuneCents, 0), -4800, 4800);
  Result.OscCount := Max(0, Min(MAX_OSC_SPECS, I.OscCount));
  for k := 0 to MAX_OSC_SPECS - 1 do
  begin
    if not (I.Osc[k].Wave in [Low(TWaveform)..High(TWaveform)]) then Result.Osc[k].Wave := wfSaw;
    Result.Osc[k].Width := Clamp(Finite(I.Osc[k].Width, 0.5), 0.01, 0.99);
    Result.Osc[k].GainDb := Clamp(Finite(I.Osc[k].GainDb, 0), -120, 24);
    Result.Osc[k].Semis := Clamp(Finite(I.Osc[k].Semis, 0), -48, 48);
    Result.Osc[k].DetuneCents := Clamp(Finite(I.Osc[k].DetuneCents, 0), -4800, 4800);
  end;
  Result.Unison := Max(1, Min(MAX_UNISON, I.Unison));
  Result.UnisonDetune := Clamp(Finite(I.UnisonDetune, D.UnisonDetune), 0, 1200);
  Result.UnisonWidth := Clamp(Finite(I.UnisonWidth, D.UnisonWidth), 0, 1);
  Result.Attack := Clamp(Finite(I.Attack, D.Attack), 0, 60);
  Result.Decay := Clamp(Finite(I.Decay, D.Decay), 0, 60);
  Result.Sustain := Clamp(Finite(I.Sustain, D.Sustain), 0, 1);
  Result.Release := Clamp(Finite(I.Release, D.Release), 0, 60);
  Result.GainDb := Clamp(Finite(I.GainDb, D.GainDb), -120, 24);
  Result.Pan := Clamp(Finite(I.Pan, 0), -1, 1);
  Result.VelocitySens := Clamp(Finite(I.VelocitySens, 1), 0, 1);
  if not (I.Filter in [Low(TFilterMode)..High(TFilterMode)]) then Result.Filter := fmOff;
  Result.Cutoff := Clamp(Finite(I.Cutoff, 20000), 10, 24000);
  Result.Resonance := Clamp(Finite(I.Resonance, 0), 0, 1);
  Result.KeyTrack := Clamp(Finite(I.KeyTrack, 0), 0, 1);
  Result.FilterEnvOct := Clamp(Finite(I.FilterEnvOct, 0), -10, 10);
  Result.FilterVelOct := Clamp(Finite(I.FilterVelOct, 0), -10, 10);
  Result.FilterEnv := SanitizeEnv(I.FilterEnv, D.FilterEnv);
  for k := 0 to LFO_COUNT - 1 do
  begin
    if not (I.Lfo[k].Wave in [Low(TLfoWave)..High(TLfoWave)]) then Result.Lfo[k].Wave := lwSine;
    Result.Lfo[k].Rate := Clamp(Finite(I.Lfo[k].Rate, 5), 0, 200);
    Result.Lfo[k].Delay := Clamp(Finite(I.Lfo[k].Delay, 0), 0, 60);
    Result.Lfo[k].Fade := Clamp(Finite(I.Lfo[k].Fade, 0), 0, 60);
    Result.Lfo[k].PitchCents := Clamp(Finite(I.Lfo[k].PitchCents, 0), -4800, 4800);
    Result.Lfo[k].CutoffOct := Clamp(Finite(I.Lfo[k].CutoffOct, 0), -10, 10);
    Result.Lfo[k].GainDb := Clamp(Finite(I.Lfo[k].GainDb, 0), 0, 120);
    Result.Lfo[k].PanAmount := Clamp(Finite(I.Lfo[k].PanAmount, 0), 0, 1);
  end;
  if not (I.Mode in [Low(TVoiceMode)..High(TVoiceMode)]) then Result.Mode := vmPoly;
  Result.Glide := Clamp(Finite(I.Glide, 0), 0, 10);
  Result.Polyphony := Max(0, Min(MAX_POLYPHONY, I.Polyphony));
  Result.FmAlgorithm := Max(0, Min(FM_ALGORITHMS - 1, I.FmAlgorithm));
  Result.FmFeedback := Clamp(Finite(I.FmFeedback, 0), 0, 1);
  for k := 0 to FM_OPS - 1 do
  begin
    Result.FmOps[k].Ratio := Clamp(Finite(I.FmOps[k].Ratio, 1), 0, 64);
    Result.FmOps[k].FixedHz := Clamp(Finite(I.FmOps[k].FixedHz, 0), 0, 20000);
    Result.FmOps[k].DetuneCents := Clamp(Finite(I.FmOps[k].DetuneCents, 0), -1200, 1200);
    Result.FmOps[k].Level := Clamp(Finite(I.FmOps[k].Level, 1), 0, 1);
    Result.FmOps[k].Velocity := Clamp(Finite(I.FmOps[k].Velocity, 0), 0, 1);
    Result.FmOps[k].Env := SanitizeEnv(I.FmOps[k].Env, D.FmOps[k].Env);
  end;
  Result.StrDecay := Clamp(Finite(I.StrDecay, D.StrDecay), 0.05, 60);
  Result.StrDamping := Clamp(Finite(I.StrDamping, D.StrDamping), 0, 1);
  Result.StrPick := Clamp(Finite(I.StrPick, D.StrPick), 0.02, 0.5);
  Result.StrBright := Clamp(Finite(I.StrBright, D.StrBright), 0, 1);
  Result.Bus := Max(0, Min(MAX_BUSES - 1, I.Bus));
  Result.SendCount := Max(0, Min(MAX_SENDS, I.SendCount));
  for k := 0 to MAX_SENDS - 1 do
  begin
    Result.SendBus[k] := Max(1, Min(MAX_BUSES - 1, I.SendBus[k]));
    Result.SendDb[k] := Clamp(Finite(I.SendDb[k], -120), -120, 24);
  end;
end;

// Pitches outside this range are inaudible or above Nyquist anyway.
function SanitizePitch(P: Double): Double;
begin
  Result := Clamp(Finite(P, 60), -60, 200);
end;

procedure TAudioEngine.DefineInstrument(Id: Integer; const Instrument: TInstrument);
var
  k: Integer;
begin
  if (Id < 0) or (Id >= MAX_INSTRUMENTS) then Exit;
  FInstruments[Id] := SanitizeInstrument(Instrument);
  FDefined[Id] := True;
  with FRoutes[Id] do
  begin
    Bus := FInstruments[Id].Bus;
    Count := FInstruments[Id].SendCount;
    for k := 0 to Count - 1 do
    begin
      Sends[k].Bus := FInstruments[Id].SendBus[k];
      Sends[k].Gain.SetNow(DbToGain(FInstruments[Id].SendDb[k]));
    end;
  end;
end;

function TAudioEngine.InstrumentDefined(Id: Integer): Boolean;
begin
  Result := (Id >= 0) and (Id < Length(FDefined)) and FDefined[Id];
end;

function TAudioEngine.HeapLess(const A, B: TAudioEvent): Boolean;
begin
  Result := (A.Time < B.Time) or ((A.Time = B.Time) and (A.Seq < B.Seq));
end;

procedure TAudioEngine.HeapPush(const E: TAudioEvent);
var
  i, Parent: Integer;
  T: TAudioEvent;
begin
  if FHeapCount = Length(FHeap) then SetLength(FHeap, FHeapCount * 2);
  i := FHeapCount;
  FHeap[i] := E;
  Inc(FHeapCount);
  while i > 0 do
  begin
    Parent := (i - 1) div 2;
    if not HeapLess(FHeap[i], FHeap[Parent]) then Break;
    T := FHeap[i]; FHeap[i] := FHeap[Parent]; FHeap[Parent] := T;
    i := Parent;
  end;
end;

procedure TAudioEngine.HeapPop(out E: TAudioEvent);
var
  i, C, Smallest: Integer;
  T: TAudioEvent;
begin
  E := FHeap[0];
  Dec(FHeapCount);
  if FHeapCount = 0 then Exit;
  FHeap[0] := FHeap[FHeapCount];
  i := 0;
  while True do
  begin
    Smallest := i;
    C := 2 * i + 1;
    if (C < FHeapCount) and HeapLess(FHeap[C], FHeap[Smallest]) then Smallest := C;
    Inc(C);
    if (C < FHeapCount) and HeapLess(FHeap[C], FHeap[Smallest]) then Smallest := C;
    if Smallest = i then Break;
    T := FHeap[i]; FHeap[i] := FHeap[Smallest]; FHeap[Smallest] := T;
    i := Smallest;
  end;
end;

procedure TAudioEngine.Schedule(E: TAudioEvent);
begin
  if E.Time < 0 then
    E.Time := FPosition
  else if E.Time < FPosition then
  begin
    E.Time := FPosition;
    Inc(FStats.LateEvents);
  end;
  E.Seq := FSeq;
  Inc(FSeq);
  HeapPush(E);
end;

// ---- music: tempo and pattern players ------------------------------------------

function TAudioEngine.BeatToSample(Beat: Double): Double;
begin
  Result := FTempo.BeatToSample(Beat);
end;

function TAudioEngine.SampleToBeat(Sample: Double): Double;
begin
  Result := FTempo.SampleToBeat(Sample);
end;

procedure TAudioEngine.SetTempo(Beat, Bpm: Double);
begin
  if not (IsFiniteNum(Beat) and IsFiniteNum(Bpm)) then Exit;
  // Segments wholly in the past no longer matter; drop them before the map
  // fills (the script side limits how many changes can wait ahead).
  if FTempo.Count > MAX_TEMPO_SEGMENTS div 2 then FTempo.Forget(FPosition);
  if not FTempo.SetTempo(Beat, Bpm) then
  begin
    FTempo.Forget(FPosition);
    FTempo.SetTempo(Beat, Bpm);
  end;
end;

// Pattern voice ids: -1 - (serial * 256 + slot).
function PatternVoiceSlot(Voice: Int64): Integer; inline;
begin
  Result := (-1 - Voice) and (MAX_PLAYERS - 1);
end;

procedure TAudioEngine.SiftDown(i: Integer);
var
  C, Smallest: Integer;
  T: TAudioEvent;
begin
  repeat
    Smallest := i;
    C := 2 * i + 1;
    if (C < FHeapCount) and HeapLess(FHeap[C], FHeap[Smallest]) then Smallest := C;
    Inc(C);
    if (C < FHeapCount) and HeapLess(FHeap[C], FHeap[Smallest]) then Smallest := C;
    if Smallest = i then Exit;
    T := FHeap[i]; FHeap[i] := FHeap[Smallest]; FHeap[Smallest] := T;
    i := Smallest;
  until False;
end;

// Takes back the notes of player Slot (-1: every player) that have not
// started by FromSample. Their gate note-offs, scheduled only once a note
// starts, never exist.
procedure TAudioEngine.PurgePlayerNotes(Slot: Integer; FromSample: Int64);
var
  i, Kept: Integer;
  Removed: Boolean;
begin
  Kept := 0;
  Removed := False;
  for i := 0 to FHeapCount - 1 do
    if (FHeap[i].Kind = ekNoteOn) and (FHeap[i].Voice < 0) and (FHeap[i].Time >= FromSample) and
       ((Slot < 0) or (PatternVoiceSlot(FHeap[i].Voice) = Slot)) then
      Removed := True
    else
    begin
      FHeap[Kept] := FHeap[i];
      Inc(Kept);
    end;
  if not Removed then Exit;
  FHeapCount := Kept;
  for i := FHeapCount div 2 - 1 downto 0 do SiftDown(i);
end;

procedure TAudioEngine.StopPlayer(Slot: Integer; AtBeat: Double);
begin
  with FPlayers[Slot] do
  begin
    if not Active then Exit;
    if AtBeat < StopBeat then StopBeat := AtBeat;
    PurgePlayerNotes(Slot, Round(FTempo.BeatToSample(StopBeat)));
  end;
end;

// Schedules player Slot's notes that start before Horizon.
procedure TAudioEngine.EmitPlayer(Slot: Integer; Horizon: Int64);
var
  Pat: TPatternData;
  LoopStart, B: Double;
  T, Ends: Int64;
  E: TAudioEvent;
  Ins: Integer;
begin
  with FPlayers[Slot] do
  begin
    Pat := Spec.Pattern;
    repeat
      if (Spec.Repeats > 0) and (Iter >= Spec.Repeats) then begin Active := False; Exit; end;
      LoopStart := Spec.StartBeat + Iter * Pat.Length;
      if LoopStart >= StopBeat then begin Active := False; Exit; end;
      if Index >= Length(Pat.Notes) then
      begin
        // This loop is done: move on once the next one is near.
        if FTempo.BeatToSample(LoopStart + Pat.Length) >= Horizon then Exit;
        Inc(Iter);
        Index := 0;
        Continue;
      end;
      B := LoopStart + Pat.Notes[Index].Beat;
      if B >= StopBeat then begin Active := False; Exit; end;
      T := Round(FTempo.BeatToSample(B));
      if T >= Horizon then Exit;
      Ends := Round(FTempo.BeatToSample(B + Pat.Notes[Index].Length));
      Ins := Pat.Notes[Index].Instrument;
      if Ins = 0 then Ins := Spec.Instrument;
      FillChar(E, SizeOf(E), 0);
      E.Kind := ekNoteOn;
      E.Time := T;
      E.Voice := -1 - ((FPatternNotes shl 8) or Slot);
      Inc(FPatternNotes);
      E.Instrument := Ins;
      E.Pitch := Pat.Notes[Index].Pitch + Spec.Transpose;
      E.Velocity := Clamp(Pat.Notes[Index].Velocity * Spec.Velocity, 0, 1);
      E.HasGate := True;
      E.Gate := Max(Int64(1), Ends - T);
      Schedule(E);
      Inc(Index);
    until False;
  end;
end;

procedure TAudioEngine.Execute(const C: TAudioCommand);
var
  i: Integer;
begin
  case C.Kind of
    ckEvent: Schedule(C.Event);
    ckInstrument: DefineInstrument(C.InstrumentId, C.Instrument);
    ckMaster:
      case C.Setting of
        msGain: SetMasterGainDb(C.Value);
        msCeiling: SetCeilingDb(C.Value);
        msLimiter: SetLimiterEnabled(C.Value <> 0);
        msPolyphony: SetPolyphony(Round(Clamp(C.Value, 1, MAX_POLYPHONY)));
        msResetPeaks: ResetPeaks;
      end;
    ckTempo: SetTempo(C.Beat, C.Bpm);
    ckEffect:
      if (C.EffectId >= 1) and (C.EffectId <= MAX_EFFECTS) then FEffects[C.EffectId] := C.Effect;
    ckBus:
      if (C.BusId >= 0) and (C.BusId < MAX_BUSES) then
        with FBuses[C.BusId] do
        begin
          if not C.BusChainOnly and (C.BusId <> MASTER_BUS) then
          begin
            Active := True;
            Gain.SetNow(DbToGain(Clamp(Finite(C.BusGainDb, 0), -120, 24)));
            Pan.SetNow(Clamp(Finite(C.BusPan, 0), -1, 1));
            if C.BusMute then Mute.SetNow(0) else Mute.SetNow(1);
            Quiet := 0;
          end;
          FxCount := 0;
          for i := 0 to Min(C.BusFxCount, MAX_BUS_FX) - 1 do
            if (C.BusFx[i] >= 1) and (C.BusFx[i] <= MAX_EFFECTS) and (FEffects[C.BusFx[i]] <> nil) then
            begin
              Fx[FxCount] := FEffects[C.BusFx[i]];
              FxId[FxCount] := C.BusFx[i];
              Inc(FxCount);
            end;
          Quiet := 0;
        end;
    ckPlayPattern:
      if (C.Slot >= 0) and (C.Slot < MAX_PLAYERS) and (C.Player.Pattern <> nil) and
         (C.Player.Pattern.Length > 0) then
        with FPlayers[C.Slot] do
        begin
          Active := True;
          Id := C.PlayerId;
          Spec := C.Player;
          StopBeat := Infinity;
          Iter := 0;
          Index := 0;
        end;
    ckStopPattern:
      if (C.Slot >= 0) and (C.Slot < MAX_PLAYERS) and (FPlayers[C.Slot].Id = C.PlayerId) then
        if C.Beat < 0 then
          StopPlayer(C.Slot, FTempo.SampleToBeat(FPosition))
        else
          StopPlayer(C.Slot, C.Beat);
  end;
end;

function TAudioEngine.FindVoice(Id: Int64): Integer;
var
  i: Integer;
begin
  for i := 0 to MAX_VOICES - 1 do
    if (FVoices[i].State <> vsFree) and (FVoices[i].Id = Id) then Exit(i);
  Result := -1;
end;

procedure TAudioEngine.StartKill(var V: TVoice);
begin
  if V.State <> vsPlaying then Exit;
  V.State := vsKilling;
  V.Kill.SetNow(1);
  V.Kill.RampTo(0, Max(1, SecToSamples(KILL_FADE_SEC)));
  if (V.Instrument >= 0) and (V.Instrument < MAX_INSTRUMENTS) and
     (FMono[V.Instrument].Slot >= 0) and (@FVoices[FMono[V.Instrument].Slot] = @V) then
  begin
    FMono[V.Instrument].Slot := -1;
    FMono[V.Instrument].Count := 0;
  end;
end;

// The voice to give up for a new note among those playing that match: the
// quietest released one, else the oldest. -1 if none play.
function PickVictim(const Voices: array of TVoice; Instrument: Integer): Integer;
var
  i: Integer;
  BestLevel: Double;
  BestOrder: Int64;
begin
  Result := -1;
  BestLevel := 2;
  for i := 0 to High(Voices) do
    if (Voices[i].State = vsPlaying) and ((Instrument < 0) or (Voices[i].Instrument = Instrument)) and
       (Voices[i].Env.Stage = esRelease) and (Voices[i].Env.Level < BestLevel) then
    begin
      BestLevel := Voices[i].Env.Level;
      Result := i;
    end;
  if Result >= 0 then Exit;
  BestOrder := High(Int64);
  for i := 0 to High(Voices) do
    if (Voices[i].State = vsPlaying) and ((Instrument < 0) or (Voices[i].Instrument = Instrument)) and
       (Voices[i].Order < BestOrder) then
    begin
      BestOrder := Voices[i].Order;
      Result := i;
    end;
end;

procedure TAudioEngine.LimitInstrument(Instrument, Limit: Integer);
var
  i, Playing, Victim: Integer;
begin
  if Limit <= 0 then Exit;
  Playing := 0;
  for i := 0 to MAX_VOICES - 1 do
    if (FVoices[i].State = vsPlaying) and (FVoices[i].Instrument = Instrument) then Inc(Playing);
  while Playing >= Limit do
  begin
    Victim := PickVictim(FVoices, Instrument);
    if Victim < 0 then Break;
    StartKill(FVoices[Victim]);
    Inc(FStats.VoicesStolen);
    Dec(Playing);
  end;
end;

function TAudioEngine.AllocateVoice: Integer;
var
  i, Playing, Victim: Integer;
  Lowest: Double;
begin
  Playing := 0;
  for i := 0 to MAX_VOICES - 1 do
    if FVoices[i].State = vsPlaying then Inc(Playing);

  if Playing >= FPolyphony then
  begin
    Victim := PickVictim(FVoices, -1);
    if Victim >= 0 then
    begin
      StartKill(FVoices[Victim]);
      Inc(FStats.VoicesStolen);
    end;
  end;

  for i := 0 to MAX_VOICES - 1 do
    if FVoices[i].State = vsFree then Exit(i);

  // Every slot is fading: cut the quietest one.
  Result := 0;
  Lowest := 2;
  for i := 0 to MAX_VOICES - 1 do
    if FVoices[i].Kill.Value < Lowest then
    begin
      Lowest := FVoices[i].Kill.Value;
      Result := i;
    end;
  FVoices[Result].State := vsFree;
  Inc(FStats.HardSteals);
end;

function Seeded(Id: Int64; Salt: UInt32): UInt32;
begin
  Result := UInt32(Id * 2654435761 + Salt * 40503 + 12345);
  if Result = 0 then Result := 1;
end;

procedure TAudioEngine.SetVelocity(var V: TVoice; Velocity: Double);
var
  Vel, Curve: Double;
  k: Integer;
begin
  Vel := Clamp(Velocity, 0, 1);
  V.Velocity := Vel;
  Curve := 1 - V.Ins.VelocitySens + V.Ins.VelocitySens * Vel * Vel;
  V.Amp := DbToGain(V.Ins.GainDb) * Curve;
  if V.Ins.Kind = ikFm then
    for k := 0 to FM_OPS - 1 do
      V.OpLevel[k] := V.Ins.FmOps[k].Level *
        (1 - V.Ins.FmOps[k].Velocity + V.Ins.FmOps[k].Velocity * Vel);
end;

// Sets every source's frequency for note P (semitones, LFO included).
procedure TAudioEngine.UpdatePitch(var V: TVoice; P: Double);
var
  k: Integer;
  Hz, W, A, PhaseDelay, Mag, T60, G: Double;
begin
  if V.Ins.Kind = ikPluck then
  begin
    // The loop is the delay line plus a one-pole lowpass; the lowpass delays
    // the fundamental a little too, so the line is shortened by that much.
    Hz := Clamp(MidiToHz(P), FSampleRate / (STRING_BUF - 8), FSampleRate / 3.5);
    A := V.StrA;
    W := 2 * Pi * Hz / FSampleRate;
    PhaseDelay := ArcTan2(A * Sin(W), 1 - A * Cos(W)) / W;
    V.StrDTarget := Clamp(FSampleRate / Hz - PhaseDelay, 3, STRING_BUF - 8);
    // Gain per trip round the loop for the decay time, allowing for what the
    // lowpass already takes from the fundamental. Higher notes ring shorter.
    T60 := Clamp(V.Ins.StrDecay * Sqrt(110 / Hz), 0.02, 120);
    G := Exp(-3 * Ln(10) / (T60 * Hz));
    Mag := (1 - A) / Sqrt(1 - 2 * A * Cos(W) + A * A);
    V.StrG := Min(0.99995, G / Mag);
  end
  else if V.Ins.Kind = ikFm then
  begin
    Hz := MidiToHz(P);
    for k := 0 to FM_OPS - 1 do
      with V.Ins.FmOps[k] do
        if FixedHz > 0 then
          V.OpInc[k] := Min(0.49, FixedHz / FSampleRate)
        else
          V.OpInc[k] := Min(0.49, Hz * Ratio * Exp(DetuneCents * (Ln(2) / 1200)) / FSampleRate);
  end
  else
    for k := 0 to V.NumOsc - 1 do
      V.Osc[k].SetFrequency(MidiToHz(P + V.OscPitch[k]), FSampleRate);
end;

procedure TAudioEngine.StartVoice(Slot: Integer; const E: TAudioEvent; NotePitch, NoteVelocity: Double);
var
  Specs: array[0..MAX_OSC_SPECS - 1] of TOscSpec;
  NSpecs, s, u, k, U_: Integer;
  Spread, Pos, Norm, GL, GR, G: Double;
  Rng: UInt32;
begin
  with FVoices[Slot] do
  begin
    State := vsPlaying;
    Id := E.Voice;
    Order := FAllocOrder;
    Inc(FAllocOrder);
    Instrument := E.Instrument;
    Ins := FInstruments[E.Instrument];

    if Ins.Kind = ikSubtractive then
    begin
      if Ins.OscCount = 0 then
      begin
        Specs[0].Wave := Ins.Wave;
        Specs[0].Width := Ins.Width;
        Specs[0].GainDb := 0;
        Specs[0].Semis := 0;
        Specs[0].DetuneCents := Ins.DetuneCents;
        NSpecs := 1;
      end
      else
      begin
        NSpecs := Ins.OscCount;
        for s := 0 to NSpecs - 1 do Specs[s] := Ins.Osc[s];
      end;
      U_ := Ins.Unison;
      Norm := 1 / Sqrt(U_);
      NumOsc := 0;
      Stereo := (U_ > 1) and (Ins.UnisonWidth > 0);
      Rng := Seeded(E.Voice, 7);
      for s := 0 to NSpecs - 1 do
        for u := 0 to U_ - 1 do
        begin
          k := NumOsc;
          if U_ > 1 then Pos := u / (U_ - 1) * 2 - 1 else Pos := 0;   // -1 .. 1
          Spread := Pos * Ins.UnisonDetune / 2;
          Osc[k].Init(Specs[s].Wave, Specs[s].Width, Seeded(E.Voice, k + 1));
          // Several sources: random start phases, so they do not all start in
          // step (a single one starts at phase 0, like M1 voices).
          if NSpecs * U_ > 1 then
          begin
            Rng := Rng xor (Rng shl 13); Rng := Rng xor (Rng shr 17); Rng := Rng xor (Rng shl 5);
            Osc[k].SetPhase(Rng / 4294967296.0);
          end;
          OscPitch[k] := Specs[s].Semis + (Specs[s].DetuneCents + Spread) / 100;
          G := DbToGain(Specs[s].GainDb) * Norm;
          if Stereo then
          begin
            PanGains(Pos * Ins.UnisonWidth, GL, GR);
            OscGainL[k] := G * GL;
            OscGainR[k] := G * GR;
          end
          else
          begin
            OscGainL[k] := G;
            OscGainR[k] := G;
          end;
          Inc(NumOsc);
        end;
    end
    else if Ins.Kind = ikPluck then
    begin
      NumOsc := 0;
      Stereo := False;
      StrBuf := Slot;
      FillChar(FStrings[Slot][0], STRING_BUF * SizeOf(Double), 0);
      StrW := 0;
      StrLp := 0;
      StrQuiet := 0;
      StrA := 0.82 * Ins.StrDamping;
    end
    else
    begin
      NumOsc := 0;
      Stereo := False;
      for k := 0 to FM_OPS - 1 do
      begin
        OpPhase[k] := 0;
        with Ins.FmOps[k].Env do
          OpEnv[k].Setup(Attack, Decay, Sustain, Release, FSampleRate);
        OpEnv[k].NoteOn;
      end;
      Fb1 := 0;
      Fb2 := 0;
    end;

    Env.Setup(Ins.Attack, Ins.Decay, Ins.Sustain, Ins.Release, FSampleRate);
    Env.NoteOn;
    with Ins.FilterEnv do
      FilterEnv.Setup(Attack, Decay, Sustain, Release, FSampleRate);
    FilterEnv.NoteOn;
    FilterL.Init(Ins.Filter);
    FilterR.Init(Ins.Filter);
    FilterL.SetResonance(Ins.Resonance);
    FilterR.SetResonance(Ins.Resonance);
    for k := 0 to LFO_COUNT - 1 do
    begin
      with Ins.Lfo[k] do
      begin
        LfoOn[k] := (PitchCents <> 0) or (CutoffOct <> 0) or (GainDb <> 0) or (PanAmount <> 0);
        Lfo[k].Init(Wave, Rate, Delay, Fade, FSampleRate, Seeded(E.Voice, 100 + k));
      end;
    end;
    Pitch.SetNow(SanitizePitch(NotePitch));
    Gain.SetNow(1);
    Pan.SetNow(Clamp(Ins.Pan, -1, 1));
    CutoffLog.SetNow(Log2(Ins.Cutoff));
    Trem := 1;
    Kill.SetNow(1);
    SetVelocity(FVoices[Slot], NoteVelocity);
    UpdatePitch(FVoices[Slot], Pitch.Value);
    LastP := Pitch.Value;
    LastPan := Pan.Value;
    PanGains(LastPan, PanL, PanR);
    if Ins.Kind = ikPluck then
    begin
      StrD := StrDTarget;
      Excite(FVoices[Slot], Pitch.Value, NoteVelocity, False);
    end;
  end;
end;

// Plucks a string: one period of noise, darker the softer the pick, with a
// notch comb for the pick position, written into the delay line behind the
// write point (added to what is there for a re-pluck).
procedure TAudioEngine.Excite(var V: TVoice; NotePitch, Velocity: Double; Add: Boolean);
var
  L, P, i, Mask: Integer;
  Rng: UInt32;
  Bright, B, Y, Mean, Peak: Double;
  Buf: PStringLine;
begin
  L := Round(Clamp(FSampleRate / MidiToHz(SanitizePitch(NotePitch)), 3, STRING_BUF - 8));
  Rng := Seeded(V.Id, 300);
  for i := 0 to L - 1 do
  begin
    Rng := Rng xor (Rng shl 13); Rng := Rng xor (Rng shr 17); Rng := Rng xor (Rng shl 5);
    FExc[i] := Rng / 2147483648.0 - 1;
  end;
  // Two passes of a one-pole lowpass: a soft pick is a dark one.
  Bright := Clamp(V.Ins.StrBright * (0.55 + 0.45 * Clamp(Velocity, 0, 1)), 0, 1);
  B := 0.03 + 0.97 * Bright * Bright;
  Y := 0;
  for i := 0 to L - 1 do begin Y := Y + B * (FExc[i] - Y); FExc[i] := Y; end;
  Y := 0;
  for i := 0 to L - 1 do begin Y := Y + B * (FExc[i] - Y); FExc[i] := Y; end;
  // Picking at a point along the string cancels the harmonics with a node there.
  P := Max(1, Round(V.Ins.StrPick * L));
  for i := L - 1 downto P do FExc[i] := FExc[i] - FExc[i - P];
  Mean := 0;
  for i := 0 to L - 1 do Mean := Mean + FExc[i];
  Mean := Mean / L;
  Peak := 0;
  for i := 0 to L - 1 do
  begin
    FExc[i] := FExc[i] - Mean;
    if Abs(FExc[i]) > Peak then Peak := Abs(FExc[i]);
  end;
  if Peak < 1e-9 then Exit;
  Peak := 1 / Peak;
  Mask := STRING_BUF - 1;
  Buf := PStringLine(FStrings[V.StrBuf]);
  for i := 0 to L - 1 do
    if Add then
      Buf[(V.StrW - L + i) and Mask] := Buf[(V.StrW - L + i) and Mask] + FExc[i] * Peak
    else
      Buf[(V.StrW - L + i) and Mask] := FExc[i] * Peak;
  V.StrQuiet := 0;
end;

// A mono/legato voice moves to a new note: glide (or jump) to it, and
// retrigger the envelopes when asked.
procedure TAudioEngine.Retarget(var V: TVoice; NewId: Int64; Pitch, Velocity: Double; Retrigger: Boolean);
var
  k: Integer;
begin
  V.Id := NewId;
  V.Pitch.RampTo(SanitizePitch(Pitch), SecToSamples(V.Ins.Glide));
  if Retrigger then
  begin
    SetVelocity(V, Velocity);
    V.Env.NoteOn;
    V.FilterEnv.NoteOn;
    if V.Ins.Kind = ikFm then
      for k := 0 to FM_OPS - 1 do V.OpEnv[k].NoteOn;
    // A string is picked again on top of what is still ringing.
    if V.Ins.Kind = ikPluck then Excite(V, Pitch, Velocity, True);
  end;
end;

procedure TAudioEngine.MonoNoteOn(const E: TAudioEvent);
var
  M: ^TMonoState;
  i: Integer;
  Retrig: Boolean;
begin
  M := @FMono[E.Instrument];
  // Push the note on the held stack (dropping the oldest when full).
  if M^.Count = MONO_STACK then
  begin
    for i := 0 to MONO_STACK - 2 do
    begin
      M^.Ids[i] := M^.Ids[i + 1];
      M^.Pitches[i] := M^.Pitches[i + 1];
      M^.Vels[i] := M^.Vels[i + 1];
    end;
    Dec(M^.Count);
  end;
  M^.Ids[M^.Count] := E.Voice;
  M^.Pitches[M^.Count] := E.Pitch;
  M^.Vels[M^.Count] := E.Velocity;
  Inc(M^.Count);

  if (M^.Slot >= 0) and (FVoices[M^.Slot].State = vsPlaying) and
     (FVoices[M^.Slot].Instrument = E.Instrument) then
  begin
    // Legato retriggers only when the last note had already been let go.
    Retrig := (FInstruments[E.Instrument].Mode = vmMono) or
              (FVoices[M^.Slot].Env.Stage = esRelease);
    Retarget(FVoices[M^.Slot], E.Voice, E.Pitch, E.Velocity, Retrig);
  end
  else
  begin
    M^.Slot := AllocateVoice;
    StartVoice(M^.Slot, E, E.Pitch, E.Velocity);
  end;
end;

// Returns True if Id belonged to a mono/legato instrument (handled here).
function TAudioEngine.MonoNoteOff(Id: Int64): Boolean;
var
  Inst, i, j: Integer;
  M: ^TMonoState;
  WasTop: Boolean;
  V: ^TVoice;
begin
  Result := False;
  for Inst := 0 to MAX_INSTRUMENTS - 1 do
  begin
    M := @FMono[Inst];
    if M^.Count = 0 then Continue;
    for i := M^.Count - 1 downto 0 do
      if M^.Ids[i] = Id then
      begin
        WasTop := i = M^.Count - 1;
        for j := i to M^.Count - 2 do
        begin
          M^.Ids[j] := M^.Ids[j + 1];
          M^.Pitches[j] := M^.Pitches[j + 1];
          M^.Vels[j] := M^.Vels[j + 1];
        end;
        Dec(M^.Count);
        if WasTop and (M^.Slot >= 0) and (FVoices[M^.Slot].State = vsPlaying) then
        begin
          V := @FVoices[M^.Slot];
          if M^.Count > 0 then
            // Back to the note held underneath, without retriggering.
            Retarget(V^, M^.Ids[M^.Count - 1], M^.Pitches[M^.Count - 1], M^.Vels[M^.Count - 1], False)
          else
          begin
            V^.Env.NoteOff;
            V^.FilterEnv.NoteOff;
            if V^.Ins.Kind = ikFm then
              for j := 0 to FM_OPS - 1 do V^.OpEnv[j].NoteOff;
          end;
        end;
        Exit(True);
      end;
  end;
end;

procedure TAudioEngine.NoteOn(const E: TAudioEvent);
var
  Slot, Playing, i: Integer;
  Off: TAudioEvent;
begin
  if not InstrumentDefined(E.Instrument) then Exit;
  if FInstruments[E.Instrument].Mode <> vmPoly then
    MonoNoteOn(E)
  else
  begin
    LimitInstrument(E.Instrument, FInstruments[E.Instrument].Polyphony);
    Slot := AllocateVoice;
    StartVoice(Slot, E, E.Pitch, E.Velocity);
  end;
  Playing := 0;
  for i := 0 to MAX_VOICES - 1 do
    if FVoices[i].State = vsPlaying then Inc(Playing);
  if Playing > FStats.PeakVoices then FStats.PeakVoices := Playing;
  if E.HasGate then
  begin
    FillChar(Off, SizeOf(Off), 0);
    Off.Kind := ekNoteOff;
    Off.Voice := E.Voice;
    Off.Time := FPosition + Max(Int64(0), E.Gate);
    Schedule(Off);
  end;
end;

procedure TAudioEngine.NoteOff(Id: Int64);
var
  i, k: Integer;
begin
  if MonoNoteOff(Id) then Exit;
  i := FindVoice(Id);
  if (i < 0) or (FVoices[i].State <> vsPlaying) then Exit;
  with FVoices[i] do
  begin
    Env.NoteOff;
    FilterEnv.NoteOff;
    if Ins.Kind = ikFm then
      for k := 0 to FM_OPS - 1 do OpEnv[k].NoteOff;
  end;
end;

procedure TAudioEngine.Apply(const E: TAudioEvent);
var
  i, k, Samples: Integer;
  G: Double;
begin
  case E.Kind of
    ekNoteOn:
      NoteOn(E);
    ekNoteOff:
      NoteOff(E.Voice);
    ekStop:
      begin
        i := FindVoice(E.Voice);
        if i >= 0 then StartKill(FVoices[i]);
      end;
    ekStopAll:
      begin
        for i := 0 to MAX_VOICES - 1 do
          StartKill(FVoices[i]);
        // Patterns that have started stop too; one starting from now on (the
        // script started it after this stop) plays.
        for i := 0 to MAX_PLAYERS - 1 do
          if FPlayers[i].Active and (FTempo.BeatToSample(FPlayers[i].Spec.StartBeat) < FPosition) then
            StopPlayer(i, FTempo.SampleToBeat(FPosition));
      end;
    ekSet:
      begin
        i := FindVoice(E.Voice);
        if i < 0 then Exit;
        Samples := SecToSamples(E.RampSec);
        with FVoices[i] do
          case E.Param of
            vpPitch:  Pitch.RampTo(SanitizePitch(E.Value), Samples);
            vpGain:   Gain.RampTo(DbToGain(Clamp(Finite(E.Value, 0), -120, 24)), Samples);
            vpPan:    Pan.RampTo(Clamp(E.Value, -1, 1), Samples);
            vpCutoff: CutoffLog.RampTo(Log2(Clamp(Finite(E.Value, 1000), 10, 24000)), Samples);
          end;
      end;
    ekBusSet:
      if (E.Voice > 0) and (E.Voice < MAX_BUSES) and FBuses[E.Voice].Active then
        with FBuses[E.Voice] do
        begin
          Samples := SecToSamples(E.RampSec);
          case E.Param of
            vpGain: Gain.RampTo(DbToGain(Clamp(Finite(E.Value, 0), -120, 24)), Samples);
            vpPan:  Pan.RampTo(Clamp(Finite(E.Value, 0), -1, 1), Samples);
            // Muting always takes at least 10 ms: no click.
            vpMute: if E.Value <> 0 then Mute.RampTo(0, Max(Samples, SecToSamples(0.01)))
                    else Mute.RampTo(1, Max(Samples, SecToSamples(0.01)));
          end;
        end;
    ekFxSet:
      if (E.Voice >= 1) and (E.Voice <= MAX_EFFECTS) and (FEffects[E.Voice] <> nil) then
        FEffects[E.Voice].SetParam(E.Index, E.Value, SecToSamples(E.RampSec));
    ekSendSet:
      if (E.Instrument >= 0) and (E.Instrument < MAX_INSTRUMENTS) and (E.Index > 0) and (E.Index < MAX_BUSES) then
        with FRoutes[E.Instrument] do
        begin
          k := 0;
          while (k < Count) and (Sends[k].Bus <> E.Index) do Inc(k);
          if k = Count then
          begin
            if Count = MAX_SENDS then Exit;
            Sends[k].Bus := E.Index;
            Sends[k].Gain.SetNow(0);
            Inc(Count);
          end;
          if E.Value <= -120 then G := 0 else G := DbToGain(Clamp(Finite(E.Value, -120), -120, 24));
          Sends[k].Gain.RampTo(G, SecToSamples(E.RampSec));
        end;
  end;
end;

// Sources for N (<= CONTROL_BLOCK) samples into FBufL (and FBufR if stereo).
procedure TAudioEngine.RenderSources(var V: TVoice; N: Integer);
var
  k, i, j, Alg, Carriers: Integer;
  GL, GR, Fb, Modu, S, OutSum: Double;
  Op: array[0..FM_OPS - 1] of Double;
  IsCarrier: array[0..FM_OPS - 1] of Boolean;
  Buf: PStringLine;
  W, Idx, Mask: Integer;
  D, DStep, Pos, F, X0, X1, X2, X3, C1, C2, C3, Rd, Lp, G, A: Double;
begin
  if V.Ins.Kind = ikPluck then
  begin
    // The string: read the line a period back (4-point Hermite, the distance
    // gliding per sample), through the loop lowpass and gain, and write it
    // back. What comes round is the output.
    Buf := PStringLine(FStrings[V.StrBuf]);
    Mask := STRING_BUF - 1;
    W := V.StrW;
    D := V.StrD;
    DStep := (V.StrDTarget - D) / N;
    Lp := V.StrLp;
    G := V.StrG;
    A := V.StrA;
    for i := 0 to N - 1 do
    begin
      D := D + DStep;
      Pos := W - D;
      Idx := Floor(Pos);
      F := Pos - Idx;
      X0 := Buf[(Idx - 1) and Mask];
      X1 := Buf[Idx and Mask];
      X2 := Buf[(Idx + 1) and Mask];
      X3 := Buf[(Idx + 2) and Mask];
      C1 := 0.5 * (X2 - X0);
      C2 := X0 - 2.5 * X1 + 2 * X2 - 0.5 * X3;
      C3 := 0.5 * (X3 - X0) + 1.5 * (X1 - X2);
      Rd := ((C3 * F + C2) * F + C1) * F + X1;
      Lp := (1 - A) * Rd + A * Lp;
      S := G * Lp;
      Buf[W] := S;
      W := (W + 1) and Mask;
      FBufL[i] := S;
      if Abs(S) > 1e-5 then V.StrQuiet := 0 else Inc(V.StrQuiet);
    end;
    V.StrW := W;
    V.StrD := V.StrDTarget;
    V.StrLp := Lp;
    Exit;
  end;
  if V.Ins.Kind = ikSubtractive then
  begin
    if not V.Stereo then
    begin
      // Mono: the first source straight into the buffer.
      V.Osc[0].Render(@FBufL[0], N);
      GL := V.OscGainL[0];
      if GL <> 1 then
        for i := 0 to N - 1 do FBufL[i] := FBufL[i] * GL;
      for k := 1 to V.NumOsc - 1 do
      begin
        V.Osc[k].Render(@FTmp[0], N);
        GL := V.OscGainL[k];
        for i := 0 to N - 1 do FBufL[i] := FBufL[i] + FTmp[i] * GL;
      end;
      Exit;
    end;
    for i := 0 to N - 1 do
    begin
      FBufL[i] := 0;
      FBufR[i] := 0;
    end;
    for k := 0 to V.NumOsc - 1 do
    begin
      V.Osc[k].Render(@FTmp[0], N);
      GL := V.OscGainL[k];
      if V.Stereo then
      begin
        GR := V.OscGainR[k];
        for i := 0 to N - 1 do
        begin
          FBufL[i] := FBufL[i] + FTmp[i] * GL;
          FBufR[i] := FBufR[i] + FTmp[i] * GR;
        end;
      end
      else
        for i := 0 to N - 1 do
          FBufL[i] := FBufL[i] + FTmp[i] * GL;
    end;
    Exit;
  end;

  // FM: operators in order, each modulated by the lower ones routed to it.
  Alg := V.Ins.FmAlgorithm;
  Carriers := 0;
  for k := 0 to FM_OPS - 1 do
  begin
    V.OpEnv[k].Render(@FOpEnvBuf[k, 0], N);
    IsCarrier[k] := FM_CARRIER[Alg, k] <> 0;
    // Only carriers that sound share the output: one operator alone in
    // algorithm 7 plays at full level.
    if IsCarrier[k] and (V.Ins.FmOps[k].Level > 0) then Inc(Carriers);
  end;
  if Carriers = 0 then Carriers := 1;
  Fb := V.Ins.FmFeedback * FM_FB_CYCLES;
  for i := 0 to N - 1 do
  begin
    OutSum := 0;
    for k := 0 to FM_OPS - 1 do
    begin
      Modu := 0;
      for j := 0 to k - 1 do
        if FM_ROUTE[Alg, j, k] <> 0 then Modu := Modu + Op[j];
      Modu := Modu * FM_MOD_CYCLES;
      if k = 0 then Modu := Modu + Fb * 0.5 * (V.Fb1 + V.Fb2);
      S := SineAt(V.OpPhase[k] + Modu) * V.OpLevel[k] * FOpEnvBuf[k, i];
      Op[k] := S;
      V.OpPhase[k] := V.OpPhase[k] + V.OpInc[k];
      if V.OpPhase[k] >= 1 then V.OpPhase[k] := V.OpPhase[k] - 1;
      if IsCarrier[k] then OutSum := OutSum + S;
    end;
    V.Fb2 := V.Fb1;
    V.Fb1 := Op[0];
    FBufL[i] := OutSum / Carriers;
  end;
end;

procedure TAudioEngine.RenderVoice(var V: TVoice; Frames: Integer);
var
  Pos, N, i, k, Live: Integer;
  S, G, PL, PR, P, LfoV, Cut, TremTarget, TremStep, TremV, PanV, FEnvLevel: Double;
  Killing, CarriersLive: Boolean;
begin
  Pos := 0;
  while Pos < Frames do
  begin
    N := Min(CONTROL_BLOCK, Frames - Pos);

    // ---- control rate: LFOs, pitch, filter, tremolo, pan ----
    P := V.Pitch.Value;
    Cut := V.CutoffLog.Value;
    TremTarget := 1;
    PanV := V.Pan.Value;
    for k := 0 to LFO_COUNT - 1 do
      if V.LfoOn[k] then
      begin
        LfoV := V.Lfo[k].Advance(N);
        with V.Ins.Lfo[k] do
        begin
          P := P + PitchCents * LfoV / 100;
          Cut := Cut + CutoffOct * LfoV;
          if GainDb > 0 then TremTarget := TremTarget * DbToGain(GainDb * (LfoV - 1) / 2);
          PanV := PanV + PanAmount * LfoV;
        end;
      end;
    V.Pitch.Advance(N);
    V.Pan.Advance(N);
    V.CutoffLog.Advance(N);
    if P <> V.LastP then
    begin
      UpdatePitch(V, P);
      V.LastP := P;
    end;
    PanV := Clamp(PanV, -1, 1);
    if PanV <> V.LastPan then
    begin
      PanGains(PanV, V.PanL, V.PanR);
      V.LastPan := PanV;
    end;
    PL := V.PanL;
    PR := V.PanR;
    if V.Stereo then
    begin
      // Spread sources: pan acts as a balance (centre leaves both at 1).
      PL := PL * Sqrt(2);
      PR := PR * Sqrt(2);
    end;
    PL := PL * V.Amp;
    PR := PR * V.Amp;

    RenderSources(V, N);

    if V.Ins.Filter <> fmOff then
    begin
      FEnvLevel := 0;
      for i := 0 to N - 1 do FEnvLevel := V.FilterEnv.Next;
      Cut := Cut + V.Ins.KeyTrack * (P - 60) / 12 + V.Ins.FilterEnvOct * FEnvLevel +
             V.Ins.FilterVelOct * V.Velocity;
      Cut := Power(2, Clamp(Cut, 3.3, 14.6));
      V.FilterL.SetCutoff(Cut, FSampleRate, N);
      V.FilterL.Process(@FBufL[0], N);
      if V.Stereo then
      begin
        V.FilterR.SetCutoff(Cut, FSampleRate, N);
        V.FilterR.Process(@FBufR[0], N);
      end;
    end;

    // ---- audio rate: amplitude envelope, gain, tremolo, fade ----
    Live := V.Env.Render(@FEnvBuf[0], N);
    TremV := V.Trem;
    TremStep := (TremTarget - TremV) / N;
    Killing := V.State = vsKilling;
    for i := 0 to N - 1 do
    begin
      if V.Gain.Left > 0 then G := V.Gain.Next else G := V.Gain.Value;
      TremV := TremV + TremStep;
      G := G * FEnvBuf[i] * TremV;
      if Killing then
      begin
        G := G * V.Kill.Next;
        if not V.Kill.Moving then
        begin
          V.State := vsFree;
          Exit;   // the fade's last sample is 0: nothing more to add
        end;
      end;
      S := FBufL[i] * G;
      if V.Stereo then
      begin
        FDstL[Pos + i] := FDstL[Pos + i] + S * PL;
        FDstR[Pos + i] := FDstR[Pos + i] + FBufR[i] * G * PR;
      end
      else
      begin
        FDstL[Pos + i] := FDstL[Pos + i] + S * PL;
        FDstR[Pos + i] := FDstR[Pos + i] + S * PR;
      end;
    end;
    V.Trem := TremTarget;

    if (Live < N) or (V.Env.Stage = esIdle) then
    begin
      StartKill(V);      // clears any mono slot pointing here
      V.State := vsFree;
      Exit;
    end;
    if V.Ins.Kind = ikFm then
    begin
      // An FM note is over once every operator you hear has finished.
      CarriersLive := False;
      for k := 0 to FM_OPS - 1 do
        if (FM_CARRIER[V.Ins.FmAlgorithm, k] <> 0) and (V.OpEnv[k].Stage <> esIdle) then
          CarriersLive := True;
      if not CarriersLive then
      begin
        StartKill(V);
        V.State := vsFree;
        Exit;
      end;
    end
    else if (V.Ins.Kind = ikPluck) and (V.StrQuiet > FSampleRate div 10) then
    begin
      // The string has died away (0.1 s below -100 dB).
      StartKill(V);
      V.State := vsFree;
      Exit;
    end;
    Inc(Pos, N);
  end;
end;

// One block of N samples: voices into their buses (and sends), each bus
// through its effects and fader into the master mix, then the master
// effects. Buses that have been silent for longer than their effects' tails
// are skipped.
procedure TAudioEngine.MixBuses(N: Integer);
var
  i, v, b, k, kb, Ins: Integer;
  Ctx: TFxContext;
  Tail: Int64;
  Any: Boolean;
  G, G0, Step, Pn, BL, BR, Pk, X: Double;
  DstL, DstR: PDoubleArray;
begin
  for i := 0 to N - 1 do
  begin
    FMixL[i] := 0;
    FMixR[i] := 0;
  end;
  for b := 1 to MAX_BUSES - 1 do
    if FBuses[b].Active then
      for i := 0 to N - 1 do
      begin
        FBuses[b].BufL[i] := 0;
        FBuses[b].BufR[i] := 0;
      end;
  // Send levels for this block (ramps move once per block, not per voice).
  for Ins := 0 to MAX_INSTRUMENTS - 1 do
    with FRoutes[Ins] do
      for k := 0 to Count - 1 do
      begin
        Sends[k].G0 := Sends[k].Gain.Value;
        Sends[k].Gain.Advance(N);
        Sends[k].G1 := Sends[k].Gain.Value;
      end;

  for v := 0 to MAX_VOICES - 1 do
    if FVoices[v].State <> vsFree then
    begin
      Ins := FVoices[v].Instrument;
      if (Ins < 0) or (Ins >= MAX_INSTRUMENTS) then Ins := 0;
      b := FRoutes[Ins].Bus;
      if (b > 0) and FBuses[b].Active then
      begin
        DstL := @FBuses[b].BufL;
        DstR := @FBuses[b].BufR;
      end
      else
      begin
        DstL := @FMixL;
        DstR := @FMixR;
      end;
      if FRoutes[Ins].Count = 0 then
      begin
        FDstL := DstL;
        FDstR := DstR;
        RenderVoice(FVoices[v], N);
        Continue;
      end;
      // With sends: render alone, then add to the bus and to each send.
      for i := 0 to N - 1 do
      begin
        FVoiceL[i] := 0;
        FVoiceR[i] := 0;
      end;
      FDstL := @FVoiceL;
      FDstR := @FVoiceR;
      RenderVoice(FVoices[v], N);
      for i := 0 to N - 1 do
      begin
        DstL[i] := DstL[i] + FVoiceL[i];
        DstR[i] := DstR[i] + FVoiceR[i];
      end;
      with FRoutes[Ins] do
        for k := 0 to Count - 1 do
        begin
          kb := Sends[k].Bus;
          if (kb <= 0) or (kb >= MAX_BUSES) or not FBuses[kb].Active then Continue;
          if (Sends[k].G0 = 0) and (Sends[k].G1 = 0) then Continue;
          G0 := Sends[k].G0;
          Step := (Sends[k].G1 - G0) / N;
          for i := 0 to N - 1 do
          begin
            G := G0 + Step * i;
            FBuses[kb].BufL[i] := FBuses[kb].BufL[i] + FVoiceL[i] * G;
            FBuses[kb].BufR[i] := FBuses[kb].BufR[i] + FVoiceR[i] * G;
          end;
        end;
    end;

  Ctx.SamplesPerBeat := FSampleRate * 60 / FTempo.BpmAt(FTempo.SampleToBeat(FPosition));
  // Keys for sidechains: every bus's input, before any effect runs.
  for b := 1 to MAX_BUSES - 1 do
    if FBuses[b].Active then
    begin
      FBuses[b].KeyL := FBuses[b].BufL;
      FBuses[b].KeyR := FBuses[b].BufR;
    end;

  for b := 1 to MAX_BUSES - 1 do
    with FBuses[b] do
    begin
      if not Active then Continue;
      Any := False;
      for i := 0 to N - 1 do
        if (BufL[i] <> 0) or (BufR[i] <> 0) then
        begin
          Any := True;
          Break;
        end;
      if Any then Quiet := 0 else Inc(Quiet, N);
      Tail := 0;
      for k := 0 to FxCount - 1 do Inc(Tail, Fx[k].TailSamples(Ctx));
      Peak := Peak * Exp(-N / (0.3 * FSampleRate));
      if Quiet > Tail + N then
      begin
        // Silent, and every effect has died away: nothing to do.
        Gain.Advance(N);
        Pan.Advance(N);
        Mute.Advance(N);
        FStats.BusPeak[b] := Peak;
        Continue;
      end;
      for k := 0 to FxCount - 1 do
      begin
        Ctx.KeyL := nil;
        Ctx.KeyR := nil;
        kb := Fx[k].KeyBus;
        if (kb > 0) and (kb < MAX_BUSES) and FBuses[kb].Active then
        begin
          Ctx.KeyL := @FBuses[kb].KeyL;
          Ctx.KeyR := @FBuses[kb].KeyR;
        end;
        Fx[k].Process(@BufL, @BufR, N, Ctx);
        FStats.FxMeter[FxId[k]] := Fx[k].Meter;
      end;
      Pk := Peak;
      for i := 0 to N - 1 do
      begin
        if Gain.Left > 0 then G := Gain.Next else G := Gain.Value;
        if Mute.Left > 0 then G := G * Mute.Next else G := G * Mute.Value;
        if Pan.Left > 0 then Pn := Pan.Next else Pn := Pan.Value;
        // Balance: the far side fades out, the near one stays.
        BL := G * Min(1, 1 - Pn);
        BR := G * Min(1, 1 + Pn);
        X := BufL[i] * BL;
        FMixL[i] := FMixL[i] + X;
        if Abs(X) > Pk then Pk := Abs(X);
        X := BufR[i] * BR;
        FMixR[i] := FMixR[i] + X;
        if Abs(X) > Pk then Pk := Abs(X);
      end;
      Peak := Pk;
      FStats.BusPeak[b] := Peak;
    end;

  // The master chain.
  with FBuses[MASTER_BUS] do
    for k := 0 to FxCount - 1 do
    begin
      Ctx.KeyL := nil;
      Ctx.KeyR := nil;
      kb := Fx[k].KeyBus;
      if (kb > 0) and (kb < MAX_BUSES) and FBuses[kb].Active then
      begin
        Ctx.KeyL := @FBuses[kb].KeyL;
        Ctx.KeyR := @FBuses[kb].KeyR;
      end;
      Fx[k].Process(@FMixL, @FMixR, N, Ctx);
      FStats.FxMeter[FxId[k]] := Fx[k].Meter;
    end;
end;

procedure TAudioEngine.Render(Output: PSingle; Frames: Integer);
var
  Done, N, i: Integer;
  E: TAudioEvent;
  L, R: Double;
  P: PSingle;
  SavedMxcsr: UInt32;
begin
  // Flush denormals to zero while rendering (filters and envelopes decaying
  // into silence would otherwise slow to a crawl), whatever thread this is.
  SavedMxcsr := GetMXCSR;
  SetMXCSR(SavedMxcsr or $8040);
  try
    Done := 0;
    P := Output;
    while Done < Frames do
    begin
      // Pattern notes for this block go in first, then everything due now.
      for i := 0 to MAX_PLAYERS - 1 do
        if FPlayers[i].Active then
          EmitPlayer(i, FPosition + Min(Frames - Done, RENDER_BLOCK));
      while (FHeapCount > 0) and (FHeap[0].Time <= FPosition) do
      begin
        HeapPop(E);
        Apply(E);
      end;
      N := Min(Frames - Done, RENDER_BLOCK);
      if (FHeapCount > 0) and (FHeap[0].Time - FPosition < N) then
        N := FHeap[0].Time - FPosition;

      MixBuses(N);

      for i := 0 to N - 1 do
      begin
        if FMasterGain <> FMasterTarget then
        begin
          FMasterGain := FMasterGain + (FMasterTarget - FMasterGain) * FMasterCoef;
          if Abs(FMasterTarget - FMasterGain) < SILENCE then FMasterGain := FMasterTarget;
        end;
        L := FMixL[i] * FMasterGain;
        R := FMixR[i] * FMasterGain;
        if not (IsFiniteNum(L) and IsFiniteNum(R)) then
        begin
          L := 0;
          R := 0;
          Inc(FStats.BadSamples);
        end;
        FLimiter.Process(L, R);
        // With the limiter off, still never hand the device more than full scale.
        if L > 1 then L := 1 else if L < -1 then L := -1;
        if R > 1 then R := 1 else if R < -1 then R := -1;
        if Abs(L) > FMasterPeak then FMasterPeak := Abs(L);
        if Abs(R) > FMasterPeak then FMasterPeak := Abs(R);
        P^ := L; Inc(P);
        P^ := R; Inc(P);
      end;
      FStats.BusPeak[MASTER_BUS] := FMasterPeak;
      FMasterPeak := FMasterPeak * Exp(-N / (0.3 * FSampleRate));
      Inc(FPosition, N);
      Inc(Done, N);
    end;
  finally
    SetMXCSR(SavedMxcsr);
  end;
end;

procedure TAudioEngine.SetMasterGainDb(Db: Double);
begin
  if not IsFiniteNum(Db) then Exit;
  FMasterDb := Clamp(Db, -120, 24);
  FMasterTarget := DbToGain(FMasterDb);
end;

procedure TAudioEngine.SetCeilingDb(Db: Double);
begin
  if IsFiniteNum(Db) then FLimiter.SetCeilingDb(Db);
end;

procedure TAudioEngine.SetLimiterEnabled(On: Boolean);
begin
  FLimiterOn := On;
  FLimiter.SetEnabled(On);
end;

procedure TAudioEngine.SetPolyphony(N: Integer);
begin
  FPolyphony := Max(1, Min(MAX_POLYPHONY, N));
end;

function TAudioEngine.Latency: Integer;
begin
  Result := FLimiter.Latency;
end;

function TAudioEngine.Stats: TAudioStats;
var
  i: Integer;
begin
  Result := FStats;
  Result.ActiveVoices := 0;
  for i := 0 to MAX_VOICES - 1 do
    if FVoices[i].State = vsPlaying then Inc(Result.ActiveVoices);
  Result.PendingEvents := FHeapCount;
  Result.LimiterMinGain := FLimiter.MinGain;
  Result.Players := 0;
  for i := 0 to MAX_PLAYERS - 1 do
    if FPlayers[i].Active then Inc(Result.Players);
end;

procedure TAudioEngine.ResetPeaks;
begin
  FStats.PeakVoices := 0;
  FLimiter.ResetMinGain;
end;

end.
