# site-list-enable

Turn one of the machine's lists of known-bad sites on or off.

```sig
site-list-enable [name: string, on: bool]
    -> ok nothing | err string
```

Turning a list on fetches it soon after; turning it off stops it
answering at once (its file is kept, and refreshed when it is on
again). The choice is the machine's, for every user, and is kept
across restarts in the list service's own folder.

## Arguments

| Argument | |
|---|---|
| `name` | The list's name, as [`site-lists`](site-lists.md) shows it. |
| `on` | `true` to turn it on, `false` to turn it off. |

## Answers

`ok` once the service has it. `err "not_found"` for a name that is not
a list; `err "denied"` when the program holds only the asking end (the
service refuses it); `err "this program holds no list service"`.

Confirm a list's terms (its `licence` in `site-lists`) before turning
it on.

## Examples

```msh
(site-list-enable phishing-database true)?
(site-list-enable stevenblack-hosts false)?
```

## Needs

The list service's control end (`sitecheck_control`), which an
administrator's session alone is given.

## See also

- [`site-lists-update`](site-lists-update.md), [`site-list-add`](site-list-add.md).
- [Known-bad sites](../sitecheck.md).
