# collect

A list of results as one result.

```sig
collect (input: list)
    -> result
```

Given a list whose items are all results, answers `ok` with a list of
what each `ok` held, or the first `err` it meets. It is how many
things that can each fail are asked for as a whole.

The usual shape is a `map` whose block answers a result, then
`collect`, then `?`:

```msh
def all-ints [texts] { ($texts | map { int $it } | collect)? }
```

The `?` here is outside the block, so an `err` ends `all-ints`. A `?`
written inside the block would end only that turn of the block, since
a block is a function of its own.

## Arguments

| Argument | |
|---|---|
| input | A list of results. Required. |

## Answers

`ok` with the values in order, or the first `err` unchanged. An empty
list is `ok` with an empty list. An item that is not a result is an
error that says which.

## Examples

```msh
> echo (["1", "2", "3"] | map { int $it } | collect)
ok [1, 2, 3]
> echo (["1", "x", "y"] | map { int $it } | collect)
err not a number: x
> (["1", "2", "3"] | map { int $it } | collect)? | reduce 0 { $acc + $it }
6
> def total [texts] { let ns = ($texts | map { int $it } | collect)?; ok ($ns | reduce 0 { $acc + $it }) }
> echo (total ["4", "5"]) (total ["4", "five"])
ok 9 err not a number: five
> echo ([] | collect)
ok []
> [(ok 1), 2] | collect
error: collect: item 1 is a int, not a result
```

## Needs

Nothing. It is part of the language.

## See also

- [`map`](map.md)
- [`ok`](ok.md) and [`err`](err.md)
- [When things fail](../msh-errors.md#many-results-at-once-collect)
