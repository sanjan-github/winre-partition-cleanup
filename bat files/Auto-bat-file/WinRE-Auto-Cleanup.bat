@echo off
setlocal EnableExtensions
title WinRE Cleanup - Automatic Mode
color 0A

:: Step 1 - Check administrator privileges
net session >nul 2>&1
if errorlevel 1 (
    echo ==================================================
    echo   ADMINISTRATOR PRIVILEGES REQUIRED
    echo ==================================================
    echo.
    echo ERROR: This script is not running as Administrator.
    echo Please right-click "%~nx0" and select "Run as administrator".
    echo.
    pause
    exit /b 1
)

set "SELF_PATH=%~f0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$ErrorActionPreference = 'Stop'; $raw = [System.IO.File]::ReadAllText($env:SELF_PATH); $marker = '#__PS_' + 'START__'; $parts = $raw -split $marker, 2; if ($parts.Count -lt 2) { throw 'Embedded PowerShell block not found.' }; & ([scriptblock]::Create($parts[1]))"
set "PS_EXIT=%ERRORLEVEL%"
echo.
pause
exit /b %PS_EXIT%

#__PS_START__
$ErrorActionPreference = 'Stop'

$GPT_EFI      = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
$GPT_MSR      = '{e3c9e316-0b5c-4db8-817d-f92df00215ae}'
$GPT_RECOVERY = '{de94bba4-06d1-4d40-a16a-bfd50179d6ac}'
$GPT_BASIC    = '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'

$script:WinreWasEnabled   = $false
$script:WinreDisabledByUs = $false
$script:NewPartCreated    = $false

function Write-Section([string]$Title) {
    Write-Host ""
    Write-Host "==================================================" -ForegroundColor Green
    Write-Host "  $Title" -ForegroundColor Green
    Write-Host "==================================================" -ForegroundColor Green
}

function Confirm-YesNo([string]$Prompt) {
    while ($true) {
        $ans = (Read-Host "$Prompt (Y/N)").Trim()
        if ($ans -match '^(?i)y(es)?$') { return $true }
        if ($ans -match '^(?i)n(o)?$')  { return $false }
        Write-Host "Please enter Y or N." -ForegroundColor Yellow
    }
}

function Invoke-DiskPartScript([string[]]$Lines) {
    $tmp = Join-Path $env:TEMP ("winre_dp_" + [guid]::NewGuid().ToString("N") + ".txt")
    try {
        [System.IO.File]::WriteAllLines($tmp, $Lines, [System.Text.Encoding]::ASCII)
        $out = & diskpart.exe /s $tmp 2>&1
        $rc = $LASTEXITCODE
        $out | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
        if ($rc -ne 0) {
            $errLines = ($out | Where-Object { $_ -match '(?i)(error|failed|not valid|not allowed|cannot|denied|There is no)' }) -join ' | '
            if ($errLines) { throw "DiskPart failed (exit $rc): $errLines" }
            throw "DiskPart exited with code $rc."
        }
        $badLines = @($out | Where-Object { $_ -match '(?i)(DiskPart has encountered an error|Virtual Disk Service error|There is no |is not valid|is not allowed|cannot |failed|Access is denied|The arguments specified)' })
        if ($badLines.Count -gt 0) {
            throw "DiskPart command-level error: $($badLines -join ' | ')"
        }
    } finally {
        if (Test-Path $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Get-ReagentInfo {
    $lines = & reagentc.exe /info 2>&1
    $rc = $LASTEXITCODE
    $text = ($lines | Out-String)
    if ($rc -ne 0) {
        throw "reagentc /info failed with exit code $rc. Output: $($text.Trim())"
    }

    $enabled  = $text -match 'Windows RE status:\s*Enabled'
    $disabled = $text -match 'Windows RE status:\s*Disabled'
    if ($enabled -eq $disabled) {
        throw "Unable to determine a valid WinRE status from 'reagentc /info' (only English Windows display output is supported). Output: $($text.Trim())"
    }

    $diskNum = $null
    $partNum = $null
    $loc = $null
    if ($text -match 'Windows RE location:\s*(\S+)') {
        $loc = $Matches[1]
        if ($loc -match 'harddisk(\d+)\\partition(\d+)') {
            $diskNum = [int]$Matches[1]
            $partNum = [int]$Matches[2]
        }
    }

    if ($enabled -and ($null -eq $diskNum -or $null -eq $partNum)) {
        throw "WinRE is enabled, but its physical disk/partition location could not be identified from: $loc"
    }
    if ($enabled) {
        $activePart = Get-Partition -DiskNumber $diskNum -PartitionNumber $partNum -ErrorAction SilentlyContinue
        if (-not $activePart) {
            throw "WinRE reports Disk $diskNum Partition $partNum, but that partition does not exist."
        }
    }

    return [PSCustomObject]@{
        ExitCode   = $rc
        RawText    = $text
        IsEnabled  = $enabled
        IsDisabled = $disabled
        Location   = $loc
        DiskNumber = $diskNum
        PartNumber = $partNum
    }
}

function Test-ValidWinreImage([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "WinRE backup verification failed: '$Path' not found."
    }
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.Length -lt 1024) {
        throw "WinRE backup verification failed: '$Path' is unexpectedly small ($($item.Length) bytes)."
    }
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    try {
        $header = New-Object byte[] 5
        $read = $fs.Read($header, 0, 5)
        if ($read -lt 5 -or [System.Text.Encoding]::ASCII.GetString($header) -ne 'MSWIM') {
            throw "WinRE backup verification failed: '$Path' is not a valid readable WIM image."
        }
    } finally {
        $fs.Dispose()
    }
    $hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash

    $dismOut = & dism.exe /Get-WimInfo /WimFile:"$Path" 2>&1
    $dismRc = $LASTEXITCODE
    $dismText = ($dismOut | Out-String)
    if ($dismRc -ne 0 -or $dismText -notmatch 'Index\s*:\s*1') {
        throw "WinRE structural WIM validation failed via DISM (exit $dismRc)."
    }

    return [PSCustomObject]@{
        Path   = $Path
        Bytes  = [int64]$item.Length
        Sha256 = $hash
    }
}

function Get-NonGuidAccessPaths([Microsoft.Management.Infrastructure.CimInstance]$Partition) {
    $bad = @()
    if ($Partition.AccessPaths) {
        foreach ($ap in $Partition.AccessPaths) {
            if ($ap -and ($ap -notmatch '^\\\\\?\\Volume\{[0-9a-fA-F-]+\}\\?$')) {
                $bad += $ap
            }
        }
    }
    return $bad
}

function Get-TrailingUnallocatedExtent([int]$DiskNumber, [int]$OsPartNum) {
    $diskObj = Get-Disk -Number $DiskNumber -ErrorAction Stop
    $parts = @(Get-Partition -DiskNumber $DiskNumber | Sort-Object Offset)
    if ($parts.Count -eq 0) {
        return [PSCustomObject]@{ Offset = 0; SizeMB = 0; IsAfterOS = $false; LastPartNum = $null }
    }
    $lastPart = $parts[-1]
    $tailOffset = [int64]$lastPart.Offset + [int64]$lastPart.Size
    $tailBytes = [int64]$diskObj.Size - $tailOffset
    if ($tailBytes -lt 0) { $tailBytes = 0 }
    return [PSCustomObject]@{
        Offset      = $tailOffset
        SizeBytes   = $tailBytes
        SizeMB      = [math]::Floor($tailBytes / 1MB)
        IsAfterOS   = ($lastPart.PartitionNumber -eq $OsPartNum)
        LastPartNum = $lastPart.PartitionNumber
    }
}

function Get-ClassifiedPartitions([int]$DiskNumber, [string]$SysDriveLetter, [int]$OsPartNum, [PSCustomObject]$ReInfo) {
    $parts = Get-Partition -DiskNumber $DiskNumber | Sort-Object PartitionNumber
    $result = @()
    foreach ($p in $parts) {
        $vol = $p | Get-Volume -ErrorAction SilentlyContinue
        $sizeMB = [math]::Round($p.Size / 1MB)
        $letter = if ($p.DriveLetter) { "$($p.DriveLetter):" } else { "" }
        $label  = if ($vol -and $vol.FileSystemLabel) { $vol.FileSystemLabel } else { "" }
        $gpt    = if ($p.GptType) { $p.GptType.ToLowerInvariant() } else { "" }

        $isActiveWinRE = ($ReInfo.DiskNumber -eq $DiskNumber -and $ReInfo.PartNumber -eq $p.PartitionNumber)
        $isOsPart = ($p.PartitionNumber -eq $OsPartNum) -or ($p.DriveLetter -and ($p.DriveLetter.ToString().ToUpperInvariant() -eq $SysDriveLetter.ToUpperInvariant()))

        $role = "Unknown / Unclassified"
        if ($gpt -eq $GPT_EFI -or $p.Type -eq 'System' -or $p.IsSystem) {
            $role = "EFI System"
        } elseif ($gpt -eq $GPT_MSR -or $p.Type -eq 'Reserved') {
            $role = "Microsoft Reserved"
        } elseif ($isOsPart -or $p.IsBoot) {
            $role = "Windows OS ($letter)"
        } elseif ($gpt -eq $GPT_RECOVERY) {
            $role = if ($isActiveWinRE) { "Recovery [ACTIVE WinRE]" } else { "Recovery [Not configured for WinRE]" }
        } elseif ($gpt -eq $GPT_BASIC) {
            $role = if ($letter) { "Basic Data ($letter)" } else { "Unmounted Basic Data" }
        }

        $result += [PSCustomObject]@{
            PartitionNumber = $p.PartitionNumber
            Role            = $role
            SizeMB          = $sizeMB
            Label           = $label
            GptType         = $gpt
        }
    }
    return $result
}

function Restore-WinreOnFailure {
    if ($script:WinreDisabledByUs -and -not $script:NewPartCreated) {
        Write-Host ""
        Write-Host "Attempting fail-safe restoration of WinRE ('reagentc /enable')..." -ForegroundColor Yellow
        & reagentc.exe /enable | Out-Host
        if ($LASTEXITCODE -ne 0) {
            Write-Host "WARNING: reagentc /enable failed with exit code $LASTEXITCODE." -ForegroundColor Red
            return
        }
        try {
            $verifyRe = Get-ReagentInfo
            if ($verifyRe.IsEnabled -and $null -ne $verifyRe.DiskNumber -and $null -ne $verifyRe.PartNumber) {
                $restoredPart = Get-Partition -DiskNumber $verifyRe.DiskNumber -PartitionNumber $verifyRe.PartNumber -ErrorAction SilentlyContinue
                if ($restoredPart) {
                    Write-Host "Verified: WinRE restored to Enabled on Disk $($verifyRe.DiskNumber) Partition $($verifyRe.PartNumber)." -ForegroundColor Green
                    return
                }
            }
            Write-Host "WARNING: WinRE restoration verification failed. Current state:`n$($verifyRe.RawText)" -ForegroundColor Red
        } catch {
            Write-Host "WARNING: Could not verify restored WinRE state: $($_.Exception.Message)" -ForegroundColor Red
        }
    } elseif ($script:WinreDisabledByUs) {
        Write-Host ""
        Write-Host "==================================================" -ForegroundColor Red
        Write-Host "  CRITICAL RECOVERY NOTICE" -ForegroundColor Red
        Write-Host "==================================================" -ForegroundColor Red
        Write-Host "WinRE is currently DISABLED and a new partition was already created." -ForegroundColor Red
        Write-Host "Inspect Disk Management and run 'reagentc /info' before re-enabling WinRE." -ForegroundColor Yellow
    }
}

try {
    Write-Section "WINDOWS RECOVERY CLEANUP - AUTOMATIC MODE"
    Write-Host "Automatic mode verifies all preconditions (including trailing unallocated"
    Write-Host "space location), then rebuilds WinRE. It does NOT delete existing partitions."
    Write-Host "(Use WinRE-Cleanup-Guided.bat for interactive recovery partition cleanup.)"

    # Step 2 - Detect the Windows installation disk
    $sysDrive = $env:SystemDrive.TrimEnd(':')
    $osPart = Get-Partition -DriveLetter $sysDrive -ErrorAction Stop
    $disk = Get-Disk -Number $osPart.DiskNumber -ErrorAction Stop

    # Step 3 - Display disk information
    Write-Section "WINDOWS SYSTEM DISK DETECTED"
    Write-Host ("Disk Number     : {0}" -f $disk.Number)
    Write-Host ("Model           : {0}" -f $disk.FriendlyName)
    Write-Host ("Size            : {0} GB" -f [math]::Round($disk.Size / 1GB, 2))
    Write-Host ("Partition Style : {0}" -f $disk.PartitionStyle)
    Write-Host ("Windows Drive   : {0} (Partition {1})" -f $env:SystemDrive, $osPart.PartitionNumber)

    if ($disk.PartitionStyle -ne 'GPT') {
        throw "Precondition failed: GPT disk required. Detected: $($disk.PartitionStyle)."
    }
    if (Get-Volume -DriveLetter 'R' -ErrorAction SilentlyContinue) {
        throw "Precondition failed: Drive letter R: is already in use."
    }

    Write-Host ""
    Write-Host "BitLocker status ($($env:SystemDrive)):" -ForegroundColor Gray
    & manage-bde.exe -status $env:SystemDrive | Out-Host

    # Step 4 & 5 - Discover partitions & active WinRE
    $reInfo = Get-ReagentInfo
    $classified = Get-ClassifiedPartitions -DiskNumber $disk.Number -SysDriveLetter $sysDrive -OsPartNum $osPart.PartitionNumber -ReInfo $reInfo

    Write-Section "PARTITIONS FOUND (DISK $($disk.Number))"
    foreach ($c in $classified) {
        $lbl = if ($c.Label) { " [$($c.Label)]" } else { "" }
        Write-Host ("Partition {0,-2} - {1} ({2} MB){3}" -f $c.PartitionNumber, $c.Role, $c.SizeMB, $lbl)
    }

    Write-Host ""
    Write-Host "WinRE Status   : $(if ($reInfo.IsEnabled) { 'Enabled' } else { 'Disabled' })"
    Write-Host "WinRE Location : $(if ($reInfo.Location) { $reInfo.Location } else { '(none)' })"

    Write-Section "REQUIRED SAFETY CHECKS"
    Write-Host "[1] Important files are backed up."
    Write-Host "[2] Windows Recovery USB is available."
    Write-Host "[3] BitLocker recovery key is saved (or BitLocker is suspended)."
    Write-Host "[4] Unused recovery partitions were removed and trailing unallocated space is ready after $($env:SystemDrive)."
    Write-Host "[5] EFI, MSR, and $($env:SystemDrive) are intact."
    Write-Host ""

    if (-not (Confirm-YesNo "Have all safety checks been completed?")) {
        Write-Host "Operation cancelled. No changes were made." -ForegroundColor Yellow
        exit 0
    }
    if (-not (Confirm-YesNo "Start automatic WinRE reconstruction on Disk $($disk.Number)?")) {
        Write-Host "Operation cancelled. No changes were made." -ForegroundColor Yellow
        exit 0
    }

    # Strict Requirement 1: Disable WinRE and verify readable DISM + MSWIM + SHA-256
    Write-Host ""
    Write-Host "[1/6] Checking and disabling WinRE..." -ForegroundColor Cyan
    if ($reInfo.IsEnabled) {
        $script:WinreWasEnabled = $true
        & reagentc.exe /disable | Out-Host
        if ($LASTEXITCODE -ne 0) {
            throw "reagentc /disable failed with exit code $LASTEXITCODE."
        }
        $reAfterDisable = Get-ReagentInfo
        if (-not $reAfterDisable.IsDisabled) {
            throw "Verification failed: WinRE does not report as Disabled after running reagentc /disable."
        }
        $script:WinreDisabledByUs = $true
    } else {
        Write-Host "WinRE is already disabled." -ForegroundColor Yellow
    }

    $winrePath = Join-Path $env:SystemRoot "System32\Recovery\Winre.wim"
    $winreBackup = Test-ValidWinreImage -Path $winrePath
    $requiredMB = [math]::Ceiling($winreBackup.Bytes / 1MB) + 500
    Write-Host "Verified readable Winre.wim via DISM + MSWIM ($([math]::Round($winreBackup.Bytes / 1MB, 1)) MB). Required size: $requiredMB MB." -ForegroundColor Green
    Write-Host "SHA-256: $($winreBackup.Sha256)" -ForegroundColor Gray

    # Precondition: verify trailing unallocated extent location & size
    $tailExtent = Get-TrailingUnallocatedExtent -DiskNumber $disk.Number -OsPartNum $osPart.PartitionNumber
    Write-Host "Trailing unallocated extent on Disk $($disk.Number): $($tailExtent.SizeMB) MB (after Partition $($tailExtent.LastPartNum), IsAfterOS=$($tailExtent.IsAfterOS))."
    if (-not $tailExtent.IsAfterOS) {
        throw "Precondition failed: Unallocated space is not at the end of Disk $($disk.Number) immediately after $($env:SystemDrive) (last partition is Partition $($tailExtent.LastPartNum)). Clean up trailing partitions in Disk Management or use WinRE-Cleanup-Guided.bat."
    }
    if ($tailExtent.SizeMB -lt $requiredMB) {
        throw "Precondition failed: Trailing unallocated space is $($tailExtent.SizeMB) MB, but $requiredMB MB is required."
    }

    # Create and format recovery partition
    Write-Host ""
    Write-Host "[2/6] Creating and formatting $requiredMB MB recovery partition..." -ForegroundColor Cyan
    Invoke-DiskPartScript @(
        "select disk $($disk.Number)",
        "create partition primary size=$requiredMB id=de94bba4-06d1-4d40-a16a-bfd50179d6ac",
        'format quick fs=ntfs label="Windows RE tools"',
        "assign letter=R",
        "exit"
    )

    $recPart = Get-Partition -DriveLetter 'R' -ErrorAction SilentlyContinue
    $recVol  = Get-Volume -DriveLetter 'R' -ErrorAction SilentlyContinue
    if (-not $recPart -or -not $recVol -or $recPart.DiskNumber -ne $disk.Number -or $recVol.FileSystem -ne 'NTFS' -or $recPart.GptType.ToLowerInvariant() -ne $GPT_RECOVERY -or $recVol.SizeRemaining -lt $winreBackup.Bytes -or ([math]::Round($recPart.Size / 1MB) -lt ($requiredMB - 5))) {
        throw "Post-creation verification failed: R: is not a valid NTFS Recovery partition with sufficient size."
    }
    $script:NewPartCreated = $true
    $recPartNum = $recPart.PartitionNumber

    # Clear stale ReAgent.xml and copy Winre.wim
    Write-Host ""
    Write-Host "[3/6] Clearing stale ReAgent.xml and copying Winre.wim..." -ForegroundColor Cyan
    $reAgentXml = Join-Path $env:SystemRoot "System32\Recovery\ReAgent.xml"
    if (Test-Path -LiteralPath $reAgentXml) {
        Remove-Item -LiteralPath $reAgentXml -Force
        if (Test-Path -LiteralPath $reAgentXml) {
            throw "Failed to remove stale ReAgent.xml."
        }
    }

    $destDir = "R:\Recovery\WindowsRE"
    $destWinre = Join-Path $destDir "Winre.wim"
    New-Item -Path $destDir -ItemType Directory -Force | Out-Null
    & xcopy.exe $winreBackup.Path "$destDir\" /H /Y | Out-Host
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $destWinre)) {
        throw "Failed to copy Winre.wim to $destDir."
    }

    $copiedBackup = Test-ValidWinreImage -Path $destWinre
    if ($copiedBackup.Sha256 -ne $winreBackup.Sha256) {
        throw "Integrity check failed: Copied Winre.wim SHA-256 ($($copiedBackup.Sha256)) does not match original ($($winreBackup.Sha256))."
    }
    Write-Host "Verified copied Winre.wim integrity (DISM + SHA-256 match)." -ForegroundColor Green

    # Register recovery image
    Write-Host ""
    Write-Host "[4/6] Registering recovery image..." -ForegroundColor Cyan
    $winTarget = Join-Path $env:SystemDrive "Windows"
    & reagentc.exe /setreimage /path $destDir /target $winTarget | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "reagentc /setreimage failed with exit code $LASTEXITCODE."
    }

    # Remove R: and lock GPT attributes BEFORE enabling WinRE
    Write-Host ""
    Write-Host "[5/6] Removing R: and locking GPT recovery attributes..." -ForegroundColor Cyan
    Invoke-DiskPartScript @(
        "select disk $($disk.Number)",
        "select partition $recPartNum",
        "remove letter=R",
        "exit"
    )
    $checkVol = Get-Volume -DriveLetter 'R' -ErrorAction SilentlyContinue
    $checkPart = Get-Partition -DiskNumber $disk.Number -PartitionNumber $recPartNum -ErrorAction Stop
    if ($checkVol -or $checkPart.DriveLetter -or (Get-NonGuidAccessPaths -Partition $checkPart).Count -gt 0) {
        throw "Verification failed: Drive letter R: or non-GUID access path is still assigned."
    }

    Invoke-DiskPartScript @(
        "select disk $($disk.Number)",
        "select partition $recPartNum",
        "set id=de94bba4-06d1-4d40-a16a-bfd50179d6ac",
        "gpt attributes=0x8000000000000001",
        "exit"
    )
    $lockedPart = Get-Partition -DiskNumber $disk.Number -PartitionNumber $recPartNum -ErrorAction Stop
    if ($lockedPart.GptType.ToLowerInvariant() -ne $GPT_RECOVERY -or -not $lockedPart.IsHidden -or -not $lockedPart.NoDefaultDriveLetter -or $lockedPart.DriveLetter) {
        throw "Verification failed: Recovery partition GPT type or hidden/NoDefaultDriveLetter attributes not properly applied."
    }

    # Enable WinRE
    Write-Host ""
    Write-Host "[6/6] Enabling WinRE and verifying final state..." -ForegroundColor Cyan
    & reagentc.exe /enable | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "reagentc /enable failed with exit code $LASTEXITCODE."
    }

    # Final verification (No False Success)
    Write-Section "FINAL VERIFICATION"
    $finalRe = Get-ReagentInfo
    Write-Host $finalRe.RawText

    $finalPart = Get-Partition -DiskNumber $disk.Number -PartitionNumber $recPartNum -ErrorAction Stop
    $finalSizeMB = [math]::Round($finalPart.Size / 1MB)
    if (-not $finalRe.IsEnabled) {
        throw "Final verification failed: WinRE is NOT enabled."
    }
    if ($finalRe.DiskNumber -ne $disk.Number -or $finalRe.PartNumber -ne $recPartNum) {
        throw "Final verification failed: WinRE location ($($finalRe.Location)) does not point to Disk $($disk.Number) Partition $recPartNum."
    }
    if ($finalPart.GptType.ToLowerInvariant() -ne $GPT_RECOVERY -or -not $finalPart.IsHidden -or -not $finalPart.NoDefaultDriveLetter) {
        throw "Final verification failed: Recovery partition GPT attributes are invalid."
    }

    $script:WinreDisabledByUs = $false

    Write-Host ""
    Write-Host "SUCCESS: WinRE is enabled on Disk $($disk.Number) Partition $recPartNum ($finalSizeMB MB)." -ForegroundColor Green
    exit 0
}
catch {
    Write-Host ""
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    Restore-WinreOnFailure
    exit 1
}
