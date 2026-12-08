# signature

Show what a command takes and answers.

```sig
signature [command: string]
    -> record | nothing
```

A record describing a command: its name, its parameters as a
table (each with its name, its shape and whether it may be left out),
what further arguments it takes, what it takes from the pipe, and what
it answers. These are the shapes the interpreter checks at every call.

For a name that is not a command, or a function you defined yourself,
the answer is nothing.

## Arguments

| Argument | |
|---|---|
| `command` | The command's name. |

## Answers

A record with the fields `name`, `params`, `rest`, `input` and
`returns`, or nothing.

## Examples

```msh
> (signature first).params
name   shape  optional
-----  -----  --------
count  int    true
> (signature first).input
list
> (signature int).returns
ok int | err string
> (signature range).params | get name
from
to
> (signature nope) == null
true
```

## Needs

Nothing. It is part of the language.

## See also

- [`check`](check.md)
- [`type`](type.md)
- [The msh language](../msh.md)
