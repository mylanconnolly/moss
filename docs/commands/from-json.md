# from-json

Read a value from JSON.

```sig
from-json [text?: string | bytes] (input?: string | bytes)
    -> any
```

The value a JSON text describes: objects become records, arrays
lists, numbers ints or floats. An array of objects that all have the
same keys is answered as a table.

## Arguments

| Argument | |
|---|---|
| `text` | The JSON, as a string or bytes, when it is not taken from the pipe. |
| input | The JSON, from the pipe. |

## Answers

The value. Text that is not JSON is an error.

## Examples

```msh
> "{\"cores\": [1, 2]}" | from-json | get cores | len
2
> "[1.5, 2]" | from-json
1.5
2
> "[{\"a\": 1}, {\"a\": 2}]" | from-json | get a
1
2
> "nope" | from-json
error: from-json: not JSON
```

## Needs

Nothing. It is part of the language.

## See also

- [`to-json`](to-json.md)
- [`from-data`](from-data.md)
- [The msh language](../msh.md)
