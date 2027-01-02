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
//   dateParse(s)                 -> number|nil parses ISO-8601 or common
//                                              SQL Server output; nil on fail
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
// Accepts, in order:
//   1. ISO-8601 via System.DateUtils.TryISO8601ToDate. Text that ends in a
//      time zone ('Z' or an offset such as +10:00) is converted to local
//      time; without one it is kept as written.
//   2. 'YYYY-MM-DD [HH:MM[:SS[.fff]]]' via TryStrToDateTime with ISO settings
//   3. System-locale format via default TryStrToDateTime
// Returns True and sets dt on success; False otherwise.
function TryParseDateTime(const s: string; out dt: TDateTime): Boolean;

  // True if s ends in a time zone. iso is then s as TryISO8601ToDate wants
  // it: SQL Server writes 2027-01-01 10:00:00 +10:00.
  function HasTimeZone(out iso: string): Boolean;
  var
    time : Integer;
    tail : string;
  begin
    // An offset can only follow a time: the '-' in 2027-01-01 is not one.
    time := s.IndexOfAny(['T', 't', ' ']);
    if time < 0 then Exit(False);
    tail := UpperCase(StringReplace(s.Substring(time + 1), ' ', '', [rfReplaceAll]));
    iso := s.Substring(0, time) + 'T' + tail;
    Result := tail.EndsWith('Z') or (tail.IndexOfAny(['+', '-']) >= 0);
  end;

var
  fs : TFormatSettings;
  iso : string;
begin
  // The last argument asks for UTC, which is the time as written when the
  // text has no zone of its own.
  if HasTimeZone(iso) then
  begin
    if TryISO8601ToDate(iso, dt, False) then Exit(True);
  end
  else if TryISO8601ToDate(s, dt, True) then
    Exit(True);

  fs := TFormatSettings.Create;
  fs.DateSeparator   := '-';
  fs.TimeSeparator   := ':';
  fs.ShortDateFormat := 'yyyy-mm-dd';
  fs.LongTimeFormat  := 'hh:nn:ss';
  fs.DecimalSeparator := '.';
  if TryStrToDateTime(s, dt, fs) then Exit(True);

  Result := TryStrToDateTime(s, dt);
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
    RuntimeError(fn + '() datetime is out of range (years 1 to 9999).');
end;

// A datetime Delphi can work with: 0001-01-01 to 9999-12-31. Anything else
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
    RuntimeError('dateAddSeconds() result is out of range (years 1 to 9999).');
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
  Result := CreateNumber(TTimeZone.Local.ToUniversalTime(Now));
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
