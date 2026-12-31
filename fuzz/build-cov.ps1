# Builds the coverage build of TryRepro: Win64\Release\fuzz-cov\TryRepro.exe.
#
#   pwsh fuzz/build-cov.ps1
#
# Copies the interpreter's units into Win64\Release\fuzz-cov\src and puts a
# block marker after every `begin` that the build compiles:
#
#   begin  ->  begin CovHit[123] := 1;
#
# on the same line, so line numbers in errors don't move. A routine, an
# if/else branch with a begin, a loop body, a case arm with a begin: each is
# a block. (A branch that is a single statement without begin isn't one; the
# enclosing block covers it.) The generated unit SutoCov holds the CovHit
# array and, when the process ends, writes it to the file named by the
# SUTO_COV environment variable: one byte per block, 1 if it ran.
#
# blocks.tsv beside the exe maps each block to its unit, line and routine;
# fuzz.ps1 -Build cov uses both. See fuzz/README.md.

param(
  [string]$Jcl = 'C:\Delphi\23.0\CatalogRepository\JEDICodeLibraryJCL-2023.11\source',
  [string]$Dcc = 'C:\Delphi\23.0\bin\dcc64.exe'
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$out = Join-Path $repo 'Win64\Release\fuzz-cov'
$src = Join-Path $out 'src'
if (Test-Path $src) { Remove-Item -Recurse -Force $src }
New-Item -ItemType Directory -Force $src, (Join-Path $out 'dcu') | Out-Null

# The units the fuzzer exercises: the compiler and VM, the natives it calls,
# and the graphics engine. Audio, files, HTTP, SQL and the like stay
# uninstrumented: the fuzzer never calls them, so they would only pad the
# uncovered list.
$instrument = @(
  'Core\Suto.pas', 'Natives\NativeObjects.pas', 'Graphics\GfxCore.pas', 'Graphics\GfxRaster.pas', 'Graphics\GfxText.pas', 'Graphics\GfxNatives.pas', 'Graphics\LoxCanvas.pas'
) + @(Get-ChildItem (Join-Path $repo 'Natives') -Filter '*Natives.pas' |
  Where-Object Name -match '^(Array|Callback|Conversion|DateTime|Dict|Fiber|Introspection|Io|Math|String|System|TryCatch)Natives\.pas$' |
  ForEach-Object { "Natives\$($_.Name)" })

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Text;

public static class CovInstrument
{
    // Symbols defined in a Win64 release build. Any other {$IFDEF} is taken
    // as undefined; {$IF expr} and {$IFOPT} as true.
    static readonly HashSet<string> Defined = new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        { "MSWINDOWS", "WIN64", "CPUX64", "CPU64BITS", "UNICODE", "CONDITIONALEXPRESSIONS" };

    // Returns the instrumented text. Each block found is appended to
    // `blocks` as "id<TAB>unit<TAB>line<TAB>routine".
    public static string Run(string s, string unit, ref int nextId, List<string> blocks)
    {
        var sb = new StringBuilder(s.Length + s.Length / 4);
        // Conditional stack: active, and whether a branch was already taken.
        var active = new Stack<bool>();
        var taken = new Stack<bool>();
        bool on = true;
        int line = 1;
        string routine = "";
        bool usesDone = false;
        int i = 0, n = s.Length;
        while (i < n)
        {
            char c = s[i];
            if (c == '\n') { line++; sb.Append(c); i++; continue; }
            if (c == '/' && i + 1 < n && s[i + 1] == '/')
            {
                int e = s.IndexOf('\n', i); if (e < 0) e = n;
                sb.Append(s, i, e - i); i = e; continue;
            }
            if (c == '{')
            {
                int e = s.IndexOf('}', i); if (e < 0) e = n - 1;
                string body = s.Substring(i + 1, e - i - 1);
                if (body.StartsWith("$")) Directive(body.Substring(1), active, taken, ref on);
                line += Count(body, '\n');
                sb.Append(s, i, e - i + 1); i = e + 1; continue;
            }
            if (c == '(' && i + 1 < n && s[i + 1] == '*')
            {
                int e = s.IndexOf("*)", i + 2); if (e < 0) e = n - 2;
                line += Count(s.Substring(i, e + 2 - i), '\n');
                sb.Append(s, i, e + 2 - i); i = e + 2; continue;
            }
            if (c == '\'')
            {
                int e = i + 1;
                while (e < n) { if (s[e] == '\'') { if (e + 1 < n && s[e + 1] == '\'') { e += 2; continue; } break; } e++; }
                sb.Append(s, i, Math.Min(e + 1, n) - i); i = e + 1; continue;
            }
            if (char.IsLetter(c) || c == '_')
            {
                int e = i;
                while (e < n && (char.IsLetterOrDigit(s[e]) || s[e] == '_')) e++;
                string w = s.Substring(i, e - i);
                string lw = w.ToLowerInvariant();
                sb.Append(w); i = e;
                if (lw == "asm")
                {
                    // An assembler body runs to its `end`; copy it untouched.
                    int k = i;
                    while (k < n)
                    {
                        if (s[k] == '\n') line++;
                        if ((char.IsLetter(s[k]) || s[k] == '_') && (k == 0 || !(char.IsLetterOrDigit(s[k - 1]) || s[k - 1] == '_')))
                        {
                            int m = k; while (m < n && (char.IsLetterOrDigit(s[m]) || s[m] == '_')) m++;
                            if (string.Compare(s, k, "end", 0, 3, true) == 0 && m - k == 3) { k = m; break; }
                            k = m; continue;
                        }
                        k++;
                    }
                    sb.Append(s, i, k - i); i = k; continue;
                }
                if (lw == "implementation" && !usesDone)
                {
                    usesDone = true;
                    // Look past blanks and comments for an existing uses clause.
                    int k = i;
                    while (k < n)
                    {
                        if (char.IsWhiteSpace(s[k])) { k++; continue; }
                        if (s[k] == '{') { int e2 = s.IndexOf('}', k); k = e2 < 0 ? n : e2 + 1; continue; }
                        if (s[k] == '/' && k + 1 < n && s[k + 1] == '/') { int e2 = s.IndexOf('\n', k); k = e2 < 0 ? n : e2; continue; }
                        if (s[k] == '(' && k + 1 < n && s[k + 1] == '*') { int e2 = s.IndexOf("*)", k + 2); k = e2 < 0 ? n : e2 + 2; continue; }
                        break;
                    }
                    if (k + 4 <= n && string.Compare(s, k, "uses", 0, 4, true) == 0 &&
                        (k + 4 == n || !char.IsLetterOrDigit(s[k + 4])))
                    {
                        sb.Append(s, i, k + 4 - i);
                        for (int q = i; q < k; q++) if (s[q] == '\n') line++;
                        sb.Append(" SutoCov,");
                        i = k + 4;
                    }
                    else sb.Append(" uses SutoCov;");
                    continue;
                }
                if (lw == "procedure" || lw == "function" || lw == "constructor" || lw == "destructor")
                {
                    int k = i; while (k < n && (s[k] == ' ' || s[k] == '\t')) k++;
                    int m = k; while (m < n && (char.IsLetterOrDigit(s[m]) || s[m] == '_' || s[m] == '.')) m++;
                    if (m > k) routine = s.Substring(k, m - k);
                    continue;
                }
                if (lw == "begin" && on)
                {
                    int id = nextId++;
                    blocks.Add(id + "\t" + unit + "\t" + line + "\t" + routine);
                    sb.Append(" CovHit[" + id + "] := 1;");
                }
                continue;
            }
            sb.Append(c); i++;
        }
        return sb.ToString();
    }

    static int Count(string s, char ch) { int k = 0; foreach (char x in s) if (x == ch) k++; return k; }

    static void Directive(string d, Stack<bool> active, Stack<bool> taken, ref bool on)
    {
        string[] parts = d.Trim().Split(new[] { ' ', '\t', '\r', '\n' }, 2, StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length == 0) return;
        string name = parts[0].ToUpperInvariant();
        string arg = parts.Length > 1 ? parts[1].Trim() : "";
        switch (name)
        {
            case "IFDEF":
            case "IFNDEF":
            case "IF":
            case "IFOPT":
            {
                bool cond;
                if (name == "IFDEF") cond = Defined.Contains(arg.Split(' ')[0]);
                else if (name == "IFNDEF") cond = !Defined.Contains(arg.Split(' ')[0]);
                else cond = true;
                active.Push(on); taken.Push(cond);
                on = on && cond;
                break;
            }
            case "ELSEIF":
                if (active.Count > 0) { bool t = taken.Pop(); on = active.Peek() && !t; taken.Push(true); }
                break;
            case "ELSE":
                if (active.Count > 0) { bool t = taken.Pop(); on = active.Peek() && !t; taken.Push(true); }
                break;
            case "ENDIF":
            case "IFEND":
                if (active.Count > 0) { on = active.Pop(); taken.Pop(); }
                break;
        }
    }
}
'@

# Mirror the folders TryRepro.dpr names its units in, so its '..\X.pas'
# paths resolve to the copies.
$dirs = @('Core', 'Graphics', 'Game', 'Natives', 'Audio', 'cli', 'tools')
foreach ($d in $dirs) { New-Item -ItemType Directory -Force (Join-Path $src $d) | Out-Null }
$dpr = Get-Content (Join-Path $repo 'tools\TryRepro.dpr') -Raw
foreach ($m in [regex]::Matches($dpr, "in '([^']+)'")) {
  $rel = [IO.Path]::GetFullPath((Join-Path (Join-Path $repo 'tools') $m.Groups[1].Value)).Substring($repo.Length + 1)
  $dest = Join-Path $src $rel
  New-Item -ItemType Directory -Force (Split-Path $dest) | Out-Null
  Copy-Item (Join-Path $repo $rel) $dest
}
Copy-Item (Join-Path $repo 'tools\TryRepro.dpr') (Join-Path $src 'tools\TryRepro.dpr')

$blocks = [Collections.Generic.List[string]]::new()
$nextId = 0
$utf8 = [Text.UTF8Encoding]::new($false)
foreach ($rel in $instrument) {
  $from = Join-Path $repo $rel
  $bytes = [IO.File]::ReadAllBytes($from)
  $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
  $text = [IO.File]::ReadAllText($from)
  $before = $nextId
  $res = [CovInstrument]::Run($text, $rel, [ref]$nextId, $blocks)
  [IO.File]::WriteAllText((Join-Path $src $rel), $res, [Text.UTF8Encoding]::new($bom))
  Write-Host ("  {0,-34} {1,5} blocks" -f $rel, ($nextId - $before))
}

$unit = @"
unit SutoCov;

// Generated by fuzz/build-cov.ps1 for the coverage build of TryRepro.
// CovHit[i] is set to 1 when block i runs; at exit the array is written to
// the file named by SUTO_COV (if set), one byte per block.

interface

const
  COV_BLOCKS = $nextId;

var
  CovHit: array[0..COV_BLOCKS - 1] of Byte;

implementation

uses
  System.SysUtils, System.Classes;

procedure WriteCoverage;
var
  path: string;
  fs: TFileStream;
begin
  path := GetEnvironmentVariable('SUTO_COV');
  if path = '' then Exit;
  try
    fs := TFileStream.Create(path, fmCreate);
    try
      fs.WriteBuffer(CovHit[0], COV_BLOCKS);
    finally
      fs.Free;
    end;
  except
    // Coverage is best effort: a failure here must not change the run.
  end;
end;

initialization

finalization
  WriteCoverage;
end.
"@
[IO.File]::WriteAllText((Join-Path $src 'SutoCov.pas'), $unit, $utf8)
# A fifth column, the block's source line: the routine name is the last
# routine header seen, so it can be wrong inside a routine with nested ones.
$sourceLines = @{}
$rows = foreach ($b in $blocks) {
  $f = $b.Split("`t")
  if (-not $sourceLines.ContainsKey($f[1])) { $sourceLines[$f[1]] = [IO.File]::ReadAllLines((Join-Path $repo $f[1])) }
  $src2 = $sourceLines[$f[1]]
  $ln = [int]$f[2] - 1
  $text = $src2[$ln].Trim() -replace '\t', ' '
  # A bare `begin` says nothing: show the line that opens it instead.
  if ($text -match '^begin\b' -and $ln -gt 0) {
    $p = $ln - 1
    while ($p -gt 0 -and -not $src2[$p].Trim()) { $p-- }
    $text = ($src2[$p].Trim() -replace '\t', ' ') + ' ' + $text
  }
  if ($text.Length -gt 90) { $text = $text.Substring(0, 90) + '...' }
  "$b`t$text"
}
Set-Content (Join-Path $out 'blocks.tsv') $rows -Encoding utf8
Write-Host "  $nextId blocks in total"

# Same flags as the release build. The mirror comes first on the search path
# so units that TryRepro.dpr doesn't name (IntrospectionNatives) are taken
# from the instrumented copies too.
$mirror = ($dirs | ForEach-Object { if ($_) { Join-Path $src $_ } else { $src } }) -join ';'
$U = "$src;$mirror;$repo\Core;$repo\Graphics;$repo\Game;$repo\Natives;$repo\Audio;$repo\cli;$Jcl\common;$Jcl\windows"
Push-Location (Join-Path $src 'tools')
try {
  $log = & $Dcc -B -Q '-$O+' '-$C-' '-$R-' '-$Q-' "-E$out" "-N0$out\dcu" '-NSSystem;Vcl;Winapi;System.Win;Data;FireDAC' "-U$U" "-I$Jcl\include;$Jcl\common" TryRepro.dpr 2>&1
  $errors = $log | Select-String -Pattern ' Error: |Fatal: '
  if ($errors -or $LASTEXITCODE -ne 0) { $errors | ForEach-Object { Write-Host $_.Line -ForegroundColor Red }; throw "Coverage build failed." }
  $log | Select-String -Pattern 'lines,' | ForEach-Object { Write-Host "  $($_.Line)" }
} finally { Pop-Location }
Write-Host "Built $out\TryRepro.exe"
