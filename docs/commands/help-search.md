# help-search

Find the documentation pages that say a phrase.

```sig
help-search [phrase: string]
    -> list
```

`help-search` reads every page of the documentation that ships with
the system and answers the ones whose text holds the phrase. Upper
and lower case are the same to it. It looks at the page's source, so
a phrase is found in a table or a code example as well as in prose.

It is for the Help application's own script.

## Arguments

| Argument | |
|---|---|
| `phrase` | What to look for, as it would be written on the page. An empty phrase finds nothing. |

## Answers

A list of rows for a `list` widget, the guides first and then the
commands' pages, each `{ id, cells }` as
[`help-pages`](help-pages.md) gives them. An empty list when no page
says it, or when this program was not given the documentation.

## Examples

```msh
help-search "tail call"
help-search "from-bits" | len
```

## Needs

The read-only view of the documentation that a session is handed.

## See also

- [`help-pages`](help-pages.md) for every page.
