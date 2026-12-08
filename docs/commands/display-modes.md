# display-modes

List the resolutions the display offers.

```sig
display-modes
    -> list
```

`display-modes` asks the compositor for each resolution it offers and
answers with them as rows ready for a `gui` list: the settings app
puts the answer straight into one.

At most 32 are asked for. A resolution the same as the one before it
is left out.

## Arguments

None.

## Answers

A list of records, one a resolution:

- `id`: the resolution as text like `1920x1200`, which is what
  `display-preview` takes.
- `cells`: a list of one string, the resolution as it is shown, like
  `1920 × 1200`.

When the compositor does not answer, the list is empty.

## Examples

```msh
(display-modes) | get id
{ kind: "list", id: "resolution", key: "modes", h: 200, rows: (display-modes) }
(display-modes) | len
```

## Needs

A display (`display` in a unit's `give`): without one the command
does not exist. Any program with a window can ask. The serial system
shell cannot.

## See also

- [`display-info`](display-info.md) for the resolution now.
- [`display-preview`](display-preview.md) to try one of these.
- [`gui`](gui.md) for the list the rows fit.
