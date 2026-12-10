# user-limit

Set how large a user's home may grow.

```sig
user-limit [name: string, size: int | string]
    -> ok nothing | err (not_found | denied | no_such_user | exists | no_session | refused | no_room | home_elsewhere | bad_name)
```

`user-limit` asks the session manager to change the size of a user's
home. Only an administrator's session may. The change is in force
the next time the user signs in: their home grows to the new size
then, keeping everything in it.

A home is never made smaller. A limit below what a home already has
is the size it will not grow past, and nothing is taken away.

## Arguments

| Argument | |
|---|---|
| `name` | The user. |
| `size` | Bytes (`20gb`) or text (`"20gb"`, `"500 mb"`). At least 16 MB. `none` or `0`: no limit of their own, which is the whole disk's free space, shared with every other home that has none. |

## Answers

In a shell: `ok` with nothing, or `err` with a word. `denied`: you
are not an administrator. `not_found`: there is no such user.
`home_elsewhere`: the user's home is on another machine, and its
size is set there.

In a window's script the `err` is a sentence to show the person.

## Examples

```msh
user-limit carol 50gb
user-limit carol none
```

## Needs

A session, and for it to be an administrator's.

## See also

- [`user-add`](user-add.md) sets the size when the user is made.
- [`df`](df.md), in the user's own session, shows what they have.
