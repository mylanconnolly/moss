# medit editing core

Adapted from the owner-provided local medit repository. `buffer.zig`
follows `src/buffer.zig` at `627837cd2736dff0fb0f7c457ef14318d4108061`
(first taken at `64b6e6a407380e30a00bb88ad22dd50d2101d378`); `uwidth.zig`
is `src/uwidth.zig` unchanged. No license file was present in that
source checkout.

## What is here

- **Line storage with a terminator per line.** A line never contains its
  terminator; LF, CRLF and a bare CR each end one, and each line remembers
  which, so a file that mixes them (an HL7 v2 batch: CR between segments,
  LF or CRLF between messages) is written back byte for byte.
- **Edits as line splices** (`insertRaw`, `deleteRaw`, `deleteDiscard`)
  whose cost is the lines they touch, not the document: a multi-line
  insert or delete shifts the line array once.
- **A change log** of those splices (`takeChanges`, `Change.merge`,
  `changes_epoch`) for per-line caches. Nothing in Moss reads it yet; it
  is what a highlighter will key on.
- UTF-8 positions, range extraction, and Unicode navigation/width helpers.

## What Moss changed

- **Undo is not in the buffer.** Upstream keeps its op stacks, dirty flag,
  path and LSP version here. `../editor.zig` records the splices instead,
  because Moss bounds history in bytes across every tab of a window
  (`editor.Budget`) and a buffer cannot see the other tabs.
- **Every splice is all-or-nothing.** Each allocation happens before the
  first byte moves; upstream's multi-line delete shrank the first line
  before growing it. `deleteDiscard` removes without copying, so an
  insert can be rolled back with no memory at all.
- **Loading is transactional and byte-exact.** A failed load leaves the
  old document. Nothing is synthesized: upstream gives an empty file a
  final newline on save; here a new document saves exactly what was
  typed.
- **`takeChanges` hands out a list that stays valid** until the next call.
  Upstream returns the slice and then calls `clearRetainingCapacity`,
  which in a safe build overwrites it with `undefined` before the caller
  reads it.
- `disk_bytes` is kept current by every splice, so the document size
  limit is one comparison rather than a scan.
- Word movement keeps Moss's rule (classify the character stepped onto).
- Not copied: the host UI, SDL, filesystem, subprocess and LSP
  dependencies, and the LSP position-encoding helpers.

## Known edges, inherited

- A file's final terminator belongs to its last line and cannot be
  deleted with the cursor: there is no position after it.
- Unicode navigation is the upstream pragmatic combining-mark subset, not
  full grapheme segmentation.
