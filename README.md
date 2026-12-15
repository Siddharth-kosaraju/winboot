# Winboot

A Mac app that turns a USB drive into a Windows installer, using a Windows ISO.
Use the drive to install Windows on another PC (Intel or AMD). Winboot works
offline, keeps no logs, and needs nothing else installed.

**[Download the latest DMG](../../releases/latest)**

> **Creating the drive erases everything on it.** Copy off anything you want to keep first.

## What you need

- A Mac with macOS 13 (Ventura) or later, Apple Silicon or Intel, and the password
  of an administrator.
- A USB drive. 16 GB or larger is best; 8 GB is enough only for smaller ISOs, such as
  Windows 10. Winboot tells you if the drive is too small before erasing anything.
  USB 3 is much faster than USB 2.0.
- A 64-bit (x64) ISO from Microsoft:
  [Windows 11](https://www.microsoft.com/software-download/windows11) or
  [Windows 10](https://www.microsoft.com/software-download/windows10ISO). Arm64 ISOs do not work.
- About 15 GB of free space on the Mac for a temporary copy. With less, Winboot still
  works, but more slowly.

## Install

1. Download `Winboot-<version>.dmg` from [Releases](../../releases/latest) and open it.
2. Drag **Winboot** onto **Applications**, then open it from there.
3. Winboot is not notarized by Apple, so macOS blocks it the first time. Click **Done**,
   open **System Settings > Privacy & Security**, scroll down to the message about
   Winboot, and click **Open Anyway**. You only do this once.

## Create the USB drive

1. Plug the USB drive directly into the Mac.
2. Click **Choose ISO** and select the Windows ISO, or drag it into the window.
3. Select the USB drive. Check its name and size carefully.
4. Leave **Verify the drive afterwards** on. It catches faulty drives.
5. Click **Create Bootable USB**, check the drive in the message, and click **Erase and Create**.
6. Enter your Mac password when macOS asks. Winboot never sees it.
7. Wait until Winboot says it has finished. A USB 2.0 drive can take an hour or more; a
   good USB 3 drive takes minutes. If you cancel, the next run with the same ISO and
   drive skips most of what is already written.

If verification fails, the drive is probably faulty. Use another one.

## Install Windows on the PC

1. Back up the PC. Installing Windows can erase its disk.
2. Plug the USB drive into the PC, turn it on, and open the boot menu (often F12, F11,
   F9 or Esc).
3. Choose the USB drive. If it is listed twice, choose the entry with **UEFI**.
4. Follow Windows Setup.

PCs without UEFI (legacy BIOS only) are not supported.

The [full guide](Resources/How%20to%20use%20Winboot.txt) covers troubleshooting and
privacy. It is also in the DMG and in the app's Help menu.

## Build the DMG

```bash
scripts/build-dmg.sh
```

Output: `dist/Winboot-<version>.dmg` (version comes from `VERSION`). It needs only
Apple's Command Line Tools; the wimlib source is in `vendor/`, checked against a
pinned SHA-256. The app is universal (Apple Silicon and Intel), macOS 13+.

Without a Developer ID the app is ad-hoc signed, so macOS asks users to approve
it once. To avoid that, set `SIGN_IDENTITY` and `NOTARY_PROFILE` (see the script).

## Privacy

No networking code, no logs, no saved settings. `Sources/App/Privacy.swift` deletes
the files AppKit saves for every app. `build-dmg.sh` fails if a binary links to a
networking API or contains the builder's home folder path.

## How it works

1. Mounts the ISO read-only and checks that it is 64-bit Windows with a UEFI loader.
2. Re-checks that the chosen drive is still the same USB device and opens it
   through macOS's `authopen`, which shows the password prompt.
3. Builds the drive's full contents (MBR + FAT32, which UEFI firmware can start
   from) as a sparse image on the Mac. FAT32 cannot hold files of 4 GB or more, so
   a larger `install.wim` is split into `install*.swm` with wimlib; Windows Setup
   reads these. A "solid" `install.wim` is converted first, as it cannot be split.
4. Writes the used part of the image to the drive in one sequential pass. Copying
   file by file takes about ten times as many write operations, most of them tiny,
   which USB sticks are slow at.
5. Reads the drive back and compares it with the image.

If the Mac lacks space for the image, it formats the drive and copies file by file.

Only external USB drives are listed, never the startup disk or the ISO's disk.

`Sources/Core` is the engine, `Sources/App` the interface, and `Sources/CLI` a
development tool that writes only to disk images.

## License

Winboot is free software under the [GNU General Public License, version 3](LICENSE).
It comes with no warranty. The bundled wimlib is also GPLv3 and runs as a separate
program; its license and source ship in the app.

Windows is a trademark of Microsoft. Winboot is not affiliated with Microsoft.
