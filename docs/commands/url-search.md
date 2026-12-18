# url-search

Make a search engine's query URL from its template and the words.

```sig
url-search [template: string, query: string]
    -> string
```

`url-search` answers the template with its `%s` replaced by the
query, encoded as a form encodes it: letters, digits and `-_.~` as
they are, a space as `+`, every other byte as `%XX`. A template with
no `%s` is answered as it is.

## Arguments

| Argument | |
|---|---|
| `template` | The engine's query URL, with `%s` where the words go. |
| `query` | The words. |

## Answers

The URL, a string.

## Examples

```msh
url-search "https://duckduckgo.com/?q=%s" "moss os"
```

## Needs

Nothing.

## See also

- [`search-engine-check`](search-engine-check.md), [`url-typed`](url-typed.md).
