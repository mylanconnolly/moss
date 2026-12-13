# Getting started on a Raspberry Pi 5

## In one breath

moss runs on a Raspberry Pi 5 with an NVMe drive, a monitor, a USB
keyboard and mouse, and a serial cable. You build it on another
computer, write it to an SD card, boot the Pi from the card, and from
there install it onto the NVMe drive. The first start from the drive
asks three things in order: a passphrase that encrypts the drive, a
wireless network if you want one, and the name and passphrase of the
first account. After that the Pi starts to a login screen and a
desktop. Later versions arrive over the network with one command.

This page is the path from nothing to that desktop. It says what is
typed where, and what you should see.

## What you need

| Thing | Why |
|---|---|
| A Raspberry Pi 5 | The one board moss runs on. Any memory size; the system sizes itself to it. |
| An NVMe drive on the Pi's PCIe connector | Where the system lives. The installer erases it. |
| An SD card, 8 GB or more | Carries the installer. Not needed after installing. |
| A serial cable on the Pi's 3-pin debug connector | 115200 baud, 8N1. The installer and updates are run from the shell there, and the log is printed there. |
| A monitor on HDMI, a USB keyboard and mouse | For the desktop. Plug the keyboard and mouse into the Pi itself: USB hubs are not driven yet. |
| An Ethernet cable, or a Wi-Fi network using WPA2 with a passphrase | Updates come over the network. |
| A computer to build on | Linux, with the repository checked out and Zig installed as the repository pins it. |

## Step 1: write the SD card

On the build computer, in the repository:

```
tools/fetch-wifi-firmware.sh          # once, if you want Wi-Fi
tools/rpi5-update.sh keygen           # once: the key your updates are signed by
tools/rpi5-sd.sh --format /dev/sdX    # once per card; ERASES the card, asks first
tools/rpi5-sd.sh                      # build, and write the card
```

`--format` gives the card a 512 MB boot partition labelled `MOSS`,
which is how the later command finds it, and a 4 GB partition for the
installer's own system. It refuses a device that is not removable.

The last thing `rpi5-sd.sh` prints is a green **CARD WRITTEN** block
with the kernel's size, or a red **CARD NOT WRITTEN** block saying
which step failed.

Do `keygen` before the first card you write. A system built with a key
takes only updates signed by it; one built before the key existed
takes unsigned updates and says so each time.

## Step 2: install onto the NVMe drive

Put the card in the Pi, connect the serial cable, and power on.

The card's own system starts first. It has no volume yet, so it asks
for a new passphrase (twice), on the serial line and on the monitor;
this one only protects the card. The card's system then wants an
account of its own before it lets anyone at its shell: on the serial
line, give a name and a passphrase (twice) when it says no one has an
account yet. The monitor offers the same setup; either will do, and
it is the card's account, not the one you will use. When the serial
shell's prompt (`msh>`) appears:

```
msh> sysinstall
```

That prints a plan and changes nothing: the drive's size in MB, what
partition table it has now, and how much will be copied. The plan ends
with a `confirm` number, which is the drive's size. To go ahead, give
that number back:

```
msh> sysinstall 476940
```

**This erases the NVMe drive.** Any other number is refused.

When it says it is done, power off, take the card out, and power on.

## Step 3: the first start

The Pi now starts from the NVMe drive. Three questions, in this order.

1. **The drive's passphrase.** A window titled "moss" on the monitor
   asks for a new passphrase and then for it again. Everything on the
   drive is encrypted under it, and it is asked for at every start
   from now on. The serial line asks the same question at the same
   time; an answer on either one is taken. It is not stored anywhere:
   there is no way to recover a forgotten one.
2. **A wireless network.** Shown only if the Wi-Fi card started.
   "look for networks" takes up to twelve seconds, and the form says
   "Looking for networks…" meanwhile; choose one, type its passphrase,
   and "join", which says "Joining…" until it knows. The buttons are
   greyed while it waits, and what is typed meanwhile is thrown away.
   The outcome is said on the form, and the passphrase field is
   emptied either way. A network joined here is joined again by
   itself at every start. "continue" skips the step, which is the
   right answer with a cable plugged in.
3. **The first account.** A name (lowercase letters, digits, `-` and
   `_`, up to 16) and a passphrase typed twice. This account is an
   administrator. The form says "Creating the account…" for the few
   seconds that takes. If something is refused the form says what and
   stays up. A machine with no monitor is asked the same on its serial
   line.

Then the login screen. Sign in with the account you just made; see
[the desktop](desktop.md).

Setup is asked for only while the machine has no account. Once it has
one, a start goes: drive passphrase, login screen.

The serial line has a door of its own. Its shell is the system's, not
a user's: it can reach every file, set up the network, install and
update. So after the drive's passphrase it asks for an administrator's
name and passphrase before it shows a prompt, at every start.

## Step 4: keeping it up to date

Updates are fetched from the build computer. There, in the repository:

```
tools/rpi5-update.sh
```

builds the current version, signs it, and serves it on port 8642. On
the Pi's serial shell, once:

```
msh> update-server http://BUILD-COMPUTER:8642
```

and from then on:

```
msh> update
msh> power restart
```

See [updating](updating.md) for what `update` checks before it installs
anything.

## Known limits

- **A serial cable is required.** The installer and `update` run at
  the serial shell.
- On a machine with no monitor the first start asks for the account
  only; the wireless network is joined afterwards with `wifi-join`.
- The serial shell is one administrator's for as long as the machine
  runs: there is no signing out of it short of a restart, and `exit`
  there shuts the machine down.
- **1920×1080 only**, whatever the monitor: the screen is the one the
  Pi's firmware set up, and the monitor's own modes are not read.
- **Times are in the system's time zone** (an administrator sets it
  in Settings, Date & Time) on the sign-in screen and in the serial
  console's log, and in your own once you choose one; the serial
  shell's `date` and file dates are UTC.
- **Wi-Fi is WPA2 with a passphrase, or open.** WPA3 and enterprise
  networks are not joined.
- **USB hubs and USB storage are not driven**, and neither are the
  40-pin header's buses.
- The Wi-Fi step of the first start has not yet been run on a real
  board; the rest of this page has.

## Dig deeper

- [The desktop](desktop.md): what you are looking at after signing in.
- [Updating](updating.md) and [Wi-Fi](wireless.md).
- [Users and sessions](users.md): what an account is, and how more are
  made.
- [Boot and init](boot.md) and [storage](storage.md): what happens
  between power-on and the login screen, and how the drive is
  encrypted.
- `tools/rpi5-sd.sh`, `tools/rpi5-update.sh`: the two scripts above,
  each with its own header saying what it does.
