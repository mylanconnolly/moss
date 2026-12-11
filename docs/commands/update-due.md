# update-due

Whether an automatic update check is due: at most one a day.

```sig
update-due [last: int]
    -> bool
```

`update-due` answers whether a daily automatic check for updates should
be made now, given when the last one was made. It is the rule the
session's update checker (`updcheck`) goes by when an administrator has
turned automatic checks on in Software Update: a check when there has
been none, and then one a day. A last check later than now (the clock
was set back since, or was wrong then) is not waited out. A machine
that does not yet know the time answers `false`: no check is made
without knowing the day.

It checks nothing itself and reaches nothing: the rule is
`lib/update.zig`'s `autoCheckDue`, host-tested.

## Arguments

| Argument | |
|---|---|
| `last` | When the last automatic check was made, in Unix seconds; 0 for never. |

## Answers

`true` when a check is due now, else `false`.

## Examples

```msh
update-due 0
let last = (match (open "autocheck.msh") { ok $t => ($t | from-data | get at); err _ => 0 })
if (update-due $last) { note "a check is due" }
```

## Needs

Nothing.

## See also

- [`update-verify`](update-verify.md), what the check asks of the update service.
- [Updating](../updating.md), the guide.
