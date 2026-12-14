import WidgetKit
import SwiftUI

/// Home-screen quota widget, quota-float style: plan line,
/// big remaining percent, progress bar, reset wording.
/// Background tint follows remaining quota (blue > 50,
/// warm 10...50, orange < 10). Data comes from the app via
/// the App Group; the widget itself never touches the network
/// (it has no muse.ai session), so it refreshes when the app
/// scrapes a new value and asks WidgetCenter to reload.
struct QuotaEntry: TimelineEntry {
    let date: Date
    let snapshot: QuotaShared.Snapshot?
}

struct QuotaProvider: TimelineProvider {
    func placeholder(in context: Context) -> QuotaEntry {
        QuotaEntry(date: Date(), snapshot: QuotaShared.Snapshot(
            remainingPercent: 66, resetText: "周三 17:50 重置",
            planText: nil, updatedAt: Date()))
    }

    func getSnapshot(in context: Context,
                     completion: @escaping (QuotaEntry) -> Void) {
        completion(QuotaEntry(date: Date(),
                              snapshot: QuotaShared.load()))
    }

    func getTimeline(in context: Context,
                     completion: @escaping (Timeline<QuotaEntry>) -> Void) {
        let entry = QuotaEntry(date: Date(), snapshot: QuotaShared.load())
        // The app reloads timelines whenever it scrapes a fresh
        // value; this half-hour policy only keeps the "updated"
        // wording from going stale forever.
        let next = Calendar.current.date(byAdding: .minute,
                                         value: 30, to: Date()) ?? Date()
        completion(Timeline(entries: [entry], policy: .after(next)))
    }
}

struct QuotaWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: QuotaEntry

    private var remaining: Double? { entry.snapshot?.remainingPercent }

    private var tint: [Color] {
        switch remaining ?? 100 {
        case ..<10:
            return [Color(red: 0.99, green: 0.90, blue: 0.82),
                    Color(red: 0.98, green: 0.80, blue: 0.70)]
        case ..<50:
            return [Color(red: 0.96, green: 0.95, blue: 0.86),
                    Color(red: 0.90, green: 0.92, blue: 0.88)]
        default:
            return [Color(red: 0.90, green: 0.94, blue: 0.99),
                    Color(red: 0.93, green: 0.96, blue: 0.92)]
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(planLine)
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(1)
                Spacer()
                Circle()
                    .fill(Color.green)
                    .frame(width: 6, height: 6)
            }
            Text("本周剩余")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            if let remaining {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text("\(Int(remaining.rounded()))")
                        .font(.system(size: family == .systemSmall ? 44 : 52,
                                      weight: .medium))
                    Text("%")
                        .font(.system(size: 18, weight: .medium))
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.black.opacity(0.08))
                        Capsule()
                            .fill(remaining < 10 ? Color.orange : Color.blue)
                            .frame(width: geo.size.width
                                   * min(max(remaining, 0), 100) / 100)
                    }
                }
                .frame(height: 5)
                if let reset = entry.snapshot?.resetText, !reset.isEmpty {
                    Text(reset)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Text(updatedLine)
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            } else {
                Spacer(minLength: 0)
                Text("打开 MuseLite\n点「额度」同步")
                    .font(.system(size: 14, weight: .medium))
                    .lineSpacing(3)
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity,
               alignment: .topLeading)
        .containerBackground(for: .widget) {
            LinearGradient(colors: tint,
                           startPoint: .topLeading,
                           endPoint: .bottomTrailing)
        }
    }

    private var planLine: String {
        if let plan = entry.snapshot?.planText, !plan.isEmpty {
            return "MUSE · \(plan.uppercased())"
        }
        return "MUSE"
    }

    private var updatedLine: String {
        guard let updated = entry.snapshot?.updatedAt else { return "" }
        let f = DateFormatter()
        f.dateFormat = "M月d日 HH:mm"
        return "更新于 \(f.string(from: updated))"
    }
}

struct MuseQuotaWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "MuseQuotaWidget",
                            provider: QuotaProvider()) { entry in
            QuotaWidgetView(entry: entry)
        }
        .configurationDisplayName("Muse 额度")
        .description("显示 Muse 剩余额度，打开 MuseLite 点「额度」同步。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

@main
struct MuseQuotaWidgetBundle: WidgetBundle {
    var body: some Widget {
        MuseQuotaWidget()
    }
}
