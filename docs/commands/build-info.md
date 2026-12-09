# build-info

Tell which build of the system is running.

```sig
build-info
    -> ok string | err string
```

`build-info` answers the system's build record as text, for
`from-data`: the board it was built for, its version, and a number
that orders two builds.

It is for a program that cannot read the system volume, as an
application in a session cannot. At the serial console the same
record is the file `boot/conf/build.msh`.

## Answers

`ok` with the record's text, such as
`{ board: "rpi5", version: "2026.12.09.2209-d214715", build: 1796853000 }`.

`err` with a sentence when this program was not given the boot
archive, or the archive has no build record.

## Examples

```msh
(build-info)? | from-data | get version
match (build-info) { ok $t => (from-data $t).board; err _ => "unknown" }
```

## Needs

The boot archive, which a unit asks for with `grant: [bootfs]`. A
script run by the system's script runner has it when its unit says
so; the interactive shell answers `err`.

## See also

- [`update-verify`](update-verify.md), which compares an update with
  what is running.
- [Updating](../updating.md).
