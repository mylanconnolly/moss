# sysinstall

Install this system onto another disk, or show the plan.

```sig
sysinstall [confirm?: int]
    -> ok any | err string
```

With no argument, `sysinstall` asks the machine's installer what it
would do and answers the plan. Nothing is written.

With the target's size in MB, as the plan's `confirm` field gives it,
the installation is done: naming the size is the consent to overwrite
that disk. The target's old partition table is destroyed first. The boot
partition this system started from is copied, the copy's `root=` is
pointed at a new system partition, and a new partition table is written
last. `sysinstall` returns when that is done or has failed, which takes
as long as the copy.

The new system partition is left blank, to be set up at the first boot
from the target. Settings, users and homes on the disk the system is
running from are not carried over. A run that stops part way leaves the
target with no partition table. Which two disks are meant is decided by
the installer's unit file, not by this command.

## Arguments

| Argument | |
|---|---|
| `confirm` | The target disk's size in MB, exactly as the plan shows it in `confirm`. Left out, only the plan is answered. |

## Answers

Without an argument, `ok` with a record: `target_mb`, the target's size;
`target_table`, `gpt` if it has a partition table now and `none` if not;
`boot_mb`, the size of the boot partition to be made; `copy_kb`, how
much will be copied; `system_mb`, the size of the system partition to be
made; and `confirm`, the number to give.

With the number, `ok` with `{ state, done_kb, total_kb, root }`: `state`
is `done` and `root` is the new system partition's identifier.

`err` with the installer's reason, in words. Before anything is written:
`not confirmed: give the target's size in MB, as the plan shows it`,
`the target is too small`, `the source's boot partition is not FAT32`,
`the target could not be read`, `an installation is already running`.
After the old table is gone: `the target refused a write`, `the source
could not be read`, or a reason about `cmdline.txt`.

`err no installer here: ...` when init has no `sysinstall` unit or could
not start it, for instance because one of the two disks is absent. `err
init did not answer` when init cannot be reached. `err the installer
vanished`, with a note that the target has no partition table if it died
part way.

## Examples

```msh
let p = (sysinstall)?
echo ("target " + (str $p.target_mb) + " MB, table " + $p.target_table + ", " + (str $p.copy_kb) + " KB to copy")
if (confirm "Overwrite that disk?") { sysinstall $p.confirm }
```

## Needs

Init's channel, and an init that has a `sysinstall` unit: the machine's
init, on a machine whose configuration has one and where both disks are
present. A session's init has no such unit, so the command answers `err`
there.

The command itself holds neither disk. The installer unit holds both and
nothing else.

## See also

- [`confirm`](confirm.md) to ask before overwriting.
- [`update-apply`](update-apply.md) to bring an installed system up to date.
- [`power`](power.md) to restart afterwards.
- [Unit files](../boot.md#unit-files) in the boot guide.
