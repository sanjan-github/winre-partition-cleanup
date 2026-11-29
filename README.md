# Windows Recovery Partition Cleanup (GPT / UEFI)

Reclaim wasted SSD space locked up in unused OEM recovery partitions—and rebuild a single, healthy Windows Recovery Environment (WinRE) without getting stuck on **Error b7**.

> Tested on a Dell laptop running Windows 11 (GPT / UEFI), using only built-in Windows tools. No paid partition software required.

---

## Table of Contents

- [Quick start — download the scripts](#quick-start--download-the-scripts)
- [Which script should I use?](#which-script-should-i-use)
- [Why this guide exists](#why-this-guide-exists)
- [Before you start (5-minute safety check)](#before-you-start-5-minute-safety-check)
- [How to tell which partitions are actually useless](#how-to-tell-which-partitions-are-actually-useless)
- [How the whole process works](#how-the-whole-process-works)
- [Step-by-step guide](#step-by-step-guide)
- [What might go wrong (and exactly how to fix it)](#what-might-go-wrong-and-exactly-how-to-fix-it)
- [Before and after](#before-and-after)
- [How this fix was discovered](#how-this-fix-was-discovered)
- [Disclaimer & License](#disclaimer--license)

---

## Quick start — download the scripts

Both scripts live in this repo. The easiest way to grab them is straight from PowerShell — no need to clone the whole repo or navigate GitHub.

> **Important:** Run the commands below in a **regular PowerShell window** (not Admin). The scripts themselves will ask for elevation when you launch them.

### Option A — Automatic mode (recommended for most people)

Handles everything for you once you confirm you're ready. Just review the info it shows, answer two safety prompts, and let it do the work.

```powershell
# Download WinRE-Auto-Cleanup.bat to your Desktop
Invoke-WebRequest `
  -Uri "https://raw.githubusercontent.com/sanjan-github/winre-partition-cleanup/main/bat%20files/Auto-bat-file/WinRE-Auto-Cleanup.bat" `
  -OutFile "$env:USERPROFILE\Desktop\WinRE-Auto-Cleanup.bat"
```

Then right-click `WinRE-Auto-Cleanup.bat` on your Desktop → **Run as administrator**.

---

### Option B — Guided mode (if you prefer to stay in control)

Walks you through each stage step by step, pausing at key points so you can verify before anything happens.

```powershell
# Download WinRE-Cleanup-Guided.bat to your Desktop
Invoke-WebRequest `
  -Uri "https://raw.githubusercontent.com/sanjan-github/winre-partition-cleanup/main/bat%20files/Guided-bat-file/WinRE-Cleanup-Guided.bat" `
  -OutFile "$env:USERPROFILE\Desktop\WinRE-Cleanup-Guided.bat"
```

Then right-click `WinRE-Cleanup-Guided.bat` on your Desktop → **Run as administrator**.

---

### Download both at once

If you'd like to have both on hand:

```powershell
# Download both scripts to your Desktop in one go
$base = "https://raw.githubusercontent.com/sanjan-github/winre-partition-cleanup/main/bat%20files"

Invoke-WebRequest `
  -Uri "$base/Auto-bat-file/WinRE-Auto-Cleanup.bat" `
  -OutFile "$env:USERPROFILE\Desktop\WinRE-Auto-Cleanup.bat"

Invoke-WebRequest `
  -Uri "$base/Guided-bat-file/WinRE-Cleanup-Guided.bat" `
  -OutFile "$env:USERPROFILE\Desktop\WinRE-Cleanup-Guided.bat"

Write-Host "Both scripts saved to your Desktop." -ForegroundColor Green
```

---

## Which script should I use?

| | Auto | Guided |
|:--|:--|:--|
| **Who it's for** | Most users who want a clean, hands-off fix | Users who want to verify each step or learn what's happening |
| **What it does** | Checks everything, asks two Y/N safety prompts, then runs the full WinRE rebuild automatically | Pauses at each stage so you can inspect the output before continuing |
| **Prerequisite** | You've already removed unused OEM partitions and have unallocated space ready | You can remove OEM partitions and prepare space interactively alongside the script |
| **Time** | ~2 minutes of active attention | ~5–10 minutes (reading + confirming each step) |

**Not sure?** Start with the **Guided** version. It's just as safe and you'll understand exactly what changed on your disk when you're done.

---

## Why this guide exists

If you open Disk Management on a Windows laptop, you might spot **several** separate "Healthy (Recovery Partition)" blocks sitting at the end of your drive—often hoarding gigabytes of storage that your `C:` drive can't touch.

Those extra partitions usually come from manufacturer factory reset images (Dell, HP, Lenovo, etc.), vendor diagnostic tools, and old Windows feature updates. Deleting them takes two minutes. The part that trips almost everyone up is turning Windows Recovery back on afterward, where `reagentc /enable` loves to fail with a cryptic **`Operation failed: b7`** error.

This guide walks you through reclaiming that unused space cleanly, explains *why* each step matters, and gives you exact fixes if anything acts up along the way.

---

## Before you start (5-minute safety check)

Partition editing isn't scary when you take a few quick precautions first:

- **Back up anything important.** Partition changes rarely go wrong when done carefully, but a sudden power cut or a typo can lock you out of Windows.
- **Make a Windows Recovery USB** (`Start` → search **Create a recovery drive**). Think of it as a spare house key—you probably won't need it, but you'll be glad it exists if you do.
- **Check BitLocker / Device Encryption.** If BitLocker is turned on, changing partitions can trigger a blue recovery key screen on your next reboot. Either **suspend BitLocker** first or save your 48-digit recovery key from `account.microsoft.com/devices/recoverykey` before you touch anything.
- **Plug in your charger.** Don't resize partitions on low battery.
- **Accept losing the factory reset image.** Deleting the vendor recovery partition removes the option to reset your laptop back to its original out-of-the-box factory software. If you've already done a clean Windows install (or prefer clean installs via USB), you won't miss it.
- **Confirm you're on a GPT disk.** This guide is written for modern **GPT (UEFI)** drives. In Phase 1, we'll double-check that your disk has a `*` under the **Gpt** column.

---

## How to tell which partitions are actually useless

Every laptop brand lays out partitions a little differently, and the amount of reclaimable space varies widely from machine to machine. You don't have to guess which ones matter—here is what each partition on a standard GPT drive does:

| Partition | What it does | What we'll do |
| :--- | :--- | :--- |
| **EFI System Partition** | Starts Windows when you press power (sits at the very start of the disk) | **Never touch this** |
| **Microsoft Reserved (MSR)** | Internal GPT helper space *(hidden in Disk Management)* | **Never touch this** |
| **Primary OS (`C:`)** | Your Windows installation and personal files | **Keep & expand** |
| **Active WinRE** | Powers Startup Repair & Reset This PC | **Temporarily disable, delete, and rebuild at the end** |
| **OEM Factory / Vendor Tools** | Old manufacturer reset images (often labeled `Image`) or diagnostic tools | **Safe to delete** once verified unused |

**Two easy ways to verify before deleting:**
1. When you run `reagentc /info` in Phase 1, Windows tells you the **exact partition number** it actively uses. Any other recovery partition on the drive is unused.
2. Inspecting a leftover vendor partition with `detail partition` in DiskPart usually reveals a manufacturer label like `Image`, confirming it's an old factory backup rather than your live Windows recovery environment.

---

## How the whole process works

Here is the bird's-eye view so you always know what step you're on and why:

```text
[Original Disk]  EFI | OS (C:) | Active WinRE | OEM Factory Image | Vendor Tools
                                      │
                                      ▼
   Phase 1: Check active WinRE -> Disable it (parks Winre.wim safely on C:)
                                      │
                                      ▼
   Phase 2: Delete old recovery partitions -> Expand C: (leave room for WinRE)
                                      │
                                      ▼
   Phase 3: Create & format new recovery partition -> Copy Winre.wim -> Lock GPT ID
                                      │
                                      ▼
   Phase 4: Re-enable WinRE -> Verify everything is green & auto-cleaned
                                      │
                                      ▼
[Final Disk]     EFI | Expanded OS (C:) | Single Healthy Recovery Partition
```

---

## Step-by-step guide

Open **PowerShell as Administrator** (`Win + X` → **Terminal (Admin)** or **Windows PowerShell (Admin)**) and keep **Disk Management** (`Win + X` → **Disk Management**) open side by side.

> **Quick tip on terminals:** Some commands below run in **PowerShell** (`PS C:\...>`), and some run inside **DiskPart** (`DISKPART>`). Always type `exit` to leave DiskPart before running PowerShell commands like `reagentc`.

---

### Phase 1: Check your layout & park WinRE

1. **Find out which recovery partition Windows actively uses:**

   ```powershell
   reagentc /info
   ```

   Look at `Windows RE location` (for example, `...partition4\Recovery\WindowsRE`). Also check that `Recovery image location` and `Custom image location` are blank—that confirms Windows isn't relying on any vendor recovery partition.

2. **Inspect your disk partitions:**

   ```cmd
   diskpart
   list disk
   select disk 0
   list partition
   ```

   - Check that Disk 0 has an asterisk (`*`) under **Gpt**.
   - Write down the exact partition numbers shown on your machine.
   - *(Optional double-check)* Want to confirm a recovery partition is just an OEM backup before deleting it? Run `select partition <N>` (using your partition number) followed by `detail partition` to inspect its volume label (often `Image`).
   - Type `exit` to return to PowerShell.

   *Example layout with multiple recovery partitions (your exact counts and sizes will differ):*

   ![Example Disk Management layout before cleanup](images/01-before-disk-management.png)

3. **Disable WinRE so Windows moves `Winre.wim` safely onto `C:`:**

   ```powershell
   reagentc /disable
   ```

   You should see `REAGENTC.EXE: Operation Successful.`

4. **Measure your `Winre.wim` file (don't skip this!):**

   ```powershell
   dir -Force C:\Windows\System32\Recovery
   ```

   Find `Winre.wim`, take its `Length` in bytes, and divide by `1,048,576` to get its size in **MB**. Add **500 MB** of headroom for NTFS overhead and future Windows updates, then round up to a clean number.

   **Write this number down**—that is the exact amount of space (in MB) you'll reserve for your new recovery partition.

   *(Why? `Winre.wim` varies by Windows version and language pack. If the new partition is too tight for your specific file, `reagentc /enable` will fail later with Error b7.)*

---

### Phase 2: Delete the old recovery partitions & expand `C:`

1. **Delete the recovery partitions from highest number to lowest:**

   Deleting in reverse order keeps partition numbers from shifting underneath you. **Replace the example numbers below with your own recovery partition numbers—never touch EFI, MSR, or `C:`:**

   ```cmd
   diskpart
   select disk 0
   select partition 6
   delete partition override
   select partition 5
   delete partition override
   select partition 4
   delete partition override
   list partition
   exit
   ```

   Check `list partition` before typing `exit`. Only your **System (EFI)**, **Reserved (MSR)**, and **Primary (`C:`)** partitions should remain.

2. **Expand `OS (C:)` while saving space at the end for WinRE:**
   - Switch to **Disk Management** and press **`F5`** to refresh. All the freed space should now appear as one black **Unallocated** bar right next to `OS (C:)`.
   - Right-click **OS (C:)** → **Extend Volume…** → click **Next**.
   - Take the **Maximum available space in MB** shown on your screen and subtract the reserve you calculated in Phase 1, Step 4.
   - Type that result into **Select the amount of space in MB**, then click **Next** → **Finish**.

   ![Extend Volume Wizard example](images/02-extend-volume-wizard.png)

   You'll now see your expanded `OS (C:)` drive with your reserved **Unallocated** block waiting at the far right end:

   ![Disk Management after extending C:](images/03-after-extend-unallocated.png)

---

### Phase 3: Build & register the fresh recovery partition

Instead of hoping Windows detects the empty space automatically (which is where Error `b7` usually strikes), we'll set it up cleanly by hand.

1. **Create, format, and temporarily give the new partition drive letter `R:`:**

   ```cmd
   diskpart
   select disk 0
   create partition primary
   format quick fs=ntfs label="Recovery"
   assign letter=R
   list partition
   exit
   ```

   Note the new partition number (usually **Partition 4**).

2. **Clear any stale config, copy `Winre.wim`, and point Windows to the new partition:**

   ```powershell
   Remove-Item -Force -ErrorAction SilentlyContinue C:\Windows\System32\Recovery\ReAgent.xml
   mkdir R:\Recovery\WindowsRE
   xcopy /h C:\Windows\System32\Recovery\Winre.wim R:\Recovery\WindowsRE\
   reagentc /setreimage /path R:\Recovery\WindowsRE /target C:\Windows
   ```

   - The `/h` flag is required because `Winre.wim` is a hidden system file.
   - Make sure `xcopy` says `1 File(s) copied` and `reagentc` prints `Directory set to: \\?\GLOBALROOT\device\harddisk0\partition4\Recovery\WindowsRE` (matching your new partition number).

3. **Hide drive letter `R:` and lock it as a protected GPT Recovery Partition:**

   Always remove `R:` *before* running `reagentc /enable` so Windows binds to the physical partition instead of a temporary drive letter. *(Replace `4` with your new partition number if yours is different.)*

   ```cmd
   diskpart
   select disk 0
   select partition 4
   remove letter=R
   set id=de94bba4-06d1-4d40-a16a-bfd50179d6ac
   gpt attributes=0x8000000000000001
   exit
   ```

---

### Phase 4: Turn WinRE back on & verify

1. **Re-enable Windows Recovery and double-check the output:**

   ```powershell
   reagentc /enable
   reagentc /info
   ```

   You're looking for three green lights:
   - `Windows RE status: Enabled`
   - `Windows RE location` points to your new recovery partition (`...\Recovery\WindowsRE`)
   - `Boot Configuration Data (BCD) identifier` shows a real GUID (not all zeroes)

   ```text
   Windows RE status:         Enabled
   Windows RE location:       \\?\GLOBALROOT\device\harddisk0\partition4\Recovery\WindowsRE
   Boot Configuration Data (BCD) identifier: 9150a874-d6ad-11f0-a008-3ce9f7d13a53
   ```

2. **Check if the temporary staging file cleaned itself up:**

   ```powershell
   dir -Force C:\Windows\System32\Recovery
   ```

   Normally, `reagentc /enable` automatically deletes the temporary `Winre.wim` from `C:`. If it's still sitting there, remove it with:

   ```powershell
   Remove-Item -Force C:\Windows\System32\Recovery\Winre.wim
   ```

3. **Press `F5` in Disk Management.** You should see a neat three-part layout: **EFI System Partition** → **OS (`C:`)** → **Healthy (Recovery Partition)**. You're done!

---

## What might go wrong (and exactly how to fix it)

Even careful setups hit snags. If something unexpected pops up, find it below and follow the fix—no need to panic.

### 1. `reagentc /enable` fails with `Operation failed: b7`

![reagentc failing with Error b7](images/04-reagentc-error-b7.png)

**What happened:** Error `b7` (`ERROR_ALREADY_EXISTS`) is Windows' catch-all error when WinRE either doesn't fit in the recovery partition, can't see a formatted partition, or is tripping over an old config file.

**Do this:**
- **Check partition space vs. `Winre.wim`:** Run `dir -Force C:\Windows\System32\Recovery` and compare the size of `Winre.wim` against your new recovery partition. If there isn't at least ~500 MB of free headroom above the file size, delete the new recovery partition, shrink `C:` by the extra MB needed (`select partition 3` → `shrink desired=<MB>`), and repeat Phase 3.
- **Make sure the space is formatted:** Unallocated black space isn't a partition yet. Run Phase 3, Step 1 to create and format it as NTFS.
- **Delete the stale `ReAgent.xml`:** Run `Remove-Item -Force C:\Windows\System32\Recovery\ReAgent.xml` and repeat Phase 3, Step 2 so `/setreimage` points to your recovery partition (and **not** `C:`).

---

### 2. "Extend Volume" is grayed out in Disk Management

**What happened:** Windows Disk Management can only extend `C:` into unallocated space that sits **directly to its right**. If you deleted an OEM partition at the end of the drive but left your old WinRE partition sitting in the middle, `C:` is blocked.

**Do this:**
- Make sure you ran `reagentc /disable` first, then delete the middle WinRE partition as well (Phase 2, Step 1).
- Press `F5` in Disk Management—**Extend Volume** will light up immediately. You'll rebuild that WinRE partition cleanly at the far right end in Phase 3.

---

### 3. DiskPart prints a huge list of commands when you run `reagentc`

**What happened:** You typed `reagentc` while still inside the `DISKPART>` prompt instead of PowerShell. Nothing was damaged—DiskPart just didn't recognize the command.

**Do this:**
- Type `exit` and press Enter to return to `PS C:\...>`, then run your `reagentc` command again.

---

### 4. BitLocker asks for a 48-digit Recovery Key after rebooting

**What happened:** BitLocker monitors your drive's partition layout for tampering. Resizing or deleting partitions can trip that alarm on the next startup.

**Do this:**
- Enter your 48-digit BitLocker recovery key (available anytime by logging into `account.microsoft.com/devices/recoverykey` on your phone).
- Once Windows boots back in, it updates its baseline and won't ask again.
- *(Prevention)* Before starting Phase 2, you can pause BitLocker temporarily in Admin PowerShell with `manage-bde -protectors -disable C:`, then re-enable it afterward with `manage-bde -protectors -enable C:`.

---

### 5. `Winre.wim` is missing after running `reagentc /disable`

**What happened:** On some stripped-down or older clean Windows installs, `Winre.wim` was never present or got cleared out by a prior update.

**Do this:**
- Download the matching Windows 10/11 ISO from Microsoft, double-click to mount it, and open `sources\install.wim` (or `install.esd`) using **7-Zip**.
- Inside the archive, navigate to `1\Windows\System32\Recovery\`, extract `Winre.wim`, and drop it into `C:\Windows\System32\Recovery\`.
- Continue normally from Phase 3.

---

### 6. `reagentc /info` resets to `Disabled` after a restart

**What happened:** This almost always happens if drive letter `R:` was still assigned when `reagentc /enable` ran, or if the partition wasn't given the official GPT Recovery ID and hidden attribute.

**Do this:**
- Repeat Phase 3, Step 3 carefully (`remove letter=R`, `set id=de94bba4-06d1-4d40-a16a-bfd50179d6ac`, `gpt attributes=0x8000000000000001`), then run `reagentc /enable` and `reagentc /info` again.

---

### 7. You accidentally deleted the EFI System Partition

**What happened:** Your files on `C:` are still safe, **but do not restart your PC yet**—without the EFI partition, Windows won't know how to boot.

**Do this immediately (before rebooting):**
1. Recreate the EFI partition in the empty space at the start of Disk 0 via `diskpart`:
   ```cmd
   select disk 0
   create partition efi size=260
   format quick fs=fat32 label="System"
   assign letter=S
   exit
   ```
2. Rebuild the Windows boot files in Admin PowerShell:
   ```powershell
   bcdboot C:\Windows /s S: /f UEFI
   ```
3. Remove the temporary `S:` letter in `diskpart` (`select volume S` → `remove letter=S` → `exit`).

*(If you already rebooted and got a "No bootable device" screen, boot from the Windows Recovery USB you created earlier, open **Troubleshoot → Advanced options → Command Prompt**, and run the exact same steps above.)*

---

## Before and after

### Example before cleanup
![Example Disk 0 layout before cleanup](images/01-before-disk-management.png)

### What changes

| Component | Before | After |
| :--- | :--- | :--- |
| **EFI System Partition** | Present at start of disk | Unchanged |
| **OS (`C:`) capacity** | Blocked by leftover recovery partitions | Expanded with all unused OEM space reclaimed |
| **Recovery partitions** | Multiple (active WinRE + unused vendor partitions) | Single clean active WinRE partition at the end of the disk |
| **WinRE status** | Enabled on old middle partition | Enabled and linked to the new tail recovery partition |

*How much space you gain depends entirely on your laptop vendor and how many old recovery partitions were sitting on your drive.*

---

## How this fix was discovered

This guide wasn't written from theory—it came straight out of hitting every wall along the way on a real machine:

1. **Attempt 1:** Disabled WinRE, wiped the old vendor partitions, and left unallocated space at the end of the drive. `reagentc /enable` threw **Error b7** because the space wasn't formatted yet. Even after formatting it, it *still* threw **Error b7**—because the new partition didn't have enough room to hold `Winre.wim` plus NTFS overhead.
2. **Attempt 2:** Shrunk `C:` slightly and rebuilt the recovery partition with proper headroom. Still got **Error b7**, because running `/setreimage` against `C:\Windows\System32\Recovery` had registered `C:` instead of the new recovery partition.
3. **The clean fix:** Temporarily mounted the new recovery partition as `R:`, cleared the stale `ReAgent.xml`, copied `Winre.wim` manually with `/h`, pointed `/setreimage` straight to the recovery partition, removed `R:`, and locked the GPT Recovery ID. `reagentc /enable` succeeded on the first try—and Windows even cleaned up the extra `Winre.wim` on `C:` automatically.

---

## Disclaimer & License

This guide is shared as-is to help others avoid the same headaches. Always back up important data before modifying disk partitions.

Released under the **MIT License**. See [LICENSE](LICENSE) for details.
