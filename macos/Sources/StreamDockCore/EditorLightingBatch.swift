/// Coalesce slider samples into the latest value in each short window. Do not
/// restart the timer on every sample: a continuous drag still previews live.
@MainActor
public final class EditorLightingBatch {
    private var pending: DeckSettings?
    private var task: Task<Void, Never>?
    private var commit: ((DeckSettings) -> Void)?

    public init() {}

    public func stage(_ settings: DeckSettings, commit: @escaping (DeckSettings) -> Void) {
        pending = settings
        self.commit = commit
        guard task == nil else { return }
        task = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(140)) } catch { return }
            self?.flush()
        }
    }

    public func flush() {
        task?.cancel()
        task = nil
        let settings = pending
        let write = commit
        pending = nil
        commit = nil
        if let settings { write?(settings) }
    }
}
