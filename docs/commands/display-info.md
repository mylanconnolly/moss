# display-info

Describe the display and its current resolution.

```sig
display-info
    -> record
```

`display-info` asks the compositor what the display is showing: the
resolution now, the one the monitor prefers, and whether a previewed
resolution is waiting to be kept.

## Arguments

None.

## Answers

A record:

- `mode`: the resolution now, as text like `1920x1200`.
- `width`, `height`: the same, as numbers.
- `preferred_width`, `preferred_height`: the resolution the monitor
  prefers.
- `seconds`: how many seconds a previewed resolution has left before
  it reverts. 0 when none is being previewed.
- `can_change`: `true` when this program holds the display's control
  endpoint, so its `display-preview` can work.
- `monitor`: the monitor's name. Empty when the compositor gives
  none.

When the compositor does not answer, the line stops with `display:
output information unavailable`.

## Examples

```msh
let info = (display-info)
let monitor = (display-info | get "monitor")
(display-info) | get mode
match ($info.seconds > 0) { true => "Keep this resolution?"; _ => "Previous resolution restored" }
```

## Needs

A display (`display` in a unit's `give`): without one the command
does not exist. Any program with a window can ask. The serial system
shell cannot.

## See also

- [`display-modes`](display-modes.md) for the resolutions on offer.
- [`display-preview`](display-preview.md) to try one.
- [`screen`](screen.md) for the firmware's frame buffer on the serial shell.
