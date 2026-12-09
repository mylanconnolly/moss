# boot-flags-next

Set the boot flags for the next boot only.

```sig
boot-flags-next [flags: string]
    -> ok any | err string
```

`boot-flags-next` asks the update service to rewrite the boot's
arguments so that the next boot runs with the given flags and no others.
The standing flags are set aside in the same line. At that boot the
update service is started to put them back, so the boot after it has the
standing flags again.

Giving `""` makes the next boot one with no flags. Only flags change:
the system's own words in the arguments are carried through untouched.

## Arguments

| Argument | |
|---|---|
| `flags` | The flags for the next boot, as one string with spaces between: `quiet`, and `debug=` followed by names separated by commas. `""` for a boot with none. |

## Answers

`ok` with `{ standing, next, pending }` as the arguments now stand:
`next` is the flags just set and `pending` is `true`. See
[`boot-flags`](boot-flags.md).

`err a flag is quiet or debug=NAMES; ...` when any word given is not a
flag: the system's own words, such as `root=` and `profile=`, cannot be
set here. `err the boot's arguments would be longer than this service
writes` and `err the flags are too long` for too much text. `err writing
the boot partition failed; ...` when the write fails; the arguments are
then the old ones or the new, whole.

`err no update service here: ...` when init has no `sysupdate` unit or
could not start it. `err init did not answer` when init cannot be
reached. An `err` about `cmdline.txt` when the boot partition has no
such file or it cannot be read.

## Examples

```msh
let set = (boot-flags-next "debug=nvme")?
note ("restarting with: " + $set.next)
power restart
```

## Needs

Init's channel and an init that has a `sysupdate` unit. The update
service holds the boot partition, where the boot's arguments are kept in
`cmdline.txt`; it starts only on a system that was started from a disk
with a boot partition. An application in a session reaches that unit through the
machine's init, which only an administrator's session is handed;
anywhere else in a session the command answers `err`.

## See also

- [`boot-flags`](boot-flags.md) to see them; [`boot-flags-set`](boot-flags-set.md) for every boot.
- [`power`](power.md) to restart into the boot the flags are for.
