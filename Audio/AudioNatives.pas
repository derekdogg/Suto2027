unit AudioNatives;

// Script API for the Suto audio engine (Audio\AudioEngine.pas). Every native
// starts with "au". This is the new engine; the older playTone/playSequence/
// synth* natives (LoxSound.pas) are separate and unchanged.
//
// Units: time and durations in seconds; pitch as a MIDI note number (60 = C4,
// 69 = A4 = 440 Hz, fractions allowed) or a note name such as "C4", "F#3",
// "Bb2"; gain in dB; velocity and pan as numbers (0..1, -1..1).
//
// Times are absolute, on the engine clock that auNow() reads; leave a time
// out (or pass nil) for "now". Events land on the exact sample.
//
// Two ways to run it, with the same calls in between:
//   * auStart() plays live through the default sound device (WASAPI, on its
//     own real-time thread; see AudioWasapi.pas). Scripts that are not games
//     keep running with auWait() while the music plays.
//   * auOffline() captures the output instead: auRender() (or auWait())
//     advances it, and auSaveWav() / auAnalyze() / auOnsets() use the capture.
//
//   auStart([settings])                         live; latency (s, default 0.02), sampleRate
//   auOffline([sampleRate])                     offline, 48000 by default
//   auWait(seconds)                             live: let it play; offline: render
//   auInstrument(settings) -> instrument        settings dict, see below
//   auNoteOn(instrument, pitch, [velocity], [time]) -> voice
//   auNoteOff(voice, [time])                    starts the release
//   auPlay(instrument, pitch, duration, [velocity], [time]) -> voice
//   auStop(voice, [time])                       fades out over 5 ms
//   auStopAll([time])
//   auSet(voice, param, value, [rampSeconds], [time])   param: "pitch", "gain" (dB), "pan", "cutoff" (Hz)
//   auMaster(settings)                          gain (dB), ceiling (dBFS), limiter (bool), polyphony
//   auNow() -> seconds
//   auRender(seconds)                           offline: render and capture
//   auSaveWav(path, [bits])                     16 (default), 24 or 32 (float)
//   auAnalyze([from], [to]) -> dict             seconds, peak, peakDb, rms, rmsDb, maxStep, clipped, dc
//   auOnsets([thresholdDb], [minGapSeconds]) -> array of seconds
//   auStats() -> dict
//   auNote(name) -> MIDI note;  auMidiToHz(note);  auHzToMidi(hz)
//
// Music: beats on a tempo map (120 BPM until set), patterns the engine plays
// itself, and callbacks on beats.
//   auTempo([bpm], [beat]) -> bpm               set from a beat, or read
//   auBeat([time]) -> beat;  auBeatTime(beat) -> seconds;  auNextBeat([every], [offset])
//   auPattern(notes, [length]) -> pattern       notes: [beat, pitch, length, [velocity], [instrument]]
//   auPatternLength(pattern) -> beats
//   auPlayPattern(pattern, [settings]) -> player   instrument, at, repeat, transpose, velocity, swing, onLoop
//   auStopPattern(player, [beat])
//   auOnBeat(fn, [every], [offset]) -> callback;  auAt(beat, fn) -> callback;  auCancel(callback)
//   auPoll() -> count                           runs due callbacks (auWait does too)
//
// Mixer: instruments play into buses (auInstrument "bus", "sends"), buses run
// effects and a fader into the master, the master runs effects, then the
// limiter.
//   auEffect(type, [settings]) -> effect        reverb, delay, chorus, compressor, eq, filter, drive
//   auSetEffect(effect, setting, value, [rampSeconds], [time])
//   auBus([settings]) -> bus                    gain, pan, mute, effects
//   auSetBus(bus, setting, value, [rampSeconds], [time])
//   auSetSend(instrument, bus, db, [rampSeconds], [time])
//   auMeter([bus]) -> dB;  auGainReduction(effect) -> dB
//   auMaster(["effects": [...]])                 effects on the master
//
// auInstrument() documents the instrument settings.

interface

uses
  System.SysUtils;

procedure RegisterAudioNatives;

var
  // Called about every 10 ms while auWait() waits, by a host with a window to
  // keep responsive (SutoRunner sets it). Returning True cancels the wait.
  AudioHostIdle: TFunc<Boolean> = nil;

implementation

uses
  Winapi.Windows, System.StrUtils, System.Math, System.Generics.Collections, System.Generics.Defaults,
  System.Diagnostics,
  Suto, NativeRegistry, AudioDsp, AudioMusic, AudioEffects, AudioEngine, AudioCapture, AudioWasapi;

const
  DEFAULT_RATE = 48000;
  DEFAULT_LATENCY_SEC = 0.02;
  MAX_CAPTURE_SEC = 30 * 60;
  RENDER_CHUNK = 1024;
  // Live callbacks run this long before their beat, so what they schedule for
  // the beat still lands on it exactly.
  CALLBACK_AHEAD_SEC = 0.1;
  MAX_TEMPO_AHEAD = 256;       // tempo changes waiting at once
  MIN_EVERY_BEATS = 1 / 64;

type
  TAudioCallbackKind = (cbBeat, cbAt, cbLoop);

  // A script function the engine calls back on a beat. Fn is a GC root while
  // the callback exists.
  TAudioCallback = class
    Id: Int64;
    Kind: TAudioCallbackKind;
    Fn: TValue;
    NextBeat: Double;
    Every: Double;               // cbBeat
    PlayerId: Int64;             // cbLoop
    Iteration: Int64;
    constructor Create(AId: Int64; AKind: TAudioCallbackKind; const AFn: TValue; ABeat: Double);
    destructor Destroy; override;
  end;

  // The script side's view of a pattern player.
  THostPlayer = record
    Id: Int64;                   // 0: slot free
    StartBeat, Length, StopBeat: Double;
    Repeats: Int64;
    function EndBeat: Double;
  end;

  TAudioHost = class
    Engine: TAudioEngine;
    Output: TAudioOutput;         // live; nil offline
    Capture: TAudioCapture;       // offline; nil live
    LastNow: Int64;               // keeps NowSample from ever going back
    SkipFrames: Integer;          // limiter latency still to drop from the capture
    NextVoice: Int64;
    NextInstrument: Integer;
    PendingStarts: TDictionary<Int64, Int64>;  // voice -> start sample, until it starts
    PruneAt: Integer;             // prune PendingStarts when it reaches this size
    RenderedSec, RenderWallSec: Double;
    // Music.
    Tempo: TTempoMap;             // a mirror of the engine's, kept in step
    PatternStore: TObjectList<TPatternData>;   // owns every pattern, freed after the engine
    Patterns: TList<TPatternData>;             // pattern ids (index + 1)
    Players: array[0..MAX_PLAYERS - 1] of THostPlayer;
    NextPlayer: Int64;
    Callbacks: TObjectList<TAudioCallback>;
    NextCallback: Int64;
    Dispatching: Boolean;         // inside a callback
    MissedCallbacks: Int64;
    // Mixer.
    Effects: TObjectList<TAudioEffect>;        // effect ids (index + 1); owned, freed after the engine
    EffectBus: array[0..MAX_EFFECTS] of Integer;   // the bus an effect is on, or -1
    NextBus: Integer;
    constructor Create(SampleRate: Integer; Live: Boolean; LatencySec: Double);
    destructor Destroy; override;
    function IsLive: Boolean;
    function NowSample: Int64;
    function Send(const C: TAudioCommand): Boolean;
    function SendEvent(const E: TAudioEvent): Boolean;
    function NoteStart(Voice: Int64): Int64;
    procedure PruneStarts;
    function NowBeat: Double;
    function BeatSample(Beat: Double): Int64;
    function FindPlayer(Id: Int64): Integer;
    // Runs the callbacks due at or before Limit, in beat order. False when one
    // failed (its error is raised).
    function RunCallbacks(Limit: Int64; out Ran: Integer): Boolean;
    // The earliest sample a callback is due, or High(Int64).
    function NextDue: Int64;
  end;

var
  Host: TAudioHost = nil;

constructor TAudioHost.Create(SampleRate: Integer; Live: Boolean; LatencySec: Double);
var
  i: Integer;
begin
  inherited Create;
  Engine := TAudioEngine.Create(SampleRate);
  if Live then
  begin
    Output := TAudioOutput.Create(Engine, LatencySec);
    Output.WaitStarted(2000);
  end
  else
    Capture := TAudioCapture.Create(SampleRate, MAX_CAPTURE_SEC);
  SkipFrames := Engine.Latency;
  NextVoice := 1;
  NextInstrument := 1;
  PendingStarts := TDictionary<Int64, Int64>.Create;
  PruneAt := 4096;
  Tempo.Init(SampleRate);
  PatternStore := TObjectList<TPatternData>.Create(True);
  Patterns := TList<TPatternData>.Create;
  Callbacks := TObjectList<TAudioCallback>.Create(True);
  NextPlayer := 1;
  NextCallback := 1;
  Effects := TObjectList<TAudioEffect>.Create(True);
  for i := 0 to MAX_EFFECTS do EffectBus[i] := -1;
  NextBus := 1;
end;

destructor TAudioHost.Destroy;
var
  C: TAudioCommand;
begin
  if Output <> nil then
  begin
    // Fade out whatever is still playing, let the fade reach the speakers,
    // then stop the thread: ending a script never clicks.
    FillChar(C, SizeOf(C), 0);
    C.Kind := ckEvent;
    C.Event.Kind := ekStopAll;
    C.Event.Time := TIME_NOW;
    if Output.Send(C, 50) then
      Sleep(Min(250, Round((Output.Status.LatencySec + 0.025) * 1000)));
    FreeAndNil(Output);   // stops and joins the audio thread
  end;
  PendingStarts.Free;
  Callbacks.Free;               // unroots the script functions
  Capture.Free;
  Engine.Free;
  // Only now that no thread can read them.
  Patterns.Free;
  PatternStore.Free;
  Effects.Free;
  inherited;
end;

constructor TAudioCallback.Create(AId: Int64; AKind: TAudioCallbackKind; const AFn: TValue; ABeat: Double);
begin
  inherited Create;
  Id := AId;
  Kind := AKind;
  Fn := AFn;
  NextBeat := ABeat;
  RegisterGCRoot(Fn);
end;

destructor TAudioCallback.Destroy;
begin
  UnregisterGCRoot(Fn);
  inherited;
end;

function THostPlayer.EndBeat: Double;
begin
  Result := StopBeat;
  if (Repeats > 0) and (StartBeat + Repeats * Length < Result) then
    Result := StartBeat + Repeats * Length;
end;

function TAudioHost.NowBeat: Double;
begin
  Result := Tempo.SampleToBeat(NowSample);
end;

function TAudioHost.BeatSample(Beat: Double): Int64;
begin
  Result := Round(Tempo.BeatToSample(Beat));
end;

function TAudioHost.FindPlayer(Id: Int64): Integer;
var
  i: Integer;
begin
  for i := 0 to MAX_PLAYERS - 1 do
    if Players[i].Id = Id then Exit(i);
  Result := -1;
end;

function TAudioHost.NextDue: Int64;
var
  cb: TAudioCallback;
begin
  Result := High(Int64);
  for cb in Callbacks do
    Result := Min(Result, BeatSample(cb.NextBeat));
end;

function TAudioHost.RunCallbacks(Limit: Int64; out Ran: Integer): Boolean;
var
  i, Best, Slot: Integer;
  Due, BestDue: Int64;
  cb: TAudioCallback;
  Args: TArray<TValue>;
  Beat: Double;
  Iteration: Int64;
  Fn, Ret: TValue;
  Res: TInterpretResult;
  Once: TAudioCallback;
  Guard: Integer;
begin
  Result := True;
  Ran := 0;
  Guard := 0;
  repeat
    Inc(Guard);
    if Guard > 100000 then Exit;   // callbacks due faster than they can run
    // The earliest due callback (ties: the first made).
    Best := -1;
    BestDue := 0;
    for i := 0 to Callbacks.Count - 1 do
    begin
      Due := BeatSample(Callbacks[i].NextBeat);
      if (Best < 0) or (Due < BestDue) or ((Due = BestDue) and (Callbacks[i].Id < Callbacks[Best].Id)) then
      begin
        Best := i;
        BestDue := Due;
      end;
    end;
    if (Best < 0) or (BestDue > Limit) then Exit;
    cb := Callbacks[Best];
    Beat := cb.NextBeat;
    Iteration := cb.Iteration;
    Fn := cb.Fn;
    Once := nil;
    // A pattern's loop callback ends with the pattern.
    if cb.Kind = cbLoop then
    begin
      Slot := FindPlayer(cb.PlayerId);
      if (Slot < 0) or (Beat >= Players[Slot].EndBeat - 1e-9) then
      begin
        Callbacks.Delete(Best);
        Continue;
      end;
    end;
    // Move it on before calling it, so the call can cancel or replace it.
    case cb.Kind of
      cbBeat: cb.NextBeat := cb.NextBeat + cb.Every;
      cbLoop:
        begin
          cb.NextBeat := cb.NextBeat + Players[FindPlayer(cb.PlayerId)].Length;
          Inc(cb.Iteration);
        end;
      cbAt: Once := Callbacks.Extract(cb);   // freed after the call
    end;
    // Live, a beat already heard is skipped: anything it scheduled would be late.
    if IsLive and (BestDue < NowSample) then
    begin
      Inc(MissedCallbacks);
      Once.Free;
      Continue;
    end;
    if cb.Kind = cbLoop then
      Args := [CreateNumber(Iteration), CreateNumber(Beat), CreateNumber(BestDue / Engine.SampleRate)]
    else
      Args := [CreateNumber(Beat), CreateNumber(BestDue / Engine.SampleRate)];
    // Only the parameters it declares (checked when it was given).
    if Length(Args) > pObjClosure(GetObject(Fn))^.func^.arity then
      SetLength(Args, pObjClosure(GetObject(Fn))^.func^.arity);
    // A one-shot's function stays rooted (Once) until the call returns.
    Dispatching := True;
    try
      Res := InvokeCallback(Fn, Args, Ret);
    finally
      Dispatching := False;
      Once.Free;
    end;
    Inc(Ran);
    if Res.code <> INTERPRET_OK then Exit(False);
  until False;
end;

function TAudioHost.IsLive: Boolean;
begin
  Result := Output <> nil;
end;

function TAudioHost.NowSample: Int64;
begin
  if Output <> nil then Result := Output.NowSample else Result := Engine.Position;
  if Result < LastNow then Result := LastNow;
  LastNow := Result;
end;

function TAudioHost.Send(const C: TAudioCommand): Boolean;
begin
  Result := True;
  if Output = nil then
    Engine.Execute(C)
  else if not Output.Send(C) then
  begin
    RuntimeError('audio: the audio thread is not responding (command queue full for 2 s).');
    Result := False;
  end;
end;

function TAudioHost.SendEvent(const E: TAudioEvent): Boolean;
var
  C: TAudioCommand;
begin
  FillChar(C, SizeOf(C), 0);
  C.Kind := ckEvent;
  C.Event := E;
  Result := Send(C);
end;

function TAudioHost.NoteStart(Voice: Int64): Int64;
begin
  if not PendingStarts.TryGetValue(Voice, Result) then Result := -1;
end;

procedure TAudioHost.PruneStarts;
var
  Done: TList<Int64>;
  P: TPair<Int64, Int64>;
  V: Int64;
begin
  if PendingStarts.Count < PruneAt then Exit;
  Done := TList<Int64>.Create;
  try
    for P in PendingStarts do
      if P.Value <= NowSample then Done.Add(P.Key);
    for V in Done do PendingStarts.Remove(V);
  finally
    Done.Free;
  end;
  // Notes scheduled far ahead stay pending: do not rescan them on every call.
  PruneAt := Max(4096, 2 * PendingStarts.Count);
end;

// ---- argument helpers -------------------------------------------------------

function Fail(const Msg: string): TValue;
begin
  RuntimeError(Msg);
  Result := CreateNilValue;
end;

function NeedHost(const Fn: string): Boolean;
begin
  Result := Host <> nil;
  if not Result then
    RuntimeError(Fn + '(): no audio engine is running; call auStart() or auOffline() first.');
end;

function NeedOffline(const Fn: string): Boolean;
begin
  Result := NeedHost(Fn);
  if Result and Host.IsLive then
  begin
    RuntimeError(Fn + '() works on offline engines only (auOffline()); this one is live.');
    Result := False;
  end;
end;

// auWait/auRender/auPoll run callbacks, so a callback cannot call them (nor
// replace the engine under them).
function NotInCallback(const Fn: string): Boolean;
begin
  Result := (Host = nil) or not Host.Dispatching;
  if not Result then
    RuntimeError(Fn + '() can''t be called from inside an audio callback; ' +
      'schedule what the callback plays with times instead.');
end;
function ArgCountOk(const Fn: string; ArgCount, MinArgs, MaxArgs: Integer; const Usage: string): Boolean;
begin
  Result := (ArgCount >= MinArgs) and (ArgCount <= MaxArgs);
  if not Result then
    RuntimeError(Format('%s() takes %s: %s(%s).',
      [Fn, IfThen(MinArgs = MaxArgs, IntToStr(MinArgs) + ' argument' + IfThen(MinArgs = 1, '', 's'),
        IntToStr(MinArgs) + ' to ' + IntToStr(MaxArgs) + ' arguments'), Fn, Usage]));
end;

function Present(ArgCount: Integer; Args: pValue; Index: Integer): Boolean;
begin
  Result := (Index < ArgCount) and not isNill(Args[Index]);
end;

function GetFinite(const Fn, What: string; const V: TValue; out D: Double): Boolean;
begin
  Result := isNumber(V);
  if Result then
  begin
    D := GetNumber(V);
    Result := IsFiniteNum(D);
  end;
  if not Result then
    RuntimeError(Format('%s(): %s must be a number.', [Fn, What]));
end;

function GetRanged(const Fn, What: string; const V: TValue; Lo, Hi: Double; out D: Double): Boolean;
begin
  Result := GetFinite(Fn, What, V, D);
  if Result and ((D < Lo) or (D > Hi)) then
  begin
    RuntimeError(Format('%s(): %s must be between %s and %s (got %s).',
      [Fn, What, FloatToStr(Lo, SutoNumberFormat), FloatToStr(Hi, SutoNumberFormat),
       FloatToStr(D, SutoNumberFormat)]));
    Result := False;
  end;
end;

// "C4" = 60, "A4" = 69; sharps '#', flats 'b'; octave may be negative ("C-1" = 0).
function ParseNoteName(const S: AnsiString; out Note: Double): Boolean;
const
  Base: array['A'..'G'] of Integer = (9, 11, 0, 2, 4, 5, 7);
var
  i, Semi, Oct, Sign: Integer;
  C: AnsiChar;
begin
  Result := False;
  if Length(S) < 2 then Exit;
  C := UpCase(S[1]);
  if not (C in ['A'..'G']) then Exit;
  Semi := Base[C];
  i := 2;
  while (i <= Length(S)) and (S[i] in ['#', 'b']) do
  begin
    if S[i] = '#' then Inc(Semi) else Dec(Semi);
    Inc(i);
  end;
  Sign := 1;
  if (i <= Length(S)) and (S[i] = '-') then
  begin
    Sign := -1;
    Inc(i);
  end;
  if (i > Length(S)) or (Length(S) - i > 1) then Exit;
  Oct := 0;
  while i <= Length(S) do
  begin
    if not (S[i] in ['0'..'9']) then Exit;
    Oct := Oct * 10 + Ord(S[i]) - Ord('0');
    Inc(i);
  end;
  Note := (Sign * Oct + 1) * 12 + Semi;
  Result := True;
end;

function GetPitch(const Fn: string; const V: TValue; out P: Double): Boolean;
begin
  if isString(V) then
  begin
    Result := ParseNoteName(AsAnsiString(V), P);
    if not Result then
      RuntimeError(Format('%s(): "%s" is not a note name (try "C4", "F#3" or "Bb2").',
        [Fn, AsWideString(V)]));
    Exit;
  end;
  Result := isNumber(V) and IsFiniteNum(GetNumber(V));
  if Result then
  begin
    P := GetNumber(V);
    if (P < -24) or (P > 160) then
    begin
      RuntimeError(Format('%s(): pitch %s is out of range (MIDI note numbers run 0 to 127).',
        [Fn, FloatToStr(P, SutoNumberFormat)]));
      Result := False;
    end;
  end
  else
    RuntimeError(Fn + '(): pitch must be a MIDI note number or a note name like "C4".');
end;

// Optional absolute time in seconds -> sample; nil or absent -> TIME_NOW.
function GetTime(const Fn: string; ArgCount: Integer; Args: pValue; Index: Integer; out Sample: Int64): Boolean;
var
  T: Double;
begin
  Sample := TIME_NOW;
  Result := True;
  if not Present(ArgCount, Args, Index) then Exit;
  Result := GetRanged(Fn, 'time', Args[Index], 0, 1.0e7, T);
  if Result then Sample := Round(T * Host.Engine.SampleRate);
end;

function GetVoice(const Fn: string; const V: TValue; out Voice: Int64): Boolean;
begin
  Result := isNumber(V) and IsFiniteNum(GetNumber(V)) and (GetNumber(V) >= 1) and
    (Frac(GetNumber(V)) = 0) and (GetNumber(V) < Host.NextVoice);
  if Result then Voice := Trunc(GetNumber(V))
  else RuntimeError(Fn + '(): the first argument must be a voice returned by auNoteOn() or auPlay().');
end;

function GetInstrument(const Fn: string; const V: TValue; out Id: Integer): Boolean;
begin
  Result := isNumber(V) and IsFiniteNum(GetNumber(V)) and (Frac(GetNumber(V)) = 0) and
    (GetNumber(V) >= 1) and (GetNumber(V) < Host.NextInstrument);
  if Result then Id := Trunc(GetNumber(V))
  else RuntimeError(Fn + '(): the first argument must be an instrument returned by auInstrument().');
end;

function NewEvent(Kind: TEventKind; Time: Int64): TAudioEvent;
begin
  FillChar(Result, SizeOf(Result), 0);
  Result.Kind := Kind;
  Result.Time := Time;
end;

// Builds result dicts: the dict stays on the VM stack while keys are added.
type
  TDictBuilder = record
    Dict: pObjDictionary;
    procedure Start;
    procedure Num(const Key: AnsiString; V: Double);
    procedure Str(const Key: AnsiString; const V: string);
    procedure Bool(const Key: AnsiString; V: Boolean);
    function Finish: TValue;
  end;

procedure TDictBuilder.Start;
begin
  Dict := newDictionary(VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(Dict)));
end;

procedure TDictBuilder.Num(const Key: AnsiString; V: Double);
var
  K: pObjString;
begin
  K := CreateString(Key, VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(K)));
  DictSet(Dict, CreateObject(pObj(K)), CreateNumber(V), VM.MemTracker);
  Dec(VM.Stack.StackTop);
end;

procedure TDictBuilder.Str(const Key: AnsiString; const V: string);
var
  K, S: pObjString;
begin
  K := CreateString(Key, VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(K)));
  S := CreateString(WideToUtf8(V), VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(S)));
  DictSet(Dict, CreateObject(pObj(K)), CreateObject(pObj(S)), VM.MemTracker);
  Dec(VM.Stack.StackTop, 2);
end;

procedure TDictBuilder.Bool(const Key: AnsiString; V: Boolean);
var
  K: pObjString;
begin
  K := CreateString(Key, VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(K)));
  DictSet(Dict, CreateObject(pObj(K)), CreateBoolean(V), VM.MemTracker);
  Dec(VM.Stack.StackTop);
end;

function TDictBuilder.Finish: TValue;
begin
  Dec(VM.Stack.StackTop);
  Result := CreateObject(pObj(Dict));
end;

// ---- natives ------------------------------------------------------------------


// auOffline([sampleRate])
// Starts a new audio engine whose output is captured instead of played, at
// `sampleRate` (default 48000). Replaces any engine already running: its
// instruments, voices and capture are gone. Advance it with auRender().
function auOfflineNative(argCount: Integer; args: pValue): TValue;
var
  Rate: Double;
begin
  if not ArgCountOk('auOffline', argCount, 0, 1, '[sampleRate]') then Exit(CreateNilValue);
  Rate := DEFAULT_RATE;
  if Present(argCount, args, 0) and not GetRanged('auOffline', 'sampleRate', args[0], 8000, 192000, Rate) then
    Exit(CreateNilValue);
  if not NotInCallback('auOffline') then Exit(CreateNilValue);
  FreeAndNil(Host);
  Host := TAudioHost.Create(Round(Rate), False, 0);
  Result := CreateNilValue;
end;

// auStart([settings])
// Starts a new audio engine that plays live through the default sound device.
// Settings (optional): "latency" (seconds of audio queued ahead of the device,
// default 0.02; at least two device periods are used) and "sampleRate"
// (default 48000; Windows converts to the device's rate). Replaces any engine
// already running. If the device changes or goes away the engine carries on
// and reopens the new default device; auStats() reports it.
function auStartNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auStart';
var
  Rate, Latency, X: Double;
  D: pObjDictionary;
  E: pDictEntry;
  i: Integer;
  Key: AnsiString;
begin
  Result := CreateNilValue;
  if not ArgCountOk(Fn, argCount, 0, 1, '[settings]') then Exit;
  Rate := DEFAULT_RATE;
  Latency := DEFAULT_LATENCY_SEC;
  if Present(argCount, args, 0) then
  begin
    if not isDictionary(args[0]) then
      Exit(Fail(Fn + '(): settings must be a dict, for example ["latency": 0.03].'));
    D := pObjDictionary(GetObject(args[0]));
    for i := 0 to D^.Capacity - 1 do
    begin
      E := D^.Entries;
      Inc(E, i);
      if (not E^.occupied) or E^.tombstone then Continue;
      Key := '';
      if isString(E^.key) then Key := AsAnsiString(E^.key);
      if Key = 'latency' then
      begin
        if not GetRanged(Fn, '"latency"', E^.value, 0.003, 0.5, X) then Exit;
        Latency := X;
      end
      else if Key = 'sampleRate' then
      begin
        if not GetRanged(Fn, '"sampleRate"', E^.value, 8000, 192000, X) then Exit;
        Rate := X;
      end
      else
        Exit(Fail(Format('%s(): unknown setting "%s"; the settings are latency, sampleRate.',
          [Fn, ValueToStr(E^.key)])));
    end;
  end;
  if not NotInCallback(Fn) then Exit;
  FreeAndNil(Host);
  Host := TAudioHost.Create(Round(Rate), True, Latency);
end;

// ---- instrument settings ------------------------------------------------------

type
  // Handles one setting. Returns srOk, srFailed (an error was raised) or
  // srUnknown (not a key this dict takes).
  TSettingResult = (srOk, srFailed, srUnknown);
  TSettingHandler = reference to function(const Key: AnsiString; const V: TValue): TSettingResult;

// Calls Handler for every entry of the dict V. What names the dict in errors
// ("settings", "filter", "oscillator 2"...), Known lists its keys.
function ForEachSetting(const Fn, What: string; const V: TValue; const Known: string;
  const Handler: TSettingHandler): Boolean;
var
  D: pObjDictionary;
  E: pDictEntry;
  i: Integer;
begin
  Result := False;
  if not isDictionary(V) then
  begin
    RuntimeError(Format('%s(): %s must be a dict.', [Fn, What]));
    Exit;
  end;
  D := pObjDictionary(GetObject(V));
  for i := 0 to D^.Capacity - 1 do
  begin
    E := D^.Entries;
    Inc(E, i);
    if (not E^.occupied) or E^.tombstone then Continue;
    if not isString(E^.key) then
    begin
      RuntimeError(Format('%s(): the keys of %s must be strings.', [Fn, What]));
      Exit;
    end;
    case Handler(AsAnsiString(E^.key), E^.value) of
      srFailed: Exit;
      srUnknown:
        begin
          if What = 'settings' then
            RuntimeError(Format('%s(): unknown setting "%s"; the settings are %s.',
              [Fn, AsWideString(E^.key), Known]))
          else
            RuntimeError(Format('%s(): unknown setting "%s" in %s; its settings are %s.',
              [Fn, AsWideString(E^.key), What, Known]));
          Exit;
        end;
    end;
  end;
  Result := True;
end;

// Calls Handler for each element of an array of dicts (at most MaxCount).
function ForEachDict(const Fn, What: string; const V: TValue; MaxCount: Integer;
  const Handler: TFunc<Integer, TValue, Boolean>; out Count: Integer): Boolean;
var
  A: pObjArray;
  i: Integer;
begin
  Result := False;
  Count := 0;
  if not isArray(V) then
  begin
    RuntimeError(Format('%s(): "%s" must be an array of dicts.', [Fn, What]));
    Exit;
  end;
  A := pObjArray(GetObject(V));
  if (A^.Count < 1) or (A^.Count > MaxCount) then
  begin
    RuntimeError(Format('%s(): "%s" takes 1 to %d entries (got %d).', [Fn, What, MaxCount, A^.Count]));
    Exit;
  end;
  for i := 0 to A^.Count - 1 do
    if not Handler(i, A^.Elements[i]) then Exit;
  Count := A^.Count;
  Result := True;
end;

// One of Names (case-insensitive), as its index. What names the setting in
// errors: "wave", "filter type", "lfo2 wave"...
function ParseChoice(const Fn, What: string; const V: TValue; const Names: array of string;
  out Index: Integer): Boolean;
var
  S, List: string;
  i: Integer;
begin
  Result := False;
  List := '';
  for i := 0 to High(Names) do
  begin
    if i > 0 then
      if i = High(Names) then List := List + ' or ' else List := List + ', ';
    List := List + Names[i];
  end;
  if not isString(V) then
  begin
    RuntimeError(Format('%s(): %s must be a string: %s (got %s).', [Fn, What, List, ValueToStr(V)]));
    Exit;
  end;
  S := LowerCase(AsWideString(V));
  for i := 0 to High(Names) do
    if S = Names[i] then
    begin
      Index := i;
      Exit(True);
    end;
  RuntimeError(Format('%s(): unknown %s "%s"; use %s.', [Fn, What, AsWideString(V), List]));
end;

function ParseWave(const Fn, What: string; const V: TValue; out W: TWaveform): Boolean;
const
  WAVES: array[0..5] of TWaveform = (wfSine, wfTriangle, wfSaw, wfSquare, wfPulse, wfNoise);
var
  Idx: Integer;
begin
  Result := ParseChoice(Fn, What, V, ['sine', 'triangle', 'saw', 'square', 'pulse', 'noise'], Idx);
  if Result then W := WAVES[Idx];
end;
// attack/decay/sustain/release into Env; srUnknown for any other key.
function EnvSetting(const Fn, Where: string; const Key: AnsiString; const V: TValue;
  var Env: TEnvSpec): TSettingResult;
var
  X: Double;
  Ok: Boolean;
begin
  Result := srOk;
  if Key = 'attack' then begin Ok := GetRanged(Fn, Where + '"attack"', V, 0, 60, X); Env.Attack := X; end
  else if Key = 'decay' then begin Ok := GetRanged(Fn, Where + '"decay"', V, 0, 60, X); Env.Decay := X; end
  else if Key = 'sustain' then begin Ok := GetRanged(Fn, Where + '"sustain"', V, 0, 1, X); Env.Sustain := X; end
  else if Key = 'release' then begin Ok := GetRanged(Fn, Where + '"release"', V, 0, 60, X); Env.Release := X; end
  else Exit(srUnknown);
  if not Ok then Result := srFailed;
end;

function Num(Ok: Boolean): TSettingResult; inline;
begin
  if Ok then Result := srOk else Result := srFailed;
end;

const
  INSTRUMENT_KEYS = 'type, wave, width, detune, oscillators, unison, unisonDetune, unisonWidth, ' +
    'attack, decay, sustain, release, gain, pan, velocity, filter, lfo, lfo2, mode, glide, polyphony, ' +
    'algorithm, feedback, operators, string, bus, sends';
  STRING_KEYS = 'decay, damping, pick, brightness';
  OSC_KEYS = 'wave, width, gain, octave, semitones, detune';
  FILTER_KEYS = 'type, cutoff, resonance, keyTrack, envelope, velocity, attack, decay, sustain, release';
  LFO_KEYS = 'wave, rate, delay, fade, pitch, cutoff, gain, pan';
  OPERATOR_KEYS = 'ratio, fixed, detune, level, velocity, attack, decay, sustain, release';
  INSTRUMENT_TYPES: array[TInstrumentKind] of string = ('subtractive', 'fm', 'pluck');
  SUBTRACTIVE_ONLY: array[0..5] of AnsiString = ('wave', 'width', 'oscillators', 'unison', 'unisonDetune', 'unisonWidth');
  FM_ONLY: array[0..2] of AnsiString = ('algorithm', 'feedback', 'operators');

function ParseLfo(const Fn, What: string; const V: TValue; var L: TLfoSpec): Boolean;
var
  Spec: TLfoSpec;
begin
  Spec := L;
  Result := ForEachSetting(Fn, What, V, LFO_KEYS,
    function(const Key: AnsiString; const X: TValue): TSettingResult
    var
      D: Double;
      Idx: Integer;
    begin
      if Key = 'wave' then
      begin
        Result := Num(ParseChoice(Fn, What + ' wave', X, ['sine', 'triangle', 'saw', 'square', 'random'], Idx));
        if Result = srOk then Spec.Wave := TLfoWave(Idx);
      end
      else if Key = 'rate' then begin Result := Num(GetRanged(Fn, What + ' "rate"', X, 0, 200, D)); Spec.Rate := D; end
      else if Key = 'delay' then begin Result := Num(GetRanged(Fn, What + ' "delay"', X, 0, 60, D)); Spec.Delay := D; end
      else if Key = 'fade' then begin Result := Num(GetRanged(Fn, What + ' "fade"', X, 0, 60, D)); Spec.Fade := D; end
      else if Key = 'pitch' then begin Result := Num(GetRanged(Fn, What + ' "pitch"', X, -4800, 4800, D)); Spec.PitchCents := D; end
      else if Key = 'cutoff' then begin Result := Num(GetRanged(Fn, What + ' "cutoff"', X, -10, 10, D)); Spec.CutoffOct := D; end
      else if Key = 'gain' then begin Result := Num(GetRanged(Fn, What + ' "gain"', X, 0, 120, D)); Spec.GainDb := D; end
      else if Key = 'pan' then begin Result := Num(GetRanged(Fn, What + ' "pan"', X, 0, 1, D)); Spec.PanAmount := D; end
      else Result := srUnknown;
    end);
  if Result then L := Spec;
end;

// ---- mixer: buses, sends and effects -------------------------------------------

const
  EFFECT_TYPES: array[TEffectKind] of string = ('reverb', 'delay', 'chorus', 'compressor', 'eq', 'filter', 'drive');

function ParamNames(Kind: TEffectKind): string;
var
  Defs: TArray<TFxParamDef>;
  i: Integer;
begin
  Defs := FxParamDefs(Kind);
  Result := '';
  for i := 0 to High(Defs) do
  begin
    if i > 0 then Result := Result + ', ';
    Result := Result + Defs[i].Name;
  end;
end;

function FindParam(Kind: TEffectKind; const Name: string): Integer;
var
  Defs: TArray<TFxParamDef>;
begin
  Defs := FxParamDefs(Kind);
  for Result := 0 to High(Defs) do
    if Defs[Result].Name = Name then Exit;
  Result := -1;
end;

// A bus id from auBus(); with AllowMaster, also 0 or "master".
function GetBus(const Fn, What: string; const V: TValue; AllowMaster: Boolean; out Bus: Integer): Boolean;
var
  X: Double;
begin
  Result := False;
  if AllowMaster and isString(V) and (LowerCase(AsWideString(V)) = 'master') then
  begin
    Bus := MASTER_BUS;
    Exit(True);
  end;
  if isNumber(V) and GetFinite(Fn, What, V, X) and (Frac(X) = 0) and
     (((X >= 1) and (X < Host.NextBus)) or (AllowMaster and (X = 0))) then
  begin
    Bus := Round(X);
    Exit(True);
  end;
  if AllowMaster then
    RuntimeError(Format('%s(): %s must be a bus returned by auBus(), or "master".', [Fn, What]))
  else
    RuntimeError(Format('%s(): %s must be a bus returned by auBus().', [Fn, What]));
end;

function GetEffect(const Fn, What: string; const V: TValue; out Id: Integer): Boolean;
var
  X: Double;
begin
  Result := isNumber(V) and GetFinite(Fn, What, V, X) and (Frac(X) = 0) and
    (X >= 1) and (X <= Host.Effects.Count);
  if Result then
    Id := Round(X)
  else
    RuntimeError(Format('%s(): %s must be an effect returned by auEffect().', [Fn, What]));
end;

// A value for parameter Def of an effect.
function GetFxValue(const Fn, What: string; const Def: TFxParamDef; const V: TValue; out X: Double): Boolean;
var
  Idx, Bus: Integer;
begin
  case Def.Kind of
    pkBool:
      begin
        Result := isBoolean(V);
        if Result then X := Ord(GetBoolean(V))
        else RuntimeError(Format('%s(): %s must be true or false.', [Fn, What]));
      end;
    pkChoice:
      begin
        Result := ParseChoice(Fn, StringReplace(What, '"', '', [rfReplaceAll]), V, SplitString(Def.Choices, ','), Idx);
        X := Idx;
      end;
    pkBus:
      begin
        Result := GetBus(Fn, What, V, False, Bus);
        X := Bus;
      end;
  else
    Result := GetRanged(Fn, What, V, Def.Lo, Def.Hi, X);
  end;
end;

// Checks array V as the effect chain for Bus (an effect can be on one bus
// only) and returns the effect ids.
function CheckChain(const Fn: string; Bus: Integer; const V: TValue; out Ids: TArray<Integer>): Boolean;
var
  A: pObjArray;
  i, j, Id: Integer;
begin
  Result := False;
  if not isArray(V) then
  begin
    RuntimeError(Fn + '(): "effects" must be an array of effects from auEffect(), in the order they run.');
    Exit;
  end;
  A := pObjArray(GetObject(V));
  if A^.Count > MAX_BUS_FX then
  begin
    RuntimeError(Format('%s(): a bus takes at most %d effects.', [Fn, MAX_BUS_FX]));
    Exit;
  end;
  SetLength(Ids, A^.Count);
  for i := 0 to A^.Count - 1 do
  begin
    if not GetEffect(Fn, Format('item %d of "effects"', [i + 1]), A^.Elements[i], Id) then Exit;
    for j := 0 to i - 1 do
      if Ids[j] = Id then
      begin
        RuntimeError(Format('%s(): effect %d is in the list twice.', [Fn, Id]));
        Exit;
      end;
    if (Host.EffectBus[Id] >= 0) and (Host.EffectBus[Id] <> Bus) then
    begin
      RuntimeError(Format('%s(): effect %d is already on another bus; an effect can be on one bus only ' +
        '(make another with auEffect()).', [Fn, Id]));
      Exit;
    end;
    Ids[i] := Id;
  end;
  Result := True;
end;

function SendChain(Bus: Integer; const Ids: TArray<Integer>): Boolean;
var
  C: TAudioCommand;
  i, Id: Integer;
begin
  Result := False;
  FillChar(C, SizeOf(C), 0);
  C.Kind := ckBus;
  C.BusId := Bus;
  C.BusChainOnly := True;
  C.BusFxCount := Length(Ids);
  for i := 0 to High(Ids) do C.BusFx[i] := Ids[i];
  if not Host.Send(C) then Exit;
  for i := 1 to MAX_EFFECTS do
    if Host.EffectBus[i] = Bus then Host.EffectBus[i] := -1;
  for Id in Ids do Host.EffectBus[Id] := Bus;
  Result := True;
end;

// Puts the effects in array V on Bus, replacing its chain.
function SetChain(const Fn: string; Bus: Integer; const V: TValue): Boolean;
var
  Ids: TArray<Integer>;
begin
  Result := CheckChain(Fn, Bus, V, Ids) and SendChain(Bus, Ids);
end;

function CurrentStats: TAudioStats;
var
  Poly: Integer;
begin
  if Host.IsLive then Result := Host.Output.Stats(Poly) else Result := Host.Engine.Stats;
end;

// auEffect(type, [settings]) -> effect
// Makes an effect to put on a bus with auBus(["effects": [...]]) or
// auMaster(["effects": [...]]). Types and their settings:
//   "reverb"      size, decay (s), damping, predelay (s), mix, width, lowcut (Hz), modulation
//   "delay"       time (s) or beats (on the tempo map), feedback, mix, pingpong, tone (Hz), lowcut (Hz)
//   "chorus"      rate (Hz), depth (ms), delay (ms), mix, width, voices, feedback
//   "compressor"  threshold (dB), ratio, attack (s), release (s), knee (dB), makeup (dB),
//                 key (a bus to duck under), mix
//   "eq"          lowFreq, lowGain, midFreq, midGain, midQ, highFreq, highGain, lowCut, highCut
//   "filter"      type (lowpass, highpass, bandpass, notch), cutoff (Hz), resonance, mix
//   "drive"       drive (dB), type (soft, hard, tube), bias, lowcut (Hz), tone (Hz), cabinet,
//                 level (dB), mix
// Reverb and delay are fully wet by default (mix 1), for a send bus; on a
// bus of their own sounds, give a mix. auSetEffect() changes a setting later.
function auEffectNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auEffect';
var
  Idx: Integer;
  Kind: TEffectKind;
  Fx: TAudioEffect;
  Defs: TArray<TFxParamDef>;
  C: TAudioCommand;
  Names: TArray<string>;
  k: TEffectKind;
begin
  Result := CreateNilValue;
  if not NeedHost(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 1, 2, 'type, [settings]') then Exit;
  SetLength(Names, Ord(High(TEffectKind)) + 1);
  for k := Low(TEffectKind) to High(TEffectKind) do Names[Ord(k)] := EFFECT_TYPES[k];
  if not ParseChoice(Fn, 'effect type', args[0], Names, Idx) then Exit;
  Kind := TEffectKind(Idx);
  if Host.Effects.Count >= MAX_EFFECTS then
    Exit(Fail(Format('%s(): an engine holds at most %d effects.', [Fn, MAX_EFFECTS])));
  Defs := FxParamDefs(Kind);
  Fx := CreateEffect(Kind, Host.Engine.SampleRate);
  Host.Effects.Add(Fx);   // owned from here, even if a setting is wrong
  if Present(argCount, args, 1) then
    if not ForEachSetting(Fn, EFFECT_TYPES[Kind] + ' settings', args[1], ParamNames(Kind),
      function(const Key: AnsiString; const V: TValue): TSettingResult
      var
        P: Integer;
        X: Double;
      begin
        P := FindParam(Kind, string(Key));
        if P < 0 then Exit(srUnknown);
        if not GetFxValue(Fn, '"' + string(Key) + '"', Defs[P], V, X) then Exit(srFailed);
        Fx.SetParam(P, X, 0);
        Result := srOk;
      end) then
    begin
      Host.Effects.Delete(Host.Effects.Count - 1);
      Exit;
    end;
  FillChar(C, SizeOf(C), 0);
  C.Kind := ckEffect;
  C.EffectId := Host.Effects.Count;
  C.Effect := Fx;
  if not Host.Send(C) then Exit;
  Result := CreateNumber(Host.Effects.Count);
end;

// auSetEffect(effect, setting, value, [rampSeconds], [time])
// Changes an effect setting (see auEffect), with a smooth ramp over
// `rampSeconds` (frequencies ramp evenly in pitch), at `time` (default now).
function auSetEffectNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auSetEffect';
var
  Id, P: Integer;
  Fx: TAudioEffect;
  Defs: TArray<TFxParamDef>;
  X, Ramp: Double;
  T: Int64;
  E: TAudioEvent;
begin
  Result := CreateNilValue;
  if not NeedHost(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 3, 5, 'effect, setting, value, [rampSeconds], [time]') then Exit;
  if not GetEffect(Fn, 'the first argument', args[0], Id) then Exit;
  Fx := Host.Effects[Id - 1];
  Defs := FxParamDefs(Fx.Kind);
  P := -1;
  if isString(args[1]) then P := FindParam(Fx.Kind, AsWideString(args[1]));
  if P < 0 then
    Exit(Fail(Format('%s(): a %s has no setting "%s"; its settings are %s.',
      [Fn, EFFECT_TYPES[Fx.Kind], ValueToStr(args[1]), ParamNames(Fx.Kind)])));
  if not GetFxValue(Fn, '"' + Defs[P].Name + '"', Defs[P], args[2], X) then Exit;
  Ramp := 0;
  if Present(argCount, args, 3) and not GetRanged(Fn, 'rampSeconds', args[3], 0, 3600, Ramp) then Exit;
  if Defs[P].Kind in [pkBool, pkChoice, pkBus] then Ramp := 0;   // these switch
  if not GetTime(Fn, argCount, args, 4, T) then Exit;
  E := NewEvent(ekFxSet, T);
  E.Voice := Id;
  E.Index := P;
  E.Value := X;
  E.RampSec := Ramp;
  Host.SendEvent(E);
end;

const
  BUS_KEYS = 'gain, pan, mute, effects';

// auBus([settings]) -> bus
// A mix bus: instruments play into it (auInstrument "bus") or send to it
// ("sends"), it runs its effects in order, then its fader (gain in dB, pan,
// mute) into the master. Settings: gain, pan, mute (bool), effects (an array
// from auEffect()). Up to 15 buses. auSetBus() changes them later.
function auBusNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auBus';
var
  C: TAudioCommand;
  Chain: TValue;
  HasChain: Boolean;
  Bus: Integer;
  Ids: TArray<Integer>;
begin
  Result := CreateNilValue;
  if not NeedHost(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 0, 1, '[settings]') then Exit;
  if Host.NextBus >= MAX_BUSES then
    Exit(Fail(Format('%s(): an engine has at most %d buses.', [Fn, MAX_BUSES - 1])));
  FillChar(C, SizeOf(C), 0);
  C.Kind := ckBus;
  C.BusId := Host.NextBus;
  HasChain := False;
  Chain := CreateNilValue;
  if Present(argCount, args, 0) then
    if not ForEachSetting(Fn, 'settings', args[0], BUS_KEYS,
      function(const Key: AnsiString; const V: TValue): TSettingResult
      var
        X: Double;
      begin
        Result := srOk;
        if Key = 'gain' then begin Result := Num(GetRanged(Fn, '"gain"', V, -120, 24, X)); C.BusGainDb := X; end
        else if Key = 'pan' then begin Result := Num(GetRanged(Fn, '"pan"', V, -1, 1, X)); C.BusPan := X; end
        else if Key = 'mute' then
        begin
          if not isBoolean(V) then
          begin
            RuntimeError(Fn + '(): "mute" must be true or false.');
            Exit(srFailed);
          end;
          C.BusMute := GetBoolean(V);
        end
        else if Key = 'effects' then begin Chain := V; HasChain := True; end
        else Result := srUnknown;
      end) then Exit;
  Bus := Host.NextBus;
  // Check the effects before making the bus: a mistake makes nothing.
  if HasChain and not CheckChain(Fn, Bus, Chain, Ids) then Exit;
  if not Host.Send(C) then Exit;
  Inc(Host.NextBus);
  if HasChain and not SendChain(Bus, Ids) then Exit;
  Result := CreateNumber(Bus);
end;

// auSetBus(bus, setting, value, [rampSeconds], [time])
// Changes a bus: "gain" (dB), "pan" (-1 to 1) or "mute" (true/false; always
// fades over at least 10 ms), ramped over `rampSeconds`, at `time` (default
// now); or "effects" (a new array of effects, at once).
function auSetBusNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auSetBus';
var
  Bus: Integer;
  Name: string;
  E: TAudioEvent;
  Ramp, X: Double;
  T: Int64;
begin
  Result := CreateNilValue;
  if not NeedHost(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 3, 5, 'bus, setting, value, [rampSeconds], [time]') then Exit;
  if not GetBus(Fn, 'the first argument', args[0], False, Bus) then Exit;
  Name := '';
  if isString(args[1]) then Name := AsWideString(args[1]);
  if Name = 'effects' then
  begin
    SetChain(Fn, Bus, args[2]);
    Exit;
  end;
  E := NewEvent(ekBusSet, 0);
  E.Voice := Bus;
  if Name = 'gain' then
  begin
    E.Param := vpGain;
    if not GetRanged(Fn, 'gain', args[2], -120, 24, X) then Exit;
  end
  else if Name = 'pan' then
  begin
    E.Param := vpPan;
    if not GetRanged(Fn, 'pan', args[2], -1, 1, X) then Exit;
  end
  else if Name = 'mute' then
  begin
    E.Param := vpMute;
    if not isBoolean(args[2]) then Exit(Fail(Fn + '(): mute must be true or false.'));
    X := Ord(GetBoolean(args[2]));
  end
  else
    Exit(Fail(Format('%s(): unknown setting "%s"; use "gain", "pan", "mute" or "effects".', [Fn, ValueToStr(args[1])])));
  Ramp := 0;
  if Present(argCount, args, 3) and not GetRanged(Fn, 'rampSeconds', args[3], 0, 3600, Ramp) then Exit;
  if not GetTime(Fn, argCount, args, 4, T) then Exit;
  E.Time := T;
  E.Value := X;
  E.RampSec := Ramp;
  Host.SendEvent(E);
end;

// auSetSend(instrument, bus, db, [rampSeconds], [time])
// Sets how much of an instrument goes to a bus besides its own output: a
// reverb or delay bus, say. -120 dB turns the send off. Ramps and timing as
// for auSetBus(). Notes already playing follow the change.
function auSetSendNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auSetSend';
var
  Ins, Bus: Integer;
  Db, Ramp: Double;
  T: Int64;
  E: TAudioEvent;
begin
  Result := CreateNilValue;
  if not NeedHost(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 3, 5, 'instrument, bus, db, [rampSeconds], [time]') then Exit;
  if not GetInstrument(Fn, args[0], Ins) then Exit;
  if not GetBus(Fn, 'the second argument', args[1], False, Bus) then Exit;
  if not GetRanged(Fn, 'db', args[2], -120, 24, Db) then Exit;
  Ramp := 0;
  if Present(argCount, args, 3) and not GetRanged(Fn, 'rampSeconds', args[3], 0, 3600, Ramp) then Exit;
  if not GetTime(Fn, argCount, args, 4, T) then Exit;
  E := NewEvent(ekSendSet, T);
  E.Instrument := Ins;
  E.Index := Bus;
  E.Value := Db;
  E.RampSec := Ramp;
  Host.SendEvent(E);
end;

// auMeter([bus]) -> dB
// The recent peak level of a bus's output, or of the master output (the
// default, or "master"), in dBFS; it falls back over about 0.3 s.
function auMeterNative(argCount: Integer; args: pValue): TValue;
var
  Bus: Integer;
begin
  Result := CreateNilValue;
  if not NeedHost('auMeter') then Exit;
  if not ArgCountOk('auMeter', argCount, 0, 1, '[bus]') then Exit;
  Bus := MASTER_BUS;
  if Present(argCount, args, 0) and not GetBus('auMeter', 'bus', args[0], True, Bus) then Exit;
  Result := CreateNumber(GainToDb(CurrentStats.BusPeak[Bus]));
end;

// auGainReduction(effect) -> dB
// How many dB a compressor is taking off right now (0 for other effects).
function auGainReductionNative(argCount: Integer; args: pValue): TValue;
var
  Id: Integer;
begin
  Result := CreateNilValue;
  if not NeedHost('auGainReduction') then Exit;
  if not ArgCountOk('auGainReduction', argCount, 1, 1, 'effect') then Exit;
  if not GetEffect('auGainReduction', 'the first argument', args[0], Id) then Exit;
  Result := CreateNumber(CurrentStats.FxMeter[Id]);
end;

// "sends": [[bus, dB], ...]
function ParseSends(const Fn: string; const V: TValue; var Ins: TInstrument): Boolean;
var
  A, S: pObjArray;
  i, Bus: Integer;
  Db: Double;
begin
  Result := False;
  if not isArray(V) then
  begin
    RuntimeError(Fn + '(): "sends" must be an array of [bus, dB] pairs, for example [[reverb, -12]].');
    Exit;
  end;
  A := pObjArray(GetObject(V));
  if A^.Count > MAX_SENDS then
  begin
    RuntimeError(Format('%s(): an instrument has at most %d sends.', [Fn, MAX_SENDS]));
    Exit;
  end;
  for i := 0 to A^.Count - 1 do
  begin
    if not isArray(A^.Elements[i]) or (pObjArray(GetObject(A^.Elements[i]))^.Count <> 2) then
    begin
      RuntimeError(Format('%s(): send %d must be [bus, dB].', [Fn, i + 1]));
      Exit;
    end;
    S := pObjArray(GetObject(A^.Elements[i]));
    if not GetBus(Fn, Format('the bus of send %d', [i + 1]), S^.Elements[0], False, Bus) then Exit;
    if not GetRanged(Fn, Format('the level of send %d', [i + 1]), S^.Elements[1], -120, 24, Db) then Exit;
    Ins.SendBus[i] := Bus;
    Ins.SendDb[i] := Db;
  end;
  Ins.SendCount := A^.Count;
  Result := True;
end;
// auInstrument([settings]) -> instrument
// Defines an instrument and returns its id for auPlay()/auNoteOn(). Every
// setting is optional. The sound comes from oscillators ("type":
// "subtractive", the default), from four FM operators ("type": "fm") or from
// a plucked string ("type": "pluck"), then goes through the filter, the LFOs
// and the amplitude envelope.
//
// Oscillators:
//   wave         "sine" (default), "triangle", "saw", "square", "pulse", "noise"
//   width        pulse width, 0.01 to 0.99 (default 0.25)
//   detune       cents
//   oscillators  instead of wave/width/detune, up to 3 mixed oscillators, each
//                ["wave", "width", "gain" (dB), "octave", "semitones", "detune"]
//   unison       1 to 7 copies of every oscillator, spread by "unisonDetune"
//                (cents, default 20) and "unisonWidth" (stereo, 0 to 1, default 0.6)
// Amplitude:
//   attack, decay, release (seconds; defaults 0.005, 0.1, 0.2), sustain (0 to 1,
//   default 0.8; 0 makes a percussive sound), gain (dB, default -12), pan (-1 to
//   1), velocity (0 to 1, default 1: how much velocity changes the level)
// Filter, a dict:
//   type ("lowpass", "highpass", "bandpass", "notch"), cutoff (Hz), resonance
//   (0 to 1), keyTrack (0 to 1), envelope (octaves the filter envelope opens it,
//   may be negative), velocity (octaves at full velocity), and its envelope's
//   attack, decay, sustain, release
// LFOs, "lfo" and "lfo2", dicts:
//   wave ("sine", "triangle", "saw", "square", "random"), rate (Hz), delay and
//   fade (seconds), and depths: pitch (cents), cutoff (octaves), gain (dB of
//   tremolo), pan (0 to 1)
// Voices:
//   mode ("poly", "mono": every note retriggers, "legato": overlapping notes
//   glide on), glide (seconds), polyphony (most voices this instrument uses)
// FM ("type": "fm"):
//   algorithm (0 to 7, the classic 4-operator connections: 0 is 1>2>3>4,
//   7 is all four in parallel), feedback (0 to 1, on operator 1), operators: up
//   to 4 dicts of ratio (of the note frequency) or fixed (Hz), detune (cents),
//   level (0 to 1), velocity (0 to 1) and attack, decay, sustain, release
// Plucked string ("type": "pluck"):
//   string: a dict of decay (seconds to fall 60 dB at 110 Hz, default 4;
//   higher notes ring shorter), damping (0 to 1, default 0.35: how much faster
//   the highs die), pick (0.02 to 0.5, default 0.14: where it is picked, from
//   the bridge), brightness (0 to 1, default 0.6; velocity adds to it). The
//   envelope defaults to attack 0, sustain 1, release 0.08, so the string
//   rings until let go. Pitch moves bend it; with "mode": "mono" a new note
//   picks it again while it rings, with "legato" it slides.
// Mixing (any type):
//   bus (a bus from auBus(), default the master), sends ([[bus, dB], ...], up
//   to 4: also into those buses, for a shared reverb or delay; see auSetSend)
// Oscillators are band-limited (no aliasing); envelopes never click.
function auInstrumentNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auInstrument';
var
  Ins: TInstrument;
  Seen: TDictionary<AnsiString, Boolean>;
  C: TAudioCommand;
  K: AnsiString;
  Count: Integer;
  OscVal, OpsVal, FilterVal: TValue;
  HasOsc, HasOps, HasFilter, HasFilterEnv: Boolean;
begin
  Result := CreateNilValue;
  if not NeedHost(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 0, 1, 'settings') then Exit;
  Ins := DefaultInstrument;
  if Present(argCount, args, 0) then
  begin
    if not isDictionary(args[0]) then
      Exit(Fail(Fn + '(): settings must be a dict, for example ["wave": "saw", "release": 0.3].'));
    Seen := TDictionary<AnsiString, Boolean>.Create;
    try
      HasOsc := False;
      HasOps := False;
      HasFilter := False;
      if not ForEachSetting(Fn, 'settings', args[0], INSTRUMENT_KEYS,
        function(const Key: AnsiString; const V: TValue): TSettingResult
        var
          X: Double;
          Idx: Integer;
        begin
          Seen.AddOrSetValue(Key, True);
          Result := srOk;
          if Key = 'type' then
          begin
            Result := Num(ParseChoice(Fn, 'type', V, ['subtractive', 'fm', 'pluck'], Idx));
            if Result = srOk then Ins.Kind := TInstrumentKind(Idx);
          end
          else if Key = 'wave' then Result := Num(ParseWave(Fn, 'wave', V, Ins.Wave))
          else if Key = 'width' then begin Result := Num(GetRanged(Fn, '"width"', V, 0.01, 0.99, X)); Ins.Width := X; end
          else if Key = 'detune' then begin Result := Num(GetRanged(Fn, '"detune"', V, -4800, 4800, X)); Ins.DetuneCents := X; end
          else if Key = 'oscillators' then begin OscVal := V; HasOsc := True; end
          else if Key = 'unison' then
          begin
            Result := Num(GetRanged(Fn, '"unison"', V, 1, MAX_UNISON, X));
            Ins.Unison := Round(X);
          end
          else if Key = 'unisonDetune' then begin Result := Num(GetRanged(Fn, '"unisonDetune"', V, 0, 1200, X)); Ins.UnisonDetune := X; end
          else if Key = 'unisonWidth' then begin Result := Num(GetRanged(Fn, '"unisonWidth"', V, 0, 1, X)); Ins.UnisonWidth := X; end
          else if Key = 'attack' then begin Result := Num(GetRanged(Fn, '"attack"', V, 0, 60, X)); Ins.Attack := X; end
          else if Key = 'decay' then begin Result := Num(GetRanged(Fn, '"decay"', V, 0, 60, X)); Ins.Decay := X; end
          else if Key = 'sustain' then begin Result := Num(GetRanged(Fn, '"sustain"', V, 0, 1, X)); Ins.Sustain := X; end
          else if Key = 'release' then begin Result := Num(GetRanged(Fn, '"release"', V, 0, 60, X)); Ins.Release := X; end
          else if Key = 'gain' then begin Result := Num(GetRanged(Fn, '"gain"', V, -120, 24, X)); Ins.GainDb := X; end
          else if Key = 'pan' then begin Result := Num(GetRanged(Fn, '"pan"', V, -1, 1, X)); Ins.Pan := X; end
          else if Key = 'velocity' then begin Result := Num(GetRanged(Fn, '"velocity"', V, 0, 1, X)); Ins.VelocitySens := X; end
          else if Key = 'filter' then begin FilterVal := V; HasFilter := True; end
          else if Key = 'lfo' then Result := Num(ParseLfo(Fn, 'lfo', V, Ins.Lfo[0]))
          else if Key = 'lfo2' then Result := Num(ParseLfo(Fn, 'lfo2', V, Ins.Lfo[1]))
          else if Key = 'mode' then
          begin
            Result := Num(ParseChoice(Fn, 'mode', V, ['poly', 'mono', 'legato'], Idx));
            if Result = srOk then Ins.Mode := TVoiceMode(Idx);
          end
          else if Key = 'glide' then begin Result := Num(GetRanged(Fn, '"glide"', V, 0, 10, X)); Ins.Glide := X; end
          else if Key = 'polyphony' then
          begin
            Result := Num(GetRanged(Fn, '"polyphony"', V, 1, MAX_POLYPHONY, X));
            Ins.Polyphony := Round(X);
          end
          else if Key = 'algorithm' then
          begin
            Result := Num(GetRanged(Fn, '"algorithm"', V, 0, FM_ALGORITHMS - 1, X));
            if (Result = srOk) and (Frac(X) <> 0) then
            begin
              RuntimeError(Fn + '(): "algorithm" must be a whole number from 0 to 7.');
              Result := srFailed;
            end;
            Ins.FmAlgorithm := Round(X);
          end
          else if Key = 'feedback' then begin Result := Num(GetRanged(Fn, '"feedback"', V, 0, 1, X)); Ins.FmFeedback := X; end
          else if Key = 'operators' then begin OpsVal := V; HasOps := True; end
          else if Key = 'string' then
            Result := Num(ForEachSetting(Fn, '"string"', V, STRING_KEYS,
              function(const SKey: AnsiString; const SV: TValue): TSettingResult
              var
                D: Double;
              begin
                if SKey = 'decay' then begin Result := Num(GetRanged(Fn, 'string "decay"', SV, 0.05, 60, D)); Ins.StrDecay := D; end
                else if SKey = 'damping' then begin Result := Num(GetRanged(Fn, 'string "damping"', SV, 0, 1, D)); Ins.StrDamping := D; end
                else if SKey = 'pick' then begin Result := Num(GetRanged(Fn, 'string "pick"', SV, 0.02, 0.5, D)); Ins.StrPick := D; end
                else if SKey = 'brightness' then begin Result := Num(GetRanged(Fn, 'string "brightness"', SV, 0, 1, D)); Ins.StrBright := D; end
                else Result := srUnknown;
              end))
          else if Key = 'bus' then Result := Num(GetBus(Fn, '"bus"', V, True, Ins.Bus))
          else if Key = 'sends' then Result := Num(ParseSends(Fn, V, Ins))          else Result := srUnknown;
        end) then Exit;

      // Settings that belong to another kind of instrument are mistakes.
      if Ins.Kind <> ikSubtractive then
        for K in SUBTRACTIVE_ONLY do
          if Seen.ContainsKey(K) then
            Exit(Fail(Format('%s(): "%s" is for subtractive instruments, not "type": "%s".',
              [Fn, string(K), INSTRUMENT_TYPES[Ins.Kind]])));
      if Ins.Kind <> ikFm then
        for K in FM_ONLY do
          if Seen.ContainsKey(K) then
            Exit(Fail(Format('%s(): "%s" is for FM instruments; add "type": "fm".', [Fn, string(K)])));
      if (Ins.Kind <> ikPluck) and Seen.ContainsKey('string') then
        Exit(Fail(Fn + '(): "string" is for plucked strings; add "type": "pluck".'));
      // A string decays by itself: unless told otherwise, the envelope only
      // shapes its release (a hand on the string).
      if Ins.Kind = ikPluck then
      begin
        if not Seen.ContainsKey('attack') then Ins.Attack := 0;
        if not Seen.ContainsKey('decay') then Ins.Decay := 0;
        if not Seen.ContainsKey('sustain') then Ins.Sustain := 1;
        if not Seen.ContainsKey('release') then Ins.Release := 0.08;
      end;
      if HasOsc and (Seen.ContainsKey('wave') or Seen.ContainsKey('width')) then
        Exit(Fail(Fn + '(): use either "wave"/"width" or "oscillators", not both.'));
    finally
      Seen.Free;
    end;

    if HasOsc then
    begin
      if not ForEachDict(Fn, 'oscillators', OscVal, MAX_OSC_SPECS,
        function(Index: Integer; V: TValue): Boolean
        var
          What: string;
        begin
          What := Format('oscillator %d', [Index + 1]);
          Ins.Osc[Index].Wave := wfSaw;
          Ins.Osc[Index].Width := 0.5;
          Result := ForEachSetting(Fn, What, V, OSC_KEYS,
            function(const Key: AnsiString; const X: TValue): TSettingResult
            var
              D: Double;
            begin
              if Key = 'wave' then Result := Num(ParseWave(Fn, What + ' wave', X, Ins.Osc[Index].Wave))
              else if Key = 'width' then begin Result := Num(GetRanged(Fn, What + ' "width"', X, 0.01, 0.99, D)); Ins.Osc[Index].Width := D; end
              else if Key = 'gain' then begin Result := Num(GetRanged(Fn, What + ' "gain"', X, -120, 24, D)); Ins.Osc[Index].GainDb := D; end
              else if Key = 'octave' then
              begin
                Result := Num(GetRanged(Fn, What + ' "octave"', X, -4, 4, D));
                Ins.Osc[Index].Semis := Ins.Osc[Index].Semis + 12 * D;
              end
              else if Key = 'semitones' then
              begin
                Result := Num(GetRanged(Fn, What + ' "semitones"', X, -48, 48, D));
                Ins.Osc[Index].Semis := Ins.Osc[Index].Semis + D;
              end
              else if Key = 'detune' then begin Result := Num(GetRanged(Fn, What + ' "detune"', X, -4800, 4800, D)); Ins.Osc[Index].DetuneCents := D; end
              else Result := srUnknown;
            end);
        end, Count) then Exit;
      Ins.OscCount := Count;
    end;

    if HasFilter then
    begin
      HasFilterEnv := False;
      Ins.Filter := fmLowpass;
      if not ForEachSetting(Fn, 'filter', FilterVal, FILTER_KEYS,
        function(const Key: AnsiString; const V: TValue): TSettingResult
        var
          X: Double;
          Idx: Integer;
        begin
          if Key = 'type' then
          begin
            Result := Num(ParseChoice(Fn, 'filter type', V, ['lowpass', 'highpass', 'bandpass', 'notch'], Idx));
            if Result = srOk then Ins.Filter := TFilterMode(Idx + 1);
          end
          else if Key = 'cutoff' then begin Result := Num(GetRanged(Fn, 'filter "cutoff"', V, 10, 24000, X)); Ins.Cutoff := X; end
          else if Key = 'resonance' then begin Result := Num(GetRanged(Fn, 'filter "resonance"', V, 0, 1, X)); Ins.Resonance := X; end
          else if Key = 'keyTrack' then begin Result := Num(GetRanged(Fn, 'filter "keyTrack"', V, 0, 1, X)); Ins.KeyTrack := X; end
          else if Key = 'envelope' then begin Result := Num(GetRanged(Fn, 'filter "envelope"', V, -10, 10, X)); Ins.FilterEnvOct := X; end
          else if Key = 'velocity' then begin Result := Num(GetRanged(Fn, 'filter "velocity"', V, -10, 10, X)); Ins.FilterVelOct := X; end
          else
          begin
            Result := EnvSetting(Fn, 'filter ', Key, V, Ins.FilterEnv);
            if Result = srOk then HasFilterEnv := True;
          end;
        end) then Exit;

    end;

    if HasOps then
    begin
      if not ForEachDict(Fn, 'operators', OpsVal, FM_OPS,
        function(Index: Integer; V: TValue): Boolean
        var
          What: string;
        begin
          What := Format('operator %d', [Index + 1]);
          Result := ForEachSetting(Fn, What, V, OPERATOR_KEYS,
            function(const Key: AnsiString; const X: TValue): TSettingResult
            var
              D: Double;
            begin
              if Key = 'ratio' then begin Result := Num(GetRanged(Fn, What + ' "ratio"', X, 0, 64, D)); Ins.FmOps[Index].Ratio := D; end
              else if Key = 'fixed' then begin Result := Num(GetRanged(Fn, What + ' "fixed"', X, 0.01, 20000, D)); Ins.FmOps[Index].FixedHz := D; end
              else if Key = 'detune' then begin Result := Num(GetRanged(Fn, What + ' "detune"', X, -1200, 1200, D)); Ins.FmOps[Index].DetuneCents := D; end
              else if Key = 'level' then begin Result := Num(GetRanged(Fn, What + ' "level"', X, 0, 1, D)); Ins.FmOps[Index].Level := D; end
              else if Key = 'velocity' then begin Result := Num(GetRanged(Fn, What + ' "velocity"', X, 0, 1, D)); Ins.FmOps[Index].Velocity := D; end
              else Result := EnvSetting(Fn, What + ' ', Key, X, Ins.FmOps[Index].Env);
            end);
        end, Count) then Exit;
      // Operators not given are silent.
      while Count < FM_OPS do
      begin
        Ins.FmOps[Count].Level := 0;
        Inc(Count);
      end;
    end;
  end;

  if Host.NextInstrument >= MAX_INSTRUMENTS then
    Exit(Fail(Format('%s(): too many instruments (the limit is %d).', [Fn, MAX_INSTRUMENTS - 1])));
  FillChar(C, SizeOf(C), 0);
  C.Kind := ckInstrument;
  C.InstrumentId := Host.NextInstrument;
  C.Instrument := Ins;
  if not Host.Send(C) then Exit;
  Result := CreateNumber(Host.NextInstrument);
  Inc(Host.NextInstrument);
end;

function StartNote(const Fn: string; argCount: Integer; args: pValue;
  HasDuration: Boolean): TValue;
var
  Ins, VelIdx, TimeIdx: Integer;
  Pitch, Vel, Dur: Double;
  T: Int64;
  E: TAudioEvent;
  Voice: Int64;
begin
  if not NeedHost(Fn) then Exit(CreateNilValue);
  if HasDuration then
  begin
    if not ArgCountOk(Fn, argCount, 3, 5, 'instrument, pitch, duration, [velocity], [time]') then Exit(CreateNilValue);
    VelIdx := 3;
  end
  else
  begin
    if not ArgCountOk(Fn, argCount, 2, 4, 'instrument, pitch, [velocity], [time]') then Exit(CreateNilValue);
    VelIdx := 2;
  end;
  TimeIdx := VelIdx + 1;
  if not GetInstrument(Fn, args[0], Ins) then Exit(CreateNilValue);
  if not GetPitch(Fn, args[1], Pitch) then Exit(CreateNilValue);
  Dur := 0;
  if HasDuration and not GetRanged(Fn, 'duration', args[2], 0, 3600, Dur) then Exit(CreateNilValue);
  Vel := 0.8;
  if Present(argCount, args, VelIdx) and not GetRanged(Fn, 'velocity', args[VelIdx], 0, 1, Vel) then
    Exit(CreateNilValue);
  if not GetTime(Fn, argCount, args, TimeIdx, T) then Exit(CreateNilValue);

  Voice := Host.NextVoice;
  Inc(Host.NextVoice);
  E := NewEvent(ekNoteOn, T);
  E.Voice := Voice;
  E.Instrument := Ins;
  E.Pitch := Pitch;
  E.Velocity := Vel;
  // The engine releases the note Dur after it actually starts.
  E.HasGate := HasDuration;
  E.Gate := Round(Dur * Host.Engine.SampleRate);
  if not Host.SendEvent(E) then Exit(CreateNilValue);
  // Remember future starts: an auNoteOff/auStop/auSet aimed earlier than the
  // note's start waits for it instead of arriving first and being lost.
  if T > Host.NowSample then
  begin
    Host.PruneStarts;
    Host.PendingStarts.AddOrSetValue(Voice, T);
  end;
  Result := CreateNumber(Voice);
end;

// auNoteOn(instrument, pitch, [velocity], [time]) -> voice
// Starts a note that holds until auNoteOff(voice). `pitch` is a MIDI note
// number (60 = C4, fractions allowed) or a name like "C4" or "F#3"; velocity
// 0 to 1 (default 0.8, level goes with its square); `time` in seconds on the
// auNow() clock (default now).
function auNoteOnNative(argCount: Integer; args: pValue): TValue;
begin
  Result := StartNote('auNoteOn', argCount, args, False);
end;

// auPlay(instrument, pitch, duration, [velocity], [time]) -> voice
// Plays a note for `duration` seconds, then releases it. `pitch` is a MIDI
// note number (60 = C4) or a name like "C4"; velocity 0 to 1 (default 0.8);
// `time` in seconds on the auNow() clock (default now). Lands on the exact
// sample.
function auPlayNative(argCount: Integer; args: pValue): TValue;
begin
  Result := StartNote('auPlay', argCount, args, True);
end;

// auNoteOff / auStop: (voice, [time])
function VoiceEvent(const Fn: string; Kind: TEventKind; argCount: Integer; args: pValue): TValue;
var
  Voice, T, Start: Int64;
  E: TAudioEvent;
begin
  Result := CreateNilValue;
  if not NeedHost(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 1, 2, 'voice, [time]') then Exit;
  if not GetVoice(Fn, args[0], Voice) then Exit;
  if not GetTime(Fn, argCount, args, 1, T) then Exit;
  // An event for a note that has not started yet waits for its start.
  Start := Host.NoteStart(Voice);
  if T < Start then T := Start;
  E := NewEvent(Kind, T);
  E.Voice := Voice;
  if not Host.SendEvent(E) then Exit;
end;

// auNoteOff(voice, [time])
// Releases a voice from auNoteOn() at `time` (default now): it fades over the
// instrument's release time.
function auNoteOffNative(argCount: Integer; args: pValue): TValue;
begin
  Result := VoiceEvent('auNoteOff', ekNoteOff, argCount, args);
end;

// auStop(voice, [time])
// Stops a voice at `time` (default now) with a 5 ms fade, whatever its
// release time.
function auStopNative(argCount: Integer; args: pValue): TValue;
begin
  Result := VoiceEvent('auStop', ekStop, argCount, args);
end;

// auStopAll([time])
// Stops every voice at `time` (default now) with a 5 ms fade, and every
// pattern that has started by then.
function auStopAllNative(argCount: Integer; args: pValue): TValue;
var
  T: Int64;
  i: Integer;
begin
  Result := CreateNilValue;
  if not NeedHost('auStopAll') then Exit;
  if not ArgCountOk('auStopAll', argCount, 0, 1, '[time]') then Exit;
  if not GetTime('auStopAll', argCount, args, 0, T) then Exit;
  if not Host.SendEvent(NewEvent(ekStopAll, T)) then Exit;
  // Patterns started before then stop then too (as the engine does).
  if T < 0 then T := Host.NowSample;
  for i := 0 to MAX_PLAYERS - 1 do
    with Host.Players[i] do
      if (Id <> 0) and (Host.BeatSample(StartBeat) < T) then
        StopBeat := Min(StopBeat, Host.Tempo.SampleToBeat(T));
end;

// auSet(voice, param, value, [rampSeconds], [time])
// Changes a playing voice: "pitch" (MIDI note or name: a glide), "gain" (dB,
// on top of the instrument's), "pan" (-1 to 1) or "cutoff" (the filter's base
// cutoff in Hz; the envelope, key tracking and LFOs still apply). With `rampSeconds` the
// change is a smooth ramp; `time` is when it starts (default now).
function auSetNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auSet';
var
  Voice, T, Start: Int64;
  Name: AnsiString;
  E: TAudioEvent;
  Value, Ramp: Double;
  Ok: Boolean;
begin
  Result := CreateNilValue;
  if not NeedHost(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 3, 5, 'voice, param, value, [rampSeconds], [time]') then Exit;
  if not GetVoice(Fn, args[0], Voice) then Exit;
  if not isString(args[1]) then
  begin
    RuntimeError(Fn + '(): param must be "pitch", "gain" or "pan".');
    Exit;
  end;
  Name := AsAnsiString(args[1]);
  E := NewEvent(ekSet, 0);
  if Name = 'pitch' then
  begin
    E.Param := vpPitch;
    Ok := GetPitch(Fn, args[2], Value);
  end
  else if Name = 'gain' then
  begin
    E.Param := vpGain;
    Ok := GetRanged(Fn, 'gain', args[2], -120, 24, Value);
  end
  else if Name = 'pan' then
  begin
    E.Param := vpPan;
    Ok := GetRanged(Fn, 'pan', args[2], -1, 1, Value);
  end
  else if Name = 'cutoff' then
  begin
    E.Param := vpCutoff;
    Ok := GetRanged(Fn, 'cutoff', args[2], 10, 24000, Value);
  end
  else
  begin
    RuntimeError(Format('%s(): unknown param "%s"; use "pitch", "gain", "pan" or "cutoff".', [Fn, AsWideString(args[1])]));
    Exit;
  end;
  if not Ok then Exit;
  Ramp := 0;
  if Present(argCount, args, 3) and not GetRanged(Fn, 'rampSeconds', args[3], 0, 3600, Ramp) then Exit;
  if not GetTime(Fn, argCount, args, 4, T) then Exit;
  Start := Host.NoteStart(Voice);
  if T < Start then T := Start;
  E.Time := T;
  E.Voice := Voice;
  E.Value := Value;
  E.RampSec := Ramp;
  if not Host.SendEvent(E) then Exit;
end;

function SendMaster(Setting: TMasterSetting; Value: Double): Boolean;
var
  C: TAudioCommand;
begin
  FillChar(C, SizeOf(C), 0);
  C.Kind := ckMaster;
  C.Setting := Setting;
  C.Value := Value;
  Result := Host.Send(C);
end;

// auMaster(settings)
// Master bus settings: "gain" (dB, default 0), "ceiling" (dBFS, default -1:
// the limiter keeps every sample at or below it), "limiter" (true/false) and
// "polyphony" (voices at once, 1 to 192, default 64; the quietest released
// voice, else the oldest, fades out to make room).
function auMasterNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auMaster';
var
  D: pObjDictionary;
  E: pDictEntry;
  i: Integer;
  Key: AnsiString;
  X: Double;
begin
  Result := CreateNilValue;
  if not NeedHost(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 1, 1, 'settings') then Exit;
  if not isDictionary(args[0]) then
  begin
    RuntimeError(Fn + '(): settings must be a dict, for example ["gain": -3].');
    Exit;
  end;
  D := pObjDictionary(GetObject(args[0]));
  for i := 0 to D^.Capacity - 1 do
  begin
    E := D^.Entries;
    Inc(E, i);
    if (not E^.occupied) or E^.tombstone then Continue;
    Key := '';
    if isString(E^.key) then Key := AsAnsiString(E^.key);
    if Key = 'gain' then
    begin
      if not GetRanged(Fn, '"gain"', E^.value, -120, 24, X) then Exit;
      if not SendMaster(msGain, X) then Exit;
    end
    else if Key = 'ceiling' then
    begin
      if not GetRanged(Fn, '"ceiling"', E^.value, -60, 0, X) then Exit;
      if not SendMaster(msCeiling, X) then Exit;
    end
    else if Key = 'limiter' then
    begin
      if not isBoolean(E^.value) then
      begin
        RuntimeError(Fn + '(): "limiter" must be true or false.');
        Exit;
      end;
      if not SendMaster(msLimiter, Ord(GetBoolean(E^.value))) then Exit;
    end
    else if Key = 'polyphony' then
    begin
      if not GetRanged(Fn, '"polyphony"', E^.value, 1, MAX_POLYPHONY, X) then Exit;
      if not SendMaster(msPolyphony, Round(X)) then Exit;
    end
    else if Key = 'effects' then
    begin
      if not SetChain(Fn, MASTER_BUS, E^.value) then Exit;
    end
    else
    begin
      RuntimeError(Format('%s(): unknown setting "%s"; the settings are gain, ceiling, limiter, polyphony, effects.',
        [Fn, ValueToStr(E^.key)]));
      Exit;
    end;
  end;
end;

// auNow() -> number
// The engine clock in seconds: the time auPlay() and friends schedule against.
// Live, it moves with the sound device and is always a time a new event can
// still land on exactly (it runs one buffer ahead of what you hear).
function auNowNative(argCount: Integer; args: pValue): TValue;
begin
  if not NeedHost('auNow') then Exit(CreateNilValue);
  if not ArgCountOk('auNow', argCount, 0, 0, '') then Exit(CreateNilValue);
  Result := CreateNumber(Host.NowSample / Host.Engine.SampleRate);
end;


// Offline: renders Sec seconds into the capture, stopping at each callback's
// beat to run it (so what it schedules for that beat lands on it exactly).
function RenderOffline(const Fn: string; Sec: Double): Boolean;
var
  Target, N, Due: Int64;
  Buf: array[0..2 * RENDER_CHUNK - 1] of Single;
  Skip, Ran: Integer;
  SW: TStopwatch;
begin
  Target := Host.Engine.Position + Round(Sec * Host.Engine.SampleRate);
  if Host.Capture.Frames + (Target - Host.Engine.Position) > Round(MAX_CAPTURE_SEC * Host.Engine.SampleRate) then
  begin
    RuntimeError(Format('%s(): an offline render is limited to %d minutes.', [Fn, MAX_CAPTURE_SEC div 60]));
    Exit(False);
  end;
  SW := TStopwatch.StartNew;
  try
    repeat
      if not Host.RunCallbacks(Host.Engine.Position, Ran) then Exit(False);
      if Host.Engine.Position >= Target then Break;
      Due := Host.NextDue;
      N := Min(Target, Due) - Host.Engine.Position;
      if N < 1 then N := 1;
      N := Min(N, RENDER_CHUNK);
      Host.Engine.Render(@Buf[0], N);
      Skip := Min(Host.SkipFrames, N);
      if Skip < N then Host.Capture.Append(@Buf[Skip * 2], N - Skip);
      Dec(Host.SkipFrames, Skip);
    until False;
  finally
    Host.RenderedSec := Host.RenderedSec + Sec;
    Host.RenderWallSec := Host.RenderWallSec + SW.Elapsed.TotalSeconds;
  end;
  Result := True;
end;

// Live: runs the callbacks due within CALLBACK_AHEAD_SEC.
function PollLive(out Ran: Integer): Boolean;
begin
  Result := Host.RunCallbacks(Host.NowSample + Round(CALLBACK_AHEAD_SEC * Host.Engine.SampleRate), Ran);
end;

// auWait(seconds)
// Lets the engine run for `seconds` (0 or less returns at once). Live, the
// script waits while it plays: use it to keep a script that is not a game
// running until its music has finished (games keep running anyway).
// Offline, it renders, like auRender().
function auWaitNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auWait';
var
  Sec: Double;
  Target, Now: Int64;
  Ran: Integer;
begin
  Result := CreateNilValue;
  if not NeedHost(Fn) then Exit;
  if not NotInCallback(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 1, 1, 'seconds') then Exit;
  // A wait for a moment already past returns at once.
  if not GetRanged(Fn, 'seconds', args[0], -1.0e9, 24 * 3600, Sec) then Exit;
  if Sec < 0 then Sec := 0;
  if not Host.IsLive then
  begin
    RenderOffline(Fn, Sec);
    Exit;
  end;
  Target := Host.NowSample + Round(Sec * Host.Engine.SampleRate);
  repeat
    if not PollLive(Ran) then Exit;
    Now := Host.NowSample;
    if Now >= Target then Break;
    Sleep(Max(1, Min(10, Round((Target - Now) * 1000 / Host.Engine.SampleRate))));
    if Assigned(AudioHostIdle) and AudioHostIdle() then
    begin
      RuntimeError(Fn + '(): cancelled.');
      Exit;
    end;
  until False;
end;

// auRender(seconds)
// Offline engines: renders the next `seconds` of audio into the capture and
// moves auNow() on. A capture holds up to 30 minutes.
function auRenderNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auRender';
var
  Sec: Double;
begin
  Result := CreateNilValue;
  if not NeedOffline(Fn) then Exit;
  if not NotInCallback(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 1, 1, 'seconds') then Exit;
  if not GetRanged(Fn, 'seconds', args[0], 0, MAX_CAPTURE_SEC, Sec) then Exit;
  RenderOffline(Fn, Sec);
end;

// auSaveWav(path, [bits])
// Writes the capture as a stereo WAV file: 16-bit (default) or 24-bit PCM with
// dither, or 32-bit float.
function auSaveWavNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auSaveWav';
var
  Bits: Double;
begin
  Result := CreateNilValue;
  if not NeedOffline(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 1, 2, 'path, [bits]') then Exit;
  if not isString(args[0]) then
  begin
    RuntimeError(Fn + '(): path must be a string.');
    Exit;
  end;
  Bits := 16;
  if Present(argCount, args, 1) then
  begin
    if not GetFinite(Fn, 'bits', args[1], Bits) then Exit;
    if (Bits <> 16) and (Bits <> 24) and (Bits <> 32) then
    begin
      RuntimeError(Fn + '(): bits must be 16, 24 or 32.');
      Exit;
    end;
  end;
  try
    Host.Capture.SaveWav(AsWideString(args[0]), Round(Bits));
  except
    on E: Exception do
      RuntimeError(Format('%s(): could not write "%s": %s', [Fn, AsWideString(args[0]), E.Message]));
  end;
end;

function SecondsArg(const Fn, What: string; argCount: Integer; args: pValue; Index: Integer;
  Default: Int64; out Frame: Int64): Boolean;
var
  S: Double;
begin
  Frame := Default;
  Result := True;
  if Present(argCount, args, Index) then
  begin
    Result := GetRanged(Fn, What, args[Index], 0, MAX_CAPTURE_SEC, S);
    if Result then Frame := Round(S * Host.Capture.SampleRate);
  end;
end;

// auAnalyze([from], [to]) -> dict
// Measures the capture between `from` and `to` seconds (default all of it).
// Keys: seconds, peak, peakDb, rms, rmsDb, maxStep (the largest jump between
// neighbouring samples: clicks show up here on smooth sounds), clipped (samples
// at full scale) and dc.
function auAnalyzeNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auAnalyze';
var
  FromF, ToF: Int64;
  A: TAudioAnalysis;
  B: TDictBuilder;
begin
  if not NeedOffline(Fn) then Exit(CreateNilValue);
  if not ArgCountOk(Fn, argCount, 0, 2, '[from], [to]') then Exit(CreateNilValue);
  if not SecondsArg(Fn, 'from', argCount, args, 0, 0, FromF) then Exit(CreateNilValue);
  if not SecondsArg(Fn, 'to', argCount, args, 1, -1, ToF) then Exit(CreateNilValue);
  A := Host.Capture.Analyze(FromF, ToF);
  B.Start;
  B.Num('seconds', A.Frames / Host.Capture.SampleRate);
  B.Num('peak', A.Peak);
  B.Num('peakDb', GainToDb(A.Peak));
  B.Num('rms', A.Rms);
  B.Num('rmsDb', GainToDb(A.Rms));
  B.Num('maxStep', A.MaxStep);
  B.Num('clipped', A.Clipped);
  B.Num('dc', A.Dc);
  Result := B.Finish;
end;

// auOnsets([thresholdDb], [minGapSeconds]) -> array
// Times (seconds) in the capture where the level rises above `thresholdDb`
// (default -50) after at least `minGapSeconds` (default 0.02) below it.
function auOnsetsNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auOnsets';
var
  Thr, Gap: Double;
  On: TArray<Int64>;
  Arr: pObjArray;
  i: Integer;
begin
  if not NeedOffline(Fn) then Exit(CreateNilValue);
  if not ArgCountOk(Fn, argCount, 0, 2, '[thresholdDb], [minGapSeconds]') then Exit(CreateNilValue);
  Thr := -50;
  Gap := 0.02;
  if Present(argCount, args, 0) and not GetRanged(Fn, 'thresholdDb', args[0], -200, 0, Thr) then
    Exit(CreateNilValue);
  if Present(argCount, args, 1) and not GetRanged(Fn, 'minGapSeconds', args[1], 0, 60, Gap) then
    Exit(CreateNilValue);
  On := Host.Capture.Onsets(Thr, Round(Gap * Host.Capture.SampleRate));
  Arr := newArray(VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(Arr)));
  for i := 0 to High(On) do
  begin
    EnsureArrayCapacity(Arr, VM.MemTracker);
    Arr^.Elements[Arr^.Count] := CreateNumber(On[i] / Host.Capture.SampleRate);
    Inc(Arr^.Count);
  end;
  Dec(VM.Stack.StackTop);
  Result := CreateObject(pObj(Arr));
end;

// auStats() -> dict
// Engine counters: time, sampleRate, voices (playing now), peakVoices,
// polyphony, voicesStolen, hardSteals, lateEvents (scheduled in the past),
// pendingEvents, badSamples, limiterGainDb (deepest gain reduction so far),
// live (true/false) and renderSpeed (offline: times faster than real time).
// Live engines add device (its name, "" while there is none), deviceRate,
// latency and period (seconds), deviceChanges, underruns (the device ran dry:
// an audible gap), errors, lastError, cpu (percent of real time spent
// rendering) and queued (commands not yet taken by the audio thread).
function auStatsNative(argCount: Integer; args: pValue): TValue;
var
  S: TAudioStats;
  O: TOutputStatus;
  B: TDictBuilder;
  Poly: Integer;
begin
  if not NeedHost('auStats') then Exit(CreateNilValue);
  if not ArgCountOk('auStats', argCount, 0, 0, '') then Exit(CreateNilValue);
  if Host.IsLive then
    S := Host.Output.Stats(Poly)
  else
  begin
    S := Host.Engine.Stats;
    Poly := Host.Engine.Polyphony;
  end;
  B.Start;
  B.Bool('live', Host.IsLive);
  B.Num('time', Host.NowSample / Host.Engine.SampleRate);
  B.Num('sampleRate', Host.Engine.SampleRate);
  B.Num('voices', S.ActiveVoices);
  B.Num('peakVoices', S.PeakVoices);
  B.Num('polyphony', Poly);
  B.Num('voicesStolen', S.VoicesStolen);
  B.Num('hardSteals', S.HardSteals);
  B.Num('lateEvents', S.LateEvents);
  B.Num('pendingEvents', S.PendingEvents);
  B.Num('badSamples', S.BadSamples);
  B.Num('limiterGainDb', GainToDb(S.LimiterMinGain));
  B.Num('beat', Host.NowBeat);
  B.Num('tempo', Host.Tempo.BpmAt(Host.NowBeat));
  B.Num('players', S.Players);
  B.Num('callbacks', Host.Callbacks.Count);
  B.Num('missedCallbacks', Host.MissedCallbacks);
  if Host.IsLive then
  begin
    O := Host.Output.Status;
    B.Str('device', O.DeviceName);
    B.Num('deviceRate', O.DeviceRate);
    B.Num('latency', O.LatencySec);
    B.Num('period', O.PeriodSec);
    B.Num('deviceChanges', Max(0, O.DeviceChanges - 1));
    B.Num('underruns', O.Underruns);
    B.Num('errors', O.Errors);
    B.Str('lastError', O.LastError);
    B.Num('cpu', O.CpuPercent);
    B.Num('queued', Host.Output.Commands.Count);
  end
  else if Host.RenderWallSec > 0 then
    B.Num('renderSpeed', Host.RenderedSec / Host.RenderWallSec)
  else
    B.Num('renderSpeed', 0);
  Result := B.Finish;
end;

// ---- music: tempo, patterns, callbacks -----------------------------------------

const
  BEAT_EPS = 1e-9;
  MAX_BEAT = 1.0e9;

function GetBeat(const Fn, What: string; const V: TValue; out B: Double): Boolean;
begin
  Result := GetRanged(Fn, What, V, 0, MAX_BEAT, B);
end;

// A beat the script asks for must not have passed.
function BeatNotPassed(const Fn, What: string; B: Double): Boolean;
var
  Now: Double;
begin
  Now := Host.NowBeat;
  Result := B >= Now - BEAT_EPS;
  if not Result then
    RuntimeError(Format('%s(): %s %s has already passed (it is beat %s now).',
      [Fn, What, FloatToStrF(B, ffGeneral, 8, 0), FloatToStrF(Now, ffGeneral, 8, 0)]));
end;

// A script function taking at most the parameters in Params ("beat, time").
// It is passed only as many as it declares.
function GetFunction(const Fn, What, Params: string; const V: TValue): Boolean;
var
  Arity, Count: Integer;
begin
  Result := isClosure(V);
  if not Result then
  begin
    RuntimeError(Format('%s(): %s must be a function, for example fun (%s) { ... }.', [Fn, What, Params]));
    Exit;
  end;
  Arity := pObjClosure(GetObject(V))^.func^.arity;
  Count := Length(SplitString(Params, ','));
  Result := Arity <= Count;
  if not Result then
    RuntimeError(Format('%s(): %s takes %d parameters, but it is called with at most %d: (%s).',
      [Fn, What, Arity, Count, Params]));
end;

// The first beat at or after now on the grid Offset + k * Every.
function NextGridBeat(Every, Offset: Double): Double;
var
  Now, K: Double;
begin
  Now := Host.NowBeat;
  K := Ceil((Now - Offset) / Every - BEAT_EPS);
  Result := Offset + K * Every;
  // Floating point can land a hair before now: step on.
  if Result < Now - BEAT_EPS then Result := Result + Every;
end;

function AddCallback(Kind: TAudioCallbackKind; const Fn: TValue; Beat: Double): TAudioCallback;
begin
  Result := TAudioCallback.Create(Host.NextCallback, Kind, Fn, Beat);
  Inc(Host.NextCallback);
  Host.Callbacks.Add(Result);
end;

// auTempo([bpm], [beat]) -> number
// Sets the tempo to `bpm` (1 to 999) from `beat` on (default now), or with no
// arguments returns the tempo now. Beats count from 0 at the engine's start;
// the tempo is 120 until set. A change moves every pattern note and callback
// not yet played; notes scheduled in seconds stay where they are.
function auTempoNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auTempo';
var
  Bpm, Beat: Double;
  C: TAudioCommand;
begin
  Result := CreateNilValue;
  if not NeedHost(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 0, 2, '[bpm], [beat]') then Exit;
  if not Present(argCount, args, 0) then
    Exit(CreateNumber(Host.Tempo.BpmAt(Host.NowBeat)));
  if not GetRanged(Fn, 'bpm', args[0], MIN_BPM, MAX_BPM, Bpm) then Exit;
  Beat := Host.NowBeat;
  if Present(argCount, args, 1) then
  begin
    if not GetBeat(Fn, 'beat', args[1], Beat) then Exit;
    if not BeatNotPassed(Fn, 'beat', Beat) then Exit;
  end;
  if Host.Tempo.CountAfter(Host.NowBeat) >= MAX_TEMPO_AHEAD then
    Exit(Fail(Format('%s(): %d tempo changes are already waiting; set fewer ahead of time.', [Fn, MAX_TEMPO_AHEAD])));
  if Host.Tempo.Count > MAX_TEMPO_SEGMENTS div 2 then Host.Tempo.Forget(Host.NowSample);
  Host.Tempo.SetTempo(Beat, Bpm);
  FillChar(C, SizeOf(C), 0);
  C.Kind := ckTempo;
  C.Beat := Beat;
  C.Bpm := Bpm;
  if not Host.Send(C) then Exit;
  Result := CreateNumber(Bpm);
end;

// auBeat([time]) -> number
// The beat (with a fraction) at `time` in seconds, default now.
function auBeatNative(argCount: Integer; args: pValue): TValue;
var
  T: Int64;
begin
  Result := CreateNilValue;
  if not NeedHost('auBeat') then Exit;
  if not ArgCountOk('auBeat', argCount, 0, 1, '[time]') then Exit;
  if not GetTime('auBeat', argCount, args, 0, T) then Exit;
  if T < 0 then T := Host.NowSample;
  Result := CreateNumber(Host.Tempo.SampleToBeat(T));
end;

// auBeatTime(beat) -> seconds
// When `beat` falls, in seconds on the auNow() clock, under the tempo map as
// it is now. Use it to give auPlay() and friends a time in beats.
function auBeatTimeNative(argCount: Integer; args: pValue): TValue;
var
  B: Double;
begin
  Result := CreateNilValue;
  if not NeedHost('auBeatTime') then Exit;
  if not ArgCountOk('auBeatTime', argCount, 1, 1, 'beat') then Exit;
  if not GetBeat('auBeatTime', 'beat', args[0], B) then Exit;
  Result := CreateNumber(Host.BeatSample(B) / Host.Engine.SampleRate);
end;

// auNextBeat([every], [offset]) -> beat
// The next beat at or after now on a grid of `every` beats (default 1),
// shifted by `offset`: auNextBeat(4) is the start of the next 4/4 bar.
function auNextBeatNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auNextBeat';
var
  Every, Offset: Double;
begin
  Result := CreateNilValue;
  if not NeedHost(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 0, 2, '[every], [offset]') then Exit;
  Every := 1;
  Offset := 0;
  if Present(argCount, args, 0) and not GetRanged(Fn, 'every', args[0], MIN_EVERY_BEATS, 1.0e6, Every) then Exit;
  if Present(argCount, args, 1) and not GetRanged(Fn, 'offset', args[1], -1.0e6, 1.0e6, Offset) then Exit;
  Result := CreateNumber(NextGridBeat(Every, Offset));
end;

// auPattern(notes, [length]) -> pattern
// A loop of notes for auPlayPattern(). Each note is an array
// [beat, pitch, length, [velocity], [instrument]]: its start in beats from the
// pattern start, a MIDI note or name, a length in beats, velocity 0 to 1
// (default 0.8) and an instrument (default the player's). `length` is the
// pattern's length in beats (default: whole 4-beat bars covering every note).
// A pattern never changes once made; make another to change it.
function auPatternNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auPattern';
var
  A, N: pObjArray;
  Pat: TPatternData;
  i, k: Integer;
  Note: TPatternNote;
  Len, MaxBeat: Double;
  HasLen: Boolean;
  What: string;
  Notes: TArray<TPatternNote>;
  Order: TArray<Integer>;
begin
  Result := CreateNilValue;
  if not NeedHost(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 1, 2, 'notes, [length]') then Exit;
  if not isArray(args[0]) then
    Exit(Fail(Fn + '(): notes must be an array of notes, for example [[0, "C4", 1], [1, "E4", 1]].'));
  HasLen := Present(argCount, args, 1);
  Len := 0;
  if HasLen and not GetRanged(Fn, 'length', args[1], MIN_EVERY_BEATS, 100000, Len) then Exit;
  A := pObjArray(GetObject(args[0]));
  if (A^.Count = 0) and not HasLen then
    Exit(Fail(Fn + '(): a pattern with no notes needs a length.'));
  if A^.Count > 100000 then
    Exit(Fail(Fn + '(): a pattern holds at most 100000 notes.'));
  SetLength(Notes, A^.Count);
  MaxBeat := 0;
  for i := 0 to A^.Count - 1 do
  begin
    What := Format('note %d', [i + 1]);
    if not isArray(A^.Elements[i]) then
      Exit(Fail(Format('%s(): %s must be an array [beat, pitch, length, [velocity], [instrument]] (got %s).',
        [Fn, What, ValueToStr(A^.Elements[i])])));
    N := pObjArray(GetObject(A^.Elements[i]));
    if (N^.Count < 3) or (N^.Count > 5) then
      Exit(Fail(Format('%s(): %s has %d values; a note is [beat, pitch, length, [velocity], [instrument]].',
        [Fn, What, N^.Count])));
    if not GetRanged(Fn, 'the beat of ' + What, N^.Elements[0], 0, 100000, Note.Beat) then Exit;
    if not GetPitch(Fn, N^.Elements[1], Note.Pitch) then Exit;
    if not GetRanged(Fn, 'the length of ' + What, N^.Elements[2], 0.0001, 100000, Note.Length) then Exit;
    Note.Velocity := 0.8;
    if (N^.Count > 3) and not isNill(N^.Elements[3]) and
       not GetRanged(Fn, 'the velocity of ' + What, N^.Elements[3], 0, 1, Note.Velocity) then Exit;
    Note.Instrument := 0;
    if (N^.Count > 4) and not isNill(N^.Elements[4]) and
       not GetInstrument(Fn, N^.Elements[4], Note.Instrument) then Exit;
    if HasLen and (Note.Beat >= Len) then
      Exit(Fail(Format('%s(): %s starts at beat %s, outside the pattern''s %s beats.',
        [Fn, What, FloatToStrF(Note.Beat, ffGeneral, 8, 0), FloatToStrF(Len, ffGeneral, 8, 0)])));
    MaxBeat := Max(MaxBeat, Note.Beat);
    Notes[i] := Note;
  end;
  if not HasLen then
    Len := Max(4, 4 * Ceil(MaxBeat / 4 + BEAT_EPS));
  // Sort by beat, keeping the order of notes on the same beat.
  SetLength(Order, Length(Notes));
  for i := 0 to High(Order) do Order[i] := i;
  TArray.Sort<Integer>(Order, TComparer<Integer>.Construct(
    function(const L, R: Integer): Integer
    begin
      if Notes[L].Beat < Notes[R].Beat then Result := -1
      else if Notes[L].Beat > Notes[R].Beat then Result := 1
      else Result := L - R;
    end));
  Pat := TPatternData.Create;
  Host.PatternStore.Add(Pat);
  SetLength(Pat.Notes, Length(Notes));
  for k := 0 to High(Order) do
  begin
    Pat.Notes[k] := Notes[Order[k]];
    if Pat.Notes[k].Instrument = 0 then Pat.NeedsInstrument := True;
  end;
  Pat.Length := Len;
  Host.Patterns.Add(Pat);
  Result := CreateNumber(Host.Patterns.Count);
end;

function GetPattern(const Fn: string; const V: TValue; out Pat: TPatternData): Boolean;
var
  Id: Double;
begin
  Result := isNumber(V) and GetFinite(Fn, 'pattern', V, Id) and (Frac(Id) = 0) and
    (Id >= 1) and (Id <= Host.Patterns.Count);
  if Result then
    Pat := Host.Patterns[Round(Id) - 1]
  else
    RuntimeError(Fn + '(): the first argument must be a pattern returned by auPattern().');
end;

// auPatternLength(pattern) -> beats
function auPatternLengthNative(argCount: Integer; args: pValue): TValue;
var
  Pat: TPatternData;
begin
  Result := CreateNilValue;
  if not NeedHost('auPatternLength') then Exit;
  if not ArgCountOk('auPatternLength', argCount, 1, 1, 'pattern') then Exit;
  if GetPattern('auPatternLength', args[0], Pat) then Result := CreateNumber(Pat.Length);
end;

// A copy of Pat with swing applied (still sorted).
function SwungPattern(Pat: TPatternData; const Spec: TPlayerSpec): TPatternData;
var
  i, j: Integer;
  N: TPatternNote;
begin
  Result := TPatternData.Create;
  Host.PatternStore.Add(Result);
  Result.Length := Pat.Length;
  Result.NeedsInstrument := Pat.NeedsInstrument;
  Result.Notes := Copy(Pat.Notes);
  for i := 0 to High(Result.Notes) do
    Result.Notes[i].Beat := Min(SwungBeat(Spec, Result.Notes[i].Beat), Pat.Length - BEAT_EPS);
  // Insertion sort: swing moves a note past at most a few neighbours.
  for i := 1 to High(Result.Notes) do
  begin
    N := Result.Notes[i];
    j := i - 1;
    while (j >= 0) and (Result.Notes[j].Beat > N.Beat) do
    begin
      Result.Notes[j + 1] := Result.Notes[j];
      Dec(j);
    end;
    Result.Notes[j + 1] := N;
  end;
end;

const
  PLAY_KEYS = 'instrument, at, repeat, transpose, velocity, swing, swingUnit, onLoop';

// auPlayPattern(pattern, [settings]) -> player
// Plays a pattern on the engine clock: it keeps exact time however busy the
// script is, and follows tempo changes. Settings, all optional:
//   instrument  for notes that do not name one
//   at          the beat to start on (default the next beat; auNextBeat(4)
//               for the next bar)
//   repeat      how many times to play it (default 0: loop until stopped)
//   transpose   semitones;  velocity  scales note velocities (0 to 2)
//   swing       0 to 1: notes on every second `swingUnit` (default 0.5 beat)
//               come late, up to a triplet feel at 1
//   onLoop      fun (iteration, beat, time) called as each loop starts
//               (from auWait() or auPoll(); see auOnBeat)
function auPlayPatternNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auPlayPattern';
var
  Pat: TPatternData;
  Spec: TPlayerSpec;
  Repeats: Double;
  OnLoop: TValue;
  HasOnLoop, HasAt: Boolean;
  Slot, i: Integer;
  Now: Int64;
  C: TAudioCommand;
  cb: TAudioCallback;
begin
  Result := CreateNilValue;
  if not NeedHost(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 1, 2, 'pattern, [settings]') then Exit;
  if not GetPattern(Fn, args[0], Pat) then Exit;
  FillChar(Spec, SizeOf(Spec), 0);
  Spec.Pattern := Pat;
  Spec.Velocity := 1;
  Spec.SwingUnit := 0.5;
  Repeats := 0;
  HasOnLoop := False;
  HasAt := False;
  OnLoop := CreateNilValue;
  if Present(argCount, args, 1) then
    if not ForEachSetting(Fn, 'settings', args[1], PLAY_KEYS,
      function(const Key: AnsiString; const V: TValue): TSettingResult
      var
        X: Double;
      begin
        if Key = 'instrument' then Result := Num(GetInstrument(Fn, V, Spec.Instrument))
        else if Key = 'at' then
        begin
          Result := Num(GetBeat(Fn, '"at"', V, Spec.StartBeat));
          HasAt := True;
        end
        else if Key = 'repeat' then
        begin
          Result := Num(GetRanged(Fn, '"repeat"', V, 0, 1.0e6, Repeats));
          if (Result = srOk) and (Frac(Repeats) <> 0) then
          begin
            RuntimeError(Fn + '(): "repeat" must be a whole number (0 loops until stopped).');
            Result := srFailed;
          end;
        end
        else if Key = 'transpose' then begin Result := Num(GetRanged(Fn, '"transpose"', V, -96, 96, X)); Spec.Transpose := X; end
        else if Key = 'velocity' then begin Result := Num(GetRanged(Fn, '"velocity"', V, 0, 2, X)); Spec.Velocity := X; end
        else if Key = 'swing' then begin Result := Num(GetRanged(Fn, '"swing"', V, 0, 1, X)); Spec.Swing := X; end
        else if Key = 'swingUnit' then begin Result := Num(GetRanged(Fn, '"swingUnit"', V, MIN_EVERY_BEATS, 16, X)); Spec.SwingUnit := X; end
        else if Key = 'onLoop' then
        begin
          Result := Num(GetFunction(Fn, '"onLoop"', 'iteration, beat, time', V));
          OnLoop := V;
          HasOnLoop := True;
        end
        else Result := srUnknown;
      end) then Exit;
  if Pat.NeedsInstrument and (Spec.Instrument = 0) then
    Exit(Fail(Fn + '(): this pattern has notes without an instrument; give one: ' +
      'auPlayPattern(p, ["instrument": lead]).'));
  if HasAt then
  begin
    if not BeatNotPassed(Fn, '"at" beat', Spec.StartBeat) then Exit;
  end
  else
    Spec.StartBeat := NextGridBeat(1, 0);
  Spec.Repeats := Round(Repeats);
  if Spec.Swing > 0 then Spec.Pattern := SwungPattern(Pat, Spec);

  // A free slot: one never used, or one whose player ended over a second ago
  // (the engine has long since played its last note).
  Now := Host.NowSample;
  Slot := -1;
  for i := 0 to MAX_PLAYERS - 1 do
    if (Host.Players[i].Id = 0) or
       (not IsInfinite(Host.Players[i].EndBeat) and   // a loop until stopped is never free
        (Host.BeatSample(Host.Players[i].EndBeat) + Host.Engine.SampleRate < Now)) then
    begin
      Slot := i;
      Break;
    end;
  if Slot < 0 then
    Exit(Fail(Format('%s(): %d patterns are already playing; stop one with auStopPattern().', [Fn, MAX_PLAYERS])));

  FillChar(C, SizeOf(C), 0);
  C.Kind := ckPlayPattern;
  C.Slot := Slot;
  C.PlayerId := Host.NextPlayer;
  C.Player := Spec;
  if not Host.Send(C) then Exit;
  with Host.Players[Slot] do
  begin
    Id := Host.NextPlayer;
    StartBeat := Spec.StartBeat;
    Length := Pat.Length;
    Repeats := Spec.Repeats;
    StopBeat := Infinity;
  end;
  if HasOnLoop then
  begin
    cb := AddCallback(cbLoop, OnLoop, Spec.StartBeat);
    cb.PlayerId := Host.NextPlayer;
  end;
  Result := CreateNumber(Host.NextPlayer);
  Inc(Host.NextPlayer);
end;

// auStopPattern(player, [beat])
// Stops a pattern at `beat` (default now): it plays no note from then on.
// Notes already sounding finish their length.
function auStopPatternNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auStopPattern';
var
  Id, Beat: Double;
  Slot: Integer;
  C: TAudioCommand;
begin
  Result := CreateNilValue;
  if not NeedHost(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 1, 2, 'player, [beat]') then Exit;
  if isNumber(args[0]) and GetFinite(Fn, 'player', args[0], Id) and (Frac(Id) = 0) and (Id >= 1) and
     (Id < Host.NextPlayer) then
    Slot := Host.FindPlayer(Round(Id))
  else
    Exit(Fail(Fn + '(): the first argument must be a player returned by auPlayPattern().'));
  Beat := -1;
  if Present(argCount, args, 1) then
  begin
    if not GetBeat(Fn, 'beat', args[1], Beat) then Exit;
    if not BeatNotPassed(Fn, 'beat', Beat) then Exit;
  end;
  if Slot < 0 then Exit;   // it ended long ago
  with Host.Players[Slot] do
    if Beat < 0 then StopBeat := Min(StopBeat, Host.NowBeat) else StopBeat := Min(StopBeat, Beat);
  FillChar(C, SizeOf(C), 0);
  C.Kind := ckStopPattern;
  C.Slot := Slot;
  C.PlayerId := Round(Id);
  C.Beat := Beat;
  Host.Send(C);
end;

// auOnBeat(fn, [every], [offset]) -> callback
// Calls fn(beat, time) on every `every` beats (default 1) from the next one,
// shifted by `offset` beats: auOnBeat(f, 4) is every 4/4 bar. `time` is when
// the beat falls, in seconds, so fn can schedule notes on it exactly.
// Callbacks run on the script's thread, from auWait() or auPoll(): live, about
// 0.1 s before their beat; offline, as the render reaches it. A game calls
// auPoll() from onFrame. Live, a beat the script was too busy to reach in time
// is skipped (counted in auStats() missedCallbacks).
function auOnBeatNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auOnBeat';
var
  Every, Offset: Double;
  cb: TAudioCallback;
begin
  Result := CreateNilValue;
  if not NeedHost(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 1, 3, 'fn, [every], [offset]') then Exit;
  if not GetFunction(Fn, 'the first argument', 'beat, time', args[0]) then Exit;
  Every := 1;
  Offset := 0;
  if Present(argCount, args, 1) and not GetRanged(Fn, 'every', args[1], MIN_EVERY_BEATS, 1.0e6, Every) then Exit;
  if Present(argCount, args, 2) and not GetRanged(Fn, 'offset', args[2], -1.0e6, 1.0e6, Offset) then Exit;
  cb := AddCallback(cbBeat, args[0], NextGridBeat(Every, Offset));
  cb.Every := Every;
  Result := CreateNumber(cb.Id);
end;

// auAt(beat, fn) -> callback
// Calls fn(beat, time) once, at `beat` (see auOnBeat for when it runs).
function auAtNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auAt';
var
  B: Double;
begin
  Result := CreateNilValue;
  if not NeedHost(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 2, 2, 'beat, fn') then Exit;
  if not GetBeat(Fn, 'beat', args[0], B) then Exit;
  if not BeatNotPassed(Fn, 'beat', B) then Exit;
  if not GetFunction(Fn, 'the second argument', 'beat, time', args[1]) then Exit;
  Result := CreateNumber(AddCallback(cbAt, args[1], B).Id);
end;

// auCancel(callback) -> bool
// Cancels a callback from auOnBeat() or auAt(); false if it had already run
// (or been cancelled).
function auCancelNative(argCount: Integer; args: pValue): TValue;
var
  Id: Double;
  i: Integer;
begin
  Result := CreateNilValue;
  if not NeedHost('auCancel') then Exit;
  if not ArgCountOk('auCancel', argCount, 1, 1, 'callback') then Exit;
  if not GetFinite('auCancel', 'callback', args[0], Id) then Exit;
  for i := 0 to Host.Callbacks.Count - 1 do
    if (Host.Callbacks[i].Id = Id) and (Host.Callbacks[i].Kind <> cbLoop) then
    begin
      Host.Callbacks.Delete(i);
      Exit(CreateBoolean(True));
    end;
  Result := CreateBoolean(False);
end;

// auPoll() -> number
// Runs the callbacks that are due and returns how many ran. auWait() does
// this itself; a game calls auPoll() from onFrame.
function auPollNative(argCount: Integer; args: pValue): TValue;
const
  Fn = 'auPoll';
var
  Ran: Integer;
  Ok: Boolean;
begin
  Result := CreateNilValue;
  if not NeedHost(Fn) then Exit;
  if not NotInCallback(Fn) then Exit;
  if not ArgCountOk(Fn, argCount, 0, 0, '') then Exit;
  if Host.IsLive then Ok := PollLive(Ran) else Ok := Host.RunCallbacks(Host.Engine.Position, Ran);
  if Ok then Result := CreateNumber(Ran);
end;

// auNote(name) -> number
// The MIDI note number of a note name: "C4" is 60, "A4" 69, "C#4" and "Db4"
// 61, "C-1" 0.
function auNoteNative(argCount: Integer; args: pValue): TValue;
var
  P: Double;
begin
  if not ArgCountOk('auNote', argCount, 1, 1, 'name') then Exit(CreateNilValue);
  if not isString(args[0]) then Exit(Fail('auNote(): name must be a string like "C4".'));
  if not GetPitch('auNote', args[0], P) then Exit(CreateNilValue);
  Result := CreateNumber(P);
end;

// auMidiToHz(note) -> number
// Frequency in Hz of a MIDI note number or name (A4 = 69 = 440 Hz).
function auMidiToHzNative(argCount: Integer; args: pValue): TValue;
var
  P: Double;
begin
  if not ArgCountOk('auMidiToHz', argCount, 1, 1, 'note') then Exit(CreateNilValue);
  if not GetPitch('auMidiToHz', args[0], P) then Exit(CreateNilValue);
  Result := CreateNumber(MidiToHz(P));
end;

// auHzToMidi(hz) -> number
// The MIDI note number (with a fraction) of a frequency in Hz.
function auHzToMidiNative(argCount: Integer; args: pValue): TValue;
var
  Hz: Double;
begin
  if not ArgCountOk('auHzToMidi', argCount, 1, 1, 'hz') then Exit(CreateNilValue);
  if not GetRanged('auHzToMidi', 'hz', args[0], 0.01, 1.0e6, Hz) then Exit(CreateNilValue);
  Result := CreateNumber(HzToMidi(Hz));
end;

// _auTestReopen(): live engines only; reopens the device the way a device
// change does. For testing the recovery path.
function auTestReopenNative(argCount: Integer; args: pValue): TValue;
begin
  Result := CreateNilValue;
  if not NeedHost('_auTestReopen') then Exit;
  if Host.IsLive then Host.Output.ForceReopen;
end;

procedure ShutdownAudio;
begin
  FreeAndNil(Host);
end;

procedure RegisterAudioNatives;
begin
  // Each script run starts without an engine (ShutdownAudio ran at the end of
  // the last one).
  FreeAndNil(Host);
  defineNative('auStart', auStartNative);
  defineNative('auOffline', auOfflineNative);
  defineNative('auWait', auWaitNative);
  defineNative('_auTestReopen', auTestReopenNative);
  defineNative('auInstrument', auInstrumentNative);
  defineNative('auNoteOn', auNoteOnNative);
  defineNative('auNoteOff', auNoteOffNative);
  defineNative('auPlay', auPlayNative);
  defineNative('auStop', auStopNative);
  defineNative('auStopAll', auStopAllNative);
  defineNative('auSet', auSetNative);
  defineNative('auMaster', auMasterNative);
  defineNative('auNow', auNowNative);
  defineNative('auRender', auRenderNative);
  defineNative('auSaveWav', auSaveWavNative);
  defineNative('auAnalyze', auAnalyzeNative);
  defineNative('auOnsets', auOnsetsNative);
  defineNative('auStats', auStatsNative);
  defineNative('auNote', auNoteNative);
  defineNative('auMidiToHz', auMidiToHzNative);
  defineNative('auHzToMidi', auHzToMidiNative);
  defineNative('auTempo', auTempoNative);
  defineNative('auBeat', auBeatNative);
  defineNative('auBeatTime', auBeatTimeNative);
  defineNative('auNextBeat', auNextBeatNative);
  defineNative('auPattern', auPatternNative);
  defineNative('auPatternLength', auPatternLengthNative);
  defineNative('auPlayPattern', auPlayPatternNative);
  defineNative('auStopPattern', auStopPatternNative);
  defineNative('auOnBeat', auOnBeatNative);
  defineNative('auAt', auAtNative);
  defineNative('auCancel', auCancelNative);
  defineNative('auPoll', auPollNative);
  defineNative('auEffect', auEffectNative);
  defineNative('auSetEffect', auSetEffectNative);
  defineNative('auBus', auBusNative);
  defineNative('auSetBus', auSetBusNative);
  defineNative('auSetSend', auSetSendNative);
  defineNative('auMeter', auMeterNative);
  defineNative('auGainReduction', auGainReductionNative);end;

initialization
  RegisterNativeModule(RegisterAudioNatives);
  RegisterNativeShutdown(ShutdownAudio);

finalization
  FreeAndNil(Host);

end.
