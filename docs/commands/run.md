# run

Run a program from a store in its own domain and answer its value.

```sig
run [program: string, path?: string]
    -> ok any | err (not_found | unreadable | bad_digest | bad_manifest | no_such_path | refused)
```

`run` looks `program` up in the shell's own store (`img/`), then in
the system's. It reads the image, checks it against its digest, and
starts it in a new domain. The shell then waits until the program has
exited. The console is the program's for that time.

The program is handed what its manifest in the store says and no
more: kernel grants, views of the filesystem derived from the shell's
own, and the system store if it asks. It always gets the console and
a buffer to write its result into. Its user memory is limited to
12 MB, or 24 MB when the manifest grants it a spawner.

A program that exits with a code other than 0 has that reported on
the console as a line. The answer is still `ok`.

## Arguments

| Argument | |
|---|---|
| `program` | The program's name in a store. |
| `path` | The program's argument. Where the manifest asks for a view of `arg`, the program gets a view of this path, read-only unless the manifest says otherwise. It is also passed as text, of which 24 bytes are carried. A path beginning `@NAME/` is inside an accepted share. Left out, the empty path: the top of the shell's filesystem. |

## Answers

`ok` with the program's value: what it wrote into its result buffer,
read as data, so a list of records is a table. A program that wrote
nothing answers `ok` with nothing.

`err not_found` when neither store has the program. `err unreadable`
when the image cannot be read. `err bad_digest` when the image does
not match its digest. `err no_such_path` when a view the manifest
asks for cannot be made, most often because `path` is not there.
`err refused` when the kernel would not start the program, for
instance because there is no memory left for it. Nothing is started
in any of these cases.

A manifest that cannot be read as a manifest fails the line with a
message.

## Examples

```msh
run ps
(run ps)? | where state == alive | get name
run ls notes
run mshrun scripts/report.msh
match (run backup) { ok $v => $v; err not_found => "install it first"; err $e => $e }
```

## Needs

The shell, with the spawner capability its unit grants it and a store
to find the program in. A program can be handed only what the shell
itself holds: its views are cut from the shell's filesystem, so in a
user's session they are inside that user's home.

## See also

- [`install`](install.md) copies a program into your own store.
- [`source`](source.md) runs a script inside this shell instead.
- [`spawn`](spawn.md) for a worker that keeps running.
- [The shell](../shell.md#running-a-program) and [filesystems and views](../filesystem.md).
