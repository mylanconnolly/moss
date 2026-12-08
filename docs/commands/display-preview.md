# display-preview

Switch the display to a resolution for 15 seconds.

```sig
display-preview [mode: string]
    -> bool
```

`display-preview` asks the compositor to change the resolution now
and keep it for 15 seconds. Unless `display-confirm` is run in that
time, the compositor goes back to the resolution it had. The deadline
is the compositor's, so it holds even if the program that asked
stops.

One preview runs at a time. A second is refused until the first is
confirmed, reverted or has run out.

## Arguments

| Argument | |
|---|---|
| `mode` | The resolution, as `WIDTHxHEIGHT` in pixels: `1920x1080`. It must be one the display offers. |

## Answers

`true` when the display switched. `false` when it did not. That
covers: text that is not two numbers with an `x` between, a program
that does not hold the display's control endpoint, a preview already
waiting, a resolution the display does not offer, a login surface
holding the keyboard, and a switch that failed.

## Examples

```msh
match (display-preview $choice) { true => "previewing"; _ => "not available" }
display-preview 1920x1080
(display-info) | get seconds
display-confirm
```

## Needs

A display, and the display's control endpoint.
The display's control endpoint is the desktop's own (`display_control`
in a unit's `give`): a session's top bar, dock, Settings and Activity
apps are given it.
A program without the control endpoint gets `false`.

## See also

- [`display-confirm`](display-confirm.md) to keep the previewed resolution.
- [`display-revert`](display-revert.md) to go back at once.
- [`display-modes`](display-modes.md) for what can be asked for.
- [`display-info`](display-info.md) for the seconds left.
