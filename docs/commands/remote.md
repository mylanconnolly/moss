# remote

Run a function on another node of the fabric.

```sig
remote [node: int, stage: function | string] (input?: any)
    -> ok any | err string
```

`remote` sends a function's text and the pipe's input to another
node, runs it there as a pipeline stage, and answers the value it
gives back. The fabric starts a fresh program on that node for the
call, and it ends when it has answered.

The stage sees `$in` and nothing else of the caller. Variables the
function used from around it do not cross, and the stage has no
files, no network and no capabilities beyond a log. It is computation
placed elsewhere.

Only data crosses, both ways: no functions, handles or results. The
function's text and the input together must fit 32768 bytes, or the
line fails.

## Arguments

| Argument | |
|---|---|
| `node` | The node's number in the fabric. |
| `stage` | A function, usually a block, whose text is sent. Or a string holding script text. |
| input | Optional. The value the stage sees as `$in`. Left out, nothing. |

## Answers

`ok` with the stage's last value. A table comes back as a table. A
stage that gives no value is `ok` with nothing.

`err` with one of the fabric's words when the stage could not be
started: `no_peer`, `timeout`,
`disconnected`, `refused`, `denied`, `no_space`, `no_identity`,
`no_entropy`.

`err` with the stage's own message when it ran and failed.

`err` with a sentence when the stage went wrong underneath, such as
`the remote stage vanished (the call failed)`.

## Examples

```msh
[1, 2, 3, 4] | remote 1 { $in | map { $it * $it } | reduce 0 { $acc + $it } }
let t = ([{ n: 1, s: a }, { n: 2, s: b }] | remote 1 { $in | where n > 1 | select s })?
match (remote 2 { 6 * 7 }) { ok $v => $v; err $e => (echo "node 2: ${e}") }
```

## Needs

The fabric: a `fabric` give in the program's unit. Without one the
command does not exist. The system shell (the `msh` unit) has
it, as does a script whose unit gives it. A shell in a user's session
does not.

## See also

- [`nodes`](nodes.md) for which nodes there are.
- [`rspawn`](rspawn.md) to start a program on a node.
- [The fabric](../fabric.md#remote-stages-a-functions-body-on-another-node).
