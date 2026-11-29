@echo off
setlocal EnableExtensions
title WinRE Cleanup - Guided Mode
color 0B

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

:: 3. Check GPT
for /f %%A in ('powershell -NoProfile -Command "(Get-Disk -Number %DISK%).PartitionStyle"') do set "STYLE=%%A"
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
powershell -NoProfile -Command "Get-Partition -DiskNumber %DISK% | Sort-Object PartitionNumber | ForEach-Object { $v = $_ | Get-Volume -ErrorAction SilentlyContinue; [PSCustomObject]@{ Part=$_.PartitionNumber; Type=$_.Type; SizeMB=[math]::Round($_.Size/1MB); Letter=$_.DriveLetter; Label=if($v){$v.FileSystemLabel}else{''}; GptType=$_.GptType } } | Format-Table -AutoSize"

echo.
echo First, we will disable WinRE so Windows parks Winre.wim safely on C:.
echo This also frees the old WinRE partition if you plan to delete it.
choice /C YN /M "Disable WinRE now"
if errorlevel 2 goto CANCEL

:: Step 1: Disable WinRE
echo.
echo [1/8] Disabling WinRE...
reagentc /disable >nul 2>&1
set "WINRE=C:\Windows\System32\Recovery\Winre.wim"
if not exist "%WINRE%" (
    echo ERROR: Winre.wim was not found at %WINRE%.
    echo Check reagentc /info and your Windows installation.
    pause
    exit /b 1
)

for /f %%A in ('powershell -NoProfile -Command "[math]::Ceiling((Get-Item '%WINRE%').Length / 1MB) + 500"') do set "SIZE=%%A"
echo Winre.wim is parked on C:.
echo Required new recovery partition size: %SIZE% MB (Winre.wim + 500 MB headroom)

:: Interactive partition cleanup
echo.
echo ==================================================
echo INTERACTIVE PARTITION CLEANUP
echo ==================================================
echo You can now delete unused OEM or old Recovery partitions.
echo Tip: Delete from highest partition number to lowest.
echo Protected partitions (EFI, MSR, C:) cannot be deleted here.
echo.

:DELETE_LOOP
powershell -NoProfile -Command "Get-Partition -DiskNumber %DISK% | Sort-Object PartitionNumber | ForEach-Object { $v = $_ | Get-Volume -ErrorAction SilentlyContinue; [PSCustomObject]@{ Part=$_.PartitionNumber; Type=$_.Type; SizeMB=[math]::Round($_.Size/1MB); Letter=$_.DriveLetter; Label=if($v){$v.FileSystemLabel}else{''} } } | Format-Table -AutoSize"
set "DEL_PART="
set /p "DEL_PART=Enter partition number to DELETE (or press Enter / type 'done' to continue): "
if not defined DEL_PART goto AFTER_DELETE
if /i "%DEL_PART%"=="done" goto AFTER_DELETE

:: Validate partition number exists and is safe to delete
powershell -NoProfile -Command "$p = Get-Partition -DiskNumber %DISK% -PartitionNumber '%DEL_PART%' -ErrorAction SilentlyContinue; if (-not $p) { Write-Host 'ERROR: Partition not found.' -ForegroundColor Red; exit 1 }; if ($p.Type -in @('System','Reserved') -or $p.DriveLetter -eq 'C') { Write-Host 'BLOCKED: Cannot delete EFI, MSR, or OS (C:) partition!' -ForegroundColor Red; exit 2 }; Write-Host ('Selected Partition ' + $p.PartitionNumber + ' (' + $p.Type + ', ' + [math]::Round($p.Size/1MB) + ' MB)') -ForegroundColor Yellow; exit 0"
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
if errorlevel 1 (
    echo ERROR: DiskPart failed to delete Partition %DEL_PART%.
    del "%TEMP%\winre_delete.txt" 2>nul
    goto DELETE_LOOP
)
del "%TEMP%\winre_delete.txt" 2>nul

:: Verify deletion
powershell -NoProfile -Command "if (Get-Partition -DiskNumber %DISK% -PartitionNumber '%DEL_PART%' -ErrorAction SilentlyContinue) { exit 1 } else { exit 0 }"
if errorlevel 1 (
    echo ERROR: Partition %DEL_PART% still exists.
) else (
    echo Partition %DEL_PART% deleted successfully.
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
if errorlevel 2 goto CANCEL

:: Verify contiguous unallocated space
for /f %%A in ('powershell -NoProfile -Command "[math]::Floor((Get-Disk -Number %DISK%).LargestFreeExtent / 1MB)"') do set "FREE_MB=%%A"
echo Detected contiguous free space: %FREE_MB% MB
powershell -NoProfile -Command "if ([int]%FREE_MB% -lt [int]%SIZE%) { exit 1 } else { exit 0 }"
if errorlevel 1 (
    echo ERROR: Only %FREE_MB% MB of contiguous free space detected, but %SIZE% MB is required.
    echo Adjust your partitions in Disk Management and run again, or re-enable WinRE with 'reagentc /enable'.
    pause
    exit /b 1
)

echo.
echo Ready to rebuild the new %SIZE% MB recovery partition.
choice /C YN /M "Proceed with creating and configuring WinRE"
if errorlevel 2 goto CANCEL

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
if errorlevel 1 (
    echo ERROR: DiskPart reported a failure.
    echo WinRE is currently disabled. Run 'reagentc /enable' if you abort.
    del "%TEMP%\winre_create.txt" 2>nul
    pause
    exit /b 1
)
del "%TEMP%\winre_create.txt" 2>nul

:: Validate R: is mounted and NTFS
powershell -NoProfile -Command "$v = Get-Volume -DriveLetter R -ErrorAction SilentlyContinue; if (-not $v -or $v.FileSystem -ne 'NTFS') { exit 1 }"
if errorlevel 1 (
    echo ERROR: Partition was not properly mounted as NTFS on R:.
    pause
    exit /b 1
)

for /f %%A in ('powershell -NoProfile -Command "(Get-Partition -DriveLetter R).PartitionNumber"') do set "RECOVERY_PART=%%A"
if not defined RECOVERY_PART (
    echo ERROR: Could not identify the new recovery partition number.
    pause
    exit /b 1
)
echo Created recovery partition: Disk %DISK%, Partition %RECOVERY_PART%

:: Step 3: Copy Winre.wim and clear stale ReAgent.xml
echo.
echo [3/8] Clearing stale ReAgent.xml and copying Winre.wim...
if exist "C:\Windows\System32\Recovery\ReAgent.xml" (
    del /F /Q "C:\Windows\System32\Recovery\ReAgent.xml"
    if errorlevel 1 (
        echo ERROR: Could not delete stale ReAgent.xml.
        pause
        exit /b 1
    )
)

mkdir "R:\Recovery\WindowsRE" 2>nul
xcopy "%WINRE%" "R:\Recovery\WindowsRE\" /H /Y
if errorlevel 1 (
    echo ERROR: Could not copy Winre.wim.
    pause
    exit /b 1
)

if not exist "R:\Recovery\WindowsRE\Winre.wim" (
    echo ERROR: Winre.wim is missing from R:\Recovery\WindowsRE\.
    pause
    exit /b 1
)

:: Step 4: Register the recovery image
echo.
echo [4/8] Registering recovery image...
reagentc /setreimage /path R:\Recovery\WindowsRE /target C:\Windows
if errorlevel 1 (
    echo ERROR: Could not register the recovery image.
    pause
    exit /b 1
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
if errorlevel 1 (
    echo ERROR: Failed to remove drive letter R:.
    del "%TEMP%\winre_unmount.txt" 2>nul
    pause
    exit /b 1
)
del "%TEMP%\winre_unmount.txt" 2>nul

powershell -NoProfile -Command "if (Get-Volume -DriveLetter R -ErrorAction SilentlyContinue) { exit 1 } else { exit 0 }"
if errorlevel 1 (
    echo ERROR: Drive letter R: is still assigned. Cannot safely enable WinRE.
    pause
    exit /b 1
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
if errorlevel 1 (
    echo ERROR: Failed to set GPT recovery type/attributes.
    del "%TEMP%\winre_lock.txt" 2>nul
    pause
    exit /b 1
)
del "%TEMP%\winre_lock.txt" 2>nul

powershell -NoProfile -Command "$p = Get-Partition -DiskNumber %DISK% -PartitionNumber %RECOVERY_PART%; if ($p.GptType -ne '{de94bba4-06d1-4d40-a16a-bfd50179d6ac}') { exit 1 }"
if errorlevel 1 (
    echo ERROR: Verification failed: Partition %RECOVERY_PART% does not have the GPT Recovery type.
    pause
    exit /b 1
)

:: Step 7: Enable WinRE
echo.
echo [7/8] Enabling WinRE...
reagentc /enable
if errorlevel 1 (
    echo ERROR: Could not enable WinRE.
    pause
    exit /b 1
)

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

:CANCEL
echo.
echo Operation cancelled.
pause
exit /b 0
