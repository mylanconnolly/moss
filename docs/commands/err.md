# err

Make a result that says something failed, and why.

```sig
err [value?: any] (input?: any)
    -> result
```

A result holding the reason for a failure. The reason can be any
value: a word, a sentence, a record with details. A caller takes it
apart with `match`, passes it on with `?`, or lets it stop the line.

## Arguments

| Argument | |
|---|---|
| `value` | The reason, when it is not taken from the pipe. Give one or the other. |
| input | The reason, from the pipe. |

## Answers

A result. At a prompt it is shown as `err` and its reason.

## Examples

```msh
> err "no such thing"
err no such thing
> err not_found
err not_found
> match (err not_found) { ok $v => $v; err not_found => "missing"; err $e => $e }
missing
> (err "stop")?
error: unhandled err stop
> err { code: 7, what: "disk full" }
err {code: 7, what: disk full}
```

## Needs

Nothing. It is part of the language.

## See also

- [`ok`](ok.md)
- [The msh language](../msh.md)
