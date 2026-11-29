@echo off
setlocal EnableExtensions
title WinRE Cleanup - Guided Mode
color 0B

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

$script:WinreWasEnabled  = $false
$script:WinreDisabledByUs = $false
$script:DeletedAnyPart   = $false
$script:NewPartCreated   = $false

function Write-Section([string]$Title) {
    Write-Host ""
    Write-Host "==================================================" -ForegroundColor Cyan
    Write-Host "  $Title" -ForegroundColor Cyan
    Write-Host "==================================================" -ForegroundColor Cyan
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
        $protected = $false
        if ($gpt -eq $GPT_EFI -or $p.Type -eq 'System' -or $p.IsSystem) {
            $role = "EFI System"
            $protected = $true
        } elseif ($gpt -eq $GPT_MSR -or $p.Type -eq 'Reserved') {
            $role = "Microsoft Reserved"
            $protected = $true
        } elseif ($isOsPart -or $p.IsBoot) {
            $role = "Windows ($letter)"
            $protected = $true
        } elseif ($gpt -eq $GPT_RECOVERY -or $p.Type -eq 'Recovery') {
            $role = if ($isActiveWinRE) { "Recovery [ACTIVE WinRE]" } else { "Recovery" }
        } elseif ($gpt -eq $GPT_BASIC) {
            if ($letter) {
                $role = "Basic Data ($letter)"
                $protected = $true
            } else {
                $role = "Unmounted OEM / Basic"
            }
        }

        $result += [PSCustomObject]@{
            PartitionNumber      = $p.PartitionNumber
            Role                 = $role
            SizeMB               = $sizeMB
            Letter               = $letter
            Label                = $label
            GptType              = $gpt
            IsHidden             = [bool]$p.IsHidden
            NoDefaultDriveLetter = [bool]$p.NoDefaultDriveLetter
            IsSystem             = [bool]$p.IsSystem
            IsBoot               = [bool]$p.IsBoot
            IsActiveWinRE        = $isActiveWinRE
            IsProtected          = $protected
            IsRecovery           = ($gpt -eq $GPT_RECOVERY -or $p.Type -eq 'Recovery')
        }
    }
    return $result
}

function Restore-WinreOnFailure {
    if ($script:WinreDisabledByUs -and -not $script:NewPartCreated -and -not $script:DeletedAnyPart) {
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
        Write-Host "WARNING: WinRE is currently disabled and partitions were modified." -ForegroundColor Red
        Write-Host "Inspect Disk Management and 'reagentc /info' before re-enabling WinRE." -ForegroundColor Yellow
    }
}

try {
    Write-Section "WINDOWS RECOVERY CLEANUP - GUIDED MODE"
    Write-Host "WARNING: Modifying disk partitions carries inherent risk." -ForegroundColor Yellow
    Write-Host "Ensure important files are backed up, you have a Windows Recovery USB," -ForegroundColor Yellow
    Write-Host "and your BitLocker recovery key is saved (or BitLocker is suspended)." -ForegroundColor Yellow

    # Step 2 - Detect the Windows installation disk (never hardcode Disk 0 or C:)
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
        throw "This script supports GPT disks only. Detected style: $($disk.PartitionStyle)."
    }

    if (Get-Volume -DriveLetter 'R' -ErrorAction SilentlyContinue) {
        throw "Temporary drive letter R: is already in use. Free R: and run again."
    }

    Write-Host ""
    Write-Host "BitLocker status ($($env:SystemDrive)):" -ForegroundColor Gray
    & manage-bde.exe -status $env:SystemDrive | Out-Host

    # Step 4 & 5 - Discover partitions & identify active WinRE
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

    # Strict Requirement 1: WinRE backup verification before any deletion
    Write-Section "STEP 1: PARK & VERIFY WINRE IMAGE"
    if ($reInfo.IsEnabled) {
        Write-Host "WinRE is currently active on Disk $($reInfo.DiskNumber) Partition $($reInfo.PartNumber)." -ForegroundColor Yellow
        Write-Host "We must disable WinRE first so Windows parks Winre.wim safely on $($env:SystemDrive)."
        if (-not (Confirm-YesNo "Disable WinRE and verify Winre.wim backup now?")) {
            Write-Host "Operation cancelled. No changes were made." -ForegroundColor Yellow
            exit 0
        }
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
        throw "WinRE backup verification failed: '$winrePath' was not found outside the recovery partition."
    }
    $winreItem = Get-Item -LiteralPath $winrePath -Force
    if ($winreItem.Length -le 0) {
        throw "WinRE backup verification failed: '$winrePath' is empty (0 bytes)."
    }
    $winreBytes = [int64]$winreItem.Length
    $requiredMB = [math]::Ceiling($winreBytes / 1MB) + 500
    Write-Host "Verified Winre.wim at '$winrePath' ($([math]::Round($winreBytes / 1MB, 1)) MB)." -ForegroundColor Green
    Write-Host "Required new recovery partition size: $requiredMB MB (Winre.wim + 500 MB headroom)." -ForegroundColor Green

    # Step 6, 7, 8 - Present eligible recovery partitions, validate selection, and delete with confirmation
    Write-Section "STEP 2: CLEAN UP UNUSED RECOVERY PARTITIONS"
    $reInfo = Get-ReagentInfo
    while ($true) {
        $classified = Get-ClassifiedPartitions -DiskNumber $disk.Number -SysDriveLetter $sysDrive -ReInfo $reInfo
        $eligible = @($classified | Where-Object { -not $_.IsProtected -and ($_.IsRecovery -or $_.Role -eq 'Unmounted OEM / Basic') })

        if ($eligible.Count -eq 0) {
            Write-Host "No eligible recovery or unmounted OEM partitions remain on Disk $($disk.Number)." -ForegroundColor Green
            break
        }

        Write-Host ""
        Write-Host "Eligible recovery / unmounted OEM partitions on Disk $($disk.Number):" -ForegroundColor Cyan
        foreach ($e in $eligible) {
            $note = if ($e.IsActiveWinRE) { "Configured for WinRE (now disabled/parked)" } else { "Not currently configured for WinRE" }
            $lbl = if ($e.Label) { " | Label: $($e.Label)" } else { "" }
            Write-Host ("  Partition {0,-2} - {1} MB | {2}{3} | {4}" -f $e.PartitionNumber, $e.SizeMB, $e.Role, $lbl, $note)
        }
        Write-Host ""
        Write-Host "Tip: Delete from highest partition number to lowest. Type 'done' to continue." -ForegroundColor Gray
        $selection = (Read-Host "Select partition number to inspect and delete (or 'done')").Trim()

        if ($selection -eq '' -or $selection -match '^(?i)done$') {
            break
        }

        # Step 7 - Strict validation of user selection
        if ($selection -notmatch '^[1-9][0-9]*$') {
            Write-Host "ERROR: Invalid input. Enter a positive integer partition number or 'done'." -ForegroundColor Red
            continue
        }
        $selNum = [int]$selection

        $target = $classified | Where-Object { $_.PartitionNumber -eq $selNum } | Select-Object -First 1
        if (-not $target) {
            Write-Host "ERROR: Partition $selNum does not exist on Disk $($disk.Number)." -ForegroundColor Red
            continue
        }
        if ($target.IsProtected) {
            Write-Host "BLOCKED: Partition $selNum ($($target.Role)) is protected and cannot be deleted." -ForegroundColor Red
            continue
        }
        if (-not $target.IsRecovery -and $target.Role -ne 'Unmounted OEM / Basic') {
            Write-Host "BLOCKED: Partition $selNum ($($target.Role)) is not an eligible recovery or unmounted OEM partition." -ForegroundColor Red
            continue
        }

        Write-Host ""
        Write-Host "Inspecting Disk $($disk.Number), Partition $($target.PartitionNumber):" -ForegroundColor Yellow
        Write-Host "  Role                 : $($target.Role)"
        Write-Host "  Size                 : $($target.SizeMB) MB"
        Write-Host "  GPT Type             : $($target.GptType)"
        Write-Host "  Hidden / NoDriveLet  : $($target.IsHidden) / $($target.NoDefaultDriveLetter)"
        Write-Host "  Label                : $(if ($target.Label) { $target.Label } else { '(none)' })"

        if (-not (Confirm-YesNo "Permanently DELETE Disk $($disk.Number), Partition $($target.PartitionNumber)?")) {
            Write-Host "Skipped Partition $($target.PartitionNumber)." -ForegroundColor Gray
            continue
        }

        # Re-check disk and partition immediately before deletion
        $livePart = Get-Partition -DiskNumber $disk.Number -PartitionNumber $selNum -ErrorAction SilentlyContinue
        if (-not $livePart) {
            throw "Pre-deletion re-check failed: Partition $selNum no longer exists on Disk $($disk.Number)."
        }
        $liveGpt = if ($livePart.GptType) { $livePart.GptType.ToLowerInvariant() } else { "" }
        if ($liveGpt -eq $GPT_EFI -or $liveGpt -eq $GPT_MSR -or $livePart.IsSystem -or $livePart.IsBoot -or $livePart.DriveLetter) {
            throw "Pre-deletion re-check BLOCKED deletion of Partition $selNum due to protected attributes."
        }

        Invoke-DiskPartScript @(
            "select disk $($disk.Number)",
            "select partition $selNum",
            "delete partition override",
            "exit"
        )

        # Verify deletion
        if (Get-Partition -DiskNumber $disk.Number -PartitionNumber $selNum -ErrorAction SilentlyContinue) {
            throw "Post-deletion verification failed: Partition $selNum still exists on Disk $($disk.Number)."
        }
        $script:DeletedAnyPart = $true
        Write-Host "Verified: Partition $selNum deleted from Disk $($disk.Number)." -ForegroundColor Green
    }

    # Pause for Disk Management extension
    Write-Section "STEP 3: EXTEND WINDOWS PARTITION IN DISK MANAGEMENT"
    Write-Host "1. Open Disk Management (Win + X -> Disk Management) and press F5."
    Write-Host "2. Right-click $($env:SystemDrive) -> Extend Volume..."
    Write-Host "3. Subtract $requiredMB MB from the maximum available space so at least" -ForegroundColor Yellow
    Write-Host "   $requiredMB MB of contiguous unallocated space remains at the end of Disk $($disk.Number)." -ForegroundColor Yellow
    Write-Host ""
    if (-not (Confirm-YesNo "Have you finished extending $($env:SystemDrive) and left at least $requiredMB MB free?")) {
        throw "User aborted before creating the new recovery partition."
    }

    # Verify contiguous unallocated space
    $diskRefresh = Get-Disk -Number $disk.Number -ErrorAction Stop
    $freeMB = [math]::Floor($diskRefresh.LargestFreeExtent / 1MB)
    Write-Host "Detected largest contiguous unallocated space on Disk $($disk.Number): $freeMB MB"
    if ($freeMB -lt $requiredMB) {
        throw "Insufficient contiguous unallocated space ($freeMB MB available, $requiredMB MB required)."
    }

    if (-not (Confirm-YesNo "Create a new $requiredMB MB recovery partition on Disk $($disk.Number) and rebuild WinRE?")) {
        throw "User aborted before creating the new recovery partition."
    }

    # Create and format recovery partition
    Write-Section "STEP 4: CREATE & CONFIGURE NEW RECOVERY PARTITION"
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
        throw "Post-creation verification failed: R: is not a valid NTFS Recovery partition with sufficient space."
    }
    $script:NewPartCreated = $true
    $recPartNum = $recPart.PartitionNumber
    Write-Host "Verified new recovery partition: Disk $($disk.Number), Partition $recPartNum ($([math]::Round($recPart.Size / 1MB)) MB, NTFS)." -ForegroundColor Green

    # Clear stale ReAgent.xml and copy Winre.wim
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
    $winTarget = Join-Path $env:SystemDrive "Windows"
    & reagentc.exe /setreimage /path $destDir /target $winTarget | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "reagentc /setreimage failed with exit code $LASTEXITCODE."
    }

    # Remove R: BEFORE enabling WinRE
    Invoke-DiskPartScript @(
        "select disk $($disk.Number)",
        "select partition $recPartNum",
        "remove letter=R",
        "exit"
    )
    $checkVol = Get-Volume -DriveLetter 'R' -ErrorAction SilentlyContinue
    $checkPart = Get-Partition -DiskNumber $disk.Number -PartitionNumber $recPartNum -ErrorAction Stop
    if ($checkVol -or $checkPart.DriveLetter) {
        throw "Verification failed: Drive letter R: is still assigned."
    }

    # Lock GPT recovery type and attributes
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
    & reagentc.exe /enable | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "reagentc /enable failed with exit code $LASTEXITCODE."
    }
    $script:WinreDisabledByUs = $false

    # Step 9 - Final verification (No False Success)
    Write-Section "STEP 5: FINAL VERIFICATION"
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

    Write-Host "Final partition layout on Disk $($disk.Number):" -ForegroundColor Cyan
    foreach ($c in (Get-ClassifiedPartitions -DiskNumber $disk.Number -SysDriveLetter $sysDrive -ReInfo $finalRe)) {
        Write-Host ("  Partition {0,-2} - {1} ({2} MB)" -f $c.PartitionNumber, $c.Role, $c.SizeMB)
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
