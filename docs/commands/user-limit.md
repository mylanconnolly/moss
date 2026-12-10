# user-limit

Set how large a user's home may grow.

```sig
user-limit [name: string, size: int | string]
    -> ok nothing | err (denied | not_found | exists | bad_name | signed_in | last_admin | yourself | home_elsewhere | no_session | refused)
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

`ok` with nothing, or `err` with a word, the same in a shell and in
a window's script.

`err` holds one word:

| Word | |
|---|---|
| `denied` | You are not an administrator. |
| `not_found` | There is no such user. |
| `exists` | There is a user of that name already. |
| `bad_name` | A name is 1 to 16 lowercase letters, digits, `-` and `_`. |
| `signed_in` | They are signed in; a user is removed when they are not. |
| `last_admin` | They are the only administrator, and a machine keeps one. |
| `yourself` | A user does not remove themselves. |
| `home_elsewhere` | Their home is on another machine, and is managed there. |
| `no_session` | This program has no session to ask from (the serial console's system shell has none). |
| `refused` | The record could not be written. |

A size that is not one, or one under 16 MB, stops the line.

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
