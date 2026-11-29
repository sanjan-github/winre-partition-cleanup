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
            throw "DiskPart exited with code $rc."
        }
    } finally {
        if (Test-Path $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Get-ReagentInfo {
    $lines = & reagentc.exe /info 2>&1
    $rc = $LASTEXITCODE
    $text = ($lines | Out-String)
    $enabled = $text -match 'Windows RE status:\s*Enabled'
    $disabled = $text -match 'Windows RE status:\s*Disabled'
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

function Get-ClassifiedPartitions([int]$DiskNumber, [string]$SysDriveLetter, [PSCustomObject]$ReInfo) {
    $parts = Get-Partition -DiskNumber $DiskNumber | Sort-Object PartitionNumber
    $result = @()
    foreach ($p in $parts) {
        $vol = $p | Get-Volume -ErrorAction SilentlyContinue
        $sizeMB = [math]::Round($p.Size / 1MB)
        $letter = if ($p.DriveLetter) { "$($p.DriveLetter):" } else { "" }
        $label  = if ($vol -and $vol.FileSystemLabel) { $vol.FileSystemLabel } else { "" }
        $gpt    = if ($p.GptType) { $p.GptType.ToLowerInvariant() } else { "" }

        $isActiveWinRE = ($ReInfo.DiskNumber -eq $DiskNumber -and $ReInfo.PartNumber -eq $p.PartitionNumber)
        $isOsPart = ($p.DriveLetter -and ($p.DriveLetter.ToString().ToUpperInvariant() -eq $SysDriveLetter.ToUpperInvariant()))

        $role = "Other"
        if ($gpt -eq $GPT_EFI -or $p.Type -eq 'System' -or $p.IsSystem) {
            $role = "EFI System"
        } elseif ($gpt -eq $GPT_MSR -or $p.Type -eq 'Reserved') {
            $role = "Microsoft Reserved"
        } elseif ($isOsPart -or $p.IsBoot) {
            $role = "Windows ($letter)"
        } elseif ($gpt -eq $GPT_RECOVERY -or $p.Type -eq 'Recovery') {
            $role = if ($isActiveWinRE) { "Recovery [ACTIVE WinRE]" } else { "Recovery" }
        } elseif ($gpt -eq $GPT_BASIC) {
            $role = if ($letter) { "Basic Data ($letter)" } else { "Unmounted OEM / Basic" }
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
        if ($LASTEXITCODE -eq 0) {
            Write-Host "WinRE was restored to its previous Enabled state." -ForegroundColor Green
        } else {
            Write-Host "WARNING: Automatic WinRE restore failed. Run 'reagentc /info' to inspect." -ForegroundColor Red
        }
    } elseif ($script:WinreDisabledByUs) {
        Write-Host ""
        Write-Host "WARNING: A new partition was created before failure." -ForegroundColor Red
        Write-Host "Inspect Disk Management and 'reagentc /info' before re-enabling WinRE." -ForegroundColor Yellow
    }
}

try {
    Write-Section "WINDOWS RECOVERY CLEANUP - AUTOMATIC MODE"
    Write-Host "Automatic mode verifies all preconditions, then rebuilds WinRE in"
    Write-Host "contiguous unallocated space. It does NOT delete existing OEM partitions."
    Write-Host "(Use WinRE-Cleanup-Guided.bat if you need interactive partition deletion.)"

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

    # Precondition checks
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
    $classified = Get-ClassifiedPartitions -DiskNumber $disk.Number -SysDriveLetter $sysDrive -ReInfo $reInfo

    Write-Section "PARTITIONS FOUND (DISK $($disk.Number))"
    foreach ($c in $classified) {
        $lbl = if ($c.Label) { " [$($c.Label)]" } else { "" }
        Write-Host ("Partition {0,-2} - {1} ({2} MB){3}" -f $c.PartitionNumber, $c.Role, $c.SizeMB, $lbl)
    }

    Write-Host ""
    Write-Host "WinRE Status   : $(if ($reInfo.IsEnabled) { 'Enabled' } elseif ($reInfo.IsDisabled) { 'Disabled' } else { 'Unknown' })"
    Write-Host "WinRE Location : $(if ($reInfo.Location) { $reInfo.Location } else { '(none)' })"

    Write-Section "REQUIRED SAFETY CHECKS"
    Write-Host "[1] Important files are backed up."
    Write-Host "[2] Windows Recovery USB is available."
    Write-Host "[3] BitLocker recovery key is saved (or BitLocker is suspended)."
    Write-Host "[4] Unused OEM partitions were removed and unallocated space is ready."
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

    # Strict Requirement 1: Disable WinRE and verify Winre.wim backup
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
    } elseif ($reInfo.IsDisabled) {
        Write-Host "WinRE is already disabled." -ForegroundColor Yellow
    } else {
        throw "Unable to determine WinRE status from 'reagentc /info'."
    }

    $winrePath = Join-Path $env:SystemRoot "System32\Recovery\Winre.wim"
    if (-not (Test-Path -LiteralPath $winrePath)) {
        throw "WinRE backup verification failed: '$winrePath' not found."
    }
    $winreItem = Get-Item -LiteralPath $winrePath -Force
    if ($winreItem.Length -le 0) {
        throw "WinRE backup verification failed: '$winrePath' is empty."
    }
    $winreBytes = [int64]$winreItem.Length
    $requiredMB = [math]::Ceiling($winreBytes / 1MB) + 500
    Write-Host "Verified Winre.wim ($([math]::Round($winreBytes / 1MB, 1)) MB). Required partition size: $requiredMB MB." -ForegroundColor Green

    # Precondition: verify contiguous unallocated space
    $diskRefresh = Get-Disk -Number $disk.Number -ErrorAction Stop
    $freeMB = [math]::Floor($diskRefresh.LargestFreeExtent / 1MB)
    Write-Host "Available contiguous unallocated space on Disk $($disk.Number): $freeMB MB"
    if ($freeMB -lt $requiredMB) {
        throw "Precondition failed: Insufficient contiguous unallocated space ($freeMB MB available, $requiredMB MB required)."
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
    if (-not $recPart -or -not $recVol -or $recPart.DiskNumber -ne $disk.Number -or $recVol.FileSystem -ne 'NTFS' -or $recPart.GptType.ToLowerInvariant() -ne $GPT_RECOVERY -or $recVol.SizeRemaining -lt $winreBytes) {
        throw "Post-creation verification failed: R: is not a valid NTFS Recovery partition."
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
    New-Item -Path $destDir -ItemType Directory -Force | Out-Null
    & xcopy.exe $winrePath "$destDir\" /H /Y | Out-Host
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath "$destDir\Winre.wim")) {
        throw "Failed to copy Winre.wim to $destDir."
    }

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
    if ((Get-Volume -DriveLetter 'R' -ErrorAction SilentlyContinue) -or (Get-Partition -DiskNumber $disk.Number -PartitionNumber $recPartNum -ErrorAction Stop).DriveLetter) {
        throw "Verification failed: Drive letter R: is still assigned."
    }

    Invoke-DiskPartScript @(
        "select disk $($disk.Number)",
        "select partition $recPartNum",
        "set id=de94bba4-06d1-4d40-a16a-bfd50179d6ac",
        "gpt attributes=0x8000000000000001",
        "exit"
    )
    $lockedPart = Get-Partition -DiskNumber $disk.Number -PartitionNumber $recPartNum -ErrorAction Stop
    if ($lockedPart.GptType.ToLowerInvariant() -ne $GPT_RECOVERY -or -not $lockedPart.NoDefaultDriveLetter -or $lockedPart.DriveLetter) {
        throw "Verification failed: Recovery partition GPT type or NoDefaultDriveLetter attribute not properly applied."
    }

    # Enable WinRE
    Write-Host ""
    Write-Host "[6/6] Enabling WinRE and verifying final state..." -ForegroundColor Cyan
    & reagentc.exe /enable | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "reagentc /enable failed with exit code $LASTEXITCODE."
    }
    $script:WinreDisabledByUs = $false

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
    if ($finalPart.GptType.ToLowerInvariant() -ne $GPT_RECOVERY -or -not $finalPart.NoDefaultDriveLetter) {
        throw "Final verification failed: Recovery partition GPT attributes are invalid."
    }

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
