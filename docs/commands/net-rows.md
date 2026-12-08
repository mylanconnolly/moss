# net-rows

The reachable peers on the fabric, as rows for a list widget.

```sig
net-rows
    -> list
```

`net-rows` asks the fabric for its members and answers one row for each
node that is up and is not this machine. It is the Files app's Network
list: the nodes whose files can be browsed.

It never fails. With no fabric, or a fabric that does not answer, the
list is empty.

## Arguments

None.

## Answers

A list of `{ id, cells }`. `id` is the node's number as a string.
`cells` holds two strings: `Node N`, and the node's free memory such as
`512 MB`.

## Examples

```msh
net-rows
(net-rows) | len
[{ id: "0", cells: ["This machine", ""] }] + (net-rows)
```

## Needs

Nothing to run. To list anything it needs the fabric's channel; without
it the answer is an empty list.

## See also

- [`browse-rows`](browse-rows.md) lists a peer's files.
- [`node-rows`](node-rows.md) for every member, this machine and unreachable ones included.
- [`nodes`](nodes.md) for a table at a shell.
