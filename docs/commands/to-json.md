# to-json

Write a value as JSON.

```sig
to-json [value?: any] (input?: any)
    -> string
```

A string of JSON for a value: records become objects, lists and
tables arrays, `null` null. Functions, results, handles, shapes and
bytes cannot be written and are refused.

## Arguments

| Argument | |
|---|---|
| `value` | The value, when it is not taken from the pipe. Give one or the other. |
| input | The value, from the pipe. |

## Answers

A string, with no spaces added.

## Examples

```msh
> { name: moss, tags: [a, b] } | to-json
{"name":"moss","tags":["a","b"]}
> [1, 2.5, true, null] | to-json
[1,2.5,true,null]
> (fn [x] { $x }) | to-json
error: to-json: a function is not data (functions, results, handles and bytes never are)
```

## Needs

Nothing. It is part of the language.

## See also

- [`from-json`](from-json.md)
- [`to-data`](to-data.md)
- [The msh language](../msh.md)
