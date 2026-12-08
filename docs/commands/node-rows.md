# node-rows

Every node of the fabric, as rows for a list widget.

```sig
node-rows [selected: string]
    -> record
```

`node-rows` is the Nodes app's table. It asks the fabric for its members
and answers one row for each: this machine, its peers, and peers that
have gone away. The facts of one selected node come beside the rows, so
a script does not search for it.

When the membership changes, the command writes a line to the program's
log.

## Arguments

| Argument | |
|---|---|
| `selected` | The `id` of the row whose facts are wanted: a node's number as a string. `""` for none. |

## Answers

A record. `rows` is a list of `{ id, cells }`: `id` is the node's number
as a string, and `cells` holds four strings: `Node N`, then `This
machine` or `Peer`, then `Up` or `Unreachable`, then the free memory
such as `512 MB free`, empty for a node that is not up.

`have` says whether the selected node is a member. If it is, `node` is
its number, `self` whether it is this machine, `up` whether it is
reachable and `free_mb` its free memory. `summary` is one line with the
number of nodes and how many are reachable.

`available` is `false`, with no rows and a summary that says the machine
is not part of a fabric, when the program has no fabric channel or the
fabric does not answer. It is not an error.

## Examples

```msh
let n = (node-rows "")
$n.summary
let sel = (node-rows "2")
if ($sel.have and $sel.up and (not $sel.self)) { remote $sel.node "mem" }
```

## Needs

The fabric's channel. A desktop app is given it with
`{ tag: fabric, session: true, optional: true }`; without it the command
still runs and says there is no fabric.

## See also

- [`net-rows`](net-rows.md) for the reachable peers only.
- [`nodes`](nodes.md) for the same members as a table at a shell.
- [`remote`](remote.md) to run something on a node.
- [The fabric](../fabric.md).
