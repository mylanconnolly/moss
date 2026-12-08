# skip-while

The items from the first that fails a test.

```sig
skip-while [f: function] (input: list)
    -> list
```

Calls a function for each item in turn and drops the items for as long
as it answers `true`. From the first item for which it does not, it
keeps everything, without asking about the rest. It is the other half
of [`take-while`](take-while.md): the two together are the whole list.

## Arguments

| Argument | |
|---|---|
| `f` | A function of one argument, or a block that uses `$it`. It must answer a `bool`. |
| input | A list or a table. Required. |

## Answers

The items from the first that did not pass, in their order: a list for
a list, a table for a table.

## Examples

```msh
> [1, 2, 5, 1] | skip-while { $it < 3 }
5
1
> [1, 2] | skip-while { $it < 3 } | len
0
> "# a note\n# another\nlet x = 1\n# kept" | lines | skip-while { ($it | split | first) == "#" }
let x = 1
# kept
> let xs = [1, 2, 5, 1]; ($xs | take-while { $it < 3 }) + ($xs | skip-while { $it < 3 }) == $xs
true
```

## Needs

Nothing. It is part of the language.

## See also

- [`take-while`](take-while.md)
- [`filter`](filter.md)
- [`last`](last.md)
- [Pipelines and verbs](../msh-pipelines.md#take-while-and-skip-while)
