# exit

Leave the shell.

```sig
exit
    -> nothing
```

`exit` ends the shell. At the prompt it prints `bye` first. It works
the same from a script the shell runs, the startup script included:
the shell ends there and then, and the rest of the line or script is
not run.

The shell is an essential unit, so what holds it ends with it. In the
system's shell that is the whole system, which shuts down. In a
user's session it is the session: everything started under it is
stopped.

## Arguments

None.

## Answers

Nothing. It does not return.

## Examples

```msh
exit
sync; exit
```

## Needs

The shell. A script run without a shell does not have this command.

## See also

- [`power`](power.md) to turn the machine off or restart it.
- [`sync`](sync.md) to have the filesystem written out first.
- [Users and sessions](../users.md) for what ends with a session.
