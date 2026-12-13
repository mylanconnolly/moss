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
| `flags` | The flags for the next boot, as one string with spaces between: `quiet`, `debug=` followed by names separated by commas, `display=firmware` or `display=flip` (the display: see [`boot-flags-set`](boot-flags-set.md)), and `try=NAME`, a trial (below). `""` for a boot with none. |

`boot-flags-next "display=firmware"` is one boot on the firmware's
picture (the Raspberry Pi 5's display driver not started); the boot
after it has the standing flags again. With `display=firmware` standing,
`boot-flags-next ""` is one boot with the driver.

## Trials

`try=NAME` starts, at that one boot, the unit whose file says
`trial: NAME`, and nothing else does (on the Pi it runs instead of the
standing display driver, `hvsflip`, which is not started at a boot that
names one of its trials): init starts it only at a boot
whose arguments are for that boot alone, and only after the update
service has put the standing arguments back on the disk. So the boot
after a trial is an ordinary one however the trial ends, a power cycle
included. The trials there are:

| Trial | |
|---|---|
| `try=hvs` | The Raspberry Pi 5's display driver: it takes over the picture the firmware shows and flips between two buffers of its own, at 5-6-5 and then at 32 bits a pixel, each flip seen shown at the display's vertical blank (an interrupt of the display's timing block, tried for a quarter of a second first; if it does not come as it should, nothing is tried and the log says why). The screen asks "Keep this display?"; Enter or Y keeps it for that boot, Escape, N or 15 s without an answer puts the firmware's picture back on that boot. |
| `try=hvs565` | The same, held at 5-6-5. |
| `try=hvspoll` | The same as `try=hvs`, but without the vertical blank's interrupt: the driver looks for each flip when the screen asks, as the trials did before. For comparing the two, or for flipping where the interrupt does not come. |
| `try=hvsiommu` | The same as `try=hvs`, with the display controller's memory reads confined first: the kernel switches on the IOMMU in front of it with only the firmware's picture granted, then each buffer the driver makes as it is made. A refused read ends the try (the IOMMU is switched back off and the firmware's picture comes back); the log says each grant and any refusal. |
| `try=hvsrefuse` | The same as `try=hvsiommu`, plus its proof: a few seconds into the flips, once the pointer has been shown, the pointer's plane is pointed for a fifth of a second at a small buffer of the driver's own that the IOMMU was never told about, and put back. The picture stops for about two seconds meanwhile. At the top left either nothing shows (the IOMMU refused the read: it is in the controller's path) or a magenta-and-green checkerboard (the read went past it). One log line, `hvs: refusal probe:`, says PROVEN, NOT PROVEN or INCONCLUSIVE; an explained outcome carries on as `try=hvsiommu`, anything else puts the firmware's picture back. |
| `try=hvslate` | The standing display (no keep question, its own marker, `state/display/unconfirmed.msh`), with two changes to compare against it: the screen sends each picture as late in the frame as it safely can, instead of as soon as one is ready, so what you do during a frame is in it; and the display's vertical blank interrupt is switched off after half a second with nothing to show, and on again for the next picture. Add `debug=gfx,hvslate` (`boot-flags-next "try=hvslate debug=gfx,hvslate"`) to have the costs said every five seconds: `gpu: flips: paced:` says how many pictures made their frame. |
| `try=hvsown` | The same as `try=hvs`, but first it does what Linux does before it takes the display: it marks the display's clocks as the system's and tells the firmware to stop its display driver (NOTIFY_DISPLAY_DONE). The firmware may then stop keeping the picture, so the screen can go black until the machine is switched off and on; the boot after is the firmware's picture again. Its log compares the writes into the display's list memory before and after. |

A try that did not end with Keep leaves `state/display/trying.msh`
behind, and the next try touches nothing until that file is removed
(`rm state/display/trying.msh`) and says so in the log and to the
administrators. The trials are for diagnosis: the standing display,
`hvsflip`, is the `hvsiommu` trial's configuration with no keep
question, and keeps its own marker (`state/display/unconfirmed.msh`,
see [`boot-flags-set`](boot-flags-set.md)); the two never block each
other.

## Answers

`ok` with `{ standing, next, pending }` as the arguments now stand:
`next` is the flags just set and `pending` is `true`. See
[`boot-flags`](boot-flags.md).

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
boot-flags-next "try=hvs"
power restart
```

```msh
boot-flags-next "display=firmware"
power restart
```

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
