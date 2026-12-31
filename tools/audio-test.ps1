# Builds and runs the audio engine core tests (tools\AudioCoreTest.dpr).
#
#   powershell -File tools\audio-test.ps1
#   powershell -File tools\audio-test.ps1 -Debug     # range/overflow checks on
#
# The exe goes to Win64\Release\audio-test (exes built elsewhere may be blocked
# by antivirus on some machines).

param(
  [string]$Delphi = 'C:\Delphi\23.0',
  [switch]$Debug
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$out = Join-Path $repo 'Win64\Release\audio-test'
$dcu = Join-Path $out 'dcu'
New-Item -ItemType Directory -Force $dcu | Out-Null

$opts = if ($Debug) { @('-$O-', '-$C+', '-$R+', '-$Q+') } else { @('-$O+', '-$C-') }
Push-Location $PSScriptRoot
try {
  & (Join-Path $Delphi 'bin\dcc64.exe') -B -Q @opts "-E$out" "-N0$dcu" '-NSSystem;Winapi' AudioCoreTest.dpr
  if ($LASTEXITCODE -ne 0) { throw "dcc64 failed with exit code $LASTEXITCODE" }
} finally {
  Pop-Location
}
& (Join-Path $out 'AudioCoreTest.exe')
exit $LASTEXITCODE
