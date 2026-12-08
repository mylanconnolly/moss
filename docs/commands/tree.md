# tree

Draw a folder and everything under it as text.

```sig
tree [path?: string, ...: any]
    -> string
```

`tree` answers a drawing: the folder's path on the first line (`.`
for the top of the view), then every entry under it, indented with
line-drawing characters. A folder's name ends in `/` and its contents
follow it. A link is marked ` -> ?`: what it names is not shown.

It goes 8 folders deep unless told otherwise. Entries come in the
order the filesystem keeps them.

The answer is text for reading, not a table. To work on entries, use
[`ls`](ls.md).

## Arguments

| Argument | |
|---|---|
| `path` | The folder to draw. Left out, the top of the view this program was given. A path beginning `@NAME/` is inside a share that was accepted under that name. |
| `--depth N` | Optional, before or after the path: how many folders deep to go. `N` is a whole number. `--depth 1` shows the folder's own entries only. |

If more than one path is given, the last is drawn.

## Answers

A string, not a result. A folder that cannot be listed, or a path
that is not there, is drawn with nothing under it and no error is
given.

## Examples

```msh
tree
tree notes
tree --depth 2
tree drafts --depth 1 > drafts.txt
```

## Needs

A view of a filesystem. It draws what is inside that view and nothing
outside it.

## See also

- [`ls`](ls.md) for one folder as a table.
- [`stat`](stat.md) for one entry.
- [`readlink`](readlink.md) for what a link names.
