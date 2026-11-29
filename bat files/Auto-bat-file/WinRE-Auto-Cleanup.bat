@echo off
setlocal EnableExtensions
title WinRE Cleanup - Automatic Mode
color 0A

echo ==================================================
echo          WINDOWS RECOVERY PARTITION CLEANUP
echo                   AUTOMATIC MODE
echo ==================================================
echo.
echo This script will:
echo  1. Inspect your Windows disk, GPT layout, and active WinRE.
echo  2. Disable WinRE so Winre.wim is parked safely on C:.
echo  3. Verify unallocated space (Winre.wim + 500 MB headroom).
echo  4. Create and format a new GPT recovery partition.
echo  5. Clear stale ReAgent.xml, copy and register Winre.wim.
echo  6. Remove temporary letter R: and lock GPT attributes.
echo  7. Enable WinRE and verify the final configuration.
echo.
echo Note: Automatic mode does NOT delete OEM partitions.
echo You must have unallocated space ready before running this.
echo (Use WinRE-Cleanup-Guided.bat for interactive cleanup.)
echo.
pause

:: 1. Administrator check
net session >nul 2>&1
if errorlevel 1 (
    echo ERROR: Run this script as Administrator.
    pause
    exit /b 1
)

:: 2. Identify Windows disk
for /f %%A in ('powershell -NoProfile -Command "(Get-Partition -DriveLetter C).DiskNumber"') do set "DISK=%%A"
if not defined DISK (
    echo ERROR: Windows disk could not be identified.
    pause
    exit /b 1
)

:: 3. Verify GPT
for /f %%A in ('powershell -NoProfile -Command "(Get-Disk -Number %DISK%).PartitionStyle"') do set "STYLE=%%A"
if /i not "%STYLE%"=="GPT" (
    echo ERROR: GPT disk required. Found: %STYLE%
    pause
    exit /b 1
)

:: 4. Check R: drive is free
powershell -NoProfile -Command "if (Get-Volume -DriveLetter R -ErrorAction SilentlyContinue) { exit 1 } else { exit 0 }"
if errorlevel 1 (
    echo ERROR: Drive letter R: is already in use. Free R: and try again.
    pause
    exit /b 1
)

echo.
echo Windows disk: %DISK% (%STYLE%)
echo.
echo Current WinRE configuration:
reagentc /info

echo.
echo BitLocker status:
manage-bde -status C:

echo.
echo Current partitions on Disk %DISK%:
powershell -NoProfile -Command "Get-Partition -DiskNumber %DISK% | Sort-Object PartitionNumber | ForEach-Object { $v = $_ | Get-Volume -ErrorAction SilentlyContinue; [PSCustomObject]@{ Part=$_.PartitionNumber; Type=$_.Type; SizeMB=[math]::Round($_.Size/1MB); Letter=$_.DriveLetter; Label=if($v){$v.FileSystemLabel}else{''}; GptType=$_.GptType } } | Format-Table -AutoSize"

echo.
echo ==================================================
echo                  REQUIRED CHECKS
echo ==================================================
echo.
echo Confirm ALL of the following:
echo.
echo [1] Important files are backed up.
echo [2] Windows Recovery USB is available.
echo [3] BitLocker recovery key is saved (or BitLocker is suspended).
echo [4] Unused OEM partitions were manually removed.
echo [5] EFI, MSR, and C: were not deleted.
echo [6] Contiguous unallocated space is available at the end of Disk %DISK%.
echo.
choice /C YN /M "Have all checks been completed"
if errorlevel 2 goto CANCEL

echo.
echo This will disable WinRE and modify the partition layout on Disk %DISK%.
choice /C YN /M "Start automatic WinRE reconstruction"
if errorlevel 2 goto CANCEL

:: Step 1: Disable WinRE so Winre.wim is parked on C:
echo.
echo [1/8] Disabling WinRE...
reagentc /disable >nul 2>&1
:: Verify Winre.wim exists on C: (reagentc /disable may return non-zero if already disabled)
set "WINRE=C:\Windows\System32\Recovery\Winre.wim"
if not exist "%WINRE%" (
    echo ERROR: Winre.wim not found at %WINRE% after disabling WinRE.
    echo Check reagentc /info and your Windows installation.
    pause
    exit /b 1
)

:: Calculate required partition size: Winre.wim + 500 MB headroom
for /f %%A in ('powershell -NoProfile -Command "[math]::Ceiling((Get-Item '%WINRE%').Length / 1MB) + 500"') do set "SIZE=%%A"
echo Required recovery partition size: %SIZE% MB (Winre.wim + 500 MB headroom)

:: Verify contiguous unallocated space is sufficient
for /f %%A in ('powershell -NoProfile -Command "[math]::Floor((Get-Disk -Number %DISK%).LargestFreeExtent / 1MB)"') do set "FREE_MB=%%A"
echo Available contiguous free space: %FREE_MB% MB
powershell -NoProfile -Command "if ([int]%FREE_MB% -lt [int]%SIZE%) { exit 1 } else { exit 0 }"
if errorlevel 1 (
    echo ERROR: Not enough contiguous unallocated space (%FREE_MB% MB available, %SIZE% MB required).
    echo Re-enable WinRE with 'reagentc /enable' or free up space and try again.
    pause
    exit /b 1
)

:: Step 2: Prepare the recovery partition
echo.
echo [2/8] Creating and formatting recovery partition (%SIZE% MB)...
(
echo select disk %DISK%
echo create partition primary size=%SIZE% id=de94bba4-06d1-4d40-a16a-bfd50179d6ac
echo format quick fs=ntfs label="Windows RE tools"
echo assign letter=R
echo exit
) > "%TEMP%\winre_auto_create.txt"

diskpart /s "%TEMP%\winre_auto_create.txt"
if errorlevel 1 (
    echo ERROR: DiskPart reported a failure while creating the partition.
    echo Check Disk Management before proceeding.
    del "%TEMP%\winre_auto_create.txt" 2>nul
    pause
    exit /b 1
)
del "%TEMP%\winre_auto_create.txt" 2>nul

:: Validate R: is mounted and formatted as NTFS
powershell -NoProfile -Command "$v = Get-Volume -DriveLetter R -ErrorAction SilentlyContinue; if (-not $v -or $v.FileSystem -ne 'NTFS') { exit 1 }"
if errorlevel 1 (
    echo ERROR: Partition was not properly mounted as NTFS on R:.
    pause
    exit /b 1
)

:: Identify newly created partition number
for /f %%A in ('powershell -NoProfile -Command "(Get-Partition -DriveLetter R).PartitionNumber"') do set "RECOVERY_PART=%%A"
if not defined RECOVERY_PART (
    echo ERROR: Could not determine the new recovery partition number.
    pause
    exit /b 1
)
echo Created recovery partition: Disk %DISK%, Partition %RECOVERY_PART%

:: Step 3: Copy Winre.wim and clear stale ReAgent.xml
echo.
echo [3/8] Copying Winre.wim and clearing stale ReAgent.xml...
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
    echo ERROR: Winre.wim copy failed.
    pause
    exit /b 1
)

if not exist "R:\Recovery\WindowsRE\Winre.wim" (
    echo ERROR: Winre.wim not found on R:\Recovery\WindowsRE\.
    pause
    exit /b 1
)

:: Step 4: Register the recovery image
echo.
echo [4/8] Registering recovery image...
reagentc /setreimage /path R:\Recovery\WindowsRE /target C:\Windows
if errorlevel 1 (
    echo ERROR: WinRE registration failed.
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
) > "%TEMP%\winre_auto_unmount.txt"

diskpart /s "%TEMP%\winre_auto_unmount.txt"
if errorlevel 1 (
    echo ERROR: Failed to remove drive letter R:.
    del "%TEMP%\winre_auto_unmount.txt" 2>nul
    pause
    exit /b 1
)
del "%TEMP%\winre_auto_unmount.txt" 2>nul

:: Verify R: is no longer mounted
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
) > "%TEMP%\winre_auto_lock.txt"

diskpart /s "%TEMP%\winre_auto_lock.txt"
if errorlevel 1 (
    echo ERROR: Failed to set GPT recovery type/attributes.
    del "%TEMP%\winre_auto_lock.txt" 2>nul
    pause
    exit /b 1
)
del "%TEMP%\winre_auto_lock.txt" 2>nul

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
    echo ERROR: WinRE could not be enabled.
    pause
    exit /b 1
)

:: Step 8: Verify final configuration
echo.
echo [8/8] Verifying final configuration...
echo ==================================================
echo                  FINAL VERIFICATION
echo ==================================================
reagentc /info

reagentc /info | findstr /i "Enabled" >nul
if errorlevel 1 (
    echo WARNING: WinRE does not report as Enabled. Check the output above.
    pause
    exit /b 1
)

echo.
echo Automatic WinRE reconstruction completed successfully!
echo Restart Windows and verify recovery options.
pause
exit /b 0

:CANCEL
echo.
echo Operation cancelled. No changes were made.
pause
exit /b 0
