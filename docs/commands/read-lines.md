# read-lines

A file's lines, read as they are asked for and never all at once.

```sig
read-lines [path: string]
    -> ok [string] | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

Answers the lines of a file as a list. The list is
[still to be made](../msh-pipelines.md#when-the-work-is-done): the
file is read a piece at a time (16 KB) as the pipeline asks for lines,
and a line is given back when the pipeline is done with it. So a file
far larger than the memory a line or a script has can be counted,
searched and summed.

That holds as long as the pipeline ends in something that does not
keep every line: `len`, `reduce`, `each`, `find`, `any`, `all`,
`join`, `first`, a `for`. Bound with `let`, shown at a prompt, sorted
or reversed, the lines are all in memory, as with any list.

A line's end (`\n`) is not part of the line. The last line is a line
whether or not the file ends with one. A file that is not text is
read the same way, cut at every byte 10.

Use [`cat`](cat.md) for a small file wanted as one string: it is one
call, where this is a step for every line. A few hundred lines either
way is nothing; the point of `read-lines` is the file that does not
fit, or the answer that is in its first lines.

## Arguments

| Argument | |
|---|---|
| `path` | The file to read, counted from the top of the view this program was given. |

## Answers

`ok` with the list of lines, as strings.

`err not_found` when there is no such file. `err denied` when the path
is a folder. Whether the file can be read is answered at once. A
failure later, while it is being walked (the file removed meanwhile,
the disk failing), is an error that ends the line.

Walking the list twice reads the file twice.

## Examples

```msh
(read-lines state/big.log)? | len
(read-lines state/big.log)? | filter { ($it | split " " | first) == "error" } | first 5
(read-lines state/big.log)? | reduce 0 { $acc + ($it | len) }
for l in (read-lines notes.txt)? { note $l }
match (read-lines none.txt) { ok $ls => ($ls | len); err $e => $e }
```

## Needs

A view of a filesystem.

## See also

- [`cat`](cat.md) for the whole file as one string.
- [`lines`](lines.md) to cut a string you already have.
- [`append`](append.md) to add lines to a file.
- [When the work is done](../msh-pipelines.md#when-the-work-is-done)
