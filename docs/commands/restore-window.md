# restore-window

Bring a running window forward by its title.

```sig
restore-window [title: string]
    -> ok string | err string
```

`restore-window` asks the compositor to show and focus the window
with that title. A minimized window is unhidden. It never hides or
creates a window, so any program with a display may ask.

Only the first 16 bytes of the title are sent.

## Arguments

| Argument | |
|---|---|
| `title` | The title of the window to bring forward. |

## Answers

`ok` with the title when a window matched.

`err "not running"` when no window has that title, or the compositor
did not answer.

An argument that is not a string stops the line with `restore-window:
a window title expected`.

## Examples

```msh
match (restore-window $w) { ok _ => "shown"; err _ => { launch $unit; "started" } }
restore-window "Settings"
(restore-window Activity)?
```

## Needs

A display (`display` in a unit's `give`): without one the command
does not exist. The serial system shell does not have it.

## See also

- [`toggle-window`](toggle-window.md), which can also hide the window.
- [`quit-window`](quit-window.md) to ask it to close.
- [`apps`](apps.md) for each application's window title.
