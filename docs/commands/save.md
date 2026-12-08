# save

Write a pipeline's value, or a given text, to a file.

```sig
save [path: string, text?: any] (input?: any)
    -> ok nothing | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

`save` at the end of a pipeline writes what came down the pipe, in
the form it would have been shown in at a prompt: a table as aligned
columns, a list one item to a line, a string with a line end after
it. `> path` at the end of a pipeline is the same thing in another
spelling.

Given a second argument, `save` writes that instead and ignores the
pipe; then it is [`write`](write.md). With neither it stops the line
with `save: nothing to save`.

The file is made if it is not there and replaced if it is. The folder
it goes in must exist.

## Arguments

| Argument | |
|---|---|
| `path` | The file to write, counted from the top of the view this program was given. A path beginning `@NAME/` is inside a share that was accepted under that name. |
| `text` | Optional. What to write, as `write` would: a string unchanged, any other value in its one-line form. Left out, the input is written. |
| input | The value to write when `text` is left out, written as a prompt would show it. |

## Answers

`ok` with nothing when the file holds the text.

`err denied` when the view is read-only, or the path is a folder. `err
not_found` when the folder it would go in is not there. `err bad_path`
for a path that is not one, or a name longer than 56 bytes. `err
exists` when the name is a link that names nothing. `err no_space`
when the volume has no room for the new contents beside the old; the
old file is kept, as it is after any failure: the file is replaced
whole or not at all, as [`write`](write.md) describes. `err io` when
the disk fails.
The other words are the filesystem's and are not expected from `save`.

## Examples

```msh
ls? | where size > 1mb | get name | save big-files.txt
ls? | sort-by size > listing.txt
(cat draft.txt)? | save draft.bak
match ("a line of text" | save note.txt) { ok _ => "saved"; err $e => $e }
```

## Needs

A view of a filesystem that allows writing. With a read-only view
every `save` answers `err denied`.

## See also

- [`write`](write.md) for text given as an argument.
- [`cat`](cat.md) to read the file back.
- [Saving a value](../msh-pipelines.md#saving-what-a-pipeline-made) in the language guide.
