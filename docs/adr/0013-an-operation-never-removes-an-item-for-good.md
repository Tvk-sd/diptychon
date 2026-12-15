# An Operation never removes an item for good

Decided 2026-12-01. Revises one consequence of ADR 0004, which accepted that
"overwrites are explicitly not undoable".

## The decision

No Operation calls a permanent delete on anything that may hold the user's work.
An item that has to make room goes to the Trash, and the Operation records where
it went, so `⌘Z` puts it back.

Three rules follow, and one type enforces them. `Journal` in
`Sources/Diptychon/Operations/Operation.swift` is the only code that writes to
the disk on behalf of copy, move, trash and create, and the only code that takes
those writes back.

- **Replace is undoable.** Choosing Replace in the collision dialog trashes the
  existing item first. Undo removes the new item and restores the old one.
- **A failure changes nothing.** When an Operation fails or is cancelled half-way,
  the coordinator takes back the part that was done and tells the user why. If
  the take-back itself fails, the Operation stays on the undo stack.
- **A copy that is taken back goes to the Trash.** Undo of a copy, and the
  roll-back of a copy that failed or was cancelled, never remove the copy. Two or
  more copies are gathered in one folder, named after the first, and that folder
  is what goes to the Trash.
- **Undo never guesses.** Undo of New Folder refuses once the folder holds
  something other than Finder's `.DS_Store`. Undo of a move or a trash refuses
  when another item took the old place.
- **A refused undo never locks the history.** The first refusal keeps the step
  and says why. Undo again, straight away and for the same reason, skips the
  step and says so, which frees the steps before it.

A copy or move is planned for the whole batch before the first write
(`WritePlan`). A plan that would put a folder into itself, or replace a source of
the batch or a folder that holds one, is refused before anything changes.

## Why

ADR 0004 put the safeguard at the collision dialog and accepted permanent loss
behind it. Reading the code on 2026-12-01 showed five ordinary paths to that
loss, all reproduced against the real Operations (issue 103): redo after a
refused undo deleted the moved file, Replace onto a parent folder deleted the
folder that held the source, Replace on a folder deleted it whole, two sources
with one name replaced each other, and undo of New Folder deleted a folder the
user had filled since. A file manager that promises undo cannot keep an
exception that large behind one dialog.

## Considered options

- **Keep the exception, add guards per path** — rejected. Five paths were found
  by reading; nothing says there is no sixth. One rule in one type is checkable.
- **Merge folders on Replace** — not chosen now. It is the behaviour dual-pane
  users expect, but it is a feature with its own per-file prompts. Replace stays
  whole-folder, says so in the dialog, and is undoable.
- **Remove an undone copy while it is "untouched"** — built twice on
  2026-12-01, rejected in review twice. Checked by size and date, it removed the
  only copy once the original was deleted, and a copy the user had tagged.
  Checked by change time against an unchanged original, it still trusted file
  numbers and timestamps that FAT and network volumes do not keep. There is no
  cheap proof that a copy is spare, so the code no longer looks for one.

## Consequences

- `Operation` no longer has `isUndoable`. Every Operation is.
- Undoing a large copy fills the Trash with that copy until the Trash is emptied.
- Replace and undo-of-copy need a Trash. On a volume without one (many network
  shares) Replace fails with a message, undo of a copy is refused, and a copy
  that breaks off half-way can leave its part behind, or in a folder named
  "… and N more" beside it. The app says so each time. It does not fall back to
  a permanent delete.
- A move that fails across volumes is not rolled back for the item it failed on:
  nothing can tell which side is complete. Both sides stay and the user is told.
- Emptying the Trash ends the undo for a replaced item. Undo reports that the
  item is no longer in the Trash, and a second undo skips the step.
