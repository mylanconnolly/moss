# usb

List the USB devices plugged in, as a table.

```sig
usb
    -> ok [{ controller: int, port: int, product: string, maker: string, id: string, kind: string, interface: string, driven: int, speed: string }] | err no_usb
```

`usb` asks each USB host controller's driver what devices it has
found and answers with one table, a row a device.

## Arguments

None.

## Answers

`ok` with a table:

- `controller`: which controller, 0 or 1.
- `port`: the port the device is in.
- `product`, `maker`: the names the device gives for itself. Empty
  when it gives none.
- `id`: the maker's and the product's numbers, as `vvvv:pppp` in hex.
- `kind`: the class of the device's first interface, in words, such
  as `storage` or `hub`.
- `interface`: that interface's class, subclass and protocol, as
  `cc/ss/pp` in hex.
- `driven`: how many of the device's interfaces a class driver has
  started.
- `speed`: the speed of the link, in words.

When a controller is up and nothing is plugged in, the table is empty
and still has its columns.

`err no_usb` when no controller is up: the program holds no
controller's driver, or none of them came up.

## Examples

```msh
(usb)?
(usb)? | where driven == 0 | select product maker id
(usb)? | get product
match (usb) { ok $rows => ($rows | len); err _ => 0 }
```

## Needs

The channels of the USB host controllers' drivers (`usb` in a unit's
`give`, up to two). The serial system shell is given them where the
machine has the controllers. A script run by `mshrun` is not wired to
them and always gets `err no_usb`.

## See also

- [`usb-ports`](usb-ports.md) for every port, when `usb` shows less than is plugged in.
- [`usb-tally`](usb-tally.md) for how the controllers' drivers are doing.
- [Devices and drivers](../drivers.md).
