# ls

List what a folder holds, as a table.

```sig
ls [path?: string]
    -> ok [{ name: string, type: file | dir | symlink, size: int, mtime: int }] | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

Each entry of the folder is a row: its `name`, its `type`, its `size`
in bytes, and `mtime`, when it was last changed, in seconds since the
start of 1970 (0 if the machine had no clock at the time). The rows come in the order the filesystem keeps them,
which is not sorted; use `sort-by`.

Because the answer is a table and not text, the verbs that work on
columns apply directly: there is nothing to cut apart.

## Arguments

| Argument | |
|---|---|
| `path` | The folder to list. Left out, the top of the view this program was given: for a user's shell, their home. A path beginning `@NAME/` is inside a share that was accepted under that name. |

## Answers

`ok` with the table. An empty folder is an empty table that still has
its four columns, so a pipeline after it does not fail. At a prompt
the table is shown as it is.

`err not_found` when there is no such folder, `err denied` when the
view does not allow it, `err bad_path` for a path that is not one.
The other words are the filesystem's and are not expected from `ls`.

An entry that vanishes between being listed and being looked at is
left out.

## Examples

```msh
ls
(ls notes)? | where type == file | sort-by size --desc
ls? | where size > 1mb | get name
(ls)? | len
match (ls drafts) { ok $rows => ($rows | len); err _ => 0 }
```

## Needs

A view of a filesystem, which every shell and most scripts are given.
It can list what is inside that view and nothing outside it: a user's
shell cannot name another user's home.

## See also

- [`tree`](tree.md) for a folder and everything under it.
- [`stat`](stat.md) for one entry.
- [`where`](where.md), [`sort-by`](sort-by.md), [`select`](select.md) for what to do with the table.
