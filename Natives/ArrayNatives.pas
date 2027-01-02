unit ArrayNatives;

interface

procedure RegisterArrayNatives;

implementation

uses
  System.Math, System.SysUtils, Suto, NativeRegistry;

// ---- Array native functions ----

function arrayNewNative(argCount: integer; args: pValue): TValue;
var
  arr : pObjArray;
begin
  if argCount <> 0 then
  begin
    RuntimeError('newArray() takes no arguments.');
    Result := CreateNilValue;
    Exit;
  end;
  arr := newArray(VM.MemTracker);
  Result := CreateObject(pObj(arr));
end;

function arrayPushNative(argCount: integer; args: pValue): TValue;
var
  arr : pObjArray;
begin
  if argCount <> 2 then
  begin
    RuntimeError('arrayPush() takes 2 arguments (array, value).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isArray(args[0]) then
  begin
    RuntimeError('First argument to arrayPush() must be an array.');
    Result := CreateNilValue;
    Exit;
  end;
  arr := pObjArray(GetObject(args[0]));
  EnsureArrayCapacity(arr, VM.MemTracker);
  arr^.Elements[arr^.Count] := args[1];
  Inc(arr^.Count);
  Result := args[0]; // return the array for chaining
end;

function arrayPopNative(argCount: integer; args: pValue): TValue;
var
  arr : pObjArray;
begin
  if argCount <> 1 then
  begin
    RuntimeError('arrayPop() takes 1 argument (array).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isArray(args[0]) then
  begin
    RuntimeError('First argument to arrayPop() must be an array.');
    Result := CreateNilValue;
    Exit;
  end;
  arr := pObjArray(GetObject(args[0]));
  if arr^.Count = 0 then
  begin
    RuntimeError('Cannot pop from an empty array.');
    Result := CreateNilValue;
    Exit;
  end;
  Dec(arr^.Count);
  Result := arr^.Elements[arr^.Count];
end;

function arrayGetNative(argCount: integer; args: pValue): TValue;
var
  arr : pObjArray;
  idx : integer;
begin
  if argCount <> 2 then
  begin
    RuntimeError('arrayGet() takes 2 arguments (array, index).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isArray(args[0]) then
  begin
    RuntimeError('First argument to arrayGet() must be an array.');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[1]) then
  begin
    RuntimeError('Index argument to arrayGet() must be a number.');
    Result := CreateNilValue;
    Exit;
  end;
  Result := CreateNilValue;
  arr := pObjArray(GetObject(args[0]));
  if not ArgWhole(args[1], 'arrayGet() index', idx) then Exit;
  if (idx < 0) or (idx >= arr^.Count) then
  begin
    RuntimeError('Array index ' + ValueToStr(args[1]) + ' out of bounds [0, ' + IntToStr(arr^.Count - 1) + '].');
    Result := CreateNilValue;
    Exit;
  end;
  Result := arr^.Elements[idx];
end;

function arraySetNative(argCount: integer; args: pValue): TValue;
var
  arr : pObjArray;
  idx : integer;
begin
  if argCount <> 3 then
  begin
    RuntimeError('arraySet() takes 3 arguments (array, index, value).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isArray(args[0]) then
  begin
    RuntimeError('First argument to arraySet() must be an array.');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[1]) then
  begin
    RuntimeError('Index argument to arraySet() must be a number.');
    Result := CreateNilValue;
    Exit;
  end;
  Result := CreateNilValue;
  arr := pObjArray(GetObject(args[0]));
  if not ArgWhole(args[1], 'arraySet() index', idx) then Exit;
  if (idx < 0) or (idx >= arr^.Count) then
  begin
    RuntimeError('Array index ' + ValueToStr(args[1]) + ' out of bounds [0, ' + IntToStr(arr^.Count - 1) + '].');
    Result := CreateNilValue;
    Exit;
  end;
  arr^.Elements[idx] := args[2];
  Result := args[2];
end;

function arrayLenNative(argCount: integer; args: pValue): TValue;
var
  arr : pObjArray;
begin
  if argCount <> 1 then
  begin
    RuntimeError('arrayLen() takes 1 argument (array).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isArray(args[0]) then
  begin
    RuntimeError('First argument to arrayLen() must be an array.');
    Result := CreateNilValue;
    Exit;
  end;
  arr := pObjArray(GetObject(args[0]));
  Result := CreateNumber(arr^.Count);
end;

function arrayRemoveNative(argCount: integer; args: pValue): TValue;
var
  arr : pObjArray;
  idx, j : integer;
begin
  if argCount <> 2 then
  begin
    RuntimeError('arrayRemove() takes 2 arguments (array, index).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isArray(args[0]) then
  begin
    RuntimeError('First argument to arrayRemove() must be an array.');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[1]) then
  begin
    RuntimeError('Index argument to arrayRemove() must be a number.');
    Result := CreateNilValue;
    Exit;
  end;
  Result := CreateNilValue;
  arr := pObjArray(GetObject(args[0]));
  if not ArgWhole(args[1], 'arrayRemove() index', idx) then Exit;
  if (idx < 0) or (idx >= arr^.Count) then
  begin
    RuntimeError('Array index ' + ValueToStr(args[1]) + ' out of bounds [0, ' + IntToStr(arr^.Count - 1) + '].');
    Result := CreateNilValue;
    Exit;
  end;
  Result := arr^.Elements[idx];
  // Shift elements left
  for j := idx to arr^.Count - 2 do
    arr^.Elements[j] := arr^.Elements[j + 1];
  Dec(arr^.Count);
end;

// arrayFill(array, value) -> array
// Sets every element to `value` in one native call instead of a Lox
// `while` loop doing one VM-dispatched OP_SET_INDEX per element. Common
// pool-reset pattern in game demos, e.g. 1942.lox's resetGame()/
// startBossFight()/defeatBoss() each reset a whole `xActive` array to
// false via a hand-written while loop. Returns the array for chaining
// (matches arrayPush's convention).
function arrayFillNative(argCount: integer; args: pValue): TValue;
var
  arr : pObjArray;
  i : integer;
begin
  if argCount <> 2 then
  begin
    RuntimeError('arrayFill() takes 2 arguments (array, value).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isArray(args[0]) then
  begin
    RuntimeError('First argument to arrayFill() must be an array.');
    Result := CreateNilValue;
    Exit;
  end;
  arr := pObjArray(GetObject(args[0]));
  for i := 0 to arr^.Count - 1 do
    arr^.Elements[i] := args[1];
  Result := args[0];
end;

// arrayFindFalse(array) -> number
// Linear scan for the index of the first falsey (false/nil) element, or
// -1 if every element is truthy. One native call instead of a Lox
// `while` loop doing one VM-dispatched read + falsey-check per element.
// Matches the "find first free pool slot" search every spawn* helper in
// game demos repeats (spawnBullet/spawnEnemy/spawnExplosion/
// maybeSpawnPowerUp in 1942.lox all scan an xActive/xAlive array this
// way) - callers still do the actual slot write in Lox, this only
// replaces the search.
function arrayFindFalseNative(argCount: integer; args: pValue): TValue;
var
  arr : pObjArray;
  i : integer;
begin
  if argCount <> 1 then
  begin
    RuntimeError('arrayFindFalse() takes 1 argument (array).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isArray(args[0]) then
  begin
    RuntimeError('First argument to arrayFindFalse() must be an array.');
    Result := CreateNilValue;
    Exit;
  end;
  arr := pObjArray(GetObject(args[0]));
  for i := 0 to arr^.Count - 1 do
    if IsFalsey(arr^.Elements[i]) then
    begin
      Result := CreateNumber(i);
      Exit;
    end;
  Result := CreateNumber(-1);
end;

// newArrayOfSize(count, value) -> array
// Creates a fresh array of length `count` with every slot initialised
// to `value`. Same shape as newArray() + arrayPush x N but one native
// call. Standard pool-init pattern in every retro demo:
//
//   var bulletActive = newArrayOfSize(maxBullets, false);
//
// Instead of a 4-line while loop pushing false onto a newArray()
// per iteration.
//
// Implementation: we know `count` up front, so we bypass
// EnsureArrayCapacity's doubling machinery (which is designed for
// unknown push counts and can overshoot by up to 2x) and Allocate
// exactly the memory we need in one call. GC-safe: `args[1]` sits on
// the arg stack (already a GC root); the fresh array is pushed onto
// the VM stack before Allocate() so a GC triggered by the allocation
// can't collect it.
function arrayNewOfSizeNative(argCount: integer; args: pValue): TValue;
var
  arr : pObjArray;
  count, i : integer;
  fillValue : TValue;
begin
  if argCount <> 2 then
  begin
    RuntimeError('newArrayOfSize() takes 2 arguments (count, value).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[0]) then
  begin
    RuntimeError('newArrayOfSize() count must be a number.');
    Result := CreateNilValue;
    Exit;
  end;
  Result := CreateNilValue;
  if not ArgWhole(args[0], 'newArrayOfSize() count', count) then Exit;
  if count < 0 then
  begin
    RuntimeError('newArrayOfSize() count must be non-negative.');
    Result := CreateNilValue;
    Exit;
  end;
  if count > (MaxInt div SizeOf(TValue)) then
  begin
    RuntimeError('newArrayOfSize() count is too large.');
    Result := CreateNilValue;
    Exit;
  end;
  // Snapshot args[1] BEFORE pushStack: `args` points into the VM stack,
  // and pushStack at capacity ReallocMem's the stack buffer (see
  // pushStackGrow) — it rebases StackTop/frames/upvalues but cannot see
  // this native's local `args` pointer, which would then read freed
  // memory in the fill loop below.
  fillValue := args[1];
  arr := newArray(VM.MemTracker);
  if count > 0 then
  begin
    pushStack(VM.Stack, CreateObject(pObj(arr)));   // GC-protect across Allocate
    Allocate(Pointer(arr^.Elements), 0, count * SizeOf(TValue), VM.MemTracker);
    arr^.Capacity := count;
    // Straight store loop -- one 8-byte write per slot (TValue is
    // UInt64, NaN-boxed). Considered the classic Move-doubling
    // optimisation (seed slot 0, then Move [0..0]->[1..1], Move
    // [0..1]->[2..3], Move [0..3]->[4..7], ... -- log2(count) SIMD
    // Move calls instead of `count` scalar stores). Rejected for now:
    // Move-doubling only wins beyond ~count=200-1000, and every pool
    // in every retro demo is 3-30 slots. At those sizes the loop is
    // faster (fewer branches, better CPU pipeline behaviour) and much
    // easier to read. Revisit if profiling ever shows large-count
    // newArrayOfSize calls in a hot path.
    for i := 0 to count - 1 do
      arr^.Elements[i] := fillValue;
    arr^.Count := count;    Dec(VM.Stack.StackTop);
  end;
  Result := CreateObject(pObj(arr));
end;

// arrayFindTrue(array) -> number
// Mirror of arrayFindFalse -- linear scan for the index of the first
// TRUTHY element (i.e. anything that isn't false or nil, matching Lox's
// if/while truthiness convention), or -1 if every slot is falsey. Used
// by pool consumers that need "find the first alive slot" as the twin
// of "find the first free slot" -- e.g. Galaga's startDive() picking a
// candidate from eAlive.
function arrayFindTrueNative(argCount: integer; args: pValue): TValue;
var
  arr : pObjArray;
  i : integer;
begin
  if argCount <> 1 then
  begin
    RuntimeError('arrayFindTrue() takes 1 argument (array).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isArray(args[0]) then
  begin
    RuntimeError('First argument to arrayFindTrue() must be an array.');
    Result := CreateNilValue;
    Exit;
  end;
  arr := pObjArray(GetObject(args[0]));
  for i := 0 to arr^.Count - 1 do
    if not IsFalsey(arr^.Elements[i]) then
    begin
      Result := CreateNumber(i);
      Exit;
    end;
  Result := CreateNumber(-1);
end;

// arrayForEach(array, callback) -> array
// Invokes callback(element) for each element in index order. On a
// callback error the Lox error state is already set by InvokeCallback,
// so we just exit with nil to propagate. Returns the source array for
// chaining (matches arrayFill/arrayPush).
function ArrayForEachNative(argCount: integer; args: pValue) : TValue;
var
  arr      : pObjArray;
  closure  : TValue;
  ret      : TValue;
  callArgs : array[0..0] of TValue;
  callRes  : TInterpretResult;
  i        : integer;
begin
  if argCount <> 2 then
  begin
    RuntimeError('arrayForEach() takes 2 arguments (array, callback).');
    Exit(CreateNilValue);
  end;
  if not isArray(args[0]) then
  begin
    RuntimeError('arrayForEach() first argument must be an array.');
    Exit(CreateNilValue);
  end;
  if not isClosure(args[1]) then
  begin
    RuntimeError('arrayForEach() second argument must be a callback function.');
    Exit(CreateNilValue);
  end;

  // Snapshot before the loop: a pushStack inside InvokeCallback can
  // ReallocMem the VM stack buffer and leave `args` stale, but the
  // values it held remain GC roots at their relocated slots (same
  // rationale as arrayNewOfSizeNative above).
  arr     := pObjArray(GetObject(args[0]));
  closure := args[1];

  for i := 0 to arr^.Count - 1 do
  begin
    callArgs[0] := arr^.Elements[i];
    callRes := InvokeCallback(closure, callArgs, ret);
    if callRes.code <> INTERPRET_OK then
      Exit(CreateNilValue);
  end;

  Result := CreateObject(pObj(arr));
end;


// arrayCountTrue(array) -> number
// Returns how many elements are truthy (i.e. not false and not nil,
// matching Lox's if/while convention -- so 0, "", and empty containers
// all count as truthy). Replaces the hand-rolled "aliveCount" decrement
// bookkeeping in Space Invaders (and every future game that tracks
// enemy remaining counts), which is bug-prone if two code paths both
// decrement on the same kill.
function arrayCountTrueNative(argCount: integer; args: pValue): TValue;
var
  arr : pObjArray;
  i, count : integer;
begin
  if argCount <> 1 then
  begin
    RuntimeError('arrayCountTrue() takes 1 argument (array).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isArray(args[0]) then
  begin
    RuntimeError('First argument to arrayCountTrue() must be an array.');
    Result := CreateNilValue;
    Exit;
  end;
  arr := pObjArray(GetObject(args[0]));
  count := 0;
  for i := 0 to arr^.Count - 1 do
    if not IsFalsey(arr^.Elements[i]) then
      Inc(count);
  Result := CreateNumber(count);
end;

// ---- Searching, reordering and editing ----

// Shared first-argument check for the natives below. name is the function
// name, used in the message.
function ArgArray(argCount, expected: integer; args: pValue; const name: string;
  out arr: pObjArray): boolean;
begin
  Result := False;
  if argCount <> expected then
  begin
    RuntimeError(name + '() takes ' + IntToStr(expected) + ' arguments.');
    Exit;
  end;
  if not isArray(args[0]) then
  begin
    RuntimeError('First argument to ' + name + '() must be an array.');
    Exit;
  end;
  arr := pObjArray(GetObject(args[0]));
  Result := True;
end;

function IndexOfValue(arr: pObjArray; const value: TValue): integer;
var
  i : integer;
begin
  for i := 0 to arr^.Count - 1 do
    if ValuesEqual(arr^.Elements[i], value) then
      Exit(i);
  Result := -1;
end;

// arrayContains(a, x) / a.Contains(x): true if some element equals x (==).
function arrayContainsNative(argCount: integer; args: pValue): TValue;
var
  arr : pObjArray;
begin
  Result := CreateNilValue;
  if not ArgArray(argCount, 2, args, 'arrayContains', arr) then Exit;
  Result := CreateBoolean(IndexOfValue(arr, args[1]) >= 0);
end;

// arrayIndexOf(a, x) / a.IndexOf(x): the first index whose element equals
// x, or -1.
function arrayIndexOfNative(argCount: integer; args: pValue): TValue;
var
  arr : pObjArray;
begin
  Result := CreateNilValue;
  if not ArgArray(argCount, 2, args, 'arrayIndexOf', arr) then Exit;
  Result := CreateNumber(IndexOfValue(arr, args[1]));
end;

// arrayInsert(a, i, x) / a.Insert(i, x): puts x at index i (0..length),
// moving later elements up. Returns the array.
function arrayInsertNative(argCount: integer; args: pValue): TValue;
var
  arr : pObjArray;
  idx, i : integer;
begin
  Result := CreateNilValue;
  if not ArgArray(argCount, 3, args, 'arrayInsert', arr) then Exit;
  if not isNumber(args[1]) then
  begin
    RuntimeError('Index argument to arrayInsert() must be a number.');
    Exit;
  end;
  if not ArgWhole(args[1], 'arrayInsert() index', idx) then Exit;
  if (idx < 0) or (idx > arr^.Count) then
  begin
    RuntimeError('Insert index ' + ValueToStr(args[1]) + ' out of bounds [0, ' + IntToStr(arr^.Count) + '].');
    Exit;
  end;
  EnsureArrayCapacity(arr, VM.MemTracker);
  for i := arr^.Count downto idx + 1 do
    arr^.Elements[i] := arr^.Elements[i - 1];
  arr^.Elements[idx] := args[2];
  Inc(arr^.Count);
  Result := args[0];
end;

// arrayClear(a) / a.Clear(): removes every element. Returns the array.
function arrayClearNative(argCount: integer; args: pValue): TValue;
var
  arr : pObjArray;
begin
  Result := CreateNilValue;
  if not ArgArray(argCount, 1, args, 'arrayClear', arr) then Exit;
  arr^.Count := 0;
  Result := args[0];
end;

// arrayReverse(a) / a.Reverse(): reverses the array in place and returns it.
function arrayReverseNative(argCount: integer; args: pValue): TValue;
var
  arr : pObjArray;
  i, j : integer;
  t : TValue;
begin
  Result := CreateNilValue;
  if not ArgArray(argCount, 1, args, 'arrayReverse', arr) then Exit;
  i := 0;
  j := arr^.Count - 1;
  while i < j do
  begin
    t := arr^.Elements[i];
    arr^.Elements[i] := arr^.Elements[j];
    arr^.Elements[j] := t;
    Inc(i);
    Dec(j);
  end;
  Result := args[0];
end;

// Byte-wise string order (shorter first on a common prefix), as strCompare.
function CompareStrings(a, b: TValue): integer;
var
  sa, sb : pObjString;
  n, i : integer;
begin
  sa := pObjString(GetObject(a));
  sb := pObjString(GetObject(b));
  n := sa^.length;
  if sb^.length < n then n := sb^.length;
  for i := 0 to n - 1 do
    if Byte(sa^.chars[i]) <> Byte(sb^.chars[i]) then
      Exit(Integer(Byte(sa^.chars[i])) - Integer(Byte(sb^.chars[i])));
  Result := sa^.length - sb^.length;
end;

function CompareNumbers(a, b: TValue): integer;
var
  x, y : Double;
begin
  x := GetNumber(a);
  y := GetNumber(b);
  if x < y then Result := -1
  else if x > y then Result := 1
  else if x = y then Result := 0
  else Result := Ord(IsNan(x)) - Ord(IsNan(y));   // nan sorts last
end;

// arraySort(a) / a.Sort(): sorts in place, ascending, and returns the array.
// The elements must be all numbers (nan goes last) or all strings. A stable merge sort, so
// it never calls back into the VM and never allocates VM objects.
function arraySortNative(argCount: integer; args: pValue): TValue;
type
  TCompare = function(a, b: TValue): integer;
var
  arr : pObjArray;
  i, n, width, lo, mid, hi, l, r, k : integer;
  cmp : TCompare;
  src, dst, tmp : array of TValue;
  allNumbers, allStrings : boolean;
begin
  Result := CreateNilValue;
  if not ArgArray(argCount, 1, args, 'arraySort', arr) then Exit;
  n := arr^.Count;
  allNumbers := True;
  allStrings := True;
  for i := 0 to n - 1 do
  begin
    if not isNumber(arr^.Elements[i]) then allNumbers := False;
    if not isString(arr^.Elements[i]) then allStrings := False;
  end;
  if not (allNumbers or allStrings) then
  begin
    RuntimeError('Sort() needs an array of all numbers or all strings.');
    Exit;
  end;
  Result := args[0];
  if n < 2 then Exit;
  if allNumbers then cmp := CompareNumbers else cmp := CompareStrings;

  SetLength(src, n);
  SetLength(dst, n);
  for i := 0 to n - 1 do src[i] := arr^.Elements[i];
  width := 1;
  while width < n do
  begin
    lo := 0;
    while lo < n do
    begin
      mid := lo + width; if mid > n then mid := n;
      hi := lo + 2 * width; if hi > n then hi := n;
      l := lo; r := mid; k := lo;
      while (l < mid) and (r < hi) do
      begin
        if cmp(src[r], src[l]) < 0 then
        begin dst[k] := src[r]; Inc(r); end
        else
        begin dst[k] := src[l]; Inc(l); end;
        Inc(k);
      end;
      while l < mid do begin dst[k] := src[l]; Inc(l); Inc(k); end;
      while r < hi do begin dst[k] := src[r]; Inc(r); Inc(k); end;
      lo := hi;
    end;
    tmp := src; src := dst; dst := tmp;
    width := width * 2;
  end;
  for i := 0 to n - 1 do arr^.Elements[i] := src[i];
end;

procedure RegisterArrayNatives;
begin
  defineNative('newArray', arrayNewNative, 0);
  defineNative('arrayPush', arrayPushNative, 2);
  defineNative('arrayPop', arrayPopNative, 1);
  defineNative('arrayGet', arrayGetNative, 2);
  defineNative('arraySet', arraySetNative, 3);
  defineNative('arrayLen', arrayLenNative, 1);
  defineNative('arrayRemove', arrayRemoveNative, 2);
  defineNative('arrayFill', arrayFillNative, 2);
  defineNative('arrayFindFalse', arrayFindFalseNative, 1);
  // Retro-game Phase 5 pool ergonomics.
  defineNative('newArrayOfSize', arrayNewOfSizeNative, 2);
  defineNative('arrayFindTrue',  arrayFindTrueNative,  1);
  defineNative('arrayCountTrue', arrayCountTrueNative, 1);
  //defineNative('arrayForEach',   ArrayForEachNative,   2); left as an exercise in what not to do. So many issues here, from perf side, to client side (i.e. a rogue programmer deleting items, adding items, etc). Does not add much value tbh.

  // The same operations as methods: a.Push(x) is arrayPush(a, x).
  // (a.Join(sep) is registered with arrayJoin in StringNatives.)
  defineMethod(okArray, 'Push',      arrayPushNative,      1);
  defineMethod(okArray, 'Pop',       arrayPopNative,       0);
  defineMethod(okArray, 'Get',       arrayGetNative,       1);
  defineMethod(okArray, 'Set',       arraySetNative,       2);
  defineMethod(okArray, 'Length',    arrayLenNative,       0);
  defineMethod(okArray, 'Remove',    arrayRemoveNative,    1);
  defineMethod(okArray, 'Fill',      arrayFillNative,      1);
  defineMethod(okArray, 'FindTrue',  arrayFindTrueNative,  0);
  defineMethod(okArray, 'FindFalse', arrayFindFalseNative, 0);
  defineMethod(okArray, 'CountTrue', arrayCountTrueNative, 0);

  defineNative('arrayContains', arrayContainsNative, 2);
  defineNative('arrayIndexOf',  arrayIndexOfNative,  2);
  defineNative('arrayInsert',   arrayInsertNative,   3);
  defineNative('arrayClear',    arrayClearNative,    1);
  defineNative('arrayReverse',  arrayReverseNative,  1);
  defineNative('arraySort',     arraySortNative,     1);
  defineMethod(okArray, 'Contains', arrayContainsNative, 1);
  defineMethod(okArray, 'IndexOf',  arrayIndexOfNative,  1);
  defineMethod(okArray, 'Insert',   arrayInsertNative,   2);
  defineMethod(okArray, 'Clear',    arrayClearNative,    0);
  defineMethod(okArray, 'Reverse',  arrayReverseNative,  0);
  defineMethod(okArray, 'Sort',     arraySortNative,     0);
end;

initialization
  RegisterNativeModule(RegisterArrayNatives);

end.
