# reduce

Work a list down to one value.

```sig
reduce [init: any, f: function] (input: list)
    -> any
```

Starts with a value, then for each item replaces it with what a
function makes of the value so far and the item. What is left after
the last item is the answer. In a block the value so far is `$acc` and
the item is `$it`; a function of two arguments is given them in that
order.

It is how a list is summed, or its largest item found, or any other
single thing computed from all of it.

## Arguments

| Argument | |
|---|---|
| `init` | The value to start from, which is also the answer for an empty list. |
| `f` | A function of two arguments (so far, item), or a block that uses `$acc` and `$it`. |
| input | A list or a table. Required. |

## Answers

Whatever the function last answered.

## Examples

```msh
> [1, 2, 3, 4] | reduce 0 { $acc + $it }
10
> [3, 9, 2] | reduce 0 { if $it > $acc { $it } else { $acc } }
9
> [a, b, c] | reduce "" { $acc + $it }
abc
> [1, 2, 3] | reduce 0 (fn [sum, x] { $sum + $x })
6
> [] | reduce 7 { $acc + $it }
7
```

## Needs

Nothing. It is part of the language.

## See also

- [`map`](map.md)
- [`filter`](filter.md)
- [The msh language](../msh.md)
