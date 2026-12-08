# appearance

Report the theme, contrast and colours now in effect.

```sig
appearance
    -> record
```

`appearance` asks the font service which appearance it is applying
now, after the system's settings and the user's are merged. A
settings app shows it; a script can check what a `sessionfont` push
really took.

## Arguments

None.

## Answers

A record:

- `theme`: `dark` or `light`.
- `contrast`: `normal` or `high`.
- `colors`: `default` or `cb-safe`.
- `theme_locked`, `contrast_locked`, `colors_locked`: `true` when
  the system's settings fix that choice and a user's layer cannot
  change it.

A program with no font service, or one that does not answer, gets
`dark`, `normal`, `default` and nothing locked.

## Examples

```msh
(appearance) | get theme
(appearance) | get ($k + "_locked")
let a = (appearance)
{ kind: "toggle", id: "dark", label: "Dark appearance", on: ($a.theme == "dark"), disabled: $a.theme_locked }
```

## Needs

A display (`display` in a unit's `give`): without one the command
does not exist. The answer comes from the font service (`font`). The
serial system shell has neither.

## See also

- [`sessionfont`](sessionfont.md) to change the appearance for the session.
- [`gui`](gui.md) for the windows that follow it.
- [The desktop](../desktop.md).
