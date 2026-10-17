# Diptychon user guide

A task-by-task walkthrough. For the bare shortcut list, see
[keyboard-reference.md](keyboard-reference.md). Terms here follow
[`CONTEXT.md`](../CONTEXT.md) exactly — **Panel**, **Active/Inactive Panel**,
**Operation**, **Tag**.

---

## 1. The dual-Panel model

Diptychon shows two **Panels** side by side, each listing one directory. Exactly one is
the **Active Panel** (marked with an accent border) — it has focus and is the source of
keyboard-driven Operations. The other is the **Inactive Panel**.

- **Switch which Panel is Active:** `⇥` (Tab), or click into a Panel.
- **Why two?** So the source and the destination are both on screen. Moving files is a
  single gesture, not a copy-paste round trip through one window.

The **Destination** of an Operation is resolved *per gesture*, not fixed:

| Gesture | Destination |
|---------|-------------|
| Commander copy/move (`⌥⌘→/←`) | the **Inactive Panel** |
| Clipboard paste (`⌘V`) | the **Active Panel** |
| Drag & drop | wherever you drop |

---

## 2. Navigating

- **Open / enter:** `↩` or double-click. **Go up:** `⌘↑`.
- **Back / forward:** `⌘←` / `⌘→`. The bracket pair `⌘[` / `⌘]` still works as a
  US-layout alias — on a German keyboard `[` is ⌥8 5, so that chord can never match.
- **Path bar:** the breadcrumb above each Panel is clickable — jump to any ancestor.
  Paste an absolute path into Search and it navigates there directly.
- **Go to Folder:** `⇧⌘G`, then type or paste a path.
- **Sidebar:** `⌘B` shows/hides a left sidebar of places you pin. It's deliberately
  smaller than Finder's — just the jumping-off points people actually use.
- **Show hidden files:** `⇧⌘.`.
- **Menu bar:** every command above also sits in the menus (**Go**, **File**, **View**),
  each labelled with *your* current binding — handy while the chords are still new.

---

## 3. Selecting

Selection is independent of opening. Use `⌘A` (all), `⎋` (none), `⇧⌘I` (invert), plus
the usual click / `⇧`-click / `⌘`-click. Most Operations act on the **selection** if
there is one, otherwise on the item under the cursor.

---

## 4. Moving & copying files

**The Commander way (across Panels):** point the Inactive Panel at your destination,
select in the Active Panel, then:

- `⌥⌘→` / `⌥⌘←` — **copy** the selection into the Inactive Panel.
- `⌥⇧⌘→` / `⌥⇧⌘←` — **move** it instead.

**The Finder way (clipboard):** `⌘C` to copy, `⌘V` to paste into the Active Panel, or
`⌥⌘V` to paste-move. Also: `⌘D` duplicate, `⌘⌫` move to Trash, `⇧⌘N` new folder,
`⌃⌘N` new file.

**Name collisions** are caught *before* anything is written — you choose overwrite,
keep-both, or skip.

---

## 5. Undo — the safety net

Every file Operation records its own inverse, so **`⌘Z` undoes multi-level** across
move / copy / trash / rename, and `⇧⌘Z` redoes. Each undo/redo flashes a **toast**
naming exactly what was reversed ("Undone — Moved 12 items"), so blind `⌘Z` never
leaves you guessing.

**The one exception: overwrites.** When an Operation overwrites an existing file, the
original is gone — that can't be reversed. Diptychon says so honestly ("Can't undo — files
were overwritten") rather than offering a misleading undo.

---

## 6. Finder tags

`⌘T` opens tagging for the selection. These are **real Apple Finder tags** stored on the
file — set one here and it shows in Finder; tag in Finder and it shows here. Diptychon
keeps **no parallel tag system**. You can also **filter a Panel by tag** to focus on
just the tagged items.

---

## 7. Staging — collect, then act

Staging is a virtual set you fill from anywhere, then operate on as a group — useful when
the files you care about are scattered across folders.

- **Add selection to Staging:** `⇧⌘S`.
- **Show/hide the Staging panel:** `⇧⌘B`.
- **Remove from Staging:** `⌫` while the Staging panel is focused.

Staging collects *references* to files — it doesn't move or copy anything until you run
an Operation on the staged set.

---

## 8. Previewing & inspecting

- **QuickLook:** `␣` — the same floating preview as Finder.
- **Inline preview / inspector pane:** a dockable pane showing the selected item's
  preview and details, for when you want it always-on rather than a spacebar pop.
- **Get Info:** `⌘I`. **Reveal in Finder:** `⇧⌘R`. **Open With…:** `⌘↩`.
  **Copy path(s):** `⌥⌘C`.
- **Brief view:** `⌘1` switches the Active Panel between the detailed table and a
  compact **brief view** — names + icons in 1–3 fixed columns, laid out
  down-then-across so far more entries fit on screen when you're scanning by name.
  The column count is set from the command palette or the View menu ("Brief View:
  1–3 Columns"). Each Panel remembers its own mode, including across restarts. The
  sort order, filter, and selection carry over unchanged; in brief view `←`/`→` move
  across columns and `↑`/`↓` within a column.
- **Column view:** `⌘2` switches the Active Panel to a Finder-style column browser —
  one folder per column, each showing the contents of the folder highlighted to its
  left. The rules, all of them:
  - **Highlighting a folder opens it to the right.** Click or `↑`/`↓` onto a folder
    and its contents appear in the next column at once. You stay where you are; the
    keyboard does not follow. Highlighting a file, or several rows, closes the
    columns to the right instead.
  - **`↑`/`↓` move within the column that has the keyboard.** The blue highlight
    marks that column; grey highlights in the other columns are the path you came
    down, not where you are typing.
  - **`→` moves the keyboard one column to the right** and picks its first row (a
    folder there opens onward). **`←` moves it one column back** and changes nothing
    else — the columns to the right stay, with their highlights. `←` in the first
    column does nothing; use `⌘↑` to leave the tree.
  - **`⇥` switches Panels, never columns.** Coming back, the keyboard lands in the
    column it left.
  - The Panel's folder — for the breadcrumb, the terminal, copy and move — is
    always the last column. Copy/move/trash act on the last column's selection.

---

## 9. Renaming

- **One file, inline:** `⌘R` renames in place.
- **Many files, batch:** the batch-rename tool offers multiple modes (find/replace,
  numbering, etc.) with a **live preview** so you see the result before committing.

---

## 10. Drag & drop

Drag within a Panel, between Panels, and **to/from Finder** — Diptychon interoperates
with the rest of the system rather than being a walled garden.

---

## 11. The command palette

`⌘K` opens the command palette: start typing an action's name and run it with `↩`. Every
action shows its keyboard shortcut next to it, so the palette doubles as a discovery
tool while you learn the chords.

---

## 12. Finding files — Search and Filter are different tools

Two fields, two jobs. Mixing them up is the most common early confusion:

| | `⌘F` **Search** | `⇧⌘F` **Filter** |
|---|---|---|
| Where it looks | recursively, from your Home folder | the Active Panel's current folder |
| What it's for | "where did I put that?" | "narrow what I'm looking at" |
| Matching | fuzzy — typed letters in order, not a substring | name contains |

Search also understands paths: type or paste an absolute path (or one starting with
`~`) and the Panel navigates there instead of searching. Matching a folder in the
path counts, so `proj/inv` finds `Projects/invoices`. Hidden files stay out unless
you flip the eye toggle.

---

## 13. The embedded terminal

`⌘J` opens a terminal across the bottom of both Panels, already `cd`-ed into the
**Active Panel's** folder — no copying paths around. `⌘J` again hides it; the shell
keeps running.

---

## 14. Gadgets — bring your own tools

A gadget runs an external app or command-line tool against your selection, straight
from the command palette. They are **declarative** — a JSON entry, no plugin API and
no scripting language, which is deliberate: the tool stays inspectable.

`⌘K → "Gadgets: Edit Config…"` writes a working starter on first use. Full syntax and
examples: [gadgets.md](gadgets.md).

---

## 15. Watching long operations

Copying a large folder doesn't block the app. The **Activity** pane (the list icon in
the header) shows what's running and lets you cancel it; progress also surfaces as a
toast. Diptychon deliberately has no background queue yet — one Operation runs at a
time, and that's visible rather than hidden.

---

## 16. What Diptychon doesn't do (on purpose)

- **No remote / cloud mounts** (SFTP, S3, WebDAV) — Diptychon is local-first.
- **No archive-as-folder**, no folder **sync/compare**.
- **A restrained sidebar** — less than Finder's, by design.

These keep the app light. If remote server access is your core job, Diptychon is the
wrong tool and will stay the wrong tool — it is the light, reliable, native dual-Panel
for **local** work.

---

*See also:* [keyboard-reference.md](keyboard-reference.md) ·
[../README.md](../README.md) · [../CONTEXT.md](../CONTEXT.md) (domain vocabulary).
