# site-check

Ask whether a site is on one of the machine's lists of known-bad sites.

```sig
site-check [target: string]
    -> ok { verdict: clean | listed | unavailable, list: string, category: string, age_s: int, why: string, loaded: int, enabled: int } | err string
```

`site-check` asks the list service (`sitecheck`) about a host or a URL.
The answer comes from the lists the machine keeps; nothing is sent
anywhere. A browser asks it before it opens a page.

`unavailable` is not `clean`: it says there was nothing to ask, so a
caller can tell the user that protection is off rather than that the
site is fine.

## Arguments

| Argument | |
|---|---|
| `target` | A host (`login.example`) or a URL (`https://login.example/verify?id=7`). A name in Unicode is asked in its punycode form (`xn--…`). |

## Answers

`ok` with a record. `verdict` is one of:

- `clean`: on none of the lists asked. `loaded` lists were asked of the
  `enabled` ones (fewer when some have not arrived yet).
- `listed`: on the list `list`, whose category is `category`
  (`malware`, `phishing`, `scam`, `threat` or `other`), fetched
  `age_s` seconds ago.
- `unavailable`, with `why`: `no-lists-enabled` (protection is off),
  `not-loaded-yet` (lists are on and none has arrived), `not-given`
  (this program holds no list service), `no-answer` (the service did
  not answer).

`err "bad"` when no host can be had from `target` (a Unicode name, a
`*`, an empty string).

## Examples

```msh
match (site-check "https://login.example/verify") {
  ok $c => (match $c.verdict {
      "listed" => (echo ("on " + $c.list + " (" + $c.category + ")"))
      "clean" => (echo "not on a list")
      _ => (echo ("protection is off: " + $c.why))
    })
  err $e => (echo ("cannot ask about that: " + $e))
}
```

## Needs

The list service's asking end, a `sitecheck` give in the program's
unit. Every graphical session's browser may be given it. Without it the
answer is `unavailable`, `not-given`.

## See also

- [`site-lists`](site-lists.md) for what is on and how old it is.
- [Known-bad sites](../sitecheck.md).
