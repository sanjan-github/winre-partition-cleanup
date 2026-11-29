# Free Up Space by Removing Old Recovery Partitions on Windows 11 / 10 (GPT / UEFI)

Got a laptop where the `C:` drive can't grow even though there are gigabytes sitting right next to it in Disk Management? That's almost always old OEM recovery partitions hogging space — and this guide will help you clean them up safely, reclaim every last megabyte, and fix the dreaded **`reagentc /enable` Error b7** that trips everyone up at the end.

> No third-party software. No paid tools. Everything here uses commands built into Windows. Tested on a Dell laptop running Windows 11 (GPT / UEFI).

---

## Table of Contents

- [Why this guide exists](#why-this-guide-exists)
- [Before you start — 5-minute safety check](#before-you-start--5-minute-safety-check)
- [How to tell which partitions are safe to delete](#how-to-tell-which-partitions-are-safe-to-delete)
- [The big picture — how the whole process works](#the-big-picture--how-the-whole-process-works)
- [Step-by-step guide](#step-by-step-guide)
  - [Phase 1 — Check your layout and park WinRE](#phase-1--check-your-layout-and-park-winre)
  - [Phase 2 — Delete old partitions and expand C:](#phase-2--delete-old-partitions-and-expand-c)
  - [Phase 3 — Build the new recovery partition](#phase-3--build-the-new-recovery-partition)
  - [Phase 4 — Turn WinRE back on and verify](#phase-4--turn-winre-back-on-and-verify)
- [What might go wrong (and exactly how to fix it)](#what-might-go-wrong-and-exactly-how-to-fix-it)
- [Want to skip the manual steps? Download the scripts](#want-to-skip-the-manual-steps-download-the-scripts)
- [Before and after](#before-and-after)
- [How this fix was discovered](#how-this-fix-was-discovered)
- [Disclaimer and License](#disclaimer-and-license)

---

## Why this guide exists

Open Disk Management on most laptops and you'll see something like this — a handful of "Healthy (Recovery Partition)" blocks just sitting there after your main drive, completely inaccessible to Windows. Some Dell, HP, and Lenovo machines ship with two or even three of them, stacking up 10–20 GB of dead space.

Those partitions are almost always leftovers from:
- The manufacturer's factory reset image (the "get it back to day one" partition)
- Old vendor diagnostic tools
- Outdated recovery environments from previous Windows versions

Deleting them is straightforward. What catches people off guard is that after you delete the partitions and try to re-enable Windows Recovery, `reagentc /enable` spits out **`Operation failed: b7`** — and suddenly you're in the deep end of Stack Overflow threads that don't quite match your situation.

This guide explains why that error happens and walks you through the full fix, start to finish.

---

## Before you start — 5-minute safety check

This touches disk partitions, so it's worth spending five minutes getting ready:

- **Back up anything important.** Partition work rarely goes wrong when done carefully, but a sudden power cut or a wrong number can lock you out of Windows. External drive, cloud, whatever works for you — just make sure it's done.
- **Make a Windows Recovery USB.** Go to Start, search for "Create a recovery drive", and follow the steps. It's your safety net if something unexpected happens. You probably won't need it, but you'll be really glad it's there if you do.
- **Sort out BitLocker first.** If BitLocker or Device Encryption is active on your machine, changing the partition layout can trigger a blue recovery key screen on the next reboot. Either suspend BitLocker before you start, or save your 48-digit recovery key from [account.microsoft.com/devices/recoverykey](https://account.microsoft.com/devices/recoverykey) so you have it handy.
- **Stay plugged in.** Don't do partition work on battery.
- **Know what you're giving up.** Deleting the OEM partition means losing the ability to restore your laptop to its exact factory state. If you've already done a clean Windows install, this doesn't matter to you. If you haven't, consider whether you care about that before proceeding.
- **GPT only.** This guide is for modern UEFI machines with GPT disks. We'll confirm yours is GPT in Phase 1.

---

## How to tell which partitions are safe to delete

Not all recovery partitions are equal. Here's the quick breakdown:

| Partition | What it does | What to do |
| :--- | :--- | :--- |
| **EFI System Partition** | Contains the bootloader — Windows literally can't start without this | **Never touch it** |
| **Microsoft Reserved (MSR)** | Internal plumbing for GPT — it's hidden in Disk Management for a reason | **Never touch it** |
| **Primary OS (C:)** | Your Windows installation and all your files | **Keep it and expand it** |
| **Active WinRE** | The partition powering Startup Repair and "Reset This PC" | **Temporarily disable, then rebuild it at the end** |
| **OEM Factory / Vendor partitions** | Old manufacturer reset images and diagnostic tools | **Safe to delete once confirmed unused** |

**The two-step verification before you delete anything:**

1. Run `reagentc /info` — Windows will tell you the exact disk and partition number it's currently using for recovery. Other partitions on the drive are **not** automatically disposable — they may contain OEM factory reset images, vendor diagnostic tools, or user data, so always inspect them before deleting anything.
2. Inspect any unfamiliar partition in DiskPart (`select disk <D>` → `select partition <P>` → `detail partition`) or Disk Management before deciding whether it is safe to remove. Unmounted Basic Data partitions (`{ebd0a0a2-...}`) may contain user data, dual-boot systems, or encrypted volumes — never delete a partition unless you have positively verified its contents and purpose.

---

## The big picture — how the whole process works

```text
[Your disk today]
EFI  |  OS (C:)  |  Active WinRE  |  OEM Factory Image  |  Vendor Tools

Step 1: Run reagentc /disable — WinRE image moves safely to C:
         ↓
Step 2: Delete the OEM and vendor partitions
         ↓
Step 3: Expand C: into the freed space, leaving a gap at the right end for WinRE
         ↓
Step 4: Create a fresh recovery partition in that gap, copy Winre.wim into it, lock it
         ↓
Step 5: reagentc /enable — WinRE is back, clean and registered

[Your disk after]
EFI  |  Bigger OS (C:)  |  Single clean WinRE partition
```

The reason most people hit Error b7 is that they skip step 4 and just expect Windows to figure out the empty space on its own. It doesn't. You need to set it up explicitly — and that's exactly what this guide does.

---

## Step-by-step guide

Open **PowerShell as Administrator** (`Win + X` → Terminal (Admin) or Windows PowerShell (Admin)) and keep **Disk Management** (`Win + X` → Disk Management) open alongside it.

> One thing to keep in mind: some commands here run in PowerShell (`PS C:\>`), and some run inside DiskPart (`DISKPART>`). Always type `exit` to leave DiskPart before running PowerShell commands like `reagentc`. If you accidentally type `reagentc` inside DiskPart, nothing bad happens — it just won't understand it. Type `exit` and try again.

---

### Phase 1 — Check your layout and park WinRE

**1. Find your Windows disk number and active WinRE partition:**

```powershell
# Identify the disk hosting your Windows OS drive (never assume Disk 0)
Get-Partition -DriveLetter $env:SystemDrive.TrimEnd(':') | Select-Object DiskNumber, PartitionNumber, DriveLetter

# Check which disk and partition WinRE currently uses
reagentc /info
```

Look at `Windows RE location` — it will say something like `...\harddisk<D>\partition<P>\Recovery\WindowsRE`. Note both the **disk number** and **partition number**. Also check that `Recovery image location` and `Custom image location` are blank, which means Windows isn't relying on any vendor partition.

**2. Inspect your full partition layout:**

```powershell
# Replace <D> with your Windows DiskNumber from Step 1
Get-Partition -DiskNumber <D> | Sort-Object PartitionNumber | Format-Table PartitionNumber, Type, @{N='SizeMB';E={[math]::Round($_.Size/1MB)}}, DriveLetter, GptType -AutoSize
```

Confirm your disk uses **GPT** (`(Get-Disk -Number <D>).PartitionStyle`), and verify each recovery partition's `GptType` (`{de94bba4-06d1-4d40-a16a-bfd50179d6ac}`). Never touch EFI (`{c12a7328-...}`), MSR (`{e3c9e316-...}`), or unmounted Basic Data partitions unless you are 100% certain what they contain.

![Example Disk Management layout before cleanup](images/01-before-disk-management.png)

**3. Disable WinRE — this parks `Winre.wim` safely on your Windows drive:**

```powershell
reagentc /disable
```

Confirm `reagentc /info` now shows `Disabled`.

**4. Find out how big `Winre.wim` actually is:**

```powershell
dir -Force "$env:SystemRoot\System32\Recovery"
```

Take the file size in bytes, divide by `1,048,576` to get MB, add **500 MB** of breathing room, and round up. Write that number down — you'll use it when creating the new recovery partition. Skipping this is the most common reason people hit Error b7 on their first attempt.

---

### Phase 2 — Delete old partitions and expand your Windows drive

**1. Delete only confirmed-unused GPT recovery partitions — go from highest partition number to lowest** so the numbers don't shift as you delete. Replace `<D>` with your Windows disk number and `<P_HIGH>`, `<P_LOW>` with your own verified recovery partition numbers:

```cmd
diskpart
select disk <D>
select partition <P_HIGH>
delete partition override
select partition <P_LOW>
delete partition override
list partition
exit
```

Triple-check you are **not** selecting EFI, MSR, your Windows OS partition, or an unmounted Basic Data partition. After `list partition`, only System (EFI), Reserved (MSR), and Primary (OS) should remain.

**2. Extend your Windows partition in Disk Management:**

Press F5 to refresh. You'll see a black Unallocated bar appear next to your Windows partition. Right-click your Windows partition → **Extend Volume** → Next. Take the maximum available space shown and subtract the number you calculated in Phase 1, Step 4. Enter that result, click Next, then Finish.

![Extend Volume Wizard](images/02-extend-volume-wizard.png)

You should now have a bigger OS partition with a chunk of Unallocated space waiting at the right end of the disk.

![After extending C:](images/03-after-extend-unallocated.png)

---

### Phase 3 — Build the new recovery partition

This is the part where most guides fall short. Don't just leave the space unallocated and hope Windows finds it — set it up properly.

**1. Create and format the new recovery partition, and give it drive letter `R:` temporarily** (replace `<D>` with your Windows disk number):

```cmd
diskpart
select disk <D>
create partition primary
format quick fs=ntfs label="Windows RE tools"
assign letter=R
list partition
exit
```

Note the new partition number (`<NEW_PART>`).

**2. Clear any stale config, copy `Winre.wim`, and register the new partition:**

```powershell
Remove-Item -Force -ErrorAction SilentlyContinue "$env:SystemRoot\System32\Recovery\ReAgent.xml"
mkdir R:\Recovery\WindowsRE
xcopy /h "$env:SystemRoot\System32\Recovery\Winre.wim" R:\Recovery\WindowsRE\
reagentc /setreimage /path R:\Recovery\WindowsRE /target "$env:SystemDrive\Windows"
```

`xcopy` should say `1 File(s) copied`. The `reagentc` output should show the path pointing to your new partition number, not to your Windows OS drive.

**3. Remove the drive letter and lock the partition as a protected GPT recovery partition:**

Do this *before* enabling WinRE. If `R:` is still assigned when you run `reagentc /enable`, Windows binds to the letter instead of the physical partition and WinRE will disappear after the next reboot. Replace `<D>` and `<NEW_PART>` with your own disk and partition numbers:

```cmd
diskpart
select disk <D>
select partition <NEW_PART>
remove letter=R
set id=de94bba4-06d1-4d40-a16a-bfd50179d6ac
gpt attributes=0x8000000000000001
exit
```

---

### Phase 4 — Turn WinRE back on and verify

**1. Enable WinRE and check the output:**

```powershell
reagentc /enable
reagentc /info
```

Three things you want to see:
- `Windows RE status: Enabled`
- `Windows RE location` pointing to your new partition
- A real GUID in `Boot Configuration Data (BCD) identifier` (not all zeroes)

```text
Windows RE status:         Enabled
Windows RE location:       \\?\GLOBALROOT\device\harddisk0\partition4\Recovery\WindowsRE
Boot Configuration Data (BCD) identifier: 9150a874-d6ad-11f0-a008-3ce9f7d13a53
```

**2. Check whether Windows already cleaned up the temporary Winre.wim on your Windows drive:**

```powershell
dir -Force "$env:SystemRoot\System32\Recovery"
```

Normally `reagentc /enable` removes it automatically. If it's still there, run:

```powershell
Remove-Item -Force "$env:SystemRoot\System32\Recovery\Winre.wim"
```

**3. Press F5 in Disk Management.** You should see three clean sections: EFI → expanded C: → Healthy (Recovery Partition). That's it — you're done.

---

## What might go wrong (and exactly how to fix it)

### reagentc /enable fails with Operation failed: b7

![reagentc Error b7](images/04-reagentc-error-b7.png)

Error b7 (`ERROR_ALREADY_EXISTS`) is Windows being unhelpful about what's actually wrong. It usually means one of three things:

- **The partition is too small.** Run `dir -Force "$env:SystemRoot\System32\Recovery"` and compare `Winre.wim`'s size against your new partition. If there isn't at least ~500 MB of headroom above the file size, delete the partition, give your OS drive a bit less space, and redo Phase 3.
- **The space isn't formatted yet.** Unallocated space isn't a partition — Windows can't use it. Go back to Phase 3 Step 1.
- **A stale ReAgent.xml is confusing things.** Delete it with `Remove-Item -Force "$env:SystemRoot\System32\Recovery\ReAgent.xml"` and redo Phase 3 Step 2 so `/setreimage` points to the recovery partition, not your Windows drive.

---

### Extend Volume is grayed out in Disk Management

This happens when there's no unallocated space directly adjacent to C:. Usually it means the old WinRE partition is sitting between C: and the OEM partition you just deleted.

Make sure you ran `reagentc /disable` first, then delete that WinRE partition too (Phase 2 Step 1). Press F5 — Extend Volume will be available immediately.

---

### DiskPart prints a wall of commands when I type reagentc

You're still inside the DiskPart prompt. Type `exit` first, then run `reagentc` from PowerShell. Nothing was broken.

---

### BitLocker is asking for a 48-digit key after rebooting

Completely normal. Partition changes can trigger BitLocker's tamper detection. Enter your recovery key (from [account.microsoft.com/devices/recoverykey](https://account.microsoft.com/devices/recoverykey)) and Windows will update its baseline. It won't ask again.

To prevent this next time, run `manage-bde -protectors -disable C:` before Phase 2 and `manage-bde -protectors -enable C:` after you're done.

---

### Winre.wim is missing after I ran reagentc /disable

This can happen on stripped-down installs or after certain Windows updates. Mount the Windows ISO from Microsoft, open `sources\install.wim` with 7-Zip, navigate to `1\Windows\System32\Recovery\`, and extract `Winre.wim` to `%SystemRoot%\System32\Recovery\`. Then continue from Phase 3.

---

### reagentc /info shows Disabled again after a reboot

Almost always means the drive letter R: was still assigned when `reagentc /enable` ran, or the partition wasn't given the proper GPT Recovery ID. Redo Phase 3 Step 3 carefully — `remove letter=R`, `set id=de94bba4-06d1-4d40-a16a-bfd50179d6ac`, `gpt attributes=0x8000000000000001` — then run `reagentc /enable` again.

---

### I accidentally deleted the EFI System Partition

Your files on the Windows partition are still there, **but do not restart yet** — without the EFI System Partition, Windows cannot boot.

Recovering an accidentally deleted EFI partition is not a one-size-fits-all operation because boot layouts vary across UEFI systems. If this happens:
1. **Do not reboot.** If you already rebooted, boot from the **Windows Recovery USB** you created before starting and open **Troubleshoot → Advanced options → Command Prompt**.
2. Create a new FAT32 EFI System Partition (`id=c12a7328-f81f-11d2-ba4b-00a0c93ec93b`) in free space at the start of the OS disk, assign a temporary letter (e.g., `S:`), rebuild the UEFI boot store with `bcdboot "$env:SystemRoot" /s S: /f UEFI`, and remove the temporary letter.
3. Verify the boot entries with `bcdedit /enum` before restarting. If you are unsure about your disk's EFI layout, back up your files from the Recovery Command Prompt first.

---

## Want to skip the manual steps? Download the scripts

If you'd rather not type all of this out manually, there are two ready-made batch files in this repo that handle the whole process for you. Open a regular (non-admin) PowerShell window and pick the one that fits:

### Automatic mode — does everything for you

Automatically detects your Windows installation disk (never assuming Disk 0 or `C:`), inspects GPT layout and active WinRE status, disables WinRE and verifies `Winre.wim` is safely backed up, checks that enough contiguous unallocated space is ready (`Winre.wim` + 500 MB), and runs the full WinRE rebuild with post-step verification.

```powershell
Invoke-WebRequest `
  -Uri "https://raw.githubusercontent.com/sanjan-github/winre-partition-cleanup/main/bat%20files/Auto-bat-file/WinRE-Auto-Cleanup.bat" `
  -OutFile "$env:USERPROFILE\Desktop\WinRE-Auto-Cleanup.bat"
```

Right-click `WinRE-Auto-Cleanup.bat` on your Desktop → **Run as administrator**.

---

### Guided mode — walks you through it step by step

Uses PowerShell under the hood to automatically detect your Windows system disk, classify every partition by GPT type, and match `reagentc /info` to your active WinRE partition. It verifies `Winre.wim` is backed up, lets you inspect and confirm deletion of eligible recovery/OEM partitions (while blocking EFI, MSR, System, Boot, and OS partitions), pauses so you can extend your Windows partition in Disk Management, and then rebuilds and verifies WinRE.

```powershell
Invoke-WebRequest `
  -Uri "https://raw.githubusercontent.com/sanjan-github/winre-partition-cleanup/main/bat%20files/Guided-bat-file/WinRE-Cleanup-Guided.bat" `
  -OutFile "$env:USERPROFILE\Desktop\WinRE-Cleanup-Guided.bat"
```

Right-click `WinRE-Cleanup-Guided.bat` on your Desktop → **Run as administrator**.

---

### Grab both at once

```powershell
$base = "https://raw.githubusercontent.com/sanjan-github/winre-partition-cleanup/main/bat%20files"

Invoke-WebRequest `
  -Uri "$base/Auto-bat-file/WinRE-Auto-Cleanup.bat" `
  -OutFile "$env:USERPROFILE\Desktop\WinRE-Auto-Cleanup.bat"

Invoke-WebRequest `
  -Uri "$base/Guided-bat-file/WinRE-Cleanup-Guided.bat" `
  -OutFile "$env:USERPROFILE\Desktop\WinRE-Cleanup-Guided.bat"

Write-Host "Both scripts saved to your Desktop." -ForegroundColor Green
```

| | Manual Guide | Guided Script (`WinRE-Cleanup-Guided.bat`) | Automatic Script (`WinRE-Auto-Cleanup.bat`) |
|:--|:--|:--|:--|
| **Best for** | Learning every command yourself | Most users cleaning up old recovery partitions | Users who already freed trailing unallocated space |
| **How it works** | You run PowerShell & DiskPart commands manually | Auto-detects OS disk & active WinRE, guides inspection & deletion, pauses for Disk Management, then rebuilds WinRE | Auto-detects OS disk & active WinRE, checks trailing free space, and rebuilds WinRE without deleting partitions |
| **Prerequisite** | Recovery USB + BitLocker key | Recovery USB + BitLocker key | Recovery USB + BitLocker key + trailing unallocated space already prepared |
| **Safety guards** | Manual verification | Blocks EFI/MSR/OS/Basic Data/unknown partitions; requires manual inspection for non-WinRE recovery partitions; DISM + SHA-256 check | Stops immediately if trailing free space after OS is missing or any precondition fails; DISM + SHA-256 check |

---

## Before and after

### Before — multiple leftover recovery partitions blocking C: from expanding

![Disk Management before cleanup](images/01-before-disk-management.png)

### After — one clean, properly registered WinRE at the end

| | Before | After |
| :--- | :--- | :--- |
| **EFI partition** | Unchanged | Unchanged |
| **C: drive** | Blocked, can't extend | Expanded — all OEM space reclaimed |
| **Recovery partitions** | Multiple (WinRE + unused vendor) | Single clean WinRE at the end of disk |
| **WinRE status** | Enabled on old middle partition | Enabled, registered to new partition |

How much space you get back depends entirely on your machine. Some laptops have one extra partition worth a few GB. Others have two or three stacked up, freeing 15–20 GB or more.

---

## How this fix was discovered

This came from actually hitting the wall on a real machine, not from reading documentation:

1. **First attempt:** Disabled WinRE, deleted the old partitions, left unallocated space at the end. `reagentc /enable` threw Error b7 — the space wasn't formatted. Formatted it. Still Error b7 — the new partition wasn't big enough for Winre.wim plus overhead.
2. **Second attempt:** Made a bigger partition, tried again. Still Error b7 — because `/setreimage` had registered `C:` as the recovery image location instead of the new partition, and a stale `ReAgent.xml` was making everything worse.
3. **What actually worked:** Mount the partition as R:, delete the stale `ReAgent.xml`, copy Winre.wim manually with `/h`, point `/setreimage` directly at R:\Recovery\WindowsRE, remove the drive letter, lock the GPT attributes, then run `reagentc /enable`. First try — it worked. Windows even cleaned up the extra copy of Winre.wim on C: by itself.

The batch files in this repo encode that exact sequence so nobody else has to figure it out the hard way.

---

## Disclaimer and License

This guide and the scripts are provided as-is. Partition editing carries inherent risk — always back up your data before you start, and make sure you have a recovery USB ready. The author takes no responsibility for data loss or system issues.

Released under the **MIT License**. See [LICENSE](LICENSE) for details.
