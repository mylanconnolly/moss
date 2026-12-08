# merge

Lay one record's fields over another's.

```sig
merge [changes: record] (input: record)
    -> record
```

A record with the fields of its input, changed and added to by the
fields of its argument. A field in both takes the argument's value and
keeps the place it had. A field only in the argument goes on the end.
Neither record is altered: values never are.

It is how one field of a record is "changed".

## Arguments

| Argument | |
|---|---|
| `changes` | A record of the fields to set. |
| input | The record to start from. Required. |

## Answers

A record.

## Examples

```msh
> { a: 1, b: 2 } | merge { b: 3, c: 4 }
a: 1
b: 3
c: 4
> let host = { name: moss, up: false }
> $host | merge { up: true }
name: moss
up:   true
> $host
name: moss
up:   false
> { a: 1 } | merge 5
error: merge: changes is 5, not record
```

## Needs

Nothing. It is part of the language.

## See also

- [`select`](select.md)
- [`keys`](keys.md)
- [The msh language](../msh.md)
