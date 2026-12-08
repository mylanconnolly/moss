# confirm

Ask the person at the console a yes or no question.

```sig
confirm [question: string]
    -> bool
```

At a shell, `confirm` prints the question followed by `[y/N]` and reads
a line from the console. The answer is yes when the line starts with `y`
or `Y`. Anything else, an empty line included, is no.

The text to be read before answering goes in the question itself. A
command's other output is shown only when its line is done, which is
after the answer.

A program with nobody to ask, such as a script run as a unit, is
answered no without waiting.

## Arguments

| Argument | |
|---|---|
| `question` | The text to show. It may be several lines. |

## Answers

`true` for yes, `false` for no and whenever there is no console to ask
at.

## Examples

```msh
if (confirm "Install it?") { update-install $o } else { ok "not installed" }
if (confirm "Shut the machine down?") { power shutdown }
```

## Needs

A console with a person at it, which means a shell. In a script run by
`mshrun` the command exists and always answers `false`.

## See also

- [`note`](note.md) to say something without asking.
- [`sysinstall`](sysinstall.md), [`update-apply`](update-apply.md) and [`power`](power.md), which are worth a question first.
