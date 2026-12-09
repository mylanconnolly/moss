# view-file

Open a picture in the Pictures application.

```sig
view-file [path: string]
    -> ok nothing | err string
```

`view-file` hands one picture to Pictures and brings its window to
the front, starting Pictures if it is not running. Pictures is given
that one file to read and not the folder it is in.

The file must be a PNG, a JPEG or a GIF, and no larger than 48 MB.
What it is called does not decide that: the file's first bytes do,
and a text file named `x.png` is refused.

It answers when the file has been handed over, not when the person
has finished looking.

## Arguments

| Argument | |
|---|---|
| `path` | The picture to open, counted from the top of the view this program was given. It cannot be empty, end in `/` or be longer than 256 bytes. |

## Answers

`ok` with nothing when the picture was handed to Pictures.

`err` with a sentence written to be shown to the person, not a word
to match on. It says the picture could not be opened and why, for
one: `Opening in Pictures is unavailable in this session.` when this
program was not given the means, `This file is not a PNG, JPEG or GIF
picture.`, that it is too large, or that it is no longer there.

## Examples

```msh
view-file holiday.jpg
(view-file scans/receipt.png)?
match (view-file $path) { ok _ => ""; err $why => $why }
```

## Needs

A view of a filesystem holding the file, and the desktop's means of
handing a picture to the viewer. Files has both. An interactive shell
does not, and always answers the `unavailable` sentence.

## See also

- [`edit-file`](edit-file.md) for a text file, to the Editor.
- [`picture-info`](picture-info.md) for what the viewer was handed.
- [The desktop](../desktop.md).
