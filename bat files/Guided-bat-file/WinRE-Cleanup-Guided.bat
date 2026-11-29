@echo off
setlocal EnableExtensions
title WinRE Cleanup - Guided Mode
color 0B

set "WINRE_WAS_ENABLED=0"
set "WINRE_DISABLED=0"
set "DELETED_ANY_PART=0"
set "NEW_PART_CREATED=0"

echo ==================================================
echo          WINDOWS RECOVERY PARTITION CLEANUP
echo                    GUIDED MODE
echo ==================================================
echo.
echo WARNING:
echo This tool modifies disk partitions.
echo Back up important data before continuing.
echo Create a Windows Recovery USB and save your
echo BitLocker recovery key.
echo.
pause

:: 1. Administrator check
net session >nul 2>&1
if errorlevel 1 (
    echo ERROR: Run this script as Administrator.
    pause
    exit /b 1
)

:: 2. Find Windows disk
for /f %%A in ('powershell -NoProfile -Command "(Get-Partition -DriveLetter C).DiskNumber"') do set "DISK=%%A"
if not defined DISK (
    echo ERROR: Could not identify the Windows disk.
    pause
    exit /b 1
)
set "TARGET_DISK=%DISK%"

:: 3. Check GPT
for /f %%A in ('powershell -NoProfile -Command "(Get-Disk -Number ([int]$env:TARGET_DISK)).PartitionStyle"') do set "STYLE=%%A"
if /i not "%STYLE%"=="GPT" (
    echo ERROR: This script supports GPT disks only. Found: %STYLE%
    pause
    exit /b 1
)

:: 4. Check R: drive letter is free
powershell -NoProfile -Command "if (Get-Volume -DriveLetter R -ErrorAction SilentlyContinue) { exit 1 } else { exit 0 }"
if errorlevel 1 (
    echo ERROR: Drive letter R: is already in use. Free R: and try again.
    pause
    exit /b 1
)

echo.
echo Windows disk: %DISK% (%STYLE%)
echo.
echo Current Windows Recovery configuration:
reagentc /info

echo.
echo BitLocker status:
manage-bde -status C:

echo.
echo ==================================================
echo CURRENT PARTITION LAYOUT (DISK %DISK%)
echo ==================================================
powershell -NoProfile -Command "Get-Partition -DiskNumber ([int]$env:TARGET_DISK) | Sort-Object PartitionNumber | ForEach-Object { $v = $_ | Get-Volume -ErrorAction SilentlyContinue; [PSCustomObject]@{ Part=$_.PartitionNumber; Type=$_.Type; SizeMB=[math]::Round($_.Size/1MB); Letter=$_.DriveLetter; Label=if($v){$v.FileSystemLabel}else{''}; GptType=$_.GptType } } | Format-Table -AutoSize"

echo.
echo First, we will disable WinRE (if enabled) so Windows parks Winre.wim safely on C:.
echo This also frees the old WinRE partition if you plan to delete it.
choice /C YN /M "Continue"
if errorlevel 2 goto CANCEL

:: Step 1: Disable WinRE (if enabled) and verify disabled state
echo.
echo [1/8] Checking and disabling WinRE...
reagentc /info | findstr /i "Enabled" >nul
if not errorlevel 1 (
    set "WINRE_WAS_ENABLED=1"
    reagentc /disable
    if errorlevel 1 (
        echo ERROR: reagentc /disable failed.
        pause
        exit /b 1
    )
    reagentc /info | findstr /i "Disabled" >nul
    if errorlevel 1 (
        echo ERROR: WinRE still does not report as Disabled after reagentc /disable.
        pause
        exit /b 1
    )
    set "WINRE_DISABLED=1"
    echo WinRE disabled and verified.
) else (
    echo WinRE is already disabled.
)

set "WINRE=C:\Windows\System32\Recovery\Winre.wim"
if not exist "%WINRE%" (
    echo ERROR: Winre.wim was not found at %WINRE%.
    goto FAIL_RESTORE
)

for /f %%A in ('powershell -NoProfile -Command "(Get-Item 'C:\Windows\System32\Recovery\Winre.wim').Length"') do set "WINRE_BYTES=%%A"
for /f %%A in ('powershell -NoProfile -Command "[math]::Ceiling([int64]$env:WINRE_BYTES / 1MB) + 500"') do set "SIZE=%%A"
echo Winre.wim is parked on C:.
echo Required new recovery partition size: %SIZE% MB (Winre.wim + 500 MB headroom)

:: Interactive partition cleanup
echo.
echo ==================================================
echo INTERACTIVE PARTITION CLEANUP
echo ==================================================
echo You can now delete unused OEM or old Recovery partitions.
echo Tip: Delete from highest partition number to lowest.
echo Protected partitions (EFI, MSR, System, Boot, and OS C:) are blocked.
echo.

:DELETE_LOOP
powershell -NoProfile -Command "Get-Partition -DiskNumber ([int]$env:TARGET_DISK) | Sort-Object PartitionNumber | ForEach-Object { $v = $_ | Get-Volume -ErrorAction SilentlyContinue; [PSCustomObject]@{ Part=$_.PartitionNumber; Type=$_.Type; SizeMB=[math]::Round($_.Size/1MB); Letter=$_.DriveLetter; Label=if($v){$v.FileSystemLabel}else{''}; GptType=$_.GptType } } | Format-Table -AutoSize"
set "DEL_PART="
set /p "DEL_PART=Enter partition number to DELETE (or press Enter / type 'done' to continue): "
if not defined DEL_PART goto AFTER_DELETE
if /i "%DEL_PART%"=="done" goto AFTER_DELETE

:: Strict numeric validation (positive integer only, read via env var to prevent CMD/PS injection)
powershell -NoProfile -Command "if ($env:DEL_PART -match '^[1-9][0-9]*$') { exit 0 } else { exit 1 }"
if errorlevel 1 (
    echo ERROR: Invalid input. Enter a positive partition number ^(e.g. 4^) or 'done'.
    echo.
    goto DELETE_LOOP
)
set "TARGET_PART=%DEL_PART%"

:: Validate partition exists and protect EFI, MSR, System, Boot, and Windows OS partitions
powershell -NoProfile -Command "$sysDrive = $env:SystemDrive.TrimEnd(':'); $p = Get-Partition -DiskNumber ([int]$env:TARGET_DISK) -PartitionNumber ([int]$env:TARGET_PART) -ErrorAction SilentlyContinue; if (-not $p) { Write-Host 'ERROR: Partition not found.' -ForegroundColor Red; exit 1 }; $protectedGpt = @('{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}','{e3c9e316-0b5c-4db8-817d-f92df00215ae}'); if ($p.GptType -in $protectedGpt -or $p.Type -in @('System','Reserved') -or $p.IsSystem -or $p.IsBoot -or $p.DriveLetter -eq 'C' -or ($sysDrive -and $p.DriveLetter -eq $sysDrive)) { Write-Host 'BLOCKED: Cannot delete EFI, MSR, System, Boot, or Windows OS partition!' -ForegroundColor Red; exit 2 }; if ($p.DriveLetter -or $p.GptType -eq '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}') { Write-Host ('WARNING: Partition ' + $p.PartitionNumber + ' is a Basic/mounted partition (Letter: ' + $p.DriveLetter + ') and may contain user data!') -ForegroundColor Magenta }; Write-Host ('Selected Partition ' + $p.PartitionNumber + ' (' + $p.Type + ', ' + [math]::Round($p.Size/1MB) + ' MB, GptType=' + $p.GptType + ')') -ForegroundColor Yellow; exit 0"
if errorlevel 1 goto DELETE_LOOP

choice /C YN /M "Are you SURE you want to permanently delete Partition %DEL_PART%"
if errorlevel 2 goto DELETE_LOOP

(
echo select disk %DISK%
echo select partition %DEL_PART%
echo delete partition override
echo exit
) > "%TEMP%\winre_delete.txt"

diskpart /s "%TEMP%\winre_delete.txt"
set "DP_ERR=%ERRORLEVEL%"
del "%TEMP%\winre_delete.txt" 2>nul
if not "%DP_ERR%"=="0" (
    echo ERROR: DiskPart failed to delete Partition %DEL_PART%.
    goto DELETE_LOOP
)

:: Verify resulting disk state: partition no longer exists
powershell -NoProfile -Command "if (Get-Partition -DiskNumber ([int]$env:TARGET_DISK) -PartitionNumber ([int]$env:TARGET_PART) -ErrorAction SilentlyContinue) { exit 1 } else { exit 0 }"
if errorlevel 1 (
    echo ERROR: Verification failed: Partition %DEL_PART% still exists.
) else (
    set "DELETED_ANY_PART=1"
    echo Partition %DEL_PART% deleted and verified.
)
echo.
goto DELETE_LOOP

:AFTER_DELETE
echo.
echo ==================================================
echo EXTEND C: IN DISK MANAGEMENT
echo ==================================================
echo Now open Disk Management (Win + X -> Disk Management) and press F5.
echo If you want to expand C:, right-click C: -> Extend Volume...
echo IMPORTANT: Subtract %SIZE% MB from the maximum available space
echo so at least %SIZE% MB of contiguous unallocated space remains
echo at the right end of Disk %DISK% for the new recovery partition.
echo.
choice /C YN /M "Is at least %SIZE% MB of contiguous unallocated space ready"
if errorlevel 2 goto FAIL_RESTORE

:: Verify contiguous unallocated space
for /f %%A in ('powershell -NoProfile -Command "[math]::Floor((Get-Disk -Number ([int]$env:TARGET_DISK)).LargestFreeExtent / 1MB)"') do set "FREE_MB=%%A"
echo Detected contiguous free space: %FREE_MB% MB
powershell -NoProfile -Command "if ([int]$env:FREE_MB% -lt [int]$env:SIZE) { exit 1 } else { exit 0 }"
if errorlevel 1 (
    echo ERROR: Only %FREE_MB% MB of contiguous free space detected, but %SIZE% MB is required.
    goto FAIL_RESTORE
)

echo.
echo Ready to rebuild the new %SIZE% MB recovery partition.
choice /C YN /M "Proceed with creating and configuring WinRE"
if errorlevel 2 goto FAIL_RESTORE

:: Step 2: Prepare the recovery partition
echo.
echo [2/8] Creating and formatting recovery partition (%SIZE% MB)...
(
echo select disk %DISK%
echo create partition primary size=%SIZE% id=de94bba4-06d1-4d40-a16a-bfd50179d6ac
echo format quick fs=ntfs label="Windows RE tools"
echo assign letter=R
echo exit
) > "%TEMP%\winre_create.txt"

diskpart /s "%TEMP%\winre_create.txt"
set "DP_ERR=%ERRORLEVEL%"
del "%TEMP%\winre_create.txt" 2>nul
if not "%DP_ERR%"=="0" (
    echo ERROR: DiskPart reported a failure.
    goto FAIL_RESTORE
)

:: Verify resulting disk state: R: exists on target disk, is NTFS, has Recovery GPT type, and has enough space
powershell -NoProfile -Command "$p = Get-Partition -DriveLetter R -ErrorAction SilentlyContinue; $v = Get-Volume -DriveLetter R -ErrorAction SilentlyContinue; if (-not $p -or -not $v -or $p.DiskNumber -ne [int]$env:TARGET_DISK -or $v.FileSystem -ne 'NTFS' -or $p.GptType -ne '{de94bba4-06d1-4d40-a16a-bfd50179d6ac}' -or $v.SizeRemaining -lt [int64]$env:WINRE_BYTES) { exit 1 }"
if errorlevel 1 (
    echo ERROR: Post-creation disk state verification failed for R:.
    goto FAIL_RESTORE
)
set "NEW_PART_CREATED=1"

for /f %%A in ('powershell -NoProfile -Command "(Get-Partition -DriveLetter R).PartitionNumber"') do set "RECOVERY_PART=%%A"
if not defined RECOVERY_PART (
    echo ERROR: Could not identify the new recovery partition number.
    goto FAIL_RESTORE
)
echo Created and verified recovery partition: Disk %DISK%, Partition %RECOVERY_PART%

:: Step 3: Copy Winre.wim and clear stale ReAgent.xml
echo.
echo [3/8] Clearing stale ReAgent.xml and copying Winre.wim...
if exist "C:\Windows\System32\Recovery\ReAgent.xml" (
    del /F /Q "C:\Windows\System32\Recovery\ReAgent.xml"
    if errorlevel 1 (
        echo ERROR: Could not delete stale ReAgent.xml.
        goto FAIL_RESTORE
    )
)

mkdir "R:\Recovery\WindowsRE" 2>nul
xcopy "%WINRE%" "R:\Recovery\WindowsRE\" /H /Y
if errorlevel 1 (
    echo ERROR: Could not copy Winre.wim.
    goto FAIL_RESTORE
)

if not exist "R:\Recovery\WindowsRE\Winre.wim" (
    echo ERROR: Winre.wim is missing from R:\Recovery\WindowsRE\.
    goto FAIL_RESTORE
)

:: Step 4: Register the recovery image
echo.
echo [4/8] Registering recovery image...
reagentc /setreimage /path R:\Recovery\WindowsRE /target C:\Windows
if errorlevel 1 (
    echo ERROR: Could not register the recovery image.
    goto FAIL_RESTORE
)

:: Step 5: Remove drive letter R: BEFORE enabling WinRE
echo.
echo [5/8] Removing temporary drive letter R:...
(
echo select disk %DISK%
echo select partition %RECOVERY_PART%
echo remove letter=R
echo exit
) > "%TEMP%\winre_unmount.txt"

diskpart /s "%TEMP%\winre_unmount.txt"
set "DP_ERR=%ERRORLEVEL%"
del "%TEMP%\winre_unmount.txt" 2>nul
if not "%DP_ERR%"=="0" (
    echo ERROR: DiskPart failed to remove drive letter R:.
    goto FAIL_RESTORE
)

powershell -NoProfile -Command "$v = Get-Volume -DriveLetter R -ErrorAction SilentlyContinue; $p = Get-Partition -DiskNumber ([int]$env:TARGET_DISK) -PartitionNumber ([int]$env:RECOVERY_PART) -ErrorAction SilentlyContinue; if ($v -or -not $p -or $p.DriveLetter) { exit 1 }"
if errorlevel 1 (
    echo ERROR: Verification failed: Drive letter R: is still assigned.
    goto FAIL_RESTORE
)

:: Step 6: Apply and verify recovery partition type and GPT attributes
echo.
echo [6/8] Locking GPT recovery type and attributes...
(
echo select disk %DISK%
echo select partition %RECOVERY_PART%
echo set id=de94bba4-06d1-4d40-a16a-bfd50179d6ac
echo gpt attributes=0x8000000000000001
echo exit
) > "%TEMP%\winre_lock.txt"

diskpart /s "%TEMP%\winre_lock.txt"
set "DP_ERR=%ERRORLEVEL%"
del "%TEMP%\winre_lock.txt" 2>nul
if not "%DP_ERR%"=="0" (
    echo ERROR: DiskPart failed to set GPT recovery type/attributes.
    goto FAIL_RESTORE
)

powershell -NoProfile -Command "$p = Get-Partition -DiskNumber ([int]$env:TARGET_DISK) -PartitionNumber ([int]$env:RECOVERY_PART) -ErrorAction SilentlyContinue; if (-not $p -or $p.GptType -ne '{de94bba4-06d1-4d40-a16a-bfd50179d6ac}' -or -not $p.NoDefaultDriveLetter -or $p.DriveLetter) { exit 1 }"
if errorlevel 1 (
    echo ERROR: Verification failed: Partition %RECOVERY_PART% GPT attributes or type not properly set.
    goto FAIL_RESTORE
)

:: Step 7: Enable WinRE
echo.
echo [7/8] Enabling WinRE...
reagentc /enable
if errorlevel 1 (
    echo ERROR: Could not enable WinRE.
    goto FAIL_RESTORE
)
set "WINRE_DISABLED=0"

:: Step 8: Verify final configuration
echo.
echo [8/8] Verifying final configuration...
echo ==================================================
echo                  FINAL STATUS
echo ==================================================
reagentc /info

reagentc /info | findstr /i "Enabled" >nul
if errorlevel 1 (
    echo WARNING: WinRE does not report as Enabled. Check the output above.
    pause
    exit /b 1
)

echo.
echo Guided cleanup process completed successfully!
echo Restart Windows and verify recovery options.
pause
exit /b 0

:FAIL_RESTORE
echo.
echo ==================================================
echo                 FAILURE RECOVERY
echo ==================================================
if "%WINRE_DISABLED%"=="1" (
    if "%NEW_PART_CREATED%"=="0" (
        if "%DELETED_ANY_PART%"=="0" (
            echo Attempting to restore previous WinRE state with 'reagentc /enable'...
            reagentc /enable
            if errorlevel 1 (
                echo WARNING: Automatic re-enable failed. Check 'reagentc /info' manually.
            ) else (
                echo WinRE was restored to its previous Enabled state.
            )
        ) else (
            echo WinRE is currently disabled because partitions were modified.
            echo After preparing at least %SIZE% MB of unallocated space, run this script again
            echo or complete the recovery partition setup manually per the README.
        )
    ) else (
        echo A new partition was already created on Disk %DISK% ^(Partition %RECOVERY_PART%^).
        echo Check Disk Management and 'reagentc /info' before re-enabling WinRE.
    )
)
pause
exit /b 1

:CANCEL
echo.
echo Operation cancelled. No changes were made.
pause
exit /b 0
