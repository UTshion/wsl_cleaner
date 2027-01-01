<#
Runs CDriveCleaner.ps1 in both languages and compares them. Only previews (-DryRun) and
level 0, so nothing is deleted. Run it with Windows PowerShell 5.1 and with PowerShell 7.
#>
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$script = Join-Path (Split-Path $PSScriptRoot -Parent) 'windows\CDriveCleaner.ps1'
$exe = (Get-Process -Id $PID).Path
$japanese = '[\u3041-\u3096\u30A1-\u30FA\u4E00-\u9FA0]'
$fails = 0
function Check([string]$What, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "ok    $What" } else { Write-Host "FAIL  $What $Detail"; $script:fails++ }
}
# Each run is a process of its own. $Answers go to the questions it asks.
function Invoke-Cleaner([string[]]$More, [string[]]$Answers = @('')) {
    $ErrorActionPreference = 'Continue'
    $out = $Answers | & $exe -NoProfile -ExecutionPolicy Bypass -File $script @More 2>&1 | Out-String -Width 4096
    return @{ Code = $LASTEXITCODE; Out = $out }
}
function Get-Language([string[]]$More) {
    # this pair of switches is refused before anything else happens
    $out = (Invoke-Cleaner (@('-DryRun', '-Live') + $More)).Out
    if ($out -match 'cannot be used together') { 'en' } elseif ($out -match $japanese) { 'ja' } else { $out }
}

# --- which language
$system = if ([Globalization.CultureInfo]::CurrentUICulture.Name -like 'ja*') { 'ja' } else { 'en' }
$env:WSL_CLEANER_LANG = ''
Check 'display language of Windows' ((Get-Language @()) -eq $system)
Check '-Lang ja' ((Get-Language @('-Lang', 'ja')) -eq 'ja')
Check '-Lang en' ((Get-Language @('-Lang', 'en')) -eq 'en')
$env:WSL_CLEANER_LANG = 'ja'
Check 'WSL_CLEANER_LANG' ((Get-Language @()) -eq 'ja')
Check '-Lang auto looks at WSL_CLEANER_LANG' ((Get-Language @('-Lang', 'auto')) -eq 'ja')
Check '-Lang before WSL_CLEANER_LANG' ((Get-Language @('-Lang', 'en')) -eq 'en')
$env:WSL_CLEANER_LANG = 'fr'
Check 'other languages get English' ((Get-Language @()) -eq 'en')
$env:WSL_CLEANER_LANG = ''
Check '-Lang fr is refused' ((Invoke-Cleaner @('-DryRun', '-Lang', 'fr')).Code -ne 0)

# --- the same work
foreach ($case in @(
        @{ Name = 'preview of every level'; Args = @('-DryRun', '-Level', '4', '-Drives', 'C') },
        @{ Name = 'level 0'; Args = @('-DryRun', '-Level', '0', '-Drives', 'C') })) {
    $en = Invoke-Cleaner ($case.Args + '-Lang', 'en') @('n', 'n')
    $ja = Invoke-Cleaner ($case.Args + '-Lang', 'ja') @('n', 'n')
    Check "$($case.Name): exit codes" ($en.Code -eq 0 -and $ja.Code -eq 0) "($($en.Code), $($ja.Code))`n$($en.Out)"
    Check "$($case.Name): English only" ($en.Out -notmatch $japanese) "$([regex]::Match($en.Out, ".*$japanese.*").Value)"
    Check "$($case.Name): Japanese" ($ja.Out -match $japanese)
    $steps = foreach ($r in $en, $ja) { @([regex]::Matches($r.Out, '(?m)^\[\d+/\d+\].*?\[L\d\]')).Count }
    $shown = foreach ($r in $en, $ja) { @([regex]::Matches($r.Out, '(?m)^L\d  ')).Count }
    Check "$($case.Name): same number of items ($($shown[0]) listed, $($steps[0]) run)" ($steps[0] -eq $steps[1] -and $shown[0] -eq $shown[1] -and $shown[0] -gt 0) "($shown / $steps)"
    Write-Host ($ja.Out -split "`r?`n" | Select-Object -First 45 | Out-String)
}
Check 'a preview leaves no state file' (-not (Test-Path "$env:LOCALAPPDATA\CDriveCleaner\state.json"))
if ($fails) { exit 1 }
Write-Host 'all passed'
