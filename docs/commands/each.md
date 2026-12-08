# each

Does something for every item, and answers nothing.

```sig
each [f: function] (input: list)
    -> nothing
```

Calls a function for each item in turn, for what the function does:
a file written, a message sent, a line noted. What the function
answers is dropped, and `each` itself answers nothing.

It always goes through every item. Nothing is kept, so a list of any
length is gone through in the memory one item takes.

Use [`map`](map.md) when the answers are wanted.

## Arguments

| Argument | |
|---|---|
| `f` | A function of one argument, or a block that uses `$it`. |
| input | A list or a table. Required. |

## Answers

Nothing.

## Examples

```msh
> [1, 2, 3] | each { $it * 2 }
> type ([1, 2, 3] | each { $it * 2 })
nothing
> 5 | each { $it }
error: each: input is 5, not list
```

At a prompt, with files:

```msh
ls | where type == file | each { rm $it.name }
```

## Needs

Nothing. It is part of the language.

## See also

- [`map`](map.md)
- [`eager`](eager.md)
- [When the work is done](../msh-pipelines.md#when-the-work-is-done)
