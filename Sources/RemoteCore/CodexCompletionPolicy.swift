import Foundation

/// Identifies Codex task completions that carry a user-visible result.
public enum CodexCompletionPolicy {
    public static func shouldNotifyUser(forTaskCompleteMessage rawMessage: String?) -> Bool {
        guard let message = rawMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
              !message.isEmpty else {
            return false
        }
        return !isInternalDecisionMessage(message)
    }

    private static func isInternalDecisionMessage(_ message: String) -> Bool {
        guard let data = message.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let outcome = dict["outcome"] as? String,
              outcome == "allow" || outcome == "deny" else {
            return false
        }
        if dict.count == 1 { return true }
        return dict["risk_level"] != nil
            || dict["user_authorization"] != nil
            || dict["rationale"] != nil
    }
}
