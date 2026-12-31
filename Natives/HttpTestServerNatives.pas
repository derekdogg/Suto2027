unit HttpTestServerNatives;

// ============================================================
// testHttpServerStart() -> port
//
// A small HTTP server on 127.0.0.1 for the HTTP tests, so they never touch
// the network. Started on first call (on a free port the OS picks) and
// stopped when the program ends. It runs on Indy's own threads and never
// calls into the VM. Linked by SutoCli and the headless test hosts
// (TryRepro, EventRepro); nothing listens until a script calls it.
//
// Routes:
//   /echo[...]          JSON: method, path, query, headers (lowercase names),
//                       body (as text), bodyLength
//   /status/NNN         that status, body "status NNN"
//   /redirect/N         302 to /redirect/N-1; /redirect/0 is /echo
//   /slow/MS            waits MS milliseconds, then "slow"
//   /bytes/N            N bytes 0,1,2..255,0,.. as application/octet-stream
//   /latin1             "café" in ISO-8859-1, charset=iso-8859-1
//   /utf8               "é漢😀" in UTF-8, charset=utf-8
//   /json               a fixed JSON document, application/json
//   /headers-out        response headers X-Test: one, X-Multi: a and b
//   anything else       404
// ============================================================

interface

procedure RegisterHttpTestServerNatives;

implementation

uses
  System.SysUtils, System.Classes, System.JSON, IdContext, IdCustomHTTPServer,
  IdHTTPServer, IdGlobal, IdHeaderList, IdSocketHandle, Suto, NativeRegistry;

type
  TTestServer = class
  private
    FServer: TIdHTTPServer;
    procedure HandleGet(AContext: TIdContext; ARequestInfo: TIdHTTPRequestInfo;
      AResponseInfo: TIdHTTPResponseInfo);
    procedure CreatePostStream(AContext: TIdContext; AHeaders: TIdHeaderList;
      var VPostStream: TStream);
  public
    Port: Integer;
    constructor Create;
    destructor Destroy; override;
  end;

var
  Server: TTestServer = nil;

constructor TTestServer.Create;
var
  b: TIdSocketHandle;
begin
  FServer := TIdHTTPServer.Create(nil);
  FServer.OnCommandGet := HandleGet;
  FServer.OnCommandOther := HandleGet;      // POST/PUT/DELETE/... too
  FServer.OnCreatePostStream := CreatePostStream;
  FServer.ParseParams := False;
  FServer.KeepAlive := False;
  b := FServer.Bindings.Add;
  b.IP := '127.0.0.1';
  b.Port := 0;                              // the OS picks a free port
  FServer.Active := True;
  Port := FServer.Bindings[0].Port;
end;

destructor TTestServer.Destroy;
begin
  FServer.Active := False;
  FServer.Free;
  inherited;
end;

procedure TTestServer.CreatePostStream(AContext: TIdContext; AHeaders: TIdHeaderList;
  var VPostStream: TStream);
begin
  VPostStream := TMemoryStream.Create;      // always keep the raw body
end;

function BytesStream(const b: TBytes): TMemoryStream;
begin
  Result := TMemoryStream.Create;
  if Length(b) > 0 then
    Result.WriteBuffer(b[0], Length(b));
  Result.Position := 0;
end;

procedure TTestServer.HandleGet(AContext: TIdContext; ARequestInfo: TIdHTTPRequestInfo;
  AResponseInfo: TIdHTTPResponseInfo);
var
  path, rest, line: string;
  n, i, p: Integer;
  obj, hdrs: TJSONObject;
  body: TBytes;
begin
  path := ARequestInfo.Document;
  AResponseInfo.ContentType := 'text/plain';
  AResponseInfo.CharSet := 'utf-8';

  if path.StartsWith('/echo') then
  begin
    SetLength(body, 0);
    if (ARequestInfo.PostStream <> nil) and (ARequestInfo.PostStream.Size > 0) then
    begin
      SetLength(body, ARequestInfo.PostStream.Size);
      ARequestInfo.PostStream.Position := 0;
      ARequestInfo.PostStream.ReadBuffer(body[0], Length(body));
    end;
    // Indy moves a form-urlencoded body into FormParams.
    if (Length(body) = 0) and (ARequestInfo.FormParams <> '') then
      body := TEncoding.UTF8.GetBytes(ARequestInfo.FormParams);
    obj := TJSONObject.Create;
    try
      obj.AddPair('method', ARequestInfo.Command);
      obj.AddPair('path', path);
      obj.AddPair('query', ARequestInfo.QueryParams);
      hdrs := TJSONObject.Create;
      for i := 0 to ARequestInfo.RawHeaders.Count - 1 do
      begin
        line := ARequestInfo.RawHeaders[i];
        p := Pos(':', line);
        if p > 0 then
          hdrs.AddPair(LowerCase(Trim(Copy(line, 1, p - 1))), Trim(Copy(line, p + 1, MaxInt)));
      end;
      obj.AddPair('headers', hdrs);
      obj.AddPair('body', TEncoding.UTF8.GetString(body));
      obj.AddPair('bodyLength', TJSONNumber.Create(Length(body)));
      AResponseInfo.ContentType := 'application/json';
      AResponseInfo.ContentStream := BytesStream(TEncoding.UTF8.GetBytes(obj.ToJSON));
    finally
      obj.Free;
    end;
    Exit;
  end;

  if path.StartsWith('/status/') then
  begin
    n := StrToIntDef(Copy(path, 9, MaxInt), 500);
    AResponseInfo.ResponseNo := n;
    if (n <> 204) and (n <> 304) then
      AResponseInfo.ContentText := 'status ' + IntToStr(n);
    Exit;
  end;

  if path.StartsWith('/redirect/') then
  begin
    n := StrToIntDef(Copy(path, 11, MaxInt), 0);
    if n > 0 then
      AResponseInfo.Redirect('/redirect/' + IntToStr(n - 1))
    else
      AResponseInfo.Redirect('/echo');
    Exit;
  end;

  if path.StartsWith('/slow/') then
  begin
    Sleep(StrToIntDef(Copy(path, 7, MaxInt), 0));
    AResponseInfo.ContentText := 'slow';
    Exit;
  end;

  if path.StartsWith('/bytes/') then
  begin
    n := StrToIntDef(Copy(path, 8, MaxInt), 0);
    SetLength(body, n);
    for i := 0 to n - 1 do
      body[i] := Byte(i mod 256);
    AResponseInfo.ContentType := 'application/octet-stream';
    AResponseInfo.CharSet := '';
    AResponseInfo.ContentStream := BytesStream(body);
    Exit;
  end;

  if path = '/latin1' then
  begin
    AResponseInfo.ContentType := 'text/plain';
    AResponseInfo.CharSet := 'iso-8859-1';
    AResponseInfo.ContentStream := BytesStream(TBytes.Create($63, $61, $66, $E9));
    Exit;
  end;

  if path = '/utf8' then
  begin
    AResponseInfo.ContentStream := BytesStream(TEncoding.UTF8.GetBytes('é漢😀'));
    Exit;
  end;

  if path = '/json' then
  begin
    AResponseInfo.ContentType := 'application/json';
    AResponseInfo.ContentStream := BytesStream(TEncoding.UTF8.GetBytes(
      '{"name":"Suto","list":[1,2,3],"nested":{"ok":true},"text":"caf\u00e9"}'));
    Exit;
  end;

  if path = '/headers-out' then
  begin
    AResponseInfo.CustomHeaders.AddValue('X-Test', 'one');
    AResponseInfo.CustomHeaders.AddValue('X-Multi', 'a');
    AResponseInfo.CustomHeaders.AddValue('X-Multi', 'b');
    AResponseInfo.ContentText := 'headers';
    Exit;
  end;

  rest := path;
  AResponseInfo.ResponseNo := 404;
  AResponseInfo.ContentText := 'no route ' + rest;
end;

function testHttpServerStartNative(argCount: integer; args: pValue): TValue;
begin
  if Server = nil then
  try
    Server := TTestServer.Create;
  except
    on E: Exception do
    begin
      FreeAndNil(Server);
      RuntimeError('testHttpServerStart(): ' + E.Message);
      Exit(CreateNilValue);
    end;
  end;
  Result := CreateNumber(Server.Port);
end;

procedure RegisterHttpTestServerNatives;
begin
  defineNative('testHttpServerStart', testHttpServerStartNative, 0);
end;

initialization
  RegisterNativeModule(RegisterHttpTestServerNatives);

finalization
  FreeAndNil(Server);

end.
