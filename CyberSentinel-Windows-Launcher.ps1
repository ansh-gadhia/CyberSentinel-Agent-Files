# ================================================================
# CyberSentinel — Windows Public Launcher (Forgejo edition)
# ================================================================
# This is the ONLY script that lives on the public repo.
# It validates the Forgejo access token against the internal
# Forgejo server (git.vgipl.com), then fetches the private
# installer script into a string in memory and executes it
# via Invoke-Expression — the script is NEVER written to disk.
# ================================================================

#Requires -RunAsAdministrator
$ErrorActionPreference = "Stop"
$ProgressPreference    = "SilentlyContinue"

# Ensure TLS 1.2 is available (Windows PowerShell 5.1 on older builds)
[Net.ServicePointManager]::SecurityProtocol =
    [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# ================================================================
# Helpers
# ================================================================
function Write-Step {
    param([string]$Text)
    Write-Host ""
    Write-Host "  $Text" -ForegroundColor Yellow
    Write-Host ("  " + ([string][char]0x2500 * 47)) -ForegroundColor DarkGray
    Write-Host ""
}

function Read-SecureInput {
    param([string]$Prompt)
    Write-Host $Prompt -NoNewline -ForegroundColor Yellow
    $typed = ""
    while ($true) {
        $key = $Host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
        if ($key.VirtualKeyCode -eq 13) { Write-Host ""; break }
        elseif ($key.VirtualKeyCode -eq 8) {
            if ($typed.Length -gt 0) {
                $typed = $typed.Substring(0, $typed.Length - 1)
                Write-Host "`b `b" -NoNewline
            }
        } elseif ($key.Character -match '[^\x00-\x1F\x7F]') {
            $typed += $key.Character
            Write-Host "*" -NoNewline -ForegroundColor Gray
        }
    }
    return ($typed -replace '[\x00-\x1F\x7F]', '')
}

function Show-Spinner {
    param(
        [System.Management.Automation.Job]$Job,
        [string]$Label,
        [ConsoleColor]$Color = "Cyan",
        [switch]$NoThrow
    )
    $frames = @(
        " >--      ","  >--     ","   >--    ","    >--   ",
        "     >--  ","      >-- ","       >--","      --< ",
        "     --<  ","    --<   ","   --<    ","  --<     ",
        " --<      ","--<       "
    )
    $i = 0
    $cursorVisible = [Console]::CursorVisible
    [Console]::CursorVisible = $false
    try {
        while ($Job.State -eq "Running") {
            $frame = $frames[$i % $frames.Count]
            Write-Host "`r  [ $frame ]  $Label" -NoNewline -ForegroundColor $Color
            Start-Sleep -Milliseconds 80
            $i++
        }
    } finally {
        [Console]::CursorVisible = $cursorVisible
        Write-Host ("`r" + (" " * ($Label.Length + 25)) + "`r") -NoNewline
    }
    # -NoThrow is used where the caller inspects the job result itself
    # and renders its own error / retry path.
    if ($Job.State -eq "Failed" -and -not $NoThrow) {
        throw "Task failed: $($Job.ChildJobs[0].JobStateInfo.Reason.Message)"
    }
}

# ================================================================
# Cleanup — guaranteed on success, failure, or Ctrl+C
# ================================================================
$script:RawToken = $null

try {

    # Admin check
    if (-NOT ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]"Administrator")) {
        Write-Host "ERROR: Run this script as Administrator." -ForegroundColor Red
        Read-Host "Press Enter to exit"; exit 1
    }

    # ────────────────────────────────────────────────────────────
    # Private repo coordinates (Forgejo)
    # All private-repo dependency locations live here — change
    # these and nothing else if the server, repo or layout moves.
    # ────────────────────────────────────────────────────────────
    $forgejoBase       = "https://git.vgipl.com"
    $forgejoApi        = "$forgejoBase/api/v1"
    $privateRepoOwner  = "Virtual-Galaxy-Infotech-Ltd"
    $privateRepoName   = "CyberSentinel-SIEM"
    $privateRepoRef    = ""      # branch/tag; empty = repo default branch
    $privateAgentDir   = "AGENTS/WINDOWS-AGENT"
    $privateScriptDir  = "AGENTS/INSTALLATION-SCRIPTS"
    $privateScriptPath = "$privateScriptDir/CyberSentinel-Windows-Install.ps1"

    # ────────────────────────────────────────────────────────────
    # Banner — printed here so the main script doesn't repeat it
    # ────────────────────────────────────────────────────────────
    Clear-Host
    Write-Host ""
    Write-Host "  ██████╗██╗   ██╗██████╗ ███████╗██████╗" -ForegroundColor Cyan
    Write-Host " ██╔════╝╚██╗ ██╔╝██╔══██╗██╔════╝██╔══██╗" -ForegroundColor Cyan
    Write-Host " ██║      ╚████╔╝ ██████╔╝█████╗  ██████╔╝" -ForegroundColor Cyan
    Write-Host " ██║       ╚██╔╝  ██╔══██╗██╔══╝  ██╔══██╗" -ForegroundColor Cyan
    Write-Host " ╚██████╗   ██║   ██████╔╝███████╗██║  ██║" -ForegroundColor Cyan
    Write-Host "  ╚═════╝   ╚═╝   ╚═════╝ ╚══════╝╚═╝  ╚═╝" -ForegroundColor Cyan
    Write-Host "       S E N T I N E L   I N S T A L L E R" -ForegroundColor Cyan
    Write-Host ""

    # ────────────────────────────────────────────────────────────
    # Forgejo Token — collect, validate, 3 attempts
    # ────────────────────────────────────────────────────────────
    Write-Step "Forgejo Access Token"

    $MAX_ATTEMPTS = 3
    $attempt      = 0
    $validated    = $false

    while ($attempt -lt $MAX_ATTEMPTS -and -not $validated) {
        $attempt++

        $script:RawToken = Read-SecureInput "  Enter Forgejo Access Token: "

        if ([string]::IsNullOrWhiteSpace($script:RawToken)) {
            Write-Host ""
            Write-Host "  ✗ Token cannot be empty (attempt $attempt/$MAX_ATTEMPTS)." -ForegroundColor Red
            Write-Host "    Generate at: $forgejoBase/user/settings/applications" -ForegroundColor DarkGray
            Write-Host "    (permission: repository → Read)" -ForegroundColor DarkGray
            if ($attempt -eq $MAX_ATTEMPTS) { Read-Host "Press Enter to exit"; exit 1 }
            continue
        }
        Write-Host ""

        # Validate by checking the private files + installer directly
        $vHdrs = @{
            Authorization = "token $($script:RawToken)"
            "User-Agent"  = "CyberSentinel-Agent-Installer"
            Accept        = "application/json"
        }

        $job = Start-Job -ScriptBlock {
            param($api, $owner, $repo, $ref, $agentDir, $installerPath, $hdrs)
            [Net.ServicePointManager]::SecurityProtocol =
                [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
            $files = @(
                "$agentDir/ossec.conf",
                "$agentDir/enrich.ps1",
                "$agentDir/sysmon.ps1",
                $installerPath
            )
            foreach ($f in $files) {
                $url = "$api/repos/$owner/$repo/contents/$f"
                if ($ref) { $url += "?ref=$ref" }
                try {
                    Invoke-WebRequest -Uri $url -Headers $hdrs -Method GET -UseBasicParsing | Out-Null
                } catch {
                    $code = $null
                    if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
                    return [pscustomobject]@{ Ok = $false; Status = $code; File = $f; Message = $_.Exception.Message }
                }
            }
            return [pscustomobject]@{ Ok = $true }
        } -ArgumentList $forgejoApi, $privateRepoOwner, $privateRepoName, $privateRepoRef,
                        $privateAgentDir, $privateScriptPath, $vHdrs
        Remove-Variable vHdrs

        Show-Spinner -Job $job -Label "Validating Forgejo access..." -NoThrow

        $vResult = Receive-Job $job -Wait -ErrorAction SilentlyContinue | Select-Object -Last 1
        Remove-Job $job -Force -ErrorAction SilentlyContinue

        if ($vResult -and $vResult.Ok) {
            Write-Host "  ✓ Forgejo access confirmed." -ForegroundColor Green
            $validated = $true
        } else {
            Write-Host "  ✗ Forgejo access failed (attempt $attempt/$MAX_ATTEMPTS)." -ForegroundColor Red
            $status = if ($vResult) { $vResult.Status } else { $null }
            switch ($status) {
                401 {
                    Write-Host "    The token is invalid, revoked or expired." -ForegroundColor DarkGray
                }
                403 {
                    Write-Host "    The token is missing the 'repository: Read' permission." -ForegroundColor DarkGray
                }
                404 {
                    Write-Host "    The token's user cannot see $privateRepoOwner/$privateRepoName" -ForegroundColor DarkGray
                    Write-Host "    (not an org/team member or collaborator), or a file is missing:" -ForegroundColor DarkGray
                    Write-Host "      $($vResult.File)" -ForegroundColor DarkGray
                }
                default {
                    Write-Host "    Could not reach $forgejoBase." -ForegroundColor DarkGray
                    Write-Host "      • check network / VPN / DNS for git.vgipl.com" -ForegroundColor DarkGray
                    Write-Host "      • check the server's TLS certificate is trusted on this machine" -ForegroundColor DarkGray
                    if ($vResult -and $vResult.Message) {
                        Write-Host "      ($($vResult.Message))" -ForegroundColor DarkGray
                    }
                }
            }
            Write-Host "    Tokens: $forgejoBase/user/settings/applications" -ForegroundColor DarkGray
            if ($attempt -eq $MAX_ATTEMPTS) { Read-Host "Press Enter to exit"; exit 1 }
            Write-Host "  Please try again." -ForegroundColor Yellow
        }
    }

    # ────────────────────────────────────────────────────────────
    # Fetch private installer into memory + execute
    #
    # The script is downloaded via the Forgejo contents API
    # (returns base64), decoded into a string in RAM, and run
    # with Invoke-Expression. It is NEVER written to disk.
    #
    # CS_TOKEN_PREVALIDATED and CS_FORGEJO_TOKEN are set as env vars
    # so the main script skips its own banner + token step entirely,
    # producing one seamless unbroken flow for the user.
    # ────────────────────────────────────────────────────────────
    $fetchUrl = "$forgejoApi/repos/$privateRepoOwner/$privateRepoName/contents/$privateScriptPath"
    if ($privateRepoRef) { $fetchUrl += "?ref=$privateRepoRef" }
    $fetchHdrs = @{
        Authorization = "token $($script:RawToken)"
        "User-Agent"  = "CyberSentinel-Agent-Installer"
        Accept        = "application/json"
    }

    $job = Start-Job -ScriptBlock {
        param($url, $hdrs)
        [Net.ServicePointManager]::SecurityProtocol =
            [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $response = Invoke-RestMethod -Uri $url -Headers $hdrs -Method GET -ErrorAction Stop
        return [System.Text.Encoding]::UTF8.GetString(
                   [System.Convert]::FromBase64String($response.content))
    } -ArgumentList $fetchUrl, $fetchHdrs
    Remove-Variable fetchHdrs

    Show-Spinner -Job $job -Label "Loading installer..."

    $installerScript = Receive-Job $job -Wait -ErrorAction Stop
    Remove-Job $job -Force -ErrorAction SilentlyContinue

    if ([string]::IsNullOrWhiteSpace($installerScript)) {
        throw "Installer script downloaded from Forgejo was empty."
    }
    # Strip a UTF-8 BOM if the file was saved with one
    $installerScript = $installerScript.TrimStart([char]0xFEFF)

    # Pass token + flag to main script via env vars.
    # Main script reads these, wipes them immediately, and skips
    # its own banner + token step — user sees one continuous flow.
    $env:CS_TOKEN_PREVALIDATED = "1"
    $env:CS_FORGEJO_TOKEN      = $script:RawToken

    # Wipe our local copy now — env var is the only reference left
    $script:RawToken = $null
    [System.GC]::Collect()

    # Run installer from memory — no file on disk at any point
    Invoke-Expression $installerScript

} finally {
    # Guaranteed wipe on any exit path including Ctrl+C
    $script:RawToken           = $null
    $env:CS_TOKEN_PREVALIDATED = $null
    $env:CS_FORGEJO_TOKEN      = $null
    [System.GC]::Collect()
}
