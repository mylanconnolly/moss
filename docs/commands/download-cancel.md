# download-cancel

Stop a download that is under way.

```sig
download-cancel [id: string]
    -> bool
```

`download-cancel` asks the window's broker to stop the download with
that id, as [`download-start`](download-start.md) answered it. The
connection is closed, the staging file beside the chosen name is
removed, and nothing is left under the name. Its last `transfer`
event then says `cancelled`.

A download whose Save dialog is still up stops when the dialog closes,
whatever the user chose there.

## Arguments

| Argument | |
|---|---|
| `id` | The download's id, such as `d3`. |

## Answers

`true` when a download with that id was under way and has been asked
to stop. `false` for an id that names none, or one that has already
ended.

An argument that is not a string stops the line with
`download-cancel: a download's id is needed`.

## Examples

```msh
download-cancel d3
match (download-cancel $row.id) { true => "stopping"; _ => "already over" }
if (download-cancel $id) { log ("cancelling " + $id) }
```

## Needs

A display (`display` in a unit's `give`): without one the command does
not exist. It reaches only the downloads of the program that calls it.

## See also

- [`download-start`](download-start.md) starts one.
- [The web](../web.md).
