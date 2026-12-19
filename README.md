# Realtek RTL8127 10GbE on TrueNAS

Realtek's own `r8127` driver for the RTL8127 10GbE card (PCI IDs `10ec:8127` and
`10ec:0e10`) on TrueNAS 24 and above, built and loaded by a boot task. No
developer mode, nothing installed into the OS, and it rebuilds itself after
TrueNAS updates.

## Why

TrueNAS versions prior to 27 have no driver for the RTL8127 at all. TrueNAS 27's
kernel (6.18) binds it with its own `r8169` driver, but that driver has no
support for the card's SFP mode: it attaches a copper PHY and never gets a link.
On a newer kernel (Proxmox VE's 7.0), `r8169` does get a link with this card,
but sends at only 8 Mbit/s (broken TSO). Realtek's `r8127` gives a link and full
speed: 9.4 Gbit/s both ways in iperf3. So even if your card already works with
`r8169`, `r8127` may well be faster.

TrueNAS has no compiler, its OS is read-only and replaced on every update, and a
driver module has to match the exact kernel. So everything lives on a pool:

  - `buildroot/<release>/`: a small Debian root filesystem, one per Debian
    release, with the same gcc major version the TrueNAS kernel was built with.
  - `src/`: the driver source, a git clone of OpenWrt's copy of Realtek's
    releases.
  - `r8127-driver.sh`: the boot task. When there is no module for the running
    kernel (the first boot, and after every TrueNAS update), it builds one in
    the buildroot with `systemd-nspawn`, against the kernel headers TrueNAS
    ships. Then it loads it and hands it the card. This one-time-per-version
    build should take only a few seconds.
  - `make-buildroot.sh`: the shutdown task. Before every reboot, while the
    network still works, it makes sure a buildroot fits the TrueNAS that boots
    next, so the boot task never needs the network.

With Secure Boot off, TrueNAS does not enforce module signatures, so the
unsigned module loads. With Secure Boot on, its kernel locks down and refuses
it. If anything fails (the build, the load, a missing compiler), the script logs
it and exits 0. The boot carries on without the r8127 driver.

## What you need

  - TrueNAS 24.04 or newer.
  - Internet access via an alternate interface for the initial setup only
    (subsequent upgrades work using the RTL8127 alone).
  - Secure Boot off in BIOS.
  - A pool for the files, about 1 GB. Must not be passphrase encrypted.
  - Console access (IPMI, KVM, keyboard+monitor, etc.), in case the network
    doesn't come up.

Everything runs on TrueNAS as root in System > Shell or over ssh. If you log in
as your admin user, run `sudo -i` first.

## Step 1. Get the scripts

From the top folder of the pool you want the driver on (`/mnt/` followed by the
pool's name), run:

```bash
git clone https://github.com/ptyork/truenas-r8127.git ./r8127
cd r8127
```

Run the rest of the commands from this `r8127` folder. Script updates later are
a `git pull` here. The files and folders the next steps add are in `.gitignore`.

## Step 2. Make the buildroot

```bash
./make-buildroot.sh
```

It reads TrueNAS's Debian release and the gcc version its kernel was built with,
and makes `buildroot/<release>/` (e.g., `buildroot/bookworm/` on TrueNAS 25,
`buildroot/trixie/` on 27): a Debian root filesystem with that gcc, make, bc,
libelf and libssl. It downloads the root filesystem of Docker's official Debian
image (about 50 MB) from Docker Hub with `curl`, the same way container tools do
(no Docker needed), checks it against its sha256 digest, and installs into it
with `systemd-nspawn`, which TrueNAS has. It took 20 to 30 seconds on the test
systems.

## Step 3. Get the driver source and build it once by hand

```bash
./r8127-driver.sh --build
```

This first clones the driver source into `src/`, from OpenWrt's copy of
Realtek's releases (<https://github.com/openwrt/rtl8127>). Then it builds the
module for the running kernel without loading it, so any problem shows up now
instead of at boot. It should end with `built .../modules/r8127-<kernel>.ko`,
then `done`.

## Step 4. Add the boot and shutdown tasks

```bash
./r8127-driver.sh --install
```

This adds two tasks through the TrueNAS API so they are stored in TrueNAS's
config like any task you add by hand. They show up in System > Advanced >
Init/Shutdown Scripts, where you can check, edit, disable or delete them. Both
are type Command, with a timeout of 300 seconds. That's only a limit: normally
each takes a few seconds, or under a minute when it has to build something.

  - `bash <path>/r8127-driver.sh`
    - when: Pre Init (early in the boot after the pools are imported)
    - description: `r8127 driver (truenas-r8127)`
  - `bash <path>/make-buildroot.sh`
    - when: Shutdown
    - description: `r8127 buildroot (truenas-r8127)`

It changes nothing else, and running it again updates the same tasks instead of
adding more: it finds each task by the script its command runs.
`./r8127-driver.sh --uninstall` removes both again. Prefer the web UI? Add the
tasks there with the values above.

No need to blacklist `r8169`: the script takes the card from it.

## Step 5. Reboot and check

After the reboot, from anywhere:

```bash
journalctl -b -t r8127-boot
```

The last lines should include `link up at 10000 Mb/s, driver r8127`. Set up the
port's address in Network > Interfaces as usual; the interface name is the same
with either driver.

What happens at each boot: TrueNAS sets up its network first, with `r8169`
holding the card on 27--earlier versions had no driver for it. Then the boot
task builds the module if needed, takes the card from `r8169` if necessary,
loads `r8127`, and has TrueNAS apply its network settings again
(`interface.sync`) so they reach the card.

## Updating the scripts

From the `r8127` folder:

```bash
git pull
./r8127-driver.sh --install
```

`--install` brings the tasks in line with the new version.

## Updating the driver

To update to the latest version of the r8127 driver, run from the `r8127`
folder:

```bash
./r8127-driver.sh --update
```

The new driver loads at the next reboot, and that boot tries it once. If it
doesn't load, gets no link, or the boot never finishes, the boot task goes back
to the previous driver by itself.

You can also manually choose the version to build in case the newest version
misbehaves. This lists the versions available (marking the one in use):

```bash
./r8127-driver.sh --versions
```

And this installs a specific version:

```bash
./r8127-driver.sh --update <version>
```

Any failed update leaves the currently built driver in place.

## After a TrueNAS update

Nothing to do: the first boot on the new kernel builds a new module.

A TrueNAS release on a new Debian base needs a new buildroot too: its kernel is
built with a newer gcc, and the build tools in its kernel headers need newer
libraries. The shutdown task takes care of that. TrueNAS installs an update as a
new boot environment, then reboots. On the way down, the shutdown task reads
that boot environment's Debian release and gcc, and if no buildroot fits, it
downloads one while the network still works. The reboot waits for it. It keeps
the buildroots of the two newest Debian releases, so going back to the previous
boot environment still works. Tested with updates from 24.04 to 24.10 to 25.04
to 25.10 and finally to 27, along with a couple of rollbacks along the way.

_NOTE: If for any reason the shutdown task didn't run (a power cut between
installing the update and rebooting, say), the boot task logs
`no buildroot for Debian NN` and loads nothing, meaning the card likely has no
link. To fix it from the console, simply pick the previous boot environment in
the boot menu, then reboot from there: TrueNAS boots the newest one again, and
the shutdown task makes its buildroot on the way._

## Uninstalling

Simply run:

```bash
./r8127-driver.sh --uninstall
```

This removes the startup/shutdown tasks, which reverts back to stock after a
reboot. You can safely delete the `r8127` directory after running the command.

## Final notes

  - `r8127-driver.sh` is safe to run again: with `r8127` already loaded, it does
    nothing.
  - `r8127-driver.sh --install` and `r8127-driver.sh --uninstall` only add,
    change or remove the tasks; they don't load or unload anything.
  - `make-buildroot.sh` is safe to run again too: when a buildroot fits, it does
    nothing.
  - Only `r8127-driver.sh --build` (when there is no `src/`), `r8127-driver.sh
    --versions`, `r8127-driver.sh --update` and `make-buildroot.sh` use the
    network; the boot task never does.
  - If a TrueNAS update is installed between `--update` and the reboot, the new
    driver is used without the trial: there's no older module for the new kernel
    to go back to. Just be sure to do one at a time.
  - Every run is logged to `r8127-boot.log` in the folder and to the system log
    (`journalctl -t r8127-boot`).
