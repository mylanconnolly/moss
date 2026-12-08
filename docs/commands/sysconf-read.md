# sysconf-read

Read one of the system's settings files as text.

```sig
sysconf-read [name: string]
    -> ok string | err string
```

`sysconf-read` reads the system's settings file called `name` and
answers its text. The system's settings are the defaults for every
user: one file for each name, kept on the system volume as
`conf/app/NAME.msh`. The text is data, so `from-data` turns it into a
value.

A file of up to 4 KiB is read.

## Arguments

| Argument | |
|---|---|
| `name` | The settings name, without `.msh`. 1 to 32 characters: letters, digits, `-` and `_`. Anything else stops the line, so a name cannot reach outside the settings. |

## Answers

`ok` with the file's text.

`err absent` when the file cannot be read, which for a name nobody
has written yet is the usual case. The err is a string.

## Examples

```msh
sysconf-read locale
(sysconf-read net)? | from-data | get interfaces
match (sysconf-read locale) { ok $t => ($t | from-data); err _ => { default: "en" } }
```

## Needs

A view of the system's settings, given by a unit file under the tag
`conf`. Without it the command does not exist. A read-only view is
enough, and that is what an ordinary user's apps hold. A shell does
not have this command.

## See also

- [`sysconf-write`](sysconf-write.md) writes one.
- [`sysconf-admin`](sysconf-admin.md) says whether writing is allowed.
- [`from-data`](from-data.md) reads the text as a value.
- [Users and sessions](../users.md).
