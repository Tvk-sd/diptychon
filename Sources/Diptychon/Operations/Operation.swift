import Foundation

/// ADR 0004 and ADR 0013: every file operation is a reversible `Operation` that
/// knows its own inverse, so a multi-level undo stack is cheap. (CONTEXT.md calls
/// this an *Operation*, deliberately not "command".)
///
/// `apply` does the work and reports 0...1 progress; `revert` is the inverse. If
/// `apply` throws, the caller runs `revert` to take back the part that was done.
protocol Operation: AnyObject {
    var title: String { get }
    func apply(progress: @escaping (Double) -> Void) async throws
    func revert() async throws
}

/// How to resolve a pre-write name collision (chosen before any bytes are written).
enum CollisionResolution {
    case overwrite // the existing item goes to the Trash, so ⌘Z brings it back.
    case rename    // write under a unique " 2"/" 3"… name.
    case skip      // leave the existing file, don't copy this source.
}

/// Why an Operation refused or could not finish. The description is shown to the user.
enum OperationError: LocalizedError {
    case destinationInsideSource(URL)
    case wouldReplaceFolderHoldingSource(URL)
    case couldNotCreate(URL)
    case placeTaken(URL)
    case noLongerEmpty(URL)
    case goneFromTrash(URL)
    case lostInTrash(URL)
    case keptInFolder(URL)
    case tagsDenied(URL)
    case stranded(original: URL, now: URL)

    var errorDescription: String? {
        switch self {
        case .destinationInsideSource(let url):
            "“\(url.lastPathComponent)” can’t go into itself."
        case .wouldReplaceFolderHoldingSource(let url):
            "Replacing “\(url.lastPathComponent)” would remove the item you are moving."
        case .couldNotCreate(let url):
            "“\(url.lastPathComponent)” couldn’t be created here."
        case .placeTaken(let url):
            "Another “\(url.lastPathComponent)” is in its old place."
        case .noLongerEmpty(let url):
            "“\(url.lastPathComponent)” is no longer empty."
        case .goneFromTrash(let url):
            "“\(url.lastPathComponent)” is no longer in the Trash."
        case .tagsDenied(let url):
            "macOS doesn’t allow changing the tags of “\(url.lastPathComponent)”."
        case .keptInFolder(let url):
            "The items couldn’t be moved to the Trash. They are in “\(url.lastPathComponent)”."
        case .stranded(let original, let now):
            "“\(original.lastPathComponent)” couldn’t be put back. It is now named “\(now.lastPathComponent)”."
        case .lostInTrash(let url):
            "“\(url.lastPathComponent)” went to the Trash, and macOS did not say where. Put it back from there."
        }
    }
}

/// Run blocking filesystem work off the main thread **while still honoring the
/// caller's cancellation.** `Task.detached` deliberately inherits nothing from its
/// parent — priority, task-locals, *and cancellation* — so a bare
/// `Task.detached { … Task.checkCancellation() … }.value` can never be stopped by the
/// coordinator: cancelling the awaiting parent leaves the detached loop running to
/// completion (the "Cancel does nothing" bug, issue 34).
/// `withTaskCancellationHandler` bridges the gap: when the awaiting parent is
/// cancelled it forwards the cancel to the detached task, so the loop's existing
/// `Task.checkCancellation()` finally throws `CancellationError` — which the
/// `OperationCoordinator` catches to `revert()` the partial work.
func runOffMainCancellable(_ work: @escaping @Sendable () throws -> Void) async throws {
    let task = Task.detached(priority: .userInitiated, operation: work)
    try await withTaskCancellationHandler {
        try await task.value
    } onCancel: {
        task.cancel()
    }
}

/// True when something sits at `url`, a symlink that points nowhere included.
/// `FileManager.fileExists` follows links and reports a broken one as absent, which
/// makes a write onto that name fail after the collision check said it was free.
func itemExists(at url: URL) -> Bool {
    (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil
}

/// What makes an item on disk that item, whatever path leads to it.
///
/// A URL keeps the resource values it was last asked for, so a plain read can
/// answer for a file that has since been replaced. Drop them before every read.
private func fileIdentity(_ url: URL) -> AnyHashable? {
    var fresh = url
    fresh.removeAllCachedResourceValues()
    let identity = try? fresh.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
    return (identity as? NSObject).map(AnyHashable.init)
}

/// True when both URLs name one item on disk, whatever the spelling: another letter
/// case on a case-insensitive volume, or a path through a symlinked folder.
func isSameItem(_ a: URL, _ b: URL) -> Bool {
    guard let first = fileIdentity(a), let second = fileIdentity(b) else { return false }
    return first == second
}

/// The identities of `url` and of every folder above it.
///
/// One step per path component, so the walk always ends. Walking up with
/// `deletingLastPathComponent` does not: on a URL that came from AppKit or
/// `FileManager`, the parent of "/" is "/..", then "/../..", without end.
private func ancestry(of url: URL) -> Set<AnyHashable> {
    let components = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
    var identities: Set<AnyHashable> = []
    for count in stride(from: components.count, to: 0, by: -1) {
        let ancestor = URL(fileURLWithPath: NSString.path(withComponents: Array(components[..<count])))
        if let identity = fileIdentity(ancestor) { identities.insert(identity) }
    }
    return identities
}

/// True when `url` is `folder` or lies anywhere inside it.
func isInside(_ url: URL, folder: URL) -> Bool {
    guard let target = fileIdentity(folder) else { return false }
    return ancestry(of: url).contains(target)
}

/// The macOS Trash, as the one place an Operation discards to. Returns where the
/// item went, when macOS says.
///
/// A seam for the tests: an app can neither list the real Trash nor read a file in
/// it, and macOS renames an item there when the name is taken, so a test could not
/// check what arrived and would leave its files behind in the user's Trash.
enum SystemTrash {
    static var move: (URL) throws -> URL? = { url in
        var resulting: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
        return resulting as URL?
    }
}

/// The record of what an Operation did to the disk, and the only code that takes it
/// back. Every write an Operation makes goes through here, so nothing an Operation
/// does is out of reach of ⌘Z, and nothing with content in it is removed for good:
/// what has to make room, and what is taken back, goes to the Trash.
final class Journal: @unchecked Sendable {
    private enum Step {
        /// Something this Operation put on disk with content in it (a copy). Taken
        /// back by moving it to the Trash. Never by removing it: there is no cheap
        /// proof that a copy is spare, and the original may be gone by then.
        case created(URL)
        /// An empty folder or file. Taken back by removing it, and only while it is
        /// still empty.
        case createdEmpty(URL)
        case moved(from: URL, to: URL)
        case trashed(original: URL, inTrash: URL)
    }

    private let fm = FileManager.default
    private var steps: [Step] = []

    func copy(_ source: URL, to destination: URL) throws {
        try requireFree(destination)
        do {
            try fm.copyItem(at: source, to: destination)
        } catch {
            // A copy that broke off half-way leaves a part behind. The place was free
            // a moment ago, so the part is ours and the roll-back clears it away —
            // unless the copy failed because someone else took the name in between.
            let takenByAnother = (error as? CocoaError)?.code == .fileWriteFileExists
            if !takenByAnother, itemExists(at: destination) { steps.append(.created(destination)) }
            throw error
        }
        steps.append(.created(destination))
    }

    /// A move that fails records nothing. Across volumes a move is a copy and then a
    /// removal, and after a failure nothing here can tell which of the two sides is
    /// the complete one. Both stay where they are and the user is told.
    func move(_ source: URL, to destination: URL) throws {
        try requireFree(destination)
        try fm.moveItem(at: source, to: destination)
        steps.append(.moved(from: source, to: destination))
    }

    func trash(_ url: URL) throws {
        guard let inTrash = try moveToTrash(url) else { throw OperationError.lostInTrash(url) }
        steps.append(.trashed(original: url, inTrash: inTrash))
    }

    func createFolder(at url: URL) throws {
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        steps.append(.createdEmpty(url))
    }

    func createFile(at url: URL) throws {
        guard fm.createFile(atPath: url.path, contents: Data()) else {
            throw OperationError.couldNotCreate(url)
        }
        steps.append(.createdEmpty(url))
    }

    /// Take every step back, newest first. A step that cannot be taken back stays in
    /// the journal and the first such failure is thrown, so the caller never reports
    /// "Undone" for something that did not move, and a later undo can try again.
    func revert() throws {
        var failure: Error?
        var remaining: [Step] = []
        let pile = makePile()
        for step in steps.reversed() {
            do {
                try takeBack(step, pile: pile)
            } catch {
                failure = failure ?? error
                remaining.append(step)
            }
        }
        steps = remaining.reversed()
        if let pile {
            do {
                try trashPile(pile)
            } catch {
                failure = failure ?? error
            }
        }
        if let failure { throw failure }
    }

    private func takeBack(_ step: Step, pile: URL?) throws {
        switch step {
        case .created(let url):
            guard itemExists(at: url) else { return }
            guard let pile else {
                _ = try moveToTrash(url)
                return
            }
            var place = pile.appendingPathComponent(url.lastPathComponent)
            if itemExists(at: place) { place = WritePlan.uniqueDestination(for: place) }
            try fm.moveItem(at: url, to: place)
        case .createdEmpty(let url):
            guard itemExists(at: url) else { return }
            guard isEmpty(url) else { throw OperationError.noLongerEmpty(url) }
            try fm.removeItem(at: url)
        case .moved(let from, let to):
            guard !itemExists(at: from) else { throw OperationError.placeTaken(from) }
            try fm.moveItem(at: to, to: from)
        case .trashed(let original, let inTrash):
            guard itemExists(at: inTrash) else {
                // Put back by hand (Finder's "Put Back") is the same end state.
                if itemExists(at: original) { return }
                throw OperationError.goneFromTrash(original)
            }
            guard !itemExists(at: original) else { throw OperationError.placeTaken(original) }
            try fm.moveItem(at: inTrash, to: original)
        }
    }

    /// Taking back a copy of many files would put that many loose items in the Trash.
    /// With two or more to discard they are gathered in one folder beside the first,
    /// named after it, and that folder is what goes to the Trash. `nil` when there is
    /// at most one, or when the folder cannot be made (each item is then trashed alone).
    private func makePile() -> URL? {
        let discards = steps.compactMap { step -> URL? in
            if case .created(let url) = step, itemExists(at: url) { return url }
            return nil
        }
        guard discards.count > 1, let first = discards.first else { return nil }
        let name = "\(first.lastPathComponent) and \(discards.count - 1) more"
        var pile = first.deletingLastPathComponent().appendingPathComponent(name)
        if itemExists(at: pile) { pile = WritePlan.uniqueDestination(for: pile) }
        do {
            try fm.createDirectory(at: pile, withIntermediateDirectories: false)
            return pile
        } catch {
            return nil
        }
    }

    private func trashPile(_ pile: URL) throws {
        if (try? fm.contentsOfDirectory(atPath: pile.path))?.isEmpty == true {
            try fm.removeItem(at: pile)
            return
        }
        do {
            _ = try moveToTrash(pile)
        } catch {
            throw OperationError.keptInFolder(pile)
        }
    }

    /// `copyItem` and `moveItem` refuse an occupied destination on their own. Asking
    /// first is what lets the failure path treat what it finds there as its own.
    private func requireFree(_ destination: URL) throws {
        guard !itemExists(at: destination) else {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: destination.path])
        }
    }

    private func moveToTrash(_ url: URL) throws -> URL? { try SystemTrash.move(url) }

    /// Empty for the user. Finder drops a `.DS_Store` into every folder it shows.
    private func isEmpty(_ url: URL) -> Bool {
        if let entries = try? fm.contentsOfDirectory(atPath: url.path) {
            return entries.allSatisfy { $0 == ".DS_Store" }
        }
        return (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) == 0
    }
}

/// Where a copy or move puts each source, decided for the whole batch before the
/// first write. `nil` means "leave this source alone".
///
/// Deciding up front is what lets a refusal change nothing: a batch that would put a
/// folder into itself, or replace the folder its own source lives in, throws here.
struct WritePlan {
    struct Item {
        let source: URL
        let destination: URL
        let replacesExisting: Bool
    }

    let items: [Item]

    /// - Parameters:
    ///   - destinationDirectory: where the sources go. `nil` puts each one beside
    ///     itself, which is what Duplicate does.
    ///   - duplicatesInPlace: a copy onto its own name under `.rename` makes
    ///     "name 2" (Duplicate). A move onto its own name is nothing to do.
    init(sources: [URL], destinationDirectory: URL?, resolution: CollisionResolution,
         duplicatesInPlace: Bool) throws {
        let aboveDestination = destinationDirectory.map(ancestry(of:)) ?? []
        // Every source and every folder above one. Built on the first Replace only.
        var aboveSources: Set<AnyHashable>?
        var items: [Item] = []
        var taken: Set<String> = []
        for source in sources {
            if let identity = fileIdentity(source), aboveDestination.contains(identity) {
                throw OperationError.destinationInsideSource(source)
            }
            let folder = destinationDirectory ?? source.deletingLastPathComponent()
            var destination = folder.appendingPathComponent(source.lastPathComponent)
            var replaces = false
            if taken.contains(destination.path.lowercased()) {
                // A second source with the same name never replaces the first one.
                destination = Self.uniqueDestination(for: destination, taken: taken)
            } else if itemExists(at: destination) {
                let ontoItself = isSameItem(source, destination)
                switch resolution {
                case .skip:
                    continue
                case .rename:
                    if ontoItself && !duplicatesInPlace { continue }
                    destination = Self.uniqueDestination(for: destination, taken: taken)
                case .overwrite:
                    if ontoItself { continue }
                    // Replacing a source of this batch, or a folder that holds one,
                    // would trash the very thing the batch is about to copy or move.
                    let held = aboveSources ?? Self.sourcesAndFoldersAbove(sources)
                    aboveSources = held
                    if let identity = fileIdentity(destination), held.contains(identity) {
                        throw OperationError.wouldReplaceFolderHoldingSource(destination)
                    }
                    replaces = true
                }
            }
            taken.insert(destination.path.lowercased())
            items.append(Item(source: source, destination: destination, replacesExisting: replaces))
        }
        self.items = items
    }

    /// Sources of one batch mostly share a folder, so each folder is walked once.
    private static func sourcesAndFoldersAbove(_ sources: [URL]) -> Set<AnyHashable> {
        var identities: Set<AnyHashable> = []
        var walkedFolders: Set<String> = []
        for source in sources {
            if let identity = fileIdentity(source) { identities.insert(identity) }
            let folder = source.deletingLastPathComponent()
            if walkedFolders.insert(folder.path).inserted { identities.formUnion(ancestry(of: folder)) }
        }
        return identities
    }

    /// "name.ext" -> "name 2.ext", "name 3.ext"… until free on disk and in this batch.
    /// The search has an end by construction; past it the name gets a unique suffix.
    static func uniqueDestination(for url: URL, taken: Set<String> = []) -> URL {
        let dir = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let base = url.deletingPathExtension().lastPathComponent
        func candidate(_ suffix: String) -> URL {
            dir.appendingPathComponent(ext.isEmpty ? "\(base) \(suffix)" : "\(base) \(suffix).\(ext)")
        }
        for n in 2...9_999 {
            let url = candidate(String(n))
            if !itemExists(at: url), !taken.contains(url.path.lowercased()) { return url }
        }
        return candidate(UUID().uuidString)
    }
}

/// Copy a set of sources into a destination directory (the Commander gesture), or
/// beside themselves (Duplicate).
final class CopyOperation: Operation {
    let sources: [URL]
    /// `nil` for Duplicate: each copy lands beside its source.
    let destinationDirectory: URL?
    let resolution: CollisionResolution
    private let journal = Journal()

    init(sources: [URL], destinationDirectory: URL, resolution: CollisionResolution) {
        self.sources = sources
        self.destinationDirectory = destinationDirectory
        self.resolution = resolution
    }

    init(duplicating sources: [URL]) {
        self.sources = sources
        self.destinationDirectory = nil
        self.resolution = .rename
    }

    var title: String {
        let verb = destinationDirectory == nil ? "Duplicate" : "Copy"
        return sources.count == 1 ? "\(verb) “\(sources[0].lastPathComponent)”" : "\(verb) \(sources.count) items"
    }

    func apply(progress: @escaping (Double) -> Void) async throws {
        let sources = self.sources, destDir = self.destinationDirectory, resolution = self.resolution
        let journal = self.journal
        try await runOffMainCancellable {
            let plan = try WritePlan(sources: sources, destinationDirectory: destDir,
                                     resolution: resolution, duplicatesInPlace: true)
            for (index, item) in plan.items.enumerated() {
                try Task.checkCancellation()
                if item.replacesExisting { try journal.trash(item.destination) }
                try journal.copy(item.source, to: item.destination)
                progress(Double(index + 1) / Double(plan.items.count))
            }
            progress(1)
        }
    }

    func revert() async throws {
        let journal = self.journal
        try await Task.detached(priority: .userInitiated) { try journal.revert() }.value
    }
}

/// Sources whose name is already taken in `destinationDirectory` (pre-write check).
func detectCollisions(sources: [URL], destinationDirectory: URL) -> [URL] {
    sources.filter {
        itemExists(at: destinationDirectory.appendingPathComponent($0.lastPathComponent))
    }
}
