# usb-ports

List every port of the USB controllers, as a table.

```sig
usb-ports
    -> ok [{ controller: int, port: int, status: string, power: bool, connected: bool, enabled: bool, over_current: bool, link: int, speed: int, slot: int }] | err no_usb
```

`usb-ports` reads each port of each controller that came up, whether
or not anything is in it. It is what to read when `usb` shows less
than is plugged in.

## Arguments

None.

## Answers

`ok` with a table, a row a port:

- `controller`: which controller, 0 or 1.
- `port`: the port's number, from 1.
- `status`: the port's status register, as eight hex digits.
- `power`, `connected`, `enabled`, `over_current`: four bits of that
  register, as `true` or `false`.
- `link`: the state of the wire, as xHCI numbers it: 0 working, 4
  off, 5 nothing there, 7 training.
- `speed`: the controller's number for the speed. 0 when nothing is
  there.
- `slot`: the slot the controller's driver gave the device.

`err no_usb` when there is no port to show: the program holds no
controller's driver, or none of them came up.

## Examples

```msh
(usb-ports)?
(usb-ports)? | where connected
(usb-ports)? | where over_current | len
```

## Needs

The channels of the USB host controllers' drivers (`usb` in a unit's
`give`, up to two). The serial system shell is given them where the
machine has the controllers. A script run by `mshrun` is not wired to
them and always gets `err no_usb`.

## See also

- [`usb`](usb.md) for the devices themselves.
- [`usb-tally`](usb-tally.md) for the interrupts and the registers of each controller.
