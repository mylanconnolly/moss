# get

Take one field of a record, or one column of a table.

```sig
get [field: string] (input: any)
    -> any
```

From a record, the value of the field. From a table, that column
as a list. It is the pipeline form of writing a dot after a value:
`$r | get name` and `$r.name` are the same.

A list of records that all have the same fields is read by column like
a table.

## Arguments

| Argument | |
|---|---|
| `field` | The field or column name. |
| input | A record or a table. Required. |

## Answers

The field's value, or a list of the column's values. A record or
table without it is an error. An item of a plain list is reached with
a dot and its position, `$list.0`, not with `get`.

## Examples

```msh
> let files = [{ name: notes.txt, kind: file, size: 27 }, { name: big.bin, kind: file, size: 8192 }, { name: sub, kind: dir, size: 0 }]
> $files | get name
notes.txt
big.bin
sub
> { name: moss, cores: 4 } | get cores
4
> $files | first | get size
27
> { a: 1 } | get b
error: no field 'b'
```

## Needs

Nothing. It is part of the language.

## See also

- [`select`](select.md)
- [`keys`](keys.md)
- [The msh language](../msh.md)
