#!/bin/bash
# r8127-driver.sh: load Realtek's out-of-tree r8127 driver for the RTL8127
# 10 GbE card on TrueNAS, building it first when the running kernel has no
# module yet (the first boot, and after every TrueNAS update).
#
# Boot task (r8127-driver.sh --install sets it up): System > Advanced >
# Init/Shutdown Scripts, type Command, when Pre Init, timeout 900:
#   bash /mnt/<pool>/r8127/r8127-driver.sh
#
# TrueNAS's own r8169 binds the card first but gets no link on its SFP port.
# This takes the card from r8169, loads r8127, and has TrueNAS apply its network
# settings again so they reach the card.
#
#   r8127-driver.sh              the same as at boot
#   r8127-driver.sh --build      only build the module for this kernel, if missing
#   r8127-driver.sh --install    make (or point) the boot task at this script
#   r8127-driver.sh --uninstall  remove the boot task
#
# Layout of the directory this script sits in (see README.md):
#   src/                the driver source (openwrt/rtl8127)
#   buildroot/          Debian rootfs with gcc-<major>, make, libelf, bc
#   modules/            r8127-<kernel>.ko, the newest few kept
#   r8127-boot.log      what every run did
#
# It never fails the boot: every error is logged and it exits 0. If the build
# or the load fails, r8169 keeps the card (without a link).

set -u
DIR=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)
SRC=$DIR/src
BUILDROOT=$DIR/buildroot
MODULES=$DIR/modules
LOG=$DIR/r8127-boot.log
KEEP=3                      # modules kept in modules/

K=$(uname -r)
KO=$MODULES/r8127-$K.ko
declare -A NAME            # cards taken from r8169: PCI address -> interface
IDS=                        # PCI IDs the module supports, from card_ids

log() {
    printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG"
    logger -t r8127-boot -- "$*"
    printf '%s\n' "$*" >&2
}

fail() {
    log "ERROR: $*; r8127 not loaded"
    exit 0
}

lock() {
    exec 9>"$DIR/.lock"
    flock -n 9 || { log "another run holds $DIR/.lock; skipping"; exit 0; }
}

card_ids() {        # the PCI IDs the module supports, as the kernel matches them
    IDS=$(modinfo -F alias "$KO" 2>/dev/null |
        sed -n 's/^pci:v0000\(....\)d0000\(....\).*/0x\1:0x\2/p' | tr 'A-F' 'a-f' | tr '\n' ' ')
    [ -n "$IDS" ] || fail "no PCI IDs in $KO"
}

is_card() {         # PCI device directory
    [[ " $IDS" == *" $(cat "$1/vendor" 2>/dev/null):$(cat "$1/device" 2>/dev/null) "* ]]
}

loaded() { lsmod | grep -q '^r8127 '; }

# --- build when this kernel has no module yet ------------------------------
build() {
    local hdr kgcc rgcc work rc vm
    hdr=$(readlink -f "/lib/modules/$K/build") ||
        fail "no headers link /lib/modules/$K/build"
    [ "$(cat "$hdr/include/config/kernel.release" 2>/dev/null)" = "$K" ] ||
        fail "headers in $hdr are not for $K"
    [ -d "$SRC" ] || fail "no source in $SRC"
    [ -x "$BUILDROOT/usr/bin/make" ] || fail "no buildroot in $BUILDROOT (run make-buildroot.sh)"

    # The kernel's compiler, e.g. "gcc (Debian 14.2.0-19) 14.2.0" -> 14.
    kgcc=$(sed -n 's/.*(gcc (\([^)]*\)) \([0-9][0-9]*\)\..*/\2/p' /proc/version)
    [ -n "$kgcc" ] || fail "cannot read the kernel's gcc from /proc/version"
    [ -x "$BUILDROOT/usr/bin/gcc-$kgcc" ] ||
        fail "kernel built with gcc $kgcc; buildroot has no gcc-$kgcc (run make-buildroot.sh again)"
    rgcc=$("$BUILDROOT/usr/bin/gcc-$kgcc" -dumpfullversion 2>/dev/null ||
        chroot "$BUILDROOT" gcc-"$kgcc" -dumpfullversion 2>/dev/null)
    log "building: headers $hdr, gcc-$kgcc ($rgcc) in buildroot"

    work=$(mktemp -d "$DIR/work.XXXXXX") || fail "mktemp failed"
    cp -a "$SRC/." "$work/" || { rm -rf "$work"; fail "copying source failed"; }
    rm -rf "$work/.git"

    timeout 900 systemd-nspawn -q --register=no --private-network --pipe \
        --as-pid2 -D "$BUILDROOT" \
        --bind-ro="$hdr:/hdr" --bind="$work:/w" --chdir=/w \
        make -C /hdr M=/w CC="gcc-$kgcc" KCFLAGS=-fdiagnostics-color=never \
        modules >"$work/build.log" 2>&1
    rc=$?
    if [ $rc -ne 0 ] || [ ! -f "$work/r8127.ko" ]; then
        tail -n 20 "$work/build.log" >>"$LOG"
        rm -rf "$work"
        fail "build failed (exit $rc), last lines above"
    fi

    vm=$(modinfo -F vermagic "$work/r8127.ko" | awk '{print $1}')
    if [ "$vm" != "$K" ]; then
        rm -rf "$work"
        fail "built module is for '$vm', not $K"
    fi
    mkdir -p "$MODULES"
    install -m 0644 "$work/r8127.ko" "$KO.new" && mv -f "$KO.new" "$KO"
    rm -rf "$work"
    log "built $KO ($(modinfo -F version "$KO"))"

    # Keep the newest $KEEP modules.
    ls -1t "$MODULES"/r8127-*.ko 2>/dev/null | tail -n +$((KEEP + 1)) |
        while read -r old; do rm -f "$old" && log "removed old $old"; done
}

prepare() {         # a module for this kernel, built if missing
    [ -f "$KO" ] || build
    [ "$(modinfo -F vermagic "$KO" | awk '{print $1}')" = "$K" ] ||
        fail "$KO does not match $K"
    card_ids
}

wait_netif() {      # TrueNAS's own boot-time network setup makes this file
    for _ in $(seq 130); do [ -e /run/middleware/ix-netif-complete ] && return; sleep 1; done
    log "TrueNAS's network setup not finished after 130 s; going on"
}

take_cards() {      # unbind the cards from r8169, noting each interface
    local dev ifc m pci
    for dev in /sys/bus/pci/drivers/r8169/*:*; do
        is_card "$dev" || continue
        ifc=$(ls "$dev/net" | head -n 1)
        m=
        [ -e "$dev/net/$ifc/master" ] && m=$(basename "$(readlink -f "$dev/net/$ifc/master")")
        pci=$(basename "$dev")
        if echo "$pci" >/sys/bus/pci/drivers/r8169/unbind; then
            NAME[$pci]=$ifc
            log "took $pci ($ifc${m:+, in $m}) from r8169"
        fi
    done
}

load() {            # on failure, give the cards back to r8169
    local pci
    if insmod "$KO" 2>>"$LOG"; then
        log "loaded $KO"
        return 0
    fi
    log "ERROR: insmod $KO failed; giving the card back to r8169"
    for pci in "${!NAME[@]}"; do echo "$pci" >/sys/bus/pci/drivers/r8169/bind; done
    return 1
}

sync_network() {    # TrueNAS applies its network settings again
    midclt call interface.sync >/dev/null 2>&1 && log "interface.sync done" ||
        log "interface.sync failed"
}

# Wait for each card's interface and link (up to 15 s each). The link only
# comes up once the interface is up, so bring it up here.
link_check() {
    local dev ifc name
    [ -n "$IDS" ] || card_ids
    for dev in /sys/bus/pci/devices/*; do
        is_card "$dev" || continue
        for _ in $(seq 15); do [ -d "$dev/net" ] && break; sleep 1; done
        for ifc in "$dev"/net/*; do
            [ -e "$ifc" ] || { log "$(basename "$dev"): no interface appeared"; continue; }
            name=$(basename "$ifc")
            ip link set "$name" up 2>/dev/null
            for _ in $(seq 15); do [ "$(cat "$ifc/carrier" 2>/dev/null)" = 1 ] && break; sleep 1; done
            if [ "$(cat "$ifc/carrier" 2>/dev/null)" = 1 ]; then
                log "$(basename "$dev"): $name link up at $(cat "$ifc/speed") Mb/s, driver $(basename "$(readlink -f "$dev/driver")")"
            else
                log "$(basename "$dev"): $name has no link after 15 s (cable? switch port?)"
            fi
        done
    done
}

# --- the boot task, through TrueNAS's API (as in the web UI) ----------------
TASK_MATCH='r8127-driver\.sh'   # tasks that are ours, by their command

task_ids() {        # ids of the Init/Shutdown tasks that run this script
    local tasks
    tasks=$(midclt call initshutdownscript.query) || return 1
    echo "$tasks" | jq -r --arg m "$TASK_MATCH" '.[] | select(.command | test($m)) | .id'
}

install_task() {    # the script the boot task should run
    local cmd="bash $1" ids id task
    [ "$(id -u)" = 0 ] || { echo "ERROR: run as root (sudo -i first)" >&2; exit 1; }
    task=$(jq -nc --arg c "$cmd" '{type: "COMMAND", command: $c, when: "PREINIT",
        timeout: 900, enabled: true, comment: "r8127 driver (truenas-r8127)"}')
    ids=$(task_ids) || { echo "ERROR: cannot read TrueNAS's Init/Shutdown tasks" >&2; exit 1; }
    id=$(echo "$ids" | head -n 1)
    if [ -n "$id" ]; then
        midclt call initshutdownscript.update "$id" "$task" >/dev/null || exit 1
        echo "Updated boot task $id: $cmd (Pre Init, timeout 900)"
    else
        id=$(midclt call initshutdownscript.create "$task" | jq -r .id) || exit 1
        echo "Created boot task $id: $cmd (Pre Init, timeout 900)"
    fi
    [ "$(echo "$ids" | grep -c .)" -le 1 ] ||
        echo "More than one task runs this script: $(echo "$ids" | paste -sd' '). Remove the others."
    echo "It is in System > Advanced > Init/Shutdown Scripts, and runs at the next boot."
}

uninstall_task() {
    local ids id
    [ "$(id -u)" = 0 ] || { echo "ERROR: run as root (sudo -i first)" >&2; exit 1; }
    ids=$(task_ids) || { echo "ERROR: cannot read TrueNAS's Init/Shutdown tasks" >&2; exit 1; }
    [ -n "$ids" ] || { echo "No boot task runs this script."; exit 0; }
    for id in $ids; do
        midclt call initshutdownscript.delete "$id" >/dev/null && echo "Removed boot task $id."
    done
    echo "The driver stays loaded until the next boot, which leaves the card to r8169."
}

driver_main() {
    case "${1:-}" in
        --install) install_task "$DIR/r8127-driver.sh"; exit 0 ;;
        --uninstall) uninstall_task; exit 0 ;;
    esac
    lock
    log "start: kernel $K"
    if [ "${1:-}" = --build ]; then
        if [ -f "$KO" ]; then log "$KO is already built"; else build; fi
    elif loaded; then
        log "r8127 already loaded ($(cat /sys/module/r8127/version 2>/dev/null || echo ?)); nothing to do"
    else
        prepare
        wait_netif
        take_cards
        load
        sync_network
        link_check
    fi
    log "done"
    exit 0
}

driver_main "$@"
