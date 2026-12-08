# display-revert

Give up a previewed resolution and go back.

```sig
display-revert
    -> bool
```

`display-revert` tells the compositor to return now to the
resolution it had before `display-preview`, without waiting for the
15 seconds to pass.

## Arguments

None.

## Answers

`true` when the display is back at the earlier resolution. It is
also `true` when nothing was being previewed: there was nothing to
undo. `false` when the switch back failed, when the program does not
hold the display's control endpoint, or when a login surface has the
keyboard.

## Examples

```msh
display-revert
match (display-revert) { true => "Previous resolution restored."; _ => "could not revert" }
```

## Needs

A display, and the display's control endpoint.
The display's control endpoint is the desktop's own (`display_control`
in a unit's `give`): a session's top bar, dock, Settings and Activity
apps are given it.
A program without the control endpoint gets `false`.

## See also

- [`display-preview`](display-preview.md) to start a preview.
- [`display-confirm`](display-confirm.md) to keep it instead.
