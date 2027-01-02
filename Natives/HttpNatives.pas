unit HttpNatives;

// ============================================================
// httpRequest(options) -> response dictionary
//
// One blocking HTTP(S) request through Delphi's THTTPClient (WinHTTP on
// Windows: system proxy settings, Windows certificate checks).
//
// options (a dictionary; only "url" is required):
//   "url"             http:// or https:// URL
//   "method"          "GET" (default), "POST", "PUT", "DELETE", ...
//   "headers"         dictionary of header name -> value (strings, with no
//                     line breaks)
//   "body"            string sent as-is (its UTF-8 bytes); default none
//   "timeoutMs"       longest wait for the connection, for the response to
//                     start, and then for more of it; default 30000. A long
//                     download that keeps arriving is not cut off.
//   "followRedirects" true (default) or false
//
// response:
//   "status"      e.g. 200, 404
//   "statusText"  e.g. "OK", "Not Found"
//   "ok"          true for 2xx
//   "headers"     dictionary, lowercase names; repeated headers joined ", "
//   "body"        the body. Text (see bodyIsText) is UTF-8: a body in
//                 another charset (charset=iso-8859-1, ...) is converted,
//                 and a byte order mark is removed.
//                 Anything else is the raw bytes, unchanged.
//   "bodyIsText"  true for text/*, JSON, XML, JavaScript and form bodies
//
// An HTTP error status is a normal response, not an error. A request that
// gets no response (bad URL, DNS failure, refused connection, timeout,
// TLS failure) raises a runtime error, which pcall/tryCatch catch.
//
// httpStart(options) -> handle
// The same request without blocking: collect it with ioPoll(handle)
// (IoNatives). A request that gets no response comes back as
// ["ok": false, "status": 0, "error": message] instead of raising.
// ============================================================

interface

procedure RegisterHttpNatives;

implementation

uses
  System.SysUtils, System.Math, System.Classes, System.Types, System.Net.HttpClient, System.Net.URLClient,
  System.Generics.Collections, Suto, NativeRegistry, IoNatives;

const
  DEFAULT_TIMEOUT_MS = 30000;

// dict[key] for a string key; False when absent.
function DictGetStr(dict: pObjDictionary; const key: AnsiString; out v: TValue): Boolean;
begin
  Result := DictGet(dict, CreateStringValue(key), v);
end;

// dict[key] := val with GC safety: val stays rooted while the key string is
// allocated.
procedure DictSetStr(dict: pObjDictionary; const key: AnsiString; const val: TValue);
var
  k: TValue;
begin
  pushStack(VM.Stack, val);
  k := CreateStringValue(key);
  pushStack(VM.Stack, k);
  DictSet(dict, k, val, VM.MemTracker);
  Dec(VM.Stack.StackTop, 2);
end;

function IsTextMime(const contentType: string): Boolean;
var
  mime: string;
  p: Integer;
begin
  mime := LowerCase(Trim(contentType));
  p := Pos(';', mime);
  if p > 0 then
    mime := Trim(Copy(mime, 1, p - 1));
  Result := mime.StartsWith('text/') or
    (mime = 'application/json') or (mime = 'application/xml') or
    (mime = 'application/javascript') or (mime = 'application/ecmascript') or
    (mime = 'application/x-www-form-urlencoded') or
    mime.EndsWith('+json') or mime.EndsWith('+xml');
end;

function CharsetOf(const contentType: string): string;
var
  lower: string;
  p, e: Integer;
begin
  Result := '';
  lower := LowerCase(contentType);
  p := Pos('charset=', lower);
  if p = 0 then
    Exit;
  Result := Copy(contentType, p + 8, MaxInt);
  e := Pos(';', Result);
  if e > 0 then
    Result := Copy(Result, 1, e - 1);
  Result := Trim(Result).DeQuotedString('"');
end;

// Body bytes -> Suto string bytes. Text in a charset other than UTF-8 is
// converted to UTF-8; everything else is passed through unchanged.
function BodyToSuto(const bytes: TBytes; isText: Boolean; const charset: string): AnsiString;
var
  enc: TEncoding;
  cs, s: string;
begin
  cs := LowerCase(charset);
  if isText and (cs <> '') and (cs <> 'utf-8') and (cs <> 'utf8') and
     (cs <> 'us-ascii') and (Length(bytes) > 0) then
  begin
    enc := nil;
    try
      enc := TEncoding.GetEncoding(charset);
    except
      enc := nil;     // unknown charset: keep the bytes
    end;
    if enc <> nil then
    try
      s := enc.GetString(bytes);
      if (s <> '') and (s[1] = #$FEFF) then
        Delete(s, 1, 1);
      Exit(WideToUtf8(s));
    finally
      enc.Free;
    end;
  end;
  if Length(bytes) = 0 then
    Exit('');
  SetString(Result, PAnsiChar(@bytes[0]), Length(bytes));
  if isText and (Copy(Result, 1, 3) = AnsiString(#$EF#$BB#$BF)) then
    Delete(Result, 1, 3);
end;

function OptString(opts: pObjDictionary; const key: AnsiString; const def: string;
  out s: string): Boolean;
var
  v: TValue;
begin
  Result := True;
  s := def;
  if not DictGetStr(opts, key, v) or isNill(v) then
    Exit;
  if not isString(v) then
  begin
    RuntimeError('httpRequest(): "' + string(key) + '" must be a string.');
    Exit(False);
  end;
  s := AsWideString(v);
end;

// ---- One request: options parsed on the VM thread, executed by
// THTTPClient's worker, collected back on the VM thread. Used by both the
// blocking httpRequest and httpStart / ioPoll. ----

type
  THttpCall = class(TIoOp)
  private
    FMethod, FUrl: string;
    FTimeoutMs: Integer;
    FFollow: Boolean;
    FHeaders: TNetHeaders;
    FBody: TBytes;
    FHasBody: Boolean;
    FClient: THTTPClient;
    FSink, FSource: TBytesStream;
    FRequest: IHTTPRequest;
    FAr: IAsyncResult;
    FDeadline: UInt64;          // the worker moves it on as data arrives
    procedure ReceiveData(const Sender: TObject; AContentLength, AReadCount: Int64;
      var AAbort: Boolean);
  public
    destructor Destroy; override;
    // Starts the request on THTTPClient's worker. False (with err) if it
    // could not even start.
    function Start(out err: string): Boolean;
    // After Ready: the response dictionary, or False with an error message
    // (no response, or past the deadline: the request is then cancelled).
    function Collect(out resp: TValue; out err: string): Boolean;
    function Ready: Boolean; override;
    function MsUntilDeadline: Int64; override;
    function Finish: TValue; override;
    procedure Cancel; override;
    function CanFree: Boolean; override;
  end;

destructor THttpCall.Destroy;
begin
  FAr := nil;
  FRequest := nil;
  FClient.Free;
  FSink.Free;
  FSource.Free;
  inherited;
end;

// On the request's worker thread.
procedure THttpCall.ReceiveData(const Sender: TObject; AContentLength, AReadCount: Int64;
  var AAbort: Boolean);
begin
  FDeadline := TThread.GetTickCount64 + UInt64(FTimeoutMs);
end;

function THttpCall.Start(out err: string): Boolean;
begin
  Result := False;
  err := '';
  try
    FSink := TBytesStream.Create;
    FClient := THTTPClient.Create;
    FClient.HandleRedirects := FFollow;
    FClient.MaxRedirects := 10;
    FClient.ConnectionTimeout := FTimeoutMs;
    FClient.SendTimeout := FTimeoutMs;
    FClient.ResponseTimeout := FTimeoutMs;
    FClient.OnReceiveData := ReceiveData;       // before GetRequest, which copies it
    FClient.UserAgent := 'Suto';
    FClient.AutomaticDecompression := [THTTPCompressionMethod.Any];
    if FHasBody then
      FSource := TBytesStream.Create(FBody);
    FRequest := FClient.GetRequest(FMethod, TURI.Create(FUrl));
    if FSource <> nil then
      FRequest.SourceStream := FSource;
    // WinHTTP doesn't apply the receive timeout to the wait for response
    // headers (a server that accepts and then says nothing hangs for as
    // long as it likes), so the deadline is enforced by the caller: Ready
    // turns true at FDeadline and Collect then cancels the request.
    FDeadline := TThread.GetTickCount64 + UInt64(FTimeoutMs);
    FAr := FClient.BeginExecute(FRequest, FSink, FHeaders);
    Result := True;
  except
    on E: Exception do
      err := FMethod + ' ' + FUrl + ' failed: ' + E.Message;
  end;
end;

function THttpCall.Ready: Boolean;
begin
  Result := (FAr = nil) or FAr.IsCompleted or (TThread.GetTickCount64 >= FDeadline);
end;

function THttpCall.MsUntilDeadline: Int64;
var
  now: UInt64;
begin
  now := TThread.GetTickCount64;
  if now >= FDeadline then
    Result := 0
  else
    Result := Int64(FDeadline - now);
end;

procedure THttpCall.Cancel;
begin
  if (FAr <> nil) and not FAr.IsCompleted then
    FAr.Cancel;
end;

function THttpCall.CanFree: Boolean;
begin
  Result := (FAr = nil) or FAr.IsCompleted;
end;

function THttpCall.Collect(out resp: TValue; out err: string): Boolean;
var
  response: IHTTPResponse;
  hdr: TNameValuePair;
  bodyBytes: TBytes;
  name, existing, s: string;
  merged: TDictionary<string, string>;
  order: TStringList;
  d, respHeaders: pObjDictionary;
  v: TValue;
  i: Integer;
begin
  Result := False;
  resp := CreateNilValue;
  err := '';
  if FAr = nil then
  begin
    err := FMethod + ' ' + FUrl + ' failed: the request never started.';
    Exit;
  end;
  if not FAr.IsCompleted then
  begin
    FAr.Cancel;
    err := FMethod + ' ' + FUrl + ' failed: timed out after ' + IntToStr(FTimeoutMs) + ' ms.';
    Exit;
  end;
  try
    response := THTTPClient.EndAsyncHTTP(FAr);
  except
    on E: Exception do
    begin
      err := FMethod + ' ' + FUrl + ' failed: ' + E.Message;
      Exit;
    end;
  end;

  // Response headers: lowercase names, repeats joined with ", ".
  merged := TDictionary<string, string>.Create;
  order := TStringList.Create;
  try
    for hdr in response.Headers do
    begin
      name := LowerCase(hdr.Name);
      if merged.TryGetValue(name, existing) then
        merged[name] := existing + ', ' + hdr.Value
      else
      begin
        merged.Add(name, hdr.Value);
        order.Add(name);
      end;
    end;

    bodyBytes := Copy(FSink.Bytes, 0, FSink.Size);
    s := response.HeaderValue['Content-Type'];

    d := newDictionary(VM.MemTracker);
    resp := CreateObject(pObj(d));
    pushStack(VM.Stack, resp);                       // root while filling
    DictSetStr(d, 'status', CreateNumber(response.StatusCode));
    DictSetStr(d, 'statusText', CreateStringValueW(response.StatusText));
    DictSetStr(d, 'ok', CreateBoolean((response.StatusCode >= 200) and (response.StatusCode < 300)));
    DictSetStr(d, 'bodyIsText', CreateBoolean(IsTextMime(s)));
    DictSetStr(d, 'body', CreateStringValue(BodyToSuto(bodyBytes, IsTextMime(s), CharsetOf(s))));

    respHeaders := newDictionary(VM.MemTracker);
    v := CreateObject(pObj(respHeaders));
    DictSetStr(d, 'headers', v);                     // rooted through d now
    for i := 0 to order.Count - 1 do
      DictSetStr(respHeaders, WideToUtf8(order[i]), CreateStringValueW(merged[order[i]]));
    Dec(VM.Stack.StackTop);
  finally
    order.Free;
    merged.Free;
  end;
  Result := True;
end;

function THttpCall.Finish: TValue;
var
  err: string;
begin
  if not Collect(Result, err) then
    Result := IoErrorResult(err);
end;

// Reads the options dictionary (VM thread) into a new, not yet started
// call. nil, with a runtime error, when an option is wrong. fn names the
// native in messages.
function ParseHttpOptions(const arg: TValue; const fn: string): THttpCall;
var
  opts, hdrDict: pObjDictionary;
  v: TValue;
  url, method, name, value: string;
  timeoutMs, i, n: Integer;
  follow: Boolean;
  headers: TNetHeaders;
  rawBody: AnsiString;
  call: THttpCall;
begin
  Result := nil;
  if not isDictionary(arg) then
  begin
    RuntimeError(fn + '() takes a dictionary of options (at least "url").');
    Exit;
  end;
  opts := pObjDictionary(GetObject(arg));

  if not OptString(opts, 'url', '', url) then Exit;
  if url = '' then
  begin
    RuntimeError(fn + '(): "url" is required.');
    Exit;
  end;
  if not (url.ToLower.StartsWith('http://') or url.ToLower.StartsWith('https://')) then
  begin
    RuntimeError(fn + '(): "url" must start with http:// or https://, got "' + url + '".');
    Exit;
  end;
  if not OptString(opts, 'method', 'GET', method) then Exit;
  method := UpperCase(Trim(method));
  if method = '' then
    method := 'GET';

  timeoutMs := DEFAULT_TIMEOUT_MS;
  if DictGetStr(opts, 'timeoutMs', v) and not isNill(v) then
  begin
    if not isNumber(v) or IsNan(GetNumber(v)) or (GetNumber(v) < 1) then
    begin
      RuntimeError(fn + '(): "timeoutMs" must be a positive number.');
      Exit;
    end;
    timeoutMs := AsInteger(v);
  end;

  follow := True;
  if DictGetStr(opts, 'followRedirects', v) and not isNill(v) then
  begin
    if not isBoolean(v) then
    begin
      RuntimeError(fn + '(): "followRedirects" must be true or false.');
      Exit;
    end;
    follow := GetBoolean(v);
  end;

  // Request headers.
  SetLength(headers, 0);
  if DictGetStr(opts, 'headers', v) and not isNill(v) then
  begin
    if not isDictionary(v) then
    begin
      RuntimeError(fn + '(): "headers" must be a dictionary of name -> value.');
      Exit;
    end;
    hdrDict := pObjDictionary(GetObject(v));
    for i := 0 to hdrDict^.Capacity - 1 do
      if hdrDict^.Entries[i].occupied and not hdrDict^.Entries[i].tombstone then
      begin
        if not isString(hdrDict^.Entries[i].key) or not isString(hdrDict^.Entries[i].value) then
        begin
          RuntimeError(fn + '(): header names and values must be strings.');
          Exit;
        end;
        name := AsWideString(hdrDict^.Entries[i].key);
        value := AsWideString(hdrDict^.Entries[i].value);
        // A line break would end the header and start another.
        if (name = '') or (name.IndexOfAny([':', #13, #10, #0]) >= 0) then
        begin
          RuntimeError(fn + '(): a header name must not be empty or contain a colon, a line break or a NUL.');
          Exit;
        end;
        if value.IndexOfAny([#13, #10, #0]) >= 0 then
        begin
          RuntimeError(fn + '(): the value of header "' + name + '" contains a line break or a NUL.');
          Exit;
        end;
        n := Length(headers);        SetLength(headers, n + 1);
        headers[n] := TNameValuePair.Create(name, value);
      end;
  end;

  call := THttpCall.Create;
  call.FMethod := method;
  call.FUrl := url;
  call.FTimeoutMs := timeoutMs;
  call.FFollow := follow;
  call.FHeaders := headers;
  if DictGetStr(opts, 'body', v) and not isNill(v) then
  begin
    if not isString(v) then
    begin
      call.Free;
      RuntimeError(fn + '(): "body" must be a string.');
      Exit;
    end;
    rawBody := AsAnsiString(v);
    SetLength(call.FBody, Length(rawBody));
    if Length(rawBody) > 0 then
      Move(rawBody[1], call.FBody[0], Length(rawBody));
    call.FHasBody := True;
  end;
  Result := call;
end;

// httpRequest(options) -> response. Blocks until the response arrives.
function httpRequestNative(argCount: integer; args: pValue): TValue;
var
  call: THttpCall;
  err: string;
  deadline: UInt64;
begin
  Result := CreateNilValue;
  call := ParseHttpOptions(args[0], 'httpRequest');
  if call = nil then Exit;
  try
    if not call.Start(err) then
    begin
      RuntimeError('httpRequest(): ' + err);
      Exit;
    end;
    while not call.Ready do
      Sleep(1);
    if not call.Collect(Result, err) then
    begin
      Result := CreateNilValue;
      RuntimeError('httpRequest(): ' + err);
    end;
  finally
    // A cancelled request's worker writes into the call's streams: wait for
    // it to stop before freeing. If it never does, leak rather than free
    // under it.
    deadline := TThread.GetTickCount64 + 5000;
    while not call.CanFree and (TThread.GetTickCount64 < deadline) do
      Sleep(1);
    if call.CanFree then
      call.Free;
  end;
end;

// httpStart(options) -> handle
// Starts the same request as httpRequest(options) and returns at once.
// Collect the response with ioPoll(handle): nil while the request runs,
// then the response dictionary. A request that gets no response (bad host,
// refused connection, timeout, TLS failure) gives ["ok": false,
// "status": 0, "error": message] instead of raising. Wrong options still
// raise straight away. lib/scheduler.lox's await(handle) and
// lib/http.lox's getAsync(url) build on this.
function httpStartNative(argCount: integer; args: pValue): TValue;
var
  call: THttpCall;
  err: string;
begin
  Result := CreateNilValue;
  call := ParseHttpOptions(args[0], 'httpStart');
  if call = nil then Exit;
  if not call.Start(err) then
  begin
    // Nothing was started, so there is no worker to wait for.
    call.Free;
    RuntimeError('httpStart(): ' + err);
    Exit;
  end;
  Result := AddIoOp(call);
end;

procedure RegisterHttpNatives;
begin
  defineNative('httpRequest', httpRequestNative, 1);
  defineNative('httpStart', httpStartNative, 1);
end;

initialization
  RegisterNativeModule(RegisterHttpNatives);

end.
