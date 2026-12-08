# fs-rows

List a folder as rows ready for a window's list.

```sig
fs-rows [path?: string]
    -> ok list | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

`fs-rows` reads a folder as [`ls`](ls.md) does and answers it shaped
for the `list` widget of a window: display text, not values to
compute with. Folders come first, then the rest, each group in order
of name.

Each row is a record of three fields: `id`, the entry's name;
`cells`, three strings for the columns; and `icon`, `folder` for a
folder and `file` for anything else. The cells are the name, the kind
(`Folder`, `File` or `Link`) and the size as a person reads it, such
as `812 B` or `2.1 KB`, with a dash for a folder.

## Arguments

| Argument | |
|---|---|
| `path` | The folder to list. Left out, the top of the view this program was given. A path beginning `@NAME/` is inside a share that was accepted under that name. |

## Answers

`ok` with the list of rows. An empty folder is an empty list.

`err not_found` when there is no such folder, `err bad_path` for a
path that is not one. The other words are the filesystem's and are not
expected from `fs-rows`.

An entry that vanishes between being listed and being looked at is
left out.

## Examples

```msh
fs-rows
(fs-rows notes)? | len
match (fs-rows $path) { ok $rows => $rows; err _ => [] }
(fs-rows)? | map { $it.id }
```

## Needs

A view of a filesystem. It lists what is inside that view and nothing
outside it.

## See also

- [`ls`](ls.md) for the same folder as a table of values.
- [`fs-parent`](fs-parent.md) for the folder above.
- [`browse-rows`](browse-rows.md) for the same rows from another
  machine.
