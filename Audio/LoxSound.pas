unit LoxSound;


// ============================================================
// Phase 1 of the FM synth engine plan:
// real-time streaming mixer core with a 16-voice pool and true
// note-on/sustain/off (ADSR), replacing the old "pre-render one whole
// buffer, one waveOutWrite" model. Architecture ported from the
// Phase 0 spike (SoundStreamSpike.dpr, repo root) which validated the
// rotating-buffer + CALLBACK_EVENT + lock-free SPSC command queue
// design in isolation first.
//
// playTone/playSweep/playNoise/playSequence/stopSequence keep their
// original signatures and audible character (same waveform formulas,
// same per-timbre amplitudes) so existing scripts/demos are unaffected.
// New: soundStats() diagnostic native, and an optional channel index on
// playSequence/stopSequence (see NUM_SEQ_CHANNELS below) so independent
// simultaneous tracks -- melody + bass + a stage-jingle interrupt, for
// example -- can play at once instead of each call replacing whatever
// was already playing. Added as a Phase 1 follow-up once a real script
// turned out to need it; omitting a channel
// argument keeps the original single-sequence behavior (channel 0).
//
// Phase 2 additions: a deliberately
// minimal synth API -- synthNoteOn(channel, note, velocity),
// synthNoteOff(channel), synthSetPatch(channel, patch),
// synthPatch(name) -- exercising the command-queue/patch-selection
// plumbing end-to-end with the EXISTING simple oscillators as a
// placeholder "operator" before real FM operator synthesis exists
// (Phase 3). Channels are explicit indices (0..NUM_SYNTH_CHANNELS-1),
// not returned handles, matching the same design already used for
// playSequence/stopSequence. Notes sustain indefinitely (no auto-off)
// until an explicit synthNoteOff -- the first genuinely held/sustained
// note in this engine, as opposed to every other native's fixed-
// duration auto-release.
//
// Phase 3 additions: real multi-operator
// FM/phase-modulation synthesis behind the SAME Phase 2 API (no native
// signatures changed). Each synth channel's voice now has 4 operators
// (plain Sin() phase-accumulators, task 3.2 -- no lookup table; see the
// plan doc for the benchmark that will decide if one's ever needed),
// routed through one of a few fixed algorithms (2-op chain, parallel
// additive, 4-op serial chain -- RenderAlgorithm0/1/2) with operator-1
// (self-)feedback. synthPatch(name)'s placeholder waveform/level
// pairings are replaced with real FM factory patches (originally 6:
// epiano, bass, bell, brass, organ, sine; extended to 11 for drum &
// bass / synth work with subbass, reese, clav, stab, pad -- see
// BuildFactoryPatch); the patch dict's schema changed from
// {"waveform","level"} to an opaque {"patchid"} handle as part of that
// swap.
//
// Phase 6 additions: drum synthesis behind
// the SAME synth API. Each FM operator gained (a) an optional pitch
// envelope (PitchEnvSemis decaying over PitchEnvDecayMs -- the kick/tom
// "drop") and (b) an operator Kind, so an operator can be a white-noise
// source (okNoise) instead of a sine -- the snare/hat crack the sine-only
// Phase 3 engine couldn't make. Both default to a no-op when zeroed, so
// every earlier patch is byte-for-byte unchanged. Four drum factory
// patches (kick, snare, hat, tom -- ids 11-14) bring the library to 15,
// and makeOperator()/the custom-patch dict gained optional "kind",
// "pitchEnvSemis" and "pitchEnvDecayMs" fields.

// Known intentional behavior changes vs. the old pre-render engine
// (documented, not oversights):
//   - Every one-shot note (playTone/playSweep/playNoise) now goes
//     through the same 8ms attack / 40ms decay-to-65%-sustain / 15ms
//     release envelope previously baked into playSequence only, instead
//     of each native's own bespoke fade. Very short notes (<~50ms) can
//     be interrupted mid-attack/decay by the auto-off, which is handled
//     correctly (release always starts from whatever envelope level the
//     note was actually at), but the shape differs slightly from the
//     old simple fade-out.
//   - playSequence's old ad-hoc per-note vibrato (5Hz wobble after
//     60ms) is removed. It doesn't fit the new streamed/ADSR-per-voice
//     model and duplicates work properly slated for Phase 4's real LFO
//     (vibrato/tremolo) -- reintroducing a one-off hack now would be
//     redundant with that.
//   - Looping playSequence no longer has a memory/time budget (the old
//     MAX_SEQ_BYTES/SEQ_LOOP_REPEATS pre-render-and-tile scheme is gone
//     entirely) -- a stream loops for as long as it's asked to, for
//     free, because nothing is pre-rendered anymore.
// ============================================================

interface

uses
  Suto;

procedure RegisterSoundNatives;
procedure FreeSound;
procedure StopAllSound;

implementation
{$POINTERMATH ON}

uses
  System.SysUtils, System.Math, System.Classes, System.SyncObjs,
  Winapi.Windows, Winapi.MMSystem;

const
  NUM_VOICES          = 16;   // general-purpose pool for playTone/playSweep/playNoise
  NUM_SEQ_CHANNELS    = 4;    // independent simultaneous playSequence tracks (e.g. melody + bass + jingle)
  NUM_SYNTH_CHANNELS  = 8;    // independent synthNoteOn/synthNoteOff channels (Phase 2), each with its own patch
  NUM_STREAM_BUFFERS  = 3;    // proven in the Phase 0 spike
  CHUNK_MS            = 20;   // proven in the Phase 0 spike
  QUEUE_CAPACITY      = 256;  // must be a power of two; the ring buffer sacrifices one slot to disambiguate full/empty, so actual usable capacity is 255, not 256
  QUEUE_MASK          = QUEUE_CAPACITY - 1;

  // MMCSS (Multimedia Class Scheduler Service) task categories/priorities
  // -- see AvSetMmThreadCharacteristicsW/AvSetMmThreadPriority below.
  AVRT_PRIORITY_CRITICAL = 2;

  MAX_NOTE_DURATION_MS = 30000;  // 30 seconds per note max
  MAX_NOTE_FREQ        = 20000;  // 20 kHz max frequency

  // Phase 3 FM synthesis tuning constants. Both map a patch's 0..1
  // author-facing "level"/"feedback" knob to an actual phase-modulation
  // index in radians. These are starting points, not physically
  // fundamental values -- tune by ear during the Phase 3 listening pass
  // (task 3.9) if patches sound too subtle or too harsh/aliased.
  FM_MOD_INDEX_SCALE = 8.0;  // modulator OutputLevel (0..1) -> radians of phase modulation applied to whatever it feeds
  FM_FEEDBACK_SCALE  = 4.0;  // patch Feedback (0..1) -> radians of operator-1 self-modulation

  // Waveform peak amplitudes (16-bit PCM headroom, tuned by ear per
  // timbre) -- unchanged from the old engine, preserved per-native so
  // playTone/playSweep/playNoise and playSequence's per-waveType notes
  // keep their original character.
  AMPLITUDE_SQUARE50 = 10000;  // playTone/playSweep's plain 50%-duty square
  AMPLITUDE_NOISE_SOLO = 10000; // playNoise's own historical amplitude
  AMPLITUDE_TRIANGLE  = 2000;
  AMPLITUDE_SAWTOOTH  = 1500;
  AMPLITUDE_PULSE     = 1600;
  AMPLITUDE_NOISE_SEQ = 3000;   // playSequence's noise-note amplitude

  // Phase 3 FM synth voices render raw Sin()-based operator samples in
  // the -1..1 range (unlike the simple oscillators above, which already
  // bake their own AMPLITUDE_* peak into every raw sample) -- this is
  // the single peak-amplitude scale applied once at final mixdown
  // (RenderFmVoiceSample) so FM notes are actually audible instead of
  // being technically-nonzero-but-inaudible after 16-bit PCM truncation.
  AMPLITUDE_FM_SYNTH = 9000;

  // Shared ADSR envelope shape (ported from the old playSequence, now
  // used by every voice -- see the unit header's "behavior changes" note)
  DEFAULT_ATTACK_MS     = 8;
  DEFAULT_DECAY_MS      = 40;
  DEFAULT_RELEASE_MS    = 15;
  DEFAULT_SUSTAIN_LEVEL = 0.65;

type
  TWaveformKind = (wkSquare50, wkPulse25, wkTriangle, wkSawtooth, wkNoise);

  // Phase 6: an FM operator is either a sine oscillator (the Phase 3
  // default) or a white-noise source (drum snares/hats -- see
  // NextFmOperatorRawSample/NextNoiseSample). okSine is ordinal 0 so a
  // FillChar-zeroed patch/operator defaults to a sine, leaving every
  // pre-Phase-6 patch byte-for-byte unchanged.
  OpKind = (okSine, okNoise);

  // Plain-data note, extracted from the Lox notes array by playSequenceNative
  // (on the VM thread, the only place it's safe to touch TValue/pObjArray)
  // before being handed off to the audio thread -- see TSeqNoteArray.
  TSeqNote = record
    Freq: Double;
    DurationMs: Integer;
    WaveType: Integer; // 0=pulse25, 1=triangle, 2=sawtooth, 3=noise (old convention)
  end;

  // Ownership-transfer object: built and populated entirely on the VM
  // thread, then handed to the audio thread as a raw pointer inside a
  // TSoundCommand. After the handoff the VM thread never touches this
  // instance again (see playSequenceNative) -- the audio thread becomes
  // sole owner and is the only thing that ever frees it. Plain Delphi
  // objects (this file targets desktop/non-ARC) aren't reference
  // counted, so a clean single-owner handoff like this has no
  // cross-thread refcounting hazard; the only refcounted part is the
  // `Notes` dynamic array field, which is safe for the same reason --
  // only one thread touches it at a time, before vs. after the handoff.
  TSeqNoteArray = class
    Notes: TArray<TSeqNote>;
  end;

  // One FM operator's patch-level (per-note-constant) parameters --
  // task 3.1. Frequency ratio + detune determine the operator's actual
  // pitch relative to the note's fundamental; OutputLevel is either the
  // operator's audible output level (if it's a carrier in the current
  // patch's algorithm) or its modulation depth (if it's a modulator) --
  // see FM_MOD_INDEX_SCALE. Each operator gets its OWN ADSR shape
  // (rather than sharing one envelope across the whole voice, as
  // Phase 1/2 do) so a patch can, for example, give a modulator a much
  // faster decay than its carrier -- the classic FM "bright attack,
  // mellower body" timbre shift over a note's lifetime.
  TFmOperator = record
    Ratio: Double;         // frequency multiplier applied to the note's base frequency (1.0 = unison, 2.0 = an octave up, non-integer = inharmonic/bell-like)
    Detune: Double;        // Hz offset added after ratio scaling (0 for all current factory patches; reserved for future chorus/beating character)
    OutputLevel: Double;   // 0..1 -- carrier: audible output level; modulator: scales FM_MOD_INDEX_SCALE
    AttackMs, DecayMs, ReleaseMs: Integer;
    SustainLevel: Double;  // 0..1; 0 = the operator fully decays to silence even while the note is held (bell/percussive patches)
    // Phase 6 additions -- all default to a no-op when zeroed, so every
    // pre-Phase-6 factory/custom patch behaves exactly as before.
    Kind: OpKind;            // okSine (default) or okNoise (drum snares/hats)
    PitchEnvSemis: Double;   // initial pitch offset in semitones, decaying to the base pitch over PitchEnvDecayMs (the kick/tom "drop"); 0 = no pitch envelope
    PitchEnvDecayMs: Integer;// how long that offset takes to decay to 0
  end;

  // A full FM patch (task 3.5 wires this into real operator computation,
  // replacing Phase 2's single-placeholder-oscillator model). Algorithm
  // selects one of the fixed routings in RenderFmVoiceSample; Feedback
  // is operator-1 (index 0) self-modulation depth (task 3.4).
  TPatch = record
    Algorithm: Integer;
    Feedback: Double;
    Operators: array[0..3] of TFmOperator;
    LfoRate: Double;       // placeholder -- unused until Phase 4
    LfoDepth: Double;      // placeholder -- unused until Phase 4
  end;

  TSoundCmdKind = (sckNoteOn, sckStopAll, sckLoadSequence, sckStopSequence,
    sckSynthNoteOn, sckSynthNoteOff, sckSynthSetPatch);

  // Plain-data command -- deliberately no TValue, no GC roots, no VM
  // types. Pushed by natives (VM/main thread), applied by the audio
  // thread only at buffer boundaries (see DrainCommands/ApplyCommand).
  TSoundCommand = record
    Kind: TSoundCmdKind;
    WaveKind: TWaveformKind;
    Freq: Double;
    EndFreq: Double;      // sweep target; equals Freq for non-sweeps
    DurationMs: Integer;
    Amplitude: Double;    // preserves each native's own historical peak amplitude
    Volume: Double;       // sckNoteOn: volume; sckSynthNoteOn: velocity (0..1)
    SeqData: Pointer;     // sckLoadSequence only: owning TSeqNoteArray pointer
    SeqLoop: Boolean;
    Channel: Integer;     // sckLoadSequence/sckStopSequence: sequencer channel (0..NUM_SEQ_CHANNELS-1, -1=all for sckStopSequence); sckSynthNoteOn/sckSynthNoteOff/sckSynthSetPatch: synth channel (0..NUM_SYNTH_CHANNELS-1)
    Level: Double;        // sckSynthSetPatch only: patch output level (0..1) -- unused as of Phase 3 (superseded by Patch below) but left in place, harmless
    Patch: TPatch;        // sckSynthSetPatch only (Phase 3): the full FM patch to install on this channel, built by BuildFactoryPatch and copied by value through the queue like every other field here
  end;

  // Fixed-size single-producer/single-consumer lock-free ring buffer.
  // Producer = VM/main thread (only caller of TryPush). Consumer = the
  // audio thread (only caller of TryPop). Ported unchanged from the
  // Phase 0 spike, which validated this under real cross-thread
  // contention. NOT safe for multiple producers/consumers.
  TSoundCommandQueue = class
  private
    FBuf: array[0..QUEUE_MASK] of TSoundCommand;
    FHead: Integer; // next slot to write (producer-owned)
    FTail: Integer; // next slot to read (consumer-owned)
  public
    function TryPush(const Cmd: TSoundCommand): Boolean;
    function TryPop(out Cmd: TSoundCommand): Boolean;
    function Depth: Integer;
  end;

  TVoiceState = (vsIdle, vsAttack, vsDecay, vsSustain, vsRelease);

  // One oscillator + ADSR envelope. Owned exclusively by the audio
  // thread -- the VM thread must never read/write these fields
  // directly, only via TSoundCommand through the queue.
  TVoice = record
    Active: Boolean;
    State: TVoiceState;
    WaveKind: TWaveformKind;
    Phase: Double;
    StartFreq: Double;
    EndFreq: Double;           // sweep target; equals StartFreq for non-sweeps
    DurationSamples: Int64;    // total planned duration, for sweep interpolation; -1 = held indefinitely (no auto-off -- see synthNoteOn/synthNoteOff)
    AutoOffSamplesLeft: Int64; // counts down; reaching 0 triggers release; -1 = held indefinitely
    Amplitude: Double;
    Volume: Double;
    EnvLevel: Double;
    SamplePos: Integer;        // position within the current ADSR stage
    AttackSamples, DecaySamples, ReleaseSamples: Integer;
    AttackStep, DecayStep, ReleaseStep: Double;
    NoteId: Int64;             // monotonic; used to find the "oldest" voice to steal
  end;

  // One FM operator's PER-NOTE runtime state (audio-thread-owned only,
  // like TVoice). Freq/OutputLevel are copied from the patch's
  // TFmOperator at note-on time (see SetupFmOperator) rather than
  // re-read from the patch every sample. LastOutput holds this
  // operator's previous rendered sample (post-envelope, pre-
  // OutputLevel-scaling) -- the feedback/modulation source the NEXT
  // sample's phase computation reads (see NextFmOperatorRawSample and
  // RenderAlgorithm0/1/2), one sample of delay being the standard way
  // FM phase modulation and self-feedback avoid instantaneously
  // self-referencing the sample currently being computed.
  TFmOpState = record
    Freq: Double;
    OutputLevel: Double;
    Phase: Double;
    LastOutput: Double;
    EnvLevel: Double;
    State: TVoiceState;
    SamplePos: Integer;
    AttackSamples, DecaySamples, ReleaseSamples: Integer;
    AttackStep, DecayStep, ReleaseStep: Double;
    SustainLevel: Double; // cached from the patch's TFmOperator at note-on, so AdvanceFmOperatorEnvelope doesn't need it passed in on every call
    // Phase 6 per-note operator-kind + pitch-envelope runtime state.
    Kind: OpKind;
    PitchStartFreq: Double; // Freq * 2^(PitchEnvSemis/12) -- the pitch at note-on; equals Freq when there's no pitch envelope
    PitchEnvLevel: Double;  // 1.0 at note-on, decays to 0; effective freq = Freq + (PitchStartFreq - Freq) * PitchEnvLevel
    PitchEnvStep: Double;   // per-sample decrement of PitchEnvLevel
  end;

  // One synth channel's full 4-operator FM voice (replaces the Phase 2
  // single-oscillator placeholder for FSynthVoices only -- FVoices/
  // FSeqVoices, used by playTone/playSweep/playNoise/playSequence,
  // still use the plain TVoice above, untouched by Phase 3). Monophonic
  // per channel, same as Phase 1/2 (a new synthNoteOn on the same
  // channel replaces whatever was playing).
  TFmVoice = record
    Active: Boolean;
    NoteId: Int64;
    Volume: Double;    // velocity, applied once to the algorithm's final mixed-down sample
    Algorithm: Integer;
    Feedback: Double;
    Ops: array[0..3] of TFmOpState;
  end;

function TSoundCommandQueue.TryPush(const Cmd: TSoundCommand): Boolean;
var
  head, nextHead, tail: Integer;
begin
  head := FHead;
  nextHead := (head + 1) and QUEUE_MASK;
  // Acquire-semantics read of the consumer's cursor (TInterlocked.CompareExchange
  // is a full memory-barrier op on this platform) -- see the Phase 0 spike's
  // TCommandQueue for the fuller rationale; ported unchanged.
  tail := TInterlocked.CompareExchange(FTail, 0, 0);
  if nextHead = tail then
    Exit(False); // full -- drop rather than ever block the producer
  FBuf[head] := Cmd;
  // Publish with release semantics (TInterlocked.Exchange is a full
  // barrier) -- Windows/x86/x64 interlocked-op memory semantics only,
  // don't "simplify" this to a plain assignment.
  TInterlocked.Exchange(FHead, nextHead);
  Result := True;
end;

function TSoundCommandQueue.TryPop(out Cmd: TSoundCommand): Boolean;
var
  tail, head: Integer;
begin
  tail := FTail;
  head := TInterlocked.CompareExchange(FHead, 0, 0); // acquire-semantics read
  if tail = head then
    Exit(False); // empty
  Cmd := FBuf[tail];
  TInterlocked.Exchange(FTail, (tail + 1) and QUEUE_MASK); // release-semantics publish
  Result := True;
end;

function TSoundCommandQueue.Depth: Integer;
var
  h, t: Integer;
begin
  h := TInterlocked.CompareExchange(FHead, 0, 0);
  t := TInterlocked.CompareExchange(FTail, 0, 0);
  Result := (h - t) and QUEUE_MASK;
end;

type
  TSoundAudioThread = class(TThread)
  protected
    procedure Execute; override;
  end;

var
  FReady: Boolean = False;
  // Sticky: EnsureAudioReady sets this on any failure so subsequent play*/
  // synth* natives short-circuit instead of re-entering waveOutOpen. Cleared
  // by FreeSound so a real teardown/retry (e.g. USB audio hotplug) recovers.
  FInitFailed: Boolean = False;
  FSampleRate: Integer = 44100; // single source of truth for the sample rate (task 1.1)
  FChunkSamples: Integer;       // computed from FSampleRate + CHUNK_MS in EnsureAudioReady
  FChunkBytes: Integer;

  FWaveOut: HWAVEOUT;
  FEvent: THandle;
  FHdr: array[0..NUM_STREAM_BUFFERS - 1] of TWaveHdr;
  FBuf: array[0..NUM_STREAM_BUFFERS - 1] of TArray<Byte>;
  FAudioThread: TSoundAudioThread;
  FQueue: TSoundCommandQueue;

  // General voice pool (playTone/playSweep/playNoise). Audio-thread-owned.
  FVoices: array[0..NUM_VOICES - 1] of TVoice;
  FNextNoteId: Int64 = 0; // audio-thread-owned only (single writer, no atomics needed)

  // Audio-thread-owned noise generator state -- a tiny LCG, advanced only
  // by NextOscillatorSample's wkNoise case. Deliberately NOT
  // System.Math's Random(): that's process-global state also called from
  // the VM/script thread (see MathNatives.pas's random() native), so
  // calling it from the audio thread too was an unsynchronized
  // cross-thread data race on shared global RTL state. This LCG is
  // touched by the audio thread only, so it needs no synchronization.
  FNoiseLcgState: Cardinal = 2463534242; // arbitrary nonzero seed

  // Dedicated sequencer channels (playSequence), kept separate from the
  // general pool so SFX polyphony always has the full 16 voices
  // available. A small fixed pool rather than just one, so simultaneous
  // tracks (melody + bass + a stage-jingle interrupt, for example) can
  // play at once, each addressed by an explicit channel index. Audio-
  // thread-owned.
  FSeqVoices: array[0..NUM_SEQ_CHANNELS - 1] of TVoice;
  FSeqNotes: array[0..NUM_SEQ_CHANNELS - 1] of TSeqNoteArray;
  FSeqIndex: array[0..NUM_SEQ_CHANNELS - 1] of Integer;
  FSeqLoop: array[0..NUM_SEQ_CHANNELS - 1] of Boolean;
  FSeqVolume: array[0..NUM_SEQ_CHANNELS - 1] of Double;

  // Synth channels (Phase 2: synthNoteOn/synthNoteOff/synthSetPatch),
  // kept separate from the SFX pool and sequencer channels for the same
  // reason those two are separate from each other -- independent
  // polyphony budgets that can't steal from one another. Each channel
  // holds one patch (persists across notes, like a MIDI program change)
  // and one voice (monophonic per channel -- calling synthNoteOn again
  // on the same channel replaces whatever was playing, matching how the
  // sequencer channels already behave). Audio-thread-owned.
  FSynthVoices: array[0..NUM_SYNTH_CHANNELS - 1] of TFmVoice;
  FSynthPatches: array[0..NUM_SYNTH_CHANNELS - 1] of TPatch;

  // Diagnostics (soundStats()) -- written by the audio thread, read via
  // TInterlocked from the VM thread.
  FBuffersMixed: Int64 = 0;
  FVoicesStolen: Int64 = 0;
  FBufferUnderruns: Int64 = 0;  // objective signal (ALL stream buffers simultaneously drained) -- see Phase 0 lessons learned; NOT a schedule-lag proxy
  FMaxDoneBuffersObserved: Int64 = 0; // high-water mark of simultaneously-done buffers -- an early warning sign even before a real underrun (FBufferUnderruns) happens
  FDroppedCommands: Int64 = 0;
  FWriteFailures: Int64 = 0;   // waveOutWrite() returned non-NOERROR in the refill loop; buffer's WHDR_DONE gets restored so it retries next tick
  FTotalRenderTicks: Int64 = 0; // cumulative QPC ticks spent inside RenderMixChunk (audio-thread-owned)
  FLastBufferRenderTicks: Int64 = 0; // QPC ticks spent rendering the MOST RECENT buffer only (audio-thread-owned) -- unlike the cumulative-average audioCpuPercent, this reflects the current instant's load and won't be diluted by a long, lightly-loaded session hiding a brief compute spike
  FEngineStartTick: Int64 = 0;
  FTicksPerSec: Int64 = 0;

procedure PutSample(var buf: TArray<Byte>; index: Integer; value: SmallInt);
begin
  buf[index * 2]     := Byte(Word(value) and $FF);
  buf[index * 2 + 1] := Byte(Word(value) shr 8);
end;

// Simple headroom clip (task 1.8). Deliberately not a soft-knee/tanh
// curve -- with 17 voices max (16 + sequencer) at modest per-voice
// amplitudes, hard clipping should be rare; revisit only if audible
// distortion shows up with many simultaneous loud voices.
//
// The IsNan guard is the last line of defense for the audio thread: a
// NaN sample reaching Trunc() (see RenderMixChunk/PutSample) would raise
// an FP exception that tears the whole audio thread down (permanent
// silence). NaN should never get this far now that script-supplied
// numbers are sanitized via ClampNum at every native boundary, but
// mapping it to 0 here means even a future missed path degrades to a
// single silent sample instead of killing all sound.
function SoftClip(x: Double): Double;
const
  LIMIT = 32000;
begin
  if IsNan(x) then Result := 0
  else if x > LIMIT then Result := LIMIT
  else if x < -LIMIT then Result := -LIMIT
  else Result := x;
end;

// Clamps a script-supplied number into [lo, hi], mapping NaN to aDefault.
// The plain `if v < lo else if v > hi` idiom previously used at the call
// sites does NOT catch NaN -- every comparison against NaN is false -- so
// a NaN (trivially produced by a Lox script as 0/0, an explicitly
// supported value) slipped through unclamped and, once it reached an FM
// operator's phase math on the audio thread, raised an unmasked FP
// exception there that permanently killed the audio thread. Infinities
// are already handled by the ordinary bound checks (+Inf > hi, -Inf < lo).
function ClampNum(v, lo, hi, aDefault: Double): Double;
begin
  if IsNan(v) then Result := aDefault
  else if v < lo then Result := lo
  else if v > hi then Result := hi
  else Result := v;
end;

// Clamps a raw millisecond Double to [0, MAX_NOTE_DURATION_MS] BEFORE it's
// ever Trunc()'d to an Integer -- shared by playSequenceNative and
// ParseOperatorDict's attackMs/decayMs/releaseMs fields so an extreme/
// negative/NaN input can't raise a Trunc range-check error or feed a
// nonsensical duration into a voice. Delegates to ClampNum so NaN maps to
// 0 rather than slipping through the < / > checks.
function ClampMs(ms: Double): Double;
begin
  Result := ClampNum(ms, 0, MAX_NOTE_DURATION_MS, 0);
end;

// Finds a free voice, or steals the oldest (smallest NoteId) active one.
function AllocateVoice: Integer;
var
  i, oldestIdx: Integer;
  oldestId: Int64;
begin
  for i := 0 to NUM_VOICES - 1 do
    if not FVoices[i].Active then Exit(i);
  oldestIdx := 0;
  oldestId := FVoices[0].NoteId;
  for i := 1 to NUM_VOICES - 1 do
    if FVoices[i].NoteId < oldestId then
    begin
      oldestId := FVoices[i].NoteId;
      oldestIdx := i;
    end;
  TInterlocked.Increment(FVoicesStolen);
  Result := oldestIdx;
end;

// Maps the old raw waveType convention (0=pulse25, 1=triangle,
// 2=sawtooth, 3=noise -- used by playSequence's notes and, from Phase 2,
// synthSetPatch's patch dicts) to a TWaveformKind. Shared so both call
// sites agree on the mapping instead of duplicating a case statement.
function WaveTypeToKind(waveType: Integer): TWaveformKind;
begin
  case waveType of
    1: Result := wkTriangle;
    2: Result := wkSawtooth;
    3: Result := wkNoise;
  else
    Result := wkPulse25;
  end;
end;

// Each waveform kind has its own historically-tuned peak amplitude (see
// the AMPLITUDE_* constants) so playTone/playSweep/playNoise/
// playSequence keep their original character. Synth channels (Phase 2)
// reuse the SAME tuning via this lookup rather than inventing new
// amplitudes, so a patch's chosen waveform sounds consistent with the
// same waveform used elsewhere in the engine.
function WaveformBaseAmplitude(waveKind: TWaveformKind): Double;
begin
  case waveKind of
    wkTriangle: Result := AMPLITUDE_TRIANGLE;
    wkSawtooth: Result := AMPLITUDE_SAWTOOTH;
    wkNoise:    Result := AMPLITUDE_NOISE_SEQ;
    wkPulse25:  Result := AMPLITUDE_PULSE;
  else
    Result := AMPLITUDE_SQUARE50;
  end;
end;

// Arms a voice for note-on. Phase always resets to 0 -- no phase-reset
// options, matching the same simplification the FM engine's target
// architecture already commits to for later phases. durationMs < 0 is a
// sentinel meaning "hold indefinitely" -- no auto-off countdown, so the
// note sustains until something else (synthNoteOff) explicitly releases
// it, instead of releasing itself after a fixed duration.
procedure SetupVoiceForNoteOn(var voice: TVoice; waveKind: TWaveformKind;
  freq, endFreq, amplitude, volume: Double; durationMs: Integer);
begin
  voice.WaveKind := waveKind;
  voice.Phase := 0;
  voice.StartFreq := freq;
  voice.EndFreq := endFreq;
  voice.Amplitude := amplitude;
  voice.Volume := volume;
  voice.EnvLevel := 0;
  voice.State := vsAttack;
  voice.SamplePos := 0;
  voice.AttackSamples := Max(1, (FSampleRate * DEFAULT_ATTACK_MS) div 1000);
  voice.DecaySamples := Max(1, (FSampleRate * DEFAULT_DECAY_MS) div 1000);
  voice.ReleaseSamples := Max(1, (FSampleRate * DEFAULT_RELEASE_MS) div 1000);
  voice.AttackStep := 1.0 / voice.AttackSamples;
  voice.DecayStep := (1.0 - DEFAULT_SUSTAIN_LEVEL) / voice.DecaySamples;
  voice.ReleaseStep := 0; // computed when release actually begins -- see EnterRelease
  if durationMs < 0 then
  begin
    voice.DurationSamples := -1;    // sentinel: no sweep-interpolation window either
    voice.AutoOffSamplesLeft := -1; // sentinel: held indefinitely, see AdvanceEnvelope's auto-off check
  end
  else
  begin
    voice.DurationSamples := Max(1, (Int64(FSampleRate) * durationMs) div 1000);
    voice.AutoOffSamplesLeft := voice.DurationSamples;
  end;
  Inc(FNextNoteId);
  voice.NoteId := FNextNoteId;
  voice.Active := True;
end;

// Enters the release stage from WHATEVER envelope level the voice is
// actually at -- correctly handles a note whose auto-off fires mid
// attack/decay (very short notes), unlike a fixed "release from sustain
// level" assumption.
procedure EnterRelease(var voice: TVoice);
begin
  voice.State := vsRelease;
  voice.SamplePos := 0;
  voice.ReleaseStep := voice.EnvLevel / voice.ReleaseSamples;
end;

// Advances the per-engine noise LCG one step and returns a raw white-noise
// sample in -1..1 (no amplitude applied -- callers scale it). Shared by the
// wkNoise voice waveform (NextOscillatorSample) and Phase 6's okNoise FM
// operator (NextFmOperatorRawSample).
//
// Per-engine LCG (FNoiseLcgState), not System.Math's global Random() -- see
// FNoiseLcgState's declaration for why: that global is also called from the
// VM/script thread's random() native, so calling it from the audio thread
// too would be an unsynchronized cross-thread race on shared RTL state. This
// LCG is touched only by the audio thread, so it needs no synchronization.
//
// The multiply/add rely on 32-bit unsigned wraparound (the defining property
// of an LCG). With Delphi's project-wide integer-overflow check on ({$Q+} in
// DEBUG builds -- the project's integer-overflow check), the
// first sample would raise EIntOverflow on the audio thread, which has only a
// try/finally around Execute and so silently terminates the whole audio
// thread -- symptom: sound plays fine until the first noise and then ALL
// sound stops forever. The local {$Q-}/{$Q+} toggle matches Suto.pas's
// HashString FNV-hash idiom.
function NextNoiseSample: Double;
begin
  {$Q-} // intentional 32-bit unsigned wraparound (LCG); see comment above
  FNoiseLcgState := FNoiseLcgState * 1664525 + 1013904223;
  {$Q+}
  Result := (FNoiseLcgState / 4294967296.0) * 2.0 - 1.0;
end;

// Generates the next raw waveform sample (no envelope/volume applied)
// at the voice's current phase, and advances phase using the
// sweep-interpolated frequency (StartFreq..EndFreq over DurationSamples;
// a no-op when StartFreq = EndFreq, i.e. every non-playSweep case).
function NextOscillatorSample(var voice: TVoice): Double;
var
  frac, freqNow, phaseInc: Double;
begin
  if voice.DurationSamples > 0 then
    frac := 1.0 - (voice.AutoOffSamplesLeft / voice.DurationSamples)
  else
    frac := 1.0;
  if frac < 0 then frac := 0;
  if frac > 1 then frac := 1;
  freqNow := voice.StartFreq + (voice.EndFreq - voice.StartFreq) * frac;

  phaseInc := freqNow / FSampleRate;
  voice.Phase := voice.Phase + phaseInc;
  if voice.Phase >= 1.0 then
    voice.Phase := voice.Phase - Floor(voice.Phase);

  case voice.WaveKind of
    wkTriangle: Result := (2.0 * Abs(2.0 * voice.Phase - 1.0) - 1.0) * voice.Amplitude;
    wkSawtooth: Result := (2.0 * voice.Phase - 1.0) * voice.Amplitude;
    // White noise -- see NextNoiseSample (shared with the okNoise FM operator).
    wkNoise: Result := NextNoiseSample * voice.Amplitude;
    wkPulse25:  if voice.Phase < 0.25 then Result := voice.Amplitude else Result := -voice.Amplitude;
  else // wkSquare50
    if voice.Phase < 0.5 then Result := voice.Amplitude else Result := -voice.Amplitude;
  end;
end;

// Advances one voice's ADSR envelope and auto-off countdown by exactly
// one sample. This IS the "true note-on/sustain/off" this phase exists
// to deliver -- notes sustain for as long as AutoOffSamplesLeft says,
// not for a duration baked into a pre-rendered buffer.
procedure AdvanceEnvelope(var voice: TVoice);
begin
  case voice.State of
    vsAttack:
    begin
      voice.EnvLevel := voice.EnvLevel + voice.AttackStep;
      Inc(voice.SamplePos);
      if voice.SamplePos >= voice.AttackSamples then
      begin
        voice.EnvLevel := 1.0;
        voice.State := vsDecay;
        voice.SamplePos := 0;
      end;
    end;
    vsDecay:
    begin
      voice.EnvLevel := voice.EnvLevel - voice.DecayStep;
      Inc(voice.SamplePos);
      if voice.SamplePos >= voice.DecaySamples then
      begin
        voice.EnvLevel := DEFAULT_SUSTAIN_LEVEL;
        voice.State := vsSustain;
        voice.SamplePos := 0;
      end;
    end;
    vsRelease:
    begin
      voice.EnvLevel := voice.EnvLevel - voice.ReleaseStep;
      Inc(voice.SamplePos);
      if (voice.SamplePos >= voice.ReleaseSamples) or (voice.EnvLevel <= 0) then
      begin
        voice.EnvLevel := 0;
        voice.State := vsIdle;
        voice.Active := False;
      end;
    end;
  end;
  // vsSustain/vsIdle: nothing to advance here -- vsSustain holds until
  // the auto-off countdown below fires; vsIdle is never reached with
  // Active=True so the mixer never calls this for it.

  // Denormal protection (task 1.9): envelope tails decaying toward zero
  // can produce denormal floats, which are slow on some CPUs.
  if Abs(voice.EnvLevel) < 1e-15 then voice.EnvLevel := 0;

  // Auto-off countdown -- how a fixed-duration playTone/playSweep/
  // playNoise call eventually releases, since there's no explicit
  // note-off native exposed to scripts yet (that's Phase 2). Safe at
  // any ADSR stage because EnterRelease reads the actual envelope level.
  if voice.Active and (voice.State in [vsAttack, vsDecay, vsSustain]) and
     (voice.AutoOffSamplesLeft > 0) then
  begin
    Dec(voice.AutoOffSamplesLeft);
    if voice.AutoOffSamplesLeft = 0 then
      EnterRelease(voice);
  end;
end;

function RenderVoiceSample(var voice: TVoice): Double;
var
  raw, currentLevel: Double;
begin
  raw := NextOscillatorSample(voice);
  // Capture the envelope level BEFORE advancing it, so this sample uses
  // the level that was actually current when it was generated rather
  // than the next sample's level. Not audibly different at 44.1kHz, but
  // this ADSR code is the direct foundation for the FM operator envelope
  // generators later (Phase 3+), so getting the ordering conceptually
  // right now avoids habit-copying the wrong pattern forward.
  currentLevel := voice.EnvLevel;
  AdvanceEnvelope(voice);
  Result := raw * currentLevel * voice.Volume;
end;

// ---------------------------------------------------------------------
// Phase 3: FM operator + algorithm core.
//
// Each TFmVoice holds 4 TFmOpState slots (one per patch TFmOperator).
// An operator's raw output is a plain sine phase-accumulator (task
// 3.2 -- deliberately Sin(), no lookup table yet; see the plan doc's
// Phase 3 findings for the benchmark that decides whether one is ever
// needed) whose phase can be modulated by another operator's (or its
// own, for feedback) previous sample -- that's phase modulation, the
// simplified-but-audibly-equivalent implementation of true Yamaha
// frequency modulation.
// ---------------------------------------------------------------------

// For each algorithm ID (indexes RenderAlgorithm0/1/2 below), which
// operator indices are CARRIERS -- i.e. contribute directly to the
// audible output rather than only modulating another operator. Used by
// FmVoiceStillAudible to decide when a released voice has become fully
// silent: a modulator finishing its own release early/late doesn't
// matter, since only a carrier's envelope directly gates audible sound.
const
  FM_ALGORITHM_CARRIERS: array[0..2] of set of 0..3 = (
    [1],        // Algorithm 0: 2-op chain (Op0 modulates Op1) -- Op1 is the carrier
    [0, 1, 2, 3], // Algorithm 1: parallel additive -- every operator is a carrier
    [3]         // Algorithm 2: 4-op serial chain (Op0->Op1->Op2->Op3) -- Op3 is the carrier
  );

// Builds one TFmOperator patch-parameter record. Just a field-by-field
// constructor to keep BuildFactoryPatch's per-patch cases readable as a
// single line each rather than several statements.
function MakeFmOperator(ratio, detune, outputLevel: Double;
  attackMs, decayMs, releaseMs: Integer; sustainLevel: Double;
  kind: OpKind = okSine; pitchEnvSemis: Double = 0;
  pitchEnvDecayMs: Integer = 0): TFmOperator;
begin
  Result.Ratio := ratio;
  Result.Detune := detune;
  Result.OutputLevel := outputLevel;
  Result.AttackMs := attackMs;
  Result.DecayMs := decayMs;
  Result.ReleaseMs := releaseMs;
  Result.SustainLevel := sustainLevel;
  // Phase 6 -- optional trailing params default to the Phase 3 behaviour
  // (a sine operator with no pitch envelope), so every existing
  // MakeFmOperator(...) call in BuildFactoryPatch compiles unchanged.
  Result.Kind := kind;
  Result.PitchEnvSemis := pitchEnvSemis;
  Result.PitchEnvDecayMs := pitchEnvDecayMs;
end;

// Arms one operator for note-on -- the per-operator equivalent of
// SetupVoiceForNoteOn, but always "held indefinitely" (no auto-off
// countdown): synth channels only ever end a note via an explicit
// synthNoteOff (see EnterFmVoiceRelease), never a fixed duration.
procedure SetupFmOperator(var op: TFmOpState; freq, outputLevel: Double;
  attackMs, decayMs, releaseMs: Integer; sustainLevel: Double;
  kind: OpKind; pitchEnvSemis: Double; pitchEnvDecayMs: Integer);
begin
  op.Freq := freq;
  op.OutputLevel := outputLevel;
  op.Phase := 0;
  op.LastOutput := 0;
  op.EnvLevel := 0;
  op.State := vsAttack;
  op.SamplePos := 0;
  op.SustainLevel := sustainLevel;
  // Widen to Int64 before dividing: FSampleRate * attackMs (both plain
  // 32-bit Integers) can overflow well within otherwise-plausible
  // millisecond values (e.g. 44100 * 100000 already exceeds Integer's
  // ~2.1 billion range). Computing the product in 64-bit space and
  // clamping the final result to Integer's range keeps AttackSamples/
  // DecaySamples/ReleaseSamples safe regardless of what the caller
  // passed in.
  op.AttackSamples := Max(1, Min(Int64(High(Integer)), (Int64(FSampleRate) * attackMs) div 1000));
  op.DecaySamples := Max(1, Min(Int64(High(Integer)), (Int64(FSampleRate) * decayMs) div 1000));
  op.ReleaseSamples := Max(1, Min(Int64(High(Integer)), (Int64(FSampleRate) * releaseMs) div 1000));
  op.AttackStep := 1.0 / op.AttackSamples;
  op.DecayStep := (1.0 - sustainLevel) / op.DecaySamples;
  op.ReleaseStep := 0; // computed when release actually begins -- see EnterFmOperatorRelease

  // Phase 6 operator kind + pitch envelope. PitchStartFreq = Freq when there's
  // no offset, so PitchEnvLevel's decay is a no-op for every non-drum patch.
  op.Kind := kind;
  op.PitchEnvLevel := 1.0;
  if pitchEnvSemis <> 0 then
    op.PitchStartFreq := freq * Power(2.0, pitchEnvSemis / 12.0)
  else
    op.PitchStartFreq := freq;
  // Same Int64-widen-then-clamp guard as the ADSR sample counts above, so an
  // extreme pitchEnvDecayMs can't overflow the 32-bit multiply.
  op.PitchEnvStep := 1.0 / Max(1, Min(Int64(High(Integer)), (Int64(FSampleRate) * pitchEnvDecayMs) div 1000));
end;

// Per-operator ADSR state machine -- mirrors AdvanceEnvelope exactly,
// just against TFmOpState instead of TVoice (kept as a separate,
// small, duplicated function rather than a shared generic: TVoice's
// fields are inlined directly rather than nested in a sub-record, so
// sharing one implementation would mean a larger, riskier refactor of
// already-verified Phase 1/2 code for very little benefit -- this
// state machine is ~15 lines).
procedure AdvanceFmOperatorEnvelope(var op: TFmOpState);
begin
  case op.State of
    vsAttack:
    begin
      op.EnvLevel := op.EnvLevel + op.AttackStep;
      Inc(op.SamplePos);
      if op.SamplePos >= op.AttackSamples then
      begin
        op.EnvLevel := 1.0;
        op.State := vsDecay;
        op.SamplePos := 0;
      end;
    end;
    vsDecay:
    begin
      op.EnvLevel := op.EnvLevel - op.DecayStep;
      Inc(op.SamplePos);
      if op.SamplePos >= op.DecaySamples then
      begin
        // A SustainLevel of 0 (e.g. the bell factory patch, which decays
        // all the way to silence even while held) should retire this
        // operator to vsIdle right away, not leave it "stuck" in
        // vsSustain at EnvLevel=0 forever -- FmVoiceStillAudible checks
        // State <> vsIdle to decide whether a carrier could still be
        // audible, so a zero-sustain carrier stuck in vsSustain would
        // keep its whole voice marked Active indefinitely (and
        // soundStats()'s activeVoices overcounting) even though it's
        // already fully silent.
        if op.SustainLevel <= 0 then
        begin
          op.EnvLevel := 0;
          op.State := vsIdle;
        end
        else
        begin
          op.EnvLevel := op.SustainLevel;
          op.State := vsSustain;
        end;
        op.SamplePos := 0;
      end;
    end;
    vsRelease:
    begin
      op.EnvLevel := op.EnvLevel - op.ReleaseStep;
      Inc(op.SamplePos);
      if (op.SamplePos >= op.ReleaseSamples) or (op.EnvLevel <= 0) then
      begin
        op.EnvLevel := 0;
        op.State := vsIdle;
      end;
    end;
  end;
  if Abs(op.EnvLevel) < 1e-15 then op.EnvLevel := 0; // denormal protection, same as AdvanceEnvelope
end;

// Enters the release stage from whatever envelope level the operator is
// actually at -- same rationale as EnterRelease.
procedure EnterFmOperatorRelease(var op: TFmOpState);
begin
  op.State := vsRelease;
  op.SamplePos := 0;
  op.ReleaseStep := op.EnvLevel / op.ReleaseSamples;
end;

// Generates one operator's raw phase-modulated sine sample (envelope
// NOT applied here -- callers apply op.EnvLevel themselves, same
// division of responsibility as NextOscillatorSample/RenderVoiceSample)
// and advances its phase accumulator. phaseModIn is a phase OFFSET in
// radians (not a 0..1 phase fraction) -- the standard phase-modulation
// formulation, and why it can be any real value without wraparound:
// only the operator's own running Phase needs to stay bounded for
// float precision over a long-held note.
function NextFmOperatorRawSample(var op: TFmOpState; phaseModIn: Double): Double;
var
  effFreq: Double;
begin
  // Phase 6: a noise operator ignores phase, ratio, pitch envelope and any
  // incoming phase modulation -- it's a raw white-noise source (drum snares/
  // hats). Its amplitude envelope is still advanced by the caller via
  // AdvanceFmOperatorEnvelope, exactly like a sine operator.
  if op.Kind = okNoise then
    Exit(NextNoiseSample);

  Result := Sin(2 * Pi * op.Phase + phaseModIn);

  // Phase 6 pitch envelope: sweep the effective frequency from PitchStartFreq
  // down to the steady-state Freq as PitchEnvLevel decays 1 -> 0 (the kick/tom
  // "drop"). With no pitch envelope PitchStartFreq = Freq, so effFreq = Freq
  // every sample and this is a no-op -- every pre-Phase-6 patch is unchanged.
  if op.PitchEnvLevel > 0 then
  begin
    effFreq := op.Freq + (op.PitchStartFreq - op.Freq) * op.PitchEnvLevel;
    op.PitchEnvLevel := op.PitchEnvLevel - op.PitchEnvStep;
    if op.PitchEnvLevel < 0 then op.PitchEnvLevel := 0;
  end
  else
    effFreq := op.Freq;

  op.Phase := op.Phase + effFreq / FSampleRate;
  if op.Phase >= 1.0 then
    op.Phase := op.Phase - Floor(op.Phase);
end;

// Algorithm 0 (task 3.3): classic 2-operator modulator->carrier chain.
// Op0 is the modulator (with operator-1 self-feedback, task 3.4); Op1
// is the sole carrier. Ops[2]/[3] are unused by this algorithm.
function RenderAlgorithm0(var voice: TFmVoice): Double;
var
  fbPhase, op0Raw, op0Out, op1Raw, op1Out: Double;
begin
  fbPhase := voice.Feedback * voice.Ops[0].LastOutput * FM_FEEDBACK_SCALE;
  op0Raw := NextFmOperatorRawSample(voice.Ops[0], fbPhase);
  op0Out := op0Raw * voice.Ops[0].EnvLevel;
  voice.Ops[0].LastOutput := op0Out;

  op1Raw := NextFmOperatorRawSample(voice.Ops[1], op0Out * voice.Ops[0].OutputLevel * FM_MOD_INDEX_SCALE);
  op1Out := op1Raw * voice.Ops[1].EnvLevel;
  voice.Ops[1].LastOutput := op1Out;

  Result := op1Out * voice.Ops[1].OutputLevel;
end;

// Algorithm 1 (task 3.3): parallel additive -- every operator is an
// independent carrier summed directly (drawbar-organ style), with
// operator-1 self-feedback (task 3.4) added as Op0's only phase input.
function RenderAlgorithm1(var voice: TFmVoice): Double;
var
  i: Integer;
  fbPhase, raw, out_: Double;
begin
  Result := 0;
  for i := 0 to 3 do
  begin
    if i = 0 then
      fbPhase := voice.Feedback * voice.Ops[0].LastOutput * FM_FEEDBACK_SCALE
    else
      fbPhase := 0;
    raw := NextFmOperatorRawSample(voice.Ops[i], fbPhase);
    out_ := raw * voice.Ops[i].EnvLevel;
    voice.Ops[i].LastOutput := out_;
    Result := Result + out_ * voice.Ops[i].OutputLevel;
  end;
end;

// Algorithm 2 (task 3.3): 4-operator serial chain, Op0->Op1->Op2->Op3
// (carrier), with operator-1 self-feedback (task 3.4) on Op0, the
// deepest modulator.
function RenderAlgorithm2(var voice: TFmVoice): Double;
var
  fbPhase, o0Raw, o0Out, o1Raw, o1Out, o2Raw, o2Out, o3Raw, o3Out: Double;
begin
  fbPhase := voice.Feedback * voice.Ops[0].LastOutput * FM_FEEDBACK_SCALE;
  o0Raw := NextFmOperatorRawSample(voice.Ops[0], fbPhase);
  o0Out := o0Raw * voice.Ops[0].EnvLevel;
  voice.Ops[0].LastOutput := o0Out;

  o1Raw := NextFmOperatorRawSample(voice.Ops[1], o0Out * voice.Ops[0].OutputLevel * FM_MOD_INDEX_SCALE);
  o1Out := o1Raw * voice.Ops[1].EnvLevel;
  voice.Ops[1].LastOutput := o1Out;

  o2Raw := NextFmOperatorRawSample(voice.Ops[2], o1Out * voice.Ops[1].OutputLevel * FM_MOD_INDEX_SCALE);
  o2Out := o2Raw * voice.Ops[2].EnvLevel;
  voice.Ops[2].LastOutput := o2Out;

  o3Raw := NextFmOperatorRawSample(voice.Ops[3], o2Out * voice.Ops[2].OutputLevel * FM_MOD_INDEX_SCALE);
  o3Out := o3Raw * voice.Ops[3].EnvLevel;
  voice.Ops[3].LastOutput := o3Out;

  Result := o3Out * voice.Ops[3].OutputLevel;
end;

// True once at least one of the current algorithm's CARRIER operators
// (see FM_ALGORITHM_CARRIERS) hasn't finished its release -- i.e. could
// still be producing audible output. A non-carrier (modulator)
// finishing early or late doesn't matter: it never contributes directly
// to Result, only via modulation depth while it's still active.
function FmVoiceStillAudible(const voice: TFmVoice): Boolean;
var
  opIdx: Integer;
begin
  for opIdx := 0 to 3 do
    if (opIdx in FM_ALGORITHM_CARRIERS[voice.Algorithm]) and (voice.Ops[opIdx].State <> vsIdle) then
      Exit(True);
  Result := False;
end;

// Top-level per-sample entry point for a synth channel's FM voice --
// the Phase 3 replacement for RenderVoiceSample when rendering
// FSynthVoices. Dispatches to the patch's algorithm, applies velocity,
// advances every operator's envelope (uniformly, regardless of
// algorithm -- unused operators in algorithms 0's Ops[2]/[3] simply sit
// idle forever, which is harmless since they're never read), and
// deactivates the voice once nothing audible remains.
function RenderFmVoiceSample(var voice: TFmVoice): Double;
var
  i: Integer;
begin
  case voice.Algorithm of
    1: Result := RenderAlgorithm1(voice);
    2: Result := RenderAlgorithm2(voice);
  else
    Result := RenderAlgorithm0(voice); // Algorithm 0 (and any unrecognized id) -- the default 2-op chain
  end;
  Result := Result * voice.Volume * AMPLITUDE_FM_SYNTH;

  for i := 0 to 3 do
    AdvanceFmOperatorEnvelope(voice.Ops[i]);

  if not FmVoiceStillAudible(voice) then
    voice.Active := False;
end;

// Arms all 4 operators of a synth channel's FM voice for note-on from
// its currently-installed patch (task 3.5) -- the FM equivalent of
// SetupVoiceForNoteOn.
procedure SetupFmVoiceForNoteOn(var voice: TFmVoice; const patch: TPatch; baseFreq, volume: Double);
var
  i: Integer;
begin
  // Normalize any unrecognized algorithm id to 0 HERE, once, at note-on
  // -- rather than letting RenderFmVoiceSample's case-else silently
  // fall back to algorithm 0 while FmVoiceStillAudible indexes
  // FM_ALGORITHM_CARRIERS[voice.Algorithm] (array[0..2]) with no such
  // fallback. Normalizing the stored value keeps both call sites in
  // agreement and guarantees that index is always in bounds.
  if (patch.Algorithm < 0) or (patch.Algorithm > 2) then
    voice.Algorithm := 0
  else
    voice.Algorithm := patch.Algorithm;
  voice.Feedback := patch.Feedback;
  voice.Volume := volume;
  for i := 0 to 3 do
  begin
    SetupFmOperator(voice.Ops[i], baseFreq * patch.Operators[i].Ratio + patch.Operators[i].Detune,
      patch.Operators[i].OutputLevel, patch.Operators[i].AttackMs, patch.Operators[i].DecayMs,
      patch.Operators[i].ReleaseMs, patch.Operators[i].SustainLevel,
      patch.Operators[i].Kind, patch.Operators[i].PitchEnvSemis, patch.Operators[i].PitchEnvDecayMs);
  end;
  Inc(FNextNoteId);
  voice.NoteId := FNextNoteId;
  voice.Active := True;
end;

// Releases every operator in a synth channel's FM voice (task 3.4/3.5's
// note-off path) -- all 4 enter release together, though each will
// reach vsIdle on its own per-operator schedule (see
// FmVoiceStillAudible for why that's fine).
procedure EnterFmVoiceRelease(var voice: TFmVoice);
var
  i: Integer;
begin
  for i := 0 to 3 do
    if voice.Ops[i].State in [vsAttack, vsDecay, vsSustain] then
      EnterFmOperatorRelease(voice.Ops[i]);
end;

// Phase 3 factory patches (task 3.8) -- replaces Phase 2's placeholder
// waveform/level pairings with real multi-operator FM parameters.
// patchId is looked up by name in synthPatchNative; synthSetPatchNative
// calls this again to build the actual TPatch to install. Tunings below
// are principled starting points based on well-known FM patch design
// conventions (bright/fast-decaying modulator over a warmer sustained
// carrier for epiano; inharmonic modulator ratio for bell; parallel
// stacked-harmonic carriers for organ; etc) -- refine by ear during the
// Phase 3 listening pass (task 3.9) if something doesn't sound right.
function BuildFactoryPatch(patchId: Integer): TPatch;
begin
  FillChar(Result, SizeOf(Result), 0);
  case patchId of
    0: // epiano -- 2-op chain: a moderate 3:1 modulator that decays
       // away completely (SustainLevel 0 -- the classic bright "chiff"
       // on attack that fades) layered over a warmer, longer-sustained
       // fundamental carrier. Originally used a 14:1 modulator, which
       // is far too high a ratio for an EP -- it produces so much high
       // harmonic content that it sounds metallic/toy-like ("pingy")
       // rather than Rhodes/DX-EPiano-like; classic FM electric pianos
       // use modulator ratios in the 2:1-4:1 range instead.
    begin
      Result.Algorithm := 0;
      Result.Feedback := 0.05;
      Result.Operators[0] := MakeFmOperator(3.0, 0, 0.75, 2, 200, 200, 0.0);
      Result.Operators[1] := MakeFmOperator(1.0, 0, 1.0, 2, 600, 400, 0.55);
    end;
    1: // bass -- 2-op chain: a 2:1 modulator adds a bright transient
       // "pluck" that decays away completely (SustainLevel 0) over a
       // punchy, strongly-sustained fundamental carrier; a bit of
       // feedback for extra edge. Originally used a 1:1 modulator,
       // which mostly just distorts the fundamental (a "buzzy sine")
       // rather than adding a separate percussive transient -- 2:1
       // gives a real pluck instead.
    begin
      Result.Algorithm := 0;
      Result.Feedback := 0.2;
      Result.Operators[0] := MakeFmOperator(2.0, 0, 0.4, 3, 90, 120, 0.0);
      Result.Operators[1] := MakeFmOperator(1.0, 0, 1.0, 3, 60, 200, 0.85);
    end;
    2: // bell -- 2-op chain with an inharmonic (non-integer ratio)
       // modulator for a metallic ring; both operators decay all the
       // way to silence (SustainLevel 0) even while the key is held,
       // like a real struck bell.
    begin
      Result.Algorithm := 0;
      Result.Feedback := 0.1;
      Result.Operators[0] := MakeFmOperator(3.5, 0, 0.8, 2, 2500, 400, 0.0);
      Result.Operators[1] := MakeFmOperator(1.0, 0, 1.0, 2, 3000, 500, 0.0);
    end;
    3: // brass -- simplified to a 2-op chain (real FM brass patches are
       // often surprisingly simple structures, not long serial chains,
       // which tend to push the sound into buzz/growl/harshness rather
       // than brass): a unison (1:1, harmonic) modulator with a slow
       // "swell" attack and strong sustain, so modulation depth -- and
       // therefore brightness -- keeps evolving as the note develops,
       // plus some feedback for extra edge, over a similarly
       // slow-attack, strongly-sustained carrier.
    begin
      Result.Algorithm := 0;
      Result.Feedback := 0.3;
      Result.Operators[0] := MakeFmOperator(1.0, 0, 0.45, 70, 200, 150, 0.65);
      Result.Operators[1] := MakeFmOperator(1.0, 0, 1.0, 80, 150, 150, 0.85);
    end;
    4: // organ -- parallel additive: drawbar-style stacked harmonics
       // (1st/2nd/3rd/4th) at descending fixed levels, near-instant
       // attack/release like a real electric/pipe organ. This is
       // genuinely additive synthesis (sin(f)+sin(2f)+sin(3f)+sin(4f))
       // built out of FM operators with zero modulation between them,
       // rather than FM in the phase-modulation sense -- which is
       // exactly how real tonewheel/drawbar organs are approximated,
       // and part of why this patch already sounds convincing.
    begin
      Result.Algorithm := 1;
      Result.Feedback := 0;
      Result.Operators[0] := MakeFmOperator(1.0, 0, 0.9, 5, 5, 30, 1.0);
      Result.Operators[1] := MakeFmOperator(2.0, 0, 0.5, 5, 5, 30, 1.0);
      Result.Operators[2] := MakeFmOperator(3.0, 0, 0.3, 5, 5, 30, 1.0);
      Result.Operators[3] := MakeFmOperator(4.0, 0, 0.2, 5, 5, 30, 1.0);
    end;
    5: // sine -- diagnostic patch: a single pure carrier at unity
       // ratio, full sustain, quick attack/release, and no modulator
       // (Op0 left at its zeroed/silent default) -- nothing to
       // interfere with using this as a tuning/pitch reference. Pair
       // with synthChannelFreq() to directly verify the engine
       // produces the expected frequency for a given note, rather
       // than trusting it by ear alone.
    begin
      Result.Algorithm := 0;
      Result.Feedback := 0;
      Result.Operators[1] := MakeFmOperator(1.0, 0, 1.0, 2, 2, 50, 1.0);
    end;
    6: // subbass -- deep, clean sub for drum & bass / synth basslines.
       // 2-op chain: a low-level 2:1 modulator that decays away almost
       // immediately adds only a subtle attack bite (so the note still
       // reads on small speakers that can't reproduce the fundamental),
       // over a strongly-sustained pure 1:1 sine carrier that carries the
       // sub weight. No feedback -- kept clean, not gritty (see "reese"
       // for the gritty variant).
    begin
      Result.Algorithm := 0;
      Result.Feedback := 0;
      Result.Operators[0] := MakeFmOperator(2.0, 0, 0.18, 2, 60,  60,  0.0);
      Result.Operators[1] := MakeFmOperator(1.0, 0, 1.0,  2, 120, 150, 0.92);
    end;
    7: // reese -- the classic detuned, growling drum & bass bass. Parallel
       // additive (algorithm 1) of two near-unison carriers whose Detune
       // (-0.6 Hz / +0.6 Hz -- the FIRST factory use of the Detune field)
       // beat against each other for the signature slow movement, plus a
       // 2:1 harmonic for body. Heavy operator-1 self-feedback (0.6 ->
       // 2.4 rad) drives Op0 toward a gritty sawtooth so the whole thing
       // snarls. NOTE: the LFO-swept "wobble" that usually rides on top of
       // a Reese is a Phase 4 feature -- this is the raw static Reese tone
       // until the LFO lands.
    begin
      Result.Algorithm := 1;
      Result.Feedback := 0.6;
      Result.Operators[0] := MakeFmOperator(1.0, -0.6, 0.9,  3, 200, 200, 0.9);
      Result.Operators[1] := MakeFmOperator(1.0,  0.6, 0.9,  3, 200, 200, 0.9);
      Result.Operators[2] := MakeFmOperator(2.0,  0,   0.25, 3, 200, 200, 0.9);
    end;
    8: // clav -- bright, plucky, angular comp/lead (the funk-guitar-style
       // Talking Heads lines). 2-op chain: a bright 3:1 modulator that
       // decays to silence gives the initial "pluck"/spike, over a
       // short-sustain carrier so held notes don't ring -- staccato and
       // percussive by nature.
    begin
      Result.Algorithm := 0;
      Result.Feedback := 0.15;
      Result.Operators[0] := MakeFmOperator(3.0, 0, 0.7, 1, 80,  60,  0.0);
      Result.Operators[1] := MakeFmOperator(1.0, 0, 1.0, 1, 200, 120, 0.25);
    end;
    9: // stab -- fast, punchy funk/horn hit (the attack "brass" can't give,
       // since that patch is a slow swell). 2-op chain, 1:1 modulator for a
       // harmonically-rich body, but FAST attack (2 ms) and short decay to
       // a low sustain so it reads as a stab rather than a held chord.
    begin
      Result.Algorithm := 0;
      Result.Feedback := 0.2;
      Result.Operators[0] := MakeFmOperator(1.0, 0, 0.55, 2, 110, 90, 0.15);
      Result.Operators[1] := MakeFmOperator(1.0, 0, 1.0,  2, 120, 90, 0.2);
    end;
    10: // pad -- warm, slowly-evolving synth pad (the Eno/ambient texture).
        // Parallel additive of two near-unison carriers detuned +/-0.3 Hz
        // for slow chorus-like movement, plus quieter 2:1 and 3:1 partials
        // (the 3:1 also detuned) for air and shimmer. Slow attacks and long
        // releases so chords bloom in and fade out. All movement here comes
        // purely from operator detuning -- a real slow LFO is Phase 4.
    begin
      Result.Algorithm := 1;
      Result.Feedback := 0.05;
      Result.Operators[0] := MakeFmOperator(1.0, -0.3, 0.6,  400, 400, 900,  0.85);
      Result.Operators[1] := MakeFmOperator(1.0,  0.3, 0.6,  500, 400, 900,  0.85);
      Result.Operators[2] := MakeFmOperator(2.0,  0,   0.22, 600, 400, 900,  0.8);
      Result.Operators[3] := MakeFmOperator(3.0,  0.5, 0.12, 700, 400, 1000, 0.75);
    end;
    11: // kick -- Phase 6. A single sine carrier (algorithm 0, Op1) with a
        // +36-semitone pitch envelope decaying over 55 ms (the punchy
        // downward "thump") and a fast amplitude decay to silence. Op0 is
        // silent, so there's no FM -- just a clean pitched sine drop. Play
        // it low (e.g. MIDI 36, C2).
    begin
      Result.Algorithm := 0;
      Result.Feedback := 0;
      Result.Operators[1] := MakeFmOperator(1.0, 0, 1.0, 1, 130, 60, 0.0, okSine, 36, 55);
    end;
    12: // snare -- Phase 6. Parallel additive (algorithm 1) of a white-noise
        // operator (the "crack", fast decay) plus a tuned sine "body" at the
        // note pitch. Play it around D3-E3 for a typical snare body.
    begin
      Result.Algorithm := 1;
      Result.Feedback := 0;
      Result.Operators[0] := MakeFmOperator(1.0, 0, 0.8, 1, 130, 90, 0.0, okNoise, 0, 0);
      Result.Operators[1] := MakeFmOperator(1.0, 0, 0.5, 1, 90,  90, 0.0, okSine,  0, 0);
    end;
    13: // hat -- Phase 6. A single short white-noise burst (algorithm 0,
        // Op1 = noise). Shorten/lengthen the decay for closed vs open hats.
    begin
      Result.Algorithm := 0;
      Result.Feedback := 0;
      Result.Operators[1] := MakeFmOperator(1.0, 0, 0.7, 1, 40, 25, 0.0, okNoise, 0, 0);
    end;
    14: // tom -- Phase 6. Like kick but a smaller pitch drop (+24 semis) and
        // a longer body, so it reads as a pitched drum rather than a thump.
    begin
      Result.Algorithm := 0;
      Result.Feedback := 0;
      Result.Operators[1] := MakeFmOperator(1.0, 0, 1.0, 1, 280, 120, 0.0, okSine, 24, 90);
    end;
  else
    // Unreachable given synthPatchNative's validated name->id mapping;
    // falls back to a plain sine carrier rather than silence/a crash.
    Result.Algorithm := 0;
    Result.Operators[1] := MakeFmOperator(1.0, 0, 1.0, 5, 200, 200, 0.7);
  end;
end;

// The mixer (task 1.7): sums every active voice's next sample, applies
// the headroom clip, quantizes to 16-bit PCM. Called once per stream
// buffer (i.e. once per CHUNK_MS), from the audio thread only.
procedure AdvanceSequenceIfNeeded(ch: Integer); forward;

procedure RenderMixChunk(var buf: TArray<Byte>);
var
  i, s, ch: Integer;
  mixSample: Double;
  t0, t1: Int64;
begin
  QueryPerformanceCounter(t0);
  for s := 0 to FChunkSamples - 1 do
  begin
    mixSample := 0;
    for i := 0 to NUM_VOICES - 1 do
      if FVoices[i].Active then
        mixSample := mixSample + RenderVoiceSample(FVoices[i]);
    for ch := 0 to NUM_SEQ_CHANNELS - 1 do
    begin
      // Re-arm at sample resolution so notes shorter than CHUNK_MS don't
      // get padded to the next buffer boundary (no-op when voice active).
      AdvanceSequenceIfNeeded(ch);
      if FSeqVoices[ch].Active then
        mixSample := mixSample + RenderVoiceSample(FSeqVoices[ch]);
    end;
    for ch := 0 to NUM_SYNTH_CHANNELS - 1 do
      if FSynthVoices[ch].Active then
        mixSample := mixSample + RenderFmVoiceSample(FSynthVoices[ch]);
    PutSample(buf, s, Trunc(SoftClip(mixSample)));
  end;
  QueryPerformanceCounter(t1);
  // TInterlocked (not plain Inc/assignment) even though this is the
  // only writer: on Win32 a 64-bit Inc/assignment isn't a single atomic
  // instruction (two 32-bit writes), so a concurrent TInterlocked.Read
  // from the VM thread (see soundStatsNative) could observe a torn
  // value mid-update. Add/Exchange match the Read side's atomicity.
  TInterlocked.Add(FTotalRenderTicks, t1 - t0);
  TInterlocked.Exchange(FLastBufferRenderTicks, t1 - t0);
  TInterlocked.Increment(FBuffersMixed);
end;

// Advances sequencer channel `ch` to its next note once its current
// note's voice has gone idle (or immediately, on first load / after a
// rest). A "rest" (freq <= 0) still runs a silent note through the
// exact same ADSR/auto-off cycle -- see the Volume=0 call below -- so
// the idle-triggered advance mechanism handles rests with zero
// special-casing. Each channel is fully independent, so e.g. a melody
// on channel 0 and a bass line on channel 1 advance on their own
// separate schedules.
procedure AdvanceSequenceIfNeeded(ch: Integer);
var
  note: TSeqNote;
  waveKind: TWaveformKind;
begin
  if FSeqVoices[ch].Active then Exit;
  if (FSeqNotes[ch] = nil) or (Length(FSeqNotes[ch].Notes) = 0) then Exit;

  Inc(FSeqIndex[ch]);
  if FSeqIndex[ch] >= Length(FSeqNotes[ch].Notes) then
  begin
    if FSeqLoop[ch] then
      FSeqIndex[ch] := 0
    else
    begin
      FreeAndNil(FSeqNotes[ch]);
      Exit;
    end;
  end;

  note := FSeqNotes[ch].Notes[FSeqIndex[ch]];
  if note.Freq <= 0 then
  begin
    SetupVoiceForNoteOn(FSeqVoices[ch], wkPulse25, 1, 1, 0, 0, note.DurationMs);
    Exit;
  end;

  waveKind := WaveTypeToKind(note.WaveType);
  SetupVoiceForNoteOn(FSeqVoices[ch], waveKind, note.Freq, note.Freq,
    WaveformBaseAmplitude(waveKind), FSeqVolume[ch], note.DurationMs);
end;

// Applies one command to the audio-thread-owned voice/sequencer state.
// Only ever called from the audio thread.
procedure ApplyCommand(const cmd: TSoundCommand);
var
  idx, ch: Integer;
begin
  case cmd.Kind of
    sckNoteOn:
    begin
      idx := AllocateVoice;
      SetupVoiceForNoteOn(FVoices[idx], cmd.WaveKind, cmd.Freq, cmd.EndFreq,
        cmd.Amplitude, cmd.Volume, cmd.DurationMs);
    end;
    sckStopAll:
    begin
      for idx := 0 to NUM_VOICES - 1 do
        FVoices[idx].Active := False;
      for ch := 0 to NUM_SEQ_CHANNELS - 1 do
      begin
        FSeqVoices[ch].Active := False;
        FreeAndNil(FSeqNotes[ch]);
      end;
      for ch := 0 to NUM_SYNTH_CHANNELS - 1 do
        FSynthVoices[ch].Active := False;
    end;
    sckLoadSequence:
    begin
      ch := cmd.Channel;
      Assert((ch >= 0) and (ch < NUM_SEQ_CHANNELS), 'sckLoadSequence: channel out of range');
      FreeAndNil(FSeqNotes[ch]);
      FSeqNotes[ch] := TSeqNoteArray(cmd.SeqData); // ownership transferred here
      FSeqLoop[ch] := cmd.SeqLoop;
      FSeqVolume[ch] := cmd.Volume;
      FSeqIndex[ch] := -1;
      FSeqVoices[ch].Active := False; // (re)armed by AdvanceSequenceIfNeeded this same tick
    end;
    sckStopSequence:
    begin
      Assert((cmd.Channel = -1) or ((cmd.Channel >= 0) and (cmd.Channel < NUM_SEQ_CHANNELS)),
        'sckStopSequence: channel out of range');
      if cmd.Channel < 0 then
      begin
        // No channel specified -- stop every sequencer channel (matches
        // the old single-channel stopSequence()'s "stop the music"
        // semantics from before multi-channel existed).
        for ch := 0 to NUM_SEQ_CHANNELS - 1 do
        begin
          FSeqVoices[ch].Active := False;
          FreeAndNil(FSeqNotes[ch]);
        end;
      end
      else
      begin
        FSeqVoices[cmd.Channel].Active := False;
        FreeAndNil(FSeqNotes[cmd.Channel]);
      end;
    end;
    sckSynthNoteOn:
    begin
      // Monophonic per channel, like the sequencer channels: a new
      // note-on replaces whatever was already sounding on this channel
      // rather than stealing a voice from the general SFX pool. Reads
      // the channel's CURRENT patch (set by a prior synthSetPatch, or
      // the default armed in EnsureAudioReady) -- patches persist across
      // notes like a MIDI program change. Phase 3: real multi-operator
      // FM voice setup, replacing the Phase 2 single-oscillator model.
      ch := cmd.Channel;
      Assert((ch >= 0) and (ch < NUM_SYNTH_CHANNELS), 'sckSynthNoteOn: channel out of range');
      SetupFmVoiceForNoteOn(FSynthVoices[ch], FSynthPatches[ch], cmd.Freq, cmd.Volume);
    end;
    sckSynthNoteOff:
    begin
      ch := cmd.Channel;
      Assert((ch >= 0) and (ch < NUM_SYNTH_CHANNELS), 'sckSynthNoteOff: channel out of range');
      if FSynthVoices[ch].Active then
        EnterFmVoiceRelease(FSynthVoices[ch]);
    end;
    sckSynthSetPatch:
    begin
      Assert((cmd.Channel >= 0) and (cmd.Channel < NUM_SYNTH_CHANNELS), 'sckSynthSetPatch: channel out of range');
      FSynthPatches[cmd.Channel] := cmd.Patch;
    end;
  end;
end;

procedure DrainCommands;
var
  cmd: TSoundCommand;
begin
  while FQueue.TryPop(cmd) do
    ApplyCommand(cmd);
end;

// MMCSS (Multimedia Class Scheduler Service) -- not wrapped by Delphi's
// RTL, so declared directly against avrt.dll (present on Vista+). This
// is the standard Windows mechanism real-time audio threads use to get
// genuine pro-audio-class scheduling guarantees; plain
// THREAD_PRIORITY_HIGHEST alone is a priority *within* the normal
// scheduling class and can still be starved under system load (focus
// changes, DWM composition, other processes) -- exactly the failure
// mode a real windowed game can hit that the Phase 0 console spike,
// with no window/DWM/focus competing for scheduler time, never could.
function AvSetMmThreadCharacteristicsW(TaskName: PWideChar; var TaskIndex: DWORD): THandle; stdcall; external 'avrt.dll';
function AvSetMmThreadPriority(AvrtHandle: THandle; Priority: Integer): BOOL; stdcall; external 'avrt.dll';
function AvRevertMmThreadCharacteristics(AvrtHandle: THandle): BOOL; stdcall; external 'avrt.dll';

procedure TSoundAudioThread.Execute;
var
  i, ch, doneCount: Integer;
  waitResult: DWORD;
  mmcssTaskIndex: DWORD;
  mmcssHandle: THandle;
begin
  // Real-time-ish audio threads should get elevated priority so the OS
  // scheduler is less likely to delay a refill under system load --
  // validated in the Phase 0 spike, but that spike was a headless
  // console app with no window/DWM/focus-change competing for scheduler
  // time. Once embedded in a real windowed game, plain
  // THREAD_PRIORITY_HIGHEST alone proved insufficient (soundStats()
  // showed real bufferUnderruns despite <1% audio CPU cost -- a
  // starvation signature, not a compute-cost one), so also register
  // with MMCSS for a genuine pro-audio scheduling guarantee.
  // Mask all arithmetic FP exceptions on the audio thread. Worker threads
  // start with Delphi's default 8087/MXCSR word (invalid/zerodivide/
  // overflow UNMASKED), unlike the VM thread which masks them (Suto calls
  // SetExceptionMask(exAllArithmeticExceptions)). Without this, any NaN/Inf
  // that ever reaches this thread's float math raises an exception that
  // escapes Execute's try/finally and permanently kills the audio thread
  // (all sound stops until the app restarts). Boundary sanitizing
  // (ClampNum) keeps NaN out in the first place; this is the systemic
  // backstop so a stray bad float degrades to silence, never a dead thread.
  SetExceptionMask(exAllArithmeticExceptions);

  SetThreadPriority(GetCurrentThread, THREAD_PRIORITY_HIGHEST);
  mmcssTaskIndex := 0;
  mmcssHandle := AvSetMmThreadCharacteristicsW('Pro Audio', mmcssTaskIndex);
  if mmcssHandle <> 0 then
    AvSetMmThreadPriority(mmcssHandle, AVRT_PRIORITY_CRITICAL);
  // If MMCSS registration fails for any reason (should be rare on
  // Vista+), mmcssHandle stays 0 and we just fall back to the plain
  // THREAD_PRIORITY_HIGHEST already set above -- no hard failure.

  try
    while not Terminated do
    begin
      waitResult := WaitForSingleObject(FEvent, 100);
      if Terminated then Break;
      if waitResult <> WAIT_OBJECT_0 then Continue;

      doneCount := 0;
      for i := 0 to NUM_STREAM_BUFFERS - 1 do
        if (FHdr[i].dwFlags and WHDR_DONE) <> 0 then
          Inc(doneCount);
      // Objective underrun signal (lesson from Phase 0): if EVERY buffer is
      // done at once, the driver has completely drained its queue and is
      // waiting on us. Deliberately NOT the weaker "woke up late" heuristic
      // the Phase 0 spike initially used before a review flagged it.
      if doneCount >= NUM_STREAM_BUFFERS then
        TInterlocked.Increment(FBufferUnderruns);
      // High-water mark -- an early warning sign even before doneCount
      // actually reaches NUM_STREAM_BUFFERS (a real underrun). Single
      // writer (this thread) so a plain compare + TInterlocked.Exchange is
      // enough; Exchange used for consistency with the other counters'
      // cross-thread reads from soundStats().
      if doneCount > FMaxDoneBuffersObserved then
        TInterlocked.Exchange(FMaxDoneBuffersObserved, doneCount);

      for i := 0 to NUM_STREAM_BUFFERS - 1 do
      begin
        if (FHdr[i].dwFlags and WHDR_DONE) <> 0 then
        begin
          DrainCommands;
          for ch := 0 to NUM_SEQ_CHANNELS - 1 do
            AdvanceSequenceIfNeeded(ch);
          RenderMixChunk(FBuf[i]);
          // Buffer stays prepared for its whole lifetime (prepared once in
          // EnsureAudioReady, unprepared once in FreeSound) -- just clear
          // WHDR_DONE and resubmit, no per-refill prepare/unprepare.
          FHdr[i].dwFlags := FHdr[i].dwFlags and not WHDR_DONE;
          if waveOutWrite(FWaveOut, @FHdr[i], SizeOf(TWaveHdr)) <> MMSYSERR_NOERROR then
          begin
            // Driver didn't take the buffer; restore WHDR_DONE so the next
            // tick re-attempts this slot instead of losing it from rotation.
            FHdr[i].dwFlags := FHdr[i].dwFlags or WHDR_DONE;
            TInterlocked.Increment(FWriteFailures);
          end;
        end;
      end;
    end;
  finally
    if mmcssHandle <> 0 then
      AvRevertMmThreadCharacteristics(mmcssHandle);
  end;
end;

// Lazily initializes the streaming engine + starts the audio thread on
// first use (mirrors the old InitAudio's lazy-init timing exactly, so
// scripts that never play a sound pay zero startup cost).
function EnsureAudioReady: Boolean;
var
  fmt: TWaveFormatEx;
  i, j: Integer;
  mmr: MMRESULT;
begin
  if FReady then Exit(True);
  if FInitFailed then Exit(False);

  FChunkSamples := (FSampleRate * CHUNK_MS) div 1000;
  FChunkBytes := FChunkSamples * 2; // 16-bit mono

  FillChar(fmt, SizeOf(fmt), 0);
  fmt.wFormatTag := WAVE_FORMAT_PCM;
  fmt.nChannels := 1;
  fmt.nSamplesPerSec := FSampleRate;
  fmt.wBitsPerSample := 16;
  fmt.nBlockAlign := 2;
  fmt.nAvgBytesPerSec := FSampleRate * 2;

  FEvent := CreateEvent(nil, False, False, nil); // auto-reset, initially non-signaled
  if FEvent = 0 then
  begin
    FInitFailed := True;
    Exit(False);
  end;

  mmr := waveOutOpen(@FWaveOut, WAVE_MAPPER, @fmt, DWORD_PTR(FEvent), 0, CALLBACK_EVENT);
  if mmr <> MMSYSERR_NOERROR then
  begin
    CloseHandle(FEvent);
    FEvent := 0;
    FInitFailed := True;
    Exit(False);
  end;

  for i := 0 to NUM_STREAM_BUFFERS - 1 do
  begin
    SetLength(FBuf[i], FChunkBytes);
    FillChar(FHdr[i], SizeOf(TWaveHdr), 0);
    FHdr[i].lpData := PAnsiChar(@FBuf[i][0]);
    FHdr[i].dwBufferLength := Length(FBuf[i]);
    mmr := waveOutPrepareHeader(FWaveOut, @FHdr[i], SizeOf(TWaveHdr));
    if mmr <> MMSYSERR_NOERROR then
    begin
      // Unwind whatever prior buffers in this loop DID prepare
      // successfully, then close the device/event and report failure --
      // rather than silently falling through to FReady := True on a
      // partially/non-functional stream.
      for j := 0 to i - 1 do
        waveOutUnprepareHeader(FWaveOut, @FHdr[j], SizeOf(TWaveHdr));
      waveOutClose(FWaveOut);
      FWaveOut := 0;
      CloseHandle(FEvent);
      FEvent := 0;
      FInitFailed := True;
      Exit(False);
    end;
    mmr := waveOutWrite(FWaveOut, @FHdr[i], SizeOf(TWaveHdr)); // silent (no active voices yet)
    if mmr <> MMSYSERR_NOERROR then
    begin
      // This buffer's header IS already prepared (the call above
      // succeeded), so unprepare buffers 0..i inclusive this time.
      for j := 0 to i do
        waveOutUnprepareHeader(FWaveOut, @FHdr[j], SizeOf(TWaveHdr));
      waveOutClose(FWaveOut);
      FWaveOut := 0;
      CloseHandle(FEvent);
      FEvent := 0;
      FInitFailed := True;
      Exit(False);
    end;
  end;

  // Default patch for every synth channel, so synthNoteOn() produces
  // audible sound even if a script never calls synthSetPatch() first.
  // Phase 3: a plain single-carrier sine (algorithm 0, Op0 silent --
  // OutputLevel 0 means it contributes no modulation -- Op1 the audible
  // carrier) rather than Phase 2's pulse-wave placeholder, since real
  // FM operators are sine oscillators.
  for i := 0 to NUM_SYNTH_CHANNELS - 1 do
    FSynthPatches[i] := BuildFactoryPatch(-1); // -1 -> BuildFactoryPatch's "else" fallback: a plain sine carrier

  QueryPerformanceFrequency(FTicksPerSec);
  QueryPerformanceCounter(FEngineStartTick);

  FQueue := TSoundCommandQueue.Create;
  FAudioThread := TSoundAudioThread.Create(True);
  FAudioThread.FreeOnTerminate := False;
  FAudioThread.Start;

  FReady := True;
  Result := True;
end;

// Pushes a command, initializing the engine on first use. Returns False
// if the engine couldn't be initialized OR the queue was full (in both
// cases nothing was enqueued, so a caller handing off a heap object via
// cmd.SeqData -- see playSequenceNative -- must free it itself).
function PushSoundCommand(const cmd: TSoundCommand): Boolean;
begin
  Result := False;
  if not EnsureAudioReady then Exit;
  Result := FQueue.TryPush(cmd);
  if not Result then
    TInterlocked.Increment(FDroppedCommands);
end;

// Shared optional-volume-argument parsing for playTone/playSweep/playNoise/
// playSequence (each has a different arg count, so the volume's index
// differs, but the validation/clamping was identical in all four).
// Returns False (and has already called RuntimeError) on a bad volume arg;
// callers must Exit(CreateNilValue) in that case.
function TryReadVolume(argCount, volArgIndex: Integer; args: Suto.pValue;
  const FnName: string; out vol: Double): Boolean;
begin
  vol := 1.0;
  Result := True;
  if argCount > volArgIndex then
  begin
    if not isNumber(args[volArgIndex]) then
    begin
      RuntimeError(FnName + '() volume must be a number (0.0 to 1.0).');
      Result := False;
      Exit;
    end;
    // ClampNum (not a plain < / > clamp) so a NaN volume maps to 1.0
    // rather than slipping through to a voice's Volume and producing NaN
    // samples on the audio thread -- see ClampNum.
    vol := ClampNum(GetNumber(args[volArgIndex]), 0, 1, 1.0);
  end;
end;

function playToneNative(argCount: integer; args: Suto.pValue): TValue;
var
  freq, durMs: Integer;
  vol: Double;
  cmd: TSoundCommand;
begin
  if (argCount < 2) or (argCount > 3) then
  begin
    RuntimeError('playTone() takes 2-3 arguments (frequency, durationMs [, volume]).');
    Exit(CreateNilValue);
  end;
  if (not isNumber(args[0])) or (not isNumber(args[1])) then
  begin
    RuntimeError('playTone() arguments must be numbers.');
    Exit(CreateNilValue);
  end;
  if not TryReadVolume(argCount, 2, args, 'playTone', vol) then
    Exit(CreateNilValue);
  freq := Trunc(GetNumber(args[0]));
  durMs := Trunc(GetNumber(args[1]));
  if (freq < 20) or (freq > 20000) then
  begin
    RuntimeError('playTone() frequency must be between 20 and 20000.');
    Exit(CreateNilValue);
  end;
  if (durMs < 1) or (durMs > 5000) then
  begin
    RuntimeError('playTone() duration must be between 1 and 5000 ms.');
    Exit(CreateNilValue);
  end;

  FillChar(cmd, SizeOf(cmd), 0);
  cmd.Kind := sckNoteOn;
  cmd.WaveKind := wkSquare50;
  cmd.Freq := freq;
  cmd.EndFreq := freq;
  cmd.DurationMs := durMs;
  cmd.Amplitude := AMPLITUDE_SQUARE50;
  cmd.Volume := vol;
  PushSoundCommand(cmd);
  Result := CreateNilValue;
end;

function playSweepNative(argCount: integer; args: Suto.pValue): TValue;
var
  startFreq, endFreq, durMs: Integer;
  vol: Double;
  cmd: TSoundCommand;
begin
  if (argCount < 3) or (argCount > 4) then
  begin
    RuntimeError('playSweep() takes 3-4 arguments (startFreq, endFreq, durationMs [, volume]).');
    Exit(CreateNilValue);
  end;
  if (not isNumber(args[0])) or (not isNumber(args[1])) or
     (not isNumber(args[2])) then
  begin
    RuntimeError('playSweep() arguments must be numbers.');
    Exit(CreateNilValue);
  end;
  if not TryReadVolume(argCount, 3, args, 'playSweep', vol) then
    Exit(CreateNilValue);
  startFreq := Trunc(GetNumber(args[0]));
  endFreq := Trunc(GetNumber(args[1]));
  durMs := Trunc(GetNumber(args[2]));
  if (startFreq < 20) or (startFreq > 20000) or
     (endFreq < 20) or (endFreq > 20000) then
  begin
    RuntimeError('playSweep() frequencies must be between 20 and 20000.');
    Exit(CreateNilValue);
  end;
  if (durMs < 1) or (durMs > 5000) then
  begin
    RuntimeError('playSweep() duration must be between 1 and 5000 ms.');
    Exit(CreateNilValue);
  end;

  FillChar(cmd, SizeOf(cmd), 0);
  cmd.Kind := sckNoteOn;
  cmd.WaveKind := wkSquare50;
  cmd.Freq := startFreq;
  cmd.EndFreq := endFreq;
  cmd.DurationMs := durMs;
  cmd.Amplitude := AMPLITUDE_SQUARE50;
  cmd.Volume := vol;
  PushSoundCommand(cmd);
  Result := CreateNilValue;
end;

function playNoiseNative(argCount: integer; args: Suto.pValue): TValue;
var
  durMs: Integer;
  vol: Double;
  cmd: TSoundCommand;
begin
  if (argCount < 1) or (argCount > 2) then
  begin
    RuntimeError('playNoise() takes 1-2 arguments (durationMs [, volume]).');
    Exit(CreateNilValue);
  end;
  if not isNumber(args[0]) then
  begin
    RuntimeError('playNoise() argument must be a number.');
    Exit(CreateNilValue);
  end;
  if not TryReadVolume(argCount, 1, args, 'playNoise', vol) then
    Exit(CreateNilValue);
  durMs := Trunc(GetNumber(args[0]));
  if (durMs < 1) or (durMs > 5000) then
  begin
    RuntimeError('playNoise() duration must be between 1 and 5000 ms.');
    Exit(CreateNilValue);
  end;

  FillChar(cmd, SizeOf(cmd), 0);
  cmd.Kind := sckNoteOn;
  cmd.WaveKind := wkNoise;
  cmd.Freq := 1; // irrelevant for noise
  cmd.EndFreq := 1;
  cmd.DurationMs := durMs;
  cmd.Amplitude := AMPLITUDE_NOISE_SOLO;
  cmd.Volume := vol;
  PushSoundCommand(cmd);
  Result := CreateNilValue;
end;

function playSequenceNative(argCount: integer; args: Suto.pValue): TValue;
var
  notesArr, noteArr: pObjArray;
  noteCount, i, durMs, waveType, channel: Integer;
  freq: Double;
  doLoop: Boolean;
  vol: Double;
  seq: TSeqNoteArray;
  cmd: TSoundCommand;
begin
  if (argCount < 2) or (argCount > 4) then
  begin
    RuntimeError('playSequence() takes 2-4 arguments (notesArray, loop [, volume [, channel]]).');
    Exit(CreateNilValue);
  end;
  if not isArray(args[0]) then
  begin
    RuntimeError('playSequence() first argument must be an array of [freq, durationMs, waveType?] notes.');
    Exit(CreateNilValue);
  end;
  if not isBoolean(args[1]) then
  begin
    RuntimeError('playSequence() second argument must be a boolean (loop).');
    Exit(CreateNilValue);
  end;
  doLoop := GetBoolean(args[1]);
  if not TryReadVolume(argCount, 2, args, 'playSequence', vol) then
    Exit(CreateNilValue);

  // Optional channel index (4th arg) so independent simultaneous tracks
  // -- e.g. melody on channel 0, bass on channel 1, a stage jingle on
  // channel 2 -- can play at once instead of each new call replacing
  // whatever was already playing. Defaults to channel 0 (the old
  // single-sequence behavior) when omitted.
  channel := 0;
  if argCount > 3 then
  begin
    if not isNumber(args[3]) then
    begin
      RuntimeError('playSequence() channel must be a number.');
      Exit(CreateNilValue);
    end;
    channel := Trunc(GetNumber(args[3]));
    if (channel < 0) or (channel >= NUM_SEQ_CHANNELS) then
    begin
      RuntimeError(Format('playSequence() channel must be between 0 and %d.', [NUM_SEQ_CHANNELS - 1]));
      Exit(CreateNilValue);
    end;
  end;

  notesArr := pObjArray(Suto.GetObject(args[0]));
  noteCount := notesArr^.Count;
  if noteCount = 0 then
    Exit(CreateNilValue);

  // Extract the whole sequence into plain data HERE, on the VM thread --
  // this is the only place it's safe to touch the Lox array/TValue at
  // all. From this point on the audio thread owns `seq` exclusively.
  seq := TSeqNoteArray.Create;
  SetLength(seq.Notes, noteCount);
  for i := 0 to noteCount - 1 do
  begin
    if not isArray(notesArr^.Elements[i]) then
    begin
      seq.Free;
      RuntimeError('playSequence() each note must be [freq, durationMs, waveType?] (waveType: 0=pulse, 1=triangle, 2=saw, 3=noise).');
      Exit(CreateNilValue);
    end;
    noteArr := pObjArray(Suto.GetObject(notesArr^.Elements[i]));
    if noteArr^.Count < 2 then
    begin
      seq.Free;
      RuntimeError('playSequence() each note must have at least [freq, durationMs].');
      Exit(CreateNilValue);
    end;
    if (not isNumber(noteArr^.Elements[0])) or (not isNumber(noteArr^.Elements[1])) then
    begin
      seq.Free;
      RuntimeError('playSequence() note freq and duration must be numbers.');
      Exit(CreateNilValue);
    end;

    // ClampNum maps NaN -> 0 (a rest, since AdvanceSequenceIfNeeded treats
    // freq <= 0 as a rest); a negative freq was already treated as a rest.
    freq := ClampNum(GetNumber(noteArr^.Elements[0]), 0, MAX_NOTE_FREQ, 0);
    durMs := Trunc(ClampMs(GetNumber(noteArr^.Elements[1])));
    if durMs < 1 then durMs := 1;
    if durMs > MAX_NOTE_DURATION_MS then durMs := MAX_NOTE_DURATION_MS;

    waveType := 0;
    if (noteArr^.Count >= 3) and isNumber(noteArr^.Elements[2]) then
    begin
      waveType := Trunc(GetNumber(noteArr^.Elements[2]));
      if (waveType < 0) or (waveType > 3) then waveType := 0;
    end;

    seq.Notes[i].Freq := freq;
    seq.Notes[i].DurationMs := durMs;
    seq.Notes[i].WaveType := waveType;
  end;

  FillChar(cmd, SizeOf(cmd), 0);
  cmd.Kind := sckLoadSequence;
  cmd.SeqData := seq;
  cmd.SeqLoop := doLoop;
  cmd.Volume := vol;
  cmd.Channel := channel;
  if not PushSoundCommand(cmd) then
    seq.Free; // never got queued -- ownership was never transferred, so we must free it
  Result := CreateNilValue;
end;

function stopSequenceNative(argCount: integer; args: Suto.pValue): TValue;
var
  cmd: TSoundCommand;
  channel: Integer;
begin
  if argCount > 1 then
  begin
    RuntimeError('stopSequence() takes 0-1 arguments ([channel]).');
    Exit(CreateNilValue);
  end;
  // No channel given: stop every sequencer channel at once (matches the
  // old single-channel stopSequence()'s "stop the music" behavior from
  // before multi-channel existed). Otherwise stop just that one channel.
  channel := -1;
  if argCount = 1 then
  begin
    if not isNumber(args[0]) then
    begin
      RuntimeError('stopSequence() channel must be a number.');
      Exit(CreateNilValue);
    end;
    channel := Trunc(GetNumber(args[0]));
    if (channel < 0) or (channel >= NUM_SEQ_CHANNELS) then
    begin
      RuntimeError(Format('stopSequence() channel must be between 0 and %d.', [NUM_SEQ_CHANNELS - 1]));
      Exit(CreateNilValue);
    end;
  end;
  FillChar(cmd, SizeOf(cmd), 0);
  cmd.Kind := sckStopSequence;
  cmd.Channel := channel;
  PushSoundCommand(cmd);
  Result := CreateNilValue;
end;

// ------------------------------------------------------------
// Synth API: synthNoteOn(channel, note,
// velocity), synthNoteOff(channel), synthSetPatch(channel, patch),
// synthPatch(name). Channels are explicit indices
// (0..NUM_SYNTH_CHANNELS-1), not returned handles -- matching the same
// design already used for playSequence/stopSequence. Each channel's
// voice is real multi-operator FM synthesis (Phase 3 -- see
// RenderFmVoiceSample/BuildFactoryPatch above), not a placeholder.
// ------------------------------------------------------------

// synthNoteOn(channel, note, velocity): channel is an explicit index
// (0..NUM_SYNTH_CHANNELS-1), not a returned handle -- matching the
// channel-index design already used for playSequence/stopSequence
// (simpler for a scripting engine than inventing voice handles/IDs).
// note is a MIDI note number (0-127, 69=A4=440Hz); velocity is 0.0-1.0,
// matching this codebase's existing normalized-volume convention rather
// than raw 0-127 MIDI velocity. Monophonic per channel: calling this
// again on the same channel replaces whatever was already sounding.
function synthNoteOnNative(argCount: integer; args: Suto.pValue): TValue;
var
  channel, note: Integer;
  velocity, freq: Double;
  cmd: TSoundCommand;
begin
  if argCount <> 3 then
  begin
    RuntimeError('synthNoteOn() takes 3 arguments (channel, note, velocity).');
    Exit(CreateNilValue);
  end;
  if (not isNumber(args[0])) or (not isNumber(args[1])) or (not isNumber(args[2])) then
  begin
    RuntimeError('synthNoteOn() arguments must be numbers.');
    Exit(CreateNilValue);
  end;
  channel := Trunc(GetNumber(args[0]));
  if (channel < 0) or (channel >= NUM_SYNTH_CHANNELS) then
  begin
    RuntimeError(Format('synthNoteOn() channel must be between 0 and %d.', [NUM_SYNTH_CHANNELS - 1]));
    Exit(CreateNilValue);
  end;
  note := Trunc(GetNumber(args[1]));
  if (note < 0) or (note > 127) then
  begin
    RuntimeError('synthNoteOn() note must be a MIDI note number between 0 and 127.');
    Exit(CreateNilValue);
  end;
  velocity := ClampNum(GetNumber(args[2]), 0, 1, 0);

  freq := 440.0 * Power(2.0, (note - 69) / 12.0);

  FillChar(cmd, SizeOf(cmd), 0);
  cmd.Kind := sckSynthNoteOn;
  cmd.Channel := channel;
  cmd.Freq := freq;
  cmd.Volume := velocity;
  PushSoundCommand(cmd);
  Result := CreateNilValue;
end;

// synthNoteOff(channel): releases whatever note is currently sustaining
// on this channel (a no-op if the channel is already idle/releasing).
function synthNoteOffNative(argCount: integer; args: Suto.pValue): TValue;
var
  channel: Integer;
  cmd: TSoundCommand;
begin
  if argCount <> 1 then
  begin
    RuntimeError('synthNoteOff() takes 1 argument (channel).');
    Exit(CreateNilValue);
  end;
  if not isNumber(args[0]) then
  begin
    RuntimeError('synthNoteOff() channel must be a number.');
    Exit(CreateNilValue);
  end;
  channel := Trunc(GetNumber(args[0]));
  if (channel < 0) or (channel >= NUM_SYNTH_CHANNELS) then
  begin
    RuntimeError(Format('synthNoteOff() channel must be between 0 and %d.', [NUM_SYNTH_CHANNELS - 1]));
    Exit(CreateNilValue);
  end;
  FillChar(cmd, SizeOf(cmd), 0);
  cmd.Kind := sckSynthNoteOff;
  cmd.Channel := channel;
  PushSoundCommand(cmd);
  Result := CreateNilValue;
end;

// synthSetPatch(channel, patch): patch is either an opaque handle
// returned by synthPatch(name) (a dict carrying a "patchid" key
// identifying one of the named factory patches), OR a hand-crafted
// custom patch returned by makePatch() (a dict carrying "algorithm",
// "feedback", and an "operators" array of 4 makeOperator() dicts) --
// scripts aren't limited to the named factory patches. Persists across
// notes on that channel, like a MIDI program change.
//
// Extracts one operator's 7 fields (see makeOperatorNative) from a dict
// into a TFmOperator. Returns False (having already called RuntimeError)
// if opVal isn't a dictionary or is missing/has a non-numeric field --
// shared by synthSetPatchNative's custom-patch branch so each of the 4
// operators gets the exact same validation.
function ParseOperatorDict(const opVal: TValue; out op: TFmOperator): Boolean;
var
  opDict: pObjDictionary;
  v: TValue;
begin
  Result := False;
  if not isDictionary(opVal) then
  begin
    RuntimeError('synthSetPatch() each operator must be a dictionary returned by makeOperator().');
    Exit;
  end;
  opDict := pObjDictionary(Suto.GetObject(opVal));
  if (not DictGet(opDict, CreateStringValue('ratio'), v)) or (not isNumber(v)) then
  begin
    RuntimeError('synthSetPatch() operator missing numeric "ratio".');
    Exit;
  end;
  // Clamp to a range that safely covers every real FM patch (our
  // highest-ratio factory patch, organ, only goes up to 4.0) while
  // keeping baseFreq * Ratio + Detune bounded for any valid note
  // frequency -- an unclamped ratio (NaN/Infinity/astronomically large)
  // would poison Phase/Sin() math downstream and, on the audio thread,
  // raise an unmasked FP exception that kills all sound (see ClampNum).
  // NaN maps to 1.0 (unison).
  op.Ratio := ClampNum(GetNumber(v), 0.01, 64.0, 1.0);
  if (not DictGet(opDict, CreateStringValue('detune'), v)) or (not isNumber(v)) then
  begin
    RuntimeError('synthSetPatch() operator missing numeric "detune".');
    Exit;
  end;
  op.Detune := ClampNum(GetNumber(v), -MAX_NOTE_FREQ, MAX_NOTE_FREQ, 0);
  if (not DictGet(opDict, CreateStringValue('level'), v)) or (not isNumber(v)) then
  begin
    RuntimeError('synthSetPatch() operator missing numeric "level".');
    Exit;
  end;
  op.OutputLevel := ClampNum(GetNumber(v), 0, 1, 0);
  if (not DictGet(opDict, CreateStringValue('attackMs'), v)) or (not isNumber(v)) then
  begin
    RuntimeError('synthSetPatch() operator missing numeric "attackMs".');
    Exit;
  end;
  // Clamp the RAW Double to a sane range BEFORE Trunc -- Trunc()ing an
  // unclamped extreme value (e.g. 1e15) can itself raise a range-check
  // error, since it's well outside what fits in the target Integer.
  op.AttackMs := Trunc(ClampMs(GetNumber(v)));
  if (not DictGet(opDict, CreateStringValue('decayMs'), v)) or (not isNumber(v)) then
  begin
    RuntimeError('synthSetPatch() operator missing numeric "decayMs".');
    Exit;
  end;
  op.DecayMs := Trunc(ClampMs(GetNumber(v)));
  if (not DictGet(opDict, CreateStringValue('releaseMs'), v)) or (not isNumber(v)) then
  begin
    RuntimeError('synthSetPatch() operator missing numeric "releaseMs".');
    Exit;
  end;
  op.ReleaseMs := Trunc(ClampMs(GetNumber(v)));
  if (not DictGet(opDict, CreateStringValue('sustainLevel'), v)) or (not isNumber(v)) then
  begin
    RuntimeError('synthSetPatch() operator missing numeric "sustainLevel".');
    Exit;
  end;
  op.SustainLevel := ClampNum(GetNumber(v), 0, 1, 0);

  // Phase 6 OPTIONAL fields -- absent => the Phase 3 default (a sine operator
  // with no pitch envelope), so pre-Phase-6 custom patches still parse. Same
  // ClampNum/ClampMs sanitising as every other field, so a NaN can't reach
  // the audio thread here either.
  op.Kind := okSine;
  if DictGet(opDict, CreateStringValue('kind'), v) and isNumber(v) then
    if Trunc(ClampNum(GetNumber(v), 0, 1, 0)) = 1 then op.Kind := okNoise;
  op.PitchEnvSemis := 0;
  if DictGet(opDict, CreateStringValue('pitchEnvSemis'), v) and isNumber(v) then
    op.PitchEnvSemis := ClampNum(GetNumber(v), -48, 48, 0);
  op.PitchEnvDecayMs := 0;
  if DictGet(opDict, CreateStringValue('pitchEnvDecayMs'), v) and isNumber(v) then
    op.PitchEnvDecayMs := Trunc(ClampMs(GetNumber(v)));

  Result := True;
end;

function synthSetPatchNative(argCount: integer; args: Suto.pValue): TValue;
var
  channel, patchId, i: Integer;
  patchDict: pObjDictionary;
  patchIdVal, algorithmVal, feedbackVal, operatorsVal: TValue;
  opsArr: pObjArray;
  cmd: TSoundCommand;
  customPatch: TPatch;
begin
  if argCount <> 2 then
  begin
    RuntimeError('synthSetPatch() takes 2 arguments (channel, patch).');
    Exit(CreateNilValue);
  end;
  if not isNumber(args[0]) then
  begin
    RuntimeError('synthSetPatch() channel must be a number.');
    Exit(CreateNilValue);
  end;
  channel := Trunc(GetNumber(args[0]));
  if (channel < 0) or (channel >= NUM_SYNTH_CHANNELS) then
  begin
    RuntimeError(Format('synthSetPatch() channel must be between 0 and %d.', [NUM_SYNTH_CHANNELS - 1]));
    Exit(CreateNilValue);
  end;
  if not isDictionary(args[1]) then
  begin
    RuntimeError('synthSetPatch() patch must be a dictionary (see synthPatch() or makePatch()).');
    Exit(CreateNilValue);
  end;
  patchDict := pObjDictionary(Suto.GetObject(args[1]));

  FillChar(cmd, SizeOf(cmd), 0);
  cmd.Kind := sckSynthSetPatch;
  cmd.Channel := channel;

  if DictGet(patchDict, CreateStringValue('patchid'), patchIdVal) and isNumber(patchIdVal) then
  begin
    // Factory patch handle from synthPatch(name).
    patchId := Trunc(GetNumber(patchIdVal));
    cmd.Patch := BuildFactoryPatch(patchId);
  end
  else if DictGet(patchDict, CreateStringValue('operators'), operatorsVal) and isArray(operatorsVal) then
  begin
    // Hand-crafted custom patch from makePatch().
    if (not DictGet(patchDict, CreateStringValue('algorithm'), algorithmVal)) or (not isNumber(algorithmVal)) or
       (not DictGet(patchDict, CreateStringValue('feedback'), feedbackVal)) or (not isNumber(feedbackVal)) then
    begin
      RuntimeError('synthSetPatch() custom patch must have numeric "algorithm" and "feedback" (see makePatch()).');
      Exit(CreateNilValue);
    end;
    opsArr := pObjArray(Suto.GetObject(operatorsVal));
    if opsArr^.Count <> 4 then
    begin
      RuntimeError('synthSetPatch() custom patch must have exactly 4 operators (see makePatch()).');
      Exit(CreateNilValue);
    end;
    FillChar(customPatch, SizeOf(customPatch), 0);
    // Algorithm is normalized to 0..2 (falling back to 0) inside
    // SetupFmVoiceForNoteOn at note-on time, same as a factory patch --
    // no need to duplicate that validation here.
    customPatch.Algorithm := Trunc(GetNumber(algorithmVal));
    customPatch.Feedback := ClampNum(GetNumber(feedbackVal), 0, 1, 0);
    for i := 0 to 3 do
      if not ParseOperatorDict(opsArr^.Elements[i], customPatch.Operators[i]) then
        Exit(CreateNilValue);
    cmd.Patch := customPatch;
  end
  else
  begin
    RuntimeError('synthSetPatch() patch must be a value returned by synthPatch() or makePatch().');
    Exit(CreateNilValue);
  end;

  PushSoundCommand(cmd);
  Result := CreateNilValue;
end;

// makeOperator(ratio, detune, level, attackMs, decayMs, releaseMs,
// sustainLevel): builds one custom FM operator description for use with
// makePatch() -- the same 7 parameters as the engine's internal
// TFmOperator (see MakeFmOperator/BuildFactoryPatch), exposed so scripts
// can hand-craft their own patches instead of being limited to the
// named factory patches. ratio is the frequency multiplier relative to
// the note's fundamental (1.0 = unison, non-integer = inharmonic/bell-
// like); detune is a Hz offset applied after ratio scaling; level is
// 0..1 (a carrier's audible output level, or a modulator's depth --
// see FM_MOD_INDEX_SCALE); attackMs/decayMs/releaseMs/sustainLevel are
// this operator's own ADSR shape (each operator has its own envelope,
// not one shared per voice -- see TFmOperator's comment).
//
// Phase 6 optional trailing args: kind (0 = sine [default], 1 = noise),
// pitchEnvSemis (initial pitch offset in semitones decaying to the base
// pitch -- the kick/tom "drop"), and pitchEnvDecayMs (how long that decay
// takes). Omit them for a plain Phase 3 sine operator.
function makeOperatorNative(argCount: integer; args: Suto.pValue): TValue;
var
  dict: pObjDictionary;
  dictVal: TValue;
  keyStr: pObjString;
  ai: Integer;
begin
  // Phase 6: the 3 trailing params (kind, pitchEnvSemis, pitchEnvDecayMs)
  // are optional, so 7-10 args are all valid; omitted ones default to a
  // plain sine operator with no pitch envelope in ParseOperatorDict.
  if (argCount < 7) or (argCount > 10) then
  begin
    RuntimeError('makeOperator() takes 7-10 arguments (ratio, detune, level, attackMs, decayMs, releaseMs, sustainLevel [, kind [, pitchEnvSemis [, pitchEnvDecayMs]]]).');
    Exit(CreateNilValue);
  end;
  for ai := 0 to argCount - 1 do
    if not isNumber(args[ai]) then
    begin
      RuntimeError('makeOperator() arguments must be numbers.');
      Exit(CreateNilValue);
    end;

  dict := newDictionary(VM.MemTracker);
  dictVal := CreateObject(pObj(dict));
  pushStack(VM.Stack, dictVal);

  keyStr := CreateString('ratio', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(GetNumber(args[0])), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  keyStr := CreateString('detune', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(GetNumber(args[1])), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  keyStr := CreateString('level', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(GetNumber(args[2])), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  keyStr := CreateString('attackMs', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(GetNumber(args[3])), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  keyStr := CreateString('decayMs', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(GetNumber(args[4])), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  keyStr := CreateString('releaseMs', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(GetNumber(args[5])), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  keyStr := CreateString('sustainLevel', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(GetNumber(args[6])), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  // Phase 6 optional fields -- only written when supplied; ParseOperatorDict
  // treats a missing key as the default (sine, no pitch envelope).
  if argCount > 7 then
  begin
    keyStr := CreateString('kind', VM.MemTracker);
    pushStack(VM.Stack, CreateObject(pObj(keyStr)));
    DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(GetNumber(args[7])), VM.MemTracker);
    Dec(VM.Stack.StackTop);
  end;
  if argCount > 8 then
  begin
    keyStr := CreateString('pitchEnvSemis', VM.MemTracker);
    pushStack(VM.Stack, CreateObject(pObj(keyStr)));
    DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(GetNumber(args[8])), VM.MemTracker);
    Dec(VM.Stack.StackTop);
  end;
  if argCount > 9 then
  begin
    keyStr := CreateString('pitchEnvDecayMs', VM.MemTracker);
    pushStack(VM.Stack, CreateObject(pObj(keyStr)));
    DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(GetNumber(args[9])), VM.MemTracker);
    Dec(VM.Stack.StackTop);
  end;

  Dec(VM.Stack.StackTop); // pop the dict protection slot
  Result := dictVal;
end;

// makePatch(algorithm, feedback, op0, op1, op2, op3): builds a custom
// patch dict from 4 operator dicts (each from makeOperator()) plus an
// algorithm id (0=2-op chain Op0->Op1, 1=parallel additive all 4 ops,
// 2=4-op serial chain Op0->Op1->Op2->Op3 -- see RenderAlgorithm0/1/2)
// and a feedback amount (0..1, operator-1/Op0 self-modulation depth).
// The result is passed straight to synthSetPatch(channel, patch), same
// as a synthPatch(name) handle -- synthSetPatch() tells the two apart
// by which keys are present ("patchid" vs "operators").
function makePatchNative(argCount: integer; args: Suto.pValue): TValue;
var
  dict: pObjDictionary;
  dictVal: TValue;
  keyStr: pObjString;
  opsArr: pObjArray;
  opsArrVal: TValue;
  i: Integer;
begin
  if argCount <> 6 then
  begin
    RuntimeError('makePatch() takes 6 arguments (algorithm, feedback, op0, op1, op2, op3).');
    Exit(CreateNilValue);
  end;
  if (not isNumber(args[0])) or (not isNumber(args[1])) then
  begin
    RuntimeError('makePatch() algorithm and feedback must be numbers.');
    Exit(CreateNilValue);
  end;
  for i := 2 to 5 do
    if not isDictionary(args[i]) then
    begin
      RuntimeError('makePatch() op0..op3 must be dictionaries returned by makeOperator().');
      Exit(CreateNilValue);
    end;

  opsArr := newArray(VM.MemTracker);
  opsArrVal := CreateObject(pObj(opsArr));
  pushStack(VM.Stack, opsArrVal); // protect the array while it's being built
  for i := 2 to 5 do
  begin
    EnsureArrayCapacity(opsArr, VM.MemTracker);
    opsArr^.Elements[opsArr^.Count] := args[i];
    Inc(opsArr^.Count);
  end;

  dict := newDictionary(VM.MemTracker);
  dictVal := CreateObject(pObj(dict));
  pushStack(VM.Stack, dictVal);

  keyStr := CreateString('algorithm', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(GetNumber(args[0])), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  keyStr := CreateString('feedback', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(GetNumber(args[1])), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  keyStr := CreateString('operators', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), opsArrVal, VM.MemTracker);
  Dec(VM.Stack.StackTop);

  Dec(VM.Stack.StackTop); // pop the dict protection slot
  Dec(VM.Stack.StackTop); // pop the array protection slot
  Result := dictVal;
end;

// synthPatch(name): factory lookup returning an opaque patch handle (a
// dict with a "patchid" key) for one of the real multi-operator FM
// factory patches (task 3.8) -- see BuildFactoryPatch for the actual
// operator/algorithm parameters. synthSetPatch() reads "patchid" back
// out and rebuilds the full patch via BuildFactoryPatch when installing
// it on a channel. For a hand-crafted patch instead, see makeOperator()/
// makePatch().
function synthPatchNative(argCount: integer; args: Suto.pValue): TValue;
var
  name: string;
  patchId: Integer;
  dict: pObjDictionary;
  dictVal: TValue;
  keyStr: pObjString;
begin
  if argCount <> 1 then
  begin
    RuntimeError('synthPatch() takes 1 argument (name).');
    Exit(CreateNilValue);
  end;
  if not isString(args[0]) then
  begin
    RuntimeError('synthPatch() name must be a string.');
    Exit(CreateNilValue);
  end;
  name := AsWideString(args[0]);

  if SameText(name, 'epiano') then patchId := 0
  else if SameText(name, 'bass') then patchId := 1
  else if SameText(name, 'bell') then patchId := 2
  else if SameText(name, 'brass') then patchId := 3
  else if SameText(name, 'organ') then patchId := 4
  else if SameText(name, 'sine') then patchId := 5
  else if SameText(name, 'subbass') then patchId := 6
  else if SameText(name, 'reese') then patchId := 7
  else if SameText(name, 'clav') then patchId := 8
  else if SameText(name, 'stab') then patchId := 9
  else if SameText(name, 'pad') then patchId := 10
  else if SameText(name, 'kick') then patchId := 11
  else if SameText(name, 'snare') then patchId := 12
  else if SameText(name, 'hat') then patchId := 13
  else if SameText(name, 'tom') then patchId := 14
  else
  begin
    RuntimeError('synthPatch() unknown patch name "' + name + '" (try "epiano", "bass", "bell", "brass", "organ", "sine", "subbass", "reese", "clav", "stab", "pad", "kick", "snare", "hat", "tom").');
    Exit(CreateNilValue);
  end;

  dict := newDictionary(VM.MemTracker);
  dictVal := CreateObject(pObj(dict));
  pushStack(VM.Stack, dictVal);

  keyStr := CreateString('patchid', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(patchId), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  Dec(VM.Stack.StackTop); // pop the dict protection slot
  Result := dictVal;
end;

// synthChannelFreq(channel): diagnostic read-back of the ACTUAL
// frequency (Hz) the channel's first carrier operator (per
// FM_ALGORITHM_CARRIERS -- the operator that actually determines pitch
// for algorithm 0's "sine" patch, and a meaningful reference point for
// any other patch) is currently running at. Lets a script verify FM
// pitch math directly -- e.g. does synthNoteOn(ch, 69, ...) with the
// "sine" patch actually produce 440.0? -- instead of trusting it by ear
// alone. Returns 0 if the channel has no active voice. Racy cross-
// thread read of audio-thread-owned state, same accepted diagnostic-
// only tradeoff as soundStats()'s activeVoices.
function synthChannelFreqNative(argCount: integer; args: Suto.pValue): TValue;
var
  channel, opIdx: Integer;
  freqHz: Double;
begin
  if argCount <> 1 then
  begin
    RuntimeError('synthChannelFreq() takes 1 argument (channel).');
    Exit(CreateNilValue);
  end;
  if not isNumber(args[0]) then
  begin
    RuntimeError('synthChannelFreq() channel must be a number.');
    Exit(CreateNilValue);
  end;
  channel := Trunc(GetNumber(args[0]));
  if (channel < 0) or (channel >= NUM_SYNTH_CHANNELS) then
  begin
    RuntimeError(Format('synthChannelFreq() channel must be between 0 and %d.', [NUM_SYNTH_CHANNELS - 1]));
    Exit(CreateNilValue);
  end;

  freqHz := 0;
  if FSynthVoices[channel].Active then
    for opIdx := 0 to 3 do
      if opIdx in FM_ALGORITHM_CARRIERS[FSynthVoices[channel].Algorithm] then
      begin
        freqHz := FSynthVoices[channel].Ops[opIdx].Freq;
        Break;
      end;
  Result := CreateNumber(freqHz);
end;

// Diagnostic native (task 1.10/1.11): active voice count, cumulative
// voices-stolen/buffer-underrun/dropped-command counters, current
// command-queue depth, cumulative buffers-mixed count, and a rough
// audio-thread CPU% (cumulative render time / cumulative wall time).
// Active-voice count is a racy diagnostic-only cross-thread read of
// FVoices/FSeqVoices (same accepted tradeoff as the Phase 0 spike's
// heartbeat display) -- fine for debugging, never correctness-critical.
function soundStatsNative(argCount: integer; args: Suto.pValue): TValue;
var
  dict: pObjDictionary;
  dictVal: TValue;
  keyStr: pObjString;
  activeVoices, i: Integer;
  nowTick, elapsedTicks, budgetTicksPerBuffer: Int64;
  cpuPercent, lastBufferCpuPercent: Double;
begin
  if argCount <> 0 then
  begin
    RuntimeError('soundStats() takes no arguments.');
    Exit(CreateNilValue);
  end;

  activeVoices := 0;
  for i := 0 to NUM_VOICES - 1 do
    if FVoices[i].Active then Inc(activeVoices);
  for i := 0 to NUM_SEQ_CHANNELS - 1 do
    if FSeqVoices[i].Active then Inc(activeVoices);
  for i := 0 to NUM_SYNTH_CHANNELS - 1 do
    if FSynthVoices[i].Active then Inc(activeVoices);

  cpuPercent := 0;
  lastBufferCpuPercent := 0;
  if FReady and (FTicksPerSec > 0) then
  begin
    QueryPerformanceCounter(nowTick);
    elapsedTicks := nowTick - FEngineStartTick;
    if elapsedTicks > 0 then
      cpuPercent := (TInterlocked.Read(FTotalRenderTicks) / elapsedTicks) * 100.0;
    // Instantaneous (most-recent-buffer) render cost as a percentage of
    // that buffer's real-time budget (CHUNK_MS) -- unlike cpuPercent
    // above (a lifetime average that dilutes a brief spike into
    // invisibility over a long session), this reflects what just
    // happened, e.g. right after a stress test fires many voices at
    // once. If this is ever close to/over 100%, that buffer's render
    // genuinely could not keep up with real time -- a compute overrun,
    // not a scheduling-starvation artifact (which MMCSS can't fix).
    budgetTicksPerBuffer := (FTicksPerSec * CHUNK_MS) div 1000;
    if budgetTicksPerBuffer > 0 then
      lastBufferCpuPercent := (TInterlocked.Read(FLastBufferRenderTicks) / budgetTicksPerBuffer) * 100.0;
  end;

  dict := newDictionary(VM.MemTracker);
  dictVal := CreateObject(pObj(dict));
  pushStack(VM.Stack, dictVal);

  keyStr := CreateString('activeVoices', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(activeVoices), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  keyStr := CreateString('voicesStolen', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(TInterlocked.Read(FVoicesStolen)), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  keyStr := CreateString('bufferUnderruns', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(TInterlocked.Read(FBufferUnderruns)), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  keyStr := CreateString('maxDoneBuffers', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(TInterlocked.Read(FMaxDoneBuffersObserved)), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  keyStr := CreateString('droppedCommands', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(TInterlocked.Read(FDroppedCommands)), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  keyStr := CreateString('writeFailures', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(TInterlocked.Read(FWriteFailures)), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  keyStr := CreateString('queueDepth', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  if FQueue <> nil then
    DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(FQueue.Depth), VM.MemTracker)
  else
    DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(0), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  keyStr := CreateString('buffersMixed', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(TInterlocked.Read(FBuffersMixed)), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  keyStr := CreateString('audioCpuPercent', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(cpuPercent), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  keyStr := CreateString('lastBufferCpuPercent', VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(keyStr)));
  DictSet(dict, CreateObject(pObj(keyStr)), CreateNumber(lastBufferCpuPercent), VM.MemTracker);
  Dec(VM.Stack.StackTop);

  Dec(VM.Stack.StackTop); // pop the dict protection slot
  Result := dictVal;
end;

procedure StopAllSound;
var
  cmd: TSoundCommand;
begin
  // Halt any in-flight playback immediately (hardware-level, independent
  // of the command queue) but leave the device/thread running so the
  // next script run can keep playing without paying init cost again --
  // matches the old engine's semantics exactly. waveOutReset marks every
  // buffer WHDR_DONE, so the audio thread wakes almost immediately and
  // drains the sckStopAll below to clear its own voice-pool bookkeeping;
  // the VM thread must never touch FVoices/FSeqVoices/FSeqNotes directly.
  if not FReady then Exit;
  waveOutReset(FWaveOut);
  FillChar(cmd, SizeOf(cmd), 0);
  cmd.Kind := sckStopAll;
  if not FQueue.TryPush(cmd) then
    TInterlocked.Increment(FDroppedCommands); // essentially never happens for a single command, but keep the counter consistent
end;

procedure FreeSound;
var
  i: Integer;
  pendingCmd: TSoundCommand;
begin
  // Reset before the FReady early-exit so a failed-init state (FReady=False,
  // FInitFailed=True) still gets cleared and can retry on the next call.
  FInitFailed := False;
  if not FReady then Exit;
  if FAudioThread <> nil then
  begin
    FAudioThread.Terminate;
    // Wake the thread immediately instead of leaving it to notice
    // Terminated only after its own WaitForSingleObject(FEvent, 100)
    // times out -- without this, shutdown latency can be up to 100ms.
    // FEvent is still open here (only closed later in this function).
    if FEvent <> 0 then
      SetEvent(FEvent);
    FAudioThread.WaitFor;
    FreeAndNil(FAudioThread);
  end;
  if FWaveOut <> 0 then
  begin
    waveOutReset(FWaveOut);
    for i := 0 to NUM_STREAM_BUFFERS - 1 do
      if (FHdr[i].dwFlags and WHDR_PREPARED) <> 0 then
        waveOutUnprepareHeader(FWaveOut, @FHdr[i], SizeOf(TWaveHdr));
    waveOutClose(FWaveOut);
    FWaveOut := 0;
  end;
  if FEvent <> 0 then
  begin
    CloseHandle(FEvent);
    FEvent := 0;
  end;
  // Drain any commands still sitting in the queue -- the audio thread
  // (the only consumer) is already stopped above, so this is safe and
  // uncontended. Without this, a still-queued sckLoadSequence command's
  // owned TSeqNoteArray (see playSequenceNative's ownership-transfer
  // comment) would leak: FreeAndNil(FQueue) below only frees the ring
  // buffer object itself, not whatever pointers its pending commands
  // still reference.
  if FQueue <> nil then
    while FQueue.TryPop(pendingCmd) do
      if pendingCmd.Kind = sckLoadSequence then
        TSeqNoteArray(pendingCmd.SeqData).Free;
  FreeAndNil(FQueue);
  for i := 0 to NUM_SEQ_CHANNELS - 1 do
    FreeAndNil(FSeqNotes[i]);
  // Reset every voice pool (Active/EnvLevel/Phase/State/etc.) so a
  // later EnsureAudioReady call (lazy re-init on the next play*/synth*
  // native) starts genuinely clean rather than carrying over stale
  // state from before this teardown -- otherwise RenderMixChunk's very
  // first calls after reinit could immediately render voices left
  // "active" from before FreeSound ran. All three record types here
  // are plain data (no strings/objects/dynamic arrays), so a FillChar
  // zero-fill is safe and matches this file's existing convention
  // (e.g. BuildFactoryPatch's FillChar(Result, SizeOf(Result), 0)) --
  // it also conveniently zeroes State to vsIdle (ordinal 0) for every
  // voice/operator.
  FillChar(FVoices, SizeOf(FVoices), 0);
  FillChar(FSeqVoices, SizeOf(FSeqVoices), 0);
  FillChar(FSynthVoices, SizeOf(FSynthVoices), 0);
  // Match voice-pool teardown so soundStats()'s next session starts from
  // unit-init zero values. Exchange (not plain assign) so a subsequent
  // TInterlocked.Read from the VM thread can't tear on Win32.
  TInterlocked.Exchange(FTotalRenderTicks, 0);
  TInterlocked.Exchange(FBufferUnderruns, 0);
  TInterlocked.Exchange(FVoicesStolen, 0);
  TInterlocked.Exchange(FBuffersMixed, 0);
  TInterlocked.Exchange(FDroppedCommands, 0);
  TInterlocked.Exchange(FWriteFailures, 0);
  TInterlocked.Exchange(FMaxDoneBuffersObserved, 0);
  FReady := False;
end;

// Retro-game Phase 2 sound-sequence constructors (note/noteW/rest
// and the WAVE_* constants) used to live here but were moved to
// Natives/SoundConstructorNatives.pas so they self-register into
// NativeRegistry alongside the other Natives/*.pas modules. That
// lets the test/sound/ tests reach them without the test runner
// needing to fire the audio subsystem. See that unit for the full
// rationale.

procedure RegisterSoundNatives;
begin
  defineNative('playTone', playToneNative, -1);
  defineNative('playSweep', playSweepNative, -1);
  defineNative('playNoise', playNoiseNative, -1);
  defineNative('playSequence', playSequenceNative, -1);  // 2-4 args, self-validates
  defineNative('stopSequence', stopSequenceNative, -1);  // 0-1 args, self-validates
  defineNative('soundStats', soundStatsNative, 0);
  defineNative('synthNoteOn', synthNoteOnNative, 3);
  defineNative('synthNoteOff', synthNoteOffNative, 1);
  defineNative('synthSetPatch', synthSetPatchNative, 2);
  defineNative('synthPatch', synthPatchNative, 1);
  defineNative('synthChannelFreq', synthChannelFreqNative, 1);
  defineNative('makeOperator', makeOperatorNative, -1);  // 7-10 args, self-validates
  defineNative('makePatch', makePatchNative, 6);
end;

initialization
  FReady := False;

finalization
  FreeSound;

end.
