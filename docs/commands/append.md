# append

Add text at the end of a file.

```sig
append [path: string, text: any]
    -> ok nothing | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

`append` makes the file if it is not there, and otherwise leaves what
it holds and puts the text after it. A string is added as it is, with
no line end: put the `\n` in when lines are wanted. Any other value is
added in its one-line form.

It is how a file is built a piece at a time: a log, or a file larger
than the memory one line has.

Unlike [`write`](write.md), the file is changed in place. What was
there is never lost, but an `append` that fails on the way (the volume
fills) can leave part of the new text at the end.

## Arguments

| Argument | |
|---|---|
| `path` | The file to add to, counted from the top of the view this program was given. |
| `text` | What to add. A string goes in unchanged; any other value as its one-line form. |

## Answers

`ok` with nothing when the text is in the file.

`err denied` when the view is read-only, or the path is a folder. `err
not_found` when the folder it would go in is not there. `err no_space`
when the volume has no room. `err io` when the disk fails.

## Examples

```msh
append state/log.txt "started\n"
(append state/log.txt "line ${n}\n")?
for i in (range 0 3) { append out.txt ((str $i) + "\n") }
```

## Needs

A view of a filesystem that allows writing.

## See also

- [`write`](write.md) to replace a file's contents.
- [`read-lines`](read-lines.md) to read a file a line at a time.
- [`save`](save.md) to write what a pipeline produced.
