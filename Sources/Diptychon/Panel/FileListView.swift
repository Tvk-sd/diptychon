import SwiftUI
import AppKit

/// ADR 0002 — the file list (the performance-critical heart) lives behind this
/// protocol so the `Table`-based implementation can be swapped for an AppKit
/// `NSTableView` later without touching the rest of the Panel.
///
/// It carries exactly what the Panel needs: the rows, plus bindings for selection
/// and sort order. Opening a row (double-click) is handled at the workspace level
/// via the mouse monitor, so the list stays free of tap gestures that would
/// otherwise swallow single-click selection.
/// The alternating row band, shared by every file list so the table, the brief view
/// and the column browser read as one grid (issues 37/91).
///
/// The system band at full strength was too heavy on screen (Till, 2026-10-24 —
/// "the bands are still hard"). It is damped rather than replaced: still
/// `alternatingContentBackgroundColors`, so light/dark and increased-contrast
/// settings keep working, with only the weight ours to set. One constant, because two
/// lists drawing "almost" the same band is the kind of drift nobody notices until the
/// two sit side by side — which, in this app, they always do.
enum FileListBand {
    /// How much of the system band to keep. Lower = fainter.
    ///
    /// **Full strength, deliberately.** Damping it was tried on 2026-10-24 and put
    /// back the same day: measured on white rows at 255, the system band sits at 242,
    /// 0.35 washed out to 251 and 0.25 vanished entirely — "the lines should have
    /// stayed". The knob kept it tunable from one place, which is the only reason this
    /// constant still exists.
    static let opacity: CGFloat = 1

    /// The fill, or `nil` when the system has no alternating colour to damp.
    static var fill: NSColor? {
        let colors = NSColor.alternatingContentBackgroundColors
        guard colors.count > 1 else { return nil }
        return colors[1].withAlphaComponent(opacity)
    }
}

/// The file lists' scroller: **thin, square, light grey** (Till, 2026-10-24). AppKit's
/// own overlay knob is a dark rounded capsule — correct for a document, too loud beside
/// a dense grid of names where it is the only rounded form on screen.
///
/// Appearance only. The style stays `.overlay`, so it still fades in on scroll or hover
/// and takes no layout width; nothing here makes it a second always-on bar.
final class ThinScroller: NSScroller {
    /// Narrower than the system's. A class override because AppKit asks the *type*,
    /// not the instance, when it lays a scroll view out.
    override class func scrollerWidth(for controlSize: NSControl.ControlSize,
                                      scrollerStyle: NSScroller.Style) -> CGFloat { 9 }

    /// No track: the slot is the grey box behind the knob, and drawing it would put
    /// back exactly the strip this is meant to avoid.
    override func drawKnobSlot(in slotRect: NSRect, highlight: Bool) {}

    override func drawKnob() {
        let knob = rect(for: .knob).insetBy(dx: 2, dy: 0)
        guard knob.width > 0, knob.height > 0 else { return }
        // Square corners, on purpose — same form language as the row bands and the
        // column rules.
        NSColor.tertiaryLabelColor.setFill()
        knob.fill()
    }
}

extension NSScrollView {
    /// Swap both scrollers for `ThinScroller`, keeping the overlay behaviour. Called
    /// from every file list so one scroller style covers the table, the brief view and
    /// the column browser's lanes.
    func useThinScrollers() {
        if hasVerticalScroller { verticalScroller = ThinScroller() }
        if hasHorizontalScroller { horizontalScroller = ThinScroller() }
    }
}

/// Gives a **SwiftUI** `ScrollView` the same `ThinScroller` the AppKit lists use.
///
/// The column browser's left-to-right chain is a SwiftUI `ScrollView`, which exposes no
/// scroller API — so its bar stayed the fat rounded system one while every list inside
/// it had already gone thin (Till, 2026-10-24). Dropped into the content's background,
/// this reaches the backing `NSScrollView` through `enclosingScrollView` and swaps the
/// scroller there. Appearance only; if SwiftUI ever stops backing `ScrollView` with an
/// `NSScrollView`, the lookup fails and the system bar comes back.
struct ThinScrollerAdopter: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Adopter() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class Adopter: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Deferred: on the pass that attaches this view the scroll view above it
            // is not finished wiring its scrollers, and swapping then is undone.
            DispatchQueue.main.async { [weak self] in
                self?.enclosingScrollView?.useThinScrollers()
            }
        }
    }
}

protocol FileListView: View {
    init(
        items: [FileItem],
        selection: Binding<Set<FileItem.ID>>,
        sortOrder: Binding<[KeyPathComparator<FileItem>]>,
        onDrop: @escaping (_ urls: [URL], _ targetFolder: FileItem?) -> Void,
        onPin: @escaping (_ folder: URL) -> Void,
        onAddToStaging: @escaping (_ urls: [URL]) -> Void,
        onRemoveFromStaging: ((_ urls: [URL]) -> Void)?,
        onActivate: ((_ item: FileItem) -> Void)?,
        renameRequest: UUID?,
        onRename: @escaping (_ item: FileItem, _ newName: String) -> Bool,
        accessibilityID: String
    )
}

/// The swap point. The Panel refers to `PanelFileList`, never to a concrete list
/// type. Per ADR 0002 we took the AppKit escape hatch: SwiftUI `Table` couldn't
/// do row-drag + reliable click-selection together, so the list is backed by
/// `NSTableViewFileList`. `TableFileListView` (SwiftUI) is kept as the reference
/// implementation behind the same protocol.
typealias PanelFileList = NSTableViewFileList

/// SwiftUI `Table` implementation of the file list. `Table` is column-based and
/// bridged to `NSTableView` internally, so it virtualizes rows for free.
struct TableFileListView: FileListView {
    let items: [FileItem]
    @Binding var selection: Set<FileItem.ID>
    @Binding var sortOrder: [KeyPathComparator<FileItem>]
    let onDrop: (_ urls: [URL], _ targetFolder: FileItem?) -> Void
    let onPin: (_ folder: URL) -> Void
    let onAddToStaging: (_ urls: [URL]) -> Void
    let onRemoveFromStaging: ((_ urls: [URL]) -> Void)?
    let onActivate: ((_ item: FileItem) -> Void)?
    let renameRequest: UUID?
    let onRename: (_ item: FileItem, _ newName: String) -> Bool
    let accessibilityID: String

    init(
        items: [FileItem],
        selection: Binding<Set<FileItem.ID>>,
        sortOrder: Binding<[KeyPathComparator<FileItem>]>,
        onDrop: @escaping (_ urls: [URL], _ targetFolder: FileItem?) -> Void,
        onPin: @escaping (_ folder: URL) -> Void,
        onAddToStaging: @escaping (_ urls: [URL]) -> Void = { _ in },
        onRemoveFromStaging: ((_ urls: [URL]) -> Void)? = nil,
        onActivate: ((_ item: FileItem) -> Void)? = nil,
        renameRequest: UUID?,
        onRename: @escaping (_ item: FileItem, _ newName: String) -> Bool,
        accessibilityID: String = ""
    ) {
        self.items = items
        self._selection = selection
        self._sortOrder = sortOrder
        self.onDrop = onDrop
        self.onPin = onPin
        self.onAddToStaging = onAddToStaging
        self.onRemoveFromStaging = onRemoveFromStaging
        self.onActivate = onActivate
        self.renameRequest = renameRequest
        self.onRename = onRename
        self.accessibilityID = accessibilityID
    }

    private static let sizeFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        Table(items, selection: $selection, sortOrder: $sortOrder) {
            // `value:` makes each column header sortable; the trailing closure
            // renders the cell.
            TableColumn("Name", value: \.name) { item in
                Label {
                    Text(item.name)
                } icon: {
                    Image(systemName: item.isDirectory ? "folder" : "doc")
                        .foregroundStyle(item.isDirectory ? .blue : .secondary)
                }
                // Drag this row out (to Finder, the other Panel, or a subfolder).
                // `onDrag` (not `draggable`) so a plain click still selects the row.
                .onDrag { NSItemProvider(object: item.url as NSURL) }
                // Folder rows accept drops (drop INTO the folder) + highlight.
                .modifier(FolderDropModifier(item: item, onDrop: onDrop))
            }
            TableColumn("Type", value: \.kind) { item in
                Text(item.kind)
                    .foregroundStyle(.secondary)
            }
            TableColumn("Date", value: \.dateForSort) { item in
                Text(item.modificationDate.map(Self.dateFormatter.string(from:)) ?? "—")
                    .foregroundStyle(.secondary)
            }
            TableColumn("Size", value: \.sizeForSort) { item in
                // Product default: folders show no size. Computing it means walking
                // the subtree, which is not worth a column cell.
                Text(item.size.map { Self.sizeFormatter.string(fromByteCount: $0) } ?? "—")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        // Drops on the list background target the Panel's current directory.
        .dropDestination(for: URL.self) { urls, _ in
            onDrop(urls, nil)
            return true
        }
        .accessibilityIdentifier(accessibilityID)
    }
}

/// Makes a folder row a drop target (drops land inside that folder), highlighting
/// it while a drag hovers. Non-folder rows are inert.
private struct FolderDropModifier: ViewModifier {
    let item: FileItem
    let onDrop: (_ urls: [URL], _ targetFolder: FileItem?) -> Void
    @State private var targeted = false

    func body(content: Content) -> some View {
        if item.isDirectory {
            content
                .background {
                    Rectangle()
                        .fill(Color.accentColor.opacity(targeted ? 0.25 : 0))
                }
                .dropDestination(for: URL.self) { urls, _ in
                    onDrop(urls, item)
                    return true
                } isTargeted: { targeted = $0 }
        } else {
            content
        }
    }
}
