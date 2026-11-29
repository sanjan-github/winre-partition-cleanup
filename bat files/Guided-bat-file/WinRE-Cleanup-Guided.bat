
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

:: Administrator check
net session >nul 2>&1
if errorlevel 1 (
    echo ERROR: Run this script as Administrator.
    pause
    exit /b 1
)

:: Find Windows disk
for /f %%A in ('powershell -NoProfile -Command "(Get-Partition -DriveLetter C).DiskNumber"') do set "DISK=%%A"

if not defined DISK (
    echo ERROR: Could not identify the Windows disk.
    pause
    exit /b 1
)

:: Check GPT
for /f %%A in ('powershell -NoProfile -Command "(Get-Disk -Number %DISK%).PartitionStyle"') do set "STYLE=%%A"

if /i not "%STYLE%"=="GPT" (
    echo ERROR: This script supports GPT disks only.
    pause
    exit /b 1
)

:: Find WinRE image
set "WINRE=C:\Windows\System32\Recovery\Winre.wim"

if not exist "%WINRE%" (
    echo ERROR: Winre.wim was not found.
    echo Check reagentc /info and your Windows installation.
    pause
    exit /b 1
)

:: Calculate partition size: WIM size + 350 MB
for /f %%A in ('powershell -NoProfile -Command "[math]::Ceiling((Get-Item '%WINRE%').Length / 1MB) + 350"') do set "SIZE=%%A"

echo.
echo Windows disk: %DISK%
echo Partition style: %STYLE%
echo Required recovery partition size: %SIZE% MB
echo.
echo Current Windows Recovery configuration:
reagentc /info

echo.
echo BitLocker status:
manage-bde -status C:

echo.
echo ==================================================
echo CURRENT PARTITION LAYOUT
echo ==================================================
(
echo select disk %DISK%
echo list partition
echo list volume
echo exit
) > "%TEMP%\winre_inspect.txt"

diskpart /s "%TEMP%\winre_inspect.txt"
del "%TEMP%\winre_inspect.txt"

echo.
echo IMPORTANT:
echo Before continuing, manually inspect your disk.
echo Remove only confirmed-unused OEM partitions.
echo Never remove EFI, MSR, or Windows partitions.
echo Extend C: if required, leaving at least %SIZE% MB
echo of contiguous unallocated space after C:.
echo.
choice /C YN /M "Have you completed the partition cleanup and prepared the free space"
if errorlevel 2 goto CANCEL

:: Check R drive letter
powershell -NoProfile -Command "if (Get-Volume -DriveLetter R -ErrorAction SilentlyContinue) { exit 1 } else { exit 0 }"
if errorlevel 1 (
    echo ERROR: Drive letter R: is already in use.
    pause
    exit /b 1
)

echo.
echo The script will now disable WinRE and create a
echo new recovery partition in available unallocated space.
choice /C YN /M "Continue"
if errorlevel 2 goto CANCEL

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
) > "%TEMP%\winre_create.txt"

diskpart /s "%TEMP%\winre_create.txt"
if errorlevel 1 (
    echo ERROR: DiskPart reported a failure.
    echo WinRE may currently be disabled. Run reagentc /enable
    echo if the recovery partition was not successfully created.
    del "%TEMP%\winre_create.txt"
    pause
    exit /b 1
)
del "%TEMP%\winre_create.txt"

:: Copy recovery image
mkdir "R:\Recovery\WindowsRE" 2>nul
xcopy "%WINRE%" "R:\Recovery\WindowsRE\" /H /Y
if errorlevel 1 (
    echo ERROR: Could not copy Winre.wim.
    pause
    exit /b 1
)

if not exist "R:\Recovery\WindowsRE\Winre.wim" (
    echo ERROR: Winre.wim is missing from the new partition.
    pause
    exit /b 1
)

:: Register and enable WinRE
reagentc /setreimage /path R:\Recovery\WindowsRE
if errorlevel 1 (
    echo ERROR: Could not register the recovery image.
    pause
    exit /b 1
)

reagentc /enable
if errorlevel 1 (
    echo ERROR: Could not enable WinRE.
    pause
    exit /b 1
)

:: Find newly created partition and hide it
for /f %%A in ('powershell -NoProfile -Command "(Get-Partition -DriveLetter R).PartitionNumber"') do set "RECOVERY_PART=%%A"

if not defined RECOVERY_PART (
    echo ERROR: Could not identify the new recovery partition.
    echo WinRE may be enabled, but R: still needs to be hidden.
    pause
    exit /b 1
)

(
echo select disk %DISK%
echo select partition %RECOVERY_PART%
echo remove letter=R
echo gpt attributes=0x8000000000000001
echo exit
) > "%TEMP%\winre_hide.txt"

diskpart /s "%TEMP%\winre_hide.txt"
del "%TEMP%\winre_hide.txt"

echo.
echo ==================================================
echo                  FINAL STATUS
echo ==================================================
reagentc /info

echo.
echo Guided cleanup process completed.
echo Restart Windows and verify recovery options.
pause
exit /b 0

:CANCEL
echo.
echo Operation cancelled. No further changes made.
pause
exit /b 0
