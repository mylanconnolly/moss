# notice-dismiss-all

Clear every notice in the session's list.

```sig
notice-dismiss-all
    -> ok int | err string
```

Every live notice is dismissed, as if the user closed each: a program
waiting for an answer gets `dismissed`. Settings' "Clear all notices".

## Arguments

None.

## Answers

`ok` with how many were dismissed, or `err`.

## Examples

```msh
notice-dismiss-all
```

## Needs

`{ tag: noticeprefs, unit: noticesvc, prefs: true }`, or the control
end.

## See also

- [`notice-dismiss`](notice-dismiss.md), one at a time with the control end.
