# Updating

## In one breath

A moss machine is brought up to date with one command, `update`, typed
at its serial shell, or with **Software Update** on the desktop, which
an administrator uses and which does the same thing. It asks a server
you name whether there is a
newer version, shows what changed and who vouches for it, and on a yes
downloads it, checks every byte against a signed list, and writes it
where the machine starts from. The version that is running keeps
running until the next restart, and a download that is wrong in any
way is refused before anything is written.

## How it works

The update server is an ordinary web server with one directory per
board. In it: the new system image, a *manifest* listing the version,
what changed, and each file's size and SHA-256, and the manifest's
signature.

```mermaid
sequenceDiagram
  participant You as you, at the shell
  participant Sh as the shell's update commands
  participant Up as the update service
  participant Srv as the update server
  You->>Sh: update
  Sh->>Srv: fetch the manifest and its signature
  Sh->>Up: is this one you would take?
  Up-->>Sh: yes, signed by this system's key (or why not)
  Sh-->>You: what is running, what is offered, what changed
  You->>Sh: yes
  Sh->>Srv: fetch the files the manifest names
  Sh->>Up: install what is in this directory
  Note over Up: reads the manifest, signature and files itself,<br/>checks each, writes, reads back and checks again
  Up-->>You: installed, restart to run it
```

The commands at the shell only fetch and carry answers. The **update
service** is a separate program that holds the boot partition and the
key updates must be signed by. It trusts nothing it is told: it reads
the manifest, the signature and the files itself. So a compromised
shell, or a server that lies, can at worst fail to update the machine.

A system built with an update key refuses a manifest that is unsigned,
signed by another key, altered after signing, or older than what is
running. That is why the server can be plain HTTP: nobody on the way
can change an update and still have it accepted.

## On the desktop

**Software Update** is under **Applications…**. It says which version
is running. **Check for updates** asks the server; when it has
something newer the window names it, says who vouches for it and lists
what changed, and **Install** fetches it and hands it to the update
service, exactly as `update` does. **Restart now** restarts the
machine into it. Nothing changes in the running system before that.

The update server's address is at the bottom of the window. It is the
same address the serial shell's `update-server` sets: either place
sets it for both. An address set at the console by a version before
this window existed is carried over when the machine next starts.

Only an administrator can use it. The update service belongs to the
machine and not to a session, and a session is given a way to reach
it only when it is an administrator's; restarting the machine is an
administrator's too. For anyone else the window shows what is running
and says who can update.

The files it fetches are kept in `state/update/files` on the system
volume, the one folder the window can reach: an administrator's
session is handed it, and the update service is handed it to read.
Before fetching, the window compares the update's size with the
space free there and says so when it does not fit.

### Checking on its own

Under the server's address, **Check automatically once a day, and say
when there is an update** is off until an administrator turns it on. It
is a system setting, beside the address (`auto` in the `update`
setting; the console's `update-server` keeps it as it is). While it is
on, each administrator's session runs a small checker (`updcheck`) that
asks the server at most once a day, the same way **Check for updates**
does (the manifest and its signature, judged by the update service),
and when there is something newer posts a notice, **Update available:
VERSION**, whose button opens Software Update. It installs nothing.
When it last checked is kept beside the fetched files
(`state/update/auto/checked.msh`), so signing in again does not check
again the same day.

The checker holds only what Software Update holds to ask the server,
and nothing that writes: no new program has a way to the network
because of it. In a session that is not an administrator's, or with
the setting off, it ends as soon as it has looked; turning the setting
on starts it.

## The commands

| Command | What it does |
|---|---|
| `update-server URL` | Sets where updates come from. Remembered. |
| `update-check` | Says whether the server has something newer, and changes nothing. |
| `update` | The same, then asks, downloads, checks and installs. |
| `update-now` | Installs what the server has without asking. |
| `power restart` | Restarts into the new version. `power shutdown` turns the machine off. |

## Serving updates

On the computer the system is built on, in the repository:

| Command | What it does |
|---|---|
| `tools/rpi5-update.sh keygen` | Makes the signing key, once. It is kept in `~/.config/moss/update.key`, never in the repository and never on the server. Back it up. |
| `tools/rpi5-update.sh` | Builds the current version, signs its manifest, and serves it on port 8642. |
| `tools/rpi5-update.sh publish` | Builds and signs without serving. |
| `tools/rpi5-update.sh serve` | Serves what was last published. |

The manifest's list of changes is the commit subjects since the last
version published.

## Known limits

- On the desktop, **Software Update** is an administrator's: for
  anyone else it shows what is running and no more. While a file is
  being fetched its window does not answer, and it shows no progress
  through the file. It checks on its own only once a day, and only when
  an administrator turned that on; a signed-in administrator's session
  is where the check runs, so a machine nobody is signed in to is not
  checked.
- A system built before its key existed takes unsigned updates, and
  says so at every step. It starts taking signed ones only from the
  first version built with the key, which it must take once unsigned.
- The new version replaces the old on the boot partition: there is no
  return to the previous one if the new one does not start. The SD card you
  installed from is the way back.
- If the signing key is lost, machines built with it cannot be updated
  over the network again; they have to be reinstalled.

## Dig deeper

- [Getting started](getting-started.md): where updating fits.
- [Boot and init](boot.md): what the boot partition holds.
- `tools/rpi5-update.sh` and `boot/conf/msh/update.msh`: both sides,
  each with a header that says what it does.
