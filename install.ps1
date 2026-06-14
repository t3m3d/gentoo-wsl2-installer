[CmdletBinding()]
param(
    [string]$DistroName = 'Gentoo',
    [string]$InstallPath = 'C:\WSL\gentoo',
    [string]$DownloadDir = 'C:\WSL\downloads',
    [string]$Username = $env:USERNAME.ToLower(),
    [string]$Hostname = "$env:COMPUTERNAME-gentoo".ToLower(),
    [string]$Timezone = 'America/New_York',
    [ValidateSet('openrc','systemd','desktop-openrc','desktop-systemd','musl','musl-hardened')]
    [string]$StageProfile = 'openrc',
    [string]$MakeOpts = '-j6 -l8',
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Say([string]$msg) { Write-Host "[gentoo-wsl2] $msg" -ForegroundColor Cyan }
function OK ([string]$msg) { Write-Host "[OK] $msg"         -ForegroundColor Green }
function Warn([string]$msg) { Write-Host "[WARN] $msg"      -ForegroundColor Yellow }
function Fail([string]$msg) { Write-Host "[FAIL] $msg"      -ForegroundColor Red; exit 1 }

$WSL = "$env:WINDIR\System32\wsl.exe"

# ---- 1. preflight ----
Say "preflight"

function Install-WSL-IfMissing {
    # Test whether WSL is actually usable. Two failure modes:
    #  will tell you "wsl is not recognized" (missing wsl.exe) or "WSL optional feature not enabled" (wsl.exe present but can't run).
    $wslOk = $false
    if (Test-Path $WSL) {
        try {
            $null = & $WSL --version 2>&1
            if ($LASTEXITCODE -eq 0) { $wslOk = $true }
        } catch { }
    }
    if ($wslOk) { return }

    Warn "WSL2 doesn't look usable on this machine (wsl.exe missing or feature not enabled)."
    Write-Host ""
    Write-Host "  To install WSL2 we need to run, as ADMINISTRATOR:" -ForegroundColor Yellow
    Write-Host "      wsl --install --no-distribution"
    Write-Host ""
    Write-Host "  This enables the WSL Windows feature, downloads the WSL2 kernel,"
    Write-Host "  and may require a REBOOT before this installer can proceed."
    Write-Host ""
    $resp = Read-Host "Run it now with elevation? (y/N)"
    if ($resp -ne 'y') {
        Fail "Aborting. Install WSL manually (wsl --install) then re-run this script."
    }

    # Relaunch with elevation to run the wsl install
    $proc = Start-Process -FilePath 'powershell.exe' `
        -ArgumentList '-NoProfile','-Command','wsl --install --no-distribution; Write-Host ""; Read-Host "Press Enter to close"' `
        -Verb RunAs -PassThru -Wait
    if ($proc.ExitCode -ne 0) {
        Fail "wsl --install returned $($proc.ExitCode). Resolve the error and re-run this script."
    }

    Write-Host ""
    Write-Host "  WSL install requested. If Windows asked for a reboot, REBOOT FIRST" -ForegroundColor Yellow
    Write-Host "  then re-run this installer." -ForegroundColor Yellow
    Write-Host ""
    $resp2 = Read-Host "Skip reboot and try to continue now? (y/N)"
    if ($resp2 -ne 'y') { exit 0 }
}

Install-WSL-IfMissing

try {
    $null = & $WSL --version 2>&1
    if ($LASTEXITCODE -ne 0) { Fail "wsl --version still failing after install attempt. Reboot and try again." }
} catch { Fail "wsl --version threw: $_" }
OK "wsl available"

$existing = (& $WSL --list --quiet 2>&1) -replace "`0", '' | Where-Object { $_ -match $DistroName }
if ($existing -and -not $Force) {
    Warn "distro '$DistroName' is already registered."
    $resp = Read-Host "Unregister and reinstall? (y/N)"
    if ($resp -ne 'y') { Say "aborting (use -Force to skip this prompt)"; exit 0 }
    & $WSL --unregister $DistroName 2>&1 | Out-Null
    OK "old '$DistroName' unregistered"
}

# ---- 1b. interactive username + password ----
# Default username = Windows username lower-cased, but let the user override.
Write-Host ""
Say "user setup"
$usernameInput = Read-Host "Linux username [$Username]"
if (-not [string]::IsNullOrWhiteSpace($usernameInput)) {
    $Username = $usernameInput
}
# Cheap sanity: must start with a letter, only [a-z0-9_-] allowed, <= 32 chars.
if ($Username -notmatch '^[a-z][a-z0-9_-]{0,31}$') {
    Fail "Username '$Username' is invalid (lowercase letter start, then [a-z0-9_-], <=32 chars)"
}

# Prompt for a password (>= 8 chars; PAM rejects shorter). Same for root.
function Read-PlaintextPassword([string]$prompt) {
    while ($true) {
        $sec1 = Read-Host -Prompt $prompt -AsSecureString
        $sec2 = Read-Host -Prompt "  re-enter to confirm" -AsSecureString
        $b1 = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec1)
        $b2 = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec2)
        try {
            $p1 = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($b1)
            $p2 = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($b2)
        } finally {
            [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b1)
            [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b2)
        }
        if ($p1 -ne $p2) { Warn "passwords don't match; try again"; continue }
        if ($p1.Length -lt 8) { Warn "password must be at least 8 chars; try again"; continue }
        if ($p1 -match "[`r`n']") { Warn "password can't contain newlines or single quotes; try again"; continue }
        return $p1
    }
}

$UserPassword = Read-PlaintextPassword "Password for '$Username'"
$useSamePw = Read-Host "Use the same password for root? (Y/n)"
if ($useSamePw -eq 'n' -or $useSamePw -eq 'N') {
    $RootPassword = Read-PlaintextPassword "Password for root"
} else {
    $RootPassword = $UserPassword
}
OK "credentials captured"

# ---- 2. discover latest stage URL ----
Say "discovering latest stage3-amd64-$StageProfile from distfiles.gentoo.org"
$pointerUrl = "https://distfiles.gentoo.org/releases/amd64/autobuilds/latest-stage3-amd64-$StageProfile.txt"
try {
    $pointer = (Invoke-WebRequest -Uri $pointerUrl -UseBasicParsing -TimeoutSec 30).Content
} catch { Fail "couldn't fetch pointer file $pointerUrl : $_" }

# Pointer file is signed PGP text; the line with the .tar.xz is what we want.
$line = ($pointer -split "`n" | Where-Object {
    $_ -match '\.tar\.xz' -and $_ -notmatch '^#' -and $_ -notmatch '^-'
} | Select-Object -First 1)
if (-not $line) { Fail "couldn't parse latest stage filename from pointer" }
$relPath = ($line -split '\s+')[0]
$expectedSize = ($line -split '\s+')[1]
$stageUrl = "https://distfiles.gentoo.org/releases/amd64/autobuilds/$relPath"
OK "latest: $relPath ($expectedSize bytes)"

# ---- 3. preparing dirs ----
Say "preparing dirs"
New-Item -ItemType Directory -Path $DownloadDir -Force | Out-Null
New-Item -ItemType Directory -Path $InstallPath -Force | Out-Null
if ((Get-ChildItem $InstallPath -Force -ErrorAction SilentlyContinue).Count -gt 0 -and -not $Force) {
    Fail "$InstallPath is not empty. Use -Force or pick a different -InstallPath."
}

$stageFile  = Join-Path $DownloadDir "stage3-amd64-$StageProfile.tar.xz"
$digestFile = "$stageFile.DIGESTS"

# ---- 4. download stage + digests ----
# Always fetch the upstream DIGESTS first; we use it both for cache validation
# (skip re-download if cached file matches) and for the final integrity check.
Say "downloading DIGESTS"
try {
    Invoke-WebRequest -Uri "$stageUrl.DIGESTS" -OutFile $digestFile -UseBasicParsing
} catch { Fail "couldn't fetch $stageUrl.DIGESTS : $_" }
OK "got DIGESTS"

# Reuse a cached tarball iff its byte size matches the pointer. (Full hash
# verification happens unconditionally in section 5 below, so a corrupted
# cache will fail SHA512 there even after this fast-path.)
$needDownload = $true
if (Test-Path $stageFile) {
    $cachedSize = (Get-Item $stageFile).Length
    if ($cachedSize -eq [int64]$expectedSize) {
        $mb = [math]::Round($cachedSize / 1MB, 1)
        OK "cached tarball matches pointer size ($mb MB) -- skipping download"
        $needDownload = $false
    } else {
        Warn "cached tarball size mismatch -- redownloading"
    }
}

if ($needDownload) {
    Say "downloading stage tarball (~300 MB)"
    $swDl = [System.Diagnostics.Stopwatch]::StartNew()
    Invoke-WebRequest -Uri $stageUrl -OutFile $stageFile -UseBasicParsing
    $swDl.Stop()
    $mb = [math]::Round((Get-Item $stageFile).Length / 1MB, 1)
    $actualSize = (Get-Item $stageFile).Length
    if ($actualSize -ne [int64]$expectedSize) {
        Fail "size mismatch: pointer says $expectedSize bytes, got $actualSize"
    }
    OK "downloaded $mb MB in $([math]::Round($swDl.Elapsed.TotalSeconds,1))s"
}

# ---- 5. verify SHA512 ----
Say "verifying SHA512"
$digests = Get-Content $digestFile -Raw
$tarName = Split-Path $relPath -Leaf

# DIGESTS format (PGP-cleartext-signed):
#   # SHA512 HASH
#   <hash>  <filename>
#   # SHA512 HASH
#   <hash>  <filename>.CONTENTS.gz
# Walk the lines; track which algorithm the most recent "# <ALGO> HASH"
# marker named, then capture the hash whose filename matches our tarball.
$expectedSha512 = $null
$currentAlgo = $null
foreach ($l in ($digests -split "`r?`n")) {
    if ($l -match '^# (\S+)( HASH)?\s*$') { $currentAlgo = $matches[1]; continue }
    if ($l -match '^-----') { $currentAlgo = $null; continue }   # PGP block boundaries
    if ($currentAlgo -eq 'SHA512' -and
        $l -match "^([a-f0-9]{128})\s+$([regex]::Escape($tarName))\s*$") {
        $expectedSha512 = $matches[1]
        break
    }
}
if (-not $expectedSha512) { Fail "SHA512 for $tarName not found in DIGESTS" }

# Compute SHA512 via .NET directly -- Get-FileHash can be unavailable on older PS versions, and even when available it can be very slow on large files due to buffering the whole file in memory. This streaming approach is much faster and more memory efficient.
function Get-Sha512Hex([string]$path) {
    $sha = [System.Security.Cryptography.SHA512]::Create()
    try {
        $fs = [System.IO.File]::OpenRead($path)
        try {
            $bytes = $sha.ComputeHash($fs)
        } finally { $fs.Dispose() }
    } finally { $sha.Dispose() }
    return ([System.BitConverter]::ToString($bytes) -replace '-','').ToLower()
}
$actualSha512 = Get-Sha512Hex $stageFile
if ($actualSha512 -ne $expectedSha512.ToLower()) {
    Fail "SHA512 MISMATCH. Expected $expectedSha512, got $actualSha512. Delete $stageFile and retry."
}
OK "SHA512 verified"

# ---- 6. wsl import ----
Say "wsl --import $DistroName (this takes ~15s for the 300 MB stage)"
$swImport = [System.Diagnostics.Stopwatch]::StartNew()
& $WSL --import $DistroName $InstallPath $stageFile --version 2 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { Fail "wsl --import failed (rc=$LASTEXITCODE)" }
$swImport.Stop()
OK "imported in $([math]::Round($swImport.Elapsed.TotalSeconds,1))s"

# ---- 7. first-boot setup inside the distro ----
Say "writing /etc/wsl.conf, /etc/portage/make.conf, creating user '$Username', emerge-webrsync"

$u   = $Username
$h   = $Hostname
$tz  = $Timezone
$mo  = $MakeOpts
$rpw = $RootPassword
$upw = $UserPassword

$setupScript = @"
set -e

# /etc/wsl.conf
cat > /etc/wsl.conf << 'EOF'
[boot]
systemd=false

[user]
default=$u

[network]
generateHosts=true
generateResolvConf=true

[interop]
# enabled=true keeps explorer.exe / code.exe / etc. callable when you
# explicitly want to cross over to Windows.
enabled=true
# but appendWindowsPath=false stops Windows PATH from being unionised
# into the Linux PATH -- so `kcc` resolves to the Linux install, never
# to C:\Users\...\kcc.exe.
appendWindowsPath=false

[automount]
enabled=true
# noexec on /mnt/c blocks executing Windows binaries from inside WSL even
# if you call them by full path -- prevents accidentally running a stray
# Windows kcc.exe / etc.exe when you meant the Linux native version.
# Read + list still work, so cd /mnt/c/... is fine for inspection.
options="metadata,umask=22,fmask=11,noexec"
EOF

# /etc/portage/make.conf -- tuned for the host CPU + WSL processor cap
cat > /etc/portage/make.conf << 'EOF'
COMMON_FLAGS="-O2 -pipe -march=native"
CFLAGS="\${COMMON_FLAGS}"
CXXFLAGS="\${COMMON_FLAGS}"
FCFLAGS="\${COMMON_FLAGS}"
FFLAGS="\${COMMON_FLAGS}"

MAKEOPTS="$mo"
EMERGE_DEFAULT_OPTS="--jobs=2 --load-average=8 --quiet-build=y"

# Bin-host (use prebuilt binary packages when available)
FEATURES="getbinpkg binpkg-request-signature"
PORTAGE_BINHOST="https://distfiles.gentoo.org/releases/amd64/binpackages/23.0/x86-64/"

USE="-X -gtk -gnome -kde -qt5 -alsa -pulseaudio readline ncurses ssl threads"

ACCEPT_LICENSE="*"
ACCEPT_KEYWORDS="amd64"

PORTDIR="/var/db/repos/gentoo"
DISTDIR="/var/cache/distfiles"
PKGDIR="/var/cache/binpkgs"

LC_MESSAGES=C.utf8
EOF

# hostname + timezone
echo '$h' > /etc/hostname
ln -sf /usr/share/zoneinfo/$tz /etc/localtime
echo '$tz' > /etc/timezone

# The stage3 tarball ships without /var/spool/mail (and Gentoo's useradd
# defaults to that MAIL_DIR per /etc/login.defs). When useradd -m runs it
# tries to auto-create the user's mailbox there, prints "Creating mailbox
# file: No such file or directory" on stderr, and exits rc=0. PowerShell
# wraps every stderr line as a NativeCommandError, which looks like a
# hard failure. Pre-create both common mailbox locations.
mkdir -p /var/spool/mail /var/mail
chmod 0775 /var/spool/mail /var/mail

# Passwords captured interactively on the Windows side (PAM enforces >=8
# chars). The installer validates length + matching on input, so by the
# time we get here the values are safe to use directly.
echo 'root:$rpw' | chpasswd
useradd -m -G wheel,users,portage -s /bin/bash $u
echo "${u}:$upw" | chpasswd

# enable wheel sudo (sudoers ships in stage3 even though sudo isn't installed yet)
[ -f /etc/sudoers ] && sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

# sync portage tree (faster than emerge --sync first time)
echo '--- emerge-webrsync ---'
emerge-webrsync 2>&1 | tail -5

# install sudo + nano via binhost (binary packages, no source compile)
echo '--- emerge sudo + nano (binhost) ---'
emerge --quiet --jobs=4 app-admin/sudo app-editors/nano 2>&1 | tail -5

echo '--- setup done ---'
"@

$tmpScript = Join-Path $env:TEMP "gentoo-setup-$([Guid]::NewGuid().ToString('N').Substring(0,8)).sh"
# Set-Content -Encoding UTF8 in PS 5.1 prepends a BOM which bash chokes on,
# and the PowerShell here-string uses Windows CRLF line endings which bash
# also chokes on (sees `set -e\r` -> `-e\r` as an invalid flag). Normalise
# both before writing.
$setupScript = $setupScript -replace "`r`n", "`n"
[System.IO.File]::WriteAllText($tmpScript, $setupScript, [System.Text.UTF8Encoding]::new($false))

# Convert Windows path -> WSL path via the distro's wslpath
$wslPath = (& $WSL -d $DistroName -u root -e wslpath -u "$tmpScript" 2>&1).Trim()
if ([string]::IsNullOrWhiteSpace($wslPath)) { Fail "wslpath returned empty for $tmpScript" }

& $WSL -d $DistroName -u root -- bash "$wslPath" 2>&1 | Tee-Object -Variable setupOut | Out-Host
if ($LASTEXITCODE -ne 0) { Fail "in-distro setup failed (rc=$LASTEXITCODE)" }
Remove-Item -Path $tmpScript -Force -ErrorAction SilentlyContinue
OK "in-distro setup complete"

# ---- 8. bounce + verify ----
Say "bouncing distro so default user takes effect"
& $WSL --terminate $DistroName 2>&1 | Out-Null
Start-Sleep -Seconds 2

Say "smoke test"
try {
    & $WSL -d $DistroName -- bash -c 'echo "user=$(whoami) uid=$(id -u)"; echo "emerge:"; emerge --version | head -1; echo "gcc:"; gcc --version | head -1' 2>&1 | Out-Host
} catch {
    Warn "smoke test threw: $_  (distro is probably fine - manually verify with: wsl -d $DistroName)"
}

# ---- 9. summary ----
Write-Host ""
Write-Host "=========================================" -ForegroundColor Green
Write-Host "  Gentoo installed and ready"               -ForegroundColor Green
Write-Host "=========================================" -ForegroundColor Green
Write-Host "  Distro:    $DistroName"
Write-Host "  Path:      $InstallPath"
Write-Host "  Profile:   $StageProfile  (passed via -StageProfile)"
Write-Host "  User:      $Username (password you set during install)"
Write-Host "  Root:      password you set during install"
Write-Host "  Hostname:  $h"
Write-Host ""
Write-Host "  To change passwords later:" -ForegroundColor Yellow
Write-Host "    wsl -d $DistroName -- passwd"
Write-Host "    wsl -d $DistroName -u root -- passwd"
Write-Host ""
Write-Host "  Run with:  wsl -d $DistroName"
Write-Host ""
Write-Host "  Useful emerge commands:"
Write-Host "    emerge --search <pkg>     search packages"
Write-Host "    emerge -p <pkg>           dry-run install"
Write-Host "    sudo emerge <pkg>         actually install"
Write-Host "    sudo emerge --sync        resync portage tree"
Write-Host "    sudo emerge -uDN @world   update everything"
Write-Host "    eselect news read         read news items"
Write-Host ""
