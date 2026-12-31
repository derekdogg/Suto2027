# Suto fuzzer: mutates the test corpus, runs every mutant in TryRepro, and
# records anything that is not a clean result (OK, compile error, runtime
# error, halt) as a finding under fuzz/findings.
#
#   pwsh fuzz/fuzz.ps1                       # 10 minutes, release build
#   pwsh fuzz/fuzz.ps1 -Minutes 120 -Build checked
#   pwsh fuzz/fuzz.ps1 -Replay               # re-run every finding's repro
#   pwsh fuzz/fuzz.ps1 -Index                # rebuild FINDINGS.md only
#   pwsh fuzz/fuzz.ps1 -Build cov            # coverage-guided (fuzz/build-cov.ps1 first)
#   pwsh fuzz/fuzz.ps1 -CovReport            # write the coverage report only
#
# See fuzz/README.md for the finding format and the triage workflow.

param(
  [double]$Minutes = 10,
  [ValidateSet('release', 'checked', 'cov')]
  [string]$Build = 'release',
  [int]$Workers = [Math]::Max(1, [Environment]::ProcessorCount - 1),
  [int]$TimeoutSec = 5,
  [int]$Seed = 0,
  [int]$MinimizeBudget = 300,   # runs per new finding
  # mix: generated programs (plain and game), corpus mutants and native-call
  # programs; gen / mutate: only one source.
  [ValidateSet('mix', 'gen', 'mutate')]
  [string]$Mode = 'mix',
  [switch]$Replay,
  [switch]$Index,
  [switch]$CovReport,
  # Forget the saved coverage and corpus and start again from the tests.
  [switch]$CovReset
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$findingsDir = Join-Path $PSScriptRoot 'findings'
# Each fuzzer process gets its own folder, so two runs (release and checked)
# can go at once.
$work = Join-Path $repo "Win64\Release\fuzz-work\p$PID"
$exes = @{
  release = Join-Path $repo 'Win64\Release\tryrepro\TryRepro.exe'
  checked = Join-Path $repo 'Win64\Release\fuzz-checked\TryRepro.exe'
  cov     = Join-Path $repo 'Win64\Release\fuzz-cov\TryRepro.exe'
}
New-Item -ItemType Directory -Force $findingsDir, $work | Out-Null
if ($Seed -eq 0) { $Seed = Get-Random }
$rng = [Random]::new($Seed)
. (Join-Path $PSScriptRoot 'gen.ps1')

# ---------------------------------------------------------------- running

# Runs one .lox file and returns @{ Code; Error; Host; Exit; TimedOut; Raw }.
# With $covPath, the coverage build writes the blocks the run reached there.
function Invoke-Case([string]$exe, [string]$path, [int]$timeoutSec, [string]$covPath = '') {
  $psi = [Diagnostics.ProcessStartInfo]::new($exe, "`"$path`"")
  if ($covPath) { $psi.Environment['SUTO_COV'] = $covPath }
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.RedirectStandardInput = $true   # closed below: nothing can wait on input
  $psi.WorkingDirectory = Split-Path $path
  $psi.CreateNoWindow = $true
  $psi.Environment['SUTO_LIB'] = Join-Path $repo 'lib'
  $p = [Diagnostics.Process]::Start($psi)
  $p.StandardInput.Close()
  $outTask = $p.StandardOutput.ReadToEndAsync()
  $errTask = $p.StandardError.ReadToEndAsync()
  $timedOut = -not $p.WaitForExit($timeoutSec * 1000)
  if ($timedOut) { try { $p.Kill($true) } catch {} ; $p.WaitForExit(2000) | Out-Null }
  $raw = $outTask.Result + $errTask.Result
  $code = if ($raw -match '(?m)^CODE: (\S+)') { $Matches[1] } else { '' }
  $err = if ($raw -match '(?m)^ERROR: (.*)$') { $Matches[1].Trim() } else { '' }
  $hostEx = if ($raw -match '(?m)^HOST EXCEPTION: (.*)$') { $Matches[1].Trim() } else { '' }
  @{ Code = $code; Error = $err; Host = $hostEx; Exit = $(if ($timedOut) { -1 } else { $p.ExitCode });
     TimedOut = $timedOut; Raw = $raw }
}

# Strips what changes from run to run: addresses, line numbers, numbers.
function Get-Normalized([string]$s) {
  $s = $s -replace '\b(0x)?[0-9A-Fa-f]{8,16}\b', '<addr>'
  $s = $s -replace '\[line \d+\]', '[line N]'
  $s = $s -replace '\d+', 'N'
  if ($s.Length -gt 160) { $s = $s.Substring(0, 160) }
  $s
}

# The bug a run shows, or $null for a clean run.
#   kind: crash | host-exception | assert | native-exception | hang
#   generated programs also: rejected (a compile error) | uncaught (a runtime
#   error outside pcall); they always end, so any time-out is a hang.
function Get-Verdict($r, [string]$source, [bool]$gen = $false) {
  if ($r.TimedOut) {
    # Mutants with loops or sleeps time out legitimately; only a hang in a
    # program that can't loop is interesting.
    if (-not $gen -and $source -match '\b(while|for|sleep|sleepMs|fiberResume|run|tick|every|waitUntil)\b') { return $null }
    return @{ Kind = 'hang'; Severity = 'low'; Message = "no result after the timeout"; Sig = $(if ($gen) { 'hang|gen' } else { 'hang' }) }
  }
  if ($r.Code -eq '' -and $r.Host -eq '') {
    $last = (($r.Raw -split "`n") | Where-Object { $_.Trim() } | Select-Object -Last 1)
    $msg = "process ended without a result (exit $($r.Exit)) $last"
    return @{ Kind = 'crash'; Severity = 'high'; Message = $msg; Sig = 'crash|' + (Get-Normalized "exit $($r.Exit) $last") }
  }
  if ($r.Host -ne '') {
    $sev = if ($r.Host -match 'EAccessViolation|EInvalidPointer|EStackOverflow|EExternal|EPrivilege') { 'high' } else { 'medium' }
    $kind = if ($r.Host -match 'EAssertionFailed') { 'assert' } else { 'host-exception' }
    if ($kind -eq 'assert') { $sev = 'high' }
    return @{ Kind = $kind; Severity = $sev; Message = $r.Host; Sig = "$kind|" + (Get-Normalized $r.Host) }
  }
  if ($r.Error -match '(\w+)\(\) raised (E\w+)') {
    $cls = $Matches[2]
    $sev = if ($cls -match 'EAccessViolation|EInvalidPointer|EStackOverflow|EExternal|EAssertionFailed') { 'high' } else { 'medium' }
    return @{ Kind = 'native-exception'; Severity = $sev; Message = $r.Error; Sig = 'native-exception|' + (Get-Normalized $r.Error) }
  }
  # Call programs catch errors with pcall and print them, so a leaked Delphi
  # exception shows up in the output rather than as the run's error.
  if ($r.Raw -match '(?m)(\w+)\(\) raised (E\w+)[^\r\n]*') {
    $line = $Matches[0]
    $cls = $Matches[2]
    $sev = if ($cls -match 'EAccessViolation|EInvalidPointer|EStackOverflow|EExternal|EAssertionFailed') { 'high' } else { 'medium' }
    return @{ Kind = 'native-exception'; Severity = $sev; Message = $line; Sig = 'native-exception|' + (Get-Normalized $line) }
  }
  if ($r.Raw -match '(?m)^.*EAssertionFailed.*$|\.pas, line \d+') {
    return @{ Kind = 'assert'; Severity = 'high'; Message = $Matches[0]; Sig = 'assert|' + (Get-Normalized $Matches[0]) }
  }
  # A Delphi Assert names its source file ("... (Suto.pas, line 123)"); a
  # Lox assert() failing in a mutated test is just a runtime error.
  if ($r.Error -match 'EAssertionFailed|\.pas, line \d+|Access violation') {
    return @{ Kind = 'assert'; Severity = 'high'; Message = $r.Error; Sig = 'assert|' + (Get-Normalized $r.Error) }
  }
  # A generated program is valid and catches its own errors: either the
  # generator is wrong or Suto is. Both want looking at.
  if ($gen -and $r.Code -eq 'COMPILE_ERROR') {
    return @{ Kind = 'rejected'; Severity = 'medium'; Message = $r.Error; Sig = 'rejected|' + (Get-Normalized ($r.Error -replace '^\[line \d+\] ', '' -replace "'\w+'", "'X'")) }
  }
  if ($gen -and $r.Error -match 'Assertion failed') {
    # The generator's own invariants (an entity count, say): a wrong answer.
    return @{ Kind = 'wrong-result'; Severity = 'high'; Message = $r.Error; Sig = 'wrong-result|' + (Get-Normalized $r.Error) }
  }
  if ($gen -and $r.Code -ne 'OK') {
    return @{ Kind = 'uncaught'; Severity = 'medium'; Message = "$($r.Code) $($r.Error)"; Sig = 'uncaught|' + (Get-Normalized ($r.Error -replace "'\w+'", "'X'")) }
  }
  return $null
}

function Get-Id([string]$sig) {
  $sha = [Security.Cryptography.SHA1]::Create()
  ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($sig)) | ForEach-Object { $_.ToString('x2') }) -join '' |
    ForEach-Object { $_.Substring(0, 8) }
}

# ---------------------------------------------------------------- findings

function Read-Finding([string]$dir) {
  Get-Content (Join-Path $dir 'info.json') -Raw | ConvertFrom-Json -AsHashtable
}

function Get-FindingDirs {
  Get-ChildItem $findingsDir -Directory | Where-Object { Test-Path (Join-Path $_.FullName 'info.json') }
}

function Write-Finding($info) {
  $dir = Join-Path $findingsDir $info.id
  New-Item -ItemType Directory -Force $dir | Out-Null
  $json = $info | ConvertTo-Json -Depth 4
  # An editor or a virus scanner can hold the file for a moment.
  for ($try = 1; ; $try++) {
    try { [IO.File]::WriteAllText((Join-Path $dir 'info.json'), $json); break }
    catch [IO.IOException] { if ($try -ge 10) { throw }; Start-Sleep -Milliseconds 200 }
  }
}

function Write-Index {
  # A folder without info.json is a finding whose run was stopped mid-way.
  $rows = foreach ($d in Get-FindingDirs) {
    $i = Read-Finding $d.FullName
    [pscustomobject]$i
  }
  $order = @{ high = 0; medium = 1; low = 2 }
  $statusOrder = @{ open = 0; fixed = 1; wontfix = 2; duplicate = 3 }
  $rows = @($rows | Sort-Object { $statusOrder[$_.status] }, { $order[$_.severity] }, { -$_.hits })
  $lines = @(
    '# Fuzzer findings',
    '',
    'Generated by `fuzz/fuzz.ps1` (do not edit by hand: change `status` and `notes` in a',
    "finding's ``info.json``, then run ``pwsh fuzz/fuzz.ps1 -Index``). See ``fuzz/README.md``.",
    '',
    "Open: $(@($rows | Where-Object status -eq 'open').Count)  Fixed: $(@($rows | Where-Object status -eq 'fixed').Count)  Total: $($rows.Count)",
    '',
    '| Id | Status | Severity | Kind | Hits | Message | Repro |',
    '|---|---|---|---|---|---|---|'
  )
  foreach ($r in $rows) {
    $msg = ($r.message -replace '\|', '\|' -replace '\s+', ' ')
    if ($msg.Length -gt 110) { $msg = $msg.Substring(0, 110) + '...' }
    $lines += "| $($r.id) | $($r.status) | $($r.severity) | $($r.kind) | $($r.hits) | $msg | [repro](findings/$($r.id)/repro.lox) |"
  }
  Set-Content (Join-Path $PSScriptRoot 'FINDINGS.md') ($lines -join "`n") -Encoding utf8
}

# ---------------------------------------------------------------- minimizing

# Smallest program (by lines, then tokens) that still gives the same
# signature. Bounded by $MinimizeBudget runs.
function Get-Minimized([string]$src, [string]$sig, [string]$exe, [bool]$gen = $false) {
  $budget = $MinimizeBudget
  $probe = Join-Path $work 'minimize.lox'
  $same = {
    param($text)
    if ($script:budgetLeft -le 0) { return $false }
    $script:budgetLeft--
    [IO.File]::WriteAllText($probe, $text)
    $r = Invoke-Case $exe $probe $TimeoutSec
    $v = Get-Verdict $r $text $gen
    return ($null -ne $v -and $v.Sig -eq $sig)
  }
  $script:budgetLeft = $budget

  # Lines: remove chunks, halving the chunk size (ddmin-style).
  $lines = [Collections.Generic.List[string]]($src -split "`r?`n")
  $chunk = [Math]::Max(1, [int]($lines.Count / 2))
  while ($chunk -ge 1 -and $script:budgetLeft -gt 0) {
    $i = 0
    $removed = $false
    while ($i -lt $lines.Count -and $script:budgetLeft -gt 0) {
      $n = [Math]::Min($chunk, $lines.Count - $i)
      $try = [Collections.Generic.List[string]]::new($lines)
      $try.RemoveRange($i, $n)
      if (& $same ($try -join "`n")) { $lines = $try; $removed = $true }
      else { $i += $n }
    }
    if (-not $removed) { $chunk = [int]($chunk / 2) }
  }

  # Long runs of one character or short pattern ("((((", "-----",
  # "print 1; print 1; ..."): halve them while the bug still shows, to find
  # roughly how deep it has to go.
  $text = $lines -join "`n"
  $shrunk = $true
  while ($shrunk -and $script:budgetLeft -gt 0) {
    $shrunk = $false
    foreach ($m in [regex]::Matches($text, '(.{1,12}?)\1{15,}', 'Singleline')) {
      $unit = $m.Groups[1].Value
      $count = [int]($m.Length / $unit.Length)
      $try = $text.Substring(0, $m.Index) + ($unit * [int]($count / 2)) + $text.Substring($m.Index + $m.Length)
      if (& $same $try) { $text = $try; $shrunk = $true; break }
    }
  }
  $lines = [Collections.Generic.List[string]]($text -split "`r?`n")

  # Tokens: drop one token at a time.
  $text = $lines -join "`n"
  $tokens = [Collections.Generic.List[string]]([regex]::Matches($text, '"(?:[^"\\]|\\.)*"|\s+|\w+|\.\.\.|\.\.|[=!<>+\-*/]=|=>|\$\{|.', 'Singleline') | ForEach-Object Value)
  $i = 0
  while ($i -lt $tokens.Count -and $script:budgetLeft -gt 0) {
    if ($tokens[$i] -match '^\s+$') { $i++; continue }
    $try = [Collections.Generic.List[string]]::new($tokens)
    $try.RemoveAt($i)
    if (& $same ($try -join '')) { $tokens = $try } else { $i++ }
  }
  ($tokens -join '').Trim() + "`n"
}

# ---------------------------------------------------------------- mutating

# Corpus: every test that can't touch the machine (files, processes,
# network, clipboard, environment) and needs no host objects.
$deny = '\b(appendFile|chdir|createDir|deleteFile|removeFile|removeDir|moveFile|copyFile|renameFile|exec\w*|writeCsv|writeFile|setClipboard|getClipboard|httpRequest|httpStart|testHttpServerStart|sqlExec|sql\w+|openTail|loadEnv|env|processEvents|processMessages|sleepMs|InjectObject|cust|items|StringList|require)\b'
$corpus = @(Get-ChildItem (Join-Path $repo 'test') -Recurse -Filter *.lox | ForEach-Object {
  $t = [IO.File]::ReadAllText($_.FullName)
  if ($t -notmatch $deny -and $t.Length -lt 20000) { [pscustomobject]@{ Name = $_.FullName.Substring($repo.Length + 1); Text = $t } }
})

$interestingTokens = @(
  'var', 'fun', 'return', 'if', 'else', 'while', 'for', 'in', 'and', 'or', 'nil', 'true', 'false', 'print', 'record',
  '+', '-', '*', '/', '%', '==', '!=', '<', '<=', '>', '>=', '=', '+=', '-=', '*=', '/=', '!', '.', '..', '...',
  ',', ';', ':', '=>', '(', ')', '[', ']', '{', '}', '[:]', '[]',
  'str', 'pcall', 'error', 'invoke', 'callWith', 'collectGarbage', 'newFiber', 'fiberResume', 'fiberYield',
  'substr', 'charAt', 'split', 'arrayPush', 'arrayPop', 'newArrayOfSize', 'dictNew', 'type',
  '.Push(1)', '.Pop()', '.Sort()', '.Reverse()', '.Keys()', '.Length()', '.Join(",")', '.Replace("a","b")', '.Repeat(3)'
)
$interestingNumbers = @('0', '-1', '1', '255', '256', '-256', '65535', '65536', '2147483647', '2147483648',
  '-2147483649', '4294967296', '9007199254740993', '1e308', '-1e308', '1e-308', '1e400', '0.5', '-0', '-0.0')
$interestingStrings = @('""', '"${"', '"${}"', '"${1}${"', '"\"', '"\$"', '"${"${"${1}"}"}"', '"é"', '"\u"',
  ('"' + ('x' * 70000) + '"'), '"${[1,2][0..-1]}"', '"a\nb"')

# Natives to call with odd arguments: those with no side effects outside
# the process, from vscode/suto-lox/natives.json. Canvas and image natives
# are included (TryRepro draws into an off-screen buffer); anything touching
# files, sound, SQL, processes, the network or the event loop is not.
$safeSources = '^(Natives/(Math|String|Array|DateTime|Dict|Conversion|Fiber|Introspection|TryCatch|Callback|Io|System)Natives\.pas|Natives/HashNatives\.pas|Graphics/GfxNatives\.pas|Graphics/LoxCanvas\.pas)$'
$unsafeNames = '(?i)^(abort|halt|env|loadEnv|setClipboard|getClipboard|sleepMs|ioWait)$|save|load|file|write|export|screenshot|read|run|loop|event|wait|window|simulate|^on[A-Z]'
$natives = @((Get-Content (Join-Path $repo 'vscode\suto-lox\natives.json') -Raw | ConvertFrom-Json) |
  Where-Object { $_.source -match $safeSources -and $_.name -notmatch $unsafeNames -and $_.name -notmatch $deny })
$argPool = @('0', '-1', '1', '2.5', '255', '256', '65536', '-65537', '2147483648', '-2147483649', '4294967296',
  '1e308', '-1e308', '1e-320', '1' + ('0' * 308), '0/0', '1/0', '-1/0', '-0', 'nil', 'true', 'false', '""', '"x"', '"${1}"', '"é"',
  ('"' + ('y' * 5000) + '"'), '[]', '[1, 2, 3]', '["a", nil, 1]', '[:]', '["a": 1]', '[[1], [2]]',
  'fun() { return 1; }', 'fun(a, b) { return a; }', 'newFiber(fun() { return 1; })', 'str', 'newArrayOfSize(2, nil)')
$methods = @{
  '[3, 1, 2]' = @('Push', 'Pop', 'Get', 'Set', 'Length', 'Remove', 'Fill', 'Join', 'FindTrue', 'FindFalse', 'CountTrue',
                  'Contains', 'IndexOf', 'Insert', 'Clear', 'Reverse', 'Sort', 'Nope')
  '"hello world"' = @('Length', 'Substr', 'IndexOf', 'CharAt', 'CharCode', 'Compare', 'Upper', 'Lower', 'Trim', 'Split',
                      'Contains', 'StartsWith', 'EndsWith', 'Replace', 'Repeat', 'Nope')
  '["k": 1, "j": 2]' = @('Set', 'Get', 'Has', 'Delete', 'Keys', 'Values', 'Size', 'Equal', 'Equals', 'Nope')
}

function Get-Args([int]$arity) {
  $n = if ($arity -lt 0) { $rng.Next(0, 5) } elseif ($rng.Next(5) -eq 0) { [Math]::Max(0, $arity + $rng.Next(-1, 2)) } else { $arity }
  (@(for ($i = 0; $i -lt $n; $i++) { $argPool[$rng.Next($argPool.Count)] })) -join ', '
}

# One to three native or method calls with odd arguments, each on its own
# line so a runtime error in one is just the end of the run.
function Get-CallSnippet {
  $calls = @(for ($c = 0; $c -lt 1 + $rng.Next(3); $c++) {
    if ($rng.Next(3) -gt 0 -and $natives.Count -gt 0) {
      $nat = $natives[$rng.Next($natives.Count)]
      "print $($nat.name)($(Get-Args ([int]$nat.arity)));"
    } else {
      $recv = @($methods.Keys)[$rng.Next($methods.Count)]
      $m = $methods[$recv][$rng.Next($methods[$recv].Count)]
      "print $recv.$m($(Get-Args -1));"
    }
  })
  $calls -join "`n"
}

# Snippets aimed at classic bytecode-VM limits, and odd calls.
function Get-Snippet {
  $k = $rng.Next(16)
  if ($k -ge 10) { return Get-CallSnippet }
  switch ($k) {
    0 { $decls = (0..($rng.Next(250, 300)) | ForEach-Object { "var l$_ = $_;" }) -join ' '
        '{ ' + $decls + ' print l0; }' }                                                                # >255 locals
    1 { $items = (0..($rng.Next(250, 70000))) -join ','
        'var big = [' + $items + ']; print big.Length();' }                                            # many constants
    2 { $params = (0..($rng.Next(250, 260)) | ForEach-Object { "a$_" }) -join ','
        'fun f(' + $params + ') { return a0; }' }                                                       # >255 params
    3 { 'print ' + ('(' * $rng.Next(100, 5000)) + '1' + (')' * $rng.Next(100, 5000)) + ';' }          # deep nesting
    4 { 'print ' + ('-' * $rng.Next(100, 5000)) + '1;' }
    5 { 'fun r(n) { return r(n + 1); } r(0);' }                                                       # stack overflow
    6 { 'var a = []; ' + ('a = [a]; ' * $rng.Next(50, 3000)) + 'print str(a).Length();' }               # deep data
    7 { 'fun o() { var x = 1; ' + ('fun i() { x = x + 1; ' * $rng.Next(10, 300)) + ('} ' * 1) + '}' }  # deep closures (unbalanced on purpose)
    8 { 'if (true) { ' + ('print 1; ' * $rng.Next(5000, 25000)) + '}' }                                 # long jump
    default { 'var s = "' + ('${' * $rng.Next(5, 20)) + '1' + ('}' * $rng.Next(5, 20)) + '"; print s;' }  # deep interpolation
  }
}

function Get-Tokens([string]$text) {
  [regex]::Matches($text, '"(?:[^"\\]|\\.)*"|\s+|\d+(?:\.\d+)?|\w+|\.\.\.|\.\.|[=!<>+\-*/]=|=>|\$\{|.', 'Singleline') | ForEach-Object Value
}

function Get-CallProgram {
  $lines = @('fun _t(f) { var r = pcall(f); if (!r["ok"]) print r["error"]["message"]; }')
  for ($i = 0; $i -lt 20 + $rng.Next(21); $i++) {
    foreach ($call in (Get-CallSnippet) -split "`n") { $lines += "_t(fun() { $call });" }
  }
  [pscustomobject]@{ Source = '(call program)'; Ops = 'calls'; Text = ($lines -join "`n") }
}

# The next program to run: generated (fuzz/gen.ps1) or a corpus mutant.
function Get-Case {
  # With coverage, mutants of the coverage corpus are where new code is
  # found, so they get more of the runs.
  $genShare = switch ($Mode) { 'gen' { 100 } 'mutate' { 0 } default { if ($Build -eq 'cov') { 30 } else { 60 } } }
  if ($rng.Next(100) -lt $genShare) {
    $s = $rng.Next()
    $p = New-GenProgram $s
    return [pscustomobject]@{ Source = "(generated $($p.Kind), seed $s)"; Ops = "gen-$($p.Kind)"; Text = $p.Text; Gen = $true }
  }
  $m = Get-Mutant
  $m | Add-Member -NotePropertyName Gen -NotePropertyValue $false -PassThru
}

function Get-Mutant {
  if ($rng.Next(4) -eq 0) { return Get-CallProgram }
  # Coverage-guided: half the time, start from a program that reached code
  # nothing before it had (the tests, generated programs, earlier mutants).
  $base = if ($script:covCorpus.Count -gt 0 -and $rng.Next(2) -eq 0) {
    $script:covCorpus[$rng.Next($script:covCorpus.Count)]
  } else { $corpus[$rng.Next($corpus.Count)] }
  $text = $base.Text
  $steps = 1 + $rng.Next(5)
  $ops = @()
  for ($s = 0; $s -lt $steps; $s++) {
    $op = $rng.Next(11)
    $lines = [Collections.Generic.List[string]]($text -split "`r?`n")
    switch ($op) {
      0 { if ($lines.Count -gt 1) { $lines.RemoveAt($rng.Next($lines.Count)) }; $text = $lines -join "`n"; $ops += 'delete-line' }
      1 { $i = $rng.Next($lines.Count); $lines.Insert($i, $lines[$i]); $text = $lines -join "`n"; $ops += 'dup-line' }
      2 { $a = $rng.Next($lines.Count); $b = $rng.Next($lines.Count); $t = $lines[$a]; $lines[$a] = $lines[$b]; $lines[$b] = $t; $text = $lines -join "`n"; $ops += 'swap-lines' }
      3 { $other = ($corpus[$rng.Next($corpus.Count)].Text -split "`r?`n"); $k = $rng.Next($other.Count); $n = 1 + $rng.Next(5)
          $chunk = $other[$k..([Math]::Min($other.Count - 1, $k + $n))]; $lines.InsertRange($rng.Next($lines.Count + 1), [string[]]$chunk); $text = $lines -join "`n"; $ops += 'splice' }
      4 { $lines.Insert($rng.Next($lines.Count + 1), (Get-Snippet)); $text = $lines -join "`n"; $ops += 'snippet' }
      default {
        $tokens = [Collections.Generic.List[string]](Get-Tokens $text)
        $real = @(for ($i = 0; $i -lt $tokens.Count; $i++) { if ($tokens[$i] -notmatch '^\s+$') { $i } })
        if ($real.Count -eq 0) { break }
        $i = $real[$rng.Next($real.Count)]
        switch ($op) {
          5 { $tokens[$i] = $interestingTokens[$rng.Next($interestingTokens.Count)]; $ops += 'replace-token' }
          6 { $tokens.Insert($i, $interestingTokens[$rng.Next($interestingTokens.Count)] + ' '); $ops += 'insert-token' }
          7 { $tokens.RemoveAt($i); $ops += 'delete-token' }
          8 { $nums = @(for ($j = 0; $j -lt $tokens.Count; $j++) { if ($tokens[$j] -match '^\d') { $j } })
              if ($nums.Count) { $tokens[$nums[$rng.Next($nums.Count)]] = $interestingNumbers[$rng.Next($interestingNumbers.Count)] }; $ops += 'number' }
          9 { $strs = @(for ($j = 0; $j -lt $tokens.Count; $j++) { if ($tokens[$j] -match '^"') { $j } })
              if ($strs.Count) { $tokens[$strs[$rng.Next($strs.Count)]] = $interestingStrings[$rng.Next($interestingStrings.Count)] }; $ops += 'string' }
          default { $j = $real[$rng.Next($real.Count)]; $tokens[$i] = $tokens[$j]; $ops += 'copy-token' }
        }
        $text = $tokens -join ''
      }
    }
  }
  [pscustomobject]@{ Source = $base.Name; Ops = ($ops -join ','); Text = $text }
}

# ---------------------------------------------------------------- record

function Register-Finding($verdict, $mutant, [string]$exe, [string]$buildName) {
  $id = Get-Id $verdict.Sig
  $dir = Join-Path $findingsDir $id
  $now = (Get-Date).ToString('yyyy-MM-dd HH:mm')
  if (Test-Path (Join-Path $dir 'info.json')) {
    $info = Read-Finding $dir
    $info.hits = [int]$info.hits + 1
    $info.lastSeen = $now
    # Hangs all share one signature, so a later hit can be a different bug:
    # keep its program and where it came from.
    [IO.File]::WriteAllText((Join-Path $dir 'latest.lox'), $mutant.Text)
    $info.latestSource = $mutant.Source
    if ($info.status -eq 'fixed') { $info.status = 'open'; $info.notes = "Seen again $now after being marked fixed (see latest.lox). " + $info.notes }
    Write-Finding $info
    return $false
  }
  New-Item -ItemType Directory -Force $dir | Out-Null
  [IO.File]::WriteAllText((Join-Path $dir 'original.lox'), $mutant.Text)
  Write-Host "  new $($verdict.Severity) $($verdict.Kind) $id : $($verdict.Message)" -ForegroundColor Yellow
  $min = if ($verdict.Kind -eq 'hang') { $mutant.Text } else { Get-Minimized $mutant.Text $verdict.Sig $exe ([bool]$mutant.Gen) }
  [IO.File]::WriteAllText((Join-Path $dir 'repro.lox'), $min)
  Write-Finding ([ordered]@{
    id = $id; status = 'open'; severity = $verdict.Severity; kind = $verdict.Kind
    message = $verdict.Message; signature = $verdict.Sig
    build = $buildName; source = $mutant.Source; mutations = $mutant.Ops
    firstSeen = $now; lastSeen = $now; hits = 1; notes = ''
  })
  return $true
}

# ---------------------------------------------------------------- coverage

# The coverage build (fuzz/build-cov.ps1) writes one byte per code block,
# 1 if the run reached it. $covered is the union over every run so far, and
# the coverage corpus is every program that first reached some block. Both
# are kept in Win64\Release\fuzz-cov\state between runs, so coverage builds
# up over sessions; a rebuild that changes the block count starts again.
$covDir = Join-Path $repo 'Win64\Release\fuzz-cov'
$covState = Join-Path $covDir 'state'
$covCorpusDir = Join-Path $covState 'corpus'
$script:covCorpus = [Collections.Generic.List[object]]::new()
$script:covered = $null
$script:covNew = 0

Add-Type -TypeDefinition @'
public static class CovMap
{
    // Marks run's blocks in total; returns how many were new.
    public static int Merge(byte[] total, byte[] run)
    {
        int n = 0, len = System.Math.Min(total.Length, run.Length);
        for (int i = 0; i < len; i++)
            if (run[i] != 0 && total[i] == 0) { total[i] = 1; n++; }
        return n;
    }
    public static int Count(byte[] a)
    {
        int n = 0;
        foreach (byte b in a) if (b != 0) n++;
        return n;
    }
}
'@

function Get-CovBlocks {
  $tsv = Join-Path $covDir 'blocks.tsv'
  if (-not (Test-Path $tsv)) { throw "No blocks.tsv in ${covDir}: run pwsh fuzz/build-cov.ps1 first." }
  @(Import-Csv $tsv -Delimiter "`t" -Header Id, Unit, Line, Routine, Text)
}

function Read-CovState([int]$blockCount) {
  $bin = Join-Path $covState 'covered.bin'
  New-Item -ItemType Directory -Force $covCorpusDir | Out-Null
  if ($CovReset) {
    Remove-Item $bin -ErrorAction SilentlyContinue
    Get-ChildItem $covCorpusDir -Filter *.lox | Remove-Item
  }
  foreach ($f in Get-ChildItem $covCorpusDir -Filter *.lox) {
    $script:covCorpus.Add([pscustomobject]@{ Name = "cov:$($f.Name)"; Text = [IO.File]::ReadAllText($f.FullName) })
  }
  if (Test-Path $bin) {
    $b = [IO.File]::ReadAllBytes($bin)
    if ($b.Length -eq $blockCount) { $script:covered = $b; return $true }
    Write-Host "  The coverage build changed ($($b.Length) -> $blockCount blocks): measuring coverage again."
  }
  $script:covered = [byte[]]::new($blockCount)
  return $false
}

function Save-CovState {
  [IO.File]::WriteAllBytes((Join-Path $covState 'covered.bin'), $script:covered)
}

# Merges a run's coverage file; a program that reached new blocks joins the
# coverage corpus. Returns the number of new blocks.
function Add-Coverage([string]$covFile, [string]$text, [bool]$keep) {
  if (-not (Test-Path $covFile)) { return 0 }
  $run = [IO.File]::ReadAllBytes($covFile)
  Remove-Item $covFile -ErrorAction SilentlyContinue
  $n = [CovMap]::Merge($script:covered, $run)
  if ($n -gt 0 -and $keep) {
    $name = (Get-Id $text) + '.lox'
    [IO.File]::WriteAllText((Join-Path $covCorpusDir $name), $text)
    $script:covCorpus.Add([pscustomobject]@{ Name = "cov:$name"; Text = $text })
  }
  $n
}

function Format-CovTotal {
  $hit = [CovMap]::Count($script:covered)
  '{0}/{1} blocks ({2:P1})' -f $hit, $script:covered.Length, ($hit / [Math]::Max(1, $script:covered.Length))
}

# coverage.md beside the exe: each unit's share of blocks reached, then
# every block no run has reached, by routine, with its line and source.
# Blocks in fuzz/coverage-ignore.txt (unreachable by design) and arity
# checks the VM makes redundant are counted apart.
function Write-CovReport {
  $blocks = Get-CovBlocks
  $bin = Join-Path $covState 'covered.bin'
  if (-not $script:covered) {
    if (-not (Test-Path $bin)) { throw "No coverage yet: run pwsh fuzz/fuzz.ps1 -Build cov." }
    $script:covered = [IO.File]::ReadAllBytes($bin)
  }
  $ignore = @(Get-Content (Join-Path $PSScriptRoot 'coverage-ignore.txt') | Where-Object { $_ -match '^\s*[^#\s]' } | ForEach-Object {
    $p = $_.Trim() -split '\s+', 3
    [pscustomobject]@{ Unit = "^(?:$($p[0]))$"; Routine = "^(?:$($p[1]))$"; Reason = $p[2] }
  })
  foreach ($b in $blocks) {
    $b | Add-Member -NotePropertyName Hit -NotePropertyValue ($script:covered[[int]$b.Id] -ne 0)
    $why = ''
    foreach ($i in $ignore) { if ($b.Unit -match $i.Unit -and $b.Routine -match $i.Routine) { $why = 'ignored'; break } }
    # A fixed-arity native's own argument-count check: the VM checks the
    # count before the call, so the block can't run.
    if (-not $why -and $b.Text -match '^if \(?argCount\s*<>\s*\d+\)? then') { $why = 'arity' }
    $b | Add-Member -NotePropertyName Why -NotePropertyValue $why
  }
  $live = @($blocks | Where-Object { -not $_.Why })
  $liveHit = @($live | Where-Object Hit).Count
  $lines = @('# Fuzzer coverage', '',
    "Every fuzzer run so far with the coverage build reached $(Format-CovTotal).",
    ('Leaving out {0} blocks the fuzzer can''t reach by design (`fuzz/coverage-ignore.txt`) and {1} redundant arity checks, it reached **{2} of {3} ({4:P1})**.' -f
      @($blocks | Where-Object Why -eq 'ignored').Count, @($blocks | Where-Object Why -eq 'arity').Count, $liveHit, $live.Count, ($liveHit / [Math]::Max(1, $live.Count))),
    '', 'A block is a `begin ... end` the build compiles (see `fuzz/build-cov.ps1`).', '',
    '| Unit | Reachable blocks | Reached | Share | Left out |', '|---|---|---|---|---|')
  $byUnit = $blocks | Group-Object Unit | Sort-Object Name
  foreach ($u in $byUnit) {
    $l = @($u.Group | Where-Object { -not $_.Why })
    $h = @($l | Where-Object Hit).Count
    $share = if ($l.Count) { '{0:P0}' -f ($h / $l.Count) } else { '-' }
    $lines += '| {0} | {1} | {2} | {3} | {4} |' -f $u.Name, $l.Count, $h, $share, ($u.Count - $l.Count)
  }
  $lines += @('', '## Never reached', '', 'By routine: the line of each block no run has reached, and its source.', '')
  foreach ($u in $byUnit) {
    $miss = @($u.Group | Where-Object { -not $_.Why -and -not $_.Hit })
    if (-not $miss.Count) { continue }
    $lines += "### $($u.Name) ($($miss.Count) blocks)", ''
    foreach ($r in ($miss | Group-Object Routine)) {
      $name = if ($r.Name) { $r.Name } else { '(unit)' }
      $lines += "- ``$name``"
      foreach ($b in $r.Group) { $lines += "  - $($b.Line): ``$($b.Text -replace '`', "'")``" }
    }
    $lines += ''
  }
  $arity = @($blocks | Where-Object Why -eq 'arity')
  if ($arity.Count) {
    $lines += '## Redundant arity checks', '',
      "$($arity.Count) natives with a fixed arity check their argument count themselves, but the VM rejects a wrong count before calling them, so these blocks never run:", '',
      (($arity | ForEach-Object { "``$($_.Routine)``" }) -join ', '), ''
  }
  $path = Join-Path $covDir 'coverage.md'
  Set-Content $path ($lines -join "`n") -Encoding utf8
  $path
}

# Runs programs in parallel. Each case has Path (and, for the coverage
# build, Cov: where its coverage goes). Returns @{ Path; Result } per case.
function Invoke-Batch($cases, [string]$exe) {
  $invoke = ${function:Invoke-Case}.ToString()
  $cases | ForEach-Object -ThrottleLimit $Workers -Parallel {
    ${function:Invoke-Case} = $using:invoke
    $repo = $using:repo
    $r = Invoke-Case $using:exe $_.Path $using:TimeoutSec $_.Cov
    [pscustomobject]@{ Path = $_.Path; Result = $r }
  }
}

# The starting point: every corpus test and every saved coverage-corpus
# program, run once. Tests that reach new blocks join the coverage corpus.
function Initialize-Coverage([string]$exe) {
  $blocks = Get-CovBlocks
  $valid = Read-CovState $blocks.Count
  if ($valid) {
    Write-Host "  Coverage so far: $(Format-CovTotal); coverage corpus $($script:covCorpus.Count) programs."
    return
  }
  $seeds = @($corpus | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Text = $_.Text; Keep = $true } }) +
           @($script:covCorpus | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Text = $_.Text; Keep = $false } })
  Write-Host "  Measuring the starting coverage: $($seeds.Count) programs."
  $k = 0
  $cases = @(foreach ($s in $seeds) {
    $k++
    $path = Join-Path $work "seed_$k.lox"
    [IO.File]::WriteAllText($path, $s.Text)
    [pscustomobject]@{ Path = $path; Cov = "$path.cov"; Seed = $s }
  })
  foreach ($res in (Invoke-Batch $cases $exe)) {
    $c = $cases | Where-Object Path -eq $res.Path
    Add-Coverage $c.Cov $c.Seed.Text ($c.Seed.Keep -and -not $res.Result.TimedOut) | Out-Null
    Remove-Item $res.Path -ErrorAction SilentlyContinue
  }
  Save-CovState
  Write-Host "  Starting coverage: $(Format-CovTotal); coverage corpus $($script:covCorpus.Count) programs."
}

# ---------------------------------------------------------------- modes

if ($Index) { Write-Index; "Wrote fuzz/FINDINGS.md"; return }
if ($CovReport) { "Wrote $(Write-CovReport)"; return }

if ($Replay) {
  foreach ($d in Get-FindingDirs) {
    $info = Read-Finding $d.FullName
    $exe = $exes[$info.build]
    $probe = Join-Path $work 'replay.lox'
    $src = [IO.File]::ReadAllText((Join-Path $d.FullName 'repro.lox'))
    [IO.File]::WriteAllText($probe, $src)
    $v = Get-Verdict (Invoke-Case $exe $probe $TimeoutSec) $src ($info.source -like '(generated*')
    $still = $null -ne $v -and $v.Sig -eq $info.signature
    $state = if ($still) { 'reproduces' } elseif ($null -ne $v) { "changed: $($v.Kind) $($v.Message)" } else { 'no longer reproduces' }
    "{0}  {1,-8} {2,-7} {3}" -f $info.id, $info.status, $info.severity, $state
  }
  return
}

$exe = $exes[$Build]
if (-not (Test-Path $exe)) { throw "No $Build build at $exe (see fuzz/README.md)." }
Write-Host "Fuzzing with the $Build build for $Minutes min, $Workers workers, mode $Mode, seed $Seed, corpus $($corpus.Count) files."
if ($Build -eq 'cov') { Initialize-Coverage $exe }

$deadline = (Get-Date).AddMinutes($Minutes)
$runs = 0; $new = 0; $bad = 0
# How each kind of program ends: a low OK share means it mostly tests the
# parser.
$outcomes = [ordered]@{}
# With the coverage build: how many programs of each kind reached new code.
$covGain = @{}
function Format-Outcomes {
  ($outcomes.Keys | Sort-Object | ForEach-Object {
    $k = $_; $row = $outcomes[$k]; $total = ($row.Values | Measure-Object -Sum).Sum
    $gain = if ($covGain.ContainsKey($k)) { ", new coverage $($covGain[$k])" } else { '' }
    "  $k ${total}: " + (($row.Keys | Sort-Object | ForEach-Object { '{0} {1:P0}' -f $_, ($row[$_] / $total) }) -join ', ') + $gain
  }) -join "`n"
}
$batchNo = 0
$lastReport = Get-Date
while ((Get-Date) -lt $deadline) {
  $batchNo++
  $batch = @(for ($k = 0; $k -lt $Workers * 4; $k++) {
    $m = Get-Case
    $path = Join-Path $work ("case_{0}_{1}.lox" -f $batchNo, $k)
    [IO.File]::WriteAllText($path, $m.Text)
    $cov = if ($Build -eq 'cov') { "$path.cov" } else { '' }
    $m | Add-Member -NotePropertyName Path -NotePropertyValue $path -PassThru |
      Add-Member -NotePropertyName Cov -NotePropertyValue $cov -PassThru
  })
  $results = Invoke-Batch $batch $exe
  foreach ($res in $results) {
    $runs++
    $m = $batch | Where-Object Path -eq $res.Path
    $cat = if ($m.Gen) { $m.Ops } elseif ($m.Ops -eq 'calls') { 'calls' } else { 'mutant' }
    $end = if ($res.Result.TimedOut) { 'TIMEOUT' } elseif ($res.Result.Code) { ($res.Result.Code -split ' ')[0] } else { 'NONE' }
    if (-not $outcomes.Contains($cat)) { $outcomes[$cat] = @{} }
    $outcomes[$cat][$end] = 1 + [int]$outcomes[$cat][$end]
    $v = Get-Verdict $res.Result $m.Text ([bool]$m.Gen)
    # The checked build runs a full GC on every allocation, so a program that
    # allocates a lot can just be slow there. It's a hang only if the release
    # build doesn't finish it either.
    if ($null -ne $v -and $v.Kind -eq 'hang' -and $Build -eq 'checked' -and (Test-Path $exes.release)) {
      $rr = Invoke-Case $exes.release $res.Path $TimeoutSec
      if (-not $rr.TimedOut) { $v = $null; $outcomes[$cat]['SLOW-CHECKED'] = 1 + [int]$outcomes[$cat]['SLOW-CHECKED'] }
    }
    if ($null -ne $v) {
      $bad++
      if (Register-Finding $v $m $exe $Build) { $new++ }
    }
    if ($m.Cov) {
      # A finding is already kept, and a program that timed out is a poor
      # parent, so only clean runs join the coverage corpus.
      $gain = Add-Coverage $m.Cov $m.Text (($null -eq $v) -and -not $res.Result.TimedOut)
      if ($gain -gt 0) {
        $script:covNew += $gain
        $covGain[$cat] = 1 + [int]$covGain[$cat]
      }
    }
    Remove-Item $res.Path -ErrorAction SilentlyContinue
  }
  if (((Get-Date) - $lastReport).TotalSeconds -ge 30) {
    $covLine = if ($Build -eq 'cov') { Save-CovState; ", coverage $(Format-CovTotal), corpus $($script:covCorpus.Count)" } else { '' }
    Write-Host ("  {0} runs, {1} bad, {2} new findings{3}" -f $runs, $bad, $new, $covLine)
    $lastReport = Get-Date
  }
}
if ($Build -eq 'cov') {
  Save-CovState
  Write-Host "Coverage: $(Format-CovTotal), $($script:covNew) new blocks this run, coverage corpus $($script:covCorpus.Count) programs. Report: $(Write-CovReport)"
}
Write-Index
Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
Write-Host "Done: $runs runs, $bad bad results, $new new findings. See fuzz/FINDINGS.md."
Write-Host (Format-Outcomes)
