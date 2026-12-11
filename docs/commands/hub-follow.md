# hub-follow

Follow another node's machine notices, or change how they are followed.

```sig
hub-follow [node: int, options?: record]
    -> ok bool | err string
```

`hub-follow` asks this machine's hub link service (`hublink`) to follow
node `node`: from then on, the machine notices that node shares (its
network joined or lost, a unit that failed there, a battery running
low, a job that finished) come into this machine's hub and so into the
lists of the people signed in here, each named by the node it came from
("Network on node 2"). Nothing is followed until someone asks: a node
never receives a notice it did not ask for.

The node a notice names is the one this service looked up through the
fabric, whose certificate the fabric checked; nothing the other node
writes can name another. A notice that node calls critical is normal
here unless `critical: true` says this node may be critical (a critical
notice stays on the screen and shows through do not disturb). A
machine notice has no buttons, so none are lost on the way.

It answers `ok true` when the node is newly followed and `ok false` when
it was followed already and the options changed how. Changing how drops
that node's notices here and reads them again with the new options. The
settings are the service's own, kept in `state/hublink/`: a follow
outlasts a restart of the service and of the machine.
[`hub-follows`](hub-follows.md) says how each followed node is doing.

## Arguments

| Argument | |
|---|---|
| `node` | The node's number, 1 to 65535; not this machine's own. |
| `options` | A record: `audience`, `admins` (the default: administrators' sessions only) or `everyone`; `critical`, `true` if that node's critical notices are to stay critical here (`false`, the default). |

## Answers

`ok true` (newly followed) or `ok false` (changed). `err` with a sentence
saying why not: a number that is not a node's, this node's own, or eight
nodes followed already.

## Examples

```msh
hub-follow 2
hub-follow 2 { audience: "everyone" }
hub-follow 3 { critical: true }
```

## Needs

The machine's init, through which the link service is reached by name:
an administrator's session (its `sysinit`), the serial console, or a
system unit given `{ tag: init, self: true }`. A session of someone who
is not an administrator holds only its own init, which has no link
service, and the command says so.

## See also

- [`hub-unfollow`](hub-unfollow.md), [`hub-follows`](hub-follows.md),
  [`hub-export`](hub-export.md).
- [Notices](../notices.md), "Other machines' notices".
