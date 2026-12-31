# Builds the headless test hosts used by run-tests.ps1 (and TryRepro by the fuzzer):
#
#   Win64\Release\tryrepro\TryRepro.exe       graphics without a window
#   Win64\Release\eventrepro\EventRepro.exe   the event engine and widgets
#
#   pwsh -File tools\build.ps1 [-Delphi D:\Delphi\23.0]

param([string]$Delphi = 'C:\Delphi\23.0')

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
Push-Location $PSScriptRoot
try {
  foreach ($name in 'TryRepro', 'EventRepro') {
    $out = Join-Path $repo "Win64\Release\$($name.ToLower())"
    New-Item -ItemType Directory -Force "$out\dcu" | Out-Null
    & (Join-Path $Delphi 'bin\dcc64.exe') -B -Q '-$O+' '-$C-' '-$R-' '-$Q-' "-E$out" "-N0$out\dcu" `
      '-NSSystem;Vcl;Winapi;System.Win;Data;Vcl.Imaging' "-U$repo\Core;$repo\Graphics;$repo\Game;$repo\Natives;$repo\Audio" "$name.dpr"
    if ($LASTEXITCODE -ne 0) { throw "dcc64 failed with exit code $LASTEXITCODE" }
    Write-Host "Built $out\$name.exe"
  }
} finally {
  Pop-Location
}
