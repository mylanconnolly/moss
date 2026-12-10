# user-admin

Make a user an administrator, or stop them being one.

```sig
user-admin [name: string, on: bool]
    -> ok nothing | err (denied | not_found | exists | bad_name | signed_in | last_admin | yourself | home_elsewhere | no_session | refused)
```

`user-admin` asks the session manager to change whether a user is
an administrator. Only an administrator's session may. It is in
force the next time the user signs in.

An administrator can restart the machine, install an update, change
the system's settings and manage users. The last administrator
cannot stop being one: a machine with none could never have another.

## Arguments

| Argument | |
|---|---|
| `name` | The user. |
| `on` | `true` or `false`. |

## Answers

`ok` with nothing, or `err` with a word: `denied`, `not_found`,
`last_admin`, `home_elsewhere`, `no_session`, `refused`
(see [`user-remove`](user-remove.md) for what each means).

## Examples

```msh
user-admin carol true
match (user-admin alice false) { err "last_admin" => "Make someone else an administrator first."; _ => "" }
```

## Needs

A session, and for it to be an administrator's.

## See also

- [`user-list`](user-list.md) says who is one now.
