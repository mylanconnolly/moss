# keys

The field names of a record, or the column names of a table.

```sig
keys (input: table | record)
    -> [string]
```

A list of strings: a record's field names in the order the record
has them, or a table's column names. A list of records that all have
the same fields is treated as a table.

## Arguments

| Argument | |
|---|---|
| input | A record or a table. Required. |

## Answers

A list of strings.

## Examples

```msh
> { name: moss, cores: 4 } | keys
name
cores
> let files = [{ name: notes.txt, kind: file, size: 27 }, { name: big.bin, kind: file, size: 8192 }, { name: sub, kind: dir, size: 0 }]
> $files | keys
name
kind
size
> [1, 2] | keys
error: keys: input is a list, not table | record
```

## Needs

Nothing. It is part of the language.

## See also

- [`get`](get.md)
- [`select`](select.md)
- [The msh language](../msh.md)
