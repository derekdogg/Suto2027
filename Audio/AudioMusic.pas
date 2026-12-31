unit AudioMusic;

// Musical time for the audio engine: the tempo map (beats <-> samples) and
// pattern data. Both the script side (AudioNatives.pas) and the engine
// (AudioEngine.pas) keep a TTempoMap; every tempo change goes through the
// command queue to the engine and is applied to both in the same order, with
// the same arithmetic, so the two always agree on where a beat falls.
//
// Beat 0 is sample 0. The default tempo is 120 BPM. A tempo change takes
// effect at a beat and holds until the next change.

interface

const
  MAX_TEMPO_SEGMENTS = 1024;
  DEFAULT_BPM = 120;
  MIN_BPM = 1;
  MAX_BPM = 999;

type
  TTempoSegment = record
    Beat: Double;              // where it starts, in beats
    Sample: Double;            // and in samples (exact, not rounded)
    SamplesPerBeat: Double;
  end;

  // Segments sorted by Beat; Seg[0] always exists. No allocation: the engine
  // keeps one inside its audio thread.
  TTempoMap = record
    SampleRate: Integer;
    Count: Integer;
    Seg: array[0..MAX_TEMPO_SEGMENTS - 1] of TTempoSegment;
    procedure Init(ASampleRate: Integer);
    function BeatToSample(Beat: Double): Double;
    function SampleToBeat(Sample: Double): Double;
    function BpmAt(Beat: Double): Double;
    // Tempo Bpm from Beat on (replacing a change already at that beat).
    // False when the map is full.
    function SetTempo(Beat, Bpm: Double): Boolean;
    // Drops segments that end before Sample (they can no longer matter).
    procedure Forget(Sample: Double);
    // Changes after Beat.
    function CountAfter(Beat: Double): Integer;
  end;

  TPatternNote = record
    Beat: Double;              // from the pattern start, 0 <= Beat < Length
    Length: Double;            // beats
    Pitch: Double;             // MIDI note
    Velocity: Double;          // 0 .. 1
    Instrument: Integer;       // 0: the player's instrument
  end;

  // A pattern, immutable once made. The script side owns it and frees it only
  // after the engine is gone, so the audio thread can read it without locks.
  TPatternData = class
    Notes: TArray<TPatternNote>;   // sorted by Beat
    Length: Double;                // beats; the pattern loops after this
    NeedsInstrument: Boolean;      // some note has Instrument 0
  end;

  TPlayerSpec = record
    Pattern: TPatternData;
    StartBeat: Double;
    Repeats: Integer;          // 0: loop until stopped
    Instrument: Integer;
    Transpose: Double;         // semitones
    Velocity: Double;          // scale
    Swing: Double;             // 0 .. 1: notes on odd SwingUnit steps move late, 1 = triplet feel
    SwingUnit: Double;         // beats
  end;

// The beat a note of a player starts on, with swing applied.
function SwungBeat(const P: TPlayerSpec; NoteBeat: Double): Double;

implementation

uses
  System.Math;

procedure TTempoMap.Init(ASampleRate: Integer);
begin
  SampleRate := ASampleRate;
  Count := 1;
  Seg[0].Beat := 0;
  Seg[0].Sample := 0;
  Seg[0].SamplesPerBeat := ASampleRate * 60 / DEFAULT_BPM;
end;

// The last segment starting at or before Beat (the first one for beats before it).
function FindByBeat(const M: TTempoMap; Beat: Double): Integer;
var
  Lo, Hi, Mid: Integer;
begin
  Lo := 0;
  Hi := M.Count - 1;
  while Lo < Hi do
  begin
    Mid := (Lo + Hi + 1) div 2;
    if M.Seg[Mid].Beat <= Beat then Lo := Mid else Hi := Mid - 1;
  end;
  Result := Lo;
end;

function FindBySample(const M: TTempoMap; Sample: Double): Integer;
var
  Lo, Hi, Mid: Integer;
begin
  Lo := 0;
  Hi := M.Count - 1;
  while Lo < Hi do
  begin
    Mid := (Lo + Hi + 1) div 2;
    if M.Seg[Mid].Sample <= Sample then Lo := Mid else Hi := Mid - 1;
  end;
  Result := Lo;
end;

function TTempoMap.BeatToSample(Beat: Double): Double;
var
  i: Integer;
begin
  i := FindByBeat(Self, Beat);
  Result := Seg[i].Sample + (Beat - Seg[i].Beat) * Seg[i].SamplesPerBeat;
end;

function TTempoMap.SampleToBeat(Sample: Double): Double;
var
  i: Integer;
begin
  i := FindBySample(Self, Sample);
  Result := Seg[i].Beat + (Sample - Seg[i].Sample) / Seg[i].SamplesPerBeat;
end;

function TTempoMap.BpmAt(Beat: Double): Double;
begin
  Result := SampleRate * 60 / Seg[FindByBeat(Self, Beat)].SamplesPerBeat;
end;

function TTempoMap.SetTempo(Beat, Bpm: Double): Boolean;
var
  i, k: Integer;
begin
  Result := True;
  Bpm := Max(MIN_BPM, Min(MAX_BPM, Bpm));
  if Beat < Seg[0].Beat then Beat := Seg[0].Beat;
  i := FindByBeat(Self, Beat);
  if Seg[i].Beat <> Beat then
  begin
    if Count = MAX_TEMPO_SEGMENTS then Exit(False);
    // Insert after i.
    for k := Count downto i + 2 do Seg[k] := Seg[k - 1];
    Inc(Count);
    Inc(i);
    Seg[i].Beat := Beat;
    Seg[i].Sample := Seg[i - 1].Sample + (Beat - Seg[i - 1].Beat) * Seg[i - 1].SamplesPerBeat;
  end;
  Seg[i].SamplesPerBeat := SampleRate * 60 / Bpm;
  // Later segments keep their beats; their samples move.
  for k := i + 1 to Count - 1 do
    Seg[k].Sample := Seg[k - 1].Sample + (Seg[k].Beat - Seg[k - 1].Beat) * Seg[k - 1].SamplesPerBeat;
end;

procedure TTempoMap.Forget(Sample: Double);
var
  i, k: Integer;
begin
  i := FindBySample(Self, Sample);
  if i = 0 then Exit;
  for k := i to Count - 1 do Seg[k - i] := Seg[k];
  Dec(Count, i);
end;

function TTempoMap.CountAfter(Beat: Double): Integer;
begin
  Result := Count - 1 - FindByBeat(Self, Beat);
end;

function SwungBeat(const P: TPlayerSpec; NoteBeat: Double): Double;
var
  Steps: Double;
  Step: Int64;
begin
  Result := NoteBeat;
  if (P.Swing <= 0) or (P.SwingUnit <= 0) then Exit;
  Steps := NoteBeat / P.SwingUnit;
  Step := Round(Steps);
  if (Abs(Steps - Step) < 1e-6) and Odd(Step) then
    Result := NoteBeat + P.Swing * P.SwingUnit / 3;
end;

end.
