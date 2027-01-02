unit DateTimeNatives;

// Date/time natives. Datetime values are represented as plain Suto numbers
// (Delphi TDateTime — floating-point days since 1899-12-30). No new object
// kind, no toString hook: str() on a datetime shows the raw double, so
// callers use dateFormat() for display.
//
// Registered natives:
//   now()                        -> number     current local datetime
//   utcNow()                     -> number     current UTC datetime (IIS logs
//                                              are in UTC: the difference from
//                                              now() is the local offset)
//   today()                      -> number     current date, time 00:00:00
//   dateParse(s)                 -> number|nil ISO-8601 or SQL Server text,
//                                              e.g. 2027-01-31 10:00:00.5
//                                              +10:00; nil on fail
//   dateFormat(d, fmt)           -> string     Delphi FormatDateTime picture
//   dateAddSeconds(d, secs)      -> number
//   dateAddDays(d, days)         -> number
//   dateDiffSeconds(a, b)        -> number     rounded to whole seconds
//   dateDiffDays(a, b)           -> number     fractional days

interface

procedure RegisterDateTimeNatives;

implementation

uses
  System.SysUtils, System.DateUtils, System.Math, Suto, NativeRegistry;

// ---- Parser ------------------------------------------------------------
// Accepts a year-month-day date (2027-01-31, 2027-1-31 or 20270131), then
// optionally 'T' or a space and a time (10:00, 10:00:00, 10:00:00.123; more
// decimals are cut off). A time that ends in a time zone ('Z' or an offset
// such as +10:00) is converted to local time; without one it is kept as
// written. The machine's own date settings are never used.
// Returns True and sets dt on success; False otherwise.
function TryParseDateTime(const s: string; out dt: TDateTime): Boolean;
var
  fs : TFormatSettings;
  datePart, time : string;
  parts : TArray<string>;
  split, point, last, i : Integer;
  zoned : Boolean;
begin
  Result := False;
  split := s.IndexOfAny(['T', 't', ' ']);
  if split < 0 then
  begin
    datePart := s;
    time := '';
  end
  else
  begin
    datePart := s.Substring(0, split);
    // SQL Server writes 2027-01-01 10:00:00 +10:00.
    time := UpperCase(StringReplace(s.Substring(split + 1), ' ', '', [rfReplaceAll]));
    if time = '' then Exit;
  end;
  // Without this, 2027-01-01+10:00 is read as ten in the morning.
  for i := 1 to Length(datePart) do
    if not CharInSet(datePart[i], ['0'..'9', '-']) then Exit;
  parts := datePart.Split(['-']);
  if Length(parts) = 1 then
  begin
    if Length(datePart) <> 8 then Exit;
  end
  else if (Length(parts) <> 3) or (Length(parts[0]) <> 4) or
          not (Length(parts[1]) in [1, 2]) or not (Length(parts[2]) in [1, 2]) then
    Exit;

  // Exactly three decimals: SQL Server's datetime2 has seven.
  point := time.IndexOfAny(['.', ',']) + 1;
  if point > 0 then
  begin
    last := point;
    while (last < Length(time)) and CharInSet(time[last + 1], ['0'..'9']) do
      Inc(last);
    if last = point then Exit;
    time := Copy(time, 1, point - 1) + '.' + (Copy(time, point + 1, last - point) + '00').Substring(0, 3) +
      Copy(time, last + 1, MaxInt);
  end;

  zoned := time.IndexOfAny(['Z', '+', '-']) >= 0;
  // The last argument asks for UTC, which is the time as written when the
  // text has no zone of its own.
  if time = '' then
    Result := TryISO8601ToDate(datePart, dt, True)
  else
    Result := TryISO8601ToDate(datePart + 'T' + time, dt, not zoned);
  if not Result and not zoned then
  begin
    fs := TFormatSettings.Invariant;
    fs.DateSeparator   := '-';
    fs.ShortDateFormat := 'yyyy-mm-dd';
    Result := TryStrToDateTime(Trim(datePart + ' ' + time), dt, fs);
  end;
  // The other natives start at the year 100, as FormatDateTime does.
  Result := Result and (Int(dt) >= MinDateTime);
end;

// A TDateTime is a day number plus a time of day, but before 1899-12-30 the
// time counts away from zero: -1.75 is 18:00 on day -1, not 06:00 on day -2.
// Arithmetic needs plain days (that moment is -0.25), converted back after.
function ToPlainDays(d: Double): Double;
begin
  if d < 0 then
    Result := Int(d) + Abs(Frac(d))
  else
    Result := d;
end;

function FromPlainDays(x: Double): Double;
var
  day, time : Double;
begin
  if x >= 0 then Exit(x);
  day := Floor(x);
  time := x - day;
  // Delphi rounds to milliseconds. Just below a midnight that makes the time
  // a whole day, counted the wrong way: two days out. Use the midnight. 0.75
  // is clear of the rounding point at 0.5 whatever the float error, and
  // still leaves 23:59:59.999 as it is.
  if time > 1 - 0.75 / MSecsPerDay then
    Result := day + 1
  else
    Result := day - time;
end;

function InRange(plainDays: Double; const fn: string): Boolean;
begin
  Result := not IsNan(plainDays) and (plainDays >= MinDateTime) and (plainDays <= MaxDateTime);
  if not Result then
    RuntimeError(fn + '() datetime is out of range (years 100 to 9999).');
end;

// A datetime Delphi can work with: 0100-01-01 to 9999-12-31. Anything else
// (1e308, nan, inf) makes IncSecond, Round and FormatDateTime raise, so the
// natives check first and report a runtime error. Fuzzer finding a12230a8.
function CheckDate(const v: TValue; const fn: string): Boolean;
var
  d : Double;
begin
  d := GetNumber(v);
  if not IsInfinite(d) then
    d := ToPlainDays(d);
  Result := InRange(d, fn);
end;

// ---- Natives -----------------------------------------------------------

function nowNative(argCount: integer; args: pValue): TValue;
begin
  if argCount <> 0 then
  begin
    RuntimeError('now() takes no arguments.');
    Exit(CreateNilValue);
  end;
  Result := CreateNumber(Now);
end;

function todayNative(argCount: integer; args: pValue): TValue;
begin
  if argCount <> 0 then
  begin
    RuntimeError('today() takes no arguments.');
    Exit(CreateNilValue);
  end;
  Result := CreateNumber(Date);
end;

function dateParseNative(argCount: integer; args: pValue): TValue;
var
  s  : string;
  dt : TDateTime;
begin
  if argCount <> 1 then
  begin
    RuntimeError('dateParse() takes exactly 1 argument (string).');
    Exit(CreateNilValue);
  end;
  if not isString(args[0]) then
  begin
    RuntimeError('dateParse() argument must be a string.');
    Exit(CreateNilValue);
  end;
  s := Trim(AsWideString(args[0]));
  if TryParseDateTime(s, dt) then
    Result := CreateNumber(dt)
  else
    Result := CreateNilValue;
end;

function dateFormatNative(argCount: integer; args: pValue): TValue;
var
  dt  : TDateTime;
  fmt : string;
begin
  if argCount <> 2 then
  begin
    RuntimeError('dateFormat() takes 2 arguments (datetime, format).');
    Exit(CreateNilValue);
  end;
  if not isNumber(args[0]) then
  begin
    RuntimeError('dateFormat() first argument must be a datetime number.');
    Exit(CreateNilValue);
  end;
  if not isString(args[1]) then
  begin
    RuntimeError('dateFormat() second argument must be a format string.');
    Exit(CreateNilValue);
  end;
  if not CheckDate(args[0], 'dateFormat') then
    Exit(CreateNilValue);
  dt  := GetNumber(args[0]);
  fmt := AsWideString(args[1]);
  Result := CreateStringValueW(FormatDateTime(fmt, dt));
end;

function dateAddSecondsNative(argCount: integer; args: pValue): TValue;
var
  secs, d : Double;
begin
  if argCount <> 2 then
  begin
    RuntimeError('dateAddSeconds() takes 2 arguments (datetime, seconds).');
    Exit(CreateNilValue);
  end;
  if (not isNumber(args[0])) or (not isNumber(args[1])) then
  begin
    RuntimeError('dateAddSeconds() arguments must be numbers.');
    Exit(CreateNilValue);
  end;
  if not CheckDate(args[0], 'dateAddSeconds') then
    Exit(CreateNilValue);
  // The whole date range is about 3.2e11 seconds; past that (or nan) the
  // result can't be a date, and Round would overflow Int64.
  secs := GetNumber(args[1]);
  if IsNan(secs) or (Abs(secs) > (MaxDateTime - MinDateTime) * SecsPerDay) then
  begin
    RuntimeError('dateAddSeconds() seconds are out of range.');
    Exit(CreateNilValue);
  end;
  // IncSecond takes Int64 -- fractional seconds are rounded to whole seconds.
  d := ToPlainDays(GetNumber(args[0])) + Round(secs) / SecsPerDay;
  if (d < MinDateTime) or (d > MaxDateTime) then
  begin
    RuntimeError('dateAddSeconds() result is out of range (years 100 to 9999).');
    Exit(CreateNilValue);
  end;
  Result := CreateNumber(IncSecond(GetNumber(args[0]), Round(secs)));
end;

function dateAddDaysNative(argCount: integer; args: pValue): TValue;
var
  d : Double;
begin
  if argCount <> 2 then
  begin
    RuntimeError('dateAddDays() takes 2 arguments (datetime, days).');
    Exit(CreateNilValue);
  end;
  if (not isNumber(args[0])) or (not isNumber(args[1])) then
  begin
    RuntimeError('dateAddDays() arguments must be numbers.');
    Exit(CreateNilValue);
  end;
  // IncDay is avoided -- it truncates fractional days. The date and the result must both be dates, as for
  // dateAddSeconds: dateAddDays(d, 1/0) gave inf. Contract-sweep finding.
  if not CheckDate(args[0], 'dateAddDays') then
    Exit(CreateNilValue);
  d := ToPlainDays(GetNumber(args[0])) + GetNumber(args[1]);
  if not InRange(d, 'dateAddDays') then
    Exit(CreateNilValue);
  Result := CreateNumber(FromPlainDays(d));
end;

function dateDiffSecondsNative(argCount: integer; args: pValue): TValue;
begin
  if argCount <> 2 then
  begin
    RuntimeError('dateDiffSeconds() takes 2 arguments (a, b) -- returns b-a.');
    Exit(CreateNilValue);
  end;
  if (not isNumber(args[0])) or (not isNumber(args[1])) then
  begin
    RuntimeError('dateDiffSeconds() arguments must be numbers.');
    Exit(CreateNilValue);
  end;
  // Signed on purpose (b-a), matching SQL Server DATEDIFF. DateUtils.
  // SecondsBetween is deliberately NOT used -- it returns an unsigned
  // (absolute) count, which would drop the direction the leave scan needs.
  if not CheckDate(args[0], 'dateDiffSeconds') or not CheckDate(args[1], 'dateDiffSeconds') then
    Exit(CreateNilValue);
  Result := CreateNumber(Round((ToPlainDays(GetNumber(args[1])) - ToPlainDays(GetNumber(args[0]))) * SecsPerDay));
end;

function dateDiffDaysNative(argCount: integer; args: pValue): TValue;
begin
  if argCount <> 2 then
  begin
    RuntimeError('dateDiffDays() takes 2 arguments (a, b) -- returns b-a.');
    Exit(CreateNilValue);
  end;
  if (not isNumber(args[0])) or (not isNumber(args[1])) then
  begin
    RuntimeError('dateDiffDays() arguments must be numbers.');
    Exit(CreateNilValue);
  end;
  // Signed, fractional (b-a). DateUtils.DaysBetween/DaySpan are unsigned and
  // whole-day only, so subtraction is both simpler and more precise.
  if not CheckDate(args[0], 'dateDiffDays') or not CheckDate(args[1], 'dateDiffDays') then
    Exit(CreateNilValue);
  Result := CreateNumber(ToPlainDays(GetNumber(args[1])) - ToPlainDays(GetNumber(args[0])));
end;

function utcNowNative(argCount: integer; args: pValue): TValue;
begin
  Result := CreateNumber(TDateTime.NowUTC);
end;

// ---- Registration ------------------------------------------------------

procedure RegisterDateTimeNatives;
begin
  defineNative('now',             nowNative,             0);
  defineNative('utcNow',          utcNowNative,          0);
  defineNative('today',           todayNative,           0);
  defineNative('dateParse',       dateParseNative,       1);
  defineNative('dateFormat',      dateFormatNative,      2);
  defineNative('dateAddSeconds',  dateAddSecondsNative,  2);
  defineNative('dateAddDays',     dateAddDaysNative,     2);
  defineNative('dateDiffSeconds', dateDiffSecondsNative, 2);
  defineNative('dateDiffDays',    dateDiffDaysNative,    2);
end;

initialization
  RegisterNativeModule(RegisterDateTimeNatives);

end.
