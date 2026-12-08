# toggle-window

Show, raise or hide a running window by its title.

```sig
toggle-window [title: string]
    -> ok string | err string
```

`toggle-window` is what a click on a running application's place in
the dock does. A hidden window comes back. A window behind others
comes forward. The window already in front is hidden.

Because it can hide a window, it goes through the display's control
endpoint and not the ordinary one. Only the first 16 bytes of the
title are sent.

## Arguments

| Argument | |
|---|---|
| `title` | The title of the window. |

## Answers

`ok` with the title when a window matched and was shown, raised or
hidden.

`err "not running"` when no window has that title. It is also the
answer when the compositor refuses the request or does not answer.

A program that holds no control endpoint does not get a result: the
line stops with `toggle-window: this program holds no display for
it`.

## Examples

```msh
match (toggle-window $ev.title) { ok _ => { { } }; _ => { launch $ev.unit; { } } }
toggle-window "Settings"
```

## Needs

A display, and the display's control endpoint.
The display's control endpoint is the desktop's own (`display_control`
in a unit's `give`): a session's top bar, dock, Settings and Activity
apps are given it.

## See also

- [`restore-window`](restore-window.md), which only shows and needs no control endpoint.
- [`quit-window`](quit-window.md) to ask a window to close.
- [`apps`](apps.md) for each application's window title.
- [`launch`](launch.md) for when it is not running.
