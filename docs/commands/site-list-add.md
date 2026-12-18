# site-list-add

Add a list of known-bad sites of your own, by its URL.

```sig
site-list-add [list: record]
    -> ok nothing | err string
```

The list is kept with the administrator's choices, turned on, and
fetched soon after. It must come by https.

## Arguments

| Argument | |
|---|---|
| `list` | `{ name, url, format, category, licence }`. `name`: lowercase letters, digits and `-`, at most 32. `url`: https. `format`: `hosts`, `domains`, `adblock` or `urls`. `category`: `malware`, `phishing`, `scam`, `threat` or `other`. `licence`: a note of its terms (optional). |

## Answers

`ok` once the service has it. `err "not_https"` for another scheme;
`err "exists"` for a name already used; `err "full"` when the service
keeps as many lists as it can (24); `err "bad"` for a record it cannot
take.

## Examples

```msh
(site-list-add { name: "work-blocklist", url: "https://lists.example/bad.txt", format: "domains", category: "phishing", licence: "our own" })?
```

## Needs

The list service's control end.

## See also

- [`site-list-remove`](site-list-remove.md).
- [Known-bad sites](../sitecheck.md).
