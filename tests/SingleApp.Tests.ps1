# Regression tests for update-single-app steps 5 and 5-2 (Windows PowerShell 5.1 and PowerShell 7).
# Plain asserts instead of Pester: 5.1 ships Pester 3 and PowerShell 7 hosts carry Pester 5, whose
# syntaxes differ. Nothing here touches the machine: winget, scheduled tasks, local accounts and the
# working folder are replaced by recording stubs, and each step runs in a child process.
# Usage: pwsh -File tests/SingleApp.Tests.ps1 ; powershell.exe -File tests/SingleApp.Tests.ps1

# GitHub Actions presets 'Stop'; with it Windows PowerShell 5.1 turns the child's discarded stderr into a terminating error.
$ErrorActionPreference = 'Continue'
$Shell = (Get-Process -Id $PID).Path
$ScriptDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'update-single-app'
$Tmp = Join-Path ([IO.Path]::GetTempPath()) ('cwwinget_' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $Tmp
$Calls = Join-Path $Tmp 'calls.txt'
$IgnoreFile = Join-Path $Tmp 'ignoredprograms.txt'
$State = '4|TempWinget_abcd1234|Redacted|Enabled'
$Failures = 0

# Functions win over cmdlets and applications, so the scripts under test call these instead.
# New-ProtectedWorkDir is defined by the scripts themselves; only an alias outranks a function.
$Stubs = @"
function Rec { Add-Content -LiteralPath '$Calls' -Value (`$args -join ' ') }
function winget { Rec winget @args }
function Add-Type { }
function ConvertTo-SecureString { 'stub' }
function Start-Sleep { }
function Get-CimInstance { }
function Set-LocalUser { Rec Set-LocalUser }
function Disable-LocalUser { Rec Disable-LocalUser }
function Start-Process { Rec Start-Process }
function New-ScheduledTaskAction { }
function New-ScheduledTaskTrigger { }
function New-ScheduledTaskSettingsSet { }
function New-ScheduledTaskPrincipal { }
function Register-ScheduledTask { Rec Register-ScheduledTask }
function Start-ScheduledTask { Rec Start-ScheduledTask }
function Stop-ScheduledTask { }
function Unregister-ScheduledTask { }
function Get-ScheduledTask { [pscustomobject]@{ State = 'Ready' } }
function Get-ScheduledTaskInfo { [pscustomobject]@{ LastTaskResult = 0 } }
function New-TestWorkDir { (New-Item -ItemType Directory -Path (Join-Path '$Tmp' ([guid]::NewGuid().ToString('N')))).FullName }
Set-Alias New-ProtectedWorkDir New-TestWorkDir

"@

function Assert {
    param([bool]$Condition, [string]$Message)
    if ($Condition) { Write-Host "  ok   $Message" }
    else { Write-Host "  FAIL $Message"; $script:Failures++ }
}

# Runs stubs + $Body in a child process; returns exit code, stdout and the recorded calls.
function Invoke-Child {
    param([string]$Body)
    Remove-Item -LiteralPath $Calls -ErrorAction SilentlyContinue
    $File = Join-Path $Tmp 'case.ps1'
    ($Stubs + $Body) | Out-File -FilePath $File -Encoding UTF8
    $Out = & $Shell -NoProfile -ExecutionPolicy Bypass -File $File 2>$null
    $Code = $LASTEXITCODE
    $Recorded = @()
    if (Test-Path -LiteralPath $Calls) { $Recorded = @(Get-Content -LiteralPath $Calls) }
    return [pscustomobject]@{ Code = $Code; Out = ($Out -join "`n"); Calls = $Recorded }
}

# Runs a step the way CWA does: text substitution of @state@ / @installapp@.
# $InstallApp = $null leaves the placeholder unreplaced (variable missing in the CWA script).
function Invoke-Step {
    param([string]$Script, $InstallApp, [string[]]$Ignore = @())
    Remove-Item -LiteralPath $IgnoreFile -ErrorAction SilentlyContinue
    if ($Ignore) { $Ignore | Out-File -FilePath $IgnoreFile -Encoding ASCII }
    $Content = (Get-Content -LiteralPath (Join-Path $ScriptDir $Script) -Raw).Replace('@state@', $State)
    $Content = $Content.Replace('C:\Windows\LTSvc\eworx\winget\ignoredprograms.txt', $IgnoreFile)
    if ($null -ne $InstallApp) { $Content = $Content.Replace('@installapp@', $InstallApp) }
    return Invoke-Child $Content
}

Write-Host "PowerShell $($PSVersionTable.PSVersion)"

Write-Host '5-2: missing or unreplaced installapp fails closed'
$Missing = @{ 'unreplaced @installapp@' = $null; 'empty' = ''; 'blank' = '   '; 'unreplaced %installapp%' = '%installapp%' }
foreach ($Case in $Missing.Keys) {
    $r = Invoke-Step '5-2_RunWingetUserUpdate.ps1' $Missing[$Case]
    Assert ($r.Code -ne 0) "$Case -> non-zero exit (got $($r.Code))"
    Assert ($r.Out -notmatch '\|') "$Case -> no state token on stdout"
    Assert ($r.Calls.Count -eq 0) "$Case -> nothing started"
}

Write-Host '5-2: ignore list is honoured for the requested app'
$r = Invoke-Step '5-2_RunWingetUserUpdate.ps1' 'Google.Chrome' @('Java', ' CHROME ')
Assert ($r.Code -eq 0) "ignored app -> exit 0 (got $($r.Code))"
Assert ($r.Out -match '^5-2\|TempWinget_abcd1234\|Redacted\|AppIgnored\|[^|]*$') "ignored app -> AppIgnored state token (got '$($r.Out)')"
Assert ($r.Calls.Count -eq 0) 'ignored app -> nothing started'

$r = Invoke-Step '5-2_RunWingetUserUpdate.ps1' 'Google.Chrome' @('Java', '')
Assert ($r.Code -eq 0 -and $r.Out -match '\|NoUserLoggedOn\|') "app not on the list -> continues to the session scan (got '$($r.Out)')"

Write-Host '5-2: generated user script installs only the requested app'
$Ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $ScriptDir '5-2_RunWingetUserUpdate.ps1'), [ref]$null, [ref]$null)
$Assign = $Ast.Find({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$UserScriptContent' }, $true)
$UserLogPath = Join-Path $Tmp 'user-winget-log.txt'
$installapp = 'Google.Chrome'
. ([scriptblock]::Create($Assign.Extent.Text))
$r = Invoke-Child $UserScriptContent
Assert ($r.Calls.Count -eq 1 -and $r.Calls[0] -like 'winget install --id Google.Chrome --exact --scope user *') "exactly one winget install for the app (got '$($r.Calls -join '; ')')"
Assert ($UserScriptContent -notmatch 'upgrade') 'generated script has no upgrade path'

Write-Host '5: ignore list is honoured for the requested app'
$r = Invoke-Step '5_RunWingetUpdate.ps1' 'Google.Chrome' @('google.chrome')
Assert ($r.Code -eq 0) "ignored app -> exit 0 (got $($r.Code))"
Assert ($r.Out -match '(?m)^5\|TempWinget_abcd1234\|Redacted\|AppIgnored\|[^|]*$') "ignored app -> AppIgnored state token (got '$($r.Out)')"
Assert ($r.Calls -contains 'Disable-LocalUser') 'ignored app -> temp admin is locked again'
Assert ($r.Calls -notcontains 'Register-ScheduledTask') 'ignored app -> no task registered'

$r = Invoke-Step '5_RunWingetUpdate.ps1' 'Google.Chrome' @('Java')
Assert ($r.Code -eq 0 -and $r.Out -match '\|WingetUpdated\|') "app not on the list -> exit 0, WingetUpdated (got $($r.Code) '$($r.Out)')"
Assert ($r.Calls -contains 'Register-ScheduledTask') 'app not on the list -> task registered'

Remove-Item -LiteralPath $Tmp -Recurse -Force -ErrorAction SilentlyContinue
if ($Failures) { Write-Host "$Failures assertion(s) failed"; exit 1 }
Write-Host 'All assertions passed'
