# site-list-remove

Remove a list of known-bad sites an administrator added.

```sig
site-list-remove [name: string]
    -> ok nothing | err string
```

The list stops answering at once and its file is deleted. A list of
the shipped table is not removed, only turned off
([`site-list-enable`](site-list-enable.md)).

## Arguments

| Argument | |
|---|---|
| `name` | The list's name, as [`site-lists`](site-lists.md) shows it. |

## Answers

`ok`; `err "not_custom"` for a list of the table; `err "not_found"`.

## Examples

```msh
(site-list-remove work-blocklist)?
```

## Needs

The list service's control end.

## See also

- [`site-list-add`](site-list-add.md).
- [Known-bad sites](../sitecheck.md).
