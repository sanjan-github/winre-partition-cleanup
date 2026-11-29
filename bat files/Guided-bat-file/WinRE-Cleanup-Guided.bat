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
$script:OriginalWinreDisk = $null
$script:OriginalWinrePart = $null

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
        return [PSCustomObject]@{ Offset = 0; SizeMB = 0; IsAfterOS = $false }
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

function Get-ClassifiedPartitions([int]$DiskNumber, [string]$SysDriveLetter, [int]$OsPartNum, [PSCustomObject]$ReInfo, [Nullable[int]]$OrigWinreDisk = $null, [Nullable[int]]$OrigWinrePart = $null) {
    $parts = Get-Partition -DiskNumber $DiskNumber | Sort-Object PartitionNumber
    $result = @()
    foreach ($p in $parts) {
        $vol = $p | Get-Volume -ErrorAction SilentlyContinue
        $sizeMB = [math]::Round($p.Size / 1MB)
        $letter = if ($p.DriveLetter) { "$($p.DriveLetter):" } else { "" }
        $label  = if ($vol -and $vol.FileSystemLabel) { $vol.FileSystemLabel } else { "" }
        $gpt    = if ($p.GptType) { $p.GptType.ToLowerInvariant() } else { "" }
        $nonGuidPaths = @(Get-NonGuidAccessPaths -Partition $p)

        $isActiveWinRE = ($ReInfo.DiskNumber -eq $DiskNumber -and $ReInfo.PartNumber -eq $p.PartitionNumber)
        $wasOrigWinRE  = ($OrigWinreDisk -eq $DiskNumber -and $OrigWinrePart -eq $p.PartitionNumber)
        $isOsPart = ($p.PartitionNumber -eq $OsPartNum) -or ($p.DriveLetter -and ($p.DriveLetter.ToString().ToUpperInvariant() -eq $SysDriveLetter.ToUpperInvariant()))

        $role = "Unknown / Unclassified (Blocked)"
        $protected = $true
        $eligible = $false
        $requiresManualInspection = $false

        if ($gpt -eq $GPT_EFI -or $p.Type -eq 'System' -or $p.IsSystem) {
            $role = "EFI System (Blocked)"
        } elseif ($gpt -eq $GPT_MSR -or $p.Type -eq 'Reserved') {
            $role = "Microsoft Reserved (Blocked)"
        } elseif ($isOsPart -or $p.IsBoot) {
            $role = "Windows OS ($letter) (Blocked)"
        } elseif ($gpt -eq $GPT_RECOVERY) {
            if ($letter -or $nonGuidPaths.Count -gt 0 -or -not $p.IsHidden -or -not $p.NoDefaultDriveLetter -or $p.IsReadOnly -or $p.IsOffline) {
                $role = "Recovery with mounted/exposed/anomalous state (Blocked)"
            } elseif ($isActiveWinRE) {
                $role = "Recovery [ACTIVE WinRE]"
                $protected = $false
                $eligible = $true
            } elseif ($wasOrigWinRE) {
                $role = "Recovery [Previously ACTIVE WinRE - parked]"
                $protected = $false
                $eligible = $true
            } else {
                $role = "Other GPT Recovery [Requires manual inspection]"
                $protected = $false
                $eligible = $true
                $requiresManualInspection = $true
            }
        } elseif ($gpt -eq $GPT_BASIC) {
            if ($letter) {
                $role = "Basic Data ($letter) (Blocked)"
            } else {
                $role = "Unmounted Basic Data (Blocked)"
            }
        }

        $result += [PSCustomObject]@{
            PartitionNumber          = $p.PartitionNumber
            DiskNumber               = $p.DiskNumber
            Role                     = $role
            Size                     = [int64]$p.Size
            SizeMB                   = $sizeMB
            Letter                   = $letter
            Label                    = $label
            GptType                  = $gpt
            AccessPaths              = @($p.AccessPaths)
            NonGuidAccessPaths       = $nonGuidPaths
            IsHidden                 = [bool]$p.IsHidden
            NoDefaultDriveLetter     = [bool]$p.NoDefaultDriveLetter
            IsSystem                 = [bool]$p.IsSystem
            IsBoot                   = [bool]$p.IsBoot
            IsReadOnly               = [bool]$p.IsReadOnly
            IsOffline                = [bool]$p.IsOffline
            IsActiveWinRE            = $isActiveWinRE
            WasOriginalWinRE         = $wasOrigWinRE
            IsProtected              = $protected
            IsEligible               = $eligible
            RequiresManualInspection = $requiresManualInspection
        }
    }
    return $result
}

function Assert-SafeToDelete(
    [int]$DiskNumber,
    [string]$ExpectedDiskUniqueId,
    [int]$PartNumber,
    [string]$SysDriveLetter,
    [int]$OsPartNum,
    [int64]$ExpectedSize,
    [string]$WinrePath,
    [string]$ExpectedWinreHash
) {
    $liveDisk = Get-Disk -Number $DiskNumber -ErrorAction Stop
    if ($liveDisk.UniqueId -ne $ExpectedDiskUniqueId) {
        throw "Pre-deletion check BLOCKED: Physical disk UniqueId changed unexpectedly."
    }

    $liveOsPart = Get-Partition -DriveLetter $SysDriveLetter -ErrorAction Stop
    if ($liveOsPart.DiskNumber -ne $DiskNumber -or $liveOsPart.PartitionNumber -ne $OsPartNum) {
        throw "Pre-deletion check BLOCKED: OS partition identity changed unexpectedly."
    }

    $liveRe = Get-ReagentInfo
    if ($liveRe.IsEnabled) {
        throw "Pre-deletion check BLOCKED: WinRE is currently Enabled. Disable WinRE first."
    }
    if ($liveRe.DiskNumber -eq $DiskNumber -and $liveRe.PartNumber -eq $PartNumber) {
        throw "Pre-deletion check BLOCKED: reagentc /info still points to Disk $DiskNumber Partition $PartNumber."
    }

    $backupCheck = Test-ValidWinreImage -Path $WinrePath
    if ($backupCheck.Sha256 -ne $ExpectedWinreHash) {
        throw "Pre-deletion check BLOCKED: Winre.wim backup hash changed unexpectedly."
    }

    $p = Get-Partition -DiskNumber $DiskNumber -PartitionNumber $PartNumber -ErrorAction SilentlyContinue
    if (-not $p) {
        throw "Pre-deletion check failed: Partition $PartNumber no longer exists on Disk $DiskNumber."
    }
    $gpt = if ($p.GptType) { $p.GptType.ToLowerInvariant() } else { "" }
    $vol = $p | Get-Volume -ErrorAction SilentlyContinue
    $nonGuidPaths = @(Get-NonGuidAccessPaths -Partition $p)

    if ($p.DiskNumber -ne $DiskNumber) {
        throw "Pre-deletion check BLOCKED: Partition disk ownership mismatch."
    }
    if ($gpt -ne $GPT_RECOVERY) {
        throw "Pre-deletion check BLOCKED: Partition $PartNumber GPT type ($gpt) is not a GPT Recovery Partition."
    }
    if (-not $p.IsHidden -or -not $p.NoDefaultDriveLetter) {
        throw "Pre-deletion check BLOCKED: Partition $PartNumber is missing required recovery attributes (IsHidden=$($p.IsHidden), NoDefaultDriveLetter=$($p.NoDefaultDriveLetter))."
    }
    if ($p.IsReadOnly -or $p.IsOffline) {
        throw "Pre-deletion check BLOCKED: Partition $PartNumber is ReadOnly ($($p.IsReadOnly)) or Offline ($($p.IsOffline))."
    }
    if ($p.IsSystem -or $p.IsBoot -or $p.Type -in @('System', 'Reserved')) {
        throw "Pre-deletion check BLOCKED: Partition $PartNumber has System/Boot/Reserved status."
    }
    if ($p.PartitionNumber -eq $OsPartNum -or $p.DriveLetter -or $nonGuidPaths.Count -gt 0 -or ($vol -and $vol.DriveLetter)) {
        throw "Pre-deletion check BLOCKED: Partition $PartNumber has active access paths/mount points or matches the OS partition."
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
        if ($LASTEXITCODE -ne 0) {
            Write-Host "WARNING: reagentc /enable failed with exit code $LASTEXITCODE." -ForegroundColor Red
            return
        }
        try {
            $verifyRe = Get-ReagentInfo
            $winreFile = Join-Path $env:SystemRoot "System32\Recovery\Winre.wim"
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
        Write-Host "WinRE is currently DISABLED and partition changes were already made." -ForegroundColor Red
        Write-Host "Do NOT blindly run 'reagentc /enable' against a deleted/missing partition." -ForegroundColor Yellow
        Write-Host "Inspect Disk Management and run 'reagentc /info' to review your current state." -ForegroundColor Yellow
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
    $diskUniqueId = $disk.UniqueId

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
    Write-Host "WinRE Status   : $(if ($reInfo.IsEnabled) { 'Enabled' } else { 'Disabled' })"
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
    } else {
        Write-Host "WinRE is already disabled." -ForegroundColor Yellow
    }

    $winrePath = Join-Path $env:SystemRoot "System32\Recovery\Winre.wim"
    $winreBackup = Test-ValidWinreImage -Path $winrePath
    $requiredMB = [math]::Ceiling($winreBackup.Bytes / 1MB) + 500
    Write-Host "Verified readable Winre.wim via DISM + MSWIM ($([math]::Round($winreBackup.Bytes / 1MB, 1)) MB)." -ForegroundColor Green
    Write-Host "SHA-256: $($winreBackup.Sha256)" -ForegroundColor Gray
    Write-Host "Required new recovery partition size: $requiredMB MB (Winre.wim + 500 MB headroom)." -ForegroundColor Green

    # Step 6, 7, 8 - Conservative partition inspection and deletion
    Write-Section "STEP 2: INSPECT & CLEAN UP RECOVERY PARTITIONS"
    while ($true) {
        $reInfo = Get-ReagentInfo
        $classified = Get-ClassifiedPartitions -DiskNumber $disk.Number -SysDriveLetter $sysDrive -OsPartNum $osPart.PartitionNumber -ReInfo $reInfo -OrigWinreDisk $script:OriginalWinreDisk -OrigWinrePart $script:OriginalWinrePart
        $eligible = @($classified | Where-Object { $_.IsEligible })

        if ($eligible.Count -eq 0) {
            Write-Host "No eligible GPT recovery partitions remain on Disk $($disk.Number)." -ForegroundColor Green
            break
        }

        Write-Host ""
        Write-Host "GPT Recovery partitions on Disk $($disk.Number):" -ForegroundColor Cyan
        foreach ($e in $eligible) {
            $lbl = if ($e.Label) { " | Label: $($e.Label)" } else { "" }
            Write-Host ("  Partition {0,-2} - {1} MB | {2}{3}" -f $e.PartitionNumber, $e.SizeMB, $e.Role, $lbl)
        }
        Write-Host ""
        Write-Host "Note: EFI, MSR, OS, Basic Data, and unknown partitions are blocked." -ForegroundColor Gray
        Write-Host "Tip: Delete from highest partition number to lowest. Type 'done' to continue." -ForegroundColor Gray
        $selection = (Read-Host "Select recovery partition number to inspect (or 'done')").Trim()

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
        if ($target.IsProtected -or -not $target.IsEligible) {
            Write-Host "BLOCKED: Partition $selNum ($($target.Role)) is blocked and cannot be deleted." -ForegroundColor Red
            continue
        }

        Write-Host ""
        Write-Host "Inspecting Disk $($disk.Number), Partition $($target.PartitionNumber):" -ForegroundColor Yellow
        Write-Host "  Role                 : $($target.Role)"
        Write-Host "  Size                 : $($target.SizeMB) MB ($($target.Size) bytes)"
        Write-Host "  GPT Type             : $($target.GptType)"
        Write-Host "  Hidden / NoDriveLet  : $($target.IsHidden) / $($target.NoDefaultDriveLetter)"
        Write-Host "  ReadOnly / Offline   : $($target.IsReadOnly) / $($target.IsOffline)"
        Write-Host "  Label                : $(if ($target.Label) { $target.Label } else { '(none)' })"
        Write-Host "  AccessPaths          : $($target.AccessPaths -join ', ')"

        if ($target.RequiresManualInspection) {
            Write-Host ""
            Write-Host "CAUTION: This partition was NOT the active WinRE partition." -ForegroundColor Magenta
            Write-Host "It may contain an OEM factory reset image, vendor diagnostics, or other recovery data." -ForegroundColor Magenta
            if (-not (Confirm-YesNo "Have you manually inspected its purpose/contents and confirmed you want to remove it?")) {
                Write-Host "Skipped Partition $($target.PartitionNumber)." -ForegroundColor Gray
                continue
            }
        }

        if (-not (Confirm-YesNo "Permanently DELETE Disk $($disk.Number), Partition $($target.PartitionNumber)?")) {
            Write-Host "Skipped Partition $($target.PartitionNumber)." -ForegroundColor Gray
            continue
        }

        Assert-SafeToDelete `
            -DiskNumber $disk.Number `
            -ExpectedDiskUniqueId $diskUniqueId `
            -PartNumber $selNum `
            -SysDriveLetter $sysDrive `
            -OsPartNum $osPart.PartitionNumber `
            -ExpectedSize $target.Size `
            -WinrePath $winreBackup.Path `
            -ExpectedWinreHash $winreBackup.Sha256

        Invoke-DiskPartScript @(
            "select disk $($disk.Number)",
            "select partition $selNum",
            "delete partition override",
            "exit"
        )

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
    if (-not (Confirm-YesNo "Have you finished extending $($env:SystemDrive) and left at least $requiredMB MB free at the end of Disk $($disk.Number)?")) {
        throw "User aborted before creating the new recovery partition."
    }

    # Verify trailing unallocated extent location & size
    $tailExtent = Get-TrailingUnallocatedExtent -DiskNumber $disk.Number -OsPartNum $osPart.PartitionNumber
    Write-Host "Trailing unallocated extent on Disk $($disk.Number): $($tailExtent.SizeMB) MB (after Partition $($tailExtent.LastPartNum), IsAfterOS=$($tailExtent.IsAfterOS))."
    if (-not $tailExtent.IsAfterOS) {
        throw "Layout validation failed: Unallocated space is not immediately after your Windows OS partition (last partition is $($tailExtent.LastPartNum))."
    }
    if ($tailExtent.SizeMB -lt $requiredMB) {
        throw "Layout validation failed: Trailing unallocated space is $($tailExtent.SizeMB) MB, but $requiredMB MB is required."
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

    $copiedBackup = Test-ValidWinreImage -Path $destWinre
    if ($copiedBackup.Sha256 -ne $winreBackup.Sha256) {
        throw "Integrity check failed: Copied Winre.wim SHA-256 ($($copiedBackup.Sha256)) does not match original ($($winreBackup.Sha256))."
    }
    Write-Host "Verified copied Winre.wim integrity (DISM + SHA-256 match)." -ForegroundColor Green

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
    if ($checkVol -or $checkPart.DriveLetter -or (Get-NonGuidAccessPaths -Partition $checkPart).Count -gt 0) {
        throw "Verification failed: Drive letter R: or non-GUID access path is still assigned."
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
    if ($lockedPart.GptType.ToLowerInvariant() -ne $GPT_RECOVERY -or -not $lockedPart.IsHidden -or -not $lockedPart.NoDefaultDriveLetter -or $lockedPart.DriveLetter) {
        throw "Verification failed: Recovery partition GPT type or hidden/NoDefaultDriveLetter attributes not properly applied."
    }

    # Enable WinRE
    & reagentc.exe /enable | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "reagentc /enable failed with exit code $LASTEXITCODE."
    }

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
    if ($finalPart.GptType.ToLowerInvariant() -ne $GPT_RECOVERY -or -not $finalPart.IsHidden -or -not $finalPart.NoDefaultDriveLetter) {
        throw "Final verification failed: Recovery partition GPT attributes are invalid."
    }

    $script:WinreDisabledByUs = $false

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
