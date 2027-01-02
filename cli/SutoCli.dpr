program SutoCli;

// Console host for Suto scripts: runs a .lox file 
// for use from a terminal, a build, or the VS Code extension
//
//
//   SutoCli.exe path\to\script.lox
//   SutoCli.exe --check [--stdin] path\to\script.lox
//
// --check compiles the script without running it and reports compile errors
// (exit 0 when it compiles). --stdin reads the source from standard input
// instead of the file, which only names the script in messages: an editor
// uses this to check a buffer that has not been saved. Modules are not
// checked: require() runs when the script runs.
//
// * print output is written to stdout as it happens,
//   as UTF-8.
// * Errors go to stderr, one per line, in the form
//       C:\full\path\script.lox(12): error: Undefined variable 'x'.
//   so editors and build tools can link them to the source. A compile error in
//   a required module names the module's file; the require line in the
//   script gets a second entry.
// * Exit code: 0 success, 65 compile error, 70 runtime error, the script's own
//   code after abort()/halt, 64 bad usage.
//
// Linked: every native that does not need a window, including SQL, HTTP
// and the au* audio engine. Scripts that draw, or use widgets or
// input events, need SutoRunner (runner\).
//
// Build: cli\build.ps1 (writes Win64\Release\SutoCli.exe).

{$APPTYPE CONSOLE}

uses
  System.SysUtils,
  System.IOUtils,
  System.Classes,
  Winapi.Windows,
  Suto in '..\Core\Suto.pas',
  NativeRegistry in '..\Natives\NativeRegistry.pas',
  ArrayNatives in '..\Natives\ArrayNatives.pas',
  ConversionNatives in '..\Natives\ConversionNatives.pas',
  DictNatives in '..\Natives\DictNatives.pas',
  IntrospectionNatives in '..\Natives\IntrospectionNatives.pas',
  MathNatives in '..\Natives\MathNatives.pas',
  DateTimeNatives in '..\Natives\DateTimeNatives.pas',
  SqlNatives in '..\Natives\SqlNatives.pas',
  StringNatives in '..\Natives\StringNatives.pas',
  FileNatives in '..\Natives\FileNatives.pas',
  SystemNatives in '..\Natives\SystemNatives.pas',
  CallbackNatives in '..\Natives\CallbackNatives.pas',
  TryCatchNatives in '..\Natives\TryCatchNatives.pas',
  IoNatives in '..\Natives\IoNatives.pas',
  HttpNatives in '..\Natives\HttpNatives.pas',
  HttpTestServerNatives in '..\Natives\HttpTestServerNatives.pas',
  ImportNatives in '..\Natives\ImportNatives.pas',
  FiberNatives in '..\Natives\FiberNatives.pas',
  HashNatives in '..\Natives\HashNatives.pas',
  AudioDsp in '..\Audio\AudioDsp.pas',
  AudioMusic in '..\Audio\AudioMusic.pas',
  AudioEffects in '..\Audio\AudioEffects.pas',
  AudioEngine in '..\Audio\AudioEngine.pas',
  AudioCapture in '..\Audio\AudioCapture.pas',
  AudioWasapi in '..\Audio\AudioWasapi.pas',
  AudioNatives in '..\Audio\AudioNatives.pas',
  SutoDiagnostics in 'SutoDiagnostics.pas';

type
  TConsole = class
  public
    procedure Print(const Text: string);   // TLoxPrintEvent
    procedure Error(const Text: string);
  end;

procedure TConsole.Print(const Text: string);
begin
  WriteUtf8Line(GetStdHandle(STD_OUTPUT_HANDLE), Text);
end;

procedure TConsole.Error(const Text: string);
begin
  WriteUtf8Line(GetStdHandle(STD_ERROR_HANDLE), Text);
end;

procedure ReportError(Console: TConsole; const ScriptPath, ErrorText: string);
var
  line: string;
begin
  for line in FormatErrorLines(ScriptPath, ErrorText) do
    Console.Error(line);
end;

// All of standard input, as bytes.
function ReadStdinBytes: TBytes;
var
  input: THandleStream;
  chunk: array[0..65535] of Byte;
  got, total: Integer;
begin
  SetLength(Result, 0);
  total := 0;
  input := THandleStream.Create(GetStdHandle(STD_INPUT_HANDLE));
  try
    repeat
      got := input.Read(chunk, SizeOf(chunk));
      if got > 0 then
      begin
        SetLength(Result, total + got);
        Move(chunk[0], Result[total], got);
        Inc(total, got);
      end;
    until got <= 0;
  finally
    input.Free;
  end;
end;

// Compile only. Exit 0 when the source compiles, EXIT_COMPILE otherwise.
function CheckSource(Console: TConsole; const ScriptPath: string; const Source: AnsiString): Integer;
var
  closure: pObjClosure;
  errors: string;
begin
  InitVM;
  try
    closure := compile(PAnsiChar(Source));
    if closure = nil then
      errors := Parser.ErrorStr
    else
      errors := '';
  finally
    FreeVM;
  end;
  if errors = '' then
    Exit(0);
  ReportError(Console, ScriptPath, errors);
  Result := EXIT_COMPILE;
end;

function RunSource(Console: TConsole; const ScriptPath: string; const Source: AnsiString): Integer;
var
  IR: TInterpretResult;
begin
  InitVM;
  try
    VM.OnPrint := Console.Print;
    IR := CompileAndRun(PAnsiChar(Source));
  finally
    FreeVM;
  end;

  Result := 0;
  case IR.code of
    INTERPRET_OK:
      Result := 0;
    INTERPRET_COMPILE_ERROR:
      begin
        ReportError(Console, ScriptPath, IR.ErrorStr);
        Result := EXIT_COMPILE;
      end;
    INTERPRET_RUNTIME_ERROR:
      begin
        ReportError(Console, ScriptPath, IR.ErrorStr);
        Result := EXIT_RUNTIME;
      end;
    INTERPRET_HALTED:
      begin
        if IR.ErrorStr <> '' then
          Console.Error('halted (exit code ' + IntToStr(IR.ExitCode) + '): ' + IR.ErrorStr);
        Result := IR.ExitCode;
      end;
  end;
end;

var
  Console: TConsole;
  ScriptPath, Arg: string;
  Source: AnsiString;
  CheckOnly, FromStdin: Boolean;
  i, NulPos, Line: Integer;
begin
  SetConsoleOutputCP(CP_UTF8);
  Console := TConsole.Create;
  try
    CheckOnly := False;
    FromStdin := False;
    ScriptPath := '';
    for i := 1 to ParamCount do
    begin
      Arg := ParamStr(i);
      if Arg = '--check' then
        CheckOnly := True
      else if Arg = '--stdin' then
        FromStdin := True
      else if (ScriptPath = '') and not Arg.StartsWith('--') then
        ScriptPath := Arg
      else
      begin
        ScriptPath := '';
        Break;
      end;
    end;
    if (ScriptPath = '') or (FromStdin and not CheckOnly) then
    begin
      Console.Error('usage: SutoCli <script.lox>');
      Console.Error('       SutoCli --check [--stdin] <script.lox>');
      ExitCode := EXIT_USAGE;
      Exit;
    end;
    ScriptPath := TPath.GetFullPath(ScriptPath);
    if not FromStdin and not FileExists(ScriptPath) then
    begin
      Console.Error(ScriptPath + ': error: file not found');
      ExitCode := EXIT_USAGE;
      Exit;
    end;

    try
      // require() resolves modules against the script's folder first.
      SetScriptBaseDir(ExtractFilePath(ScriptPath));
      if FromStdin then
        Source := TextBytesToUtf8(ReadStdinBytes)
      else
        Source := ReadTextFileUtf8(ScriptPath);
      // The compiler would stop there and take the rest as not written.
      NulPos := Pos(AnsiChar(#0), Source);
      if NulPos > 0 then
      begin
        Line := 1;
        for i := 1 to NulPos do
          if Source[i] = #10 then Inc(Line);
        ReportError(Console, ScriptPath, 'The file contains a NUL character. [line ' + IntToStr(Line) + ']');
        ExitCode := EXIT_COMPILE;
      end
      else if CheckOnly then
        ExitCode := CheckSource(Console, ScriptPath, Source)
      else
        ExitCode := RunSource(Console, ScriptPath, Source);
    except
      on E: Exception do
      begin
        Console.Error(ScriptPath + ': error: host exception ' + E.ClassName + ': ' + E.Message);
        ExitCode := EXIT_RUNTIME;
      end;
    end;
  finally
    Console.Free;
  end;
end.
