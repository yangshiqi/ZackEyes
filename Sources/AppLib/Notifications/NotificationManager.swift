import Foundation
import UserNotifications
import AppKit
import Shared

/// What kind of blocked-waiting prompt triggered the alert (#169).
public enum WaitingKind: Sendable {
    case permission   // a tool-permission confirmation
    case question     // an AskUserQuestion choice
}

/// Manages macOS user notifications for session events.
@MainActor
public final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {

    public static let shared = NotificationManager()

    /// Called when the user taps a notification. Payload is the session ID.
    public var onSessionTap: ((String) -> Void)?

    /// Called when the user taps an update notification. Payload is the release URL.
    public var onUpdateTap: ((URL) -> Void)?
    public var onCodexResetTap: ((URL) -> Void)?

    /// Cache of loaded NSSound objects keyed by filename. Populated
    /// lazily when a theme's soundFile is first requested.
    private var soundCache: [String: NSSound] = [:]

    private override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    /// Fire-and-forget chime for UI moments like the welcome onboarding.
    /// Respects the user's theme sound choice and the "none" silence
    /// preference. Intentionally drops the Bool return — welcome has no
    /// fallback system sound to pick (unlike the internal notification
    /// callers of `playThemeSound`).
    public func playChime() {
        _ = playThemeSound()
    }

    /// Load and play the selected notification sound for the current theme.
    /// Returns true if a custom sound was played; false means the caller
    /// should fall back to the system notification sound.
    private func playThemeSound() -> Bool {
        let config = ConfigStore()
        let theme = config.loadTheme()
        // User-selected sound, or theme default
        let file = config.loadNotificationSound() ?? theme.defaultSoundFile
        guard let file else { return false }
        // "none" = explicit silence
        if file == "none" { return true }
        // Verify the sound belongs to the current theme's available set
        guard theme.availableSounds.contains(where: { $0.file == file }) else {
            if let fallback = theme.defaultSoundFile, fallback != "none" {
                return playFile(fallback)
            }
            return false
        }
        return playFile(file)
    }

    private func playFile(_ file: String) -> Bool {
        if soundCache[file] == nil {
            guard let url = Bundle.main.url(forResource: file, withExtension: "mp3") else {
                return false
            }
            soundCache[file] = NSSound(contentsOf: url, byReference: true)
        }
        soundCache[file]?.play()
        return true
    }

    /// Request permission on app startup.
    public func requestAuthorization() {
        // `@Sendable` is load-bearing: this type is `@MainActor`, so without it
        // the completion closure is inferred MainActor-isolated. UNUserNotification
        // fires the handler on a background queue, and macOS 15's stricter Swift
        // runtime hard-traps (EXC_BREAKPOINT) on that executor mismatch instead of
        // warning — crashing the app on launch. Marking the closure `@Sendable`
        // makes it genuinely nonisolated; its body only logs Sendable values.
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { @Sendable granted, error in
            if let error = error {
                NSLog("ZackEyes: notification auth error: %@", error.localizedDescription)
            }
            NSLog("ZackEyes: notification auth granted=%@", granted ? "true" : "false")
        }
    }

    /// Tag for the notification title showing which agent emitted the
    /// event. Renders as `[Claude]` / `[Codex]`. Bracketed text stays
    /// crisp on macOS' multi-line notification truncation; emojis would
    /// fight with the existing `⚠️` warning glyph in error titles.
    private static func agentTag(_ agent: AgentKind) -> String {
        switch agent {
        case .claude: return "[Claude]"
        case .codex:  return "[Codex]"
        }
    }

    /// Human name for notification bodies ("Claude Code is waiting…").
    private static func agentName(_ agent: AgentKind) -> String {
        switch agent {
        case .claude: return "Claude Code"
        case .codex:  return "Codex"
        }
    }

    /// Post a critical notification when an agent hits an API error / rate limit.
    public func notifyError(
        sessionId: String,
        agent: AgentKind,
        projectName: String,
        errorLabel: String,
        detail: String?,
        remoteHostName: String? = nil
    ) {
        let content = UNMutableNotificationContent()
        content.title = "⚠️ \(Self.agentTag(agent)) \(Self.displaySafe(projectName)) — \(errorLabel)"
        let agentName = Self.agentName(agent)
        if let remoteHostName {
            content.body = "\(agentName) stopped on \(Self.displaySafe(remoteHostName)). Check the remote terminal."
        } else {
            content.body = Self.sanitizePrompt(
                detail,
                fallback: "\(agentName) hit an API error. Click to jump to the terminal.",
                maxLength: 140
            )
            content.userInfo = ["sessionId": sessionId]
        }
        if playThemeSound() {
            content.sound = nil
        } else {
            content.sound = .defaultCritical
        }
        content.interruptionLevel = .timeSensitive
        let request = UNNotificationRequest(
            identifier: "session-error-\(sessionId)-\(Int(Date().timeIntervalSince1970))",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { @Sendable error in
            if let error = error {
                NSLog("ZackEyes: error notification post failed: %@", error.localizedDescription)
            }
        }
    }

    /// Post a notification when a session finishes its turn.
    public func notifySessionFinished(
        sessionId: String,
        agent: AgentKind,
        projectName: String,
        lastPrompt: String?,
        remoteHostName: String? = nil
    ) {
        let content = UNMutableNotificationContent()
        content.title = "\(Self.agentTag(agent)) \(Self.displaySafe(projectName)) — done"
        if let remoteHostName {
            content.body = "\(Self.agentName(agent)) finished its turn on \(Self.displaySafe(remoteHostName))."
        } else {
            content.body = Self.sanitizePrompt(lastPrompt)
            content.userInfo = ["sessionId": sessionId]
        }
        if playThemeSound() {
            content.sound = nil
        } else {
            content.sound = .default
        }
        let request = UNNotificationRequest(
            identifier: "session-done-\(sessionId)-\(Int(Date().timeIntervalSince1970))",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { @Sendable error in
            if let error = error {
                NSLog("ZackEyes: notification post error: %@", error.localizedDescription)
            }
        }
    }

    /// Post a notification when an agent blocks MID-TASK waiting on the user —
    /// a tool-permission confirmation or an AskUserQuestion choice. Distinct
    /// from `notifySessionFinished` (the turn is NOT done; the agent can't
    /// proceed until the user acts), so it's marked time-sensitive. Callers own
    /// the gating (replay / config / per-session cooldown) — see
    /// `AppDelegate.maybeNotifyWaiting` + `WaitingAlertGate`. (#169)
    public func notifyWaitingForUser(
        sessionId: String,
        agent: AgentKind,
        projectName: String,
        kind: WaitingKind,
        remoteHostName: String? = nil
    ) {
        let content = UNMutableNotificationContent()
        let what = (kind == .question) ? "needs your input" : "needs permission"
        content.title = "\(Self.agentTag(agent)) \(Self.displaySafe(projectName)) — \(what)"
        let agentName = Self.agentName(agent)
        if let remoteHostName {
            content.body = "\(agentName) is waiting on \(Self.displaySafe(remoteHostName)). Respond in the remote terminal."
        } else {
            content.body = "\(agentName) is waiting for you. Click to jump to the terminal."
            content.userInfo = ["sessionId": sessionId]
        }
        // Same fallback contract as the other notifiers: only fall back to the
        // system sound when no custom theme sound played (avoids double / no sound).
        if playThemeSound() {
            content.sound = nil
        } else {
            content.sound = .default
        }
        content.interruptionLevel = .timeSensitive
        // Stable per-session identifier (not timestamped): a "waiting" notice is
        // transient — once answered it's stale — so a new prompt should overwrite
        // the prior one instead of piling up in Notification Center. Delivery +
        // sound still fire on the replacement; the ID only affects accumulation.
        let request = UNNotificationRequest(
            identifier: "session-waiting-\(sessionId)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { @Sendable error in
            if let error = error {
                NSLog("ZackEyes: waiting notification post failed: %@", error.localizedDescription)
            }
        }
    }

    /// Post a notification when a manual /compact finishes (#181). Compact
    /// completion emits PostCompact, not Stop, so the "done" path never fires;
    /// large-context compactions run for minutes and end silently without this.
    public func notifyCompactFinished(
        sessionId: String,
        agent: AgentKind,
        projectName: String
    ) {
        let content = UNMutableNotificationContent()
        content.title = "\(Self.agentTag(agent)) \(Self.displaySafe(projectName)) — compact finished"
        let agentName = Self.agentName(agent)
        content.body = "\(agentName) finished compacting the context. Click to jump to the terminal."
        if playThemeSound() {
            content.sound = nil
        } else {
            content.sound = .default
        }
        content.userInfo = ["sessionId": sessionId]

        let request = UNNotificationRequest(
            identifier: "session-compact-\(sessionId)-\(Int(Date().timeIntervalSince1970))",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { @Sendable error in
            if let error = error {
                NSLog("ZackEyes: compact notification post failed: %@", error.localizedDescription)
            }
        }
    }

    /// Post a notification for a new app version. Only sends once per version
    /// (tracked via UserDefaults).
    public func notifyUpdateAvailable(version: String, releaseURL: URL) {
        let lastNotified = UserDefaults.standard.string(forKey: "lastNotifiedVersion")
        guard lastNotified != version else { return }

        let content = UNMutableNotificationContent()
        content.title = "ZackEyes Update Available"
        content.body = "Version \(version) is available. Click to download."
        content.sound = .default
        content.categoryIdentifier = "update"
        content.userInfo = ["releaseURL": releaseURL.absoluteString]

        let request = UNNotificationRequest(
            identifier: "update-\(version)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { @Sendable error in
            if let error = error {
                NSLog("ZackEyes: update notification failed: %@", error.localizedDescription)
            }
        }
        UserDefaults.standard.set(version, forKey: "lastNotifiedVersion")
    }

    /// Public reset announcement; the account's actual balance is still
    /// verified in Codex /usage, never inferred from this notification.
    public func notifyCodexReset(_ announcement: CodexResetAnnouncement) {
        let content = UNMutableNotificationContent()
        content.title = announcement.kind == .banked
            ? "[Codex] Banked reset announcement"
            : "[Codex] Extra reset announcement"
        switch announcement.phase {
        case .scheduled:
            if let expected = announcement.expectedAt {
                content.body = "Expected \(expected.formatted(date: .abbreviated, time: .shortened)) local time. Check /usage for your account."
            } else if let day = announcement.expectedDay {
                content.body = "Expected day: \(day). Check the original post and your /usage."
            } else {
                content.body = "A public reset was announced. Check the original post and your /usage."
            }
        case .announced:
            content.body = "A public reset was announced; no exact reset time was given. Check /usage for your account."
        case .reportedComplete:
            if let delivered = announcement.reportedDeliveredAt {
                content.body = "Delivery reported at \(delivered.formatted(date: .abbreviated, time: .shortened)) local. Check your /usage."
            } else {
                content.body = "Delivery was reported publicly. Check /usage for your account."
            }
        }
        content.sound = .default
        content.userInfo = ["codexResetURL": announcement.sourceURL.absoluteString]
        let request = UNNotificationRequest(
            identifier: "codex-reset-\(announcement.notificationKey(at: Date()))",
            content: content, trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Sanitize

    /// Clean up a prompt/detail string for notification display.
    /// Strips system messages (XML tags like <task-notification>, <system-reminder>)
    /// that leak into lastUserPrompt when Claude Code processes subagent results.
    static func sanitizePrompt(
        _ text: String?,
        fallback: String = "Claude finished its turn",
        maxLength: Int = 100
    ) -> String {
        guard let text = text, !text.isEmpty else { return fallback }
        // System/internal messages (task-notification, system-reminder, etc.)
        // start with < and contain closing tags. Trim whitespace first since
        // some messages have leading newlines.
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("<") && trimmed.contains("</") { return fallback }
        let clipped = text.count > maxLength ? String(text.prefix(maxLength)) + "..." : text
        return Self.displaySafe(clipped)
    }

    /// Strip control characters and Unicode bidi/format overrides from text shown
    /// in a notification title/body, so a crafted prompt or cwd basename cannot
    /// visually reorder/impersonate which project fired (T-10 / F-008).
    static func displaySafe(_ input: String) -> String {
        String(String.UnicodeScalarView(input.unicodeScalars.filter { s in
            let v = s.value
            if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F) { return false } // C0/DEL/C1
            // bidi/format overrides + zero-width: 200B-200F, 202A-202E, 2066-2069, FEFF
            if (0x200B...0x200F).contains(v) || (0x202A...0x202E).contains(v)
                || (0x2066...0x2069).contains(v) || v == 0xFEFF { return false }
            return true
        }))
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Show banner even when app is foreground
        completionHandler([.banner, .sound])
    }

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let sessionId = userInfo["sessionId"] as? String
        let releaseURLString = userInfo["releaseURL"] as? String
        let codexResetURLString = userInfo["codexResetURL"] as? String
        completionHandler()
        Task { @MainActor [weak self] in
            if let codexResetURLString, let url = URL(string: codexResetURLString) {
                self?.onCodexResetTap?(url)
            } else if let releaseURLString, let url = URL(string: releaseURLString) {
                self?.onUpdateTap?(url)
            } else if let sessionId {
                self?.onSessionTap?(sessionId)
            }
        }
    }
}

/// #181 — decide whether a PostCompact event fires the "compact finished"
/// notification. Manual /compact only: auto-compact happens mid-turn, so the
/// turn's own Stop notification follows anyway and a second chime is noise.
/// Replay suppression (#89) is the caller's job, inline at the AppDelegate
/// call site — same convention as the error/Stop blocks and WaitingAlertGate.
/// Pure + nonisolated so it's unit-testable without notification side effects.
public enum CompactFinishGate {
    /// The event's own `trigger` is authoritative; the session's stored
    /// PreCompact trigger is the fallback for payloads that omit the field.
    /// Shared by the chime gate here and SessionStore's turn-end reset so the
    /// two sites can't drift on resolution order.
    public static func resolvedTrigger(
        eventTrigger: String?, storedTrigger: String?
    ) -> String? {
        eventTrigger ?? storedTrigger
    }

    public static func shouldNotify(
        eventTrigger: String?, storedTrigger: String?
    ) -> Bool {
        resolvedTrigger(eventTrigger: eventTrigger, storedTrigger: storedTrigger) == "manual"
    }

    /// #186 — interactive CC fires PreCompact but never PostCompact
    /// (upstream anthropics/claude-code#78760), so completion is inferred:
    /// compaction runs statusLine-silent and the first reading after it
    /// lands within ~1s carrying the collapsed context. A drop of at least
    /// `dropThreshold` percentage points vs the PreCompact baseline is the
    /// finish signal; an ESC'd compaction never drops, so it stays silent.
    /// Manual-only, like `shouldNotify`.
    public static func inferredFinish(
        trigger: String?,
        baselinePct: Double?,
        currentPct: Double?,
        dropThreshold: Double = 20
    ) -> Bool {
        guard trigger == "manual",
              let baseline = baselinePct,
              let current = currentPct else { return false }
        return baseline - current >= dropThreshold
    }
}

/// Per-session throttle for blocked-waiting alerts (#169). Fires at most once
/// per `cooldown` per session so rapid AskUserQuestion bursts (e.g. brainstorming)
/// and any redelivered pending don't chime repeatedly. Pure + nonisolated so it's
/// unit-testable without the notification side effects.
public enum WaitingAlertGate {
    /// True when enough time has elapsed since the last alert for this session.
    /// `lastAlertedAt == nil` (never alerted) → true.
    public static func shouldAlert(lastAlertedAt: Date?, now: Date, cooldown: TimeInterval) -> Bool {
        guard let last = lastAlertedAt else { return true }
        return now.timeIntervalSince(last) >= cooldown
    }
}
