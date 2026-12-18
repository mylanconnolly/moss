# history-read

Fold the browser's history file into one row a page, the most used first.

```sig
history-read [text: string]
    -> { entries: [{ url: string, title: string, visits: int, last: int }], lines: int }
```

`history-read` reads the text of a browser history file
(`state/browser/history.msh`): a line a visit, either the URL alone or
`URL`, a tab, the page's title, a tab and a number of visits folded in
(a title learned after its visit is written with 0). Lines naming the
same URL are one row: their visits added, the latest title kept, and
`last` the number of the line of the last visit, which stands for when
(recency without a clock). The rows come most frecent first (visits,
weighted by how many visits ago the last one was), and at most 1000.

## Arguments

| Argument | |
|---|---|
| `text` | The file's text. |

## Answers

A record `{ entries, lines }`: `entries` a table of `{ url, title,
visits, last }`, and `lines` how many lines the text had (the browser
writes the file down to its rows when it has twice as many lines).

## Examples

```msh
(history-read (cat "history.msh")?).entries | first 5
```

## Needs

Nothing.

## See also

- [`history-write`](history-write.md), [`history-line`](history-line.md), [`url-suggest`](url-suggest.md).
