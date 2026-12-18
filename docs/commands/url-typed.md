# url-typed

Say whether text typed in an address field is an address or a search.

```sig
url-typed [text: string]
    -> { kind: url | search | both | "nothing", url: string, query: string }
```

`url-typed` reads what was typed by one rule, in order:

1. Nothing (or only spaces) is `nothing`.
2. A leading `?` is a search for the rest.
3. Text with a space in it is a search.
4. A known scheme (`http:`, `https:`, `file:`, `about:`, `data:`) is
   an address, as typed.
5. The host is the text up to the first `/`, `?` or `#`, less a port
   (`:` and digits). `localhost` or a name under `.localhost`, an IPv4
   address and a bracketed IPv6 address are addresses.
6. A user name before the host (`a@b.example`) is a search: an
   address with a user name in it is not made from typing.
7. A dotted host whose labels are letters, digits and hyphens and
   whose last label is letters (two or more) or punycode is an
   address: `example.com`, `www.moss.test:8080/form.html`. `1.5` is
   not.
8. A host of one label followed by a path or a port is an intranet
   address: `intranet/wiki`, `intranet:8080`.
9. A single word is `both`: a search first, and the intranet address
   offered beside it, never chosen silently.
10. Anything else is a search.

An address typed without a scheme is given `http://`; the browser's
HTTPS first then tries it over https.

## Arguments

| Argument | |
|---|---|
| `text` | What was typed. |

## Answers

A record `{ kind, url, query }`: `kind` is `url`, `search`, `both` or
`nothing`; `url` the address to load (for `url` and `both`); `query`
the words to search for (for `search` and `both`).

## Examples

```msh
url-typed "example.com/news"
url-typed "how tall is a moss"
(url-typed "?example.com").query
```

## Needs

Nothing.

## See also

- [`url-search`](url-search.md), [`url-shown`](url-shown.md).
