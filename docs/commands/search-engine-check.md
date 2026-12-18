# search-engine-check

Check a custom search engine's template before it is kept.

```sig
search-engine-check [template: string]
    -> ok string | err (not_https | no_placeholder | more_than_one_placeholder | no_host | too_long)
```

`search-engine-check` answers `ok` with the template when it may be
used, and `err` with why not: `not_https` (the words would cross the
network unprotected), `no_placeholder` or `more_than_one_placeholder`
(it must have exactly one `%s`), `no_host` (no dotted host, a `%s` in
the host, or a user name before it) or `too_long` (over 512 bytes).

## Arguments

| Argument | |
|---|---|
| `template` | The engine's query URL, with `%s` where the words go. |

## Answers

`ok` with the template, or `err` with one of the words above.

## Examples

```msh
search-engine-check "https://search.example/?q=%s"
match (search-engine-check $t) { ok $_ => "kept"; err $why => $why }
```

## Needs

Nothing.

## See also

- [`url-search`](url-search.md).
