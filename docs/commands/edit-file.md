# edit-file

Open a file in the Editor application.

```sig
edit-file [path: string]
    -> ok nothing | err string
```

`edit-file` hands one file to Editor and brings Editor's window to
the front, starting Editor if it is not running. Editor is given that
one document and not the folder it is in. If the view is read-only,
so is what Editor is given.

It answers when the file has been handed over, not when the person
has finished with it.

## Arguments

| Argument | |
|---|---|
| `path` | The file to open, counted from the top of the view this program was given. It cannot be empty, end in `/` or be longer than 256 bytes. |

## Answers

`ok` with nothing when the file was handed to Editor.

`err` with a sentence written to be shown to the person, not a word
to match on. It says the file could not be opened and why, for one:
`Opening in Editor is unavailable in this session.` when this program
was not given the means, or that the file is not text (whatever its
size: nothing here opens its kind), is too large for Editor, or is no
longer there.

## Examples

```msh
edit-file notes.txt
(edit-file drafts/letter.txt)?
match (edit-file $path) { ok _ => ""; err $why => $why }
```

## Needs

A view of a filesystem holding the file, and the desktop's means of
handing a document to another application. A script run by the
system's script runner in a desktop session can have them. An
interactive shell does not, and always answers the `unavailable`
sentence.

## See also

- [`cat`](cat.md) to read a file as text in the script itself.
- [`fs-rows`](fs-rows.md) for the list a file is picked from.
- [The desktop](../desktop.md).
