# Native contract sweep: calls every native that is safe to fuzz (the same
# list fuzz.ps1 uses) with each odd value in each argument position, the
# other positions holding an ordinary value, every call inside pcall. Unlike
# the random fuzzer it covers every (native, position, value) combination.
#
#   pwsh fuzz/sweep.ps1                     # every native, release build
#   pwsh fuzz/sweep.ps1 -Only 'str|sub'     # natives whose name matches
#   pwsh fuzz/sweep.ps1 -Build checked
#
# A native passes when each call returns a value or reports a clean runtime
# error. Problems, written to Win64\Release\sweep\report.md:
#   leak   the error text says "<native>() raised E...": a Delphi exception
#          got out instead of a runtime error
#   slow   one call took longer than -SlowMs
#   crash  the process died or printed no result (found by re-running the
#          batch one call at a time)
#   hang   one call didn't finish within -TimeoutSec (likewise)

param(
  [ValidateSet('release', 'checked')]
  [string]$Build = 'release',
  [string]$Only = '',
  [int]$Workers = [Math]::Max(1, [Environment]::ProcessorCount - 1),
  [int]$BatchSize = 80,
  [int]$TimeoutSec = 20,
  [int]$SlowMs = 500
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$exes = @{
  release = Join-Path $repo 'Win64\Release\tryrepro\TryRepro.exe'
  checked = Join-Path $repo 'Win64\Release\fuzz-checked\TryRepro.exe'
}
$exe = $exes[$Build]
if (-not (Test-Path $exe)) { throw "No $Build build at $exe (see fuzz/README.md)." }
$work = Join-Path $repo "Win64\Release\sweep"
New-Item -ItemType Directory -Force $work | Out-Null
Get-ChildItem $work -Filter 'b*.lox' | Remove-Item

# Same rules as fuzz.ps1: natives with no effect outside the process.
$deny = '\b(appendFile|chdir|createDir|deleteFile|removeFile|removeDir|moveFile|copyFile|renameFile|exec\w*|writeCsv|writeFile|setClipboard|getClipboard|httpRequest|httpStart|testHttpServerStart|sqlExec|sql\w+|openTail|loadEnv|env|processEvents|processMessages|sleepMs|InjectObject|cust|items|StringList|require)\b'
$safeSources = '^(Natives/(Math|String|Array|DateTime|Dict|Conversion|Fiber|Introspection|TryCatch|Callback|Io|System)Natives\.pas|Natives/HashNatives\.pas|Graphics/GfxNatives\.pas|Graphics/LoxCanvas\.pas)$'
$unsafeNames = '(?i)^(abort|halt|env|loadEnv|setClipboard|getClipboard|sleepMs|ioWait)$|save|load|file|write|export|screenshot|read|run|loop|event|wait|window|simulate|^on[A-Z]'
$natives = @((Get-Content (Join-Path $repo 'vscode\suto-lox\natives.json') -Raw | ConvertFrom-Json) |
  Where-Object { $_.source -match $safeSources -and $_.name -notmatch $unsafeNames -and $_.name -notmatch $deny } |
  Where-Object { $Only -eq '' -or $_.name -match $Only } |
  Sort-Object name -Unique)

# Odd values, by name (the name goes in the report). SELF, DSELF, REC and
# IMG are set up in each program's prelude.
$odd = [ordered]@{
  'zero' = '0'; 'neg' = '-1'; 'frac' = '1.5'; 'neghalf' = '-0.5'; '2^31' = '2147483648'; '-2^31-1' = '-2147483649';
  '2^32' = '4294967296'; '2^53+1' = '9007199254740993'; '1e308' = '1e308'; '-1e308' = '-1e308'; 'denorm' = '5e-324';
  'nan' = '0/0'; 'inf' = '1/0'; '-inf' = '-1/0'; 'nil' = 'nil'; 'true' = 'true'; 'empty' = '""'; 'str' = '"x"';
  'long' = 'LONG'; 'nul' = '("a" + chr(0) + "b")'; 'badutf8' = '"é"[0..0]'; 'cjk' = '"日本🙂"'; 'arr0' = '[]';
  'arr' = '[1, 2, 3]'; 'arrnil' = '[nil]'; 'arrmix' = '[1, "a", nil, [2]]'; 'deep' = 'DEEP'; 'self' = 'SELF';
  'dict0' = '[:]'; 'dict' = '["a": 1]'; 'dself' = 'DSELF'; 'fn0' = 'fun() { return 1; }';
  'fnerr' = 'fun(a, b, c) { error("cb"); }'; 'fnyield' = 'fun(a) { fiberYield(a); return a; }';
  'fiber' = 'newFiber(fun() { return 1; })'; 'rec' = 'REC'; 'img' = 'IMG'; 'native' = 'str'
}
$baselines = @('1', '"a"', '[1, 2]')

$prelude = @'
var LONG = "y".Repeat(100000);
var DEEP = []; for (i in 0...500) DEEP = [DEEP];
var SELF = [1]; SELF.Push(SELF);
var DSELF = ["k": 1]; DSELF["self"] = DSELF;
record SweepRec(a, b);
var REC = SweepRec(1, 2);
var IMG = createImage(2, 2);
fun _s(id, f) {
  var t = clock();
  var r = pcall(f);
  var ms = (clock() - t) * 1000;
  if (r["ok"]) print "R|" + str(id) + "|ok|" + str(ms) + "|" + type(r["value"]);
  else print "R|" + str(id) + "|err|" + str(ms) + "|" + str(r["error"]["message"]);
  setCanvasSize(320, 240); resetDrawState(); clearClipRect(); setCamera(0, 0);
}
'@

# The calls: id, native, label, Lox source of the call.
$calls = [Collections.Generic.List[object]]::new()
function Add-Call([string]$name, [string]$label, [string[]]$argList) {
  $calls.Add([pscustomobject]@{ Id = $calls.Count; Native = $name; Label = $label; Src = "$name($($argList -join ', '))" })
}
foreach ($n in $natives) {
  $arity = [int]$n.arity
  $counts = if ($arity -lt 0) { 0..3 } else { @($arity) }
  foreach ($argc in $counts) {
    if ($argc -eq 0) { Add-Call $n.name 'no args' @(); continue }
    foreach ($base in $baselines) {
      for ($pos = 0; $pos -lt $argc; $pos++) {
        foreach ($kv in $odd.GetEnumerator()) {
          $a = @(for ($k = 0; $k -lt $argc; $k++) { if ($k -eq $pos) { $kv.Value } else { $base } })
          Add-Call $n.name "arg $($pos + 1)/$argc = $($kv.Key), others $base" $a
        }
      }
    }
    # Every position the same odd value.
    if ($argc -gt 1) {
      foreach ($kv in $odd.GetEnumerator()) { Add-Call $n.name "all $argc = $($kv.Key)" @(1..$argc | ForEach-Object { $kv.Value }) }
    }
  }
  # One argument too many for fixed-arity natives is the VM's check; for
  # variadic ones it's the native's own.
  if ($arity -lt 0) { Add-Call $n.name 'variadic, 6 args' @('1', '"a"', '[1]', 'nil', '0/0', '1e308') }
}
Write-Host "Sweeping $($natives.Count) natives, $($calls.Count) calls, $Build build."

function Invoke-Case([string]$exe, [string]$path, [int]$timeoutSec, [string]$lib) {
  $psi = [Diagnostics.ProcessStartInfo]::new($exe, "`"$path`"")
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.RedirectStandardInput = $true
  $psi.WorkingDirectory = Split-Path $path
  $psi.CreateNoWindow = $true
  $psi.Environment['SUTO_LIB'] = $lib
  $p = [Diagnostics.Process]::Start($psi)
  $p.StandardInput.Close()
  $o = $p.StandardOutput.ReadToEndAsync(); $e = $p.StandardError.ReadToEndAsync()
  $timedOut = -not $p.WaitForExit($timeoutSec * 1000)
  if ($timedOut) { try { $p.Kill($true) } catch {}; $p.WaitForExit(2000) | Out-Null }
  @{ TimedOut = $timedOut; Raw = $o.Result + $e.Result }
}

function Write-Batch([object[]]$batch, [string]$path) {
  $lines = @($prelude) + @($batch | ForEach-Object { "_s($($_.Id), fun() { return $($_.Src); });" }) + @('print "SWEEP-END";')
  [IO.File]::WriteAllText($path, ($lines -join "`n"))
}

$lib = Join-Path $repo 'lib'
$invoke = ${function:Invoke-Case}.ToString()
$results = @{}
$problems = [Collections.Generic.List[object]]::new()

function Read-Results([string]$raw) {
  foreach ($m in [regex]::Matches($raw, '(?m)^R\|(\d+)\|(ok|err)\|([^|]*)\|(.*)$')) {
    $results[[int]$m.Groups[1].Value] = [pscustomobject]@{ Status = $m.Groups[2].Value; Ms = [double]($m.Groups[3].Value -replace 'E', 'e'); Text = $m.Groups[4].Value.Trim() }
  }
}

# Batches, run in parallel.
$batches = @(for ($i = 0; $i -lt $calls.Count; $i += $BatchSize) { , @($calls[$i..([Math]::Min($i + $BatchSize, $calls.Count) - 1)]) })
$jobs = @(for ($b = 0; $b -lt $batches.Count; $b++) {
  $path = Join-Path $work "b$b.lox"
  Write-Batch $batches[$b] $path
  [pscustomobject]@{ Index = $b; Path = $path }
})
$out = $jobs | ForEach-Object -ThrottleLimit $Workers -Parallel {
  ${function:Invoke-Case} = $using:invoke
  $r = Invoke-Case $using:exe $_.Path $using:TimeoutSec $using:lib
  [pscustomobject]@{ Index = $_.Index; Result = $r }
}

# A batch that didn't reach its end (crash, hang, uncaught error) is re-run
# one call at a time to find the call responsible.
$retry = [Collections.Generic.List[object]]::new()
foreach ($o in $out) {
  Read-Results $o.Result.Raw
  if ($o.Result.TimedOut -or $o.Result.Raw -notmatch '(?m)^SWEEP-END') {
    foreach ($c in $batches[$o.Index]) { if (-not $results.ContainsKey($c.Id)) { $retry.Add($c) } }
  }
}
if ($retry.Count -gt 0) {
  Write-Host "Re-running $($retry.Count) calls one at a time."
  $single = @(foreach ($c in $retry) {
    $path = Join-Path $work "b_single_$($c.Id).lox"
    Write-Batch @($c) $path
    [pscustomobject]@{ Call = $c; Path = $path }
  })
  $singleOut = $single | ForEach-Object -ThrottleLimit $Workers -Parallel {
    ${function:Invoke-Case} = $using:invoke
    $r = Invoke-Case $using:exe $_.Path ([Math]::Min(10, $using:TimeoutSec)) $using:lib
    [pscustomobject]@{ Call = $_.Call; Result = $r }
  }
  foreach ($s in $singleOut) {
    Read-Results $s.Result.Raw
    if ($results.ContainsKey($s.Call.Id)) { continue }
    $raw = $s.Result.Raw
    $kind = if ($s.Result.TimedOut) { 'hang' } else { 'crash' }
    $last = (($raw -split "`r?`n") | Where-Object { $_ -match 'ERROR:|HOST EXCEPTION|raised|exception' } | Select-Object -First 1)
    if (-not $last) { $last = (($raw -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 1) }
    $problems.Add([pscustomobject]@{ Kind = $kind; Native = $s.Call.Native; Label = $s.Call.Label; Src = $s.Call.Src; Text = "$last".Trim() })
  }
}

foreach ($c in $calls) {
  if (-not $results.ContainsKey($c.Id)) { continue }
  $r = $results[$c.Id]
  if ($r.Text -match '\(\) raised E\w+') {
    $problems.Add([pscustomobject]@{ Kind = 'leak'; Native = $c.Native; Label = $c.Label; Src = $c.Src; Text = $r.Text })
  } elseif ($r.Ms -gt $SlowMs) {
    $problems.Add([pscustomobject]@{ Kind = 'slow'; Native = $c.Native; Label = $c.Label; Src = $c.Src; Text = ('{0:n0} ms' -f $r.Ms) })
  }
}

# Report: one line per (kind, native, problem text with numbers taken out),
# with the first example call.
$groups = $problems | Group-Object { "$($_.Kind)|$($_.Native)|" + ($_.Text -replace '\d+', 'N' -replace '\[line N\]', '') }
$report = @("# Native contract sweep", "", "$Build build, $($natives.Count) natives, $($calls.Count) calls, $($problems.Count) problem calls in $(@($groups).Count) groups.", "",
  '| Kind | Native | Calls | Example | Result |', '|---|---|---|---|---|')
foreach ($g in ($groups | Sort-Object { @{crash = 0; hang = 1; leak = 2; slow = 3}[$_.Group[0].Kind] }, { $_.Group[0].Native })) {
  $e = $g.Group[0]
  $src = $e.Src; if ($src.Length -gt 90) { $src = $src.Substring(0, 90) + '...' }
  $txt = $e.Text -replace '\|', '\|'; if ($txt.Length -gt 120) { $txt = $txt.Substring(0, 120) + '...' }
  $report += "| $($e.Kind) | $($e.Native) | $($g.Count) | ``$($src -replace '\|', '\|')`` ($($e.Label)) | $txt |"
}
$reportPath = Join-Path $work 'report.md'
Set-Content $reportPath ($report -join "`n") -Encoding utf8
# Every result, for reading by hand: a clean error with an odd message, or a
# call that quietly succeeded where it should have failed.
$tsv = foreach ($c in $calls) {
  $r = $results[$c.Id]
  if ($r) { "$($c.Native)`t$($c.Label)`t$($r.Status)`t$($r.Text)" } else { "$($c.Native)`t$($c.Label)`tmissing`t" }
}
Set-Content (Join-Path $work 'results.tsv') $tsv -Encoding utf8
$okCount = @($results.Values | Where-Object Status -eq 'ok').Count
$errCount = @($results.Values | Where-Object Status -eq 'err').Count
Write-Host "Done: $okCount returned, $errCount clean errors, $($problems.Count) problem calls in $(@($groups).Count) groups. Report: $reportPath"
Get-ChildItem $work -Filter 'b*.lox' | Remove-Item
