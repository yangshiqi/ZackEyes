import Foundation
import SwiftUI
import Combine
import Shared

@MainActor
public final class NotchViewModel: ObservableObject {
    public let sessionStore: SessionStore
    public let demoController: DemoSessionController
    public var onDemoChanged: ((Bool) -> Void)?
    public var presentationStore: SessionStore { isDemoActive ? demoController.store : sessionStore }
    public var isDemoActive: Bool { demoController.isActive }
    public var canStartDemo: Bool { !sessionStore.sessions.values.contains { $0.needsAttention } }
    @Published public var remoteHosts: [RemoteHostStatus] = []
    @Published var selectedQuotaSource: QuotaSource = .automatic
    @Published public var codexResetAnnouncement: CodexResetAnnouncement?
    public var hasActivityForVisibility: Bool {
        !presentationStore.sessions.isEmpty || remoteHosts.contains { $0.keepsVisible }
    }
    public var hasLocalAttention: Bool {
        sessionStore.sessions.values.contains { $0.source.isLocal && $0.needsAttention }
    }
    @Published public var panelState: PanelState = .compact
    /// Drives the first-launch welcome overlay rendered by `NotchRootView`
    /// and `SimulatedNotchFullView`. Toggled by `AppDelegate.maybeShowWelcome()`.
    @Published public var welcomeVisible: Bool = false
    private var cancellables = Set<AnyCancellable>()

    public init(sessionStore: SessionStore, demoController: DemoSessionController = DemoSessionController()) {
        self.sessionStore = sessionStore
        self.demoController = demoController
        // Forward SessionStore changes to trigger SwiftUI re-renders.
        // Nested ObservableObjects don't propagate automatically.
        sessionStore.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
            // objectWillChange precedes mutation; inspect the new live state
            // on the next main-actor turn before deciding to interrupt demo.
            Task { @MainActor [weak self] in
                guard let self, self.isDemoActive, !self.canStartDemo else { return }
                self.stopDemo()
            }
        }.store(in: &cancellables)
        demoController.store.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &cancellables)
        demoController.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }.store(in: &cancellables)
    }

    @discardableResult
    public func startDemo() -> Bool {
        guard canStartDemo else { return false }
        guard !isDemoActive else { return true }
        welcomeVisible = false
        demoController.start()
        onDemoChanged?(true)
        return true
    }

    public func stopDemo() {
        guard isDemoActive else { return }
        demoController.stop()
        onDemoChanged?(false)
    }

    private func actionStore(sessionId: String) -> SessionStore {
        if demoController.store.sessions[sessionId]?.source == .demo { return demoController.store }
        return sessionStore
    }

    public var aggregateState: SessionState {
        presentationStore.aggregateState
    }

    public var primarySession: SessionInfo? {
        presentationStore.primarySession
    }

    public var statusColor: Color {
        switch aggregateState {
        case .idle, .stopped: return AppColors.idle.color
        case .working: return AppColors.activity.color
        case .waiting: return AppColors.attention.color
        }
    }

    public var statusText: String {
        let count = presentationStore.sessions.count
        switch aggregateState {
        case .idle, .stopped:
            return count == 0 ? "no sessions" : (count == 1 ? "idle" : "\(count) idle")
        case .working:
            let working = presentationStore.sessions.values.filter { $0.state == .working }.count
            return working > 1 ? "\(working) working" : "working"
        case .waiting:
            let waiting = presentationStore.sessions.values.filter { $0.pendingPermission != nil }.count
            if waiting == 0 { return "needs remote attention" }
            return waiting > 1 ? "\(waiting) awaiting" : "awaiting approval"
        }
    }

    /// Each action names the request that was on screen when the button was
    /// built. The head of the queue can change between render and click (the
    /// shown request's bridge disconnects and the next is promoted), so
    /// resolving "whatever is current" would answer the wrong one (#199).
    /// A stale id resolves nothing.
    public func approve(sessionId: String, requestId: UUID) {
        actionStore(sessionId: sessionId).resolvePermission(sessionId: sessionId, requestId: requestId, allow: true)
    }

    public func deny(sessionId: String, requestId: UUID) {
        actionStore(sessionId: sessionId).resolvePermission(sessionId: sessionId, requestId: requestId, allow: false)
    }

    /// "Allow Always": approve now and auto-allow this tool for the rest of the
    /// session (see `SessionStore.allowAlways`).
    public func approveAlways(sessionId: String, requestId: UUID) {
        actionStore(sessionId: sessionId).allowAlways(sessionId: sessionId, requestId: requestId)
    }

    /// Answer an AskUserQuestion from the notch (#260). Returns false when
    /// the answer couldn't be handed to the responder — the caller should fall back to
    /// the terminal.
    @discardableResult
    public func submitAskUQAnswer(sessionId: String, requestId: UUID, answers: [String: String]) -> Bool {
        let sessionStore = actionStore(sessionId: sessionId)
        let submitted = sessionStore.submitAskUQAnswer(sessionId: sessionId, requestId: requestId, answers: answers)
        if !submitted {
            sessionStore.deferAskUQToTerminal(sessionId: sessionId, requestId: requestId)
        }
        return submitted
    }

    /// "Answer in terminal" escape hatch (#260): release the bridge so CC
    /// shows its native UI, then jump to the terminal tab.
    public func deferAskUQToTerminal(for session: SessionInfo, requestId: UUID) {
        actionStore(sessionId: session.id).deferAskUQToTerminal(sessionId: session.id, requestId: requestId)
        activateTerminal(for: session)
    }

    /// Click handler: jump to the terminal tab for this session.
    /// Runs on a background task so subprocess + AppleScript calls don't block the UI.
    public func activateTerminal(for session: SessionInfo) {
        guard session.source.isLocal else { return }
        let cachedPid = session.claudePid
        let transcriptPath = session.transcriptPath
        let cwd = session.cwd
        let sessionId = session.id
        let agent = session.agent
        let prompt = session.lastUserPrompt

        let isDetected = session.source == .detected
        Task.detached(priority: .userInitiated) { [weak self] in
            var pid = cachedPid

            if pid == nil && (!isDetected || agent == .codex) {
                // Detected Claude sessions skip slow discovery; detected
                // Codex sessions are jsonl-backed and can often be found by
                // rollout lsof or codex cwd matching.
                pid = TerminalLocator.findAgentPid(
                    agent: agent,
                    transcriptPath: transcriptPath,
                    cwd: cwd
                )
                if let found = pid {
                    await MainActor.run { [weak self] in
                        if var cached = self?.sessionStore.sessions[sessionId] {
                            cached.claudePid = found
                            self?.sessionStore.sessions[sessionId] = cached
                        }
                    }
                }
            }

            var activated = false
            if let pid = pid {
                if agent == .codex, let cwd {
                    _ = TerminalLocator.writeSessionTitle(
                        containingPid: pid,
                        cwd: cwd,
                        sessionId: sessionId,
                        prompt: prompt
                    )
                }
                activated = TerminalLocator.activateTerminal(
                    containingPid: pid,
                    cwd: cwd,
                    sessionId: sessionId
                )
            }
            if !activated {
                // No PID, or the pid-based jump failed (stale pid, walk-up
                // couldn't reach a known terminal, AX denied, etc.). Fall
                // through to cwd-based AX matching across every visible
                // terminal — works as long as the tab title still contains
                // the cwd basename, even if the agent process is gone.
                activated = TerminalLocator.activateTerminalDirectly(
                    sessionId: sessionId, cwd: cwd
                )
            }

            // #42 — this return value used to be discarded, so a click that
            // matched nothing did nothing, said nothing, and left no trace.
            // Classify off-main (AXIsProcessTrusted is a cheap C call) and
            // report on main.
            let failure: JumpFailureReason? = activated ? nil : JumpDiagnostics.classify(
                hadPid: pid != nil,
                hadCwd: !(cwd?.isEmpty ?? true),
                accessibilityTrusted: AXIsProcessTrusted()
            )

            await MainActor.run { [weak self] in
                self?.sessionStore.recordJumpOutcome(sessionId: sessionId, failure: failure)
                EventTrace.shared.record(
                    agent: agent == .codex ? "codex" : "claude",
                    event: "Jump",
                    tool: nil,
                    session: String(sessionId.prefix(8)),
                    replayed: false
                )
                EventTrace.shared.note(
                    failure.map { .dropped($0.traceLabel) } ?? .applied
                )
            }
        }
    }
}
