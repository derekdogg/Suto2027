# Builds the console host: Win64\Release\SutoCli.exe
#
#   pwsh -File cli\build.ps1                       # Release (optimised, no asserts)
#   pwsh -File cli\build.ps1 -Delphi D:\Delphi\23.0

param([string]$Delphi = 'C:\Delphi\23.0')

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot

$out = Join-Path $repo 'Win64\Release'
$dcu = Join-Path $out 'dcu-suto-cli'
New-Item -ItemType Directory -Force $dcu | Out-Null
$units = @("$repo\Core", "$repo\Natives", "$repo\Audio") -join ';'

Push-Location $PSScriptRoot
try {
  & (Join-Path $Delphi 'bin\dcc64.exe') -B -Q '-$O+' '-$C-' '-$R-' '-$Q-' `
    "-E$out" "-N0$dcu" '-NSSystem;Vcl;Winapi;System.Win;Data;FireDAC' `
    "-U$units" SutoCli.dpr
  if ($LASTEXITCODE -ne 0) { throw "dcc64 failed with exit code $LASTEXITCODE" }
} finally {
  Pop-Location
}
Write-Host "Built $out\SutoCli.exe"
