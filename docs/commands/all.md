# all

Whether a function is true of every item.

```sig
all [f: function] (input: list)
    -> bool
```

Calls a function for each item and answers whether it was `true`
for every item. It stops as soon as the answer is known. For an empty
list the answer is `true`.

## Arguments

| Argument | |
|---|---|
| `f` | A function of one argument, or a block that uses `$it`. It must answer a `bool`. |
| input | A list or a table. Required. |

## Answers

A bool.

## Examples

```msh
> [1, 2, 3] | all { $it > 2 }
false
> [1, 2, 3] | all { $it > 0 }
true
> [] | all { $it > 0 }
true
```

## Needs

Nothing. It is part of the language.

## See also

- [`any`](any.md)
- [`find`](find.md)
- [`filter`](filter.md)
- [The msh language](../msh.md)
