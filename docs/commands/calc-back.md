# calc-back

Take the last character off a sum.

```sig
calc-back [expression: string]
    -> string
```

`calc-back` answers the text without its last character: a whole
character, so `1÷` becomes `1` and not half of a `÷`. It is the
Calculator's delete key, for a script that builds a sum a key at a
time.

## Arguments

| Argument | |
|---|---|
| `expression` | The text. |

## Answers

The shorter text. Empty text stays empty.

## Examples

```msh
calc-back "12+3"
```

## Needs

Nothing.

## See also

- [`calc`](calc.md).
