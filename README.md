# Realtek RTL8127 10GbE on TrueNAS

Realtek's own `r8127` driver for the RTL8127 10GbE card (PCI IDs `10ec:8127` and
`10ec:0e10`) on TrueNAS 27, built and loaded by a boot task. No developer mode,
nothing installed into the OS, and it rebuilds itself after TrueNAS updates.

## Why

TrueNAS 27's kernel (6.18) binds the RTL8127 with its own `r8169` driver, but
that driver has no support for the card's SFP mode: it attaches a copper PHY and
never gets a link. On a newer kernel (Proxmox VE's 7.0), `r8169` does get a link
with this card, but sends at only 8 Mbit/s (broken TSO). Realtek's `r8127` gives
a link and full speed: 9.4 Gbit/s both ways in iperf3. So even if your card
already works with `r8169`, `r8127` may well be faster.

TrueNAS has no compiler, its OS is read-only and replaced on every update, and a
driver module has to match the exact kernel. So everything lives on a pool:

  - `buildroot/`: a small Debian root filesystem with the same gcc major version
    the TrueNAS kernel was built with.
  - `src/`: the driver source.
  - `r8127-driver.sh`: the boot task. When there is no module for the running
    kernel (the first boot, and after every TrueNAS update), it builds one in
    the buildroot with `systemd-nspawn`, against the kernel headers TrueNAS
    ships. Then it loads it and hands it the card. The build took 5 to 15
    seconds on the test system.

With Secure Boot off, TrueNAS 27 does not enforce module signatures, so the
unsigned module loads. With Secure Boot on, its kernel locks down and refuses
it. If anything fails (the build, the load, a missing compiler), the script logs
it and exits 0: the boot carries on, and `r8169` keeps the card, without a link.

## What you need

  - TrueNAS 27.x (tested 27.0-rc1 and 27.0.1), with internet access for the
    setup.
  - Secure Boot off in BIOS.
  - A pool for the files, about 450 MB. Must not be passphrase encrypted.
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
and makes `buildroot/`: a Debian root filesystem with that gcc, make, bc, libelf
and libssl. It downloads the same root filesystem as Docker's official Debian
image (about 50 MB), checks it against its published checksum, and installs into
it with `systemd-nspawn`, which TrueNAS has. It took about 20 seconds on the
test system.

## Step 3. Get the driver source

From OpenWrt's copy of Realtek's releases, because Realtek's own download page
is behind a captcha. This takes the newest release (11.017.02 is the one tested
here):

```bash
git clone --depth 1 https://github.com/openwrt/rtl8127.git src
rm -rf src/.git
```

## Step 4. Build it once by hand

This builds the module for the running kernel without loading it, so any problem
shows up now instead of at boot:

```bash
./r8127-driver.sh --build
```

It should end with `built .../modules/r8127-<kernel>.ko`, then `done`.

## Step 5. Add the boot task

```bash
./r8127-driver.sh --install
```

This adds the boot task through TrueNAS's own API, the same one the web UI uses,
so it is stored in TrueNAS's config like any task you add by hand. It shows up
in System > Advanced > Init/Shutdown Scripts, where you can check, edit, disable
or delete it. The task:

  - Type: Command
  - Command: `bash` and the full path of `r8127-driver.sh` in this folder
  - When: Pre Init (early in the boot, after the pools are imported)
  - Timeout: 900 seconds, the most a build at boot may take
  - Description: `r8127 driver (truenas-r8127)`

It changes nothing else, and running it again updates the same task instead of
adding a second one: it finds the task by its command (one that runs
`r8127-driver.sh`). `./r8127-driver.sh --uninstall` removes it again. Prefer the
web UI? Add the task there with the values above.

No need to blacklist `r8169`: the script takes the card from it.

## Step 6. Reboot and check

After the reboot, from anywhere:

```bash
journalctl -b -t r8127-boot
```

The last lines should include `link up at 10000 Mb/s, driver r8127`. Set up the
port's address in Network > Interfaces as usual; the interface name is the same
with either driver.

What happens at each boot: TrueNAS sets up its network first, with `r8169`
holding the card. Then the boot task builds the module if needed, takes the card
from `r8169`, loads `r8127`, and has TrueNAS apply its network settings again
(`interface.sync`) so they reach the card.

## Updating the scripts

From the `r8127` folder:

```bash
git pull
```

## Updating the driver

The boot task only builds when there is no module for the running kernel, so a
new source alone changes nothing. From the `r8127` folder, this replaces the
source with the newest release, removes the old modules and builds the new one:

```bash
rm -rf src modules
git clone --depth 1 https://github.com/openwrt/rtl8127.git src
rm -rf src/.git
./r8127-driver.sh --build
```

The running driver stays loaded until the next reboot, which loads the new one.

## After a TrueNAS update

Nothing to do: the first boot on the new kernel builds a new module.

The exception is a TrueNAS release on a new Debian base. Its kernel is then
built with a newer gcc, and the build tools in its kernel headers need newer
libraries, so the buildroot no longer fits. The boot task checks the compiler,
logs `buildroot has no gcc-NN (run make-buildroot.sh again)`, and loads nothing.
Until then the card has no link, so keep another way in: a second port, or the
console. From the `r8127` folder:

```bash
./make-buildroot.sh
./r8127-driver.sh --build
```

Then reboot. `make-buildroot.sh` replaces the old buildroot only once the new
one is complete.

## Running by hand

`r8127-driver.sh` is safe to run again: with `r8127` already loaded, it does
nothing. `--install` and `--uninstall` only add, change or remove the boot task;
they don't load or unload anything. Every run is logged to `r8127-boot.log` in
the folder and to the system log (`journalctl -t r8127-boot`).
