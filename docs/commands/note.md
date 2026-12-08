# note

Show a line to the person watching, now.

```sig
note [line: string]
    -> bool
```

A command's result is shown when its line is done. `note` is for a line
that takes a while: it prints its text at once, so a function can say
what it is doing as it goes.

At a shell the line goes to the console. In a program with no console,
such as a script run as a unit, it goes to the program's log.

## Arguments

| Argument | |
|---|---|
| `line` | The text to show. |

## Answers

Always `true`.

## Examples

```msh
note ("fetching " + $f.name)
note "writing the boot partition and reading it back"
def slow-copy [from, to] { note ("copying " + $from); (open $from)? | save $to }
```

## Needs

Nothing. It writes to the console if the program has one and to its log
otherwise.

## See also

- [`confirm`](confirm.md) to ask a question.
- [`log`](log.md) to write to the log and nowhere else.
- [`echo`](echo.md) for a value that is the line's result.
