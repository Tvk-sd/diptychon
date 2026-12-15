import Foundation

/// Watches a single directory for content changes (entries added / removed /
/// renamed) and fires `onChange` on the main queue, debounced. Non-recursive —
/// a Panel only lists one level. Built on a `DispatchSource` vnode watch of the
/// directory's file descriptor: lighter than the `FSEventStream` C API and
/// sufficient for one directory. Re-create it to watch a different directory;
/// it stops itself on deinit.
final class DirectoryWatcher {
    /// Touched on `queue` only, and owned apart from the watcher so `stop()` from
    /// `deinit` can still reach it after the watcher is gone.
    private final class State {
        var source: DispatchSourceFileSystemObject?
        var stopped = false
    }

    private let onChange: () -> Void
    private let debounceInterval: TimeInterval
    private let queue = DispatchQueue(label: "diptychon.dirwatcher")
    private let state = State()
    private var debounce: DispatchWorkItem?

    init(url: URL, debounceInterval: TimeInterval = 0.15, onChange: @escaping () -> Void) {
        self.onChange = onChange
        self.debounceInterval = debounceInterval
        start(url: url)
    }

    deinit { stop() }

    /// `open` can block without limit (an unreachable network share, a folder that
    /// waits on a privacy prompt), and the caller is the main thread. So the open
    /// runs on `queue`, and a change that lands before it returns is caught up by
    /// comparing the directory's modification time with the moment we were asked.
    private func start(url: URL) {
        let requested = Date().timeIntervalSince1970 - 1
        queue.async { [state, weak self] in
            let descriptor = open(url.path, O_EVTONLY)
            guard descriptor >= 0 else { return }
            guard !state.stopped else { close(descriptor); return }
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor,
                eventMask: [.write, .rename, .delete],
                queue: DispatchQueue(label: "diptychon.dirwatcher.events"))
            src.setEventHandler { [weak self] in self?.scheduleFire() }
            src.setCancelHandler { close(descriptor) }
            state.source = src
            src.resume()

            var info = stat()
            if fstat(descriptor, &info) == 0, Double(info.st_mtimespec.tv_sec) >= requested {
                self?.scheduleFire()
            }
        }
    }

    /// Coalesce bursts of events (e.g. a multi-file copy) into one callback.
    private func scheduleFire() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.debounce?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.onChange() }
            self.debounce = work
            DispatchQueue.main.asyncAfter(deadline: .now() + self.debounceInterval, execute: work)
        }
    }

    func stop() {
        debounce?.cancel()
        queue.async { [state] in
            state.stopped = true
            state.source?.cancel()
            state.source = nil
        }
    }
}
