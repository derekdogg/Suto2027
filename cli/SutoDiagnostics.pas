unit SutoDiagnostics;

// Turns the interpreter's error text into editor-friendly lines:
//
//   C:\full\path\script.lox(12): error: Undefined variable 'x'.
//
// One line per error, "file: error: message" when no line is known. A compile
// error in a required module names the module's file, and the require line in
// the script gets a second entry. Shared by SutoCli and SutoRunner (--stdio), so
// the VS Code extension reads both the same way.

interface

const
  EXIT_USAGE   = 64;
  EXIT_COMPILE = 65;
  EXIT_RUNTIME = 70;

function FormatErrorLines(const ScriptPath, ErrorText: string): TArray<string>;

// Writes S plus a line break to a standard handle as raw UTF-8 (no BOM, no
// code-page conversion). Does nothing when the handle is not usable.
procedure WriteUtf8Line(Handle: THandle; const S: string);

implementation

uses
  System.SysUtils, System.Generics.Collections, Winapi.Windows, Suto;

// "[line 12] rest" -> 12 and "rest". False if S does not start that way.
function TakeLeadingLine(var S: string; out Line: Integer): Boolean;
var
  close: Integer;
begin
  Result := False;
  if not S.StartsWith('[line ') then
    Exit;
  close := Pos(']', S);
  if (close = 0) or not TryStrToInt(Copy(S, 7, close - 7), Line) then
    Exit;
  S := Trim(Copy(S, close + 1, MaxInt));
  Result := True;
end;

// "message [line 12]" -> 12 and "message". False if S does not end that way.
function TakeTrailingLine(var S: string; out Line: Integer): Boolean;
var
  open: Integer;
begin
  Result := False;
  if not S.EndsWith(']') then
    Exit;
  open := S.LastIndexOf(' [line ');
  if open < 0 then
    Exit;
  // LastIndexOf is 0-based; Copy is 1-based.
  if not TryStrToInt(Copy(S, open + 8, Length(S) - open - 8), Line) then
    Exit;
  S := Copy(S, 1, open);
  Result := True;
end;

function FormatErrorLines(const ScriptPath, ErrorText: string): TArray<string>;
const
  REQUIRE_PREFIX = 'require: compile failed in ''';
var
  lines: TArray<string>;
  output: TList<string>;
  i, line, mainLine, quoteEnd: Integer;
  text, fileName, moduleFile: string;
  hasMainLine: Boolean;

  procedure Emit(const AFile: string; ALine: Integer; const AMsg: string);
  begin
    if ALine > 0 then
      output.Add(Format('%s(%d): error: %s', [AFile, ALine, AMsg]))
    else
      output.Add(Format('%s: error: %s', [AFile, AMsg]));
  end;

begin
  output := TList<string>.Create;
  try
    lines := ErrorText.Replace(#13#10, #10).Split([#10]);
    moduleFile := '';
    mainLine := 0;
    hasMainLine := False;
    for i := 0 to High(lines) do
    begin
      text := Trim(lines[i]);
      if text = '' then
        Continue;
      fileName := ScriptPath;

      // A module that failed to compile: the rest of this line, and any further
      // "[line N]" lines, belong to that module's file.
      if text.StartsWith(REQUIRE_PREFIX) then
      begin
        quoteEnd := Pos(''': ', text, Length(REQUIRE_PREFIX) + 1);
        if quoteEnd > 0 then
        begin
          moduleFile := Copy(text, Length(REQUIRE_PREFIX) + 1, quoteEnd - Length(REQUIRE_PREFIX) - 1);
          text := Trim(Copy(text, quoteEnd + 3, MaxInt));
        end;
      end;

      // The last line of a module failure carries the require call's own line.
      if (moduleFile <> '') and (i = High(lines)) and TakeTrailingLine(text, mainLine) then
        hasMainLine := True;

      if TakeLeadingLine(text, line) then
      begin
        if moduleFile <> '' then
          fileName := moduleFile;
      end
      else if not TakeTrailingLine(text, line) then
        line := 0;

      Emit(fileName, line, text);
    end;
    if hasMainLine then
      Emit(ScriptPath, mainLine, 'require failed: ' + ExtractFileName(moduleFile) + ' did not compile');
    Result := output.ToArray;
  finally
    output.Free;
  end;
end;

procedure WriteUtf8Line(Handle: THandle; const S: string);
var
  bytes: AnsiString;
  written: DWORD;
begin
  if (Handle = 0) or (Handle = INVALID_HANDLE_VALUE) then
    Exit;
  bytes := WideToUtf8(S + sLineBreak);
  if Length(bytes) > 0 then
    WriteFile(Handle, bytes[1], Length(bytes), written, nil);
end;

end.
