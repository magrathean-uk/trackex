// The figures page 8 shows as text.
extension OnboardingReadiness {
    /// "00:24"; "1:02:03" from an hour.
    static func elapsedText(_ elapsed: Duration) -> String {
        let seconds = max(0, Int(elapsed.components.seconds))
        let (hours, minutes, rest) = (seconds / 3600, seconds % 3600 / 60, seconds % 60)
        let pair = { (value: Int) in value < 10 ? "0\(value)" : "\(value)" }
        return hours > 0 ? "\(hours):\(pair(minutes)):\(pair(rest))" : "\(pair(minutes)):\(pair(rest))"
    }

    static func historyNote(days: Int) -> String {
        switch days {
        case 0: "No history yet"
        case 1: "1 day"
        default: "\(days) days"
        }
    }
}
