# Run-WingetAutomated.ps1 - Master Simulation Script (PowerShell 5.1)
# Simulated wrapper for ConnectWise Automate workflow

# Run only sibling scripts from the checkout chosen by the operator.
$ScriptsDir = $PSScriptRoot
$PowerShellPath = Join-Path ([Environment]::SystemDirectory) "WindowsPowerShell\v1.0\powershell.exe"

function New-SimulationWorkDir {
    $BaseDir = [Environment]::GetFolderPath('CommonApplicationData')
    if (-not [IO.Directory]::Exists($BaseDir) -or
        ([IO.File]::GetAttributes($BaseDir) -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'A local, non-reparse ProgramData directory is required.'
    }
    $Path = Join-Path $BaseDir ("WingetSim_" + [guid]::NewGuid().ToString("N"))
    if (Test-Path -LiteralPath $Path) { throw 'Simulation directory already exists.' }

    $SystemSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
    $AdminSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $CurrentSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
    $Security = New-Object System.Security.AccessControl.DirectorySecurity
    $Security.SetAccessRuleProtection($true, $false)
    $Inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit,ObjectInherit'
    $Propagate = [System.Security.AccessControl.PropagationFlags]::None
    foreach ($Sid in @($SystemSid, $AdminSid)) {
        $Security.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
            $Sid, 'FullControl', $Inherit, $Propagate, 'Allow')))
    }
    if ($PSVersionTable.PSEdition -eq "Core") {
        [void][System.IO.FileSystemAclExtensions]::Create((New-Object System.IO.DirectoryInfo($Path)), $Security)
    }
    else {
        [void][IO.Directory]::CreateDirectory($Path, $Security)
    }

    $Acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    $Owner = $Acl.GetOwner([System.Security.Principal.SecurityIdentifier])
    $Rules = @($Acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
    if (([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) -or
        -not $Acl.AreAccessRulesProtected -or
        -not ($Owner.Equals($SystemSid) -or $Owner.Equals($AdminSid) -or $Owner.Equals($CurrentSid)) -or
        $Rules.Count -ne 2 -or
        @($Rules | Where-Object { -not ($_.IdentityReference.Equals($SystemSid) -or $_.IdentityReference.Equals($AdminSid)) }).Count -ne 0 -or
        @(Get-ChildItem -LiteralPath $Path -Force -ErrorAction Stop).Count -ne 0) {
        throw 'Simulation directory did not meet the required security policy.'
    }
    return $Path
}
$WingetState = ""

function Convert-SimulationInput {
    param([string]$Content, [bool]$NeedsInstallApp)
    # Replace fixed assignments only. Run data is inherited as environment
    # variables; it is never pasted into PowerShell source in the simulator.
    $StatePattern = '(?m)^\$State = (?:''@state@''|@''\r?\n@state@\r?\n''@\.Trim\(\))[ \t]*(?=\r?$)'
    if ([regex]::Matches($Content, $StatePattern).Count -ne 1) {
        throw 'Simulation step does not contain one recognized state assignment.'
    }
    $Content = [regex]::Replace($Content, $StatePattern, '$$State = $$env:CW_WINGET_SIM_STATE')
    if ($NeedsInstallApp) {
        $AppPattern = '(?m)^\$installapp = @''\r?\n@installapp@\r?\n''@\.Trim\(\)[ \t]*(?=\r?$)'
        if ([regex]::Matches($Content, $AppPattern).Count -ne 1) {
            throw 'Simulation step does not contain one recognized package assignment.'
        }
        $Content = [regex]::Replace($Content, $AppPattern, '$$installapp = $$env:CW_WINGET_SIM_PACKAGE')
    }
    return $Content
}

function Invoke-ScriptWithState {
    param($ScriptFile, $CurrentState, $InstallApp = "")

    $Content = Get-Content -LiteralPath (Join-Path $ScriptsDir $ScriptFile) -Raw -ErrorAction Stop
    $InjectedContent = Convert-SimulationInput $Content (-not [string]::IsNullOrWhiteSpace($InstallApp))
    $WorkDir = New-SimulationWorkDir
    $TempFile = Join-Path $WorkDir $ScriptFile
    $PreviousState = [Environment]::GetEnvironmentVariable('CW_WINGET_SIM_STATE', 'Process')
    $PreviousPackage = [Environment]::GetEnvironmentVariable('CW_WINGET_SIM_PACKAGE', 'Process')
    try {
        [Environment]::SetEnvironmentVariable('CW_WINGET_SIM_STATE', [string]$CurrentState, 'Process')
        [Environment]::SetEnvironmentVariable('CW_WINGET_SIM_PACKAGE', $InstallApp, 'Process')
        # CreateNew never truncates an existing path; UTF-8 BOM matches PS5.1 Out-File.
        $Stream = [IO.File]::Open($TempFile, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $Writer = New-Object IO.StreamWriter($Stream, (New-Object System.Text.UTF8Encoding($true)))
            try { $Writer.Write($InjectedContent) }
            finally { $Writer.Dispose() }
        }
        finally { $Stream.Dispose() }

        $Result = & $PowerShellPath -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File $TempFile
        if ($LASTEXITCODE -ne 0) { throw "Script failed with exit code $LASTEXITCODE" }
        return $Result
    }
    finally {
        [Environment]::SetEnvironmentVariable('CW_WINGET_SIM_STATE', $PreviousState, 'Process')
        [Environment]::SetEnvironmentVariable('CW_WINGET_SIM_PACKAGE', $PreviousPackage, 'Process')
        if (Test-Path -LiteralPath $TempFile) { Remove-Item -LiteralPath $TempFile -Force }
        Remove-Item -LiteralPath $WorkDir -Force
    }
}

Write-Host "--- Starting Winget Automated Update Simulation ---" -ForegroundColor Cyan

# Step 1: Create/Update Temp Admin
Write-Host "Step 1: Create/Update Temp Admin..."
# Step 1 is strictly one line now
$WingetState = & $PowerShellPath -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File (Join-Path $ScriptsDir "1_CreateTempAdmin.ps1")
if ($LASTEXITCODE -ne 0) { Write-Error "Step 1 Failed"; exit 1 }
Write-Host "Captured State: $WingetState"

# Step 2: Add to Administrators
Write-Host "Step 2: Add to Administrators..."
$WingetState = Invoke-ScriptWithState "2_AddLocalAdmin.ps1" $WingetState
Write-Host "Captured State: $WingetState"

# Step 3: Grant Logon As Batch
Write-Host "Step 3: Grant SeBatchLogonRight..."
$WingetState = Invoke-ScriptWithState "3_GrantLogonAsBatch.ps1" $WingetState
Write-Host "Captured State: $WingetState"

# Step 4: Enable Account
Write-Host "Step 4: Enable Account..."
$WingetState = Invoke-ScriptWithState "4_EnableAccount.ps1" $WingetState
Write-Host "Captured State: $WingetState"

# Step 5: Run Winget Update (Requires Elevation)
Write-Host "Step 5: Run Winget Update (Wait for background task)..."
$WingetState = Invoke-ScriptWithState "5_RunWingetUpdate.ps1" $WingetState "Google.Chrome"
Write-Host "Captured State (Summary): $($WingetState.Substring(0, [Math]::Min(100, $WingetState.Length)))..."

# Step 5-2: Run Winget User Update (Interactive context)
Write-Host "Step 5-2: Run Winget User Update (Interactive context)..."
$WingetState = Invoke-ScriptWithState "5-2_RunWingetUserUpdate.ps1" $WingetState "Google.Chrome"
Write-Host "Captured State (Summary): $($WingetState.Substring(0, [Math]::Min(100, $WingetState.Length)))..."

# Step 6: Disable & Remove Account
Write-Host "Step 6: Disable & Remove Account..."
$FinalState = Invoke-ScriptWithState "6_DisableTempAdmin.ps1" $WingetState
Write-Host "Final Result: $FinalState"

Write-Host "--- Simulation Completed ---" -ForegroundColor Green
