# notice-quiet

Turn do not disturb on or off.

```sig
notice-quiet [state?: bool | string]
    -> ok bool | err string
```

While do not disturb is on, a notice is still kept in the list and
counted by the bell, but it shows as a banner only if it is `critical`.
The bar draws the bell struck through. The service keeps the setting
across sign-outs.

## Arguments

| Argument | |
|---|---|
| `state` | `on` or `true` to turn it on, `off` or `false` to turn it off. Left out: on. |

## Answers

`ok` with the state asked for, or `err` with the service's reason.

## Examples

```msh
notice-quiet on
notice-quiet off
notice-quiet (not (notice-prefs | get "quiet"))
```

## Needs

`{ tag: noticeprefs, unit: noticesvc, prefs: true }`, or the control
end.

## See also

- [`notice-prefs`](notice-prefs.md).
