import Foundation

/// Runs open actions one after another (v1.3). Finder can send a second open while the
/// first is still scanning its folders — a second open-with, a Dock drop, a service call —
/// and each scan takes as long as its folders do. Without an order the second could open
/// its windows (and ask its question) first, and a set both actions hold would open twice.
///
/// Each action waits for every action enqueued before it, then plans, then applies. A set
/// opened by an earlier action of the same burst (the actions that overlapped, until the
/// queue drains) is left out of a later one, and so is an item that already opened plainly.
/// A set the user declined to open is not left out: a later action asks again.
@MainActor
public final class FolderOpenSequencer {
    /// What an action's apply step is told besides its plan.
    public struct Turn: Sendable, Equatable {
        /// No action is queued behind this one: a pristine window may close now.
        public let isLast: Bool
        /// An earlier action of this burst opened set windows.
        public let earlierOpenedSets: Bool
    }

    /// Scans `urls` (off the main actor when it reads the disk).
    public typealias Planner = @Sendable ([URL]) async -> FolderOpenPlan
    /// Opens what the plan holds and says whether its sets were opened (false when declined
    /// or when it held none).
    public typealias Apply = @MainActor (FolderOpenPlan, Turn) async -> Bool

    private var tail: Task<Void, Never>?
    private var queued = 0
    private var openedSetPaths: Set<String> = []
    private var openedSetKeys: Set<String> = []
    private var openedPlainPaths: Set<String> = []
    private var burstOpenedSets = false

    public init() {}

    /// No action is waiting or running: an action now would run at once.
    public var isIdle: Bool { queued == 0 }

    /// Queues one action. The returned task ends when the action has been applied.
    @discardableResult
    public func enqueue(_ urls: [URL], plan: @escaping Planner, apply: @escaping Apply)
        -> Task<Void, Never>
    {
        let previous = tail
        queued += 1
        let task = Task { @MainActor in
            await previous?.value
            let planned = await plan(urls)
            let trimmed = leavingOutWhatOpened(planned)
            let turn = Turn(isLast: queued == 1, earlierOpenedSets: burstOpenedSets)
            let openedSets = await apply(trimmed, turn)
            record(trimmed, openedSets: openedSets)
            queued -= 1
            if queued == 0 { endBurst() }
        }
        tail = task
        return task
    }

    // MARK: - Burst bookkeeping

    private func leavingOutWhatOpened(_ plan: FolderOpenPlan) -> FolderOpenPlan {
        var trimmed = plan
        trimmed.sets = plan.sets.filter { !openedSetPaths.contains(Self.path(of: $0.anchor)) }
        trimmed.plainOpens = plan.plainOpens.filter { url in
            if let key = FinderServiceRouting.parSetKey(for: url), openedSetKeys.contains(key) {
                return false
            }
            return !openedPlainPaths.contains(Self.path(of: url))
        }
        return trimmed
    }

    private func record(_ plan: FolderOpenPlan, openedSets: Bool) {
        for url in plan.plainOpens { openedPlainPaths.insert(Self.path(of: url)) }
        guard openedSets, !plan.sets.isEmpty else { return }
        burstOpenedSets = true
        for found in plan.sets {
            openedSetPaths.insert(Self.path(of: found.anchor))
            if let key = FinderServiceRouting.parSetKey(for: found.anchor) {
                openedSetKeys.insert(key)
            }
        }
    }

    private func endBurst() {
        openedSetPaths = []
        openedSetKeys = []
        openedPlainPaths = []
        burstOpenedSets = false
        tail = nil
    }

    /// The spelling `FolderOpenPlan` compares anchors by.
    private static func path(of url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }
}
