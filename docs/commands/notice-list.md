# notice-list

The notices this program posted that are still in the list.

```sig
notice-list
    -> list
```

`notice-list` answers this program's own live notices, newest first,
and nobody else's. A notice leaves the list when it is cleared,
dismissed, answered or expires.

Each is a record:

| Field | |
|---|---|
| `id` | Its id. |
| `title`, `body`, `icon`, `key` | As posted. |
| `urgency` | `low`, `normal` or `critical`. |
| `progress` | A number from 0 to 1, or `null`. |
| `buttons` | `{ id, label }` records; empty once the program that posted it has exited. |
| `at` | When it was posted or last updated, in milliseconds since 1970 when the machine knows the time. |
| `expires` | When it expires, the same way; 0 for never. |
| `read` | Whether the user has seen it. |
| `origin` | `{ kind, name, node }`: `app` and the unit's name, stamped by the service. |

## Arguments

None.

## Answers

A list of records.

## Examples

```msh
notice-list | where key == "copy" | first
notice-list | map { $it.title }
```

## Needs

`{ tag: notices, unit: noticesvc }` in the unit file.

## See also

- [`notice-clear`](notice-clear.md).
- [`notice-rows`](notice-rows.md), every program's.
