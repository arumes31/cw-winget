# 5-2_RunWingetUserUpdate.ps1 - ConnectWise Automate compatible
# Purpose: Update User-scope apps for the logged-on user without UAC prompts.
# Input/Output: Step|Username|Password|Result|UserWingetLog

$State = @'
@state@
'@.Trim()
$installapp = @'
@installapp@
'@.Trim()

$Parts = $State.Split('|')
if ($Parts.Count -lt 3) {
    Write-Error "Invalid state string."
    exit 1
}
$AdminUser = $Parts[1].Trim()
$AdminPass = $Parts[2].Trim()

# Only accept a plain WinGet package ID; anything else could break out of the generated script
$InstallAppSentinel = "@" + "installapp" + "@"
if ($installapp -and $installapp -ne $InstallAppSentinel -and $installapp -notmatch '^[A-Za-z0-9][A-Za-z0-9.\-_+]{0,127}$') {
    Write-Error "Invalid installapp value. Expected a WinGet package ID such as Google.Chrome"
    exit 1
}

# Creates a uniquely named working directory that only SYSTEM and Administrators can modify (the
# optional accounts in $ReadAccounts get read/execute). The protected ACL is applied atomically at
# creation time, so standard users can neither pre-create the folder nor tamper with files placed in it.
function New-ProtectedWorkDir {
    param([string[]]$ReadAccounts = @())

    $BaseDir = Join-Path $env:windir "LTSvc"
    if (-not (Test-Path $BaseDir)) { $BaseDir = $env:ProgramData }
    $Path = Join-Path $BaseDir ("WingetWork_" + [guid]::NewGuid().ToString("N"))
    if (Test-Path -LiteralPath $Path) { throw "Working directory $Path already exists" }

    $SystemSid = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-18")
    $AdminSid = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-544")
    $Inherit = [System.Security.AccessControl.InheritanceFlags]"ContainerInherit,ObjectInherit"
    $Propagate = [System.Security.AccessControl.PropagationFlags]::None
    $Security = New-Object System.Security.AccessControl.DirectorySecurity
    $Security.SetAccessRuleProtection($true, $false)
    $Security.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($SystemSid, "FullControl", $Inherit, $Propagate, "Allow")))
    $Security.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($AdminSid, "FullControl", $Inherit, $Propagate, "Allow")))
    foreach ($Account in $ReadAccounts) {
        $AccountSid = (New-Object System.Security.Principal.NTAccount($Account)).Translate([System.Security.Principal.SecurityIdentifier])
        $Security.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($AccountSid, "ReadAndExecute", $Inherit, $Propagate, "Allow")))
    }

    if ($PSVersionTable.PSEdition -eq "Core") {
        [void][System.IO.FileSystemAclExtensions]::Create((New-Object System.IO.DirectoryInfo($Path)), $Security)
    }
    else {
        [void][System.IO.Directory]::CreateDirectory($Path, $Security)
    }

    # Defense in depth: fail closed if the folder is not ours or is not empty
    $Owner = (Get-Acl -LiteralPath $Path).GetOwner([System.Security.Principal.SecurityIdentifier])
    $CurrentSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
    if (-not ($Owner.Equals($SystemSid) -or $Owner.Equals($AdminSid) -or $Owner.Equals($CurrentSid))) { throw "Working directory $Path has unexpected owner $Owner" }
    if (Get-ChildItem -LiteralPath $Path -Force) { throw "Working directory $Path is not empty" }
    return $Path
}

# Pre-creates the transcript file and lets $Account read and write its contents. Write excludes
# Delete, so the account cannot replace the file with a link; the folder itself stays read-only to it.
function New-UserWritableLogFile {
    param([string]$Path, [string]$Account)

    $null = New-Item -ItemType File -Path $Path -Force
    $AccountSid = (New-Object System.Security.Principal.NTAccount($Account)).Translate([System.Security.Principal.SecurityIdentifier])
    $Acl = Get-Acl -LiteralPath $Path
    $Acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($AccountSid, "Read, Write", "Allow")))
    Set-Acl -LiteralPath $Path -AclObject $Acl
}

# 1. Identify all logged-on interactive users (Console + RDP)
$ExplorerProcesses = Get-CimInstance Win32_Process -Filter "Name='explorer.exe'"
$ActiveUsers = @()
foreach ($Proc in $ExplorerProcesses) {
    try {
        $Owner = Invoke-CimMethod -InputObject $Proc -MethodName "GetOwner"
        if ($Owner.ReturnValue -eq 0) {
            $FullUser = "$($Owner.Domain)\$($Owner.User)"
            # Exclude our own TempAdmin
            if ($Owner.User -like "TempWinget_*" -or $Owner.User -eq "TempAutomateAdmin") { continue }
            
            # Translate to SID to filter out SYSTEM, LOCAL SERVICE, and NETWORK SERVICE language-agnostically
            try {
                $NtAccount = New-Object System.Security.Principal.NTAccount($Owner.Domain, $Owner.User)
                $Sid = $NtAccount.Translate([System.Security.Principal.SecurityIdentifier]).Value
                # SIDs: S-1-5-18 (System), S-1-5-19 (Local Service), S-1-5-20 (Network Service)
                if ($Sid -match "^S-1-5-1[89]$|^S-1-5-20$") {
                    continue
                }
            }
            catch {
                # Fallback to English string matching if translation fails
                if ($FullUser -match "SYSTEM|LOCAL SERVICE|NETWORK SERVICE") {
                    continue
                }
            }
            
            $ActiveUsers += $FullUser
        }
    } catch {}
}
$ActiveUsers = $ActiveUsers | Select-Object -Unique

if ($ActiveUsers.Count -eq 0) {
    Write-Output "5-2|${AdminUser}|${AdminPass}|NoUserLoggedOn|Skipping user-scope updates."
    exit 0
}

$GlobalLogSummary = @()

foreach ($LoggedOnUser in $ActiveUsers) {
    # Account names are not covered by the log sanitizer below; strip the same characters for output
    $SafeUser = ($LoggedOnUser -replace "\\", "/") -replace "[^][a-zA-Z0-9\p{L}\p{N}\s.,:_/()+-]", ""
    Write-Host "Processing updates for session: $SafeUser"

$TaskName = "UserWingetUpdate_$(Get-Random)"
$WorkDir = $null
# Per-user, per-run folder writable only by SYSTEM and Administrators. The user the task runs as can
# read the folder and write only the pre-created transcript file: it cannot add entries (such as a
# junction) that SYSTEM would later follow while reading the log or deleting the folder.
try {
    $WorkDir = New-ProtectedWorkDir -ReadAccounts @($LoggedOnUser)
    $UserLogPath = Join-Path -Path $WorkDir -ChildPath "user-winget-log.txt"
    New-UserWritableLogFile -Path $UserLogPath -Account $LoggedOnUser
}
catch {
    Write-Warning "Failed to create protected working directory for ${SafeUser}: $($_.Exception.Message)"
    if ($WorkDir -and (Test-Path -LiteralPath $WorkDir)) { Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue }
    continue
}

$UserScriptPath = Join-Path -Path $WorkDir -ChildPath "UserWingetUpdate.ps1"

# 2. Create the script to be run contextually as the user
$UserScriptContent = @"
Add-Type -Name Window -Namespace Win32 -MemberDefinition '[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);'
`$win = (Get-Process -Id `$PID).MainWindowHandle
if (`$win -ne 0) { [Win32.Window]::ShowWindow(`$win, 0) }

Start-Transcript -Path '$UserLogPath' -Append
try {
    `$WingetCmd = "winget"
    if (-not (Get-Command "winget" -ErrorAction SilentlyContinue)) {
        `$PotentialPaths = @(
            "`$env:LOCALAPPDATA\Microsoft\WindowsApps\winget.exe",
            "`$env:ProgramFiles\WindowsApps\Microsoft.DesktopAppInstaller_*_x64__8wekyb3d8bbwe\winget.exe",
            "`$env:USERPROFILE\AppData\Local\Microsoft\WindowsApps\winget.exe"
        )
        foreach (`$Path in `$PotentialPaths) {
            `$ResolvedPath = Resolve-Path `$Path -ErrorAction SilentlyContinue
            if (`$ResolvedPath) {
                `$WingetCmd = `$ResolvedPath.Path
                break
            }
        }
    }

    `$installapp = '$installapp'
    if (`$installapp) { `$installapp = `$installapp.Trim() }
    `$sentinel = "@" + "installapp" + "@"
    
    if (-not [string]::IsNullOrWhiteSpace(`$installapp) -and `$installapp -ne `$sentinel) {
        Write-Output "Running user-scope install/update for `$installapp..."
        & `$WingetCmd install --id `$installapp --exact --scope user --accept-package-agreements --accept-source-agreements --silent --include-unknown
    } else {
        Write-Output "Running user-scope upgrade all fallback..."

        # --- IGNORING LOGIC AND UPGRADE EXECUTION ---
        `$IgnoreFile = "C:\Windows\LTSvc\eworx\winget\ignoredprograms.txt"
        `$IgnoreList = @()
        if (Test-Path `$IgnoreFile) {
            `$IgnoreList = Get-Content `$IgnoreFile | Where-Object { `$_.Trim() -ne "" } | ForEach-Object { `$_.Trim().ToLower() }
            Write-Output "Loaded `$(`$IgnoreList.Count) ignore entries from `$IgnoreFile"
        }

        if (`$IgnoreList.Count -eq 0) {
            Write-Output "No ignore list found or list is empty. Running upgrade --all --scope user..."
            & `$WingetCmd upgrade --all --scope user --accept-package-agreements --accept-source-agreements --silent --include-unknown
        } else {
            Write-Output "Checking for available user upgrades to apply exclusions..."
            `$Upgrades = & `$WingetCmd upgrade --scope user --accept-source-agreements
            
            # LANGUAGE-AGNOSTIC PARSING: Find the dashed line to identify headers and columns
            `$DashLine = `$Upgrades | Where-Object { `$_ -match "^-{10,}" } | Select-Object -First 1
            `$DashIndex = [array]::IndexOf(`$Upgrades, `$DashLine)

            if (`$DashIndex -gt 0 -and `$DashIndex -lt (`$Upgrades.Count - 1)) {
                `$HeaderLine = `$Upgrades[`$DashIndex - 1]
                `$HeaderParts = `$HeaderLine -split '\s{2,}'
                
                if (`$HeaderParts.Count -ge 3) {
                    `$IdHeader = `$HeaderParts[1]
                    `$VersionHeader = `$HeaderParts[2]
                    
                    `$IdStart = `$HeaderLine.IndexOf(`$IdHeader)
                    `$VersionStart = `$HeaderLine.IndexOf(`$VersionHeader)
                    `$IdLength = `$VersionStart - `$IdStart

                    for (`$i = `$DashIndex + 1; `$i -lt `$Upgrades.Count; `$i++) {
                        `$Line = `$Upgrades[`$i]
                        if ([string]::IsNullOrWhiteSpace(`$Line) -or `$Line -match "upgrades? available") { continue }
                        if (`$Line.Length -lt `$IdStart) { continue }
                        
                        `$AppName = `$Line.Substring(0, `$IdStart).Trim()
                        `$AppId = ""
                        if (`$Line.Length -ge `$VersionStart) {
                            `$AppId = `$Line.Substring(`$IdStart, `$IdLength).Trim()
                        } else {
                            `$AppId = `$Line.Substring(`$IdStart).Trim()
                        }
                        
                        # Skip summary/warning lines that might be parsed on localized systems
                        if (`$AppId.Contains(" ") -or `$AppId -match "\s") { continue }
                        
                        `$Skip = `$false
                        foreach (`$IgnoreItem in `$IgnoreList) {
                            if (`$AppName.ToLower().Contains(`$IgnoreItem) -or `$AppId.ToLower().Contains(`$IgnoreItem)) {
                                `$Skip = `$true
                                break
                            }
                        }
                        
                        if (`$Skip) {
                            Write-Output "Skipping ignored user application: `$AppName (`$AppId)"
                        } elseif (`$AppId) {
                            Write-Output "Upgrading User App: `$AppName (`$AppId)..."
                            & `$WingetCmd upgrade --id "`$AppId" --scope user --accept-package-agreements --accept-source-agreements --silent --include-unknown
                        }
                    }
                } else {
                    Write-Output "Could not reliably parse user column headers."
                }
            } else {
                Write-Output "No valid user upgrade data found or no user upgrades available."
            }
        }
    }
} catch {
    Write-Error "User Script Failure: `$(`$_.Exception.Message)"
} finally {
    Stop-Transcript
}
"@

$UserScriptContent | Out-File -FilePath $UserScriptPath -Encoding UTF8

    try {
        # 3. Register task to run AS the logged-on user (Interactive)
        $Action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-WindowStyle Hidden -NoProfile -ExecutionPolicy Bypass -File `"$UserScriptPath`""
        $Principal = New-ScheduledTaskPrincipal -UserId $LoggedOnUser -LogonType Interactive
        $Settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
        
        Register-ScheduledTask -TaskName $TaskName -Action $Action -Principal $Principal -Settings $Settings -Force | Out-Null
        
        Start-ScheduledTask -TaskName $TaskName
        
        # Wait for completion (timeout 30 mins)
        $timeout = 1800 
        $startTime = Get-Date
        do {
            Start-Sleep -Seconds 10
            $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
            if ($task -and $task.State -ne "Running") { break }
            if (((Get-Date) - $startTime).TotalSeconds -gt $timeout) {
                Write-Warning "Task timed out. Stopping task."
                Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
                break
            }
        } while ($true)

        # 4. Process Logs
        if (Test-Path $UserLogPath) {
            $RawLog = Get-Content $UserLogPath
            $CleanLog = @()
            $InBlock = $false
            foreach ($line in $RawLog) {
                if ($line -match "^\*\*\*\*") { $InBlock = -not $InBlock; continue }
                if (-not $InBlock -and $line.Trim()) { $CleanLog += $line.Trim() }
            }
            $CleanStr = $CleanLog -join " "
            # Replace newlines and carriage returns with spaces first
            $CleanStr = $CleanStr -replace "[\r\n]+", " "
            # Keep only safe, printable alphanumeric and Unicode letter characters (no single/double quotes, backticks, semicolons, or pipes)
            $CleanStr = $CleanStr -replace "[^][a-zA-Z0-9\p{L}\p{N}\s.,:_/()+-]", ""
            # Condense multiple spaces into one
            $CleanStr = $CleanStr -replace "\s{2,}", " "
            $GlobalLogSummary += "[$SafeUser]: $CleanStr"
        }
    }
    catch {
        Write-Warning "Failed to run User Winget update for ${SafeUser}: $($_.Exception.Message)"
    }
    finally {
        if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $WorkDir) { Remove-Item -LiteralPath $WorkDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
} # End of User Loop

if ($GlobalLogSummary.Count -gt 0) {
    $FinalUserLog = $GlobalLogSummary -join " | "
    if ($FinalUserLog.Length -gt 2000) { $FinalUserLog = $FinalUserLog.Substring(0, 2000) + "..." }
    Write-Output "5-2|${AdminUser}|${AdminPass}|UserAppsUpdated|${FinalUserLog}"
} else {
    Write-Output "5-2|${AdminUser}|${AdminPass}|NoUpdatesRun|Could not generate logs for users."
}
