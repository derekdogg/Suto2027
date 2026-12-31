unit HashNatives;

// md5(text): the hash as lower-case hex. For checksums, not for security.
//
// The text is hashed as ASCII: characters above 127 become '?' (0x3F) first,
// as .NET's Encoding.ASCII does. NOT UTF-8.
//
// Known-answer values (for anyone adding tests):
//   md5("")    -> d41d8cd98f00b204e9800998ecf8427e
//   md5("abc") -> 900150983cd24fb0d6963f7d28e17f72

interface

uses
  Suto, NativeRegistry;

procedure RegisterNatives;
function Md5Native(argCount: integer; args: pValue): TValue;

implementation

uses
  System.SysUtils, System.Hash;

const
  HexChars: array[0..15] of Char = '0123456789abcdef';

function AsciiMd5Hex(const S: string): string;
var
  bytes, hash: TBytes;
  i: Integer;
  code: Word;
  md5: THashMD5;
begin
  SetLength(bytes, Length(S));
  for i := 1 to Length(S) do
  begin
    code := Word(S[i]);
    if code > $7F then
      bytes[i - 1] := $3F              // '?' -- ASCIIEncoding replacement fallback
    else
      bytes[i - 1] := Byte(code);
  end;

  md5 := THashMD5.Create;
  md5.Update(bytes, Length(bytes));
  hash := md5.HashAsBytes;

  SetLength(Result, Length(hash) * 2);
  for i := 0 to High(hash) do
  begin
    Result[i * 2 + 1] := HexChars[hash[i] shr 4];
    Result[i * 2 + 2] := HexChars[hash[i] and $0F];
  end;
end;

function Md5Native(argCount: integer; args: pValue): TValue;
var
  input, hashed: string;
  objStr: pObjString;
begin
  if argCount <> 1 then
  begin
    runtimeError('md5 takes 1 argument (text).');
    Exit(CreateNilValue);
  end;

  if not isString(args[0]) then
  begin
    runtimeError('md5: argument must be a string.');
    Exit(CreateNilValue);
  end;

  input  := ObjStringToWideStr(pObjString(GetObject(args[0])));
  hashed := AsciiMd5Hex(input);

  // AnsiString cast: output is pure lowercase-hex ASCII, so no data loss;
  // silences W1058 implicit-cast warning at CreateString.
  objStr := CreateString(WideToUtf8(hashed), VM.MemTracker);
  Result := CreateObject(pObj(objStr));
end;

procedure RegisterNatives;
begin
  defineNative('md5', Md5Native, 1);
end;

initialization
  RegisterNativeModule(RegisterNatives);
end.
