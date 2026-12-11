# notice-press

Press a button on a notice, as the user does.

```sig
notice-press [id: int, button: string]
    -> ok int | err string
```

`notice-press` answers a notice: the program that posted it, waiting in
[`notice-ask`](notice-ask.md), gets the button's id. The notice leaves
the list. It is refused when the program that posted it has exited
(nobody would hear the answer), and when the notice has no such
button.

## Arguments

| Argument | |
|---|---|
| `id` | The notice's id. |
| `button` | The button's id. |

## Answers

`ok` with the notice's id, or `err` with a sentence.

## Examples

```msh
notice-press 7 "now"
```

## Needs

`{ tag: noticectl, unit: noticesvc, control: true }`. Asked on the
preferences end (`noticeprefs`) it is refused.

## See also

- [`notice-dismiss`](notice-dismiss.md).
