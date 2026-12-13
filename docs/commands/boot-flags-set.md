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
| `flags` | The flags, as one string with spaces between: `quiet`; `debug=` followed by names separated by commas, such as `debug=nvme,net` or `debug=all`; and `display=firmware` or `display=flip`, the display (below). `""` for none. A trial, `try=NAME`, is never standing: see [`boot-flags-next`](boot-flags-next.md). |

## The display

On a Raspberry Pi 5 the screen is shown by the display driver at every
boot (`hvsflip`: page flips at 32 bits a pixel, the pointer as the
display controller's own plane, its memory reads confined by
`iommu@5200`). `display=firmware` chooses the firmware's picture instead:
the driver is not started, and the screen draws into the frame buffer
the firmware shows, as before the driver. `display=flip` says the
default out loud. Set standing here, the choice holds for every boot
until it is set again (`boot-flags-set ""` gives the driver back); for
one boot, see [`boot-flags-next`](boot-flags-next.md).

The driver also keeps itself off when it has to: it leaves
`state/display/unconfirmed.msh` before its first write and removes it
once its flips have run clean for a few seconds, and a boot that finds
the file still there (the boot before went black, hung, or gave up
before it was sure) starts no display driver, and says so in the log and
to the administrators. That holds until the file is removed:
`rm state/display/unconfirmed.msh` at the machine's shell, then a
restart. A machine whose screen shows nothing with the driver can also
be brought back without a shell: switch it off and on (the boot after
finds the file, unless the driver had already confirmed its flips), or
add `display=firmware` to `cmdline.txt` on the boot partition from
another computer.

## Answers

`ok` with `{ standing, next, pending }` as the arguments now stand: see
[`boot-flags`](boot-flags.md).

`err try=NAME is for the next boot only ...` when a trial is given.
`err a flag is quiet, debug=NAMES, display=firmware, display=flip or try=NAME; ...` when any word given is not a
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
(boot-flags-set "display=firmware")?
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
