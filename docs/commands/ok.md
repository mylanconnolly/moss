# ok

Make a result that says something worked.

```sig
ok [value?: any] (input?: any)
    -> result
```

A result holding a value. It is what a function answers to say it
succeeded, so that its caller must look before using the value. With
nothing given, an `ok` that holds nothing: success with no value to
report.

## Arguments

| Argument | |
|---|---|
| `value` | The value, when it is not taken from the pipe. Give one or the other. |
| input | The value, from the pipe. |

## Answers

A result. At a prompt an `ok` shows what it holds; inside a list
or an `echo` it is written `ok ...`.

## Examples

```msh
> ok 5
5
> echo (ok 5)
ok 5
> type (ok 5)
result
> (ok 5)? + 1
6
> def half [n] { if $n % 2 != 0 { err "odd" } else { ok ($n / 2) } }
> echo (half 4) (half 3)
ok 2 err odd
```

## Needs

Nothing. It is part of the language.

## See also

- [`err`](err.md)
- [`check`](check.md)
- [The msh language](../msh.md)
