<img width="981" height="441" alt="image" src="https://github.com/user-attachments/assets/75afe206-fb9e-4e62-a9aa-c252a4d751e7" />
# gentoo-wsl2-installer

One-shot installer for [Gentoo Linux](https://www.gentoo.org/) on WSL2.

Gentoo isn't in the WSL Store, so `wsl --install -d gentoo` doesn't work.
The official path is to download a stage3 tarball, `wsl --import`, and
configure portage by hand. This script automates the whole flow.

## Quick start (easiest path)

**On a Windows 11 machine**:

1. Download this repo as a ZIP from GitHub
   ([direct link](https://github.com/t3m3d/gentoo-wsl2-installer/archive/refs/heads/main.zip))
   and extract it anywhere.
2. **Double-click `run.cmd`** in the extracted folder.
3. Watch the PowerShell window. When it says "Gentoo installed and ready",
   you're done.
4. Open a regular PowerShell and run: `wsl -d Gentoo`

`run.cmd` handles the two friction points that bite first-time users:
PowerShell blocks unsigned `.ps1` files by default, and double-clicking
a `.ps1` opens Notepad instead of running it. `run.cmd` runs `install.ps1`
through PowerShell with the right flags, in a window that stays open so
you can read the output.

If WSL2 isn't installed yet on the machine, the script will detect that,
ask permission, and run `wsl --install` for you (with a UAC prompt). After
that you may need to **reboot once** and re-run.

If you prefer the terminal path, scroll to [Usage](#usage) below.

## What it does

1. Verifies WSL2 is installed
2. Discovers the latest `stage3-amd64-openrc` (or whatever `-StageProfile` you pick)
   from `distfiles.gentoo.org` by parsing the official `latest-stage3-amd64-*.txt`
   pointer file — no scraping, follows the canonical Gentoo release index
3. Downloads + **SHA512-verifies** the tarball against the published `.DIGESTS`
4. `wsl --import` to register the distro
5. Inside the new distro: writes `/etc/wsl.conf`, generates a tuned
   `/etc/portage/make.conf` (`-march=native`, configurable MAKEOPTS, binhost
   enabled, sensible USE flags), creates a non-root user in the `wheel` and
   `portage` groups with sudo, sets hostname + timezone, runs `emerge-webrsync`,
   installs `sudo` + `nano` via the binhost (no source compile)
6. Bounces WSL so the default-user setting takes effect
7. Smoke-tests the result

## Usage

Open a PowerShell prompt (regular user is fine — WSL doesn't need admin):

```powershell
# All defaults: openrc stage3, distro "Gentoo", install to C:\WSL\gentoo,
# user = your Windows username (lowercased), timezone America/New_York
.\install.ps1

# systemd stage3 instead of openrc
.\install.ps1 -StageProfile systemd

# Customize
.\install.ps1 -DistroName Gentoo2 -InstallPath D:\WSL\gentoo -Username alice

# Different timezone
.\install.ps1 -Timezone Europe/Berlin

# Tighter MAKEOPTS (default is -j6 -l8 to match a typical WSL processor cap)
.\install.ps1 -MakeOpts '-j4 -l6'

# Force overwrite an existing install of the same name
.\install.ps1 -Force
```

## Parameters

| Parameter | Default | Notes |
|---|---|---|
| `-DistroName` | `Gentoo` | What `wsl --list` will call it |
| `-InstallPath` | `C:\WSL\gentoo` | Where the `.vhdx` lives |
| `-DownloadDir` | `C:\WSL\downloads` | Where the stage tarball is cached |
| `-Username` | `$env:USERNAME` (lowercased) | The non-root account it creates |
| `-Hostname` | `<computer>-gentoo` (lowercased) | `/etc/hostname` value |
| `-Timezone` | `America/New_York` | Any zoneinfo name |
| `-StageProfile` | `openrc` | `openrc` \| `systemd` \| `desktop-openrc` \| `desktop-systemd` \| `musl` \| `musl-hardened` |
| `-MakeOpts` | `-j6 -l8` | Goes into `MAKEOPTS=` in make.conf |
| `-Force` | off | Skip the "already-installed, overwrite?" prompt |

## After it finishes

The script prints a summary with credentials. **Change the placeholder passwords:**

```powershell
wsl -d Gentoo -- passwd                # change your user password
wsl -d Gentoo -u root -- passwd        # change the root password
```

Default placeholder passwords are deliberately trivial (same as the username,
root is `gentoo`) so the install is non-interactive.

## Useful `emerge` commands

```bash
emerge --search <pkg>          # search packages
emerge -p <pkg>                # dry-run install (shows what would happen)
sudo emerge <pkg>              # actually install
sudo emerge --sync             # resync portage tree (slow)
sudo emerge --sync-quick       # via webrsync (faster)
sudo emerge -uDN @world        # update everything (full world rebuild — slow)
eselect news read              # read news items
```

## Notes

### Binhost is on by default

The script sets `FEATURES="getbinpkg binpkg-request-signature"` and points
`PORTAGE_BINHOST` at the official Gentoo binary package server. This means
the common packages (sudo, nano, vim, git, python, etc.) install as
prebuilt binaries in seconds instead of compiling from source for minutes.
The classic "Gentoo compiles everything for hours" experience is now opt-in
via `USE` flag differences or `--usepkg=n`.

If you want pure-source installs, remove `getbinpkg` from `FEATURES` in
`/etc/portage/make.conf`.

### USE flags

The default `USE` line in make.conf disables graphical toolkits
(`-X -gtk -gnome -kde -qt5`) and audio (`-alsa -pulseaudio`) since WSL is
console-only by default. Edit `/etc/portage/make.conf` if you want different
defaults — packages will rebuild against the new flags on next `emerge -uDN @world`.

### systemd-on-WSL caveat

If you pick `-StageProfile systemd`, you'll get a systemd-based stage3, but
WSL's default `/etc/wsl.conf` written by this script keeps `systemd=false`
(systemd in WSL is finicky and breaks more than it helps for headless dev
use). If you want systemd to actually run, edit `/etc/wsl.conf` and set
`systemd=true`, then `wsl --shutdown` to apply.

## Requirements

- Windows 10 22H2 or later, or Windows 11
- WSL2 already installed and set as default version
- ~500 MB free in `C:\WSL\downloads\` for the stage tarball
- ~5 GB free in `C:\WSL\gentoo\` for the live distro (more once you start
  installing packages and binpkgs accumulate)
- Internet — script downloads ~300 MB (stage) + ~100 MB (portage tree)

## Safety

- **SHA512 verification:** the download is checked against the published
  `.DIGESTS` SHA512 hash before import. Mismatch aborts.
- **Pointer file:** the latest filename is pulled from the canonical
  `latest-stage3-amd64-<profile>.txt`, which Gentoo updates whenever a
  new build is published. No URL guessing.
- **Existing-distro detection:** re-running won't silently clobber an
  existing install — prompts unless `-Force`.
- The setup script that runs inside the distro is generated fresh each run
  into `%TEMP%` and deleted on success; on failure it's left behind for
  debugging.

## How it differs from `wsl --install`

Microsoft's `wsl --install -d <distro>` only works for distros in the WSL
Store. Gentoo isn't there. This script handles the `wsl --import` flow,
which is how any rootfs-tarball distro gets onto WSL2.

## See also

- [exherbo-wsl2-installer](https://github.com/t3m3d/exherbo-wsl2-installer) —
  same shape, for Exherbo Linux.
