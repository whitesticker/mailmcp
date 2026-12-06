import Combine
import Foundation

/// Owns live MCP agent connection state and recent tool-call history independently of `AppState`
/// so high-frequency MCP bursts do not invalidate unrelated SwiftUI scenes (mail list, reader, etc.).
@MainActor
final class MCPActivityStore: ObservableObject {
    static let shared = MCPActivityStore()

    @Published private(set) var agents: [MCPAgentConnection] = []
    @Published private(set) var toolHistory: [MCPToolCallRecord] = []
    @Published private(set) var lastActivity: Date?
    @Published private(set) var historyRevision: UInt64 = 0

    private let historyURL: URL
    private let coalesceInterval: TimeInterval
    private let saveDebounceInterval: TimeInterval
    private let saveQueue = DispatchQueue(label: "com.mailmcp.tool-history.io", qos: .utility)

    private var persistHistory = false
    private var historyLimit = MCPCallLog.defaultHistoryLimit

    private var pendingRecords: [MCPToolCallRecord] = []
    private var uiFlushTask: Task<Void, Never>?
    private var diskSaveTask: Task<Void, Never>?

    init(
        historyURL: URL = Paths.toolHistoryURL,
        coalesceInterval: TimeInterval = 0.3,
        saveDebounceInterval: TimeInterval = 1.5
    ) {
        self.historyURL = historyURL
        self.coalesceInterval = max(coalesceInterval, 0)
        self.saveDebounceInterval = max(saveDebounceInterval, 0)
    }

    var agentCount: Int { agents.count }

    func connectionSummary(isUnlocked: Bool) -> String {
        if agentCount == 0 {
            return isUnlocked
                ? "No agent connected"
                : "Unlock to serve agents"
        }
        let label = agentCount == 1 ? "1 agent connected" : "\(agentCount) agents connected"
        if !isUnlocked {
            return "\(label) · vault locked"
        }
        if let lastActivity {
            return "\(label) · last call \(lastActivity.formatted(date: .omitted, time: .shortened))"
        }
        return label
    }

    func configurePersistence(persist: Bool, limit: Int, loadExisting: Bool) {
        persistHistory = persist
        historyLimit = persist ? MCPCallLog.clampedLimit(limit) : MCPCallLog.defaultHistoryLimit
        if loadExisting && persist {
            let url = historyURL
            let cap = historyLimit
            saveQueue.async { [weak self] in
                let loaded = Array(ToolHistoryStore.load(from: url).prefix(cap))
                Task { @MainActor [weak self] in
                    guard let self, self.persistHistory else { return }
                    // Merge anything that arrived before initial disk load completed.
                    if self.toolHistory.isEmpty {
                        self.toolHistory = loaded
                    } else {
                        let existingIDs = Set(self.toolHistory.map(\.id))
                        let tail = loaded.filter { !existingIDs.contains($0.id) }
                        self.toolHistory = Array((self.toolHistory + tail).prefix(self.historyLimit))
                    }
                    if self.lastActivity == nil {
                        self.lastActivity = self.toolHistory.first?.date
                    }
                    self.historyRevision &+= 1
                }
            }
        }
    }

    func updatePersistence(persist: Bool, limit: Int) {
        persistHistory = persist
        historyLimit = persist ? MCPCallLog.clampedLimit(limit) : MCPCallLog.defaultHistoryLimit
        flushPendingUI()
        if persist {
            trimInMemory()
            scheduleDiskSave()
        } else {
            diskSaveTask?.cancel()
            diskSaveTask = nil
            let url = historyURL
            saveQueue.async {
                ToolHistoryStore.remove(at: url)
            }
            if toolHistory.count > MCPCallLog.defaultHistoryLimit {
                toolHistory = Array(toolHistory.prefix(MCPCallLog.defaultHistoryLimit))
                historyRevision &+= 1
            }
        }
    }

    func updateHistoryLimit(_ limit: Int) {
        historyLimit = persistHistory ? MCPCallLog.clampedLimit(limit) : MCPCallLog.defaultHistoryLimit
        flushPendingUI()
        trimInMemory()
        if persistHistory {
            scheduleDiskSave()
        }
    }

    func agentDidConnect(id: UUID) {
        agents.append(MCPAgentConnection(id: id, name: "", version: "", connectedAt: Date()))
    }

    func agentDidIdentify(id: UUID, name: String, version: String) {
        guard let index = agents.firstIndex(where: { $0.id == id }) else { return }
        agents[index].name = name
        agents[index].version = version
    }

    func agentDidDisconnect(id: UUID) {
        agents.removeAll { $0.id == id }
    }

    /// Formats arguments and extracts mailbox tokens on the caller's thread before hopping to `@MainActor`.
    nonisolated func recordToolCall(
        agentName: String,
        tool: String,
        arguments: [String: Any],
        succeeded: Bool,
        date: Date = Date()
    ) {
        let record = MCPCallLog.makeRecord(
            agentName: agentName,
            tool: tool,
            arguments: arguments,
            succeeded: succeeded,
            date: date
        )
        Task { @MainActor [weak self] in
            self?.enqueue(record)
        }
    }

    func enqueue(_ record: MCPToolCallRecord) {
        pendingRecords.append(record)
        if coalesceInterval == 0 {
            flushPendingUI()
            return
        }
        guard uiFlushTask == nil else { return }
        let delayNs = UInt64(coalesceInterval * 1_000_000_000)
        uiFlushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled else { return }
            self?.flushPendingUI()
        }
    }

    func flushPendingUI() {
        uiFlushTask?.cancel()
        uiFlushTask = nil
        guard !pendingRecords.isEmpty else { return }
        let batch = pendingRecords
        pendingRecords.removeAll(keepingCapacity: true)

        // Newest-first ordering: newest element of batch sits at index 0.
        let orderedBatch = batch.reversed()
        let newestDate = batch.map(\.date).max() ?? Date()
        if let current = lastActivity {
            if newestDate > current { lastActivity = newestDate }
        } else {
            lastActivity = newestDate
        }
        toolHistory.insert(contentsOf: orderedBatch, at: 0)
        trimInMemory()
        historyRevision &+= 1

        if persistHistory {
            scheduleDiskSave()
        }
    }

    func clearHistory() {
        uiFlushTask?.cancel()
        uiFlushTask = nil
        diskSaveTask?.cancel()
        diskSaveTask = nil
        pendingRecords.removeAll()
        toolHistory.removeAll()
        historyRevision &+= 1
        if persistHistory {
            let url = historyURL
            saveQueue.async {
                ToolHistoryStore.remove(at: url)
            }
        }
    }

    /// Synchronously flushes any buffered records and pending disk writes (used on app termination and in tests).
    func flushPendingSaveSync() {
        flushPendingUI()
        diskSaveTask?.cancel()
        diskSaveTask = nil
        guard persistHistory else { return }
        let snapshot = toolHistory
        let url = historyURL
        saveQueue.sync {
            ToolHistoryStore.save(snapshot, to: url)
        }
    }

    /// Waits for all queued async disk I/O to finish (intended for deterministic unit tests).
    func waitForDiskIO() {
        saveQueue.sync {}
    }

    private func trimInMemory() {
        if toolHistory.count > historyLimit {
            toolHistory.removeLast(toolHistory.count - historyLimit)
        }
    }

    private func scheduleDiskSave() {
        diskSaveTask?.cancel()
        if saveDebounceInterval == 0 {
            let snapshot = toolHistory
            let url = historyURL
            saveQueue.async {
                ToolHistoryStore.save(snapshot, to: url)
            }
            return
        }
        let delayNs = UInt64(saveDebounceInterval * 1_000_000_000)
        diskSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self, self.persistHistory else { return }
            self.diskSaveTask = nil
            let snapshot = self.toolHistory
            let url = self.historyURL
            self.saveQueue.async {
                ToolHistoryStore.save(snapshot, to: url)
            }
        }
    }
}
