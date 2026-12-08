# browse-rows

List a folder on another node, as rows for a list widget.

```sig
browse-rows [node: int, path: string]
    -> ok list | err string
```

`browse-rows` reaches the `browse` service unit on a node through the
fabric, sends it a path, and answers the rows it sends back. The service
lists the folder in its own read-only view with [`fs-rows`](fs-rows.md);
only the rows cross the network.

The connection to a node's service is kept between calls, so listing
folder after folder on one node dials once. An `err` drops it, and the
next call dials again.

## Arguments

| Argument | |
|---|---|
| `node` | The number of the node to browse. |
| `path` | The folder, as a path in that node's browse view. `""` is the top. |

## Answers

`ok` with the list of rows the node's service answered: `fs-rows` rows,
each `{ id, cells }`. The service answers an empty list for a folder it
cannot list.

`err unreachable` when the node's browse service cannot be dialed: the
node is not a reachable member, has no such unit, or no service handle
is free. `err the service vanished` when it stops answering part way.

In a program without the fabric's channel, `browse-rows` is an error
that stops the line.

## Examples

```msh
match (browse-rows 2 "") { ok $rows => $rows; _ => [] }
(browse-rows 2 "notes")? | len
```

## Needs

The fabric's channel, and a `browse` unit on the node asked.

## See also

- [`net-rows`](net-rows.md) for the nodes there are to browse.
- [`fs-rows`](fs-rows.md) for the same rows from this machine's own files.
- [`dial`](dial.md), which this command does for the `browse` service.
