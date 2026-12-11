# notice-dismiss

Close a notice without answering it.

```sig
notice-dismiss [id: int]
    -> ok int | err string
```

`notice-dismiss` takes a notice out of the list as the user does with
its close button. A program waiting for its answer gets `dismissed`.

## Arguments

| Argument | |
|---|---|
| `id` | The notice's id. |

## Answers

`ok` with the id, or `err` when there is no such notice in the list.

## Examples

```msh
notice-dismiss 7
notice-rows | each { notice-dismiss $it.id }
```

## Needs

`{ tag: noticectl, unit: noticesvc, control: true }`. Asked on the
preferences end (`noticeprefs`) it is refused.

## See also

- [`notice-press`](notice-press.md).
