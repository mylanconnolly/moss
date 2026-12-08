# save-as

Ask the user where to save some data, and save it there.

```sig
save-as [name: string, data: any]
    -> ok { bytes: int, name: string } | err string
```

`save-as` opens the session's Save dialog with `name` filled in as
the suggestion. The user chooses a place and a name, or cancels. The
data is written where they chose, by the file picker and not by the
script: the script needs no view of the home, and learns only the
name that was chosen.

This is how a download is saved. At most 256 KiB can be saved this
way.

## Arguments

| Argument | |
|---|---|
| `name` | The file name to suggest in the dialog. |
| `data` | What to save: a string or bytes. Any other value stops the line. |

## Answers

`ok` with a record: `bytes`, how many were saved, and `name`, the
name the user chose in the dialog.

`err cancelled` when the user closed the dialog without saving. The
other errs are sentences, each beginning `save-as:`. They say that
the session has no file picker, that the picker did not answer, that
the data is too large for the picker (256 KiB), that the picker saves
UTF-8 text only, that the place is read-only, that there is no room
on the volume, that the save may not have completed, or that the save
was refused.

## Examples

```msh
save-as notes.txt "first line"
match (save-as report.txt $text) { ok $f => (note ("saved " + $f.name)); err cancelled => nothing; err $e => (note $e) }
match (fetch $url) { ok $r => (save-as $name $r.body); err $e => (err $e) }
```

## Needs

The session's file picker, given by a unit file under the tag
`picker`. The browser, the editor and the file explorer of a
graphical session have it. A script without one gets the err that
says so. A shell does not have this command.

## See also

- [`save`](save.md), [`write`](write.md) to write a file through a view the script already holds.
- [`edit-file`](edit-file.md) to open a file in the editor.
- [`fetch`](fetch.md) for getting what is to be saved.
