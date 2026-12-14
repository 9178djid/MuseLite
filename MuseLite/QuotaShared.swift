import Foundation

/// Quota snapshot shared between the app (which scrapes it from
/// the muse.ai usage page) and the home-screen widget, via an
/// App Group. If the signer strips the App Group entitlement,
/// suiteName defaults simply never reach the widget and it keeps
/// showing its placeholder -- the app itself is unaffected.
enum QuotaShared {
    static let appGroupID = "group.com.qaq60.muselite"
    static let snapshotKey = "muselite.quotaSnapshot"

    struct Snapshot: Codable {
        /// Remaining quota, 0...100.
        var remainingPercent: Double
        /// Page wording for the reset moment, e.g. "12月16日 17:50 重置".
        var resetText: String?
        /// Plan wording if the page showed one, e.g. "免费" / "Plus".
        var planText: String?
        var updatedAt: Date
    }

    static func save(_ snapshot: Snapshot) {
        guard let defaults = UserDefaults(suiteName: appGroupID),
              let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: snapshotKey)
    }

    static func load() -> Snapshot? {
        guard let defaults = UserDefaults(suiteName: appGroupID),
              let data = defaults.data(forKey: snapshotKey) else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: data)
    }
}
