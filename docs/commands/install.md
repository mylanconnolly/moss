# install

Copy a program or module from the system store into your own.

```sig
install [program: string]
    -> ok nothing | err (not_found | unreadable | bad_digest | bad_manifest | no_store | denied | not_found | no_space | bad_path | bad_fd | exists | io | not_empty | bad_key)
```

`install` copies one entry of the system's program store into the
shell's own store, the `img/` folder at the top of its filesystem.
Two files are copied: the content (a program's image or a module's
source), which is checked against its digest on the way, and the
manifest that names it. Content that is already there is not written
again.

After that `run NAME`, or `use NAME` for a module, finds your copy
first. On success the shell also prints a line saying so.

## Arguments

| Argument | |
|---|---|
| `program` | The name of the program or module, as the system store has it. |

## Answers

`ok` with nothing when both files are in your store.

`err no_store` when this shell lacks either store. `err not_found`
when the system store has no manifest of that name.
`err bad_manifest` when the manifest is not a record naming a digest.
`err unreadable` when the content cannot be read, and `err bad_digest`
when it does not match its digest. The remaining words are the
filesystem's, from writing into your store: `err no_space` and
`err denied` are the likely ones.

## Examples

```msh
install ps
(install ps)?; run ps
match (install math) { ok _ => (use math); err $e => $e }
```

## Needs

Two stores: an `img/` folder in the shell's own filesystem, and a
read-only view of the system store. A user's session shell is given
both. The system's shell is not handed a separate system store, so
there `install` answers `err no_store`.

## See also

- [`run`](run.md) runs a program from a store.
- [`use`](use.md) loads a module from one.
- [Filesystems and views](../filesystem.md) for what a store is.
