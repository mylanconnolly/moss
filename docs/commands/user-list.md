# user-list

List the users of this machine.

```sig
user-list
    -> [{ name: string, admin: bool, disk: int, open: bool, you: bool }]
```

`user-list` answers the accounts on this machine. An administrator's
session is told of all of them. Anyone else's is told of its own
alone: who else has an account is not theirs to list.

## Arguments

None.

## Answers

A table, one row to a user:

| Column | |
|---|---|
| `name` | The name they sign in with. |
| `admin` | Whether they are an administrator. |
| `disk` | The largest their home may grow to, in bytes; 0 when they have no limit of their own. [`fmt-size`](fmt-size.md) writes it for a person. |
| `open` | Whether they are signed in now. |
| `you` | Whether the row is the user asking. |

The line stops where there is no session manager to ask.

## Examples

```msh
user-list
user-list | where admin == true | get name
user-list | where you == true | get disk | each { fmt-size $it }
```

## Needs

A session.

## See also

- [`user-add`](user-add.md), [`user-limit`](user-limit.md), [`user-admin`](user-admin.md), [`user-remove`](user-remove.md).
