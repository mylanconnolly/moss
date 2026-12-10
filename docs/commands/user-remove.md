# user-remove

Remove a user and everything in their home.

```sig
user-remove [name: string]
    -> ok nothing | err (denied | not_found | exists | bad_name | signed_in | last_admin | yourself | home_elsewhere | no_session | refused)
```

`user-remove` asks the session manager to remove a user: their
record, the shares they offered, and their home with every file in
it. **The home cannot be had back.** It is encrypted under the
user's identity, and the identity is removed with the record.

Only an administrator's session may. A user who is signed in is not
removed, nor is the user asking, nor the last administrator.

## Arguments

| Argument | |
|---|---|
| `name` | The user. |

## Answers

`ok` with nothing, or `err` with a word.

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

## Examples

```msh
user-remove carol
match (user-remove carol) { err "signed_in" => "Ask them to sign out first."; err $w => $w; ok _ => "Gone." }
```

## Needs

A session, and for it to be an administrator's.

## See also

- [`user-list`](user-list.md) for who there is.
