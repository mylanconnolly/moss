# clear

Clear the terminal.

```sig
clear
    -> nothing
```

`clear` wipes the terminal and puts the cursor at the top left.
Ctrl-L at the prompt does the same. Nothing else changes: variables,
functions and the history stay as they were.

## Arguments

None.

## Answers

Nothing.

## Examples

```msh
clear
clear; ls
```

## Needs

The shell, which owns the console it clears. A script run without a
shell does not have this command.

## See also

- [`help`](help.md), [`exit`](exit.md).
- [The shell](../shell.md).
