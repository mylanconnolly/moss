# fs-parent

Give the path of the folder that holds a path.

```sig
fs-parent [path: string]
    -> string
```

`fs-parent` cuts a path at its last `/` and answers what is before
it. It works on the text alone: it does not ask the filesystem, and
the path need not exist.

## Arguments

| Argument | |
|---|---|
| `path` | A path, as the other file commands take it. |

## Answers

A string: the path without its last part. A path with no `/` in it
answers the empty string, which the file commands read as the top of
the view.

## Examples

```msh
fs-parent notes/2026/january.txt
ls (fs-parent $path)
let up = (fs-parent $here)
(fs-rows (fs-parent drafts/old))?
```

## Needs

Nothing beyond a program that has the file commands. It reads no
file.

## See also

- [`fs-rows`](fs-rows.md) and [`ls`](ls.md) to list the folder it
  names.
