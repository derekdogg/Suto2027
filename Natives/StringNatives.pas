unit StringNatives;

interface

procedure RegisterStringNatives;

implementation

uses
  System.SysUtils, System.AnsiStrings, Suto, NativeRegistry;

// ---- String natives ----
//
// Suto strings are UTF-8 bytes. Indexes and lengths here count bytes, as
// they always have; only upper()/lower() and chr() look at characters.
//
// These read the string's bytes in place (StrChars / StrLen) instead of
// copying the whole string into an AnsiString first: a parser calling
// charAt() once per byte was O(n) per call, O(n^2) over a document.

function StrObj(const v: TValue): pObjString; inline;
begin
  Result := pObjString(GetObject(v));
end;

function StrChars(const v: TValue): PAnsiChar; inline;
begin
  Result := PAnsiChar(@pObjString(GetObject(v))^.chars[0]);
end;

function StrLen(const v: TValue): Integer; inline;
begin
  Result := pObjString(GetObject(v))^.length;
end;

// A new Suto string from `len` bytes at `p` (no AnsiString in between).
function StringFromBytes(p: PAnsiChar; len: Integer): TValue;
var
  s: AnsiString;
begin
  SetString(s, p, len);
  Result := CreateStringValue(s);
end;

function strlenNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNilValue;
  if not isString(args[0]) then
  begin
    RuntimeError('strlen() argument must be a string.');
    Exit;
  end;
  Result := CreateNumber(StrLen(args[0]));
end;

function substrNative(argCount: integer; args: pValue): TValue;
var
  start, len, sLen: integer;
begin
  Result := CreateNilValue;
  if not isString(args[0]) then
  begin
    RuntimeError('substr() first argument must be a string.');
    Exit;
  end;
  if not isNumber(args[1]) or not isNumber(args[2]) then
  begin
    RuntimeError('substr() start and length must be numbers.');
    Exit;
  end;
  sLen := StrLen(args[0]);
  if not ArgWhole(args[1], 'substr() start', start) then Exit;
  if not ArgWhole(args[2], 'substr() length', len) then Exit;
  if (start < 0) or (start >= sLen) then
  begin
    RuntimeError('substr() start index out of bounds.');
    Exit;
  end;
  if len < 0 then
  begin
    RuntimeError('substr() length must not be negative.');
    Exit;
  end;
  // Clamp length to remaining bytes
  if len > sLen - start then
    len := sLen - start;
  Result := StringFromBytes(StrChars(args[0]) + start, len);
end;

// indexOf(haystack, needle [, from]) -> byte index of the first match at or
// after `from` (default 0), or -1. An empty needle matches at `from`.
function indexOfNative(argCount: integer; args: pValue): TValue;
var
  hay, ndl: PAnsiChar;
  hayLen, ndlLen, from, i, last: integer;
  first: AnsiChar;
begin
  Result := CreateNilValue;
  if (argCount < 2) or (argCount > 3) then
  begin
    RuntimeError('indexOf() takes 2 or 3 arguments (string, needle [, from]).');
    Exit;
  end;
  if not isString(args[0]) or not isString(args[1]) then
  begin
    RuntimeError('indexOf() arguments must be strings.');
    Exit;
  end;
  from := 0;
  if argCount = 3 then
  begin
    if not isNumber(args[2]) then
    begin
      RuntimeError('indexOf() start index must be a number.');
      Exit;
    end;
    if not ArgWhole(args[2], 'indexOf() start index', from) then Exit;
    if from < 0 then
      from := 0;
  end;
  hay := StrChars(args[0]);
  hayLen := StrLen(args[0]);
  ndl := StrChars(args[1]);
  ndlLen := StrLen(args[1]);
  if from > hayLen then
    Exit(CreateNumber(-1));
  if ndlLen = 0 then
    Exit(CreateNumber(from));
  first := ndl[0];
  last := hayLen - ndlLen;
  i := from;
  while i <= last do
  begin
    if (hay[i] = first) and
       ((ndlLen = 1) or CompareMem(hay + i + 1, ndl + 1, ndlLen - 1)) then
      Exit(CreateNumber(i));
    Inc(i);
  end;
  Result := CreateNumber(-1);
end;

function charAtNative(argCount: integer; args: pValue): TValue;
var
  idx: integer;
begin
  Result := CreateNilValue;
  if not isString(args[0]) then
  begin
    RuntimeError('charAt() first argument must be a string.');
    Exit;
  end;
  if not isNumber(args[1]) then
  begin
    RuntimeError('charAt() second argument must be a number.');
    Exit;
  end;
  if not ArgWhole(args[1], 'charAt() index', idx) then Exit;
  if (idx < 0) or (idx >= StrLen(args[0])) then
  begin
    RuntimeError('charAt() index out of bounds.');
    Exit;
  end;
  Result := StringFromBytes(StrChars(args[0]) + idx, 1);
end;

// charCode(s, i) -> the byte at index i as a number 0-255. No string is
// allocated, so it is the cheap way to scan text byte by byte.
function charCodeNative(argCount: integer; args: pValue): TValue;
var
  idx: integer;
begin
  Result := CreateNilValue;
  if not isString(args[0]) then
  begin
    RuntimeError('charCode() first argument must be a string.');
    Exit;
  end;
  if not isNumber(args[1]) then
  begin
    RuntimeError('charCode() second argument must be a number.');
    Exit;
  end;
  if not ArgWhole(args[1], 'charCode() index', idx) then Exit;
  if (idx < 0) or (idx >= StrLen(args[0])) then
  begin
    RuntimeError('charCode() index out of bounds.');
    Exit;
  end;
  Result := CreateNumber(Ord(StrChars(args[0])[idx]));
end;

// strCompare(a, b) -> -1, 0 or 1, comparing bytes. For UTF-8 this is the
// same order as comparing code points.
function strCompareNative(argCount: integer; args: pValue): TValue;
var
  a, b: PAnsiChar;
  aLen, bLen, n, i: integer;
begin
  Result := CreateNilValue;
  if not isString(args[0]) or not isString(args[1]) then
  begin
    RuntimeError('strCompare() arguments must be strings.');
    Exit;
  end;
  a := StrChars(args[0]);
  b := StrChars(args[1]);
  aLen := StrLen(args[0]);
  bLen := StrLen(args[1]);
  n := aLen;
  if bLen < n then
    n := bLen;
  for i := 0 to n - 1 do
    if a[i] <> b[i] then
    begin
      if Byte(a[i]) < Byte(b[i]) then
        Exit(CreateNumber(-1))
      else
        Exit(CreateNumber(1));
    end;
  if aLen < bLen then
    Result := CreateNumber(-1)
  else if aLen > bLen then
    Result := CreateNumber(1)
  else
    Result := CreateNumber(0);
end;

// arrayJoin(array, separator) -> one string. Strings are copied as they
// are; any other element is written the way str() writes it. Builds the
// result in one allocation, so it is the way to assemble long text (string
// + string in a loop copies everything built so far each time).
function arrayJoinNative(argCount: integer; args: pValue): TValue;
var
  arr: pObjArray;
  sep: PAnsiChar;
  sepLen, i, n, pos: integer;
  total: Int64;
  texts: TArray<AnsiString>;
  buf: AnsiString;
  v: TValue;
begin
  Result := CreateNilValue;
  if not isArray(args[0]) then
  begin
    RuntimeError('arrayJoin() first argument must be an array.');
    Exit;
  end;
  if not isString(args[1]) then
  begin
    RuntimeError('arrayJoin() separator must be a string.');
    Exit;
  end;
  arr := pObjArray(GetObject(args[0]));
  sep := StrChars(args[1]);
  sepLen := StrLen(args[1]);
  n := arr^.Count;
  if n = 0 then
    Exit(CreateStringValue(''));
  // Pass 1: sizes. Non-strings are converted once and kept.
  SetLength(texts, n);
  total := Int64(sepLen) * (n - 1);
  for i := 0 to n - 1 do
  begin
    v := arr^.Elements[i];
    if isString(v) then
      Inc(total, StrLen(v))
    else
    begin
      texts[i] := WideToUtf8(ValueToStr(v));
      Inc(total, Length(texts[i]));
    end;
  end;
  if total > MaxInt div 2 then
  begin
    RuntimeError('Join() result is too long.');
    Exit;
  end;
  // Pass 2: copy. No allocation on the Suto heap happens until the end, so
  // the element pointers stay valid.
  SetLength(buf, total);
  pos := 1;
  for i := 0 to n - 1 do
  begin
    if (i > 0) and (sepLen > 0) then
    begin
      Move(sep^, buf[pos], sepLen);
      Inc(pos, sepLen);
    end;
    v := arr^.Elements[i];
    if isString(v) then
    begin
      if StrLen(v) > 0 then
      begin
        Move(StrChars(v)^, buf[pos], StrLen(v));
        Inc(pos, StrLen(v));
      end;
    end
    else if Length(texts[i]) > 0 then
    begin
      Move(texts[i][1], buf[pos], Length(texts[i]));
      Inc(pos, Length(texts[i]));
    end;
  end;
  Result := CreateStringValue(buf);
end;

function upperNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNilValue;
  if not isString(args[0]) then
  begin
    RuntimeError('upper() argument must be a string.');
    Exit;
  end;
  Result := CreateStringValueW(AnsiUpperCase(AsWideString(args[0])));
end;

function lowerNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNilValue;
  if not isString(args[0]) then
  begin
    RuntimeError('lower() argument must be a string.');
    Exit;
  end;
  Result := CreateStringValueW(AnsiLowerCase(AsWideString(args[0])));
end;

// trim(s): drops leading and trailing bytes <= ' ' (spaces, tabs, line
// breaks, other control characters). UTF-8 multi-byte characters are all
// >= $80, so they are never cut.
function trimNative(argCount: integer; args: pValue): TValue;
var
  p: PAnsiChar;
  first, last: integer;
begin
  Result := CreateNilValue;
  if not isString(args[0]) then
  begin
    RuntimeError('trim() argument must be a string.');
    Exit;
  end;
  p := StrChars(args[0]);
  first := 0;
  last := StrLen(args[0]) - 1;
  while (first <= last) and (p[first] <= ' ') do
    Inc(first);
  while (last >= first) and (p[last] <= ' ') do
    Dec(last);
  if (first = 0) and (last = StrLen(args[0]) - 1) then
    Exit(args[0]);
  Result := StringFromBytes(p + first, last - first + 1);
end;

function splitNative(argCount: integer; args: pValue): TValue;
var
  s, delim, part : AnsiString;
  arr : pObjArray;
  objStr : pObjString;
  pos, start, delimLen, sLen : integer;

  procedure ArrayAppendStr(str : pObjString);
  var
    val : TValue;
  begin
    // Push string onto stack to protect from GC during potential array growth
    val := CreateObject(pObj(str));
    pushStack(VM.Stack, val);
    EnsureArrayCapacity(arr, VM.MemTracker);
    arr^.Elements[arr^.Count] := val;
    Inc(arr^.Count);
    Dec(VM.Stack.StackTop);
  end;

begin
  if not isString(args[0]) or not isString(args[1]) then
  begin
    RuntimeError('split() arguments must be strings.');
    Result := CreateNilValue;
    Exit;
  end;
  s := AsAnsiString(args[0]);
  delim := AsAnsiString(args[1]);
  sLen := Length(s);
  delimLen := Length(delim);
  arr := newArray(VM.MemTracker);
  // Push array onto stack to protect from GC during string allocations
  pushStack(VM.Stack, CreateObject(pObj(arr)));

  if delimLen = 0 then
  begin
    // Split into individual bytes
    for start := 1 to sLen do
    begin
      objStr := CreateString(AnsiString(s[start]), VM.MemTracker);
      ArrayAppendStr(objStr);
    end;
    Dec(VM.Stack.StackTop); // remove GC protection
    Result := CreateObject(pObj(arr));
    Exit;
  end;

  // Empty string with non-empty delimiter returns array with one empty string
  if sLen = 0 then
  begin
    objStr := CreateString('', VM.MemTracker);
    ArrayAppendStr(objStr);
    Dec(VM.Stack.StackTop);
    Result := CreateObject(pObj(arr));
    Exit;
  end;

  start := 1;
  while start <= sLen do
  begin
    // Byte search: AnsiStrings.PosEx keeps both sides as bytes (the old
    // String() casts pushed them through the ANSI code page).
    pos := System.AnsiStrings.PosEx(delim, s, start);
    if pos = 0 then
    begin
      part := Copy(s, start, sLen - start + 1);
      objStr := CreateString(part, VM.MemTracker);
      ArrayAppendStr(objStr);
      Break;
    end
    else
    begin
      part := Copy(s, start, pos - start);
      objStr := CreateString(part, VM.MemTracker);
      ArrayAppendStr(objStr);
      start := pos + delimLen;
    end;
  end;

  // Handle trailing delimiter (e.g. "a," -> ["a", ""])
  if start > sLen then
  begin
    objStr := CreateString('', VM.MemTracker);
    ArrayAppendStr(objStr);
  end;

  Dec(VM.Stack.StackTop); // remove GC protection
  Result := CreateObject(pObj(arr));
end;

// chr(n) -> the character with code point n, as UTF-8 (1 to 4 bytes).
// 0-127 give the single ASCII byte, as before.
function chrNative(argCount: integer; args: pValue): TValue;
var
  code: Integer;
  b: array[0..3] of AnsiChar;
  n: Integer;
begin
  Result := CreateNilValue;
  if not isNumber(args[0]) then
  begin
    RuntimeError('chr() argument must be a number.');
    Exit;
  end;
  if not ArgWhole(args[0], 'chr() code point', code) then Exit;
  if (code < 0) or (code > $10FFFF) or ((code >= $D800) and (code <= $DFFF)) then
  begin
    RuntimeError('chr() argument must be a code point 0-1114111, not a surrogate (55296-57343).');
    Exit;
  end;
  if code < $80 then
  begin
    b[0] := AnsiChar(code);
    n := 1;
  end
  else if code < $800 then
  begin
    b[0] := AnsiChar($C0 or (code shr 6));
    b[1] := AnsiChar($80 or (code and $3F));
    n := 2;
  end
  else if code < $10000 then
  begin
    b[0] := AnsiChar($E0 or (code shr 12));
    b[1] := AnsiChar($80 or ((code shr 6) and $3F));
    b[2] := AnsiChar($80 or (code and $3F));
    n := 3;
  end
  else
  begin
    b[0] := AnsiChar($F0 or (code shr 18));
    b[1] := AnsiChar($80 or ((code shr 12) and $3F));
    b[2] := AnsiChar($80 or ((code shr 6) and $3F));
    b[3] := AnsiChar($80 or (code and $3F));
    n := 4;
  end;
  Result := StringFromBytes(@b[0], n);
end;

function includeTrailingBackslashNative(argCount: integer; args: pValue): TValue;
var
  len: integer;
begin
  if not isString(args[0]) then
  begin
    RuntimeError('includeTrailingBackslash() argument must be a string.');
    Result := CreateNilValue;
    Exit;
  end;
  len := StrLen(args[0]);
  if (len > 0) and (StrChars(args[0])[len - 1] = '\') then
    Exit(args[0]);
  Result := CreateStringValue(AsAnsiString(args[0]) + '\');
end;

// ---- Contains / StartsWith / EndsWith / Replace / Repeat ----

// Checks that args[0..count-1] are all strings; name is used in the message.
function ArgStrings(args: pValue; count: integer; const name: string): boolean;
var
  i : integer;
begin
  for i := 0 to count - 1 do
    if not isString(args[i]) then
    begin
      RuntimeError(name + '() arguments must be strings.');
      Exit(False);
    end;
  Result := True;
end;

// True if needle occurs in s at byte offset at.
function BytesAt(s: pObjString; at: integer; needle: pObjString): boolean; inline;
begin
  Result := (at >= 0) and (at + needle^.length <= s^.length) and
    ((needle^.length = 0) or CompareMem(@s^.chars[at], @needle^.chars[0], needle^.length));
end;

// Byte offset of needle in s at or after from, or -1. An empty needle
// matches at from.
function FindBytes(s, needle: pObjString; from: integer): integer;
var
  i : integer;
begin
  for i := from to s^.length - needle^.length do
    if BytesAt(s, i, needle) then
      Exit(i);
  Result := -1;
end;

// strContains(s, sub) / s.Contains(sub)
function strContainsNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNilValue;
  if not ArgStrings(args, 2, 'strContains') then Exit;
  Result := CreateBoolean(FindBytes(StrObj(args[0]), StrObj(args[1]), 0) >= 0);
end;

// strStartsWith(s, prefix) / s.StartsWith(prefix)
function strStartsWithNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNilValue;
  if not ArgStrings(args, 2, 'strStartsWith') then Exit;
  Result := CreateBoolean(BytesAt(StrObj(args[0]), 0, StrObj(args[1])));
end;

// strEndsWith(s, suffix) / s.EndsWith(suffix)
function strEndsWithNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNilValue;
  if not ArgStrings(args, 2, 'strEndsWith') then Exit;
  Result := CreateBoolean(BytesAt(StrObj(args[0]),
    StrLen(args[0]) - StrLen(args[1]), StrObj(args[1])));
end;

// strReplace(s, old, new) / s.Replace(old, new): every occurrence of old,
// left to right and not overlapping. old must not be empty.
function strReplaceNative(argCount: integer; args: pValue): TValue;
var
  s, old, rep : pObjString;
  pos, at, dest, count : integer;
  total : Int64;
  buf : AnsiString;

  procedure Append(from : pObjString; start, len : integer);
  begin
    if len <= 0 then Exit;
    Move(from^.chars[start], buf[dest], len);
    Inc(dest, len);
  end;

begin
  Result := CreateNilValue;
  if not ArgStrings(args, 3, 'strReplace') then Exit;
  s := StrObj(args[0]);
  old := StrObj(args[1]);
  if old^.length = 0 then
  begin
    RuntimeError('Replace() needs a non-empty string to look for.');
    Exit;
  end;
  at := FindBytes(s, old, 0);
  if at < 0 then
    Exit(args[0]);
  rep := StrObj(args[2]);
  // Pass 1: count, so that the result is allocated once, at a checked size.
  count := 0;
  pos := at;
  while pos >= 0 do
  begin
    Inc(count);
    pos := FindBytes(s, old, pos + old^.length);
  end;
  total := s^.length + Int64(count) * (rep^.length - old^.length);
  if total > MaxInt div 2 then
  begin
    RuntimeError('Replace() result is too long.');
    Exit;
  end;
  // Pass 2: copy. Nothing is allocated on the Suto heap until the end, so
  // the string objects stay where they are.
  SetLength(buf, total);
  dest := 1;
  pos := 0;
  while at >= 0 do
  begin
    Append(s, pos, at - pos);
    Append(rep, 0, rep^.length);
    pos := at + old^.length;
    at := FindBytes(s, old, pos);
  end;
  Append(s, pos, s^.length - pos);
  Result := CreateStringValue(buf);
end;

// strRepeat(s, n) / s.Repeat(n): s written n times (n >= 0).
function strRepeatNative(argCount: integer; args: pValue): TValue;
var
  n, i, len : integer;
  s : AnsiString;
begin
  Result := CreateNilValue;
  if not isString(args[0]) or not isNumber(args[1]) then
  begin
    RuntimeError('strRepeat() takes a string and a number.');
    Exit;
  end;
  if not ArgWhole(args[1], 'Repeat() count', n) then Exit;
  if n < 0 then
  begin
    RuntimeError('Repeat() count must not be negative.');
    Exit;
  end;
  len := StrLen(args[0]);
  if Int64(len) * n > MaxInt div 2 then
  begin
    RuntimeError('Repeat() result is too long.');
    Exit;
  end;
  SetLength(s, len * n);
  for i := 0 to n - 1 do
    if len > 0 then
      Move(StrChars(args[0])^, s[i * len + 1], len);
  Result := CreateStringValue(s);
end;

procedure RegisterStringNatives;
begin
  defineNative('strlen', strlenNative, 1);
  defineNative('substr', substrNative, 3);
  defineNative('indexOf', indexOfNative, -1);
  defineNative('charAt', charAtNative, 2);
  defineNative('charCode', charCodeNative, 2);
  defineNative('strCompare', strCompareNative, 2);
  defineNative('arrayJoin', arrayJoinNative, 2);
  defineNative('upper', upperNative, 1);
  defineNative('lower', lowerNative, 1);
  defineNative('trim', trimNative, 1);
  defineNative('split', splitNative, 2);
  defineNative('chr', chrNative, 1);
  defineNative('includeTrailingBackslash', includeTrailingBackslashNative, 1);

  // The same operations as methods: s.Upper() is upper(s).
  defineMethod(okString, 'Length',   strlenNative,     0);
  defineMethod(okString, 'Substr',   substrNative,     2);
  defineMethod(okString, 'IndexOf',  indexOfNative,   -1);  // needle [, from]
  defineMethod(okString, 'CharAt',   charAtNative,     1);
  defineMethod(okString, 'CharCode', charCodeNative,   1);
  defineMethod(okString, 'Compare',  strCompareNative, 1);
  defineMethod(okString, 'Upper',    upperNative,      0);
  defineMethod(okString, 'Lower',    lowerNative,      0);
  defineMethod(okString, 'Trim',     trimNative,       0);
  defineMethod(okString, 'Split',    splitNative,      1);
  defineMethod(okArray,  'Join',     arrayJoinNative,  1);

  defineNative('strContains',   strContainsNative,   2);
  defineNative('strStartsWith', strStartsWithNative, 2);
  defineNative('strEndsWith',   strEndsWithNative,   2);
  defineNative('strReplace',    strReplaceNative,    3);
  defineNative('strRepeat',     strRepeatNative,     2);
  defineMethod(okString, 'Contains',   strContainsNative,   1);
  defineMethod(okString, 'StartsWith', strStartsWithNative, 1);
  defineMethod(okString, 'EndsWith',   strEndsWithNative,   1);
  defineMethod(okString, 'Replace',    strReplaceNative,    2);
  defineMethod(okString, 'Repeat',     strRepeatNative,     1);
end;

initialization
  RegisterNativeModule(RegisterStringNatives);

end.
