# fs-derived

Count the narrowed views now stacked.

```sig
fs-derived
    -> int
```

`fs-derived` says how many times [`fs-derive`](fs-derive.md) has
narrowed the view without a matching [`fs-leave`](fs-leave.md). It is
0 when the program is using the view it was started with.

## Arguments

None.

## Answers

An int, from 0 to 6. A program that cannot scope views answers 0 and
does not fail.

## Examples

```msh
fs-derived
fs-derived > 0
match (fs-derived) { 0 => "whole view"; _ => "narrowed" }
```

## Needs

Nothing beyond a program that has the file commands.

## See also

- [`fs-derive`](fs-derive.md) and [`fs-leave`](fs-leave.md).
- [What a view is](../filesystem.md#what-a-view-is).
