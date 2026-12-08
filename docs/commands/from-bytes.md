# from-bytes

Read bytes as text.

```sig
from-bytes [bytes?: bytes] (input?: bytes)
    -> ok string | err string
```

The string that bytes are, when they are valid UTF-8. Because they
may not be, the answer is a result.

## Arguments

| Argument | |
|---|---|
| `bytes` | The bytes, when they are not taken from the pipe. |
| input | The bytes, from the pipe. |

## Answers

`ok` with the string, or `err` with a message when the bytes are not valid UTF-8.

## Examples

```msh
> "héllo" | to-bytes | from-bytes
héllo
> ("héllo" | to-bytes | from-bytes)? | len
5
> "x" | from-bytes
error: from-bytes: input is x, not bytes
```

## Needs

Nothing. It is part of the language.

## See also

- [`to-bytes`](to-bytes.md)
- [The msh language](../msh.md)
