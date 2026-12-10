# disks

List the machine's disks and their partitions.

```sig
disks
    -> ok [{ name: string, size: int, table: bool, parts: [{ slot: int, kind: boot | moss | other, start: int, size: int }] }] | err denied
```

`disks` answers what disks the machine has and how each is divided.
The machine's init answers it, and only for an administrator's
program: it is asked through the channel an administrator's session
is handed, and a session's own init refuses.

It reads. Nothing a disk holds is reached through it, and nothing is
changed: the answer is numbers.

## Arguments

None.

## Answers

`ok` with a table, one row to a disk:

| Column | |
|---|---|
| `name` | The unit that drives the disk: `nvme`, `sd`, `blk`. |
| `size` | The whole disk, in bytes. |
| `table` | Whether it has a partition table (a GPT). A disk without one is used whole. |
| `parts` | Its partitions, a table: `slot` (its place in the table), `kind`, `start` and `size` in bytes. |

A partition's `kind` is `boot` (the partition the firmware reads the
system from), `moss` (a moss volume) or `other` (another system's).

`err denied` for a program that is not an administrator's.

A disk appears here when the machine's units name a partition
service for it. One the system does not read partitions from is not
listed.

## Examples

```msh
(disks)? | get name
(disks)? | each { $it.name + ": " + (fmt-size $it.size) }
((disks)? | first).parts | where kind == moss | get size | each { fmt-size $it }
```

## Needs

An administrator's session, or the system's own shell.

## See also

- [`df`](df.md) for how full the volume this program sees is.
- [`fmt-size`](fmt-size.md).
