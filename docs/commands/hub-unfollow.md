# hub-unfollow

Follow a node's machine notices no more.

```sig
hub-unfollow [node: int]
    -> ok bool | err string
```

`hub-unfollow` asks this machine's hub link service to stop following
node `node`. Every notice of that node's goes from this machine's hub,
and from the lists of the people signed in here, at once; what it posts
afterwards does not come.

## Arguments

| Argument | |
|---|---|
| `node` | The node's number. |

## Answers

`ok true`, or `err` saying that node is not followed.

## Examples

```msh
hub-unfollow 2
```

## Needs

The machine's init, as for [`hub-follow`](hub-follow.md).

## See also

- [`hub-follow`](hub-follow.md), [`hub-follows`](hub-follows.md).
- [Notices](../notices.md), the guide.
