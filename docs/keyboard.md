# The keyboard

Every keyboard of the machine is one seat. What a key types is decided
by the seat's keyboard service, **keysvc**: the layout, the modifiers,
dead keys and the Compose key, which chords are shortcuts, how a held
key repeats, and the accessibility filters. The keyboards' drivers only
say which key went down or came up; the compositor hands each key to
the window that has the focus, and to no one else.

## Layouts

The system has 36 layouts, made from the X keyboard data (credited in
`third_party/xkeyboard-config/`, `third_party/xorgproto/` and
`third_party/libX11/`): US, US International, UK, German, French
(AZERTY), Spanish, Italian, Portuguese, Swedish, Norwegian, Danish,
Finnish, Polish, Czech, Turkish, Dvorak, Colemak, Greek, Russian,
Hebrew, Arabic, Persian, Urdu, Armenian, Georgian, Thai, Inscript for
Hindi and Marathi, Bengali, Gujarati, Gurmukhi, Kannada, Malayalam,
Odia, Tamil and Telugu, and Amharic. `keyboard-layouts` lists them by
name.

- **Control-Alt-Space** moves to the next of your layouts. The top bar
  shows the one typing (`EN`, `DE`, `РУ`, `עב`, `हि`) and its menu
  picks one. The layout is the session's: every window types with it.
- **Right Alt** is AltGr (the third level) on a layout that has one;
  elsewhere it is Alt. Left Alt is always Alt.
- **The login screen** types with the system's layouts, and the strip
  at the top of the screen shows which. The Compose key does nothing
  there (a key set as Compose is its ordinary self); dead keys work.
- **Shortcuts follow the letters on the keys.** On AZERTY, Cmd-Z is the
  key printed Z; on Dvorak, Cmd-C is the key printed C. On a layout
  that is not Latin (Russian, Hebrew, Hindi ...) shortcuts use the US
  letters at the same places, so Cmd-C is where C is on a US keyboard.

## Settings

`conf/keyboard.msh`, in the system's settings (what the login screen
and the disk's passphrase are typed with) and in your home (what your
session types with; the top bar applies it when you sign in, and the
system's come back when you sign out):

```msh
{
  layouts:         [us, de, ru]   # Control-Alt-Space cycles them; the first types
  repeat_delay:    400            # ms before a held key repeats
  repeat_interval: 33             # ms between repeats
  repeat:          true
  compose:         none           # or rmeta, menu, caps
  sticky_keys:     false
  slow_keys:       0              # ms a key must be held to count
  bounce_keys:     0              # ms within which a key's second press is ignored
}
```

`sessionkeyboard` applies such a record at once.

**Settings' Keyboard tab** writes your copy and puts each change in
force as you make it: your layouts in order (find one by the start of
its name and Add it; Up and Down to reorder, Remove; the first types),
the repeat delay and rate or none, the Compose key (None, Right Meta,
Menu, Caps Lock), sticky keys, slow keys and bounce keys. Changing the
list makes its first layout the one typing; changing anything else
leaves the one typing alone.

## Accessibility

- **Sticky keys**: tap Shift, Control, Alt or Cmd and it applies to the
  next key; tap it twice and it stays until you tap it again. The top
  bar shows what is held.
- **Slow keys**: a key counts only once it has been held that long.
- **Bounce keys**: a key pressed again too soon after it came up is
  ignored.
- **Repeat**: its delay and rate, or none.

## The Compose key

When `compose` names a key, pressing it and then two or three more
makes one character: Compose `o` `e` is œ, Compose `s` `s` is ß (the
X Compose table's sequences).

## When the keyboard stops

If the keyboard service stops, nothing types: the top bar says
"Keyboard stopped" and posts a notice. No other program reads the
keyboard in its place, and what is pressed meanwhile is not typed
later. The system starts the service again (up to five times a
minute); the compositor takes it back at once, typing resumes, and a
second notice says the keyboard is back. Until you sign in again it
types with the system's layouts and settings: your session's choice
went with the service that stopped.
