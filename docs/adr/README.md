# Architecture Decision Records

Each file records one decision that is expensive to reverse: what was decided,
when, why, and what it rules out. A record is never edited to look right in
hindsight — when a decision is overturned, the old record gets a *Superseded*
line and the new one explains what changed.

| # | Decision |
|---|---|
| [0001](0001-non-sandboxed-direct-distribution.md) | Non-sandboxed app, direct distribution, no App Store |
| [0002](0002-pure-swiftui-with-table.md) | Pure SwiftUI UI, using `Table` for the file list |
| [0003](0003-panel-source-abstraction.md) | Panel Source abstraction; local folders only for now |
| [0004](0004-reversible-command-undo.md) | File operations are reversible Commands with multi-level undo |
| [0005](0005-no-custom-tag-color-registration.md) | Custom tag colors are not registered into Finder's private store |
| [0010](0010-diptychon-is-free.md) | Diptychon is free |
| [0011](0011-diptychon-is-mit-licensed.md) | Diptychon is MIT-licensed |
| [0013](0013-an-operation-never-removes-an-item-for-good.md) | An Operation never removes an item for good |

**On the gaps.** Numbering is continuous in the private working repo. Records
that turn on go-to-market, pricing experiments, design process or how the
private repo is organised are not published here, so **0006 to 0009 and 0012
are absent**. A couple of the published
records refer to a withheld one by number; that is why you cannot open it.
0007 is also superseded — it set a one-time purchase, and
[0010](0010-diptychon-is-free.md) replaced it with free.

Everything that bears on the code or the licence is in the table above. The
no-telemetry behaviour that 0006 recorded still holds and is stated in the
README: no network calls except the ones you trigger yourself.
