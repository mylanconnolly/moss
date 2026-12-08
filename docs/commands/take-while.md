# take-while

The items up to the first that fails a test.

```sig
take-while [f: function] (input: list)
    -> list
```

Calls a function for each item in turn and keeps the items for as long
as it answers `true`. At the first item for which it does not, it
stops: that item and everything after it are left out, and the
function is not asked about them.

This is how a pipeline stops early. The language has no `break`.

## Arguments

| Argument | |
|---|---|
| `f` | A function of one argument, or a block that uses `$it`. It must answer a `bool`. |
| input | A list or a table. Required. |

## Answers

The leading items that passed, in their order: a list for a list, a
table for a table. An empty one when the first item fails.

## Examples

```msh
> [1, 2, 5, 1] | take-while { $it < 3 }
1
2
> [5, 1, 2] | take-while { $it < 3 } | len
0
> "one two stop three" | split | take-while { $it != stop }
one
two
> [{ day: 1, ok: true }, { day: 2, ok: false }, { day: 3, ok: true }] | take-while { $it.ok } | get day
1
> [1, 2] | take-while { $it }
error: take-while: condition is a int, not a bool
```

## Needs

Nothing. It is part of the language.

## See also

- [`skip-while`](skip-while.md)
- [`filter`](filter.md)
- [`find`](find.md)
- [`first`](first.md)
- [Pipelines and verbs](../msh-pipelines.md#take-while-and-skip-while)
