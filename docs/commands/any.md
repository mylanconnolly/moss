# any

Whether a function is true of at least one item.

```sig
any [f: function] (input: list)
    -> bool
```

Calls a function for each item and answers whether it was `true`
for at least one item. It stops as soon as the answer is known. For an empty
list the answer is `false`.

## Arguments

| Argument | |
|---|---|
| `f` | A function of one argument, or a block that uses `$it`. It must answer a `bool`. |
| input | A list or a table. Required. |

## Answers

A bool.

## Examples

```msh
> [1, 2, 3] | any { $it > 2 }
true
> [1, 2, 3] | any { $it > 0 }
true
> [] | any { $it > 0 }
false
```

## Needs

Nothing. It is part of the language.

## See also

- [`all`](all.md)
- [`find`](find.md)
- [`filter`](filter.md)
- [The msh language](../msh.md)
