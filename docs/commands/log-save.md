# log-save

Save a boot's log where the user chooses, however large it is.

```sig
log-save [boot: string, filter: string, source: string, name: string]
    -> result
```

`log-save` opens the session's Save dialog with `name` suggested and
writes the boot's lines there: every line kept, or only those that
pass the filters. It is what the Logs window's **Save shown…** and
**Save boot…** do.

The lines are written a part at a time: the first part with the
dialog, the rest added to the same file. A boot of any size (up to
`max_boot`, 64 MB at most) is saved without being held whole, by this
program or by the file picker. The program needs no view of the home,
and the file picker writes nothing but the file the user chose.

The file begins with a line that says which boot it is and that its
times are UTC; for a kept boot, the boot's header line follows. The
records are as the log keeper keeps them (see [Filesystems and
views](../filesystem.md#the-kept-log)).

## Arguments

| Argument | |
|---|---|
| `boot` | A kept boot's `id` (from [`log-boots`](log-boots.md)), or `"live"` for what the ring holds of this boot (64 KB at most). |
| `filter` | Text a line must contain. `""` for every line. |
| `source` | The source a line must have. `""` for any. |
| `name` | The file name the dialog suggests. |

## Answers

`ok` with `{ name, lines, bytes }`: the name the user chose, and how
many lines and bytes were written. `err cancelled` when the dialog was
closed. Other errs are sentences beginning `log-save:`. The save is
staged: the parts go to a file beside the chosen name and the last
renames it over the name, so when a part fails (or the program stops
part-way) the chosen name is left as it was and nothing half-written
is kept.

## Examples

```msh
log-save "41" "" "" "boot-41.txt"
log-save "41" "" "kernel" "kernel-41.txt"
```

## Needs

The session's file picker (`{ tag: picker, unit: filepicker }`), and
the kept log (`logs`) for a kept boot or the `introspect` grant for
this one: an administrator's session has them.

## See also

- [`log-text`](log-text.md) for a copy, which is held whole and is at most 256 KB.
- [`save-as`](save-as.md), the Save dialog for data a script holds.
