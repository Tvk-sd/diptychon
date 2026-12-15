import Foundation

/// Toggle one Finder tag on a set of files as ONE undoable Operation (ADR 0004):
/// take it off when every file has it, otherwise put it on all of them.
///
/// Apply and revert read the tags from disk and change only the one tag. The list
/// can be behind the disk (it never reads the tags of Desktop, Documents and
/// Downloads, and it misses a tag another app added), so the decision is made
/// here, at the moment of the write, and a tag the list did not know about is never
/// written away.
final class SetTagsOperation: Operation {
    private let urls: [URL]
    private let tag: FinderTag
    /// Per file, the tag of that name as it was before, if there was one.
    private var before: [(url: URL, tag: FinderTag?)] = []

    let title = "Set Tags"

    init(urls: [URL], toggling tag: FinderTag) {
        self.urls = urls
        self.tag = tag
    }

    func apply(progress: @escaping (Double) -> Void) async throws {
        let name = tag.name
        let current = urls.map { FinderTag.read(from: $0) }
        let onAll = current.allSatisfy { $0.contains { $0.name == name } }
        before = []
        for (i, url) in urls.enumerated() {
            var tags = current[i].filter { $0.name != name }
            if !onAll { tags.append(tag) }
            do {
                try FinderTag.write(tags, to: url)
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain
                        && (error.code == Int(EACCES) || error.code == Int(EPERM)) {
                // Seen on Desktop and Documents after iCloud Drive managed them: the
                // folder carries a system rule that denies every tag write.
                throw OperationError.tagsDenied(url)
            }
            before.append((url, current[i].first { $0.name == name }))
            progress(Double(i + 1) / Double(max(urls.count, 1)))
        }
    }

    /// Takes back the one tag, on top of whatever tags the file has now. Writing the
    /// whole earlier list back would erase a tag another app added since.
    func revert() async throws {
        let name = tag.name
        for entry in before {
            var tags = FinderTag.read(from: entry.url).filter { $0.name != name }
            if let tag = entry.tag { tags.append(tag) }
            try FinderTag.write(tags, to: entry.url)
        }
    }
}
