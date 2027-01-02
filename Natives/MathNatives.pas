unit MathNatives;

interface

procedure RegisterMathNatives;

implementation

uses
  Math, Suto, NativeRegistry;

// ---- Math native functions ----

// True for a number with nothing to round: from 2^52 up a Double has no
// fraction, and nan and the infinities stay as they are.
function AlreadyWhole(d: Double): Boolean; inline;
begin
  Result := IsNan(d) or (Abs(d) >= 4503599627370496.0);
end;

function absNative(argCount: integer; args: pValue): TValue;
begin
  if argCount <> 1 then
  begin
    RuntimeError('abs() takes exactly 1 argument.');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[0]) then
  begin
    RuntimeError('abs() argument must be a number.');
    Result := CreateNilValue;
    Exit;
  end;
  Result := CreateNumber(Abs(GetNumber(args[0])));
end;

// Floor and ceiling as Doubles: Math.Floor and Math.Ceil return an Integer.
function FloorNum(d: Double): Double; inline;
begin
  if AlreadyWhole(d) then Exit(d);
  Result := Trunc(d);   // below 2^52, so it fits an Int64
  if Result > d then
    Result := Result - 1;
end;

function CeilNum(d: Double): Double; inline;
begin
  if AlreadyWhole(d) then Exit(d);
  Result := Trunc(d);
  if Result < d then
    Result := Result + 1;
end;

function floorNative(argCount: integer; args: pValue): TValue;
begin
  if argCount <> 1 then
  begin
    RuntimeError('floor() takes exactly 1 argument.');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[0]) then
  begin
    RuntimeError('floor() argument must be a number.');
    Result := CreateNilValue;
    Exit;
  end;
  Result := CreateNumber(FloorNum(GetNumber(args[0])));
end;

function ceilNative(argCount: integer; args: pValue): TValue;
begin
  if argCount <> 1 then
  begin
    RuntimeError('ceil() takes exactly 1 argument.');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[0]) then
  begin
    RuntimeError('ceil() argument must be a number.');
    Result := CreateNilValue;
    Exit;
  end;
  Result := CreateNumber(CeilNum(GetNumber(args[0])));
end;

function roundNative(argCount: integer; args: pValue): TValue;
var
  d: Double;
begin
  if argCount <> 1 then
  begin
    RuntimeError('round() takes exactly 1 argument.');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[0]) then
  begin
    RuntimeError('round() argument must be a number.');
    Result := CreateNilValue;
    Exit;
  end;
  d := GetNumber(args[0]);
  if not AlreadyWhole(d) then
    d := Round(d);   // a half goes to the even number
  Result := CreateNumber(d);
end;

function minNative(argCount: integer; args: pValue): TValue;
begin
  if argCount <> 2 then
  begin
    RuntimeError('min() takes exactly 2 arguments.');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[0]) or not isNumber(args[1]) then
  begin
    RuntimeError('min() arguments must be numbers.');
    Result := CreateNilValue;
    Exit;
  end;
  if (GetNumber(args[0]) <= GetNumber(args[1])) or IsNan(GetNumber(args[0])) then
    Result := CreateNumber(GetNumber(args[0]))
  else
    Result := CreateNumber(GetNumber(args[1]));
end;

function maxNative(argCount: integer; args: pValue): TValue;
begin
  if argCount <> 2 then
  begin
    RuntimeError('max() takes exactly 2 arguments.');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[0]) or not isNumber(args[1]) then
  begin
    RuntimeError('max() arguments must be numbers.');
    Result := CreateNilValue;
    Exit;
  end;
  if (GetNumber(args[0]) >= GetNumber(args[1])) or IsNan(GetNumber(args[0])) then
    Result := CreateNumber(GetNumber(args[0]))
  else
    Result := CreateNumber(GetNumber(args[1]));
end;

function sqrtNative(argCount: integer; args: pValue): TValue;
begin
  if argCount <> 1 then
  begin
    RuntimeError('sqrt() takes exactly 1 argument.');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[0]) then
  begin
    RuntimeError('sqrt() argument must be a number.');
    Result := CreateNilValue;
    Exit;
  end;
  if GetNumber(args[0]) < 0 then
  begin
    RuntimeError('sqrt() argument must not be negative.');
    Result := CreateNilValue;
    Exit;
  end;
  Result := CreateNumber(Sqrt(GetNumber(args[0])));
end;

function powNative(argCount: integer; args: pValue): TValue;
begin
  if argCount <> 2 then
  begin
    RuntimeError('pow() takes exactly 2 arguments (base, exponent).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[0]) or not isNumber(args[1]) then
  begin
    RuntimeError('pow() arguments must be numbers.');
    Result := CreateNilValue;
    Exit;
  end;
  Result := CreateNumber(Math.Power(GetNumber(args[0]), GetNumber(args[1])));
end;

function sinNative(argCount: integer; args: pValue): TValue;
begin
  if argCount <> 1 then
  begin
    RuntimeError('sin() takes exactly 1 argument (radians).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[0]) then
  begin
    RuntimeError('sin() argument must be a number.');
    Result := CreateNilValue;
    Exit;
  end;
  Result := CreateNumber(Sin(GetNumber(args[0])));
end;

function cosNative(argCount: integer; args: pValue): TValue;
begin
  if argCount <> 1 then
  begin
    RuntimeError('cos() takes exactly 1 argument (radians).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[0]) then
  begin
    RuntimeError('cos() argument must be a number.');
    Result := CreateNilValue;
    Exit;
  end;
  Result := CreateNumber(Cos(GetNumber(args[0])));
end;

function randomNative(argCount: integer; args: pValue): TValue;
begin
  if argCount <> 0 then
  begin
    RuntimeError('random() takes no arguments.');
    Result := CreateNilValue;
    Exit;
  end;
  Result := CreateNumber(Random);
end;

// rectsOverlap(ax, ay, aw, ah, bx, by, bw, bh) -> bool
// Axis-aligned bounding-box overlap test. Ported from the identical
// hand-written Lox helper used by every game demo's collision detection
// (e.g. an arcade game's rectsOverlap) - called many times per
// frame in tight nested loops (every bullet against every enemy, every
// enemy against the player, etc.), so moving it to a native cuts out a
// Lox function-call + 4 comparisons' worth of VM dispatch per check.
// Same edge case as the original: touching-but-not-crossing edges
// (e.g. ax+aw = bx) do NOT count as overlapping.
function rectsOverlapNative(argCount: integer; args: pValue): TValue;
var
  ax, ay, aw, ah, bx, bY, bw, bh: Double;
  i: Integer;
begin
  if argCount <> 8 then
  begin
    RuntimeError('rectsOverlap() takes exactly 8 arguments (ax, ay, aw, ah, bx, by, bw, bh).');
    Result := CreateNilValue;
    Exit;
  end;
  for i := 0 to 7 do
    if not isNumber(args[i]) then
    begin
      RuntimeError('rectsOverlap() arguments must be numbers.');
      Result := CreateNilValue;
      Exit;
    end;
  ax := GetNumber(args[0]); ay := GetNumber(args[1]);
  aw := GetNumber(args[2]); ah := GetNumber(args[3]);
  bx := GetNumber(args[4]); bY := GetNumber(args[5]);
  bw := GetNumber(args[6]); bh := GetNumber(args[7]);
  Result := CreateBoolean((ax + aw > bx) and (bx + bw > ax) and
                          (ay + ah > bY) and (bY + bh > ay));
end;

// ============================================================
// Retro-game Phase 1 primitives. Every function below has a hand-written inline
// twin in at least one arcade demo - the
// per-native comment cites the specific call site.
// ============================================================

// clamp(v, lo, hi) -> number
// Returns lo if v < lo, hi if v > hi, else v. When hi < lo the
// result is hi (documented but not guarded - callers with sane
// bounds never hit it). Replaces the two-line
//   if (x < 0) x = 0;
//   if (x > max) x = max;
// idiom found in 1942/space_invaders/crystal_caverns/tilemap_demo.
function clampNative(argCount: integer; args: pValue): TValue;
var
  v, lo, hi: Double;
begin
  if argCount <> 3 then
  begin
    RuntimeError('clamp() takes exactly 3 arguments (value, lo, hi).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[0]) or not isNumber(args[1]) or not isNumber(args[2]) then
  begin
    RuntimeError('clamp() arguments must be numbers.');
    Result := CreateNilValue;
    Exit;
  end;
  v  := GetNumber(args[0]);
  lo := GetNumber(args[1]);
  hi := GetNumber(args[2]);
  if v < lo then v := lo;
  if v > hi then v := hi;
  Result := CreateNumber(v);
end;

// sign(x) -> -1, 0, or 1 (nan for nan, as min, max and approach)
// Removes the "facing = 0 if both keys released" bug the two-branch
// direction pick creates when the author forgets the else-if guard.
function signNative(argCount: integer; args: pValue): TValue;
var
  x: Double;
begin
  if argCount <> 1 then
  begin
    RuntimeError('sign() takes exactly 1 argument.');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[0]) then
  begin
    RuntimeError('sign() argument must be a number.');
    Result := CreateNilValue;
    Exit;
  end;
  x := GetNumber(args[0]);
  if x > 0 then
    Result := CreateNumber(1)
  else if x < 0 then
    Result := CreateNumber(-1)
  else if x = 0 then
    Result := CreateNumber(0)
  else
    Result := CreateNumber(x);   // nan
end;

// lerp(a, b, t) -> number
// Standard linear interpolation, a + (b - a) * t. t is NOT clamped -
// callers who need clamping compose with clamp(t, 0, 1). Matches
// the GLSL/shader convention and the exact shape used in the
// smooth-follow camera at crystal_caverns.lox#L594.
function lerpNative(argCount: integer; args: pValue): TValue;
var
  a, b, t: Double;
begin
  if argCount <> 3 then
  begin
    RuntimeError('lerp() takes exactly 3 arguments (a, b, t).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[0]) or not isNumber(args[1]) or not isNumber(args[2]) then
  begin
    RuntimeError('lerp() arguments must be numbers.');
    Result := CreateNilValue;
    Exit;
  end;
  a := GetNumber(args[0]);
  b := GetNumber(args[1]);
  t := GetNumber(args[2]);
  Result := CreateNumber(a + (b - a) * t);
end;

// approach(current, target, step) -> number
// Move current toward target by at most step, never overshoot.
// step should be non-negative; negative step is treated as 0 (no-op)
// rather than raising, matching the "reduce a cooldown timer to 0"
// idiom used everywhere (invulnTimer = approach(invulnTimer, 0, dt)).
function approachNative(argCount: integer; args: pValue): TValue;
var
  current, target, step: Double;
begin
  if argCount <> 3 then
  begin
    RuntimeError('approach() takes exactly 3 arguments (current, target, step).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[0]) or not isNumber(args[1]) or not isNumber(args[2]) then
  begin
    RuntimeError('approach() arguments must be numbers.');
    Result := CreateNilValue;
    Exit;
  end;
  current := GetNumber(args[0]);
  target  := GetNumber(args[1]);
  step    := GetNumber(args[2]);
  if IsNan(current) or IsNan(target) or IsNan(step) then
  begin
    Result := CreateNumber(NaN);
    Exit;
  end;
  if step <= 0 then
  begin
    Result := CreateNumber(current);
    Exit;
  end;
  if current < target then
  begin
    if current + step > target then
      Result := CreateNumber(target)
    else
      Result := CreateNumber(current + step);
  end
  else if current > target then
  begin
    if current - step < target then
      Result := CreateNumber(target)
    else
      Result := CreateNumber(current - step);
  end
  else
    Result := CreateNumber(current);
end;

// distSquared(x1, y1, x2, y2) -> number
// Squared Euclidean distance. Provided separately from dist() so
// proximity checks against a fixed radius can compare against r*r
// and skip the sqrt - boids.lox's O(n^2) inner loop does exactly
// this ~625 times per frame at FLOCK_SIZE=25.
function distSquaredNative(argCount: integer; args: pValue): TValue;
var
  dx, dy: Double;
begin
  if argCount <> 4 then
  begin
    RuntimeError('distSquared() takes exactly 4 arguments (x1, y1, x2, y2).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[0]) or not isNumber(args[1]) or
     not isNumber(args[2]) or not isNumber(args[3]) then
  begin
    RuntimeError('distSquared() arguments must be numbers.');
    Result := CreateNilValue;
    Exit;
  end;
  dx := GetNumber(args[2]) - GetNumber(args[0]);
  dy := GetNumber(args[3]) - GetNumber(args[1]);
  Result := CreateNumber(dx * dx + dy * dy);
end;

// dist(x1, y1, x2, y2) -> number
// Euclidean distance. Wraps sqrt(dx*dx+dy*dy) so game code stops
// spelling out the Pythagorean expansion (galaga.lox#L399,
// 1942.lox#L1235).
function distNative(argCount: integer; args: pValue): TValue;
var
  dx, dy: Double;
begin
  if argCount <> 4 then
  begin
    RuntimeError('dist() takes exactly 4 arguments (x1, y1, x2, y2).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[0]) or not isNumber(args[1]) or
     not isNumber(args[2]) or not isNumber(args[3]) then
  begin
    RuntimeError('dist() arguments must be numbers.');
    Result := CreateNilValue;
    Exit;
  end;
  dx := GetNumber(args[2]) - GetNumber(args[0]);
  dy := GetNumber(args[3]) - GetNumber(args[1]);
  Result := CreateNumber(Sqrt(dx * dx + dy * dy));
end;

// pointInRect(px, py, rx, ry, rw, rh) -> bool
// Half-open rectangle test: point is inside iff its coordinates are
// within [rx, rx+rw) x [ry, ry+rh). Matches the standard "left/top
// edge counts, right/bottom edge doesn't" convention used for pixel
// coverage and hit-testing.
function pointInRectNative(argCount: integer; args: pValue): TValue;
var
  px, py, rx, ry, rw, rh: Double;
  i: Integer;
begin
  if argCount <> 6 then
  begin
    RuntimeError('pointInRect() takes exactly 6 arguments (px, py, rx, ry, rw, rh).');
    Result := CreateNilValue;
    Exit;
  end;
  for i := 0 to 5 do
    if not isNumber(args[i]) then
    begin
      RuntimeError('pointInRect() arguments must be numbers.');
      Result := CreateNilValue;
      Exit;
    end;
  px := GetNumber(args[0]); py := GetNumber(args[1]);
  rx := GetNumber(args[2]); ry := GetNumber(args[3]);
  rw := GetNumber(args[4]); rh := GetNumber(args[5]);
  Result := CreateBoolean((px >= rx) and (px < rx + rw) and
                          (py >= ry) and (py < ry + rh));
end;

// pointInCircle(px, py, cx, cy, r) -> bool
// Strict less-than against r*r - a point exactly on the circle
// boundary is NOT considered inside, matching rectsOverlap's
// "edges don't count" convention.
function pointInCircleNative(argCount: integer; args: pValue): TValue;
var
  dx, dy, r: Double;
  i: Integer;
begin
  if argCount <> 5 then
  begin
    RuntimeError('pointInCircle() takes exactly 5 arguments (px, py, cx, cy, r).');
    Result := CreateNilValue;
    Exit;
  end;
  for i := 0 to 4 do
    if not isNumber(args[i]) then
    begin
      RuntimeError('pointInCircle() arguments must be numbers.');
      Result := CreateNilValue;
      Exit;
    end;
  dx := GetNumber(args[2]) - GetNumber(args[0]);
  dy := GetNumber(args[3]) - GetNumber(args[1]);
  r  := GetNumber(args[4]);
  Result := CreateBoolean(dx * dx + dy * dy < r * r);
end;

// circlesOverlap(ax, ay, ar, bx, by, br) -> bool
// True iff the two circles' centers are strictly closer than the
// sum of their radii. Edges (touching but not crossing) do NOT
// count, mirroring rectsOverlap's convention so the two collision
// primitives compose predictably in mixed-shape games.
function circlesOverlapNative(argCount: integer; args: pValue): TValue;
var
  dx, dy, sumR: Double;
  i: Integer;
begin
  if argCount <> 6 then
  begin
    RuntimeError('circlesOverlap() takes exactly 6 arguments (ax, ay, ar, bx, by, br).');
    Result := CreateNilValue;
    Exit;
  end;
  for i := 0 to 5 do
    if not isNumber(args[i]) then
    begin
      RuntimeError('circlesOverlap() arguments must be numbers.');
      Result := CreateNilValue;
      Exit;
    end;
  dx   := GetNumber(args[3]) - GetNumber(args[0]);
  dy   := GetNumber(args[4]) - GetNumber(args[1]);
  sumR := GetNumber(args[2]) + GetNumber(args[5]);
  Result := CreateBoolean(dx * dx + dy * dy < sumR * sumR);
end;

// Floored modulo: the exact remainder, moved to the sign of lim. The last
// check handles an adjustment that rounds to lim itself (wrap(-1e-16, 10)
// computes -1e-16 + 10 = 10 exactly), which would break wrap's [0, lim) range
// and put a script using it as an index one out of bounds. Nothing wraps at
// an infinite limit, so v comes back as it is.
function FlooredMod(v, lim: Double): Double;
begin
  Result := FloatRemainder(v, lim);
  if IsInfinite(lim) then
    Exit;
  if (Result <> 0) and ((Result < 0) <> (lim < 0)) then
    Result := Result + lim;
  if Result = lim then
    Result := 0;
end;

// wrap(v, lim) -> number
// Asteroids-style wrap-around: returns v mapped into [0, lim).
// Uses an exact floored modulo, so it handles arbitrarily large negative or positive v, unlike the
// one-step boids.lox#L38 version which assumes |delta| < lim.
// Non-positive lim returns v unchanged (no meaningful wrap range).
function wrapNative(argCount: integer; args: pValue): TValue;
var
  v, lim: Double;
begin
  if argCount <> 2 then
  begin
    RuntimeError('wrap() takes exactly 2 arguments (value, limit).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[0]) or not isNumber(args[1]) then
  begin
    RuntimeError('wrap() arguments must be numbers.');
    Result := CreateNilValue;
    Exit;
  end;
  v   := GetNumber(args[0]);
  lim := GetNumber(args[1]);
  if lim <= 0 then
  begin
    Result := CreateNumber(v);
    Exit;
  end;
  Result := CreateNumber(FlooredMod(v, lim));
end;

// fmod(a, b) -> number
// Floored floating-point modulo, exact for any size. Matches the
// crystal_caverns.lox#L32 definition exactly. Errors on b == 0
// like integer % would, rather than returning NaN silently.
function fmodNative(argCount: integer; args: pValue): TValue;
var
  a, b: Double;
begin
  if argCount <> 2 then
  begin
    RuntimeError('fmod() takes exactly 2 arguments (a, b).');
    Result := CreateNilValue;
    Exit;
  end;
  if not isNumber(args[0]) or not isNumber(args[1]) then
  begin
    RuntimeError('fmod() arguments must be numbers.');
    Result := CreateNilValue;
    Exit;
  end;
  a := GetNumber(args[0]);
  b := GetNumber(args[1]);
  if b = 0 then
  begin
    RuntimeError('fmod() second argument must not be zero.');
    Result := CreateNilValue;
    Exit;
  end;
  Result := CreateNumber(FlooredMod(a, b));
end;

// ============================================================
// Retro-game Phase 1 extension (v3/v3.1 Category A additions) -
// vector, angle, and random helpers surfaced by the second and
// third reviewer passes. Grouped here at the end so the original
// Phase 1 primitives above stay untouched.
// ============================================================

// length(x, y) -> number
// Vector magnitude from origin. Twin of dist() but for (dx, dy)
// tuples rather than point pairs - reads as intent when the input
// is a *vector* (velocity, aim delta) not a point pair.
function lengthNative(argCount: integer; args: pValue): TValue;
var
  x, y: Double;
begin
  if (not isNumber(args[0])) or (not isNumber(args[1])) then
  begin
    RuntimeError('length() arguments must be numbers.');
    Exit(CreateNilValue);
  end;
  x := GetNumber(args[0]);
  y := GetNumber(args[1]);
  Result := CreateNumber(Sqrt(x * x + y * y));
end;

// lengthSquared(x, y) -> number
// Skip the sqrt. Twin of distSquared for vectors - used for
// proximity checks that compare against r*r.
function lengthSquaredNative(argCount: integer; args: pValue): TValue;
var
  x, y: Double;
begin
  if (not isNumber(args[0])) or (not isNumber(args[1])) then
  begin
    RuntimeError('lengthSquared() arguments must be numbers.');
    Exit(CreateNilValue);
  end;
  x := GetNumber(args[0]);
  y := GetNumber(args[1]);
  Result := CreateNumber(x * x + y * y);
end;

// dot(ax, ay, bx, by) -> number
// 2D dot product ax*bx + ay*by. Sign tells you which side of a
// facing vector a point falls on; magnitude tells you how far.
function dotNative(argCount: integer; args: pValue): TValue;
var
  ax, ay, bx, by: Double;
  i: Integer;
begin
  for i := 0 to 3 do
    if not isNumber(args[i]) then
    begin
      RuntimeError('dot() arguments must be numbers.');
      Exit(CreateNilValue);
    end;
  ax := GetNumber(args[0]); ay := GetNumber(args[1]);
  bx := GetNumber(args[2]); by := GetNumber(args[3]);
  Result := CreateNumber(ax * bx + ay * by);
end;

// degToRad(deg) -> radians
// Half of every rotation demo does this inline; drawSpriteRotated
// takes degrees but sin/cos take radians.
function degToRadNative(argCount: integer; args: pValue): TValue;
begin
  if not isNumber(args[0]) then
  begin
    RuntimeError('degToRad() argument must be a number.');
    Exit(CreateNilValue);
  end;
  Result := CreateNumber(GetNumber(args[0]) * Pi / 180);
end;

// radToDeg(rad) -> degrees
// Twin of degToRad.
function radToDegNative(argCount: integer; args: pValue): TValue;
begin
  if not isNumber(args[0]) then
  begin
    RuntimeError('radToDeg() argument must be a number.');
    Exit(CreateNilValue);
  end;
  Result := CreateNumber(GetNumber(args[0]) * 180 / Pi);
end;

// angleTo(x1, y1, x2, y2) -> radians
// Radians from point 1 to point 2 in (-pi, pi]. Argument order
// matches the other 2D helpers (from-x, from-y, to-x, to-y) rather
// than atan2's raw (y, x). Special case: coincident points return 0.
function angleToNative(argCount: integer; args: pValue): TValue;
var
  dx, dy: Double;
  i: Integer;
begin
  for i := 0 to 3 do
    if not isNumber(args[i]) then
    begin
      RuntimeError('angleTo() arguments must be numbers.');
      Exit(CreateNilValue);
    end;
  dx := GetNumber(args[2]) - GetNumber(args[0]);
  dy := GetNumber(args[3]) - GetNumber(args[1]);
  if (dx = 0) and (dy = 0) then
    Exit(CreateNumber(0));
  Result := CreateNumber(Math.ArcTan2(dy, dx));
end;

// randomInt(lo, hi) -> integer
// Uniform integer in [Trunc(lo), Trunc(hi)). Matches the demos'
// `floor(random() * n)` idiom (which is `randomInt(0, n)`).
// Returns Trunc(lo) if hi <= lo (defined-but-degenerate for
// callers with a zero-width range).
function randomIntNative(argCount: integer; args: pValue): TValue;
var
  loD, hiD: Double;
  lo, hi: Integer;
  span: Int64;
begin
  if (not isNumber(args[0])) or (not isNumber(args[1])) then
  begin
    RuntimeError('randomInt() arguments must be numbers.');
    Exit(CreateNilValue);
  end;
  loD := GetNumber(args[0]);
  hiD := GetNumber(args[1]);
  // Bounds check BEFORE Trunc: NaN/Inf/out-of-Integer values yield a
  // garbage or exception result from Trunc depending on FP mode/build flags.
  if IsNan(loD) or IsNan(hiD) or
     (loD < Low(Integer)) or (loD > High(Integer)) or
     (hiD < Low(Integer)) or (hiD > High(Integer)) then
  begin
    RuntimeError('randomInt() bounds out of Integer range.');
    Exit(CreateNilValue);
  end;
  lo := Trunc(loD);
  hi := Trunc(hiD);
  if hi <= lo then
    Exit(CreateNumber(lo));
  // Widen to Int64 so Low(Integer)..High(Integer) doesn't wrap the subtraction.
  span := Int64(hi) - Int64(lo);
  if span > High(Integer) then
  begin
    RuntimeError('randomInt() range exceeds High(Integer).');
    Exit(CreateNilValue);
  end;
  Result := CreateNumber(lo + Random(Integer(span)));
end;

// randomFloat(lo, hi) -> number
// Uniform float in [lo, hi). Matches the demos'
// `lo + random() * (hi - lo)` idiom. Returns lo if hi <= lo.
function randomFloatNative(argCount: integer; args: pValue): TValue;
var
  lo, hi: Double;
begin
  if (not isNumber(args[0])) or (not isNumber(args[1])) then
  begin
    RuntimeError('randomFloat() arguments must be numbers.');
    Exit(CreateNilValue);
  end;
  lo := GetNumber(args[0]);
  hi := GetNumber(args[1]);
  if hi <= lo then
    Exit(CreateNumber(lo));
  Result := CreateNumber(lo + Random * (hi - lo));
end;

// chance(prob) -> bool
// True with probability prob. Boundary values behave as expected:
// chance(<=0) always false, chance(>=1) always true. The reading
// `if (chance(0.35))` is materially clearer than `random() < 0.35`.
function chanceNative(argCount: integer; args: pValue): TValue;
var
  p: Double;
begin
  if not isNumber(args[0]) then
  begin
    RuntimeError('chance() argument must be a number.');
    Exit(CreateNilValue);
  end;
  p := GetNumber(args[0]);
  if p <= 0 then Exit(CreateBoolean(False));
  if p >= 1 then Exit(CreateBoolean(True));
  Result := CreateBoolean(Random < p);
end;

// pick(array) -> value
// Uniform-random element. Errors on empty array - that's a caller
// bug, not a defensible sane bound (unlike randomInt's zero-width
// range which just returns lo).
function pickNative(argCount: integer; args: pValue): TValue;
var
  arr: pObjArray;
begin
  if not isArray(args[0]) then
  begin
    RuntimeError('pick() argument must be an array.');
    Exit(CreateNilValue);
  end;
  arr := pObjArray(GetObject(args[0]));
  if arr^.Count = 0 then
  begin
    RuntimeError('pick() called on an empty array.');
    Exit(CreateNilValue);
  end;
  Result := arr^.Elements[Random(arr^.Count)];
end;

// Local helper - publishes a numeric global constant. Same shape as
// LoxSound's defineGlobalNumberConstant; duplicated (not lifted to
// Suto.pas' interface) because it's still under the rule-of-three
// threshold for cross-module reuse.
procedure defineGlobalNumberConstant(const name: AnsiString; value: Double);
var
  nameStr: pObjString;
begin
  nameStr := CreateString(name, VM.MemTracker);
  pushStack(VM.Stack, StringToValue(nameStr));
  defineGlobalNative(nameStr, CreateNumber(value));
  Dec(VM.Stack.StackTop);
end;

procedure RegisterMathNatives;
begin
  defineNative('abs', absNative, 1);
  defineNative('floor', floorNative, 1);
  defineNative('ceil', ceilNative, 1);
  defineNative('round', roundNative, 1);
  defineNative('min', minNative, 2);
  defineNative('max', maxNative, 2);
  defineNative('sqrt', sqrtNative, 1);
  defineNative('pow', powNative, 2);
  defineNative('sin', sinNative, 1);
  defineNative('cos', cosNative, 1);
  defineNative('random', randomNative, 0);
  defineNative('rectsOverlap', rectsOverlapNative, 8);
  // Retro-game Phase 1 primitives
  defineNative('clamp',          clampNative,          3);
  defineNative('sign',           signNative,           1);
  defineNative('lerp',           lerpNative,           3);
  defineNative('approach',       approachNative,       3);
  defineNative('distSquared',    distSquaredNative,    4);
  defineNative('dist',           distNative,           4);
  defineNative('pointInRect',    pointInRectNative,    6);
  defineNative('pointInCircle',  pointInCircleNative,  5);
  defineNative('circlesOverlap', circlesOverlapNative, 6);
  defineNative('wrap',           wrapNative,           2);
  defineNative('fmod',           fmodNative,           2);
  // Retro-game Phase 1 extension (Categories A8/A9/A10 - v3/v3.1)
  defineNative('length',         lengthNative,         2);
  defineNative('lengthSquared',  lengthSquaredNative,  2);
  defineNative('dot',            dotNative,            4);
  defineNative('degToRad',       degToRadNative,       1);
  defineNative('radToDeg',       radToDegNative,       1);
  defineNative('angleTo',        angleToNative,        4);
  defineNative('randomInt',      randomIntNative,      2);
  defineNative('randomFloat',    randomFloatNative,    2);
  defineNative('chance',         chanceNative,         1);
  defineNative('pick',           pickNative,           1);
  // Math constants exposed as globals
  defineGlobalNumberConstant('pi', Pi);
end;

initialization
  RegisterNativeModule(RegisterMathNatives);

end.
