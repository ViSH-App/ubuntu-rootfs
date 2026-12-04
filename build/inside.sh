#!/bin/sh
# Runs inside an aarch64 ubuntu:${UBUNTU_VERSION} container.
# Bootstraps the official Canonical ubuntu-base tarball, installs the package
# set, strips caches/dynamic mountpoints, and emits a clean rootfs tarball.
set -eu

: "${UBUNTU_VERSION:?}"
: "${UBUNTU_BASE_VERSION:?}"
: "${ARCH:?}"
: "${DEB_ARCH:?}"
: "${OUT_NAME:?}"
: "${OUT_NAME_ZSTD:?}"
AOT_SNAPSHOT_TAG="${AOT_SNAPSHOT_TAG:-}"
REPO_BASE_URL="${REPO_BASE_URL:-https://repo.vishapp.dev/ubuntu}"

ROOTFS_TARGET="${ROOTFS_TARGET:-default}"
case "$ROOTFS_TARGET" in default|minimal) ;; *) exit 1 ;; esac

TARGET=/tmp/rootfs
WORK=/tmp/work
mkdir -p "$TARGET" "$WORK"

export DEBIAN_FRONTEND=noninteractive

apt-get update >/dev/null
apt-get install -y --no-install-recommends ca-certificates curl tar zstd >/dev/null

if [ "$ROOTFS_TARGET" = minimal ]; then
    # Build/verification tools stay in the outer container, never in the payload.
    apt-get install -y --no-install-recommends python3 gcc g++ binutils >/dev/null
else
    # Repo indexing & GPG signing tools stay in the outer container.
    apt-get install -y --no-install-recommends python3 apt-utils gpg gpg-agent gpgv >/dev/null
fi

BASE_URL="https://cdimage.ubuntu.com/ubuntu-base/releases/${UBUNTU_VERSION}/release"
BASE_TARBALL="ubuntu-base-${UBUNTU_BASE_VERSION}-base-${DEB_ARCH}.tar.gz"

echo ">> Fetching $BASE_URL/$BASE_TARBALL"
curl -fsSL -o "$WORK/$BASE_TARBALL" "$BASE_URL/$BASE_TARBALL"

echo ">> Verifying against the official SHA256SUMS"
curl -fsSL -o "$WORK/SHA256SUMS" "$BASE_URL/SHA256SUMS"
(cd "$WORK" && grep " [ *]${BASE_TARBALL}\$" SHA256SUMS > SHA256SUMS.one && sha256sum -c SHA256SUMS.one)

echo ">> Extracting ubuntu-base"
tar --numeric-owner -xzf "$WORK/$BASE_TARBALL" -C "$TARGET"

# Ship ports.ubuntu.com and fail loudly if the layout ever changes (the app's
# mirror editor rewrites this file and matches the shipped host against its
# "official mirror" preset, an ubuntu-ports tree). The 24.04 arm64 base image
# already points there. From 26.04 the arm64 base image names the unified
# archive instead (archive.ubuntu.com for the release suites,
# security.ubuntu.com for -security); ports.ubuntu.com serves the same suites
# with the same InRelease, so both stanzas are pointed back at it.
# The scheme is switched to https further down, once ca-certificates is in.
SOURCES="$TARGET/etc/apt/sources.list.d/ubuntu.sources"
sed -i -E 's#^URIs:[[:space:]]*http://(archive|security)\.ubuntu\.com/ubuntu/*[[:space:]]*$#URIs: http://ports.ubuntu.com/ubuntu-ports/#' "$SOURCES"
grep -q "ports.ubuntu.com" "$SOURCES"
! grep -qE '^URIs:.*(archive|security)\.ubuntu\.com' "$SOURCES"

# Provide DNS to the chroot during install only.
cp /etc/resolv.conf "$TARGET/etc/resolv.conf"

# Minimal device nodes for the chroot: dpkg/apt maintainer scripts redirect to
# /dev/null and gpgv wants /dev/urandom. Requires CAP_MKNOD, which docker grants
# by default. The whole /dev tree is emptied again before packing.
mkdir -p "$TARGET/dev"
mknod -m 0666 "$TARGET/dev/null" c 1 3
mknod -m 0666 "$TARGET/dev/zero" c 1 5
mknod -m 0666 "$TARGET/dev/full" c 1 7
mknod -m 0666 "$TARGET/dev/random" c 1 8
mknod -m 0666 "$TARGET/dev/urandom" c 1 9
mknod -m 0666 "$TARGET/dev/tty" c 5 0

# Never start services from maintainer scripts inside the chroot.
cat > "$TARGET/usr/sbin/policy-rc.d" <<'EOF'
#!/bin/sh
exit 101
EOF
chmod 0755 "$TARGET/usr/sbin/policy-rc.d"

PACKAGE_FILE=/build/packages.txt
[ "$ROOTFS_TARGET" != minimal ] || PACKAGE_FILE=/build/packages-minimal.txt
PACKAGES=$(grep -vE '^[[:space:]]*(#|$)' "$PACKAGE_FILE" | tr '\n' ' ')

echo ">> Installing packages:"
echo "   $PACKAGES"
chroot "$TARGET" env DEBIAN_FRONTEND=noninteractive apt-get update
# shellcheck disable=SC2086
chroot "$TARGET" env DEBIAN_FRONTEND=noninteractive \
    apt-get install -y --no-install-recommends $PACKAGES
# Align base packages (e.g. libc6 from ubuntu-base) with the live archive so
# security fixes are included and `apt-get download` can mirror exact versions.
chroot "$TARGET" env DEBIAN_FRONTEND=noninteractive \
    apt-get upgrade -y --no-install-recommends

if [ "$ROOTFS_TARGET" = minimal ]; then
    exec /build/minimal.sh "$TARGET" "$WORK"
fi

# Ship the sources over https. iOS blocks cleartext http by default, so the
# app's mirror presets (and its latency probes) are all https; an http:// URI
# here would never match the official-mirror preset and every user would see
# their source listed as "custom". Done only now that ca-certificates is
# installed — the bootstrap above has no TLS roots to verify with. The
# apt-get update that follows proves the https transport actually works.
# The trailing slash upstream ships goes too: the app compares the configured
# URI against its preset, and "…/ubuntu-ports/" is not "…/ubuntu-ports".
sed -i 's#^URIs:[[:space:]]*http://ports\.ubuntu\.com/ubuntu-ports/*[[:space:]]*$#URIs: https://ports.ubuntu.com/ubuntu-ports#' "$SOURCES"
grep -q '^URIs: https://ports\.ubuntu\.com/ubuntu-ports$' "$SOURCES"
! grep -q '^URIs:.*http://' "$SOURCES"
# apt index cost. Under ViSH the CPU is emulated (~10x slower than native on
# branchy integer code), so `apt-get update` is bound by index DECOMPRESSION,
# hashing and the package-cache build — not by the network. Measured on the
# Mac harness (this rootfs, 8 host cores, same mirror, back to back):
#   stock (xz indexes, translations, all 4 components):  58.6 s, 205 MB of lists
#   + Acquire::Languages "none":                         38.5 s, 148 MB
#   + main universe multiverse (no restricted):          ~32 s,  ~122 MB
#   + gz instead of xz indexes:                          22.2 s  (fetch 20 s -> 11 s:
#     gzip inflates 2.6x faster than xz in the guest; costs +5 MB of download)
# On the iPad the CPU share is larger still, so every one of these matters more
# there. Two of them are what the official Docker image does (docker-no-languages,
# docker-gzip-indexes); `restricted` is proprietary drivers/firmware, nothing an
# emulator can use. What is lost: `apt show` long descriptions (Translation-en)
# — the short description in Packages is still shown.
cat > "$TARGET/etc/apt/apt.conf.d/10index-cost" <<'EOF'
// See ubuntu-rootfs build/inside.sh: index decompression + cache build are
// the cost of `apt-get update` on an emulated CPU, so keep the indexes small
// and cheap to inflate. Delete this file to get stock apt behaviour back.
Acquire::Languages "none";
Acquire::CompressionTypes::Order:: "gz";
EOF
sed -i 's/^Components:[[:space:]]*main universe restricted multiverse[[:space:]]*$/Components: main universe multiverse/' "$SOURCES"
grep -q '^Components: main universe multiverse$' "$SOURCES"
! grep -q '^Components:.*restricted' "$SOURCES"

# Start from empty lists so this update fetches the TRIMMED set from scratch
# (the bootstrap update above already pulled the stock set over http, and apt
# would just "Hit" those). The lists are stripped again before packing.
LISTS="$TARGET/var/lib/apt/lists"
rm -rf "${LISTS:?}"/*
echo ">> Verifying the https sources (and the trimmed index set)"
chroot "$TARGET" env DEBIAN_FRONTEND=noninteractive apt-get update
# Prove the trims took: no translation or restricted index was fetched.
# (`! cmd` is exempt from set -e, so test explicitly.)
if ls "$LISTS" | grep -qE '_i18n_Translation-|_restricted_'; then
    echo "apt fetched a translation/restricted index despite the trim:" >&2
    ls "$LISTS" | grep -E '_i18n_Translation-|_restricted_' >&2
    exit 1
fi

# Build and sign the matching AOT APT repository (for repo.vishapp.dev) and
# configure the rootfs to prefer it at Pin-Priority 1000 so `apt upgrade` never
# overwrites AOT-accelerated packages and `-dev` installs stay version-aligned.
if [ -n "$AOT_SNAPSHOT_TAG" ]; then
    REPO_OUT="/out/aot-repo"
    rm -rf "$REPO_OUT"
    mkdir -p "$REPO_OUT/pool"

    mkdir -p "$TARGET/usr/share/keyrings"
    install -m 0644 /build/vish-repo.gpg "$TARGET/usr/share/keyrings/vish-repo.gpg"

    echo ">> Resolving AOT packages and companion -dev packages"
    python3 - "$TARGET" /build/aot-patterns.txt "$WORK/aot-pkgs.txt" "$WORK/repo-pkgs.txt" <<'PY'
import fnmatch, glob, os, posixpath, re, sys

target, patterns_path, aot_out, repo_out = sys.argv[1:5]

patterns = []
with open(patterns_path, encoding="utf-8") as f:
    for line in f:
        s = line.strip()
        if s and not s.startswith("#"):
            patterns.append(s)

# Map installed files -> dpkg package name (strip :arch suffix for apt-get).
file_to_pkg = {}
info_dir = os.path.join(target, "var/lib/dpkg/info")
for list_path in sorted(glob.glob(os.path.join(info_dir, "*.list"))):
    pkg = os.path.basename(list_path)[:-len(".list")]
    pkg_base = pkg.split(":", 1)[0]
    with open(list_path, encoding="utf-8", errors="replace") as f:
        for line in f:
            p = line.strip().lstrip("/")
            if not p:
                continue
            file_to_pkg[p] = pkg_base
            if not p.startswith("usr/"):
                file_to_pkg["usr/" + p] = pkg_base

# Parse /var/lib/dpkg/status for exact version and Source package name.
pkg_ver = {}
pkg_src = {}
status_path = os.path.join(target, "var/lib/dpkg/status")
with open(status_path, encoding="utf-8", errors="replace") as f:
    for stanza in f.read().split("\n\n"):
        pkg = ver = src = None
        for line in stanza.splitlines():
            if line.startswith("Package: "):
                pkg = line[9:].strip()
            elif line.startswith("Version: "):
                ver = line[9:].strip()
            elif line.startswith("Source: "):
                src = line[8:].strip().split()[0]
        if pkg and ver:
            pkg_ver[pkg] = ver
            pkg_src[pkg] = src or pkg

matched_patterns = {p: False for p in patterns}
aot_pkgs = {}
aot_sources = set()

for rel, pkg in file_to_pkg.items():
    hits = [p for p in patterns if fnmatch.fnmatch(rel, p)]
    if not hits:
        continue
    full = os.path.join(target, rel)
    if not os.path.isfile(full) or os.path.islink(full):
        continue
    with open(full, "rb") as ef:
        if ef.read(4) != b"\x7fELF":
            continue
    for p in hits:
        matched_patterns[p] = True
    if pkg not in pkg_ver:
        raise SystemExit(f"ERROR: package {pkg} owning {rel} missing from dpkg status")
    aot_pkgs[pkg] = pkg_ver[pkg]
    aot_sources.add(pkg_src[pkg])

missing = [p for p, ok in matched_patterns.items() if not ok]
if missing:
    raise SystemExit(f"ERROR: unmatched AOT ELF patterns in rootfs: {missing}")

# Collect same-source companion packages (especially -dev and exact-version
# runtime peers like libc-bin, libc6-dev, libssl-dev, libstdc++-*-dev,
# python3.*-dev) from apt's Packages lists so `apt install build-essential`
# resolves against the AOT-pinned versions cleanly.
skip_suffixes = ("-doc", "-dbg", "-dbgsym", "-udeb", "-examples", "-testsuite", "-source", "-locale", "-locales")
repo_pkgs = dict(aot_pkgs)
src_target_vers = {}
for ap, av in aot_pkgs.items():
    src_target_vers.setdefault(pkg_src[ap], set()).add(av)

for list_file in sorted(glob.glob(os.path.join(target, "var/lib/apt/lists/*_Packages"))):
    with open(list_file, encoding="utf-8", errors="replace") as f:
        for stanza in f.read().split("\n\n"):
            pkg = ver = src = deps = None
            for line in stanza.splitlines():
                if line.startswith("Package: "):
                    pkg = line[9:].strip()
                elif line.startswith("Version: "):
                    ver = line[9:].strip()
                elif line.startswith("Source: "):
                    src = line[8:].strip().split()[0]
                elif line.startswith("Depends: "):
                    deps = line[9:]
            if not pkg or not ver:
                continue
            src = src or pkg
            if src not in aot_sources:
                continue
            if pkg in aot_pkgs:
                continue
            if pkg.endswith(skip_suffixes):
                continue
            # Prefer exact installed version (if installed) or exact source version
            # matching the AOT package so we never pick a stale release-pocket -dev
            # when an -updates/-security version is installed.
            if pkg in pkg_ver:
                if ver == pkg_ver[pkg]:
                    repo_pkgs[pkg] = ver
                continue
            include = pkg.endswith("-dev")
            if not include and deps:
                for ap, av in aot_pkgs.items():
                    if f"{ap} (= {av})" in deps:
                        include = True
                        break
            if not include:
                continue
            if ver in src_target_vers.get(src, ()):
                repo_pkgs[pkg] = ver
            elif pkg not in repo_pkgs:
                repo_pkgs[pkg] = ver

with open(aot_out, "w", encoding="utf-8") as f:
    for pkg in sorted(aot_pkgs):
        f.write(f"{pkg}={aot_pkgs[pkg]}\n")

with open(repo_out, "w", encoding="utf-8") as f:
    for pkg in sorted(repo_pkgs):
        f.write(f"{pkg}={repo_pkgs[pkg]}\n")

print(f">> AOT packages: {len(aot_pkgs)}, total mirrored repo packages (with companions/-dev): {len(repo_pkgs)}")
PY

    echo ">> Downloading AOT + companion .deb packages into $REPO_OUT/pool"
    mkdir -p "$TARGET/tmp/aot-repo-pool"
    chmod 1777 "$TARGET/tmp/aot-repo-pool"
    # shellcheck disable=SC2046
    chroot "$TARGET" sh -eu -c 'cd /tmp/aot-repo-pool && apt-get download "$@"' _ $(cat "$WORK/repo-pkgs.txt")
    mv "$TARGET/tmp/aot-repo-pool"/*.deb "$REPO_OUT/pool/"
    rmdir "$TARGET/tmp/aot-repo-pool"

    echo ">> Indexing AOT APT repository"
    CODENAME=$(sed -n 's/^VERSION_CODENAME=//p' "$TARGET/etc/os-release" | head -n 1)
    [ -n "$CODENAME" ] || CODENAME="resolute"
    (
        cd "$REPO_OUT"
        apt-ftparchive packages pool > Packages
        gzip -9c Packages > Packages.gz
        apt-ftparchive \
            -o APT::FTPArchive::Release::Origin="ViSH" \
            -o APT::FTPArchive::Release::Label="ViSH" \
            -o APT::FTPArchive::Release::Codename="$CODENAME" \
            -o APT::FTPArchive::Release::Architectures="${DEB_ARCH}" \
            release . > "$WORK/Release"
        mv "$WORK/Release" Release
    )

    if [ -f /run/secrets/vish-repo-gpg.asc ]; then
        echo ">> Signing Release (InRelease + Release.gpg)"
        GPG_TMP=$(mktemp -d /tmp/vgpg.XXXXXX)
        chmod 700 "$GPG_TMP"
        GNUPGHOME="$GPG_TMP" gpg --batch --import /run/secrets/vish-repo-gpg.asc
        GNUPGHOME="$GPG_TMP" gpg --batch --yes --digest-algo SHA256 \
            --clearsign -o "$REPO_OUT/InRelease" "$REPO_OUT/Release"
        GNUPGHOME="$GPG_TMP" gpg --batch --yes --digest-algo SHA256 \
            -abs -o "$REPO_OUT/Release.gpg" "$REPO_OUT/Release"
        rm -rf "$GPG_TMP"
    else
        echo ">> WARNING: /run/secrets/vish-repo-gpg.asc not mounted; Release left unsigned (local build only)" >&2
    fi

    echo ">> Verifying AOT APT repository with apt-get"
    VERIFY_DIR="$WORK/verify-apt"
    rm -rf "$VERIFY_DIR"
    mkdir -p "$VERIFY_DIR/sources" "$VERIFY_DIR/lists/partial"
    if [ -f "$REPO_OUT/InRelease" ]; then
        cat > "$VERIFY_DIR/sources/vish.sources" <<EOF
Types: deb
URIs: file://${REPO_OUT}
Suites: ./
Architectures: ${DEB_ARCH}
Signed-By: /build/vish-repo.gpg
EOF
    else
        cat > "$VERIFY_DIR/sources/vish.sources" <<EOF
Types: deb
URIs: file://${REPO_OUT}
Suites: ./
Architectures: ${DEB_ARCH}
Trusted: yes
EOF
    fi
    if ! apt-get \
        -o APT::Sandbox::User=root \
        -o Dir::Etc::sourcelist=/dev/null \
        -o Dir::Etc::sourceparts="$VERIFY_DIR/sources" \
        -o Dir::State::lists="$VERIFY_DIR/lists" \
        update > "$VERIFY_DIR/update.log" 2>&1; then
        cat "$VERIFY_DIR/update.log" >&2
        exit 1
    fi
    cat "$VERIFY_DIR/update.log"
    if grep -q "Skipping acquire" "$VERIFY_DIR/update.log"; then
        echo "ERROR: apt-get skipped acquiring Packages from generated AOT repo" >&2
        exit 1
    fi
    FIRST_AOT_PKG=$(head -n 1 "$WORK/aot-pkgs.txt" | cut -d= -f1)
    FIRST_AOT_VER=$(head -n 1 "$WORK/aot-pkgs.txt" | cut -d= -f2-)
    apt-cache \
        -o Dir::Etc::sourcelist=/dev/null \
        -o Dir::Etc::sourceparts="$VERIFY_DIR/sources" \
        -o Dir::State::lists="$VERIFY_DIR/lists" \
        -o Dir::State::status=/dev/null \
        -o Dir::Cache::pkgcache="" \
        -o Dir::Cache::srcpkgcache="" \
        show "${FIRST_AOT_PKG}=${FIRST_AOT_VER}" >/dev/null
    rm -rf "$VERIFY_DIR"

    VISH_REPO_URL="${REPO_BASE_URL}/${UBUNTU_VERSION}/${AOT_SNAPSHOT_TAG}"
    cat > "$TARGET/etc/apt/sources.list.d/vish.sources" <<EOF
Types: deb
URIs: ${VISH_REPO_URL}
Suites: ./
Architectures: ${DEB_ARCH}
Signed-By: /usr/share/keyrings/vish-repo.gpg
EOF
    chmod 0644 "$TARGET/etc/apt/sources.list.d/vish.sources"

    mkdir -p "$TARGET/etc/apt/preferences.d"
    cat > "$TARGET/etc/apt/preferences.d/10-vish" <<'EOF'
Package: *
Pin: release o=ViSH, l=ViSH
Pin-Priority: 1000
EOF
    chmod 0644 "$TARGET/etc/apt/preferences.d/10-vish"

    mkdir -p "$TARGET/.vish"
    cut -d= -f1 "$WORK/aot-pkgs.txt" | LC_ALL=C sort -u > "$TARGET/.vish/locked-packages"
    printf '%s\n' "$AOT_SNAPSHOT_TAG" > "$TARGET/.vish/repo-snapshot"
    chmod 0644 "$TARGET/.vish/locked-packages" "$TARGET/.vish/repo-snapshot"
fi

# Kernel release reported by `uname -r`. The guest kernel reads
# /etc/kernel-osrelease (kernel/uname.c) and only accepts a plain dotted-numeric
# version, so bake the numeric part of the Ubuntu kernel this release ships
# (e.g. linux-image-6.8.0-85-generic -> 6.8.0). Baked at build time on purpose:
# the runtime probe in RootfsPatch's kernel-osrelease.sh would have to pull tens
# of MB of apt indexes. Best-effort; on any failure uname keeps its default.
KREL=$(chroot "$TARGET" apt-cache show linux-image-generic 2>/dev/null \
    | sed -n 's/^Depends: .*linux-image-\([0-9][0-9.]*\)-[0-9].*/\1/p' | head -n 1)
case "$KREL" in
    [0-9]*[!0-9.]*) KREL="" ;;
esac
if [ -n "$KREL" ]; then
    printf '%s\n' "$KREL" > "$TARGET/etc/kernel-osrelease"
    echo ">> /etc/kernel-osrelease = $KREL"
else
    echo ">> WARNING: could not determine the Ubuntu kernel version; leaving uname at its default" >&2
fi

# pid 1: busybox init + a minimal inittab (getty respawn on tty1..tty6).
# busybox-static installs as /bin/busybox; symlink the applet names init(8) and
# the inittab reference. No openrc/systemd equivalent — there are no services.
test -x "$TARGET/bin/busybox"
ln -sf /bin/busybox "$TARGET/sbin/init"
ln -sf /bin/busybox "$TARGET/sbin/getty"
ln -sf /bin/busybox "$TARGET/sbin/reboot"

cat > "$TARGET/etc/inittab" <<'EOF'
# /etc/inittab

::sysinit:/bin/sh /etc/rc.sysinit

# Set up a couple of getty's
tty1::respawn:/sbin/getty 38400 tty1
tty2::respawn:/sbin/getty 38400 tty2
tty3::respawn:/sbin/getty 38400 tty3
tty4::respawn:/sbin/getty 38400 tty4
tty5::respawn:/sbin/getty 38400 tty5
tty6::respawn:/sbin/getty 38400 tty6

# Put a getty on the serial port
#ttyS0::respawn:/sbin/getty -L 115200 ttyS0 vt100

# Stuff to do for the 3-finger salute
::ctrlaltdel:/sbin/reboot
EOF
chmod 0644 "$TARGET/etc/inittab"

# Everything here is best-effort: the host already mounts the pseudo
# filesystems it cares about, so a failing mount must never block boot.
cat > "$TARGET/etc/rc.sysinit" <<'EOF'
#!/bin/sh
[ -e /proc/self ] || mount -t proc proc /proc 2>/dev/null
[ -e /sys/kernel ] || mount -t sysfs sysfs /sys 2>/dev/null
[ -e /dev/pts/ptmx ] || { mkdir -p /dev/pts && mount -t devpts devpts /dev/pts 2>/dev/null; }
exit 0
EOF
chmod 0755 "$TARGET/etc/rc.sysinit"

# Ship default DNS so consumers have working resolution out of the box.
cat > "$TARGET/etc/resolv.conf" <<EOF
nameserver 1.1.1.1
nameserver 8.8.8.8
EOF

# Debian convention: the hostname must resolve or sudo warns on every call.
# The app rewrites both lines when the user changes the hostname.
cat > "$TARGET/etc/hosts" <<EOF
127.0.0.1	localhost
127.0.1.1	localhost
::1	localhost ip6-localhost ip6-loopback
EOF

# Blank every MOTD source Ubuntu ships (static file, dynamic generators, legal).
rm -f "$TARGET/etc/motd" "$TARGET/etc/legal"
: > "$TARGET/etc/motd"
rm -rf "${TARGET:?}/etc/update-motd.d"
mkdir -p "$TARGET/etc/update-motd.d"

# Default environment. Every value here is a guarded fallback — whatever the
# spawner passes in wins. Installed twice: /etc/profile.d for login shells and
# appended to /etc/bash.bashrc for interactive non-login bash.
# TERM/HOME are NOT set here: the app injects them via execve envp and login(1)
# preserves TERM / sets HOME from /etc/passwd, so a rootfs fallback would only
# duplicate them. PATH stays because login resets it (see below).
mkdir -p "$TARGET/etc/profile.d"
cat > "$WORK/default-env.sh" <<'EOF'
export SSL_CERT_FILE="${SSL_CERT_FILE:-/etc/ssl/certs/ca-certificates.crt}"
export EDITOR="${EDITOR:-nano}"
export VISUAL="${VISUAL:-$EDITOR}"
# login(1) strips the inherited PATH and /etc/profile resets it to the standard
# six; re-prepend user-local binary directories afterward.
# Unconditional: installers (pip, uv, bun) create these dirs mid-session, and
# a not-yet-existing PATH entry is harmless.
for _d in "$HOME/.bun/bin" "$HOME/.local/bin"; do
  case ":$PATH:" in
    *":$_d:"*) ;;
    *) PATH="$_d:$PATH" ;;
  esac
done
unset _d
export PATH
EOF
cp "$WORK/default-env.sh" "$TARGET/etc/profile.d/10-default-env.sh"
chmod 0644 "$TARGET/etc/profile.d/10-default-env.sh"

# Interactive bash defaults: history behavior, a couple of aliases, and the
# colored prompt (red for root, green for everyone else). Appended to
# /etc/bash.bashrc so a plain `bash` gets the same environment a login shell
# builds from /etc/profile.d.
{
  echo ''
  echo '# --- ViSH defaults ---'
  cat "$WORK/default-env.sh"
  cat <<'EOF'
HISTCONTROL=ignoreboth
HISTSIZE=1000
HISTFILESIZE=2000
shopt -s histappend
# Persist history incrementally instead of waiting for a normal shell exit.
PROMPT_COMMAND="${PROMPT_COMMAND:+$PROMPT_COMMAND$'\n'}history -a"

alias ll='ls -alh'
alias la='ls -A'

if [ -n "$PS1" ]; then
  if [ "$(id -u)" = 0 ]; then
    PS1='\[\033[01;31m\]\h\[\033[01;34m\] \w \$\[\033[00m\] '
  else
    PS1='\[\033[01;32m\]\u@\h\[\033[01;34m\] \w \$\[\033[00m\] '
  fi
fi
EOF
} >> "$TARGET/etc/bash.bashrc"

# Root's login shell must be bash. The grep makes the build fail loudly if
# upstream ever changes the passwd layout.
sed -i 's#^\(root:.*\):/bin/sh$#\1:/bin/bash#' "$TARGET/etc/passwd"
grep -q '^root:.*:/bin/bash$' "$TARGET/etc/passwd"

# Distro descriptor consumed by the app (root model / GuestDistro detection).
mkdir -p "$TARGET/.vish"
cat > "$TARGET/.vish/rootfs.json" <<EOF
{ "id": "ubuntu", "version": "${UBUNTU_VERSION}", "boot": ["/sbin/init"], "login": ["/bin/login", "-f", "root"] }
EOF
chmod 0644 "$TARGET/.vish/rootfs.json"

# Defensive cleanup — keep the archive small and reproducible.
chroot "$TARGET" apt-get clean
rm -rf \
  "$TARGET/usr/sbin/policy-rc.d" \
  "$TARGET/var/lib/apt/lists/"* \
  "$TARGET/var/cache/apt/"* \
  "$TARGET/var/log/"* \
  "$TARGET/tmp/"* \
  "$TARGET/root/.bash_history" \
  "$TARGET/root/.wget-hsts" 2>/dev/null || true
mkdir -p "$TARGET/var/lib/apt/lists/partial" "$TARGET/var/cache/apt/archives/partial"

# Empty the dynamic mountpoints but keep the directories.
for d in proc sys dev; do
  rm -rf "${TARGET:?}/$d"
  mkdir -p "$TARGET/$d"
done

echo ">> Packing $OUT_NAME and $OUT_NAME_ZSTD"
cd "$TARGET"
TAR_TMP="$WORK/rootfs.tar"
tar --numeric-owner --owner=0 --group=0 -cf "$TAR_TMP" .
gzip -9 -c "$TAR_TMP" > "/out/$OUT_NAME"
zstd -19 --long -T0 -q -o "/out/$OUT_NAME_ZSTD" "$TAR_TMP"
rm -f "$TAR_TMP"

ls -lah "/out/$OUT_NAME" "/out/$OUT_NAME_ZSTD"
