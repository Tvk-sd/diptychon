# Diptychon

A fast, keyboard-first, **dual-panel** file manager for macOS. The name (a *diptych*,
a two-panel work) reflects the core: two directories side by side, so you can see
source and destination at once and move files between them without copy-paste
juggling.

> **Status:** pre-1.0, actively developed. Native Swift / SwiftUI / AppKit — **no
> Electron, no bundled runtime.**

## Download

**[diptychon.com/download](https://diptychon.com/download)** — a universal build,
signed and notarized by Apple. Free, no account, MIT-licensed. macOS 14 or later.
The same disk image is attached to every [GitHub release](https://github.com/Tvk-sd/diptychon/releases).

With Homebrew:

```sh
brew install --cask tvk-sd/tap/diptychon
```

Measured on the 0.2.1 release artifact:

| | Size |
|---|---|
| Download (disk image) | 2.3 MB |
| Installed, universal (Intel + Apple Silicon) | 10.8 MB |
| Apple Silicon slice of the binary alone | 5.2 MB |

That is the whole app — no bundled browser engine, no embedded runtime, so none of
it is framework weight. The only third-party code in the binary is
[SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) for the embedded terminal
(MIT; the notice ships inside the bundle).

**It does not phone home.** No telemetry, no analytics, no account, no update ping.
The app makes no network calls except the ones you trigger yourself.

Prefer to build it yourself? See [Build from source](#build-from-source).

---

## The 60-second model

1. **Two Panels, side by side.** Each shows one directory.
2. **One is Active** (accent border). Press **`⇥`** (Tab) to switch which Panel is Active.
3. **The Active Panel is the source; the Inactive Panel is the destination** for the
   Commander gesture: **`⌥⌘→` / `⌥⌘←`** copies the Active selection into the Inactive
   Panel. (`⇧` added → *move* instead of copy.)
4. **Everything is undoable.** `⌘Z` steps back through your operations (except
   overwrites, which are destructive by nature and say so).

That's the whole mental model. Full walkthrough → **[docs/user-guide.md](docs/user-guide.md)**.
Every shortcut → **[docs/keyboard-reference.md](docs/keyboard-reference.md)**.

---

## What it does

- **Commander gestures** — copy (`⌥⌘→/←`) or move (`⌥⇧⌘→/←`) to the Inactive Panel.
- **Reversible operations** — multi-level undo/redo (`⌘Z` / `⇧⌘Z`) with an on-screen
  toast naming what was reversed.
- **Finder tags** — set and clear real Apple tags that round-trip with Finder, and
  filter a Panel by tag. The clipboard follows Finder's conventions too: Diptychon
  rides the ecosystem instead of inventing a private one.
- **Keyboard-first, not keyboard-hostile** — chorded gestures for power, but Finder's
  own bindings (`⌘C`/`⌘V`, `⇧⌘G`, `␣` for QuickLook) still do what you expect, so
  muscle memory transfers.
- **Staging** — collect files from anywhere into a virtual set, then act on them
  together (`⇧⌘S` to stage, `⇧⌘B` to show/hide).
- **QuickLook** (`␣`) and an inline **preview / inspector** pane.
- **Navigation** — clickable path bar, Go to Folder (`⇧⌘G`), back/forward
  (`⌘←` / `⌘→`), and a left sidebar of places.
- **Search and Filter, kept apart** — `⌘F` searches recursively from Home with fuzzy,
  path-aware matching; `⇧⌘F` filters the folder you're looking at.
- **Embedded terminal** (`⌘J`) — opens across both Panels, already in the Active
  Panel's folder.
- **Gadgets** — declarative external-tool actions you define in JSON and run from the
  palette. No plugin API, no scripting language, on purpose.
- **Activity pane** — see a running copy and cancel it; nothing blocks the window.
- **Renaming** — inline single-file rename (`⌘R`) and multi-file **batch rename** with
  live preview.
- **Drag & drop** to and from Finder.
- **Command palette** (`⌘K`) — run any action by name, each showing its current
  shortcut. Every command also sits in the menu bar, labelled with *your* binding.
- **Remappable keyboard** — rebind anything in Settings (`⌘,`), except the structural
  keys navigation depends on.

Directory loads run off the main thread, so a large folder gives you a loading state
and then rows rather than a frozen window. It is not instant on very large folders.

---

## What it deliberately does *not* do

These are **choices**, not gaps — they defend "lightweight":

- **No remote or cloud mounts** (SFTP, S3, WebDAV…). Diptychon is local-first. The
  internal *Panel Source* abstraction leaves the door open, but today it is local only.
- **No archive-as-folder**, no folder **sync/compare**.
- **A small sidebar** — just the places people actually jump to.

If your core job is remote server access, Diptychon is the wrong tool and will stay
the wrong tool. It aims to be the light, reliable, native dual-panel for **local** work.

---

## Build from source

The `.xcodeproj` is **generated** from `project.yml` by
[XcodeGen](https://github.com/yonaskolb/XcodeGen) and is gitignored — regenerate it
after cloning or after editing `project.yml`.

```sh
brew install xcodegen          # one-time
xcodegen generate              # create Diptychon.xcodeproj from project.yml
open Diptychon.xcodeproj       # build & run in Xcode (⌘R)
```

Or from the command line:

```sh
xcodebuild -scheme Diptychon -destination 'platform=macOS' build
xcodebuild -scheme Diptychon -destination 'platform=macOS' test   # unit + UI tests
```

- **Requirements:** macOS 14+. Built and tested with Xcode 26.6.
- **Signing:** ad-hoc ("Sign to Run Locally") — no Apple Developer team needed to
  build and run it yourself.
- **Full Disk Access:** some file operations need it, and Diptychon asks on first use.
- **Start folder:** set `DIPTYCHON_DIR=/some/path` to override the initial directory.

**Packaging a signed build?** See **[docs/distribution.md](docs/distribution.md)** and
[`scripts/release.sh`](scripts/release.sh) — the whole build, sign, notarize and
staple path.

---

## Project layout

| Path | What |
|------|------|
| `Sources/Diptychon/` | App source (Swift/SwiftUI/AppKit) |
| `Tests/` | Unit + UI tests |
| `LICENSE` | MIT licence for Diptychon's own source |
| `Resources/THIRD-PARTY-NOTICES.txt` | Licences of bundled third-party code, shipped inside the app |
| `CONTEXT.md` | Domain language — the canonical vocabulary (Panel, Active/Inactive, Operation, Tag…) |
| `CODING_STANDARDS.md` | Code conventions this repo holds itself to |
| `docs/adr/` | Architecture Decision Records |
| `docs/user-guide.md` | Full user walkthrough |
| `docs/keyboard-reference.md` | Complete keyboard cheat-sheet |
| `docs/gadgets.md` | How to define external-tool actions |
| `docs/distribution.md` | Build, sign, notarize and ship runbook |
| `project.yml` | XcodeGen spec — the source of truth for the project file |
| `scripts/release.sh` | The release pipeline, end to end |

---

## Contributing

Bug reports and pull requests are welcome. Start with
**[CONTRIBUTING.md](CONTRIBUTING.md)** — it covers the conventions that matter here
and says plainly what this project will and will not take on. A feature that lands
in *What it deliberately does not do* will be declined, with thanks.

---

## Licence

Diptychon is free and MIT-licensed — see [`LICENSE`](LICENSE) and
[ADR 0011](docs/adr/0011-diptychon-is-mit-licensed.md). Bundled third-party code keeps
its own licence; the notices are in
[`Resources/THIRD-PARTY-NOTICES.txt`](Resources/THIRD-PARTY-NOTICES.txt).
