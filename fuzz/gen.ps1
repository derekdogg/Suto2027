# Grammar-based program generator for fuzz/fuzz.ps1 (dot-sourced).
#
# Unlike the mutator, every program it writes is meant to be valid Lox that
# compiles, runs and ends: variables are typed and declared before use,
# loops are bounded, arrays never go empty, dictionaries keep the keys the
# program reads. So a compile error, an uncaught runtime error or a time-out
# from a generated program is itself suspicious (see Get-GenVerdict), and the
# runs reach the VM, the GC, closures, fibers and natives instead of stopping
# in the parser.
#
#   New-GenProgram $seed      # [pscustomobject]@{ Kind; Text }
#
# Two kinds of program:
#   plain  random statements: closures, records, arrays, dicts, strings,
#          for-in, slices, pcall/error, fibers, string interpolation.
#   game   a headless game loop: entities as records in an array, physics
#          rules, collisions, spawning and despawning, a scheduler with
#          tasks, drawing on the off-screen canvas, a canvas hash at the end.

$script:G = $null

function New-GenState([int]$seed) {
  $script:G = @{
    Rng = [Random]::new($seed)
    Out = [Collections.Generic.List[string]]::new()
    Scopes = [Collections.Generic.List[hashtable]]::new()
    Next = 0
    Budget = 0
    Indent = 0
    InFunction = 0
    Iterating = @{}      # arrays/dicts a for-in is walking: no growth inside
    ReadOnly = @{}       # for-loop counters
    Records = @()        # @{ Name; Fields }
    LoopDepth = 0
  }
  $G.Scopes.Add(@{})
}

function Rn([int]$n) { $G.Rng.Next($n) }
function Pick($list) { $list[$G.Rng.Next($list.Count)] }
function Chance([int]$pct) { $G.Rng.Next(100) -lt $pct }
function New-Name([string]$prefix) { $G.Next++; "$prefix$($G.Next)" }

function Emit([string]$line) { $G.Out.Add(('  ' * $G.Indent) + $line) }

function Push-Scope { $G.Scopes.Add(@{}) }
function Pop-Scope { $G.Scopes.RemoveAt($G.Scopes.Count - 1) }
function Add-Var([string]$name, [string]$type) { $G.Scopes[$G.Scopes.Count - 1][$name] = $type }

# Every visible variable of a type (innermost scope wins on a name).
function Get-Vars([string]$type) {
  $seen = @{}
  $found = [Collections.Generic.List[string]]::new()
  for ($i = $G.Scopes.Count - 1; $i -ge 0; $i--) {
    foreach ($kv in $G.Scopes[$i].GetEnumerator()) {
      if ($seen.ContainsKey($kv.Key)) { continue }
      $seen[$kv.Key] = 1
      if ($kv.Value -eq $type) { $found.Add($kv.Key) }
    }
  }
  , $found
}

function Get-AssignNum {
  $v = @((Get-Vars 'num') | Where-Object { -not $G.ReadOnly.ContainsKey($_) })
  if ($v.Count -eq 0) { return $null }
  Pick $v
}

function Get-AnyVar([string]$type) {
  $v = Get-Vars $type
  if ($v.Count -eq 0) { return $null }
  Pick $v
}

# ---------------------------------------------------------------- expressions

$script:NumLits = @('0', '1', '2', '3', '7', '10', '-1', '-3', '0.5', '1.25', '255', '256', '1000', '65536',
  '2147483647', '2147483648', '-2147483649', '4294967296', '9007199254740993', '0.1', '100000000000000000000', '1e308', '-1e308', '2.5e-3', '1E21', '5e-324')
$script:StrLits = @('""', '"a"', '"ab"', '"hello"', '"x y z"', '"héllo"', '"日本語"', '"a,b,c"', '"  pad  "',
  '"tab\there"', '"line\nbreak"', '"quote\"d"', '"$"', '"{}"', '"🙂"', '"ß"', '"AbC"')
$script:Types = @('num', 'num', 'num', 'str', 'str', 'bool', 'arr', 'dict', 'fn0', 'fn1')

function Get-Expr([string]$type, [int]$depth = 0) {
  if ($type -like 'rec:*') { return Get-RecExpr $type $depth }
  $leaf = $depth -ge 3 -or (Chance (20 + 15 * $depth))
  switch ($type) {
    'num'  { return Get-NumExpr $depth $leaf }
    'str'  { return Get-StrExpr $depth $leaf }
    'bool' { return Get-BoolExpr $depth $leaf }
    'arr'  { return Get-ArrExpr $depth $leaf }
    'dict' { return Get-DictExpr $depth $leaf }
    'fn0'  { return Get-FnExpr 0 $depth $leaf }
    'fn1'  { return Get-FnExpr 1 $depth $leaf }
  }
  'nil'
}

function Get-NumExpr([int]$d, [bool]$leaf) {
  $v = Get-AnyVar 'num'
  if ($leaf) { if ($v -and (Chance 60)) { return $v }; return Pick $NumLits }
  $n = $d + 1
  switch (Rn 18) {
    0 { "($(Get-Expr num $n) + $(Get-Expr num $n))" }
    1 { "($(Get-Expr num $n) - $(Get-Expr num $n))" }
    2 { "($(Get-Expr num $n) * $(Get-Expr num $n))" }
    3 { "($(Get-Expr num $n) / $(Get-Expr num $n))" }
    4 { "($(Get-Expr num $n) % $(Get-Expr num $n))" }
    5 { "-$(Get-Expr num $n)" }
    6 { "$(Get-Expr str $n).Length()" }
    7 { $a = Get-AnyVar 'arr'; if ($a) { "$a.Length()" } else { "[1, 2].Length()" } }
    8 { $a = Get-AnyVar 'arr'; if ($a) { Pick @("$($a)[0]", "$($a)[-1]", "$($a)[$(Rn 3) % $a.Length()]", "$($a)[-$a.Length()]") } else { '[4, 5][1]' } }
    9 { $dd = Get-AnyVar 'dict'; if ($dd) { "$($dd)[`"$(Pick @('a','b','c'))`"]" } else { '["a": 9]["a"]' } }
    10 { $dd = Get-AnyVar 'dict'; if ($dd) { "$dd.Size()" } else { '[:].Size()' } }
    11 { $f = Get-AnyVar 'fn0'; if ($f) { "$f()" } else { Pick $NumLits } }
    12 { $f = Get-AnyVar 'fn1'; if ($f) { "$f($(Get-Expr num $n))" } else { Pick $NumLits } }
    13 { $r = Get-RecVar; if ($r) { "$($r.Var).$(Pick $r.Fields)" } else { Pick $NumLits } }
    14 { "$(Get-Expr str $n).IndexOf($(Pick $StrLits))" }
    15 { $a = Get-AnyVar 'arr'; if ($a) { "$a.IndexOf($(Get-Expr num $n))" } else { '-1' } }
    16 { "$(Get-Expr arr $n)[0..0].Length()" }
    default { if ($v) { $v } else { Pick $NumLits } }
  }
}

function Get-StrExpr([int]$d, [bool]$leaf) {
  $v = Get-AnyVar 'str'
  if ($leaf) { if ($v -and (Chance 60)) { return $v }; return Pick $StrLits }
  $n = $d + 1
  switch (Rn 16) {
    0 { "($(Get-Expr str $n) + $(Get-Expr str $n))" }
    1 { "str($(Get-Expr num $n))" }
    2 { "`"<`${$(Get-Expr num $n)}|`${$(Get-Expr str $n)}>`"" }
    3 { "$(Get-Expr str $n).Upper()" }
    4 { "$(Get-Expr str $n).Lower()" }
    5 { "$(Get-Expr str $n).Trim()" }
    6 { $find = Pick @($StrLits | Where-Object { $_ -ne '""' }); "$(Get-Expr str $n).Replace($find, $(Pick $StrLits))" }
    7 { "$(Pick $StrLits).Repeat($(Rn 4))" }
    8 { $a = Get-AnyVar 'arr'; $sep = Pick @('","', '""', '" - "'); if ($a) { "$a.Join($sep)" } else { '[1, 2].Join("+")' } }
    9 { "($(Get-Expr str $n) + `"xy`")[1..1]" }
    10 { "($(Get-Expr str $n) + `"xyz`")[-2..-1]" }
    11 { "type($(Get-Expr (Pick $Types) $n))" }
    12 { $dd = Get-AnyVar 'dict'; if ($dd) { "$dd.Keys().Join(`",`")" } else { '"k"' } }
    13 { "str($(Get-Expr bool $n))" }
    14 { "`"`${`"`${$(Get-Expr num $n)}`"}`"" }
    default { if ($v) { $v } else { Pick $StrLits } }
  }
}

function Get-BoolExpr([int]$d, [bool]$leaf) {
  $v = Get-AnyVar 'bool'
  if ($leaf) { if ($v -and (Chance 50)) { return $v }; return Pick @('true', 'false') }
  $n = $d + 1
  switch (Rn 12) {
    0 { "($(Get-Expr num $n) < $(Get-Expr num $n))" }
    1 { "($(Get-Expr num $n) >= $(Get-Expr num $n))" }
    2 { $t = Pick @('num', 'str', 'bool'); "($(Get-Expr $t $n) == $(Get-Expr $t $n))" }
    3 { $t = Pick @('num', 'str'); "($(Get-Expr $t $n) != $(Get-Expr $t $n))" }
    4 { "!$(Get-Expr bool $n)" }
    5 { "($(Get-Expr bool $n) and $(Get-Expr bool $n))" }
    6 { "($(Get-Expr bool $n) or $(Get-Expr bool $n))" }
    7 { "$(Get-Expr str $n).Contains($(Pick $StrLits))" }
    8 { "$(Get-Expr str $n).StartsWith($(Pick $StrLits))" }
    9 { $a = Get-AnyVar 'arr'; if ($a) { "$a.Contains($(Get-Expr num $n))" } else { 'false' } }
    10 { $dd = Get-AnyVar 'dict'; if ($dd) { "$dd.Has($(Pick @('"a"', '"z"', '"k1"')))" } else { 'true' } }
    default { if ($v) { $v } else { 'true' } }
  }
}

# Arrays hold numbers and are never empty.
function Get-ArrExpr([int]$d, [bool]$leaf) {
  $v = Get-AnyVar 'arr'
  if ($leaf -and $v -and (Chance 70)) { return $v }
  $n = [Math]::Max($d + 1, 2)
  switch (Rn 5) {
    0 { if ($v) { "$($v)[0..0]" } else { '[0]' } }
    1 { if ($v) { "$($v)[0...$v.Length()]" } else { '[1, 1]' } }
    default { '[' + ((1..(1 + (Rn 4)) | ForEach-Object { Get-Expr num $n }) -join ', ') + ']' }
  }
}

# Dictionaries map "a", "b", "c" (always present) and maybe more to numbers.
function Get-DictExpr([int]$d, [bool]$leaf) {
  $v = Get-AnyVar 'dict'
  if ($leaf -and $v -and (Chance 70)) { return $v }
  $n = [Math]::Max($d + 1, 2)
  "[`"a`": $(Get-Expr num $n), `"b`": $(Get-Expr num $n), `"c`": $(Get-Expr num $n)]"
}

function Get-FnExpr([int]$arity, [int]$d, [bool]$leaf) {
  $v = Get-AnyVar "fn$arity"
  if (($leaf -or $G.Budget -le 0) -and $v) { return $v }
  if ($G.Budget -le 0) { if ($arity -eq 0) { return 'fun() { return 1; }' }; return 'fun(x) { return x; }' }
  # A lambda: its body is a few statements in a new function scope that can
  # read and write the enclosing variables (upvalues).
  $p = New-Name 'p'
  $saved = $G.Out
  $G.Out = [Collections.Generic.List[string]]::new()
  $indent = $G.Indent; $G.Indent = 0
  Push-Scope
  if ($arity -eq 1) { Add-Var $p 'num' }
  $G.InFunction++
  $loops = $G.LoopDepth; $G.LoopDepth = 0
  for ($i = 0; $i -lt 1 + (Rn 3); $i++) { New-Stmt 2 }
  Emit "return $(Get-Expr num 1);"
  $G.LoopDepth = $loops
  $G.InFunction--
  Pop-Scope
  $body = $G.Out -join ' '
  $G.Out = $saved; $G.Indent = $indent
  if ($arity -eq 1) { "fun($p) { $body }" } else { "fun() { $body }" }
}

function Get-RecVar {
  $all = @()
  foreach ($rec in $G.Records) {
    foreach ($v in (Get-Vars "rec:$($rec.Name)")) { $all += @{ Var = $v; Fields = $rec.Fields } }
  }
  if ($all.Count -eq 0) { return $null }
  Pick $all
}

function Get-RecExpr([string]$type, [int]$d) {
  $name = $type.Substring(4)
  $v = Get-AnyVar $type
  if ($v -and (Chance 50)) { return $v }
  $rec = $G.Records | Where-Object Name -eq $name
  "$name(" + (($rec.Fields | ForEach-Object { Get-Expr num ($d + 1) }) -join ', ') + ')'
}

# ---------------------------------------------------------------- statements

# A loop counter nobody else touches.
function Get-LoopCount { 1 + (Rn ([Math]::Max(1, 5 - $G.LoopDepth))) }

function New-Block([int]$depth, [int]$count) {
  Emit '{'
  $G.Indent++
  Push-Scope
  for ($i = 0; $i -lt $count; $i++) { New-Stmt $depth }
  Pop-Scope
  $G.Indent--
  Emit '}'
}

function New-Stmt([int]$depth) {
  $G.Budget--
  if ($G.Budget -le 0 -or $depth -le 0) { Emit "print $(Get-Expr (Pick @('num','str','bool')) 1);"; return }
  $d = $depth - 1
  switch (Rn 30) {
    { $_ -le 3 } { Emit "print $(Get-Expr (Pick ($Types + @('num', 'str'))) 0);"; break }
    { $_ -le 7 } { New-VarDecl; break }
    8 { $v = Get-AssignNum; if ($v) { Emit "$v = $(Get-Expr num 1);" } else { New-VarDecl }; break }
    9 { $v = Get-AssignNum; if ($v) { Emit "$v $(Pick @('+=','-=','*=')) $(Get-Expr num 2);" } else { New-VarDecl }; break }
    10 { New-StrAssign; break }
    11 { New-ArrStmt; break }
    12 { New-DictStmt; break }
    13 { $r = Get-RecVar; if ($r) { Emit "$($r.Var).$(Pick $r.Fields) = $(Get-Expr num 1);" } else { New-RecDecl }; break }
    14 { Emit "if ($(Get-Expr bool 1))"; New-Block $d (1 + (Rn 3)); if (Chance 50) { Emit 'else'; New-Block $d (1 + (Rn 2)) }; break }
    15 { New-While $d; break }
    16 { New-For $d; break }
    17 { New-ForIn $d; break }
    18 { New-FunDecl $d; break }
    19 { New-Counter; break }
    20 { New-Recursive; break }
    21 { New-Pcall $d; break }
    22 { New-Fiber $d; break }
    23 { New-Block $d (1 + (Rn 3)); break }
    24 { if ($G.InFunction -gt 0 -and (Chance 30)) { Emit "if ($(Get-Expr bool 1)) return $(Get-Expr num 1);" } else { Emit "print $(Get-Expr num 0);" }; break }
    25 { if (Chance 30) { Emit 'collectGarbage();' } else { Emit "print `"`${$(Get-Expr num 1)} and `${$(Get-Expr str 1)}`";" }; break }
    26 { New-RecDecl; break }
    27 { $f = Get-AnyVar 'fn1'; if ($f) { Emit "$f($(Get-Expr num 1));" } else { New-FunDecl $d }; break }
    28 { New-Chaos; break }
    default { Emit "print $(Get-Expr num 1);" }
  }
}

function New-VarDecl {
  $t = Pick $Types
  if ($G.Records.Count -gt 0 -and (Chance 15)) { $t = "rec:$((Pick $G.Records).Name)" }
  $e = Get-Expr $t 0
  $name = New-Name 'v'
  Emit "var $name = $e;"
  Add-Var $name $t
}

# Strings can double on every pass of a loop, so cap them after assigning.
function New-StrAssign {
  $v = Get-AnyVar 'str'
  if (-not $v) { New-VarDecl; return }
  if (Chance 50) { Emit "$v += $(Pick $StrLits);" } else { Emit "$v = $(Get-Expr str 1);" }
  Emit "if ($v.Length() > 200) $v = $v.Substr(0, 50);"
}

function New-ArrStmt {
  $a = Get-AnyVar 'arr'
  if (-not $a) { New-VarDecl; return }
  $growOk = -not $G.Iterating.ContainsKey($a)
  $k = Rn 10
  if (-not $growOk -and $k -le 2) { $k = 3 + (Rn 7) }
  switch ($k) {
    # Growth is capped: a function called from inside a for-in over this
    # array may push to it on every pass.
    0 { Emit "if ($a.Length() < 400) $a.Push($(Get-Expr num 1));" }
    1 { Emit "if ($a.Length() < 400) $a.Insert($(Rn 2), $(Get-Expr num 1));" }
    2 { Emit "if ($a.Length() < 400) $a.Push($a.Length());" }
    3 { Emit "$($a)[0] = $(Get-Expr num 1);" }
    4 { Emit "$($a)[-1] = $(Get-Expr num 1);" }
    5 { Emit "if ($a.Length() > 1) $a.Pop();" }
    6 { Emit "if ($a.Length() > 1) $a.Remove(0);" }
    7 { Emit "$a.Reverse();" }
    8 { Emit "$a.Sort();" }
    default { Emit "print $a.Join(`",`");" }
  }
}

function New-DictStmt {
  $dd = Get-AnyVar 'dict'
  if (-not $dd) { New-VarDecl; return }
  $growOk = -not $G.Iterating.ContainsKey($dd)
  switch (Rn 5) {
    0 { Emit "$($dd)[`"$(Pick @('a','b','c'))`"] = $(Get-Expr num 1);" }
    1 { if ($growOk) { Emit "$($dd)[`"k`" + str($(Rn 20))] = $(Get-Expr num 1);" } else { Emit "$($dd)[`"a`"] = 0;" } }
    2 { Emit "$dd.Delete(`"k$(Rn 20)`");" }
    3 { Emit "print $dd.Size();" }
    default { Emit "print $dd.Has(`"k1`");" }
  }
}

function New-RecDecl {
  # Records are declared at the top level only.
  if ($G.Scopes.Count -gt 1 -or $G.Records.Count -ge 3) { New-VarDecl; return }
  $name = New-Name 'Rec'
  $fields = @(1..(1 + (Rn 3)) | ForEach-Object { "f$_" })
  Emit "record $name($($fields -join ', '));"
  $G.Records += @{ Name = $name; Fields = $fields }
  $v = New-Name 'r'
  Emit "var $v = $name($(($fields | ForEach-Object { Get-Expr num 1 }) -join ', '));"
  Add-Var $v "rec:$name"
}

function New-While([int]$d) {
  $i = New-Name 'i'
  Emit "var $i = 0;"
  Emit "while ($i < $(Get-LoopCount)) {"
  $G.Indent++; $G.LoopDepth++
  Push-Scope
  for ($k = 0; $k -lt 1 + (Rn 3); $k++) { New-Stmt $d }
  Pop-Scope
  Emit "$i = $i + 1;"
  $G.LoopDepth--; $G.Indent--
  Emit '}'
}

function New-For([int]$d) {
  $i = New-Name 'i'
  Emit "for (var $i = 0; $i < $(Get-LoopCount); $i = $i + 1) {"
  $G.Indent++; $G.LoopDepth++
  Push-Scope
  Add-Var $i 'num'
  $G.ReadOnly[$i] = 1   # readable, never assigned: the loop has to end
  for ($k = 0; $k -lt 1 + (Rn 3); $k++) { New-Stmt $d }
  Pop-Scope
  $G.LoopDepth--; $G.Indent--
  Emit '}'
}

function New-ForIn([int]$d) {
  $x = New-Name 'x'
  $what = Rn 5
  $iter = $null; $xt = 'num'
  switch ($what) {
    0 { $iter = Get-AnyVar 'arr'; if (-not $iter) { $iter = '[1, 2, 3]' } }
    1 { $iter = Get-AnyVar 'dict'; $xt = 'str'; if (-not $iter) { $iter = '["a": 1]' } }
    2 { $iter = "$(Get-Expr str 1)"; $xt = 'str' }
    3 { $lo = Rn 3; $iter = "$lo..$($lo + (Get-LoopCount) - 1)" }
    default { $lo = Rn 3; $iter = "$lo...$($lo + (Get-LoopCount))" }
  }
  # Strings can be long; walk at most a slice of them.
  if ($what -eq 2) { $iter = "($iter + `"!!!!!!`")[0..$(Rn 6)]" }
  Emit "for ($x in $iter) {"
  $G.Indent++; $G.LoopDepth++
  $marked = $iter -match '^\w+$'
  if ($marked) { $G.Iterating[$iter] = 1 }
  Push-Scope
  Add-Var $x $xt
  for ($k = 0; $k -lt 1 + (Rn 3); $k++) { New-Stmt $d }
  Pop-Scope
  if ($marked) { $G.Iterating.Remove($iter) }
  $G.LoopDepth--; $G.Indent--
  Emit '}'
}

# 300 distinct number constants. A chunk can name 256 constants in one byte;
# everything after this line in the same function (property names, method
# names, closures, records, globals) needs the *_LONG opcodes, which
# nothing else reaches (the coverage report showed them all unreached).
function New-ConstPad {
  # Three literals: one array literal can hold at most 255 elements.
  $base = 1000 + (Rn 100000)
  foreach ($part in 0..2) {
    $k = New-Name 'pad'
    Emit "var $k = [$((0..99 | ForEach-Object { $base + $part * 100 + $_ }) -join ', ')];"
    Add-Var $k 'arr'
  }
}

function New-FunDecl([int]$d) {
  $name = New-Name 'f'
  $arity = Rn 2
  $p = New-Name 'p'
  Emit "fun $name($(if ($arity) { $p })) {"
  $G.Indent++; $G.InFunction++
  $loops = $G.LoopDepth; $G.LoopDepth = 0
  Push-Scope
  if ($arity) { Add-Var $p 'num' }
  if (Chance 15) { New-ConstPad }
  for ($k = 0; $k -lt 1 + (Rn 4); $k++) { New-Stmt $d }
  Emit "return $(Get-Expr num 1);"
  Pop-Scope
  $G.LoopDepth = $loops
  $G.InFunction--; $G.Indent--
  Emit '}'
  # Declared after the body: no function calls itself, so calls always end.
  Add-Var $name "fn$arity"
  if (Chance 60) { Emit "print $name($(if ($arity) { Get-Expr num 1 }));" }
}

# A closure factory: each call gets its own captured counter.
function New-Counter {
  $mk = New-Name 'mk'; $c = New-Name 'c'; $a = New-Name 'ca'; $b = New-Name 'cb'
  Emit "fun $mk(start) { var $c = start; return fun(step) { $c = $c + step; return $c; }; }"
  Emit "var $a = $mk($(Get-Expr num 1));"
  Emit "var $b = $mk($(Pick $NumLits));"
  Emit "$a(1); $b(2); $a(3);"
  Emit "print $a(0) - $b(0);"
  Add-Var $a 'fn1'; Add-Var $b 'fn1'
}

function New-Recursive {
  $f = New-Name 'rec'
  $n = Rn 3
  switch ($n) {
    0 { Emit "fun $f(n) { if (n < 2) return n; return $f(n - 1) + $f(n - 2); }"; Emit "print $f($(Rn 15));" }
    1 { Emit "fun $f(n, acc) { if (n <= 0) return acc; return $f(n - 1, acc + n); }"; Emit "print $f($(Rn 3000), 0);" }
    default { Emit "fun $f(n) { if (n <= 0) return [n]; var a = $f(n - 1); a.Push(n); return a; }"; Emit "print $f($(Rn 200)).Length();" }
  }
}

function New-Pcall([int]$d) {
  $r = New-Name 'pr'
  Emit "var $r = pcall(fun() {"
  $G.Indent++; $G.InFunction++
  $loops = $G.LoopDepth; $G.LoopDepth = 0
  Push-Scope
  for ($k = 0; $k -lt (Rn 3); $k++) { New-Stmt $d }
  # A runtime error from deep inside, half the time.
  $bad = Pick @(
    "error(`"boom `" + str($(Get-Expr num 1)));",
    'var z = [1][7];', 'var z = nil + 1;', 'var z = "a" - 1;', 'var z = 1; z();',
    'var z = fun(a) { return a; }; z(1, 2);', 'var z = [:]; print z.Nope();', 'var z = "s"; z.x = 1;',
    "error([`"code`": $(Rn 9)]);", 'var z = [1, 2][0.5];', 'var z = -[1];')
  if (Chance 50) { Emit "if ($(Get-Expr bool 1)) { $bad }" } elseif (Chance 50) { Emit $bad }
  Emit "return $(Get-Expr num 1);"
  Pop-Scope
  $G.LoopDepth = $loops
  $G.InFunction--; $G.Indent--
  Emit '});'
  Emit "if ($($r)[`"ok`"]) print `"ok`"; else print $($r)[`"error`"][`"message`"];"
}

function New-Fiber([int]$d) {
  $body = New-Name 'fb'; $f = New-Name 'fi'; $c = New-Name 'fc'; $h = New-Name 'fh'
  # A helper the fiber calls: yields happen inside a nested Lox call.
  Emit "fun $h(v) { fiberYield(v * 2); return v + 1; }"
  Emit "fun $body() {"
  $G.Indent++; $G.InFunction++
  $loops = $G.LoopDepth; $G.LoopDepth = 0
  Push-Scope
  $i = New-Name 'i'
  Emit "var $i = 0;"
  Emit "while ($i < $(Get-LoopCount)) {"
  $G.Indent++
  Emit "fiberYield($i);"
  if (Chance 60) { Emit "$i = $h($i);" } else { Emit "$i = $i + 1;" }
  Push-Scope
  if (Chance 50) { New-Stmt ([Math]::Min($d, 1)) }
  Pop-Scope
  $G.Indent--
  Emit '}'
  Emit "return $(Get-Expr num 1);"
  Pop-Scope
  $G.LoopDepth = $loops
  $G.InFunction--; $G.Indent--
  Emit '}'
  Emit "var $f = newFiber($body);"
  Emit "var $c = 0;"
  Emit "while (!fiberIsDone($f) and $c < 40) { print fiberResume($f); $c = $c + 1; }"
  if (Chance 30) { Emit "print fiberStatus($f);" }
}

# ---------------------------------------------------------------- risky snippets

# Self-contained snippets aimed at the VM's edges, each run through _c (a
# pcall that prints the outcome), so an error is part of the program but a
# crash, a leaked Delphi exception or a hang is still a finding.
$script:ChaosSnippets = @(
  # Fibers: yields across pcall and native callbacks, bad resumes, nesting.
  'var f = newFiber(fun() { var r = pcall(fun() { fiberYield(1); return 2; }); print r["ok"]; return 3; }); print fiberResume(f); print fiberStatus(f);',
  'var f = newFiber(fun() { return callWith(fun(x) { fiberYield(x); return x; }, 5); }); print fiberResume(f); print fiberStatus(f);',
  'var f = newFiber(fun() { return invoke(fun(a, b) { fiberYield(a); return b; }, 1, 2); }); print fiberResume(f);',
  'var f = newFiber(fun() { return 1; }); print fiberResume(f); print fiberResume(f);',
  'var f; f = newFiber(fun() { return fiberResume(f); }); print fiberResume(f);',
  'var inner = newFiber(fun() { fiberYield(1); fiberYield(2); return 3; }); var outer = newFiber(fun() { fiberYield(fiberResume(inner)); return fiberResume(inner); }); print fiberResume(outer); print fiberResume(outer); inner = nil; outer = nil; collectGarbage(); print "gc";',
  'var fs = []; for (i in 0...50) { var f = newFiber(fun() { var a = [i]; fiberYield(a); a.Push(i); return a; }); fiberResume(f); fs.Push(f); } collectGarbage(); print fiberResume(fs[7]).Length();',
  'fun down(n) { if (n <= 0) return 0; return down(n - 1) + 1; } var f = newFiber(fun() { return down(7000); }); print fiberResume(f);',
  'fun deep(n) { return deep(n + 1) + 1; } var f = newFiber(fun() { return pcall(fun() { return deep(0); })["ok"]; }); print fiberResume(f);',
  'fun deep(n) { return deep(n + 1); } deep(0);',
  'fun deep(n) { return [n] + deep(n + 1); } for (i in 0...5) print pcall(fun() { return deep(0); })["ok"];',
  'var f = newFiber(fun(x) { return x; }); print fiberResume(f, 5);',
  'print fiberResume(42);',
  'var f = newFiber(fun() { error("in fiber"); }); print fiberResume(f); print fiberStatus(f);',
  # Errors inside callbacks and handlers, deep pcall nesting.
  'print callWith(fun(x) { error("cb " + str(x)); }, 1);',
  'print invoke(fun(a, b) { return a + b; }, 1);',
  'print tryCatch(fun() { error("x"); }, fun(e) { error("in handler"); });',
  'print tryCatch(fun() { error(["code": 7]); }, fun(e) { return e; });',
  'fun nest(n) { if (n == 0) error("bottom"); return pcall(fun() { return nest(n - 1); }); } print nest(150)["ok"];',
  'print "${error("in interpolation")}";',
  'var r = pcall(fun() { return pcall(fun() { error("inner"); }); }); print r["ok"]; print r["value"];',
  # Invalid UTF-8 from byte slices, odd code points.
  'var s = "héllo日本"[1..1]; print s.Length(); print (s + "x").Upper(); print split(s, "").Length(); for (c in s) print c.Length(); print "${s}".Length(); print s.Replace(s, "z");',
  'var s = "日本"[0..1]; var d = [:]; d[s] = 1; d[s + ""] = 2; print d.Size(); print s == "日本"[0..1]; print s.Contains("日");',
  'print chr(55296).Length(); print chr(-1); print chr(1114112);',
  'print chr(1114111).Length(); print chr(0).Length(); print ("a" + chr(0) + "b").Length();',
  'var s = "🙂"; print s[1...3].Length(); print s[-1..-1].Lower(); print s.IndexOf(s[2..3]);',
  # Dictionary keys: numbers, booleans, nil, arrays, nan, -0.
  'var d = [1: "a", true: "b"]; d[nil] = "c"; d[[1]] = "d"; print d.Size(); print d[1]; print d[true];',
  'var d = [:]; d[0/0] = 1; d[0/0] = 2; print d.Size(); print d.Has(0/0); d[0] = "z"; print d[-0];',
  'var d = [:]; for (i in 0...300) d[i] = i; for (i in 0...290) d.Delete(i); for (i in 1000...1300) d[str(i)] = i; print d.Size(); print d[1299];',
  # Allocation limits.
  'var a = newArrayOfSize(200000, 1); a[199999] = 0; a.Sort(); print a[0]; print a.Length();',
  'print "ab".Repeat(100000).Length();',
  'print newArrayOfSize(-1, 0);',
  'print newArrayOfSize(1e308, 0);',
  'print "x".Repeat(1e308);',
  'print "x".Repeat(-1);',
  'print newArrayOfSize(0/0, 0);',
  # Sorting and comparisons of mixed values.
  'print [1, "a"].Sort();',
  'print [0/0, 1, -0, 0, -1/0, 1/0].Sort().Join(",");',
  'print ["b", "a", "", "日", "B"].Sort().Join(",");',
  'print "a" < "b";',
  'print [1] < [2];',
  # Values that contain themselves.
  'var a = [1]; a.Push(a); print a == a; print a.Contains(a); print a.Length(); print str(a).Length();',
  'var d = ["k": 1]; d["self"] = d; print d.Size(); print str(d).Length();',
  'var a = [1]; a.Push(a); print a.Join(",");',
  'var a = []; var b = [a]; a.Push(b); print a == b; collectGarbage(); print "ok";',
  # Slices at the edges.
  'print [1, 2, 3][2..0];',
  'print [1, 2, 3][-5..1];',
  'print "abc"[3..2];',
  'print [1][0...0].Length();',
  'print [1, 2, 3][0..1e308];',
  'print "abc"[0/0..1];',
  'print [1, 2, 3][1.5..2];',
  'var a = [5, 6, 7]; print a[4294967296];',
  'var a = [5, 6, 7]; a[-4294967297] = 1; print a;',
  'print "abc"[1/0];',
  # Records used wrongly.
  'record P(x); var p = P(1); p.y = 2;',
  'record P(x); print P();',
  'record P(x); print P(1).x.x;',
  'record P(x); var p = P(1); print p == P(1); print str(p); print type(p);',
  # Closures over loop variables, with collections in between.
  'var fs = []; for (var i = 0; i < 40; i = i + 1) { var j = i; fs.Push(fun() { return j; }); if (i % 7 == 0) collectGarbage(); } var t = 0; for (f in fs) t = t + f(); print t;',
  'fun mk() { var xs = []; for (i in 0...30) { var v = [i]; xs.Push(fun() { v.Push(1); return v.Length(); }); } return xs; } var xs = mk(); collectGarbage(); print xs[29]() + xs[0]();',
  # Mutating a collection while walking it.
  'var a = [1, 2, 3, 4, 5]; for (x in a) { a.Pop(); print x; } print a.Length();',
  'var a = [1, 2, 3]; for (x in a) { a.Clear(); print x; } print a.Length();',
  'var d = ["a": 1, "b": 2, "c": 3]; for (k in d) { d.Delete(k); } print d.Size();',
  'var d = ["a": 1]; var n = 0; for (k in d) { if (n < 50) d["k" + str(n)] = n; n = n + 1; } print n > 0;',
  'var a = [3, 1, 2]; for (x in a) { a.Sort(); a.Reverse(); } print a.Join(",");',
  # Numbers at the edges.
  'print 1e308 * 10; print -1e308 * 10; print 5e-324 / 2; print 1e308 % 3; print -0 == 0; print 1 / -0;',
  'print str(1e21); print str(1e-7); print numToString(0.1 + 0.2); print numToString(-0); print numToString(5e-324);',
  'print (0/0) == (0/0); print [0/0].Contains(0/0); print [0/0].IndexOf(0/0);',
  'print 9007199254740993 == 9007199254740992; print 2147483648 % 2; print -2147483649 % 7;'
)

function New-Chaos {
  $snip = Pick $ChaosSnippets
  Emit "_c(fun() { $snip });"
}

# ---------------------------------------------------------------- game programs

$script:Colors = @('rgb(255, 0, 0)', 'rgb(0, 255, 0)', 'rgba(0, 0, 255, 128)', 'rgb(255, 128, 0)',
  'rgba(10, 20, 30, 0)', 'rgba(255, 255, 255, 255)', 'rgba(0, 255, 255, frame % 256)', 'rgb(frame % 256, 0, 0)')

function Get-Coord { Pick @('e.x', 'e.y', 'e.x + 3', 'frame', '-50', '0', 'W - 1', 'H', '100000', '-2147483649', 'e.vx * 10', 'W / 2', '2147483647', '1e308', '-1e30', '0/0', 'e.x * 1e9') }

function Get-DrawCall {
  $c = Pick $Colors
  switch (Rn 12) {
    0 { "fillRect($(Get-Coord), $(Get-Coord), $(Pick @('4','0','-3','W','1')), $(Pick @('4','1','H','-1')), $c);" }
    1 { "drawRect($(Get-Coord), $(Get-Coord), 5, 5, $c);" }
    2 { "fillCircle($(Get-Coord), $(Get-Coord), $(Pick @('3','0','-2','40','1000')), $c);" }
    3 { "drawCircle($(Get-Coord), $(Get-Coord), $(Pick @('3','0','25')), $c);" }
    4 { "drawLine($(Get-Coord), $(Get-Coord), $(Get-Coord), $(Get-Coord), $c);" }
    5 { "drawPixel($(Get-Coord), $(Get-Coord), $c);" }
    6 { "fillTriangle($(Get-Coord), $(Get-Coord), $(Get-Coord), $(Get-Coord), $(Get-Coord), $(Get-Coord), $c);" }
    7 { $txt = Pick @('"hp ${e.hp}"', '"日本"', '""', '"🙂 x"', 'str(score)'); "drawText($(Get-Coord), $(Get-Coord), $txt, $(Pick @('1','2','0')), $c);" }
    8 { "setAlpha($(Pick @('0','128','255','-7','999')));" }
    9 { "setBlendMode($(Pick @('"normal"', '"add"', '"multiply"')));" }
    10 { "setCamera($(Pick @('0','-10','frame % 7')), $(Pick @('0','5','-frame')));" }
    default { "setClipRect($(Pick @('0','10','-5')), $(Pick @('0','10')), $(Pick @('W','20','0')), $(Pick @('H','20','1')));" }
  }
}

# A physics rule for one field of e, built from the entity and the frame.
function Get-RuleExpr {
  Pick @(
    'e.x + e.vx', 'e.y + e.vy', 'e.vx * -1', 'e.vy + 1', '(e.x + W) % W', '(e.y + H) % H', 'e.vx * 0.9',
    'e.hp - 1', 'e.x + (frame % 3) - 1', 'e.vy - e.vx', 'e.x / 2 + 1', 'e.y + e.hp')
}

function New-GameProgram {
  $w = Pick @(1, 2, 16, 64, 160, 320)
  $h = Pick @(1, 3, 16, 48, 120, 240)
  $frames = Pick @(5, 20, 60, 120)
  $cap = Pick @(5, 20, 60)
  $useSched = Chance 70
  Emit "var W = $w; var H = $h;"
  Emit "setCanvasSize(W, H);"
  if ($useSched) { Emit 'var sched = require("scheduler");' }
  Emit 'record Ent(x, y, vx, vy, hp, kind);'
  Emit 'var ents = [];'
  Emit 'var score = ["hits": 0, "spawned": 0, "died": 0];'
  Emit 'var log = [];'
  Emit 'fun spawn(x, y, k) {'
  Emit "  if (ents.Length() >= $cap) return nil;"
  Emit '  var e = Ent(x, y, (k % 5) - 2, (k % 3) - 1, 1 + k % 4, k % 3);'
  Emit '  ents.Push(e);'
  Emit '  score["spawned"] = score["spawned"] + 1;'
  Emit '  return e;'
  Emit '}'
  Emit "for (i in 0...$(1 + (Rn 8))) spawn(i * 7 % W, i * 5 % H, i);"

  # Some plain random state the frame can play with.
  Push-Scope
  Add-Var 'W' 'num'; Add-Var 'H' 'num'
  $G.Scopes[0]['ents'] = 'ents'; $G.Scopes[0]['score'] = 'dict-score'
  for ($k = 0; $k -lt 2 + (Rn 4); $k++) { New-VarDecl }

  if ($useSched) {
    # Tasks that wait on frames, spawn, mutate the entity list and stop.
    for ($t = 0; $t -lt 1 + (Rn 3); $t++) {
      $tn = New-Name 'task'
      Emit "var $tn = sched.spawn(fun() {"
      Emit "  for (k in 1..$(1 + (Rn 6))) {"
      Emit "    sched.waitFrames($(1 + (Rn 5)));"
      Emit "    $(Pick @('spawn(k % W, k % H, k);', 'if (ents.Length() > 0) ents[0].hp = 0;', 'log.Push("t${k}");', 'collectGarbage();', 'score["hits"] = score["hits"] + k;'))"
      Emit '  }'
      Emit "  return $(Rn 9);"
      Emit '});'
      if (Chance 25) { Emit "sched.spawn(fun() { sched.waitFrames($(Rn 10)); sched.cancel($tn); });" }
    }
    if (Chance 50) { Emit "sched.spawn(fun() { sched.waitUntil(fun() { return score[`"spawned`"] > $(Rn 12); }); log.Push(`"enough`"); });" }
  }

  Emit 'var frame = 0;'
  Emit "while (frame < $frames) {"
  $G.Indent++
  Emit "clearCanvas($(Pick @('rgb(0, 0, 0)', 'rgb(20, 20, 40)', 'rgba(255, 255, 255, 10)')));"
  Emit 'for (e in ents) {'
  $G.Indent++
  foreach ($f in @('x', 'y', 'vx', 'vy') | Where-Object { Chance 70 }) { Emit "e.$f = $(Get-RuleExpr);" }
  Emit 'if (e.x < 0 or e.x >= W) e.vx = -e.vx;'
  Emit 'if (e.y < 0 or e.y >= H) e.vy = -e.vy;'
  for ($k = 0; $k -lt 1 + (Rn 3); $k++) { Emit (Get-DrawCall) }
  $G.Indent--
  Emit '}'
  # Collisions: every pair, close ones lose a hit point.
  if (Chance 70) {
    Emit 'for (var a = 0; a < ents.Length(); a = a + 1) {'
    Emit '  for (var b = a + 1; b < ents.Length(); b = b + 1) {'
    Emit '    var p = ents[a]; var q = ents[b];'
    Emit "    if ((p.x - q.x) * (p.x - q.x) + (p.y - q.y) * (p.y - q.y) < $(Pick @(4, 16, 100))) { p.hp = p.hp - 1; q.hp = q.hp - 1; score[`"hits`"] = score[`"hits`"] + 1; }"
    Emit '  }'
    Emit '}'
  }
  # Despawning: two styles, rebuilding the list or removing in place.
  if (Chance 50) {
    Emit 'var alive = [];'
    Emit 'for (e in ents) { if (e.hp > 0) alive.Push(e); else score["died"] = score["died"] + 1; }'
    Emit 'ents = alive;'
  } else {
    Emit 'var j = ents.Length() - 1;'
    Emit 'while (j >= 0) { if (ents[j].hp <= 0) { ents.Remove(j); score["died"] = score["died"] + 1; } j = j - 1; }'
  }
  Emit "if (frame % $(1 + (Rn 6)) == 0) spawn(frame % W, (frame * 3) % H, frame);"
  for ($k = 0; $k -lt (Rn 3); $k++) { New-Stmt 2 }
  if (Chance 30) { Emit 'drawTextCentered(2, "score ${score["hits"]} n=${ents.Length()}", 1, rgb(255, 255, 0));' }
  if (Chance 20) { Emit 'resetDrawState();' }
  if (Chance 10) { Emit 'collectGarbage();' }
  if ($useSched) { Emit 'sched.tick();' }
  Emit 'present();'
  Emit 'frame = frame + 1;'
  $G.Indent--
  Emit '}'
  Pop-Scope
  Emit 'print ents.Length();'
  # An invariant: a wrong count is a VM bug (lost or duplicated array items).
  Emit 'assert(score["spawned"] - score["died"] == ents.Length(), "entity count");'
  Emit 'print log.Join(",");'
  if ($useSched) { Emit 'print sched.count();' }
  Emit 'print canvasHash();'
}

# ---------------------------------------------------------------- entry point

function New-GenProgram([int]$seed, [string]$kind = '') {
  New-GenState $seed
  if ($kind -eq '') { $kind = if (Chance 40) { 'game' } else { 'plain' } }
  Emit 'fun _c(f) { var r = pcall(f); if (r["ok"]) print "c ok"; else print "c " + str(r["error"]["message"]); }'
  if (Chance 25) { New-ConstPad }
  $G.Budget = 40 + (Rn 120)
  if ($kind -eq 'game') {
    $G.Budget = 20 + (Rn 30)
    New-GameProgram
  } else {
    for ($i = 0; $i -lt 8 + (Rn 25) -and $G.Budget -gt 0; $i++) { New-Stmt 4 }
  }
  Emit 'print "end";'
  [pscustomobject]@{ Kind = $kind; Text = ($G.Out -join "`n") + "`n" }
}
