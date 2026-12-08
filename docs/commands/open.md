# open

Read a whole file as text.

```sig
open [path: string]
    -> ok string | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

`open` is [`cat`](cat.md) under another name: it reads the file from
its first byte to its last and answers the text. A link is followed
to what it names.

In a program that has no `module` command, [`use`](use.md) reads its
file through `open`.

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
are the filesystem's and are not expected from `open`.

## Examples

```msh
open notes.txt
(open todo.txt)? | lines | first
match (open conf/app.txt) { ok $text => $text; err _ => "" }
```

## Needs

A view of a filesystem. It can read what is inside that view and
nothing outside it.

## See also

- [`cat`](cat.md), the same command.
- [`save`](save.md) and [`write`](write.md) to put text in a file.
- [`source`](source.md) to run a file and not only read it.
