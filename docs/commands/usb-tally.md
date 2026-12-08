# usb-tally

Show how each USB controller's driver has been woken.

```sig
usb-tally
    -> ok [{ controller: int, interrupt: bool, interrupts: int, port_events: int, finds: int, reports: int, holders: int, status: string, command: string, wrapper: string, control: string, usb2: string, usb3: string, user: string }] | err no_usb
```

`usb-tally` asks each controller's driver for its counters and a few
of the controller's registers. It is for finding out why a port
change or a key press did not arrive.

## Arguments

None.

## Answers

`ok` with a table, a row a controller:

- `controller`: which controller, 0 or 1.
- `interrupt`: whether the driver has an interrupt.
- `interrupts`: how many times an interrupt woke the driver.
- `port_events`: how many port changes the controller reported.
- `finds`: how many times a question found a port changed that no
  interrupt had told of. More than a few says the interrupt is not
  arriving.
- `reports`: how many reports started keyboards and mice have sent. A
  key down, a key up and a movement are one each.
- `holders`: how many class drivers hold a channel to the controller.
- `status`, `command`: the controller's status and command registers,
  as eight hex digits.
- `wrapper`: what the registers around the controller say they are,
  as eight hex digits. Empty where there are none.
- `control`, `usb2`, `usb3`, `user`: four of those wrapper registers.
  Empty where there are none.

`err no_usb` when no controller's driver answered, or the program
holds none.

## Examples

```msh
(usb-tally)?
(usb-tally)? | select controller interrupt interrupts finds
(usb-tally)? | where finds > 3
```

## Needs

The channels of the USB host controllers' drivers (`usb` in a unit's
`give`, up to two). The serial system shell is given them where the
machine has the controllers. A script run by `mshrun` is not wired to
them and always gets `err no_usb`.

## See also

- [`usb`](usb.md) for the devices plugged in.
- [`usb-ports`](usb-ports.md) for each port's register.
