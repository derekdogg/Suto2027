# Builds the console host: Win64\Release\SutoCli.exe
#
#   pwsh -File cli\build.ps1                       # Release (optimised, no asserts)
#   pwsh -File cli\build.ps1 -Delphi D:\Delphi\23.0
#
# Needs the JEDI Code Library (process natives use JclSysUtils). It is looked
# up in the Delphi catalog repository; pass -Jcl to point somewhere else.

param(
  [string]$Delphi = 'C:\Delphi\23.0',
  [string]$Jcl = ''
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot

if ($Jcl -eq '') {
  $found = Get-ChildItem -Directory -Path (Join-Path $Delphi 'CatalogRepository') -Filter 'JEDICodeLibraryJCL*' -ErrorAction SilentlyContinue |
    Sort-Object Name -Descending | Select-Object -First 1
  if (-not $found) { throw "JCL not found under $Delphi\CatalogRepository; pass -Jcl <folder that contains source\common>" }
  $Jcl = $found.FullName
}
$jclSource = Join-Path $Jcl 'source'

$out = Join-Path $repo 'Win64\Release'
$dcu = Join-Path $out 'dcu-suto-cli'
New-Item -ItemType Directory -Force $dcu | Out-Null
$units = @("$repo\Core", "$repo\Natives", "$repo\Audio", "$jclSource\common", "$jclSource\windows") -join ';'
$includes = @("$jclSource\include", "$jclSource\common") -join ';'

Push-Location $PSScriptRoot
try {
  & (Join-Path $Delphi 'bin\dcc64.exe') -B -Q '-$O+' '-$C-' '-$R-' '-$Q-' `
    "-E$out" "-N0$dcu" '-NSSystem;Vcl;Winapi;System.Win;Data;FireDAC' `
    "-U$units" "-I$includes" SutoCli.dpr
  if ($LASTEXITCODE -ne 0) { throw "dcc64 failed with exit code $LASTEXITCODE" }
} finally {
  Pop-Location
}
Write-Host "Built $out\SutoCli.exe"
