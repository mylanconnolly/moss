# use

Read a module: a file of definitions, as a record.

```sig
use [module: string]
    -> record
```

Runs a file of msh in a scope of its own and answers a record of
what it defined. Nothing is added to your session except the name you
give that record. The module's functions find each other inside the
module, and cannot see or change your session's names.

A bare name is a module in the program store: yours first, then the
system's. A name with a `/` in it, or ending `.msh`, is a file.

## Arguments

| Argument | |
|---|---|
| `module` | A module's name, or the path of a file. |

## Answers

A record with a field for each thing the module defined. A module
that is not there, or that fails when run, is an error.

## Examples

```msh
> let math = (use math)
> $math | keys
sum
product
max-of
min-of
mean
clamp
> [3, 1, 2] | $math.sum
6
> [1, 2] | $math.mean
1.5
> $math.clamp 15 0 10
10
```

## Needs

To read a module by name, a view of a program store, which a shell
and a script runner have. To read one by path, a filesystem view. The
language itself only evaluates the text it is handed.

## See also

- [`source`](source.md)
- [`install`](install.md)
- [The msh language](../msh.md)
