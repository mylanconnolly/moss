# module

Find the text of a module by path or by name.

```sig
module [name: string]
    -> ok string | err (not_a_module | bad_digest | denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

`module` is what [`use`](use.md) asks for a module's text. It answers
the text and does not run it.

A name with a `/` in it, or ending `.msh`, is a file in the view and
is read as [`cat`](cat.md) would. Any other name is looked for in the
program stores this program holds, its user's own first and then the
system's. There, `NAME.msh` is a small record `{ source: DIGEST }`
and the text is the file called by that digest. The text is checked
against the digest before it is answered.

## Arguments

| Argument | |
|---|---|
| `name` | A path to a script file, or the bare name of a module in a store. |

## Answers

`ok` with the module's text as a string.

For a bare name: `err not_found` when no store has it,
`err not_a_module` when the store's entry for the name is not a
record with a `source` digest, `err bad_digest` when the text is not
what the digest says. A text that cannot be read answers the
filesystem's word for why.

For a path: `err not_found` when there is no such file, `err denied`
when it is a folder, `err bad_path` for a path that is not one. The
other words are the filesystem's and are not expected.

A bare name longer than 60 bytes stops the line with an error.

## Examples

```msh
module lib/helpers.msh
(module greet)? | lines | len
match (module greet) { ok _ => "installed"; err $e => $e }
```

## Needs

For a path, a view of a filesystem. For a bare name, a program store:
a shell has the `img` folder of its user's home and, when it was
given one, the system's store. With no store every bare name is
`err not_found`.

## See also

- [`use`](use.md) to load a module and get its definitions.
- [`install`](install.md) to put a module in a store.
- [`source`](source.md) to run a file in the session.
- [Programs are files in a store](../filesystem.md#programs-are-files-in-a-store).
