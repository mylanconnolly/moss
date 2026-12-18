# web-agent

Say who the browser tells sites it is.

```sig
web-agent
    -> string
```

`web-agent` answers the one string the browser sends with every
request as `User-Agent` and gives a page's scripts as
`navigator.userAgent`: moss's own, in the shape sites parse
(`Mozilla/5.0 (moss; ARCH) Moss/VERSION`), claiming no other browser's
engine. The browser's Settings show it under About.

## Answers

A string.

## Examples

```msh
web-agent
```

## Needs

Nothing.

## See also

- [`url-shown`](url-shown.md).
