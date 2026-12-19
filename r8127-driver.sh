#!/bin/bash
# r8127-driver.sh: load Realtek's out-of-tree r8127 driver for the RTL8127
# 10 GbE card on TrueNAS, building it first when the running kernel has no
# module yet (the first boot, and after every TrueNAS update).
#
# Boot task (r8127-driver.sh --install sets it up): System > Advanced >
# Init/Shutdown Scripts, type Command, when Pre Init, timeout 300:
#   bash /mnt/<pool>/r8127/r8127-driver.sh
# --install also adds make-buildroot.sh as a Shutdown task, which makes sure a
# buildroot fits the TrueNAS that boots next.
#
# TrueNAS's own r8169 binds the card first but gets no link on its SFP port.
# This takes the card from r8169, loads r8127, and has TrueNAS apply its network
# settings again so they reach the card.
#
#   r8127-driver.sh                    the same as at boot
#   r8127-driver.sh --build            only build the module for this kernel, if
#                                      missing (cloning the driver source first)
#   r8127-driver.sh --versions         list the driver versions
#   r8127-driver.sh --update [VERSION] switch to that driver version (default:
#                                      the newest) and build it
#   r8127-driver.sh --install          add (or update) the boot and shutdown tasks
#   r8127-driver.sh --uninstall        remove them
#
# After --update, the next boot tries the new driver once. If it fails to load,
# gets no link, or the boot never finishes, the boot task goes back to the
# previous driver, with no network needed.
#
# Layout of the directory this script sits in (see README.md):
#   src/                the driver source, a full git clone of openwrt/rtl8127
#                       (one tag per Realtek release)
#   buildroot/<release>/  Debian rootfs with gcc-<major>, make, libelf, bc
#   modules/            r8127-<kernel>.ko, the newest few kept
#   modules/prev/       the previous driver's module, until the new one works
#   .previous           the previous driver (commit and version), likewise
#   .trying             set while a boot tries the new driver
#   r8127-boot.log      what every run did
#
# It never fails the boot: every error is logged and it exits 0. If the build
# or the load fails, r8169 keeps the card (without a link).

set -u
DIR=$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)
SRC=$DIR/src
SRC_URL=https://github.com/openwrt/rtl8127.git   # OpenWrt's copy of Realtek's releases
BUILDROOT=                  # the buildroot for this Debian release, from find_buildroot
MODULES=$DIR/modules
LOG=$DIR/r8127-boot.log
KEEP=3                      # modules kept in modules/

K=$(uname -r)
KO=$MODULES/r8127-$K.ko
PREV_KO=$MODULES/prev/r8127-$K.ko
PREVIOUS=$DIR/.previous
TRYING=$DIR/.trying
declare -A NAME            # cards taken from r8169: PCI address -> interface
IDS=                        # PCI IDs the module supports, from card_ids

log() {
    printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$LOG"
    logger -t r8127-boot -- "$*"
    printf '%s\n' "$*" >&2
}

fail() {
    log "ERROR: $*; ${FAIL_NOTE:-r8127 not loaded}"
    exit 0
}

stop() {            # a failed --build or --update step that changed nothing
    log "ERROR: $*; nothing changed"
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

find_buildroot() {  # the buildroot for this system's Debian release
    local rel br
    rel=$(cut -d. -f1 /etc/debian_version)
    # buildroot/ itself: the layout before one per release
    for br in "$DIR"/buildroot/*/ "$DIR"/buildroot/; do
        if [ "$(cut -d. -f1 "$br/etc/debian_version" 2>/dev/null)" = "$rel" ] &&
            [ -x "$br/usr/bin/make" ]; then
            BUILDROOT=${br%/}
            return 0
        fi
    done
    fail "no buildroot for Debian $rel in $DIR/buildroot (run make-buildroot.sh)"
}

# --- the driver source, only ever fetched by hand (--build, --update) --------
src_version() {     # e.g. 11.017.02, from the source itself
    sed -n 's/^#define RTL8127_VERSION "\([^"]*\)".*/\1/p' "$SRC/r8127.h" 2>/dev/null
}

# Git on src/ even if another user owns it (cloned without sudo -i, say): git
# refuses that as "dubious ownership" otherwise, the boot task's rollback too.
gsrc() { git -c safe.directory="$SRC" -C "$SRC" "$@"; }

newest_tag() { gsrc tag --sort=-v:refname | head -n 1; }

clone_source() {    # a full clone in src/ at version $1 (default: the newest);
    local new ver   # the old src/ goes only once the new one is in place
    new=$(mktemp -d "$DIR/src.new.XXXXXX") || stop "mktemp failed"
    if ! git clone -q "$SRC_URL" "$new/src" 2>>"$LOG"; then
        rm -rf "$new"
        stop "cloning $SRC_URL failed"
    fi
    ver=${1:-}
    if [ -z "$ver" ] || ! git -C "$new/src" rev-parse -q --verify "refs/tags/$ver^{commit}" >/dev/null; then
        ver=$(git -C "$new/src" tag --sort=-v:refname | head -n 1)
    fi
    git -C "$new/src" checkout -q "refs/tags/$ver" 2>>"$LOG" || { rm -rf "$new"; stop "cannot check out $ver"; }
    [ -e "$SRC" ] && mv "$SRC" "$new/old"
    mv "$new/src" "$SRC" || { [ -e "$new/old" ] && mv "$new/old" "$SRC"; stop "cannot move the new source into place"; }
    rm -rf "$new"
    log "cloned $SRC_URL: driver $(src_version)"
}

ensure_full() {     # src/ as a full clone, so every version is here offline;
    # $1: the version src/ holds now, kept when src/ has to be cloned again.
    # Only src/'s own clone: without src/.git, git would find this folder's.
    if [ ! -e "$SRC/.git" ]; then
        log "no git clone in $SRC; cloning the source again"
        clone_source "$1"
    elif [ "$(gsrc rev-parse --is-shallow-repository)" = true ] &&
        ! gsrc fetch -q --unshallow --tags origin 2>>"$LOG"; then
        log "cannot fetch the full history in $SRC; cloning the source again"
        clone_source "$1"
    fi
}

versions() {
    local head newest tag date note
    [ -d "$SRC" ] || { echo "No driver source yet: run ./r8127-driver.sh --build"; return; }
    ensure_full "$(src_version)"
    gsrc fetch -q --tags --force origin 2>>"$LOG" ||
        echo "(cannot reach $SRC_URL; these are the versions already here)"
    head=$(gsrc rev-parse HEAD)
    newest=$(newest_tag)
    gsrc for-each-ref --sort=-v:refname --format='%(refname:short) %(authordate:short)' refs/tags |
        while read -r tag date; do
            note=
            [ "$tag" = "$newest" ] && note=newest
            [ "$(gsrc rev-parse "$tag^{commit}")" = "$head" ] && note="${note:+$note, }in use"
            printf '%-10s %s%s\n' "$tag" "$date" "${note:+ ($note)}"
        done
    [ -f "$PREVIOUS" ] && echo "Not yet tried at boot: if it fails there, the boot goes back to $(cut -d' ' -f2 "$PREVIOUS")."
}

forget_previous() { rm -rf "$MODULES/prev" "$PREVIOUS" "$TRYING"; }

update() {          # switch src/ to version $1 (default: the newest) and build it
    local want=${1:-} old cur target fresh=
    ensure_full "$(src_version)"
    if ! gsrc fetch -q --tags --force origin 2>>"$LOG"; then
        # Offline: a named version already in src/ still works.
        [ -n "$want" ] && gsrc rev-parse -q --verify "refs/tags/$want^{commit}" >/dev/null ||
            stop "cannot fetch the driver versions from $SRC_URL"
        log "cannot reach $SRC_URL; using $want from $SRC"
    fi
    [ -n "$want" ] || want=$(newest_tag)
    target=$(gsrc rev-parse -q --verify "refs/tags/$want^{commit}") ||
        stop "there is no driver version $want (see --versions)"
    cur=$(gsrc rev-parse HEAD)
    old=$(src_version)
    if [ "$target" = "$cur" ]; then
        if [ -f "$KO" ]; then
            log "driver $want is already in use; nothing to do"
        else
            log "driver $want is in use; building it for this kernel"
            build
        fi
        return
    fi

    # The driver in use stays the one to go back to until a boot proves the new
    # one: its commit, and its module for this kernel.
    if [ ! -f "$PREVIOUS" ]; then
        mkdir -p "$MODULES/prev"
        [ -f "$KO" ] && cp -p "$KO" "$PREV_KO"
        echo "$cur $old" >"$PREVIOUS"
        fresh=yes
    fi
    # The old modules wait aside until the new one builds.
    rm -rf "$MODULES/old" && mkdir -p "$MODULES/old"
    mv "$MODULES"/r8127-*.ko "$MODULES/old/" 2>/dev/null
    if gsrc checkout -q "$target" 2>>"$LOG" &&
        (FAIL_NOTE="going back to driver $old"; build) && [ -f "$KO" ]; then
        rm -rf "$MODULES/old"
        if [ "$(cut -d' ' -f1 "$PREVIOUS")" = "$target" ]; then
            forget_previous
            log "back to driver $want"
        else
            log "driver $old -> $want; the next boot tries it, and goes back to $(cut -d' ' -f2 "$PREVIOUS") if it fails"
        fi
    else
        gsrc checkout -q "$cur" 2>>"$LOG"
        rm -f "$MODULES"/r8127-*.ko
        mv "$MODULES"/old/r8127-*.ko "$MODULES/" 2>/dev/null
        rm -rf "$MODULES/old"
        [ -n "$fresh" ] && forget_previous
        log "driver $want did not build; still on driver $old"
    fi
}

# --- build when this kernel has no module yet ------------------------------
build() {
    local hdr kgcc rgcc work rc vm
    hdr=$(readlink -f "/lib/modules/$K/build") ||
        fail "no headers link /lib/modules/$K/build"
    [ "$(cat "$hdr/include/config/kernel.release" 2>/dev/null)" = "$K" ] ||
        fail "headers in $hdr are not for $K"
    [ -d "$SRC" ] || fail "no source in $SRC (run r8127-driver.sh --build)"
    find_buildroot

    # The kernel's compiler, e.g. "gcc (Debian 14.2.0-19) 14.2.0" -> 14.
    kgcc=$(sed -n 's/.*(gcc (\([^)]*\)) \([0-9][0-9]*\)\..*/\2/p' /proc/version)
    [ -n "$kgcc" ] || fail "cannot read the kernel's gcc from /proc/version"
    [ -x "$BUILDROOT/usr/bin/gcc-$kgcc" ] ||
        fail "kernel built with gcc $kgcc; buildroot has no gcc-$kgcc (run make-buildroot.sh again)"
    rgcc=$("$BUILDROOT/usr/bin/gcc-$kgcc" -dumpfullversion 2>/dev/null ||
        chroot "$BUILDROOT" gcc-"$kgcc" -dumpfullversion 2>/dev/null)
    log "building: headers $hdr, gcc-$kgcc ($rgcc) in $BUILDROOT"

    work=$(mktemp -d "$DIR/work.XXXXXX") || fail "mktemp failed"
    cp -a "$SRC/." "$work/" || { rm -rf "$work"; fail "copying source failed"; }
    rm -rf "$work/.git"

    timeout 240 systemd-nspawn -q --register=no --private-network --pipe \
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

load() {            # module $1 (default: $KO); on failure, give the cards back to r8169
    local ko=${1:-$KO} pci
    if insmod "$ko" 2>>"$LOG"; then
        log "loaded $ko"
        return 0
    fi
    log "ERROR: insmod $ko failed; giving the card back to r8169"
    for pci in "${!NAME[@]}"; do echo "$pci" >/sys/bus/pci/drivers/r8169/bind; done
    return 1
}

sync_network() {    # TrueNAS applies its network settings again
    midclt call interface.sync >/dev/null 2>&1 && log "interface.sync done" ||
        log "interface.sync failed"
}

# Wait for each card's interface and link (up to 15 s each). The link only
# comes up once the interface is up, so bring it up here.
# Passes if at least one port has a link (others may just have no cable), and
# fails if none has, or if a card gets no interface at all.
link_check() {
    local dev ifc name ports=0 links=0 rc=0
    [ -n "$IDS" ] || card_ids
    for dev in /sys/bus/pci/devices/*; do
        is_card "$dev" || continue
        for _ in $(seq 15); do [ -d "$dev/net" ] && break; sleep 1; done
        for ifc in "$dev"/net/*; do
            [ -e "$ifc" ] || { log "$(basename "$dev"): no interface appeared"; rc=1; continue; }
            name=$(basename "$ifc")
            ports=$((ports + 1))
            ip link set "$name" up 2>/dev/null
            for _ in $(seq 15); do [ "$(cat "$ifc/carrier" 2>/dev/null)" = 1 ] && break; sleep 1; done
            if [ "$(cat "$ifc/carrier" 2>/dev/null)" = 1 ]; then
                log "$(basename "$dev"): $name link up at $(cat "$ifc/speed") Mb/s, driver $(basename "$(readlink -f "$dev/driver")")"
                links=$((links + 1))
            else
                log "$(basename "$dev"): $name has no link after 15 s (cable? switch port?)"
            fi
        done
    done
    [ "$ports" -eq 0 ] || [ "$links" -gt 0 ] || rc=1
    return $rc
}

# --- a new driver's first boot, with the previous one to go back to ---------
go_back() {         # back to the previous driver: its source and its module
    local hash ver
    read -r hash ver <"$PREVIOUS"
    gsrc checkout -q "$hash" 2>>"$LOG" || log "ERROR: cannot check out driver $ver in $SRC"
    rm -f "$MODULES"/r8127-*.ko
    [ -f "$PREV_KO" ] && mv "$PREV_KO" "$KO"
    forget_previous
    log "went back to driver $ver"
}

try_new() {         # load the new driver; go back if it fails
    local new prev broke
    new=$(src_version)
    prev=$(cut -d' ' -f2 "$PREVIOUS")
    : >"$TRYING"
    sync            # so a crash or hang still leaves .trying for the next boot
    log "trying the new driver $new (going back to $prev if it fails)"
    if load; then
        sync_network
        if link_check; then
            forget_previous
            log "the new driver $new works"
            return
        fi
        broke="link"
        log "no link with the new driver $new; trying $prev"
        if ! rmmod r8127 2>>"$LOG"; then
            rm -f "$TRYING"
            log "ERROR: cannot unload r8127; staying on $new for this boot"
            return
        fi
    else
        broke="load"
        take_cards      # load gave them back to r8169
    fi
    rm -f "$TRYING"
    if load "$PREV_KO"; then
        sync_network
        if link_check || [ "$broke" = load ]; then
            go_back
        else
            log "no link with $prev either (cable? switch port?): $prev for this boot, $new again at the next"
        fi
    else
        [ "$broke" = load ] && go_back
    fi
}

boot() {
    if [ -f "$PREVIOUS" ] && [ -e "$TRYING" ]; then
        log "the last boot with the new driver did not finish; going back"
        go_back
    fi
    prepare
    wait_netif
    take_cards
    if [ -f "$PREVIOUS" ] && [ -f "$PREV_KO" ]; then
        try_new
    elif load; then
        sync_network
        # A new driver with no previous module for this kernel (TrueNAS was
        # updated too): nothing to go back to here, so it is simply in use.
        link_check && [ -f "$PREVIOUS" ] && forget_previous && log "the new driver works"
    fi
}

# --- the boot and shutdown tasks, through TrueNAS's API (as in the web UI) --
task_ids() {        # ids of the Init/Shutdown tasks whose command runs script $1
    local tasks
    tasks=$(midclt call initshutdownscript.query) || return 1
    echo "$tasks" | jq -r --arg s "$1" '.[] | select((.command // "") | contains($s)) | .id'
}

install_task() {    # script in this folder, when (PREINIT or SHUTDOWN), description
    local cmd ids id task out
    cmd="bash $(printf '%q' "$DIR/$1")"
    task=$(jq -nc --arg c "$cmd" --arg w "$2" --arg d "$3" '{type: "COMMAND", command: $c,
        when: $w, timeout: 300, enabled: true, comment: $d}')
    ids=$(task_ids "$1") || { echo "ERROR: cannot read TrueNAS's Init/Shutdown tasks" >&2; exit 1; }
    id=$(echo "$ids" | head -n 1)
    if [ -n "$id" ]; then
        midclt call initshutdownscript.update "$id" "$task" >/dev/null || exit 1
        echo "Updated task $id: $cmd ($2, timeout 300)"
    else
        out=$(midclt call initshutdownscript.create "$task") || exit 1
        id=$(echo "$out" | jq -r '.id // empty')
        [ -n "$id" ] || { echo "ERROR: TrueNAS did not create the task" >&2; exit 1; }
        echo "Created task $id: $cmd ($2, timeout 300)"
    fi
    [ "$(echo "$ids" | grep -c .)" -le 1 ] ||
        echo "More than one task runs $1: $(echo "$ids" | paste -sd' '). Remove the others."
}

install_tasks() {
    [ "$(id -u)" = 0 ] || { echo "ERROR: run as root (sudo -i first)" >&2; exit 1; }
    install_task r8127-driver.sh PREINIT "r8127 driver (truenas-r8127)"
    install_task make-buildroot.sh SHUTDOWN "r8127 buildroot (truenas-r8127)"
    echo "They are in System > Advanced > Init/Shutdown Scripts."
}

uninstall_tasks() {
    local ids id script
    [ "$(id -u)" = 0 ] || { echo "ERROR: run as root (sudo -i first)" >&2; exit 1; }
    for script in r8127-driver.sh make-buildroot.sh; do
        ids=$(task_ids "$script") || { echo "ERROR: cannot read TrueNAS's Init/Shutdown tasks" >&2; exit 1; }
        [ -n "$ids" ] || { echo "No task runs $script."; continue; }
        for id in $ids; do
            midclt call initshutdownscript.delete "$id" >/dev/null && echo "Removed task $id ($script)."
        done
    done
    echo "The driver stays loaded until the next boot, which leaves the card to r8169."
}

driver_main() {
    [ "$(id -u)" = 0 ] || { echo "ERROR: run as root (sudo -i first)" >&2; exit 1; }
    case "${1:-}" in
        --install) install_tasks; exit 0 ;;
        --uninstall) uninstall_tasks; exit 0 ;;
        --versions) lock; versions; exit 0 ;;
        '' | --build | --update) ;;
        *)
            sed -n '/^#   r8127-driver.sh  /,/--uninstall/s/^#   //p' "$0" >&2
            exit 1
            ;;
    esac
    lock
    log "start: kernel $K"
    case "${1:-}" in
        --build)
            [ -d "$SRC" ] || clone_source
            if [ -f "$KO" ]; then log "$KO is already built"; else build; fi
            ;;
        --update) update "${2:-}" ;;
        *)
            if loaded; then
                log "r8127 already loaded ($(cat /sys/module/r8127/version 2>/dev/null || echo ?)); nothing to do"
            else
                boot
            fi
            ;;
    esac
    log "done"
    exit 0
}

driver_main "$@"
