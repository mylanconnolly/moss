# help-pages

List the pages of the documentation that ships with the system.

```sig
help-pages
    -> { guides: list, commands: list }
```

`help-pages` is for the Help application's own script. It answers
the guides and the commands' pages, each as rows a `list` widget
takes, so the window can show them in a sidebar.

A guide is called by its first heading. A command's page is called
by the command.

## Answers

A record with two lists, `guides` and `commands`. Each row is
`{ id, cells }`: `id` is the page's path (`msh-values`,
`commands/ls`), the name [`help-search`](help-search.md) and a page's
address use for it, and `cells` holds its title.

Both lists are empty in a program that was not given the
documentation.

## Examples

```msh
(help-pages).guides | len
(help-pages).commands | first 3
```

## Needs

The read-only view of the documentation that a session is handed.
Help has it. A program without it gets two empty lists.

## See also

- [`help-search`](help-search.md) to find the pages that say a phrase.
- [`help`](help.md) for the same pages at a shell.
