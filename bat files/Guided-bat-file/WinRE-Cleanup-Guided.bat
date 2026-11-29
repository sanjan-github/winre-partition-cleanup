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

$script:WinreWasEnabled   = $false
$script:WinreDisabledByUs = $false
$script:DeletedAnyPart    = $false
$script:NewPartCreated    = $false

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
        $text = ($out | Out-String)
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

function Test-ValidWinreImage([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "WinRE backup verification failed: '$Path' not found."
    }
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.Length -lt 1024) {
        throw "WinRE backup verification failed: '$Path' is unexpectedly small ($($item.Length) bytes)."
    }
    # Verify readability and MSWIM header signature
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

    # Structural WIM validation via DISM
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

function Get-ClassifiedPartitions([int]$DiskNumber, [string]$SysDriveLetter, [int]$OsPartNum, [PSCustomObject]$ReInfo, [Nullable[int]]$OrigWinreDisk = $null, [Nullable[int]]$OrigWinrePart = $null) {
    $parts = Get-Partition -DiskNumber $DiskNumber | Sort-Object PartitionNumber
    $result = @()
    foreach ($p in $parts) {
        $vol = $p | Get-Volume -ErrorAction SilentlyContinue
        $sizeMB = [math]::Round($p.Size / 1MB)
        $letter = if ($p.DriveLetter) { "$($p.DriveLetter):" } else { "" }
        $label  = if ($vol -and $vol.FileSystemLabel) { $vol.FileSystemLabel } else { "" }
        $gpt    = if ($p.GptType) { $p.GptType.ToLowerInvariant() } else { "" }

        $isActiveWinRE = ($ReInfo.DiskNumber -eq $DiskNumber -and $ReInfo.PartNumber -eq $p.PartitionNumber)
        $wasOrigWinRE  = ($OrigWinreDisk -eq $DiskNumber -and $OrigWinrePart -eq $p.PartitionNumber)
        $isOsPart = ($p.PartitionNumber -eq $OsPartNum) -or ($p.DriveLetter -and ($p.DriveLetter.ToString().ToUpperInvariant() -eq $SysDriveLetter.ToUpperInvariant()))

        $role = "Unknown / Unclassified (Blocked)"
        $protected = $true
        $eligibleRecovery = $false

        if ($gpt -eq $GPT_EFI -or $p.Type -eq 'System' -or $p.IsSystem) {
            $role = "EFI System (Protected)"
        } elseif ($gpt -eq $GPT_MSR -or $p.Type -eq 'Reserved') {
            $role = "Microsoft Reserved (Protected)"
        } elseif ($isOsPart -or $p.IsBoot) {
            $role = "Windows OS ($letter) (Protected)"
        } elseif ($gpt -eq $GPT_RECOVERY) {
            # Fail closed: require both IsHidden and NoDefaultDriveLetter, and no drive letter
            if ($letter -or -not $p.IsHidden -or -not $p.NoDefaultDriveLetter) {
                $role = "Recovery with anomalous/exposed attributes (Protected)"
            } elseif ($isActiveWinRE) {
                $role = "Recovery [ACTIVE WinRE]"
                $protected = $false
                $eligibleRecovery = $true
            } elseif ($wasOrigWinRE) {
                $role = "Recovery [Previously ACTIVE WinRE - now parked]"
                $protected = $false
                $eligibleRecovery = $true
            } else {
                $role = "Recovery [Not configured for WinRE]"
                $protected = $false
                $eligibleRecovery = $true
            }
        } elseif ($gpt -eq $GPT_BASIC) {
            if ($letter) {
                $role = "Basic Data ($letter) (Protected)"
            } else {
                $role = "Unmounted Basic Data (Blocked - may contain user data)"
            }
        }

        $result += [PSCustomObject]@{
            PartitionNumber      = $p.PartitionNumber
            DiskNumber           = $p.DiskNumber
            Role                 = $role
            Size                 = [int64]$p.Size
            SizeMB               = $sizeMB
            Letter               = $letter
            Label                = $label
            GptType              = $gpt
            IsHidden             = [bool]$p.IsHidden
            NoDefaultDriveLetter = [bool]$p.NoDefaultDriveLetter
            IsSystem             = [bool]$p.IsSystem
            IsBoot               = [bool]$p.IsBoot
            IsActiveWinRE        = $isActiveWinRE
            WasOriginalWinRE     = $wasOrigWinRE
            IsProtected          = $protected
            IsEligibleRecovery   = $eligibleRecovery
        }
    }
    return $result
}

function Assert-SafeToDelete([int]$DiskNumber, [int]$PartNumber, [string]$SysDriveLetter, [int]$OsPartNum, [int64]$ExpectedSize) {
    $liveRe = Get-ReagentInfo
    if ($liveRe.IsEnabled) {
        throw "Pre-deletion check BLOCKED: WinRE is currently Enabled. Disable WinRE first."
    }
    if ($liveRe.DiskNumber -eq $DiskNumber -and $liveRe.PartNumber -eq $PartNumber) {
        throw "Pre-deletion check BLOCKED: reagentc /info still points to Disk $DiskNumber Partition $PartNumber."
    }

    $p = Get-Partition -DiskNumber $DiskNumber -PartitionNumber $PartNumber -ErrorAction SilentlyContinue
    if (-not $p) {
        throw "Pre-deletion check failed: Partition $PartNumber no longer exists on Disk $DiskNumber."
    }
    $gpt = if ($p.GptType) { $p.GptType.ToLowerInvariant() } else { "" }
    $vol = $p | Get-Volume -ErrorAction SilentlyContinue

    if ($p.DiskNumber -ne $DiskNumber) {
        throw "Pre-deletion check BLOCKED: Partition disk ownership mismatch."
    }
    if ($gpt -ne $GPT_RECOVERY) {
        throw "Pre-deletion check BLOCKED: Partition $PartNumber GPT type ($gpt) is not a GPT Recovery Partition."
    }
    if (-not $p.IsHidden -or -not $p.NoDefaultDriveLetter) {
        throw "Pre-deletion check BLOCKED: Partition $PartNumber is missing required recovery attributes (IsHidden=$($p.IsHidden), NoDefaultDriveLetter=$($p.NoDefaultDriveLetter))."
    }
    if ($p.IsSystem -or $p.IsBoot -or $p.Type -in @('System', 'Reserved')) {
        throw "Pre-deletion check BLOCKED: Partition $PartNumber has System/Boot/Reserved status."
    }
    if ($p.PartitionNumber -eq $OsPartNum -or $p.DriveLetter -or ($vol -and $vol.DriveLetter)) {
        throw "Pre-deletion check BLOCKED: Partition $PartNumber is mounted or matches the OS partition."
    }
    if ($p.Size -ne $ExpectedSize) {
        throw "Pre-deletion check BLOCKED: Partition $PartNumber size changed unexpectedly ($($p.Size) vs $ExpectedSize)."
    }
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
        throw "This script supports GPT disks only. Detected style: $($disk.PartitionStyle)."
    }

    if (Get-Volume -DriveLetter 'R' -ErrorAction SilentlyContinue) {
        throw "Temporary drive letter R: is already in use. Free R: and run again."
    }

    Write-Host ""
    Write-Host "BitLocker status ($($env:SystemDrive)):" -ForegroundColor Gray
    & manage-bde.exe -status $env:SystemDrive | Out-Host

    # Step 4 & 5 - Discover partitions & preserve original active WinRE identity
    $reInfo = Get-ReagentInfo
    $script:OriginalWinreDisk = $reInfo.DiskNumber
    $script:OriginalWinrePart = $reInfo.PartNumber
    $classified = Get-ClassifiedPartitions -DiskNumber $disk.Number -SysDriveLetter $sysDrive -OsPartNum $osPart.PartitionNumber -ReInfo $reInfo -OrigWinreDisk $script:OriginalWinreDisk -OrigWinrePart $script:OriginalWinrePart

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
    $winreBackup = Test-ValidWinreImage -Path $winrePath
    $requiredMB = [math]::Ceiling($winreBackup.Bytes / 1MB) + 500
    Write-Host "Verified readable Winre.wim (MSWIM, $([math]::Round($winreBackup.Bytes / 1MB, 1)) MB)." -ForegroundColor Green
    Write-Host "SHA-256: $($winreBackup.Sha256)" -ForegroundColor Gray
    Write-Host "Required new recovery partition size: $requiredMB MB (Winre.wim + 500 MB headroom)." -ForegroundColor Green

    # Step 6, 7, 8 - Present eligible GPT Recovery partitions, validate selection, and delete with confirmation
    Write-Section "STEP 2: CLEAN UP UNUSED RECOVERY PARTITIONS"
    while ($true) {
        $reInfo = Get-ReagentInfo
        $classified = Get-ClassifiedPartitions -DiskNumber $disk.Number -SysDriveLetter $sysDrive -OsPartNum $osPart.PartitionNumber -ReInfo $reInfo -OrigWinreDisk $script:OriginalWinreDisk -OrigWinrePart $script:OriginalWinrePart
        $eligible = @($classified | Where-Object { $_.IsEligibleRecovery })

        if ($eligible.Count -eq 0) {
            Write-Host "No eligible GPT recovery partitions remain on Disk $($disk.Number)." -ForegroundColor Green
            break
        }

        Write-Host ""
        Write-Host "Eligible GPT recovery partitions on Disk $($disk.Number):" -ForegroundColor Cyan
        foreach ($e in $eligible) {
            $lbl = if ($e.Label) { " | Label: $($e.Label)" } else { "" }
            Write-Host ("  Partition {0,-2} - {1} MB | {2}{3}" -f $e.PartitionNumber, $e.SizeMB, $e.Role, $lbl)
        }
        Write-Host ""
        Write-Host "Note: Non-recovery and unmounted Basic Data partitions are blocked for safety." -ForegroundColor Gray
        Write-Host "Tip: Delete from highest partition number to lowest. Type 'done' to continue." -ForegroundColor Gray
        $selection = (Read-Host "Select recovery partition number to inspect and delete (or 'done')").Trim()

        if ($selection -eq '' -or $selection -match '^(?i)done$') {
            break
        }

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
        if ($target.IsProtected -or -not $target.IsEligibleRecovery) {
            Write-Host "BLOCKED: Partition $selNum ($($target.Role)) is not an eligible GPT recovery partition." -ForegroundColor Red
            continue
        }

        Write-Host ""
        Write-Host "Inspecting Disk $($disk.Number), Partition $($target.PartitionNumber):" -ForegroundColor Yellow
        Write-Host "  Role                 : $($target.Role)"
        Write-Host "  Size                 : $($target.SizeMB) MB ($($target.Size) bytes)"
        Write-Host "  GPT Type             : $($target.GptType)"
        Write-Host "  Hidden / NoDriveLet  : $($target.IsHidden) / $($target.NoDefaultDriveLetter)"
        Write-Host "  System / Boot        : $($target.IsSystem) / $($target.IsBoot)"
        Write-Host "  Label                : $(if ($target.Label) { $target.Label } else { '(none)' })"

        if (-not (Confirm-YesNo "Permanently DELETE Disk $($disk.Number), Partition $($target.PartitionNumber)?")) {
            Write-Host "Skipped Partition $($target.PartitionNumber)." -ForegroundColor Gray
            continue
        }

        # Revalidate everything immediately before deletion
        Assert-SafeToDelete -DiskNumber $disk.Number -PartNumber $selNum -SysDriveLetter $sysDrive -OsPartNum $osPart.PartitionNumber -ExpectedSize $target.Size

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
    if (-not $recPart -or -not $recVol -or $recPart.DiskNumber -ne $disk.Number -or $recVol.FileSystem -ne 'NTFS' -or $recPart.GptType.ToLowerInvariant() -ne $GPT_RECOVERY -or $recVol.SizeRemaining -lt $winreBackup.Bytes -or ([math]::Round($recPart.Size / 1MB) -lt ($requiredMB - 5))) {
        throw "Post-creation verification failed: R: is not a valid NTFS Recovery partition with sufficient size."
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
    $destWinre = Join-Path $destDir "Winre.wim"
    New-Item -Path $destDir -ItemType Directory -Force | Out-Null
    & xcopy.exe $winreBackup.Path "$destDir\" /H /Y | Out-Host
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $destWinre)) {
        throw "Failed to copy Winre.wim to $destDir."
    }

    # Verify copied Winre.wim matches original SHA-256 hash
    $copiedBackup = Test-ValidWinreImage -Path $destWinre
    if ($copiedBackup.Sha256 -ne $winreBackup.Sha256) {
        throw "Integrity check failed: Copied Winre.wim SHA-256 ($($copiedBackup.Sha256)) does not match original ($($winreBackup.Sha256))."
    }
    Write-Host "Verified copied Winre.wim integrity (SHA-256 match)." -ForegroundColor Green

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
    foreach ($c in (Get-ClassifiedPartitions -DiskNumber $disk.Number -SysDriveLetter $sysDrive -OsPartNum $osPart.PartitionNumber -ReInfo $finalRe)) {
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
