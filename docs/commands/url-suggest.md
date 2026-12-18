# url-suggest

Suggest pages from the history and the bookmarks for what is being typed.

```sig
url-suggest [text: string, history: any, bookmarks: any, limit?: int]
    -> [{ url: string, title: string, from: history | bookmark, complete: string, complete_url: string }]
```

`url-suggest` answers the pages that match the typing, best first:

1. Those whose host (with or without `www.`) starts with it, or whose
   address after its scheme does.
2. Then those where every typed word starts a word of the URL or the
   title (letters and digits make a word).

In each, bookmarks come first, then the history by frecency. The
first, when its host or address starts with the typing, carries a
`complete`: the typing followed by the rest of the host and a `/` (or
the rest of the address), for an address field to complete inline,
and `complete_url`, where Enter on exactly that text goes.

It is a pass over what it is given, in memory: nothing is read from a
file and nothing leaves the program. The browser reads its history
once, when its window opens.

## Arguments

| Argument | |
|---|---|
| `text` | What has been typed. |
| `history` | The rows [`history-read`](history-read.md) answered (and any added since). |
| `bookmarks` | A list of `{ url, title }`. |
| `limit` | The most to answer, 1 to 20; 6 if left out. |

## Answers

A table of `{ url, title, from, complete, complete_url }`, `from`
being `history` or `bookmark`. Empty for empty typing.

## Examples

```msh
url-suggest "mo" $history $bookmarks
```

## Needs

Nothing.

## See also

- [`url-typed`](url-typed.md), [`history-read`](history-read.md).
