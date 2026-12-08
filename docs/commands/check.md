# check

Test a value against a shape.

```sig
check [value: any, shape?: shape] (input?: any)
    -> result
```

Answers whether a value fits a shape, as a result: `ok` with the
value when it fits, `err` with a message naming what does not when it
does not. It is the check to make at a boundary, where a value comes
in from a file or another program and the rest of the script should
be able to rely on what it looks like.

The shape comes last. In a pipeline the value is the input and the
shape the only argument.

## Arguments

| Argument | |
|---|---|
| `value` | The value, or, when the value comes from the pipe, the shape. |
| `shape` | The shape, when the value was given as an argument. |
| input | The value, from the pipe. |

## Answers

`ok` with the value unchanged, or `err` with a message.

## Examples

```msh
> let Point = shape { x: int, y: int }
> { x: 1, y: 2 } | check $Point
x: 1
y: 2
> echo ({ x: 1 } | check $Point)
err it has no field 'y'
> echo (check 3 shape int)
ok 3
> echo (check "three" shape int)
err it is three, not int
> ({ x: 1, y: 2 } | check $Point)? | get x
1
```

## Needs

Nothing. It is part of the language.

## See also

- [`signature`](signature.md)
- [`type`](type.md)
- [The msh language](../msh.md)
