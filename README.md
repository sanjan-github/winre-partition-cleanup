# Windows Recovery Partition Cleanup (GPT / UEFI)

Reclaim disk space wasted by leftover OEM recovery partitions, and rebuild a single, clean Windows Recovery Environment (WinRE) partition without hitting **Error b7**.

Tested on a Dell laptop with a GPT (UEFI) disk running Windows 10/11.

## Table of Contents

- [Why this guide exists](#why-this-guide-exists)
- [Read this first](#read-this-first)
- [Partition reference](#partition-reference)
- [Step-by-step guide](#step-by-step-guide)
- [Troubleshooting](#troubleshooting)
- [Before and after](#before-and-after)
- [How the fix was found](#how-the-fix-was-found)
- [Disclaimer](#disclaimer)

---

## Why this guide exists

Many laptops ship with several recovery partitions: an OEM factory image, vendor support tools, and the active WinRE partition. Over time these can hold 20+ GB that `C:` can never use. Deleting them is straightforward—rebuilding WinRE afterward is where most people get stuck, because `reagentc /enable` often fails with **Error b7**, and the fixes scattered online are incomplete.

This guide reclaims the space and rebuilds WinRE cleanly using only built-in Windows tools.

**Result on the test machine:** `C:` grew by **~21.36 GB**, and recovery partitions went from **3** down to **1** (`1.50 GB`).

---

## Read this first

- **Back up your data.** Partition operations can fail. A power cut or a wrong partition number can leave the system unbootable.
- **Create a Windows recovery USB** (`Start` → `Create a recovery drive`) before you begin.
- **The OEM factory image will be lost.** Deleting vendor recovery partitions (Dell, HP, Lenovo, etc.) removes the option to restore factory state from the disk. Continue only if you accept that or have a Windows installation USB.
- **Verify every partition number yourself.** The numbers in this guide are examples. Check `list partition` and `detail partition` before deleting anything.
- **Never delete** the EFI System Partition (`100–300 MB`) or the Microsoft Reserved (`MSR`) partition.
- **Plug in your laptop** and run all commands in an **Administrator** PowerShell / Command Prompt window.
- **This guide assumes a GPT disk.** Run `list disk` in `diskpart` and check for an asterisk (`*`) in the `Gpt` column. MBR disks require a different process.

---

## Partition reference

| Partition | Typical size | Action |
| :--- | :--- | :--- |
| **EFI System Partition** | 100–300 MB | **Never delete** |
| **Microsoft Reserved (MSR)** | 16–128 MB (hidden in Disk Management) | **Never delete** |
| **Primary OS (`C:`)** | Rest of the disk | **Keep and extend** |
| **Active WinRE** | 500 MB – 1.5 GB | Disable, delete, rebuild at the end |
| **OEM factory / support** | 1–25 GB | **Safe to delete** if `reagentc` does not use them |

---

## Step-by-step guide

### Phase 1: Audit and park WinRE

1. **Open PowerShell as Administrator** and check the current WinRE location:

   ```powershell
   reagentc /info
   ```

   Note the partition listed under `Windows RE location` (for example `partition4`). `Recovery image location` should be blank:

   ```text
   Windows RE status:         Enabled
   Windows RE location:       \\?\GLOBALROOT\device\harddisk0\partition4\Recovery\WindowsRE
   Recovery image location:
   Custom image location:
   ```

2. **Confirm the disk layout** in `diskpart` and Disk Management (`Win + X` → **Disk Management**):

   ```cmd
   diskpart
   list disk
   select disk 0
   list partition
   exit
   ```

   Write down the number and size of every partition.

   ![Original disk layout](images/01-before-disk-management.png)

3. **Disable WinRE** so Windows stages `Winre.wim` onto `C:`:

   ```powershell
   reagentc /disable
   ```

   Expect `REAGENTC.EXE: Operation Successful.`

4. **Measure `Winre.wim`:**

   ```powershell
   dir -Force C:\Windows\System32\Recovery
   ```

   Divide the file's `Length` in bytes by `1,048,576` to get MB, then add **450–500 MB** of headroom for Windows updates. That total is the size of your new recovery partition (for example, a `1,059 MB` `Winre.wim` needs **`1536 MB`** / `1.50 GB`).

---

### Phase 2: Delete old partitions and extend `C:`

1. **Delete the recovery partitions from the highest number to the lowest** so partition numbers do not shift mid-process. Replace `6`, `5`, and `4` with your own numbers:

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

   Only the EFI, MSR, and `C:` partitions should remain.

2. **Extend `OS (C:)` in Disk Management:**
   - Open **Disk Management** (`Win + X`), press `F5`, and right-click **OS (C:)** → **Extend Volume…**
   - Take the **Maximum available space in MB** value and subtract your reserve from Phase 1, step 4 (for example, `23404 - 1024` or `1536 MB`).
   - Enter the result in **Select the amount of space in MB**, then click **Next** → **Finish**.

   ![Extend Volume Wizard](images/02-extend-volume-wizard.png)

   You should now see `1–1.5 GB` of unallocated space at the far end of the disk:

   ![Disk Management after extending C:](images/03-after-extend-unallocated.png)

---

### Phase 3: Build the new recovery partition

1. **Create and format the partition, and temporarily assign it the letter `R:`:**

   ```cmd
   diskpart
   select disk 0
   create partition primary
   format quick fs=ntfs label="Recovery"
   assign letter=R
   list partition
   exit
   ```

   Note the new partition number (usually `4`).

2. **Clear stale configuration, copy `Winre.wim`, and point Windows at the new partition:**

   ```powershell
   Remove-Item -Force -ErrorAction SilentlyContinue C:\Windows\System32\Recovery\ReAgent.xml
   mkdir R:\Recovery\WindowsRE
   xcopy /h C:\Windows\System32\Recovery\Winre.wim R:\Recovery\WindowsRE\
   reagentc /setreimage /path R:\Recovery\WindowsRE /target C:\Windows
   ```

   - The `/h` flag is required because `Winre.wim` has Hidden and System attributes.
   - Confirm that `xcopy` reports `1 File(s) copied` and that `reagentc` points at `partition4`.

3. **Remove the temporary letter and lock the partition as a protected GPT recovery partition.** Remove the letter first so Windows binds to the physical partition rather than `R:`:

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

### Phase 4: Enable, verify, and clean up

1. **Re-enable WinRE and verify:**

   ```powershell
   reagentc /enable
   reagentc /info
   ```

   Check for all three:
   - `Windows RE status: Enabled`
   - `Windows RE location: \\?\GLOBALROOT\device\harddisk0\partition4\Recovery\WindowsRE`
   - A valid, non-zero `Boot Configuration Data (BCD) identifier`

   ```text
   Windows RE status:         Enabled
   Windows RE location:       \\?\GLOBALROOT\device\harddisk0\partition4\Recovery\WindowsRE
   Boot Configuration Data (BCD) identifier: 9150a874-d6ad-11f0-a008-3ce9f7d13a53
   ```

2. **Check for leftover files.** `reagentc /enable` normally deletes the staged `C:\Windows\System32\Recovery\Winre.wim` automatically. If the file is still there, remove it:

   ```powershell
   Remove-Item -Force C:\Windows\System32\Recovery\Winre.wim
   ```

3. **Press `F5` in Disk Management.** The final layout should be **EFI** → **OS (C:)** → **Healthy (Recovery Partition)**.

---

## Troubleshooting

### `reagentc /enable` fails with Error b7

![reagentc /enable failing with Error b7](images/04-reagentc-error-b7.png)

**Error b7** (`ERROR_ALREADY_EXISTS`) usually means WinRE does not fit in its partition or is registered against a conflicting path. Causes seen during testing:

- **Partition too small.** `Winre.wim` was about `1,059 MB`, but the first partition was only `1,025 MB`. Size the partition with the Phase 1 formula and keep `450–500 MB` of headroom.
- **Partition not formatted.** Unallocated space is not a partition. Create and format it first.
- **Wrong target.** `/setreimage` pointed at `C:` instead of the recovery partition. Re-run `reagentc /setreimage` with the correct `/path`, then confirm with `reagentc /info`.
- **Stale `ReAgent.xml`.** Delete it before retrying (Phase 3, step 2).

### `reagentc /info` shows no location after a reboot

Repeat Phase 3, step 3, and confirm that `set id` and `gpt attributes` were applied to the correct partition number.

---

## Before and after

### Before
![Disk 0 before cleanup](images/01-before-disk-management.png)

### Summary

| Component | Before | After |
| :--- | :--- | :--- |
| **EFI System Partition** | 300 MB | 300 MB (unchanged) |
| **OS (`C:`) capacity** | 453.66 GB | ~475.02 GB (**+21.36 GB**) |
| **Recovery partitions** | 3 (`1.17 GB` + `20.24 GB` + `1.44 GB`) | 1 (`1.50 GB`) |
| **WinRE status** | Enabled on old partition 4 | Enabled on new partition 4 |

*Figures come from a single test machine; yours will differ.*

---

## How the fix was found

1. **First attempt:** Disabled WinRE, deleted the OEM partitions, and extended `C:`. The leftover `1 GB` was not yet a formatted partition. After formatting it at `1,025 MB`, `reagentc /enable` failed with `b7` because `Winre.wim` (`1,059 MB`) did not fit.
2. **Second attempt:** Rebuilt the recovery partition at `1.50 GB`. `reagentc /enable` still failed with `b7` because `/setreimage` had registered `C:` instead of the recovery partition.
3. **The fix:** Mounted the new partition temporarily as `R:`, cleared the stale `ReAgent.xml`, copied `Winre.wim` manually, pointed `/setreimage` at the recovery partition, removed the letter, and applied the GPT recovery ID. `reagentc /enable` then succeeded.

---

## Disclaimer

This guide is provided as is, without warranty. Partition changes can cause data loss. Back up your data first, and if possible test on a spare machine or a virtual machine.

## License

Released under the MIT License. See `LICENSE`.
