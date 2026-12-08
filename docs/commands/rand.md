# rand

Answer 16 random bytes as 32 hex digits.

```sig
rand
    -> string
```

`rand` takes 16 bytes from the kernel's entropy pool and answers them
as a string of 32 lowercase hex digits. Each call answers different
bytes.

## Arguments

None.

## Answers

A string, 32 characters long.

The line fails when the kernel's pool has not been seeded, which is
the case when no entropy driver is running, or when the kernel
refuses.

## Examples

```msh
rand
let token = (rand)
write ("tmp/" + (rand) + ".txt") "scratch"
```

## Needs

The shell only. A script run without a shell does not have this
command.

## See also

- [`to-bytes`](to-bytes.md), [`str`](str.md) for working with the string.
- [The shell](../shell.md).
