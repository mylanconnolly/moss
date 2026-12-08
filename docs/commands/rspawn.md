# rspawn

Start a program on another node of the fabric and call it once.

```sig
rspawn [node: int, image: int]
    -> ok { node: int, rpc_40_plus_2: int } | err (no_peer | timeout | disconnected | refused | no_space | no_identity | no_entropy | denied | error)
```

`rspawn` asks the fabric to start an image on a node. When the node
has started it, the fabric hands back a channel to the new program.
The shell then proves that channel with one call through it, asking
the program to add 40 and 2, and drops the channel.

It is a test of the fabric more than a way to run things: for work on
another node use `remote`.

## Arguments

| Argument | |
|---|---|
| `node` | The node's number, as `nodes` shows it. 0 lets the fabric choose a node. |
| `image` | The image to start, as its number in the system's catalog of images, not its name. |

Neither may be negative.

## Answers

`ok` with a record: `node`, where the program landed, and
`rpc_40_plus_2`, the answer to the call, which is 42 when the remote
program answered and -1 when the call did not work.

`err no_peer` when that node is not a member this node has greeted,
or when the fabric was to choose and had none. `err disconnected`
when the link to the node failed. `err timeout` when the node did not
answer in time. `err denied` when the node does not allow this one
to start that image, and `err refused` when it could not start it. `err no_space` when no channel could be made for the
reply. `err error` when the fabric's reply was not what was expected.

The line fails when this shell has no fabric or the fabric service
does not answer.

## Examples

```msh
rspawn 2 4
(rspawn 0 4)?.node
match (rspawn 3 4) { ok $r => $r.rpc_40_plus_2; err no_peer => "node 3 is not here"; err $e => $e }
```

## Needs

A channel to the fabric service. The system's shell is given one. A
user's session shell is not.

## See also

- [`nodes`](nodes.md) lists the nodes.
- [`remote`](remote.md) runs a block of msh on a node.
- [The fabric](../fabric.md).
