unit SqlNatives;

interface

procedure RegisterSqlNatives;

implementation

uses
  System.SysUtils, System.Diagnostics, Classes, Data.FmtBcd, Data.SqlTimSt,
  Data.DB, FireDAC.Comp.Client, FireDAC.Stan.Def,
  FireDAC.Stan.Intf, FireDAC.Stan.Option, FireDAC.Stan.Param, FireDAC.Stan.Async,
  FireDAC.Phys.MSSQL, FireDAC.DApt, FireDAC.VCLUI.Wait,
  Suto, NativeRegistry;
// NOTE: FireDAC.VCLUI.Async is deliberately NOT used. ProgressNatives
// registers our own IFDGUIxAsyncExecuteDialog implementation (backed by
// the Lox progress form) under the 'Forms' provider; linking the stock
// unit would register a competing factory for the same provider.

// ==== VM stack helpers ====
//
// The VM value stack can be REALLOCATED by any pushStack (pushStackGrow uses
// ReallocMem), so raw pValue snapshots of StackTop dangle across pushes. Save
// and unwind by DEPTH instead — same rule InvokeCallback's invariant checks
// follow. Corollary for native authors: never read `args` after the first
// pushStack either; it points into the same reallocatable buffer.

function StackDepth: NativeInt; inline;
begin
  Result := NativeInt(VM.Stack.StackTop) - NativeInt(VM.Stack.Values);
end;

procedure UnwindStackToDepth(baseDepth: NativeInt);
begin
  while NativeInt(VM.Stack.StackTop) - NativeInt(VM.Stack.Values) > baseDepth do
    Dec(VM.Stack.StackTop);
end;

// ==== SQL Connection native object ====

procedure SQL_Destroy(instance: Pointer);
begin
  if instance = nil then Exit;
  // GC sweep contract: native destructors must not raise (they run mid-sweep
  // and an exception unwinds through the collector). Close can throw on a
  // dead network or a failed implicit rollback; Free re-enters Close via
  // Destroy, so both are shielded.
  try
    if TFDConnection(instance).Connected then
      TFDConnection(instance).Close;
  except
  end;
  try
    TFDConnection(instance).Free;
  except
  end;
end;

// Parses the shared SQL config dict: server, database, auth ("windows", the
// default, or "sql"), and for "sql" user and password. A wrong auth, or a
// user given for Windows sign-in, is an error: it would sign in as someone
// else than the script asked for.
//
// and opens a FireDAC MSSQL connection. On any failure calls RuntimeError
// (prefixed with nativeName) and returns False with conn := nil. Leaves the
// VM value stack balanced.
function OpenConnectionFromConfig(dict: pObjDictionary; const nativeName: string;
  out conn: TFDConnection): Boolean;
var
  server, db, auth, user, pass : string;

  // False, with an error, for anything but a string. nil counts as absent,
  // which is an error too when the key is required.
  function GetText(const key: AnsiString; required: Boolean; out s: string): Boolean;
  var
    v : TValue;
  begin
    s := '';
    Result := True;
    if not DictGetStr(dict, key, v) or isNill(v) then
    begin
      if required then
      begin
        RuntimeError(nativeName + '() config missing "' + string(key) + '" key.');
        Result := False;
      end;
    end
    else if isString(v) then
      s := AsWideString(v)
    else
    begin
      RuntimeError(nativeName + '() "' + string(key) + '" must be a string.');
      Result := False;
    end;
  end;

begin
  Result := False;
  conn := nil;
  if not GetText('server', True, server) then Exit;
  if not GetText('database', True, db) then Exit;
  if not GetText('auth', False, auth) then Exit;
  if not GetText('user', False, user) then Exit;
  if not GetText('password', False, pass) then Exit;
  auth := LowerCase(auth);
  if auth = '' then
    auth := 'windows';
  if (auth <> 'windows') and (auth <> 'sql') then
  begin
    RuntimeError(nativeName + '() "auth" must be "windows" or "sql".');
    Exit;
  end;
  if (auth = 'windows') and ((user <> '') or (pass <> '')) then
  begin
    RuntimeError(nativeName + '() "user" and "password" are only used with "auth": "sql".');
    Exit;
  end;

  // Create and configure the connection
  conn := TFDConnection.Create(nil);
  try
    conn.DriverName := 'MSSQL';
    conn.Params.Values['Server'] := server;
    conn.Params.Database := db;

    if auth = 'sql' then
    begin
      conn.Params.UserName := user;
      conn.Params.Password := pass;
    end
    else
    begin
      conn.Params.Values['OSAuthent'] := 'Yes';
    end;

    // money as a decimal: FireDAC would round it to a double.
    conn.FormatOptions.OwnMapRules := True;
    with conn.FormatOptions.MapRules.Add do
    begin
      SourceDataType := dtCurrency;
      TargetDataType := dtFmtBCD;
    end;

    conn.LoginPrompt := False;
    conn.Open;
  except
    on E: Exception do
    begin
      conn.Free;
      conn := nil;
      RuntimeError(nativeName + '() failed: ' + E.Message);
      Exit;
    end;
  end;

  Result := True;
end;

// ==== Running a query ====

// Settings shared by every native that runs SQL.
function NewQuery(conn: TFDConnection): TFDQuery;
begin
  Result := TFDQuery.Create(nil);
  Result.Connection := conn;
  // Raw SQL: no FireDAC parameter/macro scanning, so bare ':' or '&'
  // outside string literals can't be misread as :params / &macros.
  // (sqlQueryParams turns parameters on: it needs :p0, :p1, ...)
  Result.ResourceOptions.ParamCreate := False;
  Result.ResourceOptions.MacroCreate := False;
  Result.ResourceOptions.MacroExpand := False;
  // Sent as it is, not prepared first.
  Result.ResourceOptions.DirectExecute := True;
  // Non-blocking: FireDAC executes on its internal thread and pumps messages
  // here, with input restricted to the Lox progress dialog (ProgressNatives),
  // whose Cancel aborts the statement.
  Result.ResourceOptions.CmdExecMode := amCancelDialog;
  // fmAll pulls the ENTIRE resultset inside the pumped Open, so the row loops
  // read from memory and never block on the network.
  Result.FetchOptions.Mode := fmAll;
  // Keeps what follows the first result set, for FinishBatch.
  Result.FetchOptions.AutoClose := False;
end;

// Runs the rest of a batch. SQL Server sends the results of a batch one at a
// time, and the error of a statement after the first only when its turn
// comes: without this it would pass unnoticed.
procedure FinishBatch(query: TFDQuery);
begin
  while query.Active do
    query.NextRecordSet;
end;

// A column's value for a script:
//   whole numbers, float, real   number, but text past 2^53
//   decimal, numeric, money      number, but text with more than 15 digits
//   bit                          boolean
//   date, time                   "2027-01-31", "10:00:00.123"
//   datetime, datetime2          "2027-01-31T10:00:00.123"
//   datetimeoffset               the same and its offset, "+10:00"
//   binary, varbinary, image     "0x00FF10"
//   anything else                text
// Text where a number would be rounded: an id must come back as it was.
function FieldToValue(f: TField): TValue;
const
  HEX : array[0..15] of Char = '0123456789ABCDEF';
  MAX_WHOLE = Int64(1) shl 53;

  function StampText(const t: TSQLTimeStamp): string;
  begin
    Result := Format('%.4d-%.2d-%.2dT%.2d:%.2d:%.2d.%.3d',
      [t.Year, t.Month, t.Day, t.Hour, t.Minute, t.Second, t.Fractions]);
  end;

  function OffsetText(const t: TSQLTimeStampOffset): string;
  const
    SIGN : array[Boolean] of string = ('+', '-');
  var
    local : TSQLTimeStamp;
  begin
    local.Year := t.Year;     local.Month := t.Month;     local.Day := t.Day;
    local.Hour := t.Hour;     local.Minute := t.Minute;   local.Second := t.Second;
    local.Fractions := t.Fractions;
    Result := StampText(local) + Format('%s%.2d:%.2d',
      [SIGN[(t.TimeZoneHour < 0) or (t.TimeZoneMinute < 0)], Abs(t.TimeZoneHour), Abs(t.TimeZoneMinute)]);
  end;

  function DecimalValue(const text: string): TValue;
  var
    digits, i : Integer;
    s : string;
  begin
    s := text;
    if Pos('.', s) > 0 then
      s := s.TrimRight(['0']).TrimRight(['.']);
    digits := 0;
    for i := 1 to Length(s) do
      if CharInSet(s[i], ['1'..'9']) or ((s[i] = '0') and (digits > 0)) then
        Inc(digits);
    if digits <= 15 then
      Result := CreateNumber(StrToFloat(s, TFormatSettings.Invariant))
    else
      Result := CreateStringValueW(s);
  end;

  function BytesText(const b: TBytes): string;
  var
    i : Integer;
  begin
    SetLength(Result, 2 + 2 * Length(b));
    Result[1] := '0';
    Result[2] := 'x';
    for i := 0 to High(b) do
    begin
      Result[3 + 2 * i] := HEX[b[i] shr 4];
      Result[4 + 2 * i] := HEX[b[i] and 15];
    end;
  end;

var
  whole : Int64;
begin
  if f.IsNull then
    Exit(CreateNilValue);
  case f.DataType of
    ftSmallint, ftInteger, ftWord, ftByte, ftShortint, ftLongWord, ftLargeint, ftAutoInc:
      begin
        whole := f.AsLargeInt;
        if (whole >= -MAX_WHOLE) and (whole <= MAX_WHOLE) then
          Result := CreateNumber(whole)
        else
          Result := CreateStringValueW(IntToStr(whole));
      end;
    ftFloat, ftSingle, ftExtended:
      Result := CreateNumber(f.AsFloat);
    ftBCD, ftFMTBcd, ftCurrency:
      Result := DecimalValue(BcdToStr(f.AsBCD, TFormatSettings.Invariant));
    ftBoolean:
      Result := CreateBoolean(f.AsBoolean);
    ftDate:
      Result := CreateStringValueW(Copy(StampText(f.AsSQLTimeStamp), 1, 10));
    ftTime:
      Result := CreateStringValueW(FormatDateTime('hh":"nn":"ss"."zzz', f.AsDateTime));
    ftDateTime, ftTimeStamp:
      Result := CreateStringValueW(StampText(f.AsSQLTimeStamp));
    ftTimeStampOffset:
      Result := CreateStringValueW(OffsetText(f.AsSQLTimeStampOffset));
    ftBytes, ftVarBytes, ftBlob:
      Result := CreateStringValueW(BytesText(f.AsBytes));
  else
    Result := CreateStringValueW(f.AsString);
  end;
end;

// The current row as a dictionary, left on the VM stack for the caller to
// pop: nothing else keeps it from the garbage collector.
function PushRow(query: TFDQuery): TValue;
var
  dict : pObjDictionary;
  i : Integer;
  keyVal, valVal : TValue;
begin
  dict := newDictionary(VM.MemTracker);
  Result := CreateObject(pObj(dict));
  pushStack(VM.Stack, Result);
  for i := 0 to query.FieldCount - 1 do
  begin
    keyVal := CreateStringValueW(query.Fields[i].FieldName);
    pushStack(VM.Stack, keyVal);
    valVal := FieldToValue(query.Fields[i]);
    pushStack(VM.Stack, valVal);
    DictSet(dict, keyVal, valVal, VM.MemTracker);
    Dec(VM.Stack.StackTop, 2);
  end;
end;

// Runs the query and returns the first result set as an array of row
// dictionaries; empty when nothing in the batch returns rows. Frees query.
function RunToArray(query: TFDQuery; const nativeName: string): TValue;
var
  arr : pObjArray;
  rowVal : TValue;
  baseDepth : NativeInt;
begin
  baseDepth := StackDepth;
  arr := newArray(VM.MemTracker);
  Result := CreateObject(pObj(arr));
  pushStack(VM.Stack, Result);
  try
    try
      if query.OpenOrExecute then
        while not query.Eof do
        begin
          rowVal := PushRow(query);
          EnsureArrayCapacity(arr, VM.MemTracker);
          arr^.Elements[arr^.Count] := rowVal;
          Inc(arr^.Count);
          Dec(VM.Stack.StackTop);
          query.Next;
        end;
      FinishBatch(query);
    finally
      query.Free;
    end;
  except
    on E: Exception do
    begin
      Result := CreateNilValue;
      RuntimeError(nativeName + '() failed: ' + E.Message);
    end;
  end;
  UnwindStackToDepth(baseDepth);
end;

function sqlConnectNative(argCount: integer; args: pValue): TValue;
var
  dict : pObjDictionary;
  classInfo : pNativeClassInfo;
  obj : pObjNativeObject;
  conn : TFDConnection;
begin
  if argCount <> 1 then
  begin
    RuntimeError('sqlConnect() takes 1 argument (config dictionary).');
    Exit(CreateNilValue);
  end;
  if not isDictionary(args[0]) then
  begin
    RuntimeError('sqlConnect() argument must be a dictionary.');
    Exit(CreateNilValue);
  end;

  dict := pObjDictionary(GetObject(args[0]));

  if not OpenConnectionFromConfig(dict, 'sqlConnect', conn) then
    Exit(CreateNilValue);

  classInfo := findNativeClass('SqlConnection');
  Assert(classInfo <> nil, 'SqlConnection class not registered');
  obj := newNativeObject(conn, classInfo, VM.MemTracker);
  Result := CreateObject(pObj(obj));
end;

function sqlCloseNative(argCount: integer; args: pValue): TValue;
var
  nativeObj : pObjNativeObject;
  conn : TFDConnection;
begin
  if argCount <> 1 then
  begin
    RuntimeError('sqlClose() takes 1 argument (connection).');
    Exit(CreateNilValue);
  end;
  if not isNativeObject(args[0]) then
  begin
    RuntimeError('sqlClose() argument must be a SQL connection.');
    Exit(CreateNilValue);
  end;
  nativeObj := pObjNativeObject(GetObject(args[0]));
  if nativeObj^.classInfo^.name <> 'SqlConnection' then
  begin
    RuntimeError('sqlClose() argument must be a SQL connection.');
    Exit(CreateNilValue);
  end;
  if nativeObj^.instance = nil then
  begin
    RuntimeError('sqlClose() connection has been released by the host.');
    Exit(CreateNilValue);
  end;
  conn := TFDConnection(nativeObj^.instance);
  if conn.Connected then
    conn.Close;
  Result := CreateNilValue;
end;

function sqlQueryNative(argCount: integer; args: pValue): TValue;
var
  nativeObj : pObjNativeObject;
  conn : TFDConnection;
  query : TFDQuery;
begin
  if argCount <> 2 then
  begin
    RuntimeError('sqlQuery() takes 2 arguments (connection, sql string).');
    Exit(CreateNilValue);
  end;
  if not isNativeObject(args[0]) then
  begin
    RuntimeError('sqlQuery() first argument must be a SQL connection.');
    Exit(CreateNilValue);
  end;
  nativeObj := pObjNativeObject(GetObject(args[0]));
  if nativeObj^.classInfo^.name <> 'SqlConnection' then
  begin
    RuntimeError('sqlQuery() first argument must be a SQL connection.');
    Exit(CreateNilValue);
  end;
  if nativeObj^.instance = nil then
  begin
    RuntimeError('sqlQuery() connection has been released by the host.');
    Exit(CreateNilValue);
  end;
  if not isString(args[1]) then
  begin
    RuntimeError('sqlQuery() second argument must be a string.');
    Exit(CreateNilValue);
  end;

  conn := TFDConnection(nativeObj^.instance);
  if not conn.Connected then
  begin
    RuntimeError('sqlQuery() connection is not open.');
    Exit(CreateNilValue);
  end;

  query := NewQuery(conn);
  query.SQL.Text := AsWideString(args[1]);
  Result := RunToArray(query, 'sqlQuery');
end;

// sqlQueryParams(connection, sql, params) -> array of rows
// params[0] is :p0 in the SQL, params[1] is :p1, and so on. A whole number is
// sent as bigint, so that it can be used in TOP and OFFSET and compared with
// an id exactly; :p0 / 2 then divides as whole numbers do. Other numbers are
// float. nil is sent as a null nvarchar, which SQL Server converts to any
// type but binary (use cast(:p0 as varbinary(max)) there).
function sqlQueryParamsNative(argCount: integer; args: pValue): TValue;
var
  nativeObj : pObjNativeObject;
  conn : TFDConnection;
  query : TFDQuery;
  params : pObjArray;
  p : Integer;
  paramVal : TValue;
  sqlParam : TFDParam;
  text : string;
begin
  if argCount <> 3 then
  begin
    RuntimeError('sqlQueryParams() takes 3 arguments (connection, sql, params array).');
    Exit(CreateNilValue);
  end;
  if not isNativeObject(args[0]) then
  begin
    RuntimeError('sqlQueryParams() first argument must be a SQL connection.');
    Exit(CreateNilValue);
  end;
  nativeObj := pObjNativeObject(GetObject(args[0]));
  if nativeObj^.classInfo^.name <> 'SqlConnection' then
  begin
    RuntimeError('sqlQueryParams() first argument must be a SQL connection.');
    Exit(CreateNilValue);
  end;
  if nativeObj^.instance = nil then
  begin
    RuntimeError('sqlQueryParams() connection has been released by the host.');
    Exit(CreateNilValue);
  end;
  if not isString(args[1]) then
  begin
    RuntimeError('sqlQueryParams() second argument must be a SQL string.');
    Exit(CreateNilValue);
  end;
  if not isArray(args[2]) then
  begin
    RuntimeError('sqlQueryParams() third argument must be a params array.');
    Exit(CreateNilValue);
  end;

  conn := TFDConnection(nativeObj^.instance);
  if not conn.Connected then
  begin
    RuntimeError('sqlQueryParams() connection is not open.');
    Exit(CreateNilValue);
  end;

  params := pObjArray(GetObject(args[2]));
  query := NewQuery(conn);
  try
    query.ResourceOptions.ParamCreate := True;
    query.ResourceOptions.ParamExpand := True;
    query.SQL.Text := AsWideString(args[1]);

    for p := 0 to params^.Count - 1 do
    begin
      paramVal := params^.Elements[p];
      sqlParam := query.ParamByName('p' + IntToStr(p));
      if isNumber(paramVal) then
      begin
        if (Abs(GetNumber(paramVal)) <= Int64(1) shl 53) and (Frac(GetNumber(paramVal)) = 0) then
          sqlParam.AsLargeInt := Trunc(GetNumber(paramVal))
        else
          sqlParam.AsFloat := GetNumber(paramVal);
      end
      else if isBoolean(paramVal) then
        sqlParam.AsBoolean := GetBoolean(paramVal)
      else if isNill(paramVal) then
      begin
        sqlParam.DataType := ftWideString;
        sqlParam.Clear;
      end
      else if isString(paramVal) then
      begin
        text := AsWideString(paramVal);
        if Length(text) <= 4000 then
          sqlParam.AsWideString := text
        else
          sqlParam.AsWideMemo := text;      // nvarchar(max)
      end
      else
      begin
        query.Free;
        RuntimeError('sqlQueryParams() parameter ' + IntToStr(p) + ' must be a string, number, boolean, or nil.');
        Exit(CreateNilValue);
      end;
    end;
  except
    on E: Exception do
    begin
      query.Free;
      RuntimeError('sqlQueryParams() failed: ' + E.Message);
      Exit(CreateNilValue);
    end;
  end;
  Result := RunToArray(query, 'sqlQueryParams');
end;

// ==== sqlExec: non-blocking statement execution (PoC) ====
//
// Runs a statement with FireDAC CmdExecMode=amCancelDialog: FireDAC executes
// the command on an internal thread and pumps messages on this (the VM/VCL)
// thread until it finishes. Input is restricted to the Lox progress dialog
// (ProgressNatives registers it as FireDAC's async dialog service), whose
// Cancel button / Escape aborts the statement via the executor's AbortJob.
// The Lox script stays fully synchronous.
//
// Returns a dictionary:
//   [ "error": nil|string, "cancelled": bool, "rowsAffected": n, "elapsedMs": n ]
// SQL failures come back in .error (lenient) rather than as Lox runtime
// errors, so a migration-style script can log, roll back, and abort itself.
// A user cancel sets both .error and .cancelled=true.

function sqlExecNative(argCount: integer; args: pValue): TValue;
var
  nativeObj : pObjNativeObject;
  conn : TFDConnection;
  sql : string;
  dict : pObjDictionary;
  rows : Integer;
  errMsg : string;
  cancelled : Boolean;
  sw : TStopwatch;
  query : TFDQuery;
begin
  if argCount <> 2 then
  begin
    RuntimeError('sqlExec() takes 2 arguments (connection, sql string).');
    Exit(CreateNilValue);
  end;
  if not isNativeObject(args[0]) then
  begin
    RuntimeError('sqlExec() first argument must be a SQL connection.');
    Exit(CreateNilValue);
  end;
  nativeObj := pObjNativeObject(GetObject(args[0]));
  if nativeObj^.classInfo^.name <> 'SqlConnection' then
  begin
    RuntimeError('sqlExec() first argument must be a SQL connection.');
    Exit(CreateNilValue);
  end;
  if nativeObj^.instance = nil then
  begin
    RuntimeError('sqlExec() connection has been released by the host.');
    Exit(CreateNilValue);
  end;
  if not isString(args[1]) then
  begin
    RuntimeError('sqlExec() second argument must be a string.');
    Exit(CreateNilValue);
  end;

  conn := TFDConnection(nativeObj^.instance);
  if not conn.Connected then
  begin
    RuntimeError('sqlExec() connection is not open.');
    Exit(CreateNilValue);
  end;

  sql := AsWideString(args[1]);

  rows := 0;
  errMsg := '';
  cancelled := False;
  sw := TStopwatch.StartNew;
  query := NewQuery(conn);
  try
    try
      query.SQL.Text := sql;
      query.OpenOrExecute;
      rows := query.RowsAffected;
      FinishBatch(query);
    except
      // A user abort surfaces as EAbort: the executor maps an ekCmdAborted
      // engine exception in the aborted state to Abort (FireDAC.Stan.Async).
      on E: EAbort do
      begin
        cancelled := True;
        errMsg := 'Cancelled by user.';
      end;
      on E: Exception do
        errMsg := E.Message;
    end;
  finally
    sw.Stop;
    query.Free;
  end;

  // Build the result dict, protecting every intermediate from GC
  dict := newDictionary(VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(dict)));

  if errMsg = '' then
    DictSetStr(dict, 'error', CreateNilValue)
  else
    DictSetStr(dict, 'error', CreateStringValueW(errMsg));
  DictSetStr(dict, 'cancelled', CreateBoolean(cancelled));
  DictSetStr(dict, 'rowsAffected', CreateNumber(rows));
  DictSetStr(dict, 'elapsedMs', CreateNumber(sw.ElapsedMilliseconds));

  Dec(VM.Stack.StackTop); // pop dict
  Result := CreateObject(pObj(dict));
end;

// ==== sqlEach: streaming query with managed connection ====
//
// sqlEach(config, sql, callback) — opens a connection from the config dict,
// runs the SELECT, invokes callback(row) once per row, then closes and frees
// the connection in a finally block. The callback receives a fresh dictionary
// per row (same shape as sqlQuery).
//
// Error contract (two modes only):
//   * Success OR user cancel → returns dict { cancelled, rowsProcessed, elapsedMs }
//   * Everything else (SQL error, network drop, OOM, callback runtime error)
//     → raises a Lox runtime error after the connection has been cleaned up.
// The dict is never a channel for real failures — those are always raised,
// symmetric with runtime errors inside the callback.
function sqlEachNative(argCount: integer; args: pValue): TValue;
var
  dict, resultDict : pObjDictionary;
  conn : TFDConnection;
  query : TFDQuery;
  sql : string;
  callback : TValue;
  callArgs : array[0..0] of TValue;
  callRes : TInterpretResult;
  ret : TValue;
  rows : Integer;
  errMsg : string;
  cancelled, callbackFailed : Boolean;
  sw : TStopwatch;
  baseDepth : NativeInt;
begin
  if argCount <> 3 then
  begin
    RuntimeError('sqlEach() takes 3 arguments (config, sql string, callback).');
    Exit(CreateNilValue);
  end;
  if not isDictionary(args[0]) then
  begin
    RuntimeError('sqlEach() first argument must be a config dictionary.');
    Exit(CreateNilValue);
  end;
  if not isString(args[1]) then
  begin
    RuntimeError('sqlEach() second argument must be a SQL string.');
    Exit(CreateNilValue);
  end;
  if not isClosure(args[2]) then
  begin
    RuntimeError('sqlEach() third argument must be a callback function.');
    Exit(CreateNilValue);
  end;
  if not TakesArgs(args[2], 1, 'sqlEach() callback') then Exit(CreateNilValue);

  dict := pObjDictionary(GetObject(args[0]));
  sql := AsWideString(args[1]);
  callback := args[2];

  if not OpenConnectionFromConfig(dict, 'sqlEach', conn) then
    Exit(CreateNilValue);

  rows := 0;
  errMsg := '';
  cancelled := False;
  callbackFailed := False;
  baseDepth := StackDepth;
  sw := TStopwatch.StartNew;
  // Two-mode error contract:
  //   * EAbort (user cancel) -> return dict with cancelled=true (soft outcome)
  //   * Any other exception -> propagate as a Lox runtime error after cleanup,
  //     symmetric with a runtime error inside the callback.
  // Only SUCCESS or USER CANCEL returns a dict; every real failure raises.
  try
    try
      query := NewQuery(conn);
      try
        query.SQL.Text := sql;
        if query.OpenOrExecute then
          while (not query.Eof) and (not callbackFailed) do
          begin
            callArgs[0] := PushRow(query);
            callRes := InvokeCallback(callback, callArgs, ret);
            Dec(VM.Stack.StackTop); // pop the row (callback done with it)
            if callRes.code <> INTERPRET_OK then
            begin
              callbackFailed := True;
              Break;
            end;

            Inc(rows);
            query.Next;
          end;
        if not callbackFailed then
          FinishBatch(query);
      finally
        query.Free;
      end;
    finally
      // Guaranteed connection cleanup, also when Close fails on a connection
      // that has dropped: that must not hide the first error.
      try
        conn.Close;
      except
      end;
      conn.Free;
    end;
  except
    // abort(), and errors a script may not catch, go straight on.
    on ELoxHalt do
      raise;
    on ELoxRuntimeError do
      raise;
    // EAbort: user pressed Cancel on the progress dialog (FireDAC maps the
    // aborted state to Abort in FireDAC.Stan.Async).
    on E: EAbort do
      cancelled := True;
    // Everything else is a real failure — snapshot the message and surface
    // it as a Lox runtime error below (after cleanup + stack unwind).
    on E: Exception do
      errMsg := E.Message;
  end;
  sw.Stop;

  // Defensive: an exception may have left partial row-build state on stack.
  UnwindStackToDepth(baseDepth);

  // Callback errored — runtime error state already set by InvokeCallback.
  // Skip the result dict; the calling frame will unwind on the error.
  if callbackFailed then
    Exit(CreateNilValue);

  // Non-cancel Delphi exception — raise as a Lox runtime error. Do NOT
  // launder catastrophic failures (SQL errors, network drops, OOM, AV)
  // into a return value the caller may forget to check.
  if errMsg <> '' then
  begin
    RuntimeError('sqlEach() failed: ' + errMsg);
    Exit(CreateNilValue);
  end;

  // Success or user cancel — build the result dict, GC-protected.
  resultDict := newDictionary(VM.MemTracker);
  pushStack(VM.Stack, CreateObject(pObj(resultDict)));

  DictSetStr(resultDict, 'cancelled', CreateBoolean(cancelled));
  DictSetStr(resultDict, 'rowsProcessed', CreateNumber(rows));
  DictSetStr(resultDict, 'elapsedMs', CreateNumber(sw.ElapsedMilliseconds));

  Dec(VM.Stack.StackTop); // pop resultDict
  Result := CreateObject(pObj(resultDict));
end;

procedure RegisterSqlNatives;
var
  sqlMethods : array of TNativeMethod;
begin
  SetLength(sqlMethods, 0);
  registerNativeClass('SqlConnection', sqlMethods, SQL_Destroy);
  defineNative('sqlConnect', sqlConnectNative, 1);
  defineNative('sqlExec', sqlExecNative, 2);
  defineNative('sqlQuery', sqlQueryNative, 2);
  defineNative('sqlQueryParams', sqlQueryParamsNative, 3);
  defineNative('sqlEach', sqlEachNative, 3);
  defineNative('sqlClose', sqlCloseNative, 1);
end;

initialization
  RegisterNativeModule(RegisterSqlNatives);

end.
