# log

Write a line to the system log.

```sig
log [text: string]
    -> nothing
```

`log` hands one line to the program's log and returns at once. It is
what a script uses to say something while it runs: inside a `gui`'s
`update`, for one, where the window is still open.

Only the first 200 bytes of the text are written.

## Arguments

| Argument | |
|---|---|
| `text` | The line to write. |

## Answers

Nothing. An argument that is not a string stops the line with `log: a
string is needed`.

## Examples

```msh
log "first-boot: this machine is set up"
log ("browser: saved " + $s.name + " " + (str $s.bytes))
log ("browser: download not saved: " + $e)
```

## Needs

The program's own log, which every shell and script holds.

## See also

- [`log-rows`](log-rows.md) to read the log back.
- [`echo`](echo.md) for output to the console.
