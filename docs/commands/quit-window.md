# quit-window

Ask a running window to close itself.

```sig
quit-window [title: string]
    -> ok string | err string
```

`quit-window` asks the compositor to send the window with that title
the same request its close button sends. The application decides what
happens next: an editor may first ask about unsaved work.

The command returns as soon as the request is accepted. It does not
wait for the window to go. Each call writes a line to the log. Only
the first 16 bytes of the title are sent.

## Arguments

| Argument | |
|---|---|
| `title` | The title of the window to ask. |

## Answers

`ok` with the title when the request was accepted.

`err "not running"` when no window has that title. `err "already
asked"` when a request to that window is still waiting to be
delivered. `err "not allowed"` when the window is a login surface, or
the endpoint this program holds is not the desktop's. `err "no
display"` when the compositor did not answer.

A program that holds no control endpoint at all does not get a
result: the line stops with `quit-window: this program holds no
display control`.

## Examples

```msh
match (quit-window $w) { ok _ => "asked"; err $e => $e }
(quit-window "Settings")?
quit-window Console
```

## Needs

A display, and the display's control endpoint.
The display's control endpoint is the desktop's own (`display_control`
in a unit's `give`): a session's top bar, dock, Settings and Activity
apps are given it.

## See also

- [`restore-window`](restore-window.md) to bring a window forward.
- [`toggle-window`](toggle-window.md) to hide or show one.
- [`unit-stop`](unit-stop.md) to stop an application that will not close.
