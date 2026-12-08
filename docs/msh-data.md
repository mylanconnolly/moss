# msh: data

## In one breath

A value can be written down as text and read back as the same value.
The notation is the language's own way of writing values (`{ name:
moss, tags: [a, b], port: 80 }`) with everything that *does* something
left out: no commands, no variables, no arithmetic. So reading a data
file can never run anything, whoever wrote it. `to-data` writes a
value this way and `from-data` reads one.

This one notation is what every settings file on a moss system is
written in: the files that say which programs start at boot, a
program's description of what it needs, your preferences. There is no
second format to learn and no second parser to trust.

For talking to everything else there is JSON (`to-json`, `from-json`),
and for what is not text there are bytes.

Every example that begins with `>` is run by the test suite. This is
one page of [the msh section](msh.md).

## Writing a value: to-data

```msh
> { name: moss, tags: [a, b], port: 80 } | to-data
{name: moss, tags: [a, b], port: 80}
> [1, 2.5, true, null] | to-data
[1, 2.5, true, null]
> "hello" | to-data
hello
> 42 | to-data
42
```

The answer is a string, on one line. It is written so that it reads
back as exactly the same value. A string that would be read as
something else, or that has a space in it, gets its quotes; a float
keeps its fraction; a size written `4kb` is the int it always was.

```msh
> "two words" | to-data
"two words"
> "42" | to-data
"42"
> "true" | to-data
"true"
> 3.0 | to-data
3.0
> 4kb | to-data
4096
> "line one\nline two" | to-data
"line one\nline two"
> { owner: "Ada L.", paths: [a/b, "my docs/x"] } | to-data
{owner: "Ada L.", paths: [a/b, "my docs/x"]}
```

A table is written as a list of records, and read back as one:

```msh
> let files = [{ name: notes.txt, size: 27 }, { name: big.bin, size: 8192 }]
> $files | to-data
[{name: notes.txt, size: 27}, {name: big.bin, size: 8192}]
> $files | to-data | from-data | where size > 1kb | get name
big.bin
```

## Reading a value: from-data

```msh
> "{ name: moss, port: 80 }" | from-data
name: moss
port: 80
> "{ name: moss, port: 80 }" | from-data | get port
80
> "[1, 2, 3]" | from-data | len
3
> "{ size: 4kb, ratio: 0.5 }" | from-data
size:  4096
ratio: 0.5
> "moss" | from-data | type
string
> "\"42\"" | from-data | type
string
```

Data may be laid out over many lines, with one field to a line and no
commas, and `#` starts a comment. This is how settings files are
written:

```msh
{
  # where the service listens
  port:  8080
  hosts: [example.org, example.net]
  limits: {
    body:    4mb
    timeout: 30
  }
}
```

### What data cannot say

`from-data` reads values and nothing else. Anything that would have to
be *run* to have a value is refused, so a file read with it cannot
start a program, read a variable, or do arithmetic:

```msh
> "1 + 1" | from-data
error: data: literal expected (no commands, variables, or operators)
> "\$home" | from-data
error: data: literal expected (no commands, variables, or operators)
> "{ a: (ls) }" | from-data
error: data: literal expected (no commands, variables, or operators)
> "[1, 2" | from-data
error: from-data: ']' expected
```

A word by itself is a string, as it is in the language, so the text
`ls` is the string `ls` and not the command:

```msh
> "ls" | from-data
ls
```

Text that is not data is an error that stops the line. To handle a
file that may be damaged, catch it with `try`, and to make
sure a value read from outside is the kind expected, `check` it
against a [shape](msh-shapes.md):

```msh
> echo (try { "[1, 2" | from-data })
err from-data: ']' expected
> let Config = shape { port: int, hosts: [string] }
> echo ("{ port: 80, hosts: [a, b] }" | from-data | check $Config)
ok {port: 80, hosts: [a, b]}
> echo ("{ port: eighty }" | from-data | check $Config)
err it.port is eighty, not int
```

### What cannot be written as data

Numbers, strings, bools, `null`, lists and records are data. A value
that stands for something living (a function, a handle) or for an
outcome (a result), and raw bytes, are not:

```msh
> (fn [x] { $x }) | to-data
error: to-data: a function is not data (functions, results, handles and bytes never are)
> (ok 1) | to-data
error: to-data: a result is not data (functions, results, handles and bytes never are)
> ("hi" | to-bytes) | to-data
error: to-data: a bytes is not data (functions, results, handles and bytes never are)
```

## Data files

A file of data and a script are both `.msh` files, written in the same
syntax. What a file *is* depends only on how it is read: `source` and
`run` read it as a program, `from-data` as a value.

At a moss prompt, a value is kept in a file and read back like this:

```msh
ls? | to-data | save listing.msh
(open listing.msh)? | from-data | where size > 1mb
```

`save` by itself (and `> path`) writes what you would have seen on the
screen: text for a person. Only a value passed through `to-data` first
reads back as the value.

These are all data files, read by the one reader `from-data` uses:

| File | What it says |
|---|---|
| a unit file (`boot/conf/units/*.msh`) | One program the system starts: its image, what it is given, when. See [Boot and init](boot.md). |
| a manifest, beside a program in a store | What that program needs to be run. See [Filesystems](filesystem.md). |
| `conf/system.msh` | What the system should have: its users and so on. See [Users](users.md). |
| settings (`conf/app/*.msh`, and each user's own) | Preferences, by program. |

A unit file, for the shape of the thing:

```msh
{
  image:    mshrun
  script:   scripts/hello.msh
  oneshot:  true
  profiles: [system]
  give: [
    { tag: view, fs: boot, ro: true }
  ]
}
```

## JSON

`to-json` and `from-json` do the same for JSON, which is what most
other systems speak.

```msh
> { name: moss, tags: [a, b], ratio: 1.5, on: true, gone: null } | to-json
{"name":"moss","tags":["a","b"],"ratio":1.5,"on":true,"gone":null}
> $files | to-json
[{"name":"notes.txt","size":27},{"name":"big.bin","size":8192}]
> "{\"cores\": [1, 2], \"name\": \"moss\"}" | from-json
cores: [1, 2]
name:  moss
> "{\"cores\": [1, 2]}" | from-json | get cores | len
2
> "[{\"a\": 1}, {\"a\": 2}]" | from-json
a
-
1
2
> "{bad" | from-json
error: from-json: not JSON
```

JSON's numbers come back as ints when they are written as whole
numbers, and floats when they have a fraction or an exponent. An array
of objects with the same keys is a table. `null` is `null`.

```msh
> "[3, 3.0, 1e3]" | from-json | map { type $it }
int
float
float
> "{\"a\": null}" | from-json | get a | type
nothing
```

A web request's body is turned into a value this way. At a moss
prompt, where there is a network:

```msh
let reply = (fetch "https://example.org/api/status")?
$reply.body | from-json | get version
```

## Bytes

A string is always valid UTF-8 text. For anything else there is the
`bytes` type: `to-bytes` makes bytes of a string, and `from-bytes`
makes a string of bytes if they are text, which is why it answers a
[result](msh-errors.md).

```msh
> "héllo" | to-bytes
<bytes: 6>
> "héllo" | to-bytes | len
6
> "héllo" | to-bytes | from-bytes
héllo
> type ("héllo" | to-bytes | from-bytes)
result
> match ("hi" | to-bytes | from-bytes) { ok $text => $text; err _ => "not text" }
hi
```

Commands that read from a file or a network connection answer bytes
when asked to, or when what they read is not text.

## Known limits

- **Functions, results, handles, shapes and bytes are not data** and
  cannot be written with `to-data` or `to-json`.
- **`from-data` stops the line on text that is not data**; it does not
  answer a result. Wrap it in `try` where that may happen.
- **`to-data` writes one line.** It does not lay a large value out
  over several. [The formatter](msh-tools.md) will.
- **A record whose field name has a space cannot be written as data.**
  The language cannot write such a name, but JSON can hold one, and
  `to-data` of a value read from that JSON writes text `from-data`
  will not read back. `to-json` is the way out for such a value.
- **JSON numbers too large for an int or a double lose precision or
  are refused**; there are no big numbers.
- `save` writes rendered text, not data, unless the value went through
  `to-data` first.

## Dig deeper

- [Values and types](msh-values.md).
- [Shapes](msh-shapes.md): `check`, for values that came from outside.
- [Boot and init](boot.md): unit files, the largest use of data.
- `lib/mshl.zig`: `parseData` (the reader every data file goes
  through) and `writeData`; `lib/json.zig` for JSON.
