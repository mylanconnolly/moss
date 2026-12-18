# site-lists-update

Fetch one list of known-bad sites now, or every one that is on.

```sig
site-lists-update [...: string]
    -> ok nothing | err string
```

The list service fetches the list now, whatever its schedule says,
with the last answer's ETag and date (so an unchanged list costs a
"not modified"). It answers as soon as it has been asked; the outcome
is in [`site-lists`](site-lists.md): `fetched_s` or `checked_s` moves,
or `failures` and `last_error` say why not. A list that fails to arrive
keeps the generation it had answering.

## Arguments

| Argument | |
|---|---|
| `...` | A list's name; none: every list that is on. |

## Answers

`ok` once asked; `err "not_found"`; `err "denied"` without the control
end.

## Examples

```msh
(site-lists-update)?
(site-lists-update urlhaus-hosts)?
```

## Needs

The list service's control end.

## See also

- [Known-bad sites](../sitecheck.md), "Updating".
