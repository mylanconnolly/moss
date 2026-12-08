# echo

Join its arguments into one string, with spaces between.

```sig
echo [...: any] (input?: any)
    -> string
```

`echo` answers a string made of its arguments, each written as it
would be shown on one line, with a single space between them. It does
not print. At a prompt you see the string because the prompt shows the
value of what you typed; inside a loop or a function an `echo` that is
not the last thing is simply dropped.

It is the easy way to put values of different types into one line of
text, since nothing has to be converted first.

## Arguments

| Argument | |
|---|---|
| `...` | Any number of values of any type. |
| input | A value from the pipe, used when there are no arguments. |

## Answers

A string. A result is written as `ok ...` or `err ...`, a list or
record in its one-line form.

## Examples

```msh
> echo hello there
hello there
> echo there are (2 + 3) of them
there are 5 of them
> echo (int "42") (int "x")
ok 42 err not a number: x
> echo [1, 2] { a: 1 }
[1, 2] {a: 1}
> type (echo 5)
string
```

## Needs

Nothing. It is part of the language.

## See also

- [`str`](str.md)
- [`join`](join.md)
- [The msh language](../msh.md)
