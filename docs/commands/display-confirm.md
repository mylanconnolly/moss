# display-confirm

Keep the resolution being previewed.

```sig
display-confirm
    -> bool
```

`display-confirm` tells the compositor that the resolution set by
`display-preview` is to stay. The 15 second deadline is dropped and
the display no longer reverts. A line `display: mode confirmed` goes
to the log.

It does not save the choice anywhere. A program that wants the
resolution back after a restart writes it down itself.

## Arguments

None.

## Answers

`true` when a preview was waiting and is now kept. `false` when
nothing was being previewed, which includes a preview that has
already run out, when the program does not hold the display's control
endpoint, or when a login surface has the keyboard.

## Examples

```msh
match (display-confirm) { true => "kept"; _ => "the preview had expired" }
match ($decision.keep and (display-confirm)) { true => "saved"; _ => { display-revert; "restored" } }
```

## Needs

A display, and the display's control endpoint.
The display's control endpoint is the desktop's own (`display_control`
in a unit's `give`): a session's top bar, dock, Settings and Activity
apps are given it.
A program without the control endpoint gets `false`.

## See also

- [`display-preview`](display-preview.md) to start a preview.
- [`display-revert`](display-revert.md) to give it up.
- [`display-info`](display-info.md) for the seconds left.
