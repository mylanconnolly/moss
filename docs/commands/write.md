# write

Put text in a file, replacing what it held.

```sig
write [path: string, text: any]
    -> ok nothing | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

`write` makes the file if it is not there and replaces its contents
if it is. A string is written as it is, with no line end added. Any
other value is written in its one-line form.

The folder the file goes in must exist. The file is replaced whole or
not at all: the text is written to a new file beside it, which is then
renamed over the old one in one step. A write that fails on the way
leaves the old file exactly as it was. While it is being written the
new file is in the same folder under a name beginning `.~`; one left
behind by a machine that lost power may be removed.

A link is the exception: it is written through, in place, since
renaming over it would replace the link and not the file it names.

## Arguments

| Argument | |
|---|---|
| `path` | The file to write, counted from the top of the view this program was given. A path beginning `@NAME/` is inside a share that was accepted under that name. |
| `text` | What to write. A string goes in unchanged; any other value as its one-line form. |

## Answers

`ok` with nothing when the file holds the text.

`err denied` when the view is read-only, or the path is a folder. `err
not_found` when the folder it would go in is not there. `err bad_path`
for a path that is not one, or a name longer than 56 bytes. `err
exists` when the name is a link that names nothing. `err no_space`
when the volume has no room for the new contents beside the old; the
old file is kept. `err io` when the disk fails. The
other words are the filesystem's and are not expected from `write`.

## Examples

```msh
write notes.txt "milk, eggs\n"
(write count.txt 42)?
match (write conf/name.txt moss) { ok _ => "saved"; err $e => $e }
write @shared/hello.txt "hello"
```

## Needs

A view of a filesystem that allows writing. With a read-only view
every `write` answers `err denied`.

## See also

- [`save`](save.md) to write what a pipeline produced.
- [`cat`](cat.md) to read it back.
- [`sync`](sync.md) to have it on the disk before going on.
- [`mkdir`](mkdir.md) for the folder to put it in.
