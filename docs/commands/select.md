# select

Keep only the named columns of a table, or fields of a record.

```sig
select [column: string, ...: string] (input: table | record)
    -> table | record
```

For a table, a table with only the columns named, in the order
named. For a record, a record with only those fields. It is how a wide
table is cut down to what you want to look at, and how columns are put
in a different order.

## Arguments

| Argument | |
|---|---|
| `column` | The first column or field to keep. |
| `...` | Any more, in the order wanted. |
| input | A table or a record. Required. |

## Answers

A table or a record, as its input was. Naming a column or field
that is not there is an error.

## Examples

```msh
> let files = [{ name: notes.txt, kind: file, size: 27 }, { name: big.bin, kind: file, size: 8192 }, { name: sub, kind: dir, size: 0 }]
> $files | select name size
name       size
---------  ----
notes.txt  27
big.bin    8192
sub        0
> $files | select size name | first 1
size  name
----  ---------
27    notes.txt
> { a: 1, b: 2, c: 3 } | select c a
c: 3
a: 1
> $files | select colour
error: select: no column 'colour'
```

## Needs

Nothing. It is part of the language.

## See also

- [`get`](get.md)
- [`keys`](keys.md)
- [`sort-by`](sort-by.md)
- [The msh language](../msh.md)
