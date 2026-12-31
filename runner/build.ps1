# Builds the game runner: Win64\Release\SutoRunner.exe
#
#   powershell -File runner\build.ps1                 # Release (optimised, no asserts)
#   powershell -File runner\build.ps1 -Delphi D:\Delphi\23.0

param([string]$Delphi = 'C:\Delphi\23.0')

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot

$out = Join-Path $repo 'Win64\Release'
$dcu = Join-Path $out 'dcu-suto-runner'
New-Item -ItemType Directory -Force $dcu | Out-Null

$units = @(
  (Join-Path $repo 'Core'),
  (Join-Path $repo 'Graphics'),
  (Join-Path $repo 'Game'),
  (Join-Path $repo 'Natives'),
  (Join-Path $repo 'Audio'),
  (Join-Path $repo 'cli')
) -join ';'

Push-Location $PSScriptRoot
try {
  # Manifest (common controls v6, per-monitor DPI) -> SutoRunner.res, which the .dpr links.
  & (Join-Path $Delphi 'bin\brcc32.exe') '-foSutoRunner.res' SutoRunner.rc | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "brcc32 failed with exit code $LASTEXITCODE" }

  & (Join-Path $Delphi 'bin\dcc64.exe') -B -Q '-$O+' '-$C-' '-$R-' '-$Q-' `
    "-E$out" "-N0$dcu" '-NSSystem;Vcl;Winapi;System.Win;Data;FireDAC;Vcl.Imaging' `
    "-U$units" "-R$repo\Game" SutoRunner.dpr
  if ($LASTEXITCODE -ne 0) { throw "dcc64 failed with exit code $LASTEXITCODE" }
} finally {
  Pop-Location
}
Write-Host "Built $out\SutoRunner.exe"
