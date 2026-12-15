import SwiftUI
import Observation

/// Drives `Operation`s and owns the multi-level undo/redo stacks (ADR 0004).
/// Runs work in a cancellable task and publishes progress for the UI.
@MainActor
@Observable
final class OperationCoordinator {
    struct Running {
        var title: String
        var fraction: Double
    }

    private(set) var undoStack: [Operation] = []
    private(set) var redoStack: [Operation] = []
    private(set) var running: Running?

    private var task: Task<Void, Never>?

    /// The step whose undo was just refused, and why. Undo again, straight away and
    /// for the same reason, skips the step, so one step that can never be undone (its
    /// Trash was emptied, say) does not lock away every older step. Anything else the
    /// user does in between forgets it: a skip only ever follows its own warning.
    private var refusedUndo: (step: ObjectIdentifier, reason: String)?

    /// Fired on the main actor after any Operation settles (run success, cancel,
    /// or error; undo; redo) so the owner can re-list affected Panels in one place.
    /// Set once by the owner; the early-return guards (busy, empty stack) do *not*
    /// fire it, since nothing changed.
    var onOperationSettled: () -> Void = {}

    /// Fired on the main actor when an Operation *starts* (run, undo, redo) — the
    /// mirror of `onOperationSettled`. The Activity pane uses it to clear a manual
    /// dismissal, so closing the pane during one copy doesn't hide the next one.
    /// Like `onOperationSettled`, the early-return guards do not fire it.
    var onOperationStarted: () -> Void = {}

    /// Fired with a human message + SF Symbol whenever the user needs telling: after
    /// an undo or redo ("Undone — Moved 12 items", issue 18), and when an Operation
    /// failed or was not started. A forward Operation that worked does not toast: the
    /// user just did it on purpose.
    var onToast: (_ text: String, _ systemImage: String) -> Void = { _, _ in }

    /// The symbol on every toast that reports a problem. Shared so the UI can keep
    /// those on screen longer than a plain "Undone".
    static let problemImage = "exclamationmark.triangle"

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    /// Apply `op`; on success push it onto the undo stack and clear redo. Returns
    /// false, and says why, when another Operation is still running.
    @discardableResult
    func run(_ op: Operation) -> Bool {
        if let running {
            onToast("\(op.title) didn’t start — “\(running.title)” is still running", Self.problemImage)
            return false
        }
        refusedUndo = nil
        running = Running(title: op.title, fraction: 0)
        onOperationStarted()
        task = Task {
            do {
                try await op.apply { fraction in
                    Task { @MainActor in self.running?.fraction = fraction }
                }
                undoStack.append(op)
                redoStack.removeAll()
            } catch {
                // Cancelled or failed half-way: take back the part that was done, so
                // the folders are as they were. If even that fails, the leftovers stay
                // reachable with ⌘Z.
                let rolledBack = (try? await op.revert()) != nil
                if !rolledBack { undoStack.append(op) }
                if !(error is CancellationError) {
                    onToast("\(op.title) failed — \(error.localizedDescription)", Self.problemImage)
                }
            }
            running = nil
            onOperationSettled()
        }
        return true
    }

    func cancel() { task?.cancel() }

    func undo() {
        guard running == nil, let op = undoStack.last else { return }
        undoStack.removeLast()
        running = Running(title: "Undo \(op.title)", fraction: 0)
        onOperationStarted()
        task = Task {
            do {
                try await op.revert()
                redoStack.append(op)
                refusedUndo = nil
                onToast("Undone — \(op.title)", "arrow.uturn.backward")
            } catch where refusedUndo?.step == ObjectIdentifier(op)
                        && refusedUndo?.reason == error.localizedDescription {
                refusedUndo = nil
                onToast("Skipped \(op.title) — it can’t be undone: \(error.localizedDescription)", Self.problemImage)
            } catch {
                // Revert failed (e.g. an old name is occupied again): the op is
                // still applied, so keep it undoable and say so — never a false
                // "Undone" for files that didn't move back.
                undoStack.append(op)
                refusedUndo = (ObjectIdentifier(op), error.localizedDescription)
                onToast("Couldn’t undo \(op.title) — \(error.localizedDescription) Undo again to skip this step.",
                        Self.problemImage)
            }
            running = nil
            onOperationSettled()
        }
    }

    func redo() {
        guard running == nil, let op = redoStack.last else { return }
        redoStack.removeLast()
        refusedUndo = nil
        running = Running(title: "Redo \(op.title)", fraction: 0)
        onOperationStarted()
        task = Task {
            do {
                try await op.apply { fraction in
                    Task { @MainActor in self.running?.fraction = fraction }
                }
                undoStack.append(op)
                onToast("Redone — \(op.title)", "arrow.uturn.forward")
            } catch {
                // Take back the part that was redone and keep the redo. If that part
                // cannot be taken back, it is on disk, and ⌘Z must still reach it.
                let rolledBack = (try? await op.revert()) != nil
                if rolledBack { redoStack.append(op) } else { undoStack.append(op) }
                onToast("Couldn’t redo \(op.title) — \(error.localizedDescription)", Self.problemImage)
            }
            running = nil
            onOperationSettled()
        }
    }
}
