# boot-flags-set

Set the boot flags for every boot from the next.

```sig
boot-flags-set [flags: string]
    -> ok any | err string
```

`boot-flags-set` asks the update service to rewrite the boot's arguments
with the given flags as the standing ones. They replace the standing
flags that were there; `""` leaves none. Flags waiting for the next boot
only stay waiting.

Only flags change. The system's own words in the arguments are carried
through untouched and in order, so nothing given here can point a boot
at another partition. The arguments are read back after writing. The
change takes effect at the next boot.

## Arguments

| Argument | |
|---|---|
| `flags` | The flags, as one string with spaces between: `quiet`, and `debug=` followed by names separated by commas, such as `debug=nvme,net` or `debug=all`. `""` for none. A trial, `try=NAME`, is never standing: see [`boot-flags-next`](boot-flags-next.md). |

## Answers

`ok` with `{ standing, next, pending }` as the arguments now stand: see
[`boot-flags`](boot-flags.md).

`err try=NAME is for the next boot only ...` when a trial is given.
`err a flag is quiet, debug=NAMES or try=NAME; ...` when any word given is not a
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
(boot-flags-set "quiet")?
(boot-flags-set "quiet debug=net")?
(boot-flags-set "")?
```

## Needs

Init's channel and an init that has a `sysupdate` unit. The update
service holds the boot partition, where the boot's arguments are kept in
`cmdline.txt`; it starts only on a system that was started from a disk
with a boot partition. An application in a session reaches that unit through the
machine's init, which only an administrator's session is handed;
anywhere else in a session the command answers `err`.

## See also

- [`boot-flags`](boot-flags.md) to see them; [`boot-flags-next`](boot-flags-next.md) for one boot only.
- [`power`](power.md) to restart.
