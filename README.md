<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset=".github/assets/banner-dark.svg">
    <img src=".github/assets/banner-light.svg" alt="ConnectWise Automate + WinGet — Update Windows apps from a ConnectWise Automate workflow." width="100%">
  </picture>
</div>

# ConnectWise Automate WinGet Wrapper

[![PowerShell 5.1](https://img.shields.io/badge/PowerShell-5.1-blue.svg?style=flat-square)](https://docs.microsoft.com/en-us/powershell/)
[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg?style=flat-square)](LICENSE)
[![Platform: Windows](https://img.shields.io/badge/Platform-Windows-lightgrey.svg?style=flat-square)](https://www.microsoft.com/windows)

A robust, enterprise-grade wrapper designed to integrate **Windows Package Manager (WinGet)** with **ConnectWise Automate (CWA)**.

Because ConnectWise Automate scripts execute under the **SYSTEM** security context, native WinGet commands fail due to the lack of an interactive user profile. This wrapper solves the limitation by creating a temporary, high-entropy administrative user, executing WinGet via a dynamically cleaned Scheduled Task, and streaming real-time sanitised logs back to ConnectWise Automate.

---

## Quick start: check one app on a lab endpoint

Use a Windows test endpoint with Windows PowerShell 5.1 and Windows Package Manager available to the test account. To check the tools without installing anything, run:

```powershell
$PSVersionTable.PSVersion
winget --version
```

From the repository root, run the single-app regression suite; account, WinGet and scheduled-task calls are mocked:

```powershell
powershell.exe -NoProfile -File .\tests\SingleApp.Tests.ps1
```

For the first real CWA run, use `update-single-app` on one disposable endpoint. Set `installapp` to the exact package ID and inject it in **both** steps 5 and 5-2. Confirm that the selected app is the only one acted on and that step 6 runs even if an earlier step fails. The local simulation runner is not a dry run: it creates a temporary account and can install updates.

## 📖 Table of Contents
1. [Workflow Options](#-workflow-options)
2. [Architecture & Script Sequence](#%EF%B8%8F-architecture--script-sequence)
3. [Advanced Enterprise Features](#%EF%B8%8F-advanced-enterprise-features)
4. [ConnectWise Automate Configuration Steps](#-connectwise-automate-configuration-steps)
5. [Configuring Exclusions (Ignore List)](#-configuring-exclusions-ignore-list)
6. [Local Testing & Simulation](#-local-testing--simulation)
7. [Disclaimer](#-disclaimer)

---

## 🚀 Workflow Options

The repository is organized into two distinct production workflows:

### 1. Update All (`/update-all`)
* **Purpose**: Automatically discovers and upgrades **all** eligible applications currently installed on the target machine.
* **Scope**: Evaluates both system-wide and user-scope applications.
* **Exclusions**: Automatically respects your organizational ignore list.

### 2. Update Single App (`/update-single-app`)
* **Purpose**: Target, install, or update a **single specific application** using its unique WinGet Package ID (e.g., `Google.Chrome`, `Zoom.Zoom`).
* **Input**: Driven by the ConnectWise Automate script variable `@installapp@`.
* **Logic**: Verifies package availability in active WinGet sources before executing a silent installation.
* **Fail closed**: Step 5-2 exits with an error when `@installapp@` is empty or was not replaced by CWA; it never falls back to upgrading all user apps.
* **Exclusions**: An app whose Package ID matches the ignore list is skipped (result `AppIgnored`).

---

## 🛠️ Architecture & Script Sequence

To bypass the SYSTEM profile restriction securely, the wrapper executes in a transaction-like sequence of steps, passing state seamlessly using a delimited state token:

`Step|Username|Password|Result[|Logs]`

The `Password` field is always the literal `Redacted`: the temporary password is never written to script output, so it never ends up in CWA script logs or variables.

```mermaid
graph TD
    A[CWA Script Start] --> B[1_CreateTempAdmin.ps1]
    B -->|Generates random creds| C[2_AddLocalAdmin.ps1]
    C -->|Grants Local Admin privileges| D[3_GrantLogonAsBatch.ps1]
    D -->|Enables scheduled task execution| E[4_EnableAccount.ps1]
    E -->|Unlocks temp account| F[5_RunWingetUpdate.ps1]
    F -->|Executes WinGet Scheduled Task| G[5-2_RunWingetUserUpdate.ps1]
    G -->|Executes User-Scope Scheduled Tasks| H[6_DisableTempAdmin.ps1]
    H -->|Deletes account, revokes rights & removes profile| I[CWA Script End]
```

### Script Execution Roles:
1. **`1_CreateTempAdmin.ps1`**: Creates a per-run local account `TempWinget_<8 random chars>` (disabled until step 4) with a 24-character password from the cryptographic RNG. Leftover disabled temp accounts from earlier, interrupted runs (including the legacy `TempAutomateAdmin`) are removed.
2. **`2_AddLocalAdmin.ps1`**: Adds the user to the local Administrators group using language-agnostic group SIDs.
3. **`3_GrantLogonAsBatch.ps1`**: Updates local security policy (`secedit`) to grant the account `SeBatchLogonRight` permissions. The `secedit` templates are written to a per-run folder that only SYSTEM and Administrators can access (not the shared `C:\Windows\Temp`).
4. **`4_EnableAccount.ps1`**: Enables the account so it is ready for task scheduling.
5. **`5_RunWingetUpdate.ps1`**:
   - Sets a fresh random password in-process and registers a transient Scheduled Task running as the temp account with elevated privileges.
   - The generated task script and its transcript live in a per-run folder (`C:\Windows\LTSvc\WingetWork_<guid>`, or `%ProgramData%` if LTSvc is missing) created with a protected SYSTEM/Administrators-only ACL and deleted afterwards.
   - As soon as the task finishes (or fails), the account password is scrambled and the account is disabled again.
   - Cleans the WinGet cache, resets source repositories, pulls updates, parses available updates, applies exclusions, and runs upgrades.
6. **`5-2_RunWingetUserUpdate.ps1`**:
   - Scans active interactive sessions (excluding system service accounts).
   - Dynamically registers user-level Scheduled Tasks running in the interactive user contexts to update user-profile scoped apps without triggering UAC prompts.
7. **`6_DisableTempAdmin.ps1`**: Disables and then deletes the temp account, revokes its `SeBatchLogonRight` assignment, and removes its user profile.

---

## 🛡️ Advanced Enterprise Features

### 🔌 Account Management Fallbacks
To solve the notorious fragility of the PowerShell `Microsoft.PowerShell.LocalAccounts` module under the **SYSTEM** context (which frequently throws database state/SAM errors like `0xC000000C` / `3221226252`), account operations first use modern cmdlets and then ADSI; operations that do not pass a password can fall back to legacy binaries:
1. **Tier 1 (Modern Cmdlets)**: Utilizes native PowerShell cmdlets (`Get-LocalUser`, `New-LocalUser`, `Enable-LocalUser`, etc.) for modern, high-level execution.
2. **Tier 2 (ADSI WinNT Provider)**: Bypasses native wrappers to invoke .NET Active Directory Service Interfaces (`[ADSI]"WinNT://..."`) directly at the operating system API level, bypassing SAM-related cmdlet bugs.
3. **Tier 3 (Legacy Win32 Binaries)**: Employs standard legacy `net.exe` command-line utilities (`net user`, `net localgroup`) only for operations that do not take a password. Account creation or password setup fails closed if LocalAccounts and ADSI both fail; the password is never sent as a process argument.

### 🌎 Global & Non-English OS Support
Standard scripts often fail on non-English Windows (e.g., German, Spanish, French) because system terms are localized. This wrapper uses deep Windows API compatibility:
* **SID-Based Group Resolution**: Rather than looking for `"Administrators"`, the script queries SID `S-1-5-32-544` to dynamically identify the local administrators group (resolving seamlessly to `Administratoren`, `Administradores`, etc.).
* **SID-Based Service Exclusions**: Excludes service accounts during interactive user scanning by translating account handles to well-known SIDs (`S-1-5-18` for SYSTEM, `S-1-5-19` for Local Service, and `S-1-5-20` for Network Service). This prevents schedules from attempting to run under non-interactive system service accounts regardless of OS translation.
* **Space-Based Package ID Parsing**: On non-English Windows, WinGet outputs localized summary rows (e.g., `"1 Aktualisierung verfügbar."`). The upgrade parser checks if the extracted Package ID contains spaces. Since all valid WinGet Package IDs are single-word strings (e.g. `Microsoft.Edge`), any localized metadata lines are automatically and safely ignored.

### 🧹 Premium Task Scheduler Hygiene
* **Guaranteed Unregistration**: `Unregister-ScheduledTask` is located inside the script's `finally` blocks. No matter what occurs (successful run, timeout, script abort, or unexpected exception), the temporary scheduled task is guaranteed to be deleted.
* **Active Timeout Handling**: If a WinGet process deadlocks or hangs (e.g., waiting for an unhandled network prompt), the monitoring loop detects the timeout threshold and actively calls `Stop-ScheduledTask` to kill the backend thread on the OS before unregistering the task.

### 🔐 Temporary Account & File Hardening
* **No credentials in CWA**: The password is generated with `System.Security.Cryptography.RandomNumberGenerator`, never emitted in the state token, and re-generated by step 5 right before the task is registered.
* **Short-lived account**: The account is only enabled between step 4 and the end of step 5, and is deleted by step 6. Each run uses a new random account name.
* **Protected working folders**: Every file that an elevated or SYSTEM process executes or reads back (task scripts, transcripts, `secedit` templates) lives in a uniquely named folder created atomically with a protected ACL, so standard users cannot pre-create, replace or link those files. In step 5-2 the interactive user only gets read access to its folder and write (not delete) access to its pre-created transcript, so it cannot plant junctions or links that SYSTEM would follow when reading the log or cleaning up. The old shared `C:\eworx` folder is no longer used and can be deleted.
* **Pinned, signed module**: `Microsoft.WinGet.Client` is installed at a pinned version without marking PSGallery as trusted, and is only imported if its Authenticode signature is valid and issued to Microsoft Corporation.

### 🔒 Unicode-Safe Log Sanitization
To prevent ConnectWise Automate preprocessor and SQL injection vulnerabilities, logs are sanitized before return:
* Accented letters and language diacritics (e.g., `ä, ö, ü, ß, ñ, á, ç, è`) are preserved using Unicode regex groups (`\p{L}` and `\p{N}`).
* Dangerous injection symbols, such as single quotes (`'`), double quotes (`"`), backticks (`` ` ``), semicolons (`;`), and pipes (`|`), are safely removed, protecting your CWA database and scripts from parsing failures.

### 🚀 Resilient Silent Installation Engine
To address background install hangs (such as Thunderbird setup waiting for user response in Session 0) and service lockout failures (like Google Chrome / Adobe Reader failing with MSI error 1601), a premium silent installation engine has been integrated inside `5_RunWingetUpdate.ps1`:
* **MSI Database Lock Resolution**: Proactively terminates any hung background `msiexec.exe` processes to clear pending installer locks before initiating installations.
* **Windows Installer Service Activation**: Pre-emptively configures the Windows Installer Service (`msiserver`) to Manual startup type and starts it to ensure standard MSI installers do not fail with error 1601 (Service Unavailable).
* **Non-Interactive GUI Suppression**: Every command executes with strict `--silent --disable-interactivity --scope machine` parameters to enforce silent execution and completely block UAC, setup wizard GUI displays, or interactive license prompts.
* **Per-Package 10-Minute Timeout Monitor**: Executes each app update through a custom background process monitor (`Invoke-WingetCommand`). If a setup hangs or becomes unresponsive for longer than **10 minutes (600 seconds)**, the engine:
  - Actively stops the primary `winget` process.
  - Recursively terminates all descendant child installer processes (using dynamic WMI/CIM process-tree traversal) to guarantee a clean state.
  - Logs a warning message and safely moves to the next application, ensuring the entire automation wrapper does not hang.

---

## ⚙️ ConnectWise Automate Configuration Steps

To deploy this in your ConnectWise Automate control center, follow these steps:

### Step A: Create CWA Variables
Create a script in CWA and define the following variables in the **Variables** tab or within the script context:
* `WingetState`: Used to pass the token value from step to step.
* `installapp` *(Only needed for update-single-app workflow)*: Set this to the exact WinGet ID of the app you wish to install/update (e.g., `Zoom.Zoom`). Values that are not a plain WinGet package ID (`^[A-Za-z0-9][A-Za-z0-9.\-_+]{0,127}$`) are rejected.

### Step B: Construct CWA Script Steps
Replicate the script execution sequence. For each step, use CWA's **Execute PowerShell** function:

1. **Step 1: Create Temp Admin**
   * **Script File**: `1_CreateTempAdmin.ps1`
   * **Run Context**: SYSTEM
   * **Store Output In**: `%WingetState%`
2. **Step 2: Add Local Admin**
   * **Script File**: `2_AddLocalAdmin.ps1`
   * **Parameters / Injected State**: Set state parameter using `'%WingetState%'`
   * **Run Context**: SYSTEM
   * **Store Output In**: `%WingetState%`
3. **Step 3: Grant Logon As Batch**
   * **Script File**: `3_GrantLogonAsBatch.ps1`
   * **Parameters / Injected State**: Set state parameter using `'%WingetState%'`
   * **Run Context**: SYSTEM
   * **Store Output In**: `%WingetState%`
4. **Step 4: Enable Account**
   * **Script File**: `4_EnableAccount.ps1`
   * **Parameters / Injected State**: Set state parameter using `'%WingetState%'`
   * **Run Context**: SYSTEM
   * **Store Output In**: `%WingetState%`
5. **Step 5: Run WinGet Update**
   * **Script File**: `5_RunWingetUpdate.ps1`
   * **Parameters / Injected State**: Set state parameter using `'%WingetState%'` (and inject `%installapp%` for single app)
   * **Run Context**: SYSTEM (This script registers the task that executes as the temporary `TempWinget_*` account)
   * **Store Output In**: `%WingetState%`
6. **Step 5-2: Run User-Scoped Update**
   * **Script File**: `5-2_RunWingetUserUpdate.ps1`
   * **Parameters / Injected State**: Set state parameter using `'%WingetState%'` and inject `%installapp%` when using the single-app script.
   * **Run Context**: SYSTEM (Registers task that runs in active user session)
   * **Store Output In**: `%WingetState%`
7. **Step 6: Disable Temp Admin & Cleanup**
   * **Script File**: `6_DisableTempAdmin.ps1`
   * **Parameters / Injected State**: Set state parameter using `'%WingetState%'`
   * **Run Context**: SYSTEM
   * **Store Output In**: `%WingetState%`

> [!IMPORTANT]
> Always wrap the `@state@` or `%WingetState%` placeholder in single quotes (`'`) within your script templates. This preserves security delimiters and prevents PowerShell from expanding internal variables during script initialization.

---

## 🚫 Configuring Exclusions (Ignore List)

You can exclude specific applications from being updated automatically during the `update-all` or `update-single-app` workflows (for example, pinned legacy line-of-business applications).

* **Path**: Create or append to a plain text file at:
  `C:\Windows\LTSvc\eworx\winget\ignoredprograms.txt`
* **Format**: List one application name or WinGet Package ID per line.
* **Match Style**: Case-insensitive substring matching. If any part of the App Name or App ID matches a row in `ignoredprograms.txt`, the application is skipped.
  The `update-single-app` workflow only knows the requested Package ID, so list the ID (or a part of it) there.

### Example `ignoredprograms.txt`:
```text
Java
Mozilla.Firefox
ClassicShell
```

---

## 🧪 Local Testing & Simulation

To rehearse the real workflow without ConnectWise Automate, use the simulation runner only on a disposable Windows machine. It applies changes; use the mocked suite above when you only need a no-change check.

1. On a disposable test machine, put a trusted checkout in a directory that standard users cannot write to. Open Windows PowerShell 5.1 **as Administrator**.
2. Navigate to either workflow directory (`/update-all` or `/update-single-app`).
3. Execute the simulation runner:
   ```powershell
   .\Run-WingetAutomated.ps1
   ```
4. The simulation script will sequentially execute the steps, pass state as data, execute the Scheduled Tasks, display the sanitized real-time logs, and remove the temporary admin account upon completion.

The regression tests for the single-app steps stub WinGet, scheduled tasks and account commands, so they change nothing on the machine. Run them under both shells:
```powershell
pwsh -File tests/SingleApp.Tests.ps1
powershell.exe -File tests/SingleApp.Tests.ps1
```

---

## ⚖️ Disclaimer

This project is an independent community project. It is not affiliated with, endorsed by, or sponsored by ConnectWise. ConnectWise Automate® is a registered trademark of ConnectWise, LLC. All scripts and information are provided "as is" without warranty of any kind.
