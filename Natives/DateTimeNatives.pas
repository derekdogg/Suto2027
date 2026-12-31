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
//   1. ISO-8601 with 'T' or 'Z' via System.DateUtils.TryISO8601ToDate
//   2. 'YYYY-MM-DD [HH:MM[:SS[.fff]]]' via TryStrToDateTime with ISO settings
//   3. System-locale format via default TryStrToDateTime
// Returns True and sets dt on success; False otherwise.
function TryParseDateTime(const s: string; out dt: TDateTime): Boolean;
var
  fs : TFormatSettings;
begin
  if TryISO8601ToDate(s, dt, False) then Exit(True);

  fs := TFormatSettings.Create;
  fs.DateSeparator   := '-';
  fs.TimeSeparator   := ':';
  fs.ShortDateFormat := 'yyyy-mm-dd';
  fs.LongTimeFormat  := 'hh:nn:ss';
  fs.DecimalSeparator := '.';
  if TryStrToDateTime(s, dt, fs) then Exit(True);

  Result := TryStrToDateTime(s, dt);
end;

// A datetime Delphi can work with: 0001-01-01 to 9999-12-31. Anything else
// (1e308, nan, inf) makes IncSecond, Round and FormatDateTime raise, so the
// natives check first and report a runtime error. Fuzzer finding a12230a8.
function CheckDate(const v: TValue; const fn: string): Boolean;
var
  d : Double;
begin
  d := GetNumber(v);
  Result := not IsNan(d) and (d >= MinDateTime) and (d <= MaxDateTime);
  if not Result then
    RuntimeError(fn + '() datetime is out of range (years 1 to 9999).');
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
  s := AsWideString(args[0]);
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
  d := GetNumber(args[0]) + Round(secs) / SecsPerDay;
  if (d < MinDateTime) or (d > MaxDateTime) then
  begin
    RuntimeError('dateAddSeconds() result is out of range (years 1 to 9999).');
    Exit(CreateNilValue);
  end;
  Result := CreateNumber(IncSecond(GetNumber(args[0]), Round(secs)));
end;

function dateAddDaysNative(argCount: integer; args: pValue): TValue;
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
  // Plain addition is the canonical TDateTime idiom (TDateTime IS days;
  // fractional part is time of day). IncDay is avoided -- it truncates
  // fractional days. The date and the result must both be dates, as for
  // dateAddSeconds: dateAddDays(d, 1/0) gave inf. Contract-sweep finding.
  if not CheckDate(args[0], 'dateAddDays') then
    Exit(CreateNilValue);
  Result := CreateNumber(GetNumber(args[0]) + GetNumber(args[1]));
  if not CheckDate(Result, 'dateAddDays') then
    Exit(CreateNilValue);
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
  Result := CreateNumber(Round((GetNumber(args[1]) - GetNumber(args[0])) * SecsPerDay));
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
  // whole-day only, so plain subtraction is both simpler and more precise.
  if not CheckDate(args[0], 'dateDiffDays') or not CheckDate(args[1], 'dateDiffDays') then
    Exit(CreateNilValue);
  Result := CreateNumber(GetNumber(args[1]) - GetNumber(args[0]));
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
