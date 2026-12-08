# cat

Read a whole file as text.

```sig
cat [path: string]
    -> ok string | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

`cat` reads the file from its first byte to its last and answers the
text. A link is followed to what it names. It is the same command as
[`open`](open.md).

## Arguments

| Argument | |
|---|---|
| `path` | The file to read, counted from the top of the view this program was given. A path beginning `@NAME/` is inside a share that was accepted under that name. |

## Answers

`ok` with the file's text as one string.

`err not_found` when there is no such file, or the path is a link that
names nothing. `err denied` when the path is a folder. `err bad_path`
for a path that is not one: a leading `/`, a `.` or `..` part, or more
than 256 bytes. `err io` when a read fails part way. The other words
are the filesystem's and are not expected from `cat`.

## Examples

```msh
cat notes.txt
(cat notes.txt)? | lines | len
match (cat conf/app.txt) { ok $text => $text; err _ => "" }
cat @docs/readme.txt
```

## Needs

A view of a filesystem. It can read what is inside that view and
nothing outside it.

## See also

- [`open`](open.md), the same command under another name.
- [`write`](write.md) and [`save`](save.md) to put text in a file.
- [`stat`](stat.md) for a file's size without reading it.
- [`lines`](lines.md) to work on the text a line at a time.
