# sort-by

Put a table's rows in the order of one column.

```sig
sort-by [column: string, ...: "--desc"] (input: table)
    -> table
```

The rows of a table, ordered by the values in one column, smallest
first. Numbers order by value and strings byte by byte, so capitals
come before small letters. Rows that are equal in that column keep the
order they came in.

A list of records that all have the same fields is treated as a table.
A list of anything else is refused: `sort-by` needs a column to sort
by.

## Arguments

| Argument | |
|---|---|
| `column` | The column to order by. |
| `--desc` | After the column: largest first. |
| input | A table. Required. |

## Answers

A table. Naming a column the table does not have is an error.

## Examples

```msh
> let files = [{ name: notes.txt, kind: file, size: 27 }, { name: big.bin, kind: file, size: 8192 }, { name: sub, kind: dir, size: 0 }]
> $files | sort-by size
name       kind  size
---------  ----  ----
sub        dir   0
notes.txt  file  27
big.bin    file  8192
> $files | sort-by size --desc | get name
big.bin
notes.txt
sub
> $files | sort-by name | first 1
name     kind  size
-------  ----  ----
big.bin  file  8192
> $files | sort-by colour
error: sort-by: no column 'colour'
> [3, 1, 2] | sort-by size
error: sort-by: input is a list, not table
```

## Needs

Nothing. It is part of the language.

## See also

- [`sort`](sort.md)
- [`reverse`](reverse.md)
- [`select`](select.md)
- [`where`](where.md)
- [The msh language](../msh.md)
