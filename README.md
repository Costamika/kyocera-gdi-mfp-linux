# Kyocera FS-10x0 / 11x0 GDI MFP on Linux (CUPS + SANE)

Printing and scanning support for the Kyocera GDI multi-function printers that
have no in-distro driver on modern Linux:

| Model | USB ID | Print | Scan |
|---|---|---|---|
| ECOSYS FS-1020MFP | `0482:0495` | yes | yes |
| ECOSYS FS-1120MFP | `0482:0496` | yes | yes |
| ECOSYS FS-1025MFP | `0482:0497` | yes | yes |
| ECOSYS FS-1125MFP | `0482:0498` | yes | yes |
| ECOSYS FS-1220MFP | `0482:04fd` | yes | yes |
| ECOSYS FS-1320MFP | `0482:04fe` | yes | yes |
| ECOSYS FS-1325MFP | `0482:04ff` | yes | yes |
| FS-1040 | — | yes | — |
| FS-1060DN | — | yes | — |

Tested on Linux Mint 22.3 / Ubuntu 24.04 with an ECOSYS FS-1120MFP over USB.

## Why this exists

* Kyocera **no longer distributes** the per-model Linux packages; support moved
  to a universal driver that does not cover these GDI models.
* The vendor `rastertokpsl` filter is a **32/64-bit x86 closed-source binary**
  from 2012.
* Its SANE backend (`libsane-kyocera`) is likewise no longer shipped, and on
  Debian/Ubuntu it installs into `/usr/lib/sane`, which the current multiarch
  `libsane` no longer searches.
* The vendor filter **aborts with a buffer overflow on non-ASCII job titles**
  (e.g. Cyrillic file names), leaving the printer stuck in "Processing" until
  it is power-cycled.

This repository wires those pieces up correctly and works around the title bug.

## Install

```bash
git clone https://github.com/Costamika/kyocera-gdi-mfp-linux.git
cd kyocera-gdi-mfp-linux
sudo ./install.sh
```

The script:

1. detects the USB printer and builds the CUPS URI from the device,
2. downloads the **official** Kyocera archives (print driver 1.1203 and SANE
   1.1.0228) and verifies their SHA-256,
3. installs the PPD for every model in the family plus the vendor filter behind
   a small wrapper that makes non-ASCII titles safe,
4. installs the SANE backend and `libkmip` into the multiarch directory,
5. adds a udev rule so the logged-in user can reach the scanner interface,
6. creates a CUPS queue named after the model (e.g. `Kyocera_FS-1120MFP`) with
   `printer-error-policy=abort-job` so one bad job cannot stall the queue).

Options:

```bash
sudo ./install.sh --print-only   # skip the SANE driver, udev rule and scanner setup
sudo ./install.sh --yes          # non-interactive (skip the confirmation prompt)
sudo ./install.sh --uninstall    # remove the queue and files recorded in the manifest
sudo ./install.sh --check        # read-only pre-install verification (no system changes)
```

Requirements: `cups`, `cups-client`, `curl`, `unzip`, `ghostscript`
(`cups-filters` converts documents to CUPS raster). The vendor drivers are
32/64-bit x86 only; other architectures are rejected before downloading.

### Pre-install check: `install.sh --check`

Before installing, you can verify that the system is ready without making
any changes:

```bash
./install.sh --check
```

`--check` is fully read-only: it downloads nothing, creates no files or
directories, does not touch CUPS/SANE, does not write or modify the manifest,
and leaves all existing files, permissions and owners untouched. It checks:

* OS / distro version (Ubuntu 24.04 or Linux Mint 22.3 expected)
* Architecture (x86 only — the vendor drivers are x86 binaries)
* Required commands (`curl`, `unzip`, `sha256sum`, `dpkg-deb`, `tar`)
* CUPS tools and scheduler (`lpstat`, `lpadmin`, `lpinfo`)
* SANE backend (`scanimage`, `dll.conf`)
* Required directories (`/usr/local/kyocera`, `/var/lib/kyocera-gdi-mfp`)
* Potential conflicts (existing manifest, existing CUPS queues)

It prints one of three results:

| Result | Meaning | Exit code |
|--------|---------|-----------|
| `READY` | All checks passed | 0 |
| `READY WITH WARNINGS` | Non-critical issues (e.g. CUPS not running) | 0 |
| `NOT READY` | Critical errors (e.g. missing command, unsupported arch) | non-zero |

`--check` can be run as a non-root user. It completes before any
installation actions, so it is safe to run on a production system.

**`--check` vs `tools/verify-install.sh`:** `--check` is a pre-install
readiness check (no system changes, no printer needed). `verify-install.sh`
is a post-install health check that optionally sends a print or scan job and
inspects the running system.


The installer records every file it creates in
`/var/lib/kyocera-gdi-mfp/manifest`. `--uninstall` removes only those files, restores
config files it overwrote from a backup, and removes the scanner scratch
directory when it is empty (non-empty scan leftovers are kept).

Both archives are downloaded and checksum-verified before anything is written
to the system, so a failed download does not leave a half-installed driver.
Installing again over an existing installation keeps the original backups.
A file that already equals the one being installed (or an earlier release of
this wrapper) is not backed up, so uninstall never restores our own old copies.
Installer state lives in `/var/lib/kyocera-gdi-mfp/`, separate from the scanner
scratch directory.

### Removal: what is preserved

`--uninstall` removes only files recorded in the manifest.  It restores
config files it overwrote from their backups, and leaves non-empty directories
(such as the scanner scratch directory with user scans) in place.  A file
that changed after installation is copied to
`/var/lib/kyocera-gdi-mfp/conflicts/` and left in place; uninstall exits with
status 3 and can be re-run after the conflict is resolved.

When installed as a Debian package:

* `prerm remove` removes only CUPS queues that the installer recorded as its
  own in the manifest.  Queues created by the user or by other software
  (even if named `Kyocera_*`) are never removed by prefix or name alone.
  During `upgrade`/`deconfigure` no queues are touched at all, so an upgrade
  never breaks a working queue.
* `postrm purge` never deletes `/usr/local/kyocera`.  User scan data and
  files from other packages under that directory are preserved.  Nothing
  under `/usr/local/kyocera` is provably owned by this package, so purge
  removes nothing from it.


## Use

```bash
lp -d Kyocera_FS-1120MFP document.pdf
lpstat -p Kyocera_FS-1120MFP

scanimage -L                       # e.g. device `kyocera:libusb:001:011'
scanimage -d 'kyocera:libusb:001:011' --mode Color --resolution 300 -o page.png
```

`sane-airscan` also works for network models; this driver is for USB.

## Vendor drivers are not bundled

The Kyocera files are **All Rights Reserved** — *"No part of this software or
any of its contents may be reproduced, copied, modified or adapted, without the
prior written consent of the author."*  They therefore cannot be redistributed
here; `install.sh` downloads them from Kyocera's support portal and checks the
known SHA-256:

| Archive | SHA-256 |
|---|---|
| `LinuxDrv_1_1203_FS_1x2xMFP.zip` | `ee88eca0…f7c3` |
| `Kyocera_SANE_v1_1_0228.zip` | `c490dc01…8759` |

If Kyocera replaces those files, verify the new archive yourself and pass the
URL/checksum explicitly:

```bash
sudo PRINT_ZIP_URL=… PRINT_ZIP_SHA256=… SCAN_ZIP_URL=… SCAN_ZIP_SHA256=… ./install.sh
```

## Known quirks of this hardware

* **Interrupting a scan hangs the USB device.**  Aborting `scanimage`
  (Ctrl-C, timeout) or a crash mid-scan can leave the MFP unresponsive with
  `device descriptor read error -110` in `dmesg`.  Only a power cycle of the
  printer recovers it — `usbreset` usually does not help.  Do not close the
  scan app while pages are still being ejected.
* **Long job titles** crash the vendor filter (fixed by the wrapper for
  non-ASCII; titles are also trimmed to the 31 bytes the printer accepts).
* **Sleep** on this family can drop the USB link.  Setting the sleep timer to
  its maximum through Kyocera's Windows client tool is the known fix; there is
  no host-side workaround.
* The scanner writes each page to `/usr/local/kyocera/scanner` and does not
  always delete it.  A `tmpfiles.d` entry purges leftovers after one day.

## How it works

```
application → CUPS → universal/texttopdf/pdftopdf/ghostscript
           → CUPS raster (600 dpi gray)
           → rastertokpsl wrapper (ASCII title) → vendor rastertokpsl
           → KPSL byte stream → usb backend → printer
```

## Layout

```
install.sh                 installer / uninstaller
files/rastertokpsl         title-sanitizing wrapper around the vendor filter
tests/test_wrapper.sh      wrapper tests (no printer needed)
tests/test_install.sh      install/uninstall tests using STAGE_ROOT (no printer needed)
tests/test_packaging.sh    Debian prerm/postrm ownership tests (stubbed CUPS)
tests/test_check.sh        install.sh --check read-only tests
tools/verify-install.sh    health check of an installed system (read-only; --print-test, --scan-test opt-in)
```

## License

The scripts and wrapper in this repository are MIT licensed (see `LICENSE`).
Kyocera's drivers, PPDs and libraries remain under Kyocera's own terms and are
downloaded at install time, not distributed here.
