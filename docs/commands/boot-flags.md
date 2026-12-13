# boot-flags

Show the flags set in the boot's arguments.

```sig
boot-flags
    -> ok any | err string
```

`boot-flags` asks the update service to read the boot's arguments from
the boot partition and answers the flags a person can set in them. A
flag is `quiet`, `debug=NAMES`, `display=firmware` or `display=flip`
(which display a Raspberry Pi 5 uses: see
[`boot-flags-set`](boot-flags-set.md)), or `try=NAME` for the next boot
only. Every other word of the arguments is
the system's and is not shown.

Flags are standing, for every boot, or for the next boot only. Nothing
is written.

## Arguments

None.

## Answers

`ok` with `{ standing, next, pending }`. `standing` is the flags of
every boot, as one string with spaces between. `next` is the flags set
for the next boot only, empty if there are none. `pending` is `true`
when the next boot has flags of its own, with the standing ones set
aside until after it.

`err no update service here: ...` when init has no `sysupdate` unit or
could not start it. `err init did not answer` when init cannot be
reached. An `err` about `cmdline.txt` when the boot partition has no
such file or it cannot be read.

## Examples

```msh
let f = (boot-flags)?
echo ("standing: " + $f.standing)
if $f.pending { echo ("next boot only: " + $f.next) }
```

## Needs

Init's channel and an init that has a `sysupdate` unit. The update
service holds the boot partition, where the boot's arguments are kept in
`cmdline.txt`; it starts only on a system that was started from a disk
with a boot partition. An application in a session reaches that unit through the
machine's init, which only an administrator's session is handed;
anywhere else in a session the command answers `err`.

## See also

- [`boot-flags-set`](boot-flags-set.md) and [`boot-flags-next`](boot-flags-next.md) change them.
- [`power`](power.md) to restart.
