# nodes

List the machines in the fabric.

```sig
nodes
    -> [{ id: int, state: up | down, free_mb: int }]
```

`nodes` asks the fabric service for its member table and answers it
as a table, one row for each node.

## Arguments

None.

## Answers

A table:

- `id`: the node's number.
- `state`: `up` or `down`.
- `free_mb`: the node's free memory, in MB.

With no members it is an empty table that still has its columns. The
line fails with "fabric unreachable" when this shell has no fabric or
the service does not answer.

## Examples

```msh
nodes
nodes | where state == up | sort-by free_mb --desc
nodes | where state == down | get id
nodes | where state == up | len
```

## Needs

A channel to the fabric service. The system's shell is given one. A
user's session shell is not.

## See also

- [`rspawn`](rspawn.md) starts a program on a node.
- [`remote`](remote.md) runs a block on one.
- [The fabric](../fabric.md).
