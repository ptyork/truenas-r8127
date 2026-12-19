#!/bin/bash
# make-buildroot.sh: make buildroot/ next to this script, the Debian root
# filesystem r8127-driver.sh builds the driver in. Run it on TrueNAS, as root,
# from this folder:
#
#   ./make-buildroot.sh
#
# The Debian release is TrueNAS's own (/etc/debian_version) and the gcc is the
# one the kernel was built with (/proc/version). It downloads the same root
# filesystem as Docker's official Debian image, checks it against its published
# checksum, and installs gcc and the rest into it with systemd-nspawn. Run it
# again after a TrueNAS release on a new Debian base: it replaces buildroot/
# only once the new one is complete.
set -euo pipefail

DIR=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
OUT=$DIR/buildroot
ROOTFS_URL=https://raw.githubusercontent.com/debuerreotype/docker-debian-artifacts/dist-amd64

die() { echo "ERROR: $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "run as root (sudo -i first)"

debian=$(cut -d. -f1 /etc/debian_version)
case $debian in
    12) suite=bookworm ;;
    13) suite=trixie ;;
    14) suite=forky ;;
    *) die "unknown Debian release $(cat /etc/debian_version)" ;;
esac
gcc=$(sed -n 's/.*(gcc (\([^)]*\)) \([0-9][0-9]*\)\..*/\2/p' /proc/version)
[ -n "$gcc" ] || die "cannot read the kernel's gcc from /proc/version"
echo "Debian $suite, gcc $gcc"

new=$(mktemp -d "$DIR/buildroot.new.XXXXXX")
trap 'rm -rf "$new"' EXIT

echo "downloading Debian $suite"
curl -fsSL "$ROOTFS_URL/$suite/oci/blobs/rootfs.tar.gz" -o "$new/rootfs.tar.gz"
want=$(curl -fsSL "$ROOTFS_URL/$suite/oci/blobs/image-manifest.json" |
    jq -r '.layers[0].digest' | sed 's/^sha256://')
echo "$want  $new/rootfs.tar.gz" | sha256sum -c --quiet - ||
    die "the download does not match its checksum"
mkdir "$new/root"
tar -xzf "$new/rootfs.tar.gz" -C "$new/root"
rm -f "$new/rootfs.tar.gz"

echo "installing gcc-$gcc, make, bc, libelf and libssl"
systemd-nspawn -q --register=no --pipe --resolv-conf=copy-host -D "$new/root" \
    sh -c "export DEBIAN_FRONTEND=noninteractive &&
        apt-get update -qq &&
        apt-get install -y -qq --no-install-recommends gcc-$gcc make bc libelf-dev libssl-dev >/dev/null &&
        apt-get clean && rm -rf /var/lib/apt/lists/*"

[ -x "$new/root/usr/bin/gcc-$gcc" ] && [ -x "$new/root/usr/bin/make" ] ||
    die "gcc-$gcc or make missing from the new buildroot"
[ -e "$OUT" ] && mv "$OUT" "$new/old"
mv "$new/root" "$OUT" || { [ -e "$new/old" ] && mv "$new/old" "$OUT"; die "cannot move the new buildroot into place"; }
echo "made $OUT ($(du -sh --apparent-size "$OUT" | cut -f1))"
