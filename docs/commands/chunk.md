# chunk

The items of a list, so many at a time.

```sig
chunk [size: int] (input: list)
    -> list
```

Cuts a list into lots of `size` items, each lot a list, in order. The
last lot holds what was left, which may be fewer.

It is how a run of bytes becomes frames of a fixed length, and how a
long list is dealt with a page at a time. Like the other verbs of a
pipeline it makes a lot when one is asked for: over a list without
end, or a connection, it takes only the items of the lots that are
taken.

## Arguments

| Argument | |
|---|---|
| `size` | How many items go in each lot: 1 or more. |
| input | A list or a table. Required. |

## Answers

A list of lists. Lots of records of one shape are tables.

## Examples

```msh
> range 0 7 | chunk 3
[0, 1, 2]
[3, 4, 5]
[6]
> range 0 | chunk 4 | first 2
[0, 1, 2, 3]
[4, 5, 6, 7]
> [0x7e, 1, 0, 9, 0x7e, 2, 0, 0] | chunk 4 | map { match $it { [0x7e, $kind, ..$rest] => $kind; _ => 0 } }
1
2
> [] | chunk 2 | len
0
> [1] | chunk 0
error: chunk: size is 0; it is how many items go in each, 1 or more
```

## Needs

Nothing. It is part of the language.

## See also

- [`first`](first.md), [`take-while`](take-while.md)
- [`recv-bytes`](recv-bytes.md) for a connection's bytes.
- [`to-ints`](to-ints.md) for bytes already in hand.
- [When the work is done](../msh-pipelines.md#when-the-work-is-done)
