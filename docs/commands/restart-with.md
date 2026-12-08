# restart-with

Restart once with different boot flags.

```sig
restart-with [flags]
    -> ok string | err string
```

Sets the boot's flags for the next start only, says what they are,
and restarts the machine. The flags that normally apply are back for
the start after that. It is for one boot with more logging (`debug=`)
or less (`quiet`) without changing how the machine usually starts.

## Arguments

| Argument | |
|---|---|
| `flags` | The flags for the next boot, as one string: for example `"debug=nvme,net"`, `"debug=all"` or `"quiet"`. |

## Answers

It does not come back when it works: the machine restarts. `err`
when the update service, which keeps the flags, would not set them.

## Examples

```msh
restart-with "debug=nvme"
restart-with quiet
```

## Needs

The system shell. These are functions its startup script defines
(`boot/conf/msh/update.msh`), so they exist at the serial console's
prompt and not in a user's session or a script. They stand on what
that shell holds: the network, to fetch; the system volume, where the
server's address and the download are kept; and the update service's
channel, which is the only thing that can write the boot partition.

## See also

- [`boot-flags`](boot-flags.md), [`boot-flags-set`](boot-flags-set.md), [`boot-flags-next`](boot-flags-next.md)
- [`power`](power.md)
- [Updating](../updating.md)
