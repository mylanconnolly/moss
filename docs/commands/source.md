# source

Run a script file in the present session.

```sig
source [path: string]
    -> ok nothing | err (denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

`source` reads a file and runs it as msh, statement by statement, in
the session that called it. What the script defines with `let` and
`def` stays afterwards. `$args` is the empty list in a sourced script. The value of each top-level statement is
shown as it would be at a prompt, with the output of the line that
called `source`.

A statement that fails stops the script and the line. Statements
before it have already taken effect.

## Arguments

| Argument | |
|---|---|
| `path` | The script to run, counted from the top of the view this program was given. A path beginning `@NAME/` is inside a share that was accepted under that name. |

## Answers

`ok` with nothing when the script ran to its end. The script's own
values are shown, not answered.

When the file cannot be read, the same answers as [`cat`](cat.md):
`err not_found` when there is no such file, `err denied` when the path
is a folder, `err bad_path` for a path that is not one, `err io` when
a read fails. The other words are the filesystem's and are not
expected from `source`.

An error inside the script is not an `err`: it stops the line as it
would have at a prompt.

## Examples

```msh
source greet.msh
(source lib/helpers.msh)?
match (source setup.msh) { ok _ => "ran"; err $e => $e }
```

## Needs

A view of a filesystem holding the script. The script runs with the
commands this program has and no others.

## See also

- A script's path typed as a command (`./greet.msh`) runs it as a
  program of its own instead: its own domain and memory, nothing it
  defines left behind ([`run`](run.md) `mshrun`).
- [`use`](use.md) to load a file's definitions as a record and keep
  them out of the session's names.
- [`cat`](cat.md) to read a script without running it.
- [Scripts and programs](../msh-scripts.md).
