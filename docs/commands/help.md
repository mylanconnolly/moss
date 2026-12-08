# help

List the commands, or show a page of the documentation.

```sig
help [topic?: string]
    -> string
```

With no argument `help` answers a summary of the shell's commands and
of the language, then the names of the documentation's pages. With a
topic it answers that page as plain text, laid out 78 columns wide.

A topic is looked for first among the commands' pages (`help ls`),
then among the guide's (`help msh`). Two names are special:
`help commands` is the list of every command, and `help docs` is the
list of every page.

## Arguments

| Argument | |
|---|---|
| `topic` | A command's name or a page's name: letters, digits, `-` and `_`. Left out, the summary. |

## Answers

A string: the summary or the page. It is a value like any other, so
it can be piped.

The line fails, with a message, when there is no command or page of
that name, when the topic is not a name, or when this shell was not
given the documentation. Without the documentation `help` alone still
answers the summary of commands.

## Examples

```msh
help
help ls
help commands
help msh | lines | first 20
```

## Needs

The shell. The pages come through a read-only view of the
documentation, which the system's shell and a session's shell are
given when the volume holds it.

## See also

- [`signature`](signature.md) for one command's signature.
- [The msh language](../msh.md) and [the shell](../shell.md).
