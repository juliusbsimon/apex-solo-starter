# Single-page imports from Windows. HUMAN-ONLY (it writes to the database).
# A thin wrapper: the method needs bash, python3 and SQLcl, so it runs
# scripts/page-import.sh through WSL (repo on \\wsl.localhost\...) or Git Bash
# (repo on a Windows drive), with the same arguments. Usage is the same as
# page-import.sh, e.g.:
#   .\scripts\page-import.ps1 export 71
#   .\scripts\page-import.ps1 build page-imports/App144/pages/_generator/gen_page_00071_20261216_2050.py
#   .\scripts\page-import.ps1 install page-imports/App144/pages/page_00071_20261216_2050.sql
# Pass page-imports paths relative to the project root, with forward slashes.
param(
  [Parameter(Mandatory = $true, Position = 0)][string]$Command,
  [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$argList = @($Command) + @($Rest | Where-Object { $_ -ne $null })

if ($repo -match '^\\\\wsl(\.localhost|\$)\\([^\\]+)\\(.*)$') {
  $distro = $Matches[2]
  $linux = '/' + ($Matches[3] -replace '\\', '/')
  & wsl.exe -d $distro --cd $linux bash scripts/page-import.sh @argList
  exit $LASTEXITCODE
}

$bash = $null
foreach ($c in @("$env:ProgramFiles\Git\bin\bash.exe", "${env:ProgramFiles(x86)}\Git\bin\bash.exe")) {
  if (Test-Path $c) { $bash = $c; break }
}
if (-not $bash) {
  Write-Error "page-import needs bash: install Git for Windows, or keep the project in WSL."
  exit 2
}
Push-Location $repo
try {
  & $bash scripts/page-import.sh @argList
  exit $LASTEXITCODE
} finally {
  Pop-Location
}
