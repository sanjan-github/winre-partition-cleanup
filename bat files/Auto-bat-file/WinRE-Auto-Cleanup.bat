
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
echo  1. Check the Windows disk and GPT layout.
echo  2. Check WinRE and locate Winre.wim.
echo  3. Disable WinRE.
echo  4. Create and format a recovery partition.
echo  5. Copy and register Winre.wim.
echo  6. Enable and hide the recovery partition.
echo.
echo It will NOT automatically identify or delete OEM
echo partitions. You must prepare the unallocated space.
echo.
pause

:: Administrator check
net session >nul 2>&1
if errorlevel 1 (
    echo ERROR: Run this script as Administrator.
    pause
    exit /b 1
)

:: Identify Windows disk
for /f %%A in ('powershell -NoProfile -Command "(Get-Partition -DriveLetter C).DiskNumber"') do set "DISK=%%A"

if not defined DISK (
    echo ERROR: Windows disk could not be identified.
    pause
    exit /b 1
)

:: Verify GPT
for /f %%A in ('powershell -NoProfile -Command "(Get-Disk -Number %DISK%).PartitionStyle"') do set "STYLE=%%A"

if /i not "%STYLE%"=="GPT" (
    echo ERROR: GPT disk required.
    pause
    exit /b 1
)

:: Verify WinRE image
set "WINRE=C:\Windows\System32\Recovery\Winre.wim"

if not exist "%WINRE%" (
    echo ERROR: Winre.wim not found.
    pause
    exit /b 1
)

:: Calculate partition size
for /f %%A in ('powershell -NoProfile -Command "[math]::Ceiling((Get-Item '%WINRE%').Length / 1MB) + 350"') do set "SIZE=%%A"

:: Check R drive
powershell -NoProfile -Command "if (Get-Volume -DriveLetter R -ErrorAction SilentlyContinue) { exit 1 } else { exit 0 }"
if errorlevel 1 (
    echo ERROR: R: is already in use.
    pause
    exit /b 1
)

echo.
echo Windows disk: %DISK%
echo Disk style: %STYLE%
echo Recovery partition size: %SIZE% MB
echo.
echo Current WinRE configuration:
reagentc /info

echo.
echo BitLocker status:
manage-bde -status C:

echo.
echo Current partition layout:
(
echo select disk %DISK%
echo list partition
echo exit
) > "%TEMP%\winre_auto_inspect.txt"

diskpart /s "%TEMP%\winre_auto_inspect.txt"
del "%TEMP%\winre_auto_inspect.txt"

echo.
echo ==================================================
echo                  REQUIRED CHECKS
echo ==================================================
echo.
echo Confirm ALL of the following:
echo.
echo [1] Important files are backed up.
echo [2] Windows Recovery USB is available.
echo [3] BitLocker recovery key is saved.
echo [4] Unused OEM partitions were manually removed.
echo [5] EFI, MSR and C: were not deleted.
echo [6] At least %SIZE% MB of contiguous unallocated
echo     space is available for the new recovery partition.
echo.
choice /C YN /M "Have all checks been completed"
if errorlevel 2 goto CANCEL

echo.
echo This will modify the partition layout.
choice /C YN /M "Start automatic WinRE reconstruction"
if errorlevel 2 goto CANCEL

:: Disable WinRE
reagentc /disable
if errorlevel 1 (
    echo ERROR: Could not disable WinRE.
    pause
    exit /b 1
)

:: Create recovery partition
(
echo select disk %DISK%
echo create partition primary size=%SIZE% id=de94bba4-06d1-4d40-a16a-bfd50179d6ac
echo format quick fs=ntfs label="Windows RE tools"
echo assign letter=R
echo exit
) > "%TEMP%\winre_auto_create.txt"

diskpart /s "%TEMP%\winre_auto_create.txt"
if errorlevel 1 (
    echo ERROR: DiskPart reported a failure.
    echo Check Disk Management before proceeding.
    echo If the new partition was not created, run reagentc /enable.
    del "%TEMP%\winre_auto_create.txt"
    pause
    exit /b 1
)
del "%TEMP%\winre_auto_create.txt"

:: Copy WinRE image
mkdir "R:\Recovery\WindowsRE" 2>nul
xcopy "%WINRE%" "R:\Recovery\WindowsRE\" /H /Y
if errorlevel 1 (
    echo ERROR: Winre.wim copy failed.
    pause
    exit /b 1
)

if not exist "R:\Recovery\WindowsRE\Winre.wim" (
    echo ERROR: Winre.wim not found on recovery partition.
    pause
    exit /b 1
)

:: Register and enable WinRE
reagentc /setreimage /path R:\Recovery\WindowsRE
if errorlevel 1 (
    echo ERROR: WinRE registration failed.
    pause
    exit /b 1
)

reagentc /enable
if errorlevel 1 (
    echo ERROR: WinRE could not be enabled.
    pause
    exit /b 1
)

:: Find and hide recovery partition
for /f %%A in ('powershell -NoProfile -Command "(Get-Partition -DriveLetter R).PartitionNumber"') do set "RECOVERY_PART=%%A"

if not defined RECOVERY_PART (
    echo ERROR: Recovery partition number could not be found.
    echo WinRE may be enabled, but R: must be hidden manually.
    pause
    exit /b 1
)

(
echo select disk %DISK%
echo select partition %RECOVERY_PART%
echo remove letter=R
echo gpt attributes=0x8000000000000001
echo exit
) > "%TEMP%\winre_auto_hide.txt"

diskpart /s "%TEMP%\winre_auto_hide.txt"
del "%TEMP%\winre_auto_hide.txt"

echo.
echo ==================================================
echo                  FINAL VERIFICATION
echo ==================================================
reagentc /info

echo.
echo Automatic WinRE reconstruction completed.
echo Restart Windows and verify recovery options.
pause
exit /b 0

:CANCEL
echo.
echo Operation cancelled.
pause
exit /b 0
