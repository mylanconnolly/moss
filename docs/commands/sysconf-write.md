# sysconf-write

Replace one of the system's settings files.

```sig
sysconf-write [name: string, text?: string] (input?: string)
    -> ok string | err string
```

`sysconf-write` writes `text` as the whole of the system's settings
file called `name`, replacing what was there, and has the filesystem
write it out. The text is stored as given: make it with `to-data` so
that it reads back.

Each attempt is noted in the kernel's log with its outcome (`saved`,
`read-only` or `denied`) and the name.

## Arguments

| Argument | |
|---|---|
| `name` | The settings name, without `.msh`. 1 to 32 characters: letters, digits, `-` and `_`. Anything else stops the line. |
| `text` | The new contents, a string of at most 4096 bytes. Left out, the text is taken from the pipe. |
| input | The text, when it is not given as an argument. |

With no text from either place, or with more than 4096 bytes, the
line stops.

## Answers

`ok` with the name that was written.

`err read-only` when this program's view of the settings is not
writable, which is the answer for anyone who is not an administrator.
`err denied` when the view is writable but the file could not be
opened or written. Both are strings.

## Examples

```msh
sysconf-write locale (to-data { default: "en-GB" })
{ interfaces: $entries } | to-data | sysconf-write net
match (sysconf-write net $text) { ok _ => "saved"; err $e => $e }
```

## Needs

A writable view of the system's settings, given by a unit file under
the tag `conf`. The session manager hands one to the graphical
session of an administrator, and the first-boot setup has one. With a
read-only view the command exists and answers `err read-only`.
Without any view it does not exist. A shell does not have this
command.

## See also

- [`sysconf-read`](sysconf-read.md) reads one back.
- [`sysconf-admin`](sysconf-admin.md) says whether writing is allowed.
- [`to-data`](to-data.md) makes the text from a value.
- [Users and sessions](../users.md).
