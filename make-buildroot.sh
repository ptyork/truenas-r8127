#!/bin/bash
# make-buildroot.sh: keep a buildroot ready for the TrueNAS that boots next.
# A buildroot is the Debian root filesystem r8127-driver.sh builds the driver
# in, one per Debian release: buildroot/<release>/. Run it on TrueNAS, as root,
# from this folder:
#
#   ./make-buildroot.sh
#
# r8127-driver.sh --install also makes it a Shutdown task, so it runs before
# every reboot, while the network still works.
#
# It looks at the boot environment that boots next: the running one, or a
# TrueNAS update that is installed but not booted yet. It reads that system's
# Debian release (/etc/debian_version) and the gcc its kernel was built with
# (from its kernel headers). If buildroot/<release>/ has that gcc, it exits.
# Otherwise it downloads the root filesystem of Docker's official Debian image
# from Docker Hub's registry API (no Docker needed), checks it against its
# sha256 digest, installs gcc and the rest into it with systemd-nspawn, and
# keeps the buildroots of the two newest Debian releases.
set -euo pipefail

DIR=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
LOG=$DIR/r8127-boot.log
REGISTRY=https://registry-1.docker.io/v2/library/debian   # Docker's official Debian image
AUTH='https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/debian:pull'
KEEP=2                      # Debian releases kept in buildroot/

say() {
    printf '%s\n' "$*"
    printf '%s buildroot: %s\n' "$(date '+%F %T')" "$*" >>"$LOG"
    logger -t r8127-boot -- "buildroot: $*"
}
die() { say "ERROR: $*"; exit 1; }

[ "$(id -u)" = 0 ] || { echo "ERROR: run as root (sudo -i first)" >&2; exit 1; }

mnt='' new=''
# shellcheck disable=SC2329 # run by the trap
cleanup() {         # no set -e here: every step runs, whatever fails
    if [ -n "$mnt" ]; then
        umount -R "$mnt" 2>/dev/null || true
        rmdir "$mnt" 2>/dev/null || true
    fi
    if [ -n "$new" ]; then rm -rf "$new" || true; fi
    return 0
}
trap cleanup EXIT

release() { cut -d. -f1 "$1/etc/debian_version" 2>/dev/null || true; }
suite_of() {
    case $1 in
        12) echo bookworm ;;
        13) echo trixie ;;
        14) echo forky ;;
        15) echo duke ;;
        *) return 1 ;;
    esac
}

# Before there was one buildroot per release, buildroot/ was the buildroot.
if [ -x "$DIR/buildroot/usr/bin/make" ]; then
    s=$(suite_of "$(release "$DIR/buildroot")") || die "unknown Debian release in buildroot/"
    mv "$DIR/buildroot" "$DIR/buildroot.moving" && mkdir "$DIR/buildroot" &&
        mv "$DIR/buildroot.moving" "$DIR/buildroot/$s"
    say "moved the old buildroot to buildroot/$s"
fi

# The boot environment that boots next: a newly installed TrueNAS update is
# activated but not active. Read it from its datasets, mounted read-only.
root=/
be=$(midclt call boot.environment.query 2>/dev/null |
    jq -r '.[] | select(.activated and (.active | not)) | .dataset') || be=
if [ -n "$be" ]; then
    mnt=$(mktemp -d /tmp/r8127-be.XXXXXX)
    # The root has a legacy mountpoint; etc and usr have their own (zfsutil).
    mount -t zfs -o ro "$be" "$mnt" || die "cannot mount $be"
    for d in etc usr; do
        mount -t zfs -o ro,zfsutil "$be/$d" "$mnt/$d" || die "cannot mount $be/$d"
    done
    root=$mnt
    say "next boot is $be"
fi

suite=$(suite_of "$(release "$root")") ||
    die "unknown Debian release '$(cat "$root/etc/debian_version")'"

# The gcc major version of each kernel's headers, from the compiler they record,
# e.g. CONFIG_CC_VERSION_TEXT=gcc (Debian 14.2.0-19) 14.2.0 -> 14.
gccs=$(for b in "$root"/usr/lib/modules/*/build; do
    sed -n 's/^CONFIG_CC_VERSION_TEXT=gcc ([^)]*) \([0-9][0-9]*\)\..*/\1/p' \
        "$root$(readlink "$b")/include/config/auto.conf" 2>/dev/null || true
done | sort -u | tr '\n' ' ')
gccs=${gccs% }
[ -n "$gccs" ] || die "cannot read the kernel's gcc from the kernel headers in $root"

out=$DIR/buildroot/$suite
fits=yes
[ -x "$out/usr/bin/make" ] || fits=
for g in $gccs; do [ -x "$out/usr/bin/gcc-$g" ] || fits=; done
if [ -n "$fits" ]; then
    say "buildroot/$suite has gcc $gccs; nothing to do"
    exit 0
fi

say "making buildroot/$suite: Debian $suite, gcc $gccs"
mkdir -p "$DIR/buildroot"
new=$(mktemp -d "$DIR/buildroot.new.XXXXXX")
# Docker Hub's registry API (the OCI distribution standard): an anonymous token,
# then debian:<suite>'s list of platforms, its amd64 manifest, and that
# manifest's one layer, which is the root filesystem.
token=$(curl -fsSL --connect-timeout 20 "$AUTH" | jq -r '.token // empty') ||
    die "cannot reach Docker Hub"
[ -n "$token" ] || die "Docker Hub gave no token"
hub() {             # GET a registry path; the rest are the Accept types
    local path=$1 accept=()
    shift
    for t in "$@"; do accept+=(-H "Accept: $t"); done
    curl -fsSL --connect-timeout 20 -H "Authorization: Bearer $token" "${accept[@]}" "$REGISTRY/$path"
}
manifest=$(hub "manifests/$suite" application/vnd.oci.image.index.v1+json \
    application/vnd.docker.distribution.manifest.list.v2+json |
    jq -r '[.manifests[] | select(.platform.os == "linux" and .platform.architecture == "amd64")][0].digest // empty') ||
    die "cannot read debian:$suite from Docker Hub"
[ -n "$manifest" ] || die "Docker Hub has no amd64 debian:$suite"
layer=$(hub "manifests/$manifest" application/vnd.oci.image.manifest.v1+json \
    application/vnd.docker.distribution.manifest.v2+json |
    jq -r 'if (.layers | length) == 1 then .layers[0].digest else empty end') ||
    die "cannot read debian:$suite's amd64 manifest"
case $layer in sha256:*) ;; *) die "debian:$suite is not the one-layer image expected" ;; esac
hub "blobs/$layer" >"$new/rootfs.tar.gz" || die "downloading Debian $suite failed"
echo "${layer#sha256:}  $new/rootfs.tar.gz" | sha256sum -c --quiet - ||
    die "the download does not match its digest"
mkdir "$new/root"
tar -xzf "$new/rootfs.tar.gz" -C "$new/root"
rm -f "$new/rootfs.tar.gz"

pkgs=$(for g in $gccs; do printf 'gcc-%s ' "$g"; done)
say "installing ${pkgs% }, make, bc, libelf and libssl"
# --keep-unit: as a Shutdown task, systemd refuses to start the new unit
# nspawn would otherwise run the container in.
systemd-nspawn -q --register=no --keep-unit --pipe --resolv-conf=copy-host -D "$new/root" \
    sh -c "export DEBIAN_FRONTEND=noninteractive &&
        apt-get update -qq &&
        apt-get install -y -qq --no-install-recommends $pkgs make bc libelf-dev libssl-dev >/dev/null &&
        apt-get clean && rm -rf /var/lib/apt/lists/*" ||
    die "installing the build tools failed"

[ -x "$new/root/usr/bin/make" ] || die "make missing from the new buildroot"
for g in $gccs; do [ -x "$new/root/usr/bin/gcc-$g" ] || die "gcc-$g missing from the new buildroot"; done
[ -e "$out" ] && mv "$out" "$new/old"
mv "$new/root" "$out" || { [ -e "$new/old" ] && mv "$new/old" "$out"; die "cannot move the new buildroot into place"; }
say "made buildroot/$suite ($(du -sh --apparent-size "$out" | cut -f1))"

# Keep the buildroots of the newest $KEEP Debian releases, and always the
# running system's and the next boot's.
running=$(release /)
target=$(release "$out")
for b in "$DIR"/buildroot/*/; do
    r=$(release "$b")
    if [ -n "$r" ]; then echo "$r ${b%/}"; fi
done | sort -rn | tail -n +$((KEEP + 1)) | while read -r r b; do
    if [ "$r" = "$running" ] || [ "$r" = "$target" ]; then continue; fi
    rm -rf "$b" && say "removed buildroot/$(basename "$b") (Debian $r)"
done
exit 0
