# history-line

Write one line of the browser's history file.

```sig
history-line [url: string, title: string, visits: int]
    -> string
```

`history-line` answers the line for a visit or a title: the URL alone
for one visit with no title, else the URL, the title and the number
of visits, separated by tabs, ending in a line break. A tab or a line
break in the title becomes a space, so a title cannot cut its line;
the URL is kept to 2048 bytes and the title to 200.

## Arguments

| Argument | |
|---|---|
| `url` | The page's address. |
| `title` | Its title, or empty. |
| `visits` | The visits this line adds: 1 for a visit, 0 for a title learned after it. |

## Answers

The line, a string.

## Examples

```msh
append "history.msh" (history-line $url "" 1)
```

## Needs

Nothing.

## See also

- [`history-read`](history-read.md).
