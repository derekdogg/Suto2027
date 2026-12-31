# Runs the .lox tests and checks the expectations in their comments:
#
#   // expect: text                 a line of output, matched exactly and in order
#   // expect runtime error: text   the script stops with this error
#   // expect exit code: N          the script ends itself with abort(message, N)
#   // Error at ... / // [line N]   the script must not compile
#
#   pwsh -File tools\run-tests.ps1                       # everything
#   pwsh -File tools\run-tests.ps1 -Filter string,array  # folders under test\
#
# Most tests run in SutoCli. Graphics tests run in TryRepro, which draws into
# memory, and canvas, event, input and widget tests in EventRepro. Build them first:
# cli\build.ps1 and tools\build.ps1.
#
# Runs on a temporary copy of test\, so tests that write files leave no mess.
# Exit code 1 if any test fails.
param(
  [string[]]$Filter = @(),
  [string]$Bin = "$PSScriptRoot\..\Win64\Release",
  [int]$Parallel = 6,
  [int]$TimeoutSeconds = 60
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$cli = "$Bin\SutoCli.exe"; $graphics = "$Bin\tryrepro\TryRepro.exe"; $events = "$Bin\eventrepro\EventRepro.exe"
foreach ($exe in $cli, $graphics, $events) {
  if (-not (Test-Path $exe)) { throw "$exe not found: run cli\build.ps1 and tools\build.ps1 first" }
}
$Filter = @($Filter | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
$env:SUTO_LIB = Join-Path $repo 'lib'
$work = Join-Path ([IO.Path]::GetTempPath()) "suto-tests-$PID"
New-Item -ItemType Directory $work | Out-Null
$work = (Get-Item $work).FullName
$clock = [Diagnostics.Stopwatch]::StartNew()
try {
  Copy-Item (Join-Path $repo 'test') $work -Recurse
  $root = Join-Path $work 'test'
  $tests = Get-ChildItem $root -Recurse -Filter *.lox | Where-Object {
    $Filter.Count -eq 0 -or [IO.Path]::GetRelativePath($root, $_.FullName).Split('\')[0] -in $Filter }
  $results = $tests | ForEach-Object -ThrottleLimit $Parallel -Parallel {
    $file = $_.FullName; $name = [IO.Path]::GetRelativePath($using:root, $file); $folder = $name.Split('\')[0]
    $exe = if ($folder -in 'events', 'input', 'widgets', 'canvas') { $using:events }
      elseif ($folder -in 'gfx', 'sound', 'contracts' -or $_.Name -match 'gfx') { $using:graphics }
      else { $using:cli }

    $want = @(); $wantError = $null; $wantCompileError = $false; $wantCode = 0
    foreach ($line in [IO.File]::ReadAllLines($file)) {
      if ($line -match '// expect runtime error: (.*)$') { $wantError = $Matches[1].Trim(); $wantCode = 70 }
      elseif ($line -match '// expect exit code: (\d+)') { $wantCode = [int]$Matches[1] }
      elseif ($line -match '// expect: ?(.*)$') { $want += $Matches[1] }
      elseif ($line -match '// Error at|// \[c? ?line ') { $wantCompileError = $true }
    }
    if ($wantCompileError) { $wantCode = 65; $want = @() }

    $info = [Diagnostics.ProcessStartInfo]::new($exe)
    $info.ArgumentList.Add($file); $info.WorkingDirectory = $using:work
    $info.RedirectStandardOutput = $true; $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [Text.Encoding]::UTF8; $info.StandardErrorEncoding = [Text.Encoding]::UTF8
    $process = [Diagnostics.Process]::Start($info)
    $stdout = $process.StandardOutput.ReadToEndAsync(); $stderr = $process.StandardError.ReadToEndAsync()
    if ($process.WaitForExit($using:TimeoutSeconds * 1000)) { $code = $process.ExitCode } else { $process.Kill(); $code = 'timeout' }
    $text = $stdout.Result -replace "`r", ''; $errors = $stderr.Result -replace "`r", ''
    if ($exe -ne $using:cli -and $code -eq 0) {
      # TryRepro and EventRepro report the outcome on stdout, above the output.
      $head, $text = $text -split '(?m)^--- output ---\n', 2
      $errors = $head -replace '(?m)^(CODE: .*\n|ERROR: )', ''
      $code = if ($head -match 'CODE: OK') { 0 } elseif ($head -match 'CODE: COMPILE_ERROR') { 65 }
        elseif ($head -match 'CODE: RUNTIME_ERROR') { 70 } elseif ($head -match 'CODE: HALTED exit=(\d+)') { [int]$Matches[1] } else { 'none' }
    }
    $got = @("$text".TrimEnd("`n") -split "`n")
    $first = ($errors -split "`n")[0].Trim()
    # "file(4): error: message" also reads as "message [line 4]", as tests write it.
    $errors += [regex]::Replace($errors, '(?m)^.*?\((\d+)\): error: (.*)$', '$2 [line $1]')

    $why = ''
    if ($code -ne $wantCode) { $why = "expected exit code $wantCode, got $code $first" }
    elseif ($wantError -and -not $errors.Contains($wantError)) { $why = "expected error '$wantError', got '$first'" }
    elseif ($want.Count) {
      if ($got.Count -ne $want.Count) { $why = "expected $($want.Count) lines of output, got $($got.Count)" }
      for ($i = 0; -not $why -and $i -lt $want.Count; $i++) {
        if ($got[$i] -cne $want[$i]) { $why = "output line $($i + 1): expected '$($want[$i])', got '$($got[$i])'" }
      }
    }
    [pscustomobject]@{ Name = $name; Why = $why }
  }
} finally { Remove-Item $work -Recurse -Force }
$failed = @($results | Where-Object Why | Sort-Object Name)
$failed | ForEach-Object { "FAIL $($_.Name): $($_.Why)" }
"$(@($results).Count - $failed.Count) passed, $($failed.Count) failed ($([int]$clock.Elapsed.TotalSeconds) s)"
if ($failed.Count -or @($results).Count -eq 0) { exit 1 }
