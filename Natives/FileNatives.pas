unit FileNatives;

// ============================================================
// File I/O Natives
//
//   fileExists(path) -> bool
//     Returns true if the file exists on disk.
//
//   directoryExists(path) -> bool
//     Returns true if the directory exists on disk.
//
//   readFile(path) -> string
//     Reads entire file contents as a string. Runtime error if not found.
//
//   writeFile(path, content) -> nil
//     Writes a string to a file (overwrites if exists, creates if not).
//
//   writeCsv(path, rows [, columns]) -> nil
//     Writes an array of dictionaries to a CSV file.
//     Column headers are taken from `columns` (an array of key names) when
//     supplied, which fixes both the ORDER and the SET of columns written.
//     Without it, headers come from the keys of the first row -- in hash
//     order, which is arbitrary, and any key absent from row 0 is dropped.
//     Pass `columns` whenever column order matters or rows may differ.
//     Values are stringified; nil renders as an empty cell. Strings
//     containing commas, quotes, or newlines are quoted per RFC 4180.
//     Every row must be a dictionary.
//     With `columns`, an empty `rows` still writes the header line.
//
//   readCsv(path) -> array of dictionaries
//     Reads an RFC 4180 CSV. The first line is the header; each later line
//     becomes a dictionary keyed by those headers. Handles quoted fields
//     containing commas, newlines and doubled ("") quotes, and both CRLF and
//     LF line endings. Blank lines are skipped. A quoted field that is never
//     closed, or two columns with the same name, is an error.
//     An empty cell reads back as nil, mirroring writeCsv's nil -> empty
//     cell, so writeCsv/readCsv round-trip. Short rows leave the trailing
//     keys nil; cells beyond the header count are ignored.
//     Returns an empty array for an empty or header-only file.
//     Runtime error if the file is not found.
//
//   listFiles(dir, pattern) -> array of string
//     Full paths of files in dir matching a glob pattern (e.g. "u_ex*.log").
//     Pass "*" for all files. Runtime error if dir does not exist.
//
//   readLines(path) -> array of string
//     Reads a file as an array of lines (CRLF/LF split, no terminators).
//     Runtime error if not found.
//
//   appendFile(path, content) -> nil
//     Appends a string to a file, creating it if absent (unlike writeFile,
//     which overwrites).
//
//   fileSize(path) -> number
//     File size in bytes. Runtime error if not found.
//
//   createDir(path) -> bool
//     Creates a directory, including any missing parent directories.
//     Returns true if the directory exists afterwards (already existing
//     counts as success). Returns false if creation failed.
//
//   fileModified(path) -> number
//     Last-write time as a TDateTime number (feeds the date* natives, e.g.
//     dateFormat(fileModified(p), "yyyy-mm-dd")). Runtime error if not found.
//
//   openTail(path) -> number | nil
//   readTail(handle, offset [, maxBytes]) -> string | nil
//   tailSize(handle) -> number | nil
//   closeTail(handle) -> nil
//     Follow a file another process keeps writing, through a handle that
//     stays open. Use these rather than readFileFrom when polling a file
//     often: opening a file that was written since it was last opened can
//     cost tens of milliseconds (the virus scanner checks it on open), while
//     a read through an open handle costs microseconds. readTail returns
//     like readFileFrom. openTail returns nil if the file can't be opened.
//     The handle shares read, write and delete, so the writer can still
//     append, rename or delete the file.
// ============================================================

interface

  procedure RegisterFileNatives;

implementation
uses
  Winapi.Windows, System.SysUtils, System.Classes, System.IOUtils, System.Math,
  System.AnsiStrings, System.Generics.Collections, StrUtils,
  Suto, NativeRegistry;

var
  TailHandles : TDictionary<Integer, THandle> = nil;
  NextTailId : Integer = 1;

// Read helpers that open with a permissive share mode (fmShareDenyNone) so a
// file another process still holds open for writing -- e.g. IIS writing the
// current day's u_exYYMMDD.log -- can be read. TFile.ReadAllText/ReadAllLines
// omit FILE_SHARE_WRITE and fail with "used by another process".
function ReadAllTextShared(const FileName: string): string;
var
  Bytes : AnsiString;
begin
  // Shared-read, BOM/encoding detection, UTF-8 result, decoded to a wide string.
  Bytes := ReadTextFileUtf8(FileName);
  Result := Utf8BytesToWide(PAnsiChar(Bytes), Length(Bytes));
end;

function ReadAllLinesShared(const FileName: string): TArray<string>;
var
  List : TStringList;
begin
  List := TStringList.Create;
  try
    List.Text := ReadAllTextShared(FileName);
    Result := List.ToStringArray;
  finally
    List.Free;
  end;
end;

// True for a file that starts with a UTF-16 byte order mark.
function IsUtf16File(const FileName: string): Boolean;
var
  Stream : TFileStream;
  Mark : array[0..1] of Byte;
begin
  if not FileExists(FileName) then Exit(False);
  Stream := TFileStream.Create(FileName, fmOpenRead or fmShareDenyNone);
  try
    Result := (Stream.Read(Mark, 2) = 2) and
      (((Mark[0] = $FF) and (Mark[1] = $FE)) or ((Mark[0] = $FE) and (Mark[1] = $FF)));
  finally
    Stream.Free;
  end;
end;

// Writes raw bytes (a UTF-8 Suto string) with no BOM and no re-encoding.
procedure WriteBytesToFile(const FileName: string; const Bytes: AnsiString;
  Append: Boolean);
var
  Stream : TFileStream;
begin
  if Append and FileExists(FileName) then
  begin
    Stream := TFileStream.Create(FileName, fmOpenWrite or fmShareDenyWrite);
    Stream.Seek(0, soEnd);
  end
  else
    // Share reads: an exclusive open fails while anything else has the file
    // open, even a reader (an openTail handle, a log viewer).
    Stream := TFileStream.Create(FileName, fmCreate or fmShareDenyWrite);
  try
    if Length(Bytes) > 0 then
      Stream.WriteBuffer(Bytes[1], Length(Bytes));
  finally
    Stream.Free;
  end;
end;
function FileExistsNative(argCount: integer; args: pValue): TValue;
var
  FileName : string;

begin
  if argCount <> 1 then
  begin
    RuntimeError('fileExists() takes exactly 1 argument.');
    Result := CreateNilValue;
    Exit;
  end;

  if not ArgPath(args[0], 'fileExists', FileName) then Exit(CreateNilValue);
  Result := CreateBoolean(FileExists(FileName));

end;

function DirectoryExistsNative(argCount: integer; args: pValue): TValue;
var
  Directory : string;

begin
  if argCount <> 1 then
  begin
    RuntimeError('directoryExists() takes exactly 1 argument.');
    Result := CreateNilValue;
    Exit;
  end;

  if not ArgPath(args[0], 'directoryExists', Directory) then Exit(CreateNilValue);
  Result := CreateBoolean(DirectoryExists(Directory));
end;

function readFileNative(argCount: integer; args: pValue): TValue;
var
  FileName: string;
begin
  if argCount <> 1 then
  begin
    RuntimeError('readFile() takes exactly 1 argument.');
    Exit(CreateNilValue);
  end;
  if not ArgPath(args[0], 'readFile', FileName) then Exit(CreateNilValue);
  if not FileExists(FileName) then
  begin
    RuntimeError('readFile(): file not found: ' + FileName);
    Exit(CreateNilValue);
  end;
  Result := CreateStringValue(ReadTextFileUtf8(FileName));
end;

function writeFileNative(argCount: integer; args: pValue): TValue;
var
  FileName: string;
  Content: AnsiString;
begin
  if argCount <> 2 then
  begin
    RuntimeError('writeFile() takes exactly 2 arguments (path, content).');
    Exit(CreateNilValue);
  end;
  if not ArgPath(args[0], 'writeFile', FileName) then Exit(CreateNilValue);
  if not isString(args[1]) then
  begin
    RuntimeError('writeFile() second argument must be a string (content).');
    Exit(CreateNilValue);
  end;
  Content := AsAnsiString(args[1]);
  WriteBytesToFile(FileName, Content, False);
  Result := CreateNilValue;
end;

// CSV-escape a single cell value per RFC 4180:
// If the value contains a comma, double-quote, or newline, wrap it in
// double-quotes and double any internal quotes.
function CsvEscape(const S: string): string;
begin
  if (Pos(',', S) > 0) or (Pos('"', S) > 0) or
     (Pos(#10, S) > 0) or (Pos(#13, S) > 0) then
    Result := '"' + StringReplace(S, '"', '""', [rfReplaceAll]) + '"'
  else
    Result := S;
end;

// One line of CSV. A lone empty cell is written as "": a blank line would be
// skipped when the file is read back.
function CsvLine(const Cells: array of string): string;
var
  j : Integer;
begin
  if (Length(Cells) = 1) and (Cells[0] = '') then
    Exit('""');
  Result := '';
  for j := 0 to High(Cells) do
  begin
    if j > 0 then Result := Result + ',';
    Result := Result + CsvEscape(Cells[j]);
  end;
end;

function writeCsvNative(argCount: integer; args: pValue): TValue;
var
  FileName: string;
  rows: pObjArray;
  dict: pObjDictionary;
  colCount, i, j: Integer;
  sb: TStringBuilder;
  entry: pDictEntry;
  colKeys: array of TValue;
  colNames: array of string;
  val: TValue;
  cells: array of string;
  colsArr: pObjArray;
  explicitCols: Boolean;
begin
  if (argCount < 2) or (argCount > 3) then
  begin
    RuntimeError('writeCsv() takes 2 or 3 arguments (path, rows, [columns]).');
    Exit(CreateNilValue);
  end;
  if not ArgPath(args[0], 'writeCsv', FileName) then Exit(CreateNilValue);
  if not isArray(args[1]) then
  begin
    RuntimeError('writeCsv() second argument must be an array of dictionaries.');
    Exit(CreateNilValue);
  end;
  explicitCols := argCount = 3;
  if explicitCols and (not isArray(args[2])) then
  begin
    RuntimeError('writeCsv() third argument must be an array of column names.');
    Exit(CreateNilValue);
  end;
  rows := pObjArray(GetObject(args[1]));
  for i := 0 to rows^.Count - 1 do
    if not isDictionary(rows^.Elements[i]) then
    begin
      RuntimeError('writeCsv() rows[' + IntToStr(i) + '] must be a dictionary, got ' +
        ValueToStr(rows^.Elements[i]) + '.');
      Exit(CreateNilValue);
    end;
  // Without explicit columns an empty row set carries no header information,
  // so the file is empty. With them, the header line is still meaningful.
  if (rows^.Count = 0) and (not explicitCols) then
  begin
    WriteBytesToFile(FileName, '', False);
    Exit(CreateNilValue);
  end;

  if explicitCols then
  begin
    // Caller-supplied column list: fixes both order and membership, and is
    // independent of which keys happen to exist in row 0.
    colsArr := pObjArray(GetObject(args[2]));
    colCount := colsArr^.Count;
    SetLength(colKeys, colCount);
    SetLength(colNames, colCount);
    for j := 0 to colCount - 1 do
    begin
      colKeys[j] := colsArr^.Elements[j];
      colNames[j] := ValueToStr(colKeys[j]);
    end;
  end
  else
  begin
    // First row determines column headers. NOTE: dictionary entries are
    // walked in hash-bucket order, so the resulting column order is
    // arbitrary (stable for a given key set, but not insertion order).
    dict := pObjDictionary(GetObject(rows^.Elements[0]));

    colCount := 0;
    SetLength(colKeys, dict^.Capacity);
    SetLength(colNames, dict^.Capacity);
    for i := 0 to dict^.Capacity - 1 do
    begin
      entry := @dict^.Entries[i];
      if entry^.occupied and (not entry^.tombstone) then
      begin
        colKeys[colCount] := entry^.key;
        colNames[colCount] := ValueToStr(entry^.key);
        Inc(colCount);
      end;
    end;
    SetLength(colKeys, colCount);
    SetLength(colNames, colCount);
  end;

  sb := TStringBuilder.Create;
  try
    sb.AppendLine(CsvLine(colNames));
    SetLength(cells, colCount);
    for i := 0 to rows^.Count - 1 do
    begin
      dict := pObjDictionary(GetObject(rows^.Elements[i]));
      for j := 0 to colCount - 1 do
        // A missing key and an explicit nil both mean "no value" and must
        // render as an empty cell -- never the literal text 'nil'.
        if DictGet(dict, colKeys[j], val) and (not isNill(val)) then
          cells[j] := ValueToStr(val)
        else
          cells[j] := '';
      sb.AppendLine(CsvLine(cells));
    end;

    WriteBytesToFile(FileName, WideToUtf8(sb.ToString), False);
  finally
    sb.Free;
  end;
  Result := CreateNilValue;
end;

// Builds a Suto array of string values from a Delphi string array,
// GC-protecting each element while the backing store may grow.
function BuildStringArray(const items: TArray<string>): TValue;
var
  arr : pObjArray;
  sv  : TValue;
  i   : Integer;
begin
  arr := newArray(VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(arr)));
  for i := 0 to High(items) do
  begin
    sv := CreateStringValueW(items[i]);
    pushStack(VM.Stack, sv);          // protect during EnsureArrayCapacity
    EnsureArrayCapacity(arr, VM.MemTracker);
    arr^.Elements[arr^.Count] := sv;
    Inc(arr^.Count);
    Dec(VM.Stack.StackTop);           // pop sv
  end;
  Dec(VM.Stack.StackTop);             // pop arr
  Result := CreateObject(pObj(arr));
end;

// RFC 4180 splitter: text -> grid of rows of cells.
//
// Quoting rules: a field is quoted only when the quote is its FIRST
// character; inside a quoted field "" is a literal quote and a closing quote
// ends it. A quote appearing mid-field (a,b"c,d) is treated as data, which
// is what spreadsheet software does with such input.
//
// Unquoted fields are sliced with Copy rather than built character by
// character -- the common case stays O(n) over the file instead of O(n^2).
//
// BadQuoteLine is 0, or the line of a quoted field that is never closed.
function ParseCsvText(const S: string; out BadQuoteLine: Integer): TArray<TArray<string>>;
var
  i, n, start, rowCount : Integer;
  quoted, closed : Boolean;   // about the last field
  row : TArray<string>;
  sb : TStringBuilder;

  procedure PushField(const v: string);
  begin
    SetLength(row, Length(row) + 1);
    row[High(row)] := v;
  end;

  procedure PushRow;
  begin
    // Skip blank lines. A single "" is not one: writeCsv writes it for an
    // empty cell in a one-column file.
    if not ((Length(row) = 0) or ((Length(row) = 1) and (row[0] = '') and not quoted)) then
    begin
      if rowCount = Length(Result) then
      begin
        if Length(Result) = 0 then SetLength(Result, 64)
        else SetLength(Result, Length(Result) * 2);
      end;
      Result[rowCount] := row;
      Inc(rowCount);
    end;
    SetLength(row, 0);
  end;

begin
  Result := nil;
  BadQuoteLine := 0;
  quoted := False;
  rowCount := 0;
  SetLength(row, 0);
  n := Length(S);
  i := 1;
  sb := TStringBuilder.Create;
  try
    while i <= n do
    begin
      if S[i] = '"' then
      begin
        // Quoted field: consume until the closing quote, unescaping "".
        sb.Clear;
        start := i;
        quoted := True;
        closed := False;
        Inc(i);
        while i <= n do
        begin
          if S[i] = '"' then
          begin
            if (i < n) and (S[i + 1] = '"') then
            begin
              sb.Append('"');
              Inc(i, 2);
            end
            else
            begin
              Inc(i);           // closing quote
              closed := True;
              Break;
            end;
          end
          else
          begin
            sb.Append(S[i]);
            Inc(i);
          end;
        end;
        if not closed then
        begin
          BadQuoteLine := 1;
          for i := 1 to start do
            if S[i] = #10 then Inc(BadQuoteLine);
          Exit;
        end;
        PushField(sb.ToString);
        // Anything between the closing quote and the next delimiter is
        // malformed; skip it rather than mis-splitting the row.
        while (i <= n) and (S[i] <> ',') and (S[i] <> #13) and (S[i] <> #10) do
          Inc(i);
      end
      else
      begin
        start := i;
        quoted := False;
        while (i <= n) and (S[i] <> ',') and (S[i] <> #13) and (S[i] <> #10) do
          Inc(i);
        PushField(Copy(S, start, i - start));
      end;

      if i <= n then
      begin
        if S[i] = ',' then
          Inc(i)
        else
        begin
          PushRow;
          if (S[i] = #13) and (i < n) and (S[i + 1] = #10) then Inc(i, 2)
          else Inc(i);
        end;
      end;
    end;
    // Flush a final row that wasn't newline-terminated.
    if Length(row) > 0 then PushRow;
  finally
    sb.Free;
  end;
  SetLength(Result, rowCount);
end;

function readCsvNative(argCount: integer; args: pValue): TValue;
var
  FileName : string;
  grid : TArray<TArray<string>>;
  keyVals : array of TValue;
  arr : pObjArray;
  arrVal, dictVal, sv : TValue;
  dict : pObjDictionary;
  colCount, i, j, badLine : Integer;
  cell : string;
begin
  if argCount <> 1 then
  begin
    RuntimeError('readCsv() takes exactly 1 argument (path).');
    Exit(CreateNilValue);
  end;
  if not ArgPath(args[0], 'readCsv', FileName) then Exit(CreateNilValue);
  if not FileExists(FileName) then
  begin
    RuntimeError('readCsv(): file not found: ' + FileName);
    Exit(CreateNilValue);
  end;

  grid := ParseCsvText(ReadAllTextShared(FileName), badLine);
  if badLine > 0 then
  begin
    RuntimeError('readCsv(): ' + FileName + ' has a quoted field that is never closed, on line ' +
      IntToStr(badLine) + '.');
    Exit(CreateNilValue);
  end;
  // Two columns with one name would leave only the second. Unnamed columns
  // are let through: spreadsheets write them for trailing empty columns.
  if Length(grid) > 0 then
    for i := 0 to High(grid[0]) do
      for j := 0 to i - 1 do
        if (grid[0][i] <> '') and (grid[0][i] = grid[0][j]) then
        begin
          RuntimeError('readCsv(): ' + FileName + ' has two columns named "' + grid[0][i] + '".');
          Exit(CreateNilValue);
        end;

  arr := newArray(VM.MemTracker);
  arrVal := CreateObject(pObj(arr));
  pushStack(VM.Stack, arrVal);              // root the result array
  try
    // Header-only or empty file: an empty array, not an error.
    if Length(grid) < 2 then Exit(arrVal);

    // Intern the header keys once and root them for the whole build.
    colCount := Length(grid[0]);
    SetLength(keyVals, colCount);
    for j := 0 to colCount - 1 do
    begin
      keyVals[j] := CreateStringValueW(grid[0][j]);
      pushStack(VM.Stack, keyVals[j]);
    end;

    for i := 1 to High(grid) do
    begin
      dict := newDictionary(VM.MemTracker);
      dictVal := CreateObject(pObj(dict));
      pushStack(VM.Stack, dictVal);         // protect during DictSet growth
      for j := 0 to colCount - 1 do
      begin
        if j <= High(grid[i]) then cell := grid[i][j] else cell := '';
        if cell = '' then
          // Mirrors writeCsv writing nil as an empty cell. The key is still
          // present, so Keys() reports the full column list.
          DictSet(dict, keyVals[j], CreateNilValue, VM.MemTracker)
        else
        begin
          sv := CreateStringValueW(cell);
          pushStack(VM.Stack, sv);
          DictSet(dict, keyVals[j], sv, VM.MemTracker);
          Dec(VM.Stack.StackTop);
        end;
      end;
      EnsureArrayCapacity(arr, VM.MemTracker);
      arr^.Elements[arr^.Count] := dictVal;
      Inc(arr^.Count);
      Dec(VM.Stack.StackTop);               // pop dict
    end;

    Dec(VM.Stack.StackTop, colCount);       // pop header keys
    Result := arrVal;
  finally
    Dec(VM.Stack.StackTop);                 // pop the result array
  end;
end;

// Files in Dir, then in each of its subfolders. Junctions and symbolic links
// to folders are not entered: one that points back up the tree never ends.
// OneDrive folders are reparse points too, but not links, and are searched.
procedure CollectFiles(const Dir, Pattern: string; Recursive: Boolean; Files: TList<string>);
const
  NAME_SURROGATE = $20000000;   // set in the reparse tag of every link
var
  SR : TSearchRec;
begin
  Files.AddRange(TDirectory.GetFiles(Dir, Pattern));
  if Recursive and (FindFirst(TPath.Combine(Dir, '*'), faAnyFile, SR) = 0) then
  try
    repeat
      if (SR.Attr and faDirectory <> 0) and (SR.Name <> '.') and (SR.Name <> '..') and
         ((SR.Attr and faSymLink = 0) or (SR.FindData.dwReserved0 and NAME_SURROGATE = 0)) then
        CollectFiles(TPath.Combine(Dir, SR.Name), Pattern, True, Files);
    until FindNext(SR) <> 0;
  finally
    System.SysUtils.FindClose(SR);
  end;
end;

// listFiles(dir, pattern [, recursive]) -> array of full paths.
// recursive (default false) also searches every subfolder, e.g. IIS's
// LogFiles\W3SVC<n>\ per-site folders.
function listFilesNative(argCount: integer; args: pValue): TValue;
var
  Dir, Pattern : string;
  Files : TList<string>;
  Recursive : Boolean;
begin
  if (argCount < 2) or (argCount > 3) then
  begin
    RuntimeError('listFiles() takes 2 or 3 arguments (dir, pattern [, recursive]).');
    Exit(CreateNilValue);
  end;
  if not ArgPath(args[0], 'listFiles', Dir) then Exit(CreateNilValue);
  if not isString(args[1]) then
  begin
    RuntimeError('listFiles() pattern must be a string.');
    Exit(CreateNilValue);
  end;
  Recursive := False;
  if argCount = 3 then
  begin
    if not isBoolean(args[2]) then
    begin
      RuntimeError('listFiles() recursive argument must be true or false.');
      Exit(CreateNilValue);
    end;
    Recursive := GetBoolean(args[2]);
  end;
  Pattern := AsWideString(args[1]);
  if not DirectoryExists(Dir) then
  begin
    RuntimeError('listFiles(): directory not found: ' + Dir);
    Exit(CreateNilValue);
  end;
  Files := TList<string>.Create;
  try
    try
      CollectFiles(ExpandFileName(Dir), Pattern, Recursive, Files);
    except
      on E: Exception do
      begin
        RuntimeError('listFiles() failed: ' + E.Message);
        Exit(CreateNilValue);
      end;
    end;
    Result := BuildStringArray(Files.ToArray);
  finally
    Files.Free;
  end;
end;

// readFileFrom(path, offset [, maxBytes]) -> string | nil
// Reads a file from byte `offset` to its end (or at most maxBytes), for
// following a file that another process is still writing, like a live IIS
// log. Opened with full sharing, so the writer is never blocked. The bytes
// come back unconverted, one byte per string character, so the caller
// advances with `offset = offset + strlen(chunk)`. The chunk can end
// part-way through a line; keep the tail until the next read completes
// it. Returns "" when nothing new has been written, and nil when offset
// is past the end of the file, meaning the file was truncated or
// replaced: start again from 0.
// A byte offset or count: a number >= 0, with any fraction dropped. One too
// large for Int64 becomes High(Int64), which is past the end of any file.
// Reports the error itself and returns False for anything else, including
// NaN and infinity.
function ArgByteCount(const value: TValue; const what: string; out count: Int64): Boolean;
var
  d: Double;
begin
  count := 0;
  if isNumber(value) then
  begin
    d := GetNumber(value);
    if not IsNan(d) and not IsInfinite(d) and (d >= 0) then
    begin
      if d >= 9.2e18 then
        count := High(Int64)
      else
        count := Trunc(d);
      Exit(True);
    end;
  end;
  RuntimeError(what + ' must be a number >= 0.');
  Result := False;
end;

function readFileFromNative(argCount: integer; args: pValue): TValue;
var
  FileName : string;
  Stream : TFileStream;
  Offset, MaxBytes, Size, Count : Int64;
  Buf : AnsiString;
begin
  Result := CreateNilValue;
  if (argCount < 2) or (argCount > 3) then
  begin
    RuntimeError('readFileFrom() takes 2 or 3 arguments (path, offset [, maxBytes]).');
    Exit;
  end;
  if not ArgPath(args[0], 'readFileFrom', FileName) then Exit;
  if not ArgByteCount(args[1], 'readFileFrom() offset', Offset) then Exit;
  MaxBytes := -1;
  if (argCount = 3) and
     not ArgByteCount(args[2], 'readFileFrom() maxBytes', MaxBytes) then Exit;
  if not FileExists(FileName) then
  begin
    RuntimeError('readFileFrom(): file not found: ' + FileName);
    Exit;
  end;
  try
    Stream := TFileStream.Create(FileName, fmOpenRead or fmShareDenyNone);
  except
    on E: Exception do
    begin
      RuntimeError('readFileFrom() could not open ' + FileName + ': ' + E.Message);
      Exit;
    end;
  end;
  try
    Size := Stream.Size;
    if Offset > Size then
      Exit;                                   // nil: truncated or replaced
    Count := Size - Offset;
    if (MaxBytes >= 0) and (Count > MaxBytes) then
      Count := MaxBytes;
    // A string can't hold more than 2 GB; the next call reads on from here.
    if Count > $40000000 then
      Count := $40000000;
    SetLength(Buf, Count);
    if Count > 0 then
    begin
      Stream.Position := Offset;
      Count := Stream.Read(Buf[1], Count);
      SetLength(Buf, Count);
    end;
    Result := CreateStringValue(Buf);
  finally
    Stream.Free;
  end;
end;

function readLinesNative(argCount: integer; args: pValue): TValue;
var
  FileName : string;
  Lines : TArray<string>;
begin
  if argCount <> 1 then
  begin
    RuntimeError('readLines() takes exactly 1 argument (path).');
    Exit(CreateNilValue);
  end;
  if not ArgPath(args[0], 'readLines', FileName) then Exit(CreateNilValue);
  if not FileExists(FileName) then
  begin
    RuntimeError('readLines(): file not found: ' + FileName);
    Exit(CreateNilValue);
  end;
  Lines := ReadAllLinesShared(FileName);
  Result := BuildStringArray(Lines);
end;

function appendFileNative(argCount: integer; args: pValue): TValue;
var
  FileName : string;
  Content : AnsiString;
begin
  if argCount <> 2 then
  begin
    RuntimeError('appendFile() takes exactly 2 arguments (path, content).');
    Exit(CreateNilValue);
  end;
  if not ArgPath(args[0], 'appendFile', FileName) then Exit(CreateNilValue);
  if not isString(args[1]) then
  begin
    RuntimeError('appendFile() content must be a string.');
    Exit(CreateNilValue);
  end;
  if IsUtf16File(FileName) then
  begin
    RuntimeError('appendFile(): ' + FileName + ' is UTF-16, and appendFile writes UTF-8.');
    Exit(CreateNilValue);
  end;
  Content := AsAnsiString(args[1]);
  WriteBytesToFile(FileName, Content, True);
  Result := CreateNilValue;
end;

function fileSizeNative(argCount: integer; args: pValue): TValue;
var
  FileName : string;
  Stream : TFileStream;
begin
  if argCount <> 1 then
  begin
    RuntimeError('fileSize() takes exactly 1 argument (path).');
    Exit(CreateNilValue);
  end;
  if not ArgPath(args[0], 'fileSize', FileName) then Exit(CreateNilValue);
  if not FileExists(FileName) then
  begin
    RuntimeError('fileSize(): file not found: ' + FileName);
    Exit(CreateNilValue);
  end;
  Stream := TFileStream.Create(FileName, fmOpenRead or fmShareDenyNone);
  try
    Result := CreateNumber(Stream.Size);
  finally
    Stream.Free;
  end;
end;

function createDirNative(argCount: integer; args: pValue): TValue;
var
  Dir : string;
begin
  if argCount <> 1 then
  begin
    RuntimeError('createDir() takes exactly 1 argument (path).');
    Exit(CreateNilValue);
  end;
  if not ArgPath(args[0], 'createDir', Dir) then Exit(CreateNilValue);
  if Dir = '' then
  begin
    RuntimeError('createDir() path must not be empty.');
    Exit(CreateNilValue);
  end;
  if DirectoryExists(Dir) then
    Exit(CreateBoolean(True));
  // Expand first: ForceDirectories recurses on ExtractFilePath, which is ''
  // for a single-segment relative path like 'out' -- and it raises on ''.
  Dir := ExpandFileName(Dir);
  // Permission/locking failures are reported through the return value rather
  // than a runtime error -- callers usually want to branch, not abort.
  try
    Result := CreateBoolean(ForceDirectories(Dir));
  except
    on E: Exception do
      Result := CreateBoolean(False);
  end;
end;

function fileModifiedNative(argCount: integer; args: pValue): TValue;
var
  FileName : string;
begin
  if argCount <> 1 then
  begin
    RuntimeError('fileModified() takes exactly 1 argument (path).');
    Exit(CreateNilValue);
  end;
  if not ArgPath(args[0], 'fileModified', FileName) then Exit(CreateNilValue);
  if not FileExists(FileName) then
  begin
    RuntimeError('fileModified(): file not found: ' + FileName);
    Exit(CreateNilValue);
  end;
  // TDateTime is a Double -- returns as a plain Suto number for the date* natives.
  Result := CreateNumber(TFile.GetLastWriteTime(FileName));
end;

function openTailNative(argCount: integer; args: pValue): TValue;
var
  FileName : string;
  H : THandle;
begin
  Result := CreateNilValue;
  if not ArgPath(args[0], 'openTail', FileName) then Exit;
  H := CreateFile(PChar(FileName), GENERIC_READ,
    FILE_SHARE_READ or FILE_SHARE_WRITE or FILE_SHARE_DELETE, nil,
    OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, 0);
  if H = INVALID_HANDLE_VALUE then
    Exit;
  if TailHandles = nil then
    TailHandles := TDictionary<Integer, THandle>.Create;
  TailHandles.Add(NextTailId, H);
  Result := CreateNumber(NextTailId);
  Inc(NextTailId);
end;

// The open file behind a handle argument; False, with an error, if none.
function FindTail(const value: TValue; const fn: string; out H: THandle): Boolean;
var
  Id : Integer;
begin
  Result := False;
  if not ArgWhole(value, fn + '() handle', Id) then Exit;
  Result := (TailHandles <> nil) and TailHandles.TryGetValue(Id, H);
  if not Result then
    RuntimeError(fn + '() handle is not open.');
end;

function readTailNative(argCount: integer; args: pValue): TValue;
var
  H : THandle;
  Offset, MaxBytes, Count : Int64;
  Size : Int64;
  Got : DWORD;
  Buf : AnsiString;
begin
  Result := CreateNilValue;
  if (argCount < 2) or (argCount > 3) then
  begin
    RuntimeError('readTail() takes 2 or 3 arguments (handle, offset [, maxBytes]).');
    Exit;
  end;
  if not FindTail(args[0], 'readTail', H) then Exit;
  if not ArgByteCount(args[1], 'readTail() offset', Offset) then Exit;
  MaxBytes := -1;
  if (argCount = 3) and
     not ArgByteCount(args[2], 'readTail() maxBytes', MaxBytes) then Exit;
  if not GetFileSizeEx(H, Size) then
    Exit;                                     // nil: treat as gone
  if Offset > Size then
    Exit;                                     // nil: truncated or replaced
  Count := Size - Offset;
  if (MaxBytes >= 0) and (Count > MaxBytes) then
    Count := MaxBytes;
  // ReadFile takes a DWORD count; a poll never wants more than this.
  if Count > $40000000 then
    Count := $40000000;
  SetLength(Buf, Count);
  if Count > 0 then
  begin
    Got := 0;
    if (not SetFilePointerEx(H, Offset, nil, FILE_BEGIN)) or
       (not ReadFile(H, Buf[1], DWORD(Count), Got, nil)) then
      Got := 0;
    SetLength(Buf, Got);
  end;
  Result := CreateStringValue(Buf);
end;

function closeTailNative(argCount: integer; args: pValue): TValue;
var
  Id : Integer;
  H : THandle;
begin
  Result := CreateNilValue;
  if not ArgWhole(args[0], 'closeTail() handle', Id) then Exit;
  if (TailHandles <> nil) and TailHandles.TryGetValue(Id, H) then
  begin
    CloseHandle(H);
    TailHandles.Remove(Id);
  end;
end;

// tailSize(handle) -> the file's current size in bytes, or nil if it can't
// be read. Unlike fileSize, doesn't reopen the file.
function tailSizeNative(argCount: integer; args: pValue): TValue;
var
  H : THandle;
  Size : Int64;
begin
  Result := CreateNilValue;
  if not FindTail(args[0], 'tailSize', H) then Exit;
  if GetFileSizeEx(H, Size) then
    Result := CreateNumber(Size);
end;

procedure CloseAllTails;
var
  H : THandle;
begin
  if TailHandles = nil then
    Exit;
  for H in TailHandles.Values do
    CloseHandle(H);
  FreeAndNil(TailHandles);
end;


procedure RegisterFileNatives;
begin
  defineNative('fileExists', FileExistsNative, 1);
  defineNative('directoryExists', DirectoryExistsNative, 1);
  defineNative('readFile', readFileNative, 1);
  defineNative('writeFile', writeFileNative, 2);
  defineNative('writeCsv', writeCsvNative, -1);  // 2 or 3 args (path, rows, [columns])
  defineNative('readCsv', readCsvNative, 1);
  defineNative('listFiles', listFilesNative, -1);  // 2 or 3 args (dir, pattern, [recursive])
  defineNative('readFileFrom', readFileFromNative, -1);  // 2 or 3 args (path, offset, [maxBytes])
  defineNative('readLines', readLinesNative, 1);
  defineNative('appendFile', appendFileNative, 2);
  defineNative('fileSize', fileSizeNative, 1);
  defineNative('createDir', createDirNative, 1);
  defineNative('fileModified', fileModifiedNative, 1);
  defineNative('openTail', openTailNative, 1);
  defineNative('readTail', readTailNative, -1);  // 2 or 3 args (handle, offset, [maxBytes])
  defineNative('tailSize', tailSizeNative, 1);
  defineNative('closeTail', closeTailNative, 1);
end;

initialization
  RegisterNativeModule(RegisterFileNatives);
  RegisterNativeShutdown(CloseAllTails);   // when each run ends

finalization
  CloseAllTails;

end.
