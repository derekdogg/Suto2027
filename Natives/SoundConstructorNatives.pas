unit SoundConstructorNatives;

// Sound-sequence array constructors and waveform-name globals for playSequence.
// They only build arrays of numbers, so they work without a sound device.
//
// The waveform ordinals (0=pulse, 1=triangle, 2=saw, 3=noise) must
// stay in sync with playSequenceNative's waveType decode and
// WaveTypeToKind in LoxSound.pas. If those ever change, both places
// need to update together.

interface

procedure RegisterSoundConstructorNatives;

implementation

uses
  System.SysUtils, Suto, NativeRegistry;

// Helper - builds a fixed-size array of numbers in one shot, GC-safely.
// The array is pushed on the stack while we grow its Elements storage
// (which may allocate); every element written is a plain NaN-boxed
// Double so no further heap traffic can trigger GC once we've grown.
function MakeNoteArrayNumbers2(a, b: Double): pObjArray;
begin
  Result := Suto.newArray(VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(Result)));
  EnsureArrayCapacity(Result, VM.MemTracker);
  Result^.Elements[0] := CreateNumber(a);
  Result^.Elements[1] := CreateNumber(b);
  Result^.Count := 2;
  Dec(VM.Stack.StackTop);
end;

function MakeNoteArrayNumbers3(a, b, c: Double): pObjArray;
begin
  Result := Suto.newArray(VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(Result)));
  EnsureArrayCapacity(Result, VM.MemTracker);
  Result^.Elements[0] := CreateNumber(a);
  Result^.Elements[1] := CreateNumber(b);
  Result^.Elements[2] := CreateNumber(c);
  Result^.Count := 3;
  Dec(VM.Stack.StackTop);
end;

// note(freq, durationMs) -> [freq, durationMs, WAVE_PULSE]
// Default-waveform note. WAVE_PULSE is the demos' de-facto default
// for melody lines (bgNote in 1942.lox uses PULSE, jNote/puNote
// hardcode PULSE) so making it the default keeps existing call sites
// intact.
function noteNative(argCount: integer; args: pValue): TValue;
begin
  if (not isNumber(args[0])) or (not isNumber(args[1])) then
  begin
    RuntimeError('note() arguments must be numbers (freq, durationMs).');
    Exit(CreateNilValue);
  end;
  Result := CreateObject(pObj(MakeNoteArrayNumbers3(
    GetNumber(args[0]),
    GetNumber(args[1]),
    0)));   // 0 = WAVE_PULSE
end;

// noteW(freq, durationMs, waveType) -> [freq, durationMs, waveType]
// Explicit-waveform note. waveType is passed through unchanged;
// playSequence itself coerces out-of-range values to 0, so we don't
// re-validate here.
function noteWNative(argCount: integer; args: pValue): TValue;
begin
  if (not isNumber(args[0])) or (not isNumber(args[1])) or (not isNumber(args[2])) then
  begin
    RuntimeError('noteW() arguments must be numbers (freq, durationMs, waveType).');
    Exit(CreateNilValue);
  end;
  Result := CreateObject(pObj(MakeNoteArrayNumbers3(
    GetNumber(args[0]),
    GetNumber(args[1]),
    GetNumber(args[2]))));
end;

// rest(durationMs) -> [0, durationMs]
// playSequence treats freq <= 0 as a rest (regardless of waveType),
// so a 2-element note works identically to [0, ms, anything]. Returns
// 2-element for stylistic parity with the demos' inline `[0, 60]`
// rest entries.
function restNative(argCount: integer; args: pValue): TValue;
begin
  if not isNumber(args[0]) then
  begin
    RuntimeError('rest() argument must be a number (durationMs).');
    Exit(CreateNilValue);
  end;
  Result := CreateObject(pObj(MakeNoteArrayNumbers2(0, GetNumber(args[0]))));
end;

// Local helper - publishes a numeric global constant. Same shape as
// the twin in MathNatives.pas (for `pi`); the two are duplicated
// (not lifted to Suto.pas' interface) because at three total call
// sites we're still under the rule-of-three threshold.
procedure defineGlobalNumberConstant(const name: AnsiString; value: Double);
var
  nameStr: pObjString;
begin
  nameStr := CreateString(name, VM.MemTracker);
  pushStack(VM.Stack, StringToValue(nameStr));
  defineGlobalNative(nameStr, CreateNumber(value));
  Dec(VM.Stack.StackTop);
end;

procedure RegisterSoundConstructorNatives;
begin
  defineNative('note',  noteNative,  2);
  defineNative('noteW', noteWNative, 3);
  defineNative('rest',  restNative,  1);
  // Waveform constants -- matching the ad-hoc `var PULSE = 0;` etc.
  // that every music demo currently redeclares at the top of the file.
  // Values must stay in sync with playSequenceNative's waveType decode
  // (0=pulse, 1=triangle, 2=saw, 3=noise) and WaveTypeToKind in
  // LoxSound.pas.
  defineGlobalNumberConstant('WAVE_PULSE', 0);
  defineGlobalNumberConstant('WAVE_TRI',   1);
  defineGlobalNumberConstant('WAVE_SAW',   2);
  defineGlobalNumberConstant('WAVE_NOISE', 3);
end;

initialization
  RegisterNativeModule(RegisterSoundConstructorNatives);

end.
