# log-forget

Delete a kept boot's log from the disk.

```sig
log-forget [boot: string]
    -> result
```

`log-forget` asks the log keeper to delete the files of one earlier
boot, or of every earlier boot. This boot's log cannot be forgotten:
the keeper is writing it.

## Arguments

| Argument | |
|---|---|
| `boot` | A kept boot's `id` (from [`log-boots`](log-boots.md)), or `all` for every boot but this one. |

## Answers

`ok` with how many boots were deleted. `err` with a sentence when there
is no such earlier boot, when this program cannot ask the keeper, or
when it keeps nothing this boot.

## Examples

```msh
log-forget "41"
log-forget all
```

## Needs

The log keeper's control endpoint, given by a unit file as `{ tag:
logctl, session: true }`: an administrator's session has it.

## See also

- [`log-boots`](log-boots.md) lists the kept boots.
- [`log-limits-set`](log-limits-set.md) to keep fewer of them from now on.
