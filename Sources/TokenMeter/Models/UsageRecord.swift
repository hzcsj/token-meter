import Foundation

struct UsageRecord: Codable, Equatable {
    let messageId: String
    let timestamp: Date
    let model: String
    let tokens: TokenUsage
    let costCNY: Double
    let source: Source
    var unpriced: Bool? = nil

    enum Source: String, Codable {
        case claude
        case codex
        case opencode
        case antigravity
        case qoder
    }

    struct TokenUsage: Codable, Equatable {
        let input: Int
        let output: Int
        let cacheWrite5m: Int
        let cacheWrite1h: Int
        let cacheRead: Int

        var total: Int {
            input + output + cacheWrite5m + cacheWrite1h + cacheRead
        }
    }
}

struct DailyUsage: Codable, Equatable {
    let date: String  // "YYYY-MM-DD"
    let tokens: Int
    let costCNY: Double
    let messageCount: Int
    var unpriced: Bool? = nil

    var displayCost: String {
        if unpriced == true && costCNY == 0 { return "待定价" }
        if costCNY == 0 && tokens > 0 { return "Free" }
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.minimumFractionDigits = 2
        f.maximumFractionDigits = 2
        return (unpriced == true ? "≥¥" : "¥") + (f.string(from: NSNumber(value: costCNY)) ?? String(costCNY))
    }

    var label: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: date) else { return date }

        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let target = calendar.startOfDay(for: date)
        let days = calendar.dateComponents([.day], from: target, to: today).day ?? 0

        let weekdays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let weekdayIndex = calendar.component(.weekday, from: date) - 1
        let weekday = weekdays[weekdayIndex]

        formatter.dateFormat = "MM-dd"
        let dateStr = formatter.string(from: date)

        switch days {
        case 0: return "今日 (\(weekday))"
        case 1: return "昨日 (\(weekday))"
        default: return "\(dateStr) (\(weekday))"
        }
    }
}

struct UsageSummary: Codable, Equatable {
    let byDay: [DailyUsage]
    let weekTotal: DailyUsage
    let monthTotal: DailyUsage
    let allTimeTotal: DailyUsage
    // Older snapshots can display their totals immediately, before the first regrouping.
    var familyDays: [String: [DailyUsage]]? = nil

    var today: DailyUsage? {
        byDay.first
    }
}

extension UsageSummary {
    static func aggregate(_ records: [UsageRecord], now: Date) -> UsageSummary? {
        guard !records.isEmpty else { return nil }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")

        var byDate: [String: DailyUsage] = [:]
        var families = UsageFamilyRollup()
        for record in records {
            let date = formatter.string(from: record.timestamp)
            families.add(record, day: date)
            let existing = byDate[date]
            byDate[date] = DailyUsage(
                date: date,
                tokens: (existing?.tokens ?? 0) + record.tokens.total,
                costCNY: (existing?.costCNY ?? 0) + record.costCNY,
                messageCount: (existing?.messageCount ?? 0) + 1,
                unpriced: (existing?.unpriced == true || record.unpriced == true) ? true : nil
            )
        }

        return fromDays(byDate.values.sorted { $0.date > $1.date }, familyDays: families.days, now: now)
    }

    static func mergeDays(_ rows: [DailyUsage], now: Date) -> UsageSummary {
        let days = Dictionary(grouping: rows, by: \.date).map { date, rows in
            total(rows, date: date)
        }.sorted { $0.date > $1.date }
        return fromDays(days, now: now)
    }

    // Recompute rolling periods even for frozen, previously priced history.
    static func fromDays(_ days: [DailyUsage], familyDays: [String: [DailyUsage]]? = nil, now: Date) -> UsageSummary {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let today = DateFormatter.yyyyMMdd.string(from: now)
        let start = DateFormatter.yyyyMMdd.string(from: calendar.date(byAdding: .day, value: -6, to: now)!)
        return UsageSummary(
            byDay: days,
            weekTotal: total(days.filter { $0.date >= start && $0.date <= today }, date: "week"),
            monthTotal: total(days.filter { $0.date.hasPrefix(today.prefix(7)) }, date: "month"),
            allTimeTotal: total(days, date: "all"),
            familyDays: familyDays
        )
    }

    private static func total(_ days: [DailyUsage], date: String) -> DailyUsage {
        DailyUsage(
            date: date,
            tokens: days.reduce(0) { $0 + $1.tokens },
            costCNY: days.reduce(0.0) { $0 + $1.costCNY },
            messageCount: days.reduce(0) { $0 + $1.messageCount },
            unpriced: days.contains { $0.unpriced == true } ? true : nil
        )
    }
}

struct CodexQuota: Codable, Equatable {
    let planType: String
    let model: String
    let windows: [Window]
    var observedAt: Date? = nil
    var limitId: String? = nil

    struct Window: Codable, Equatable {
        let sourceSlot: String
        let usedPercent: Double
        let windowMinutes: Int
        let resetsAt: Date

        var displayLabel: String {
            switch windowMinutes {
            case 300: return "5H"
            case 10080: return "7D"
            default:
                if windowMinutes % 1440 == 0 { return "\(windowMinutes / 1440)D" }
                if windowMinutes % 60 == 0 { return "\(windowMinutes / 60)H" }
                return "\(windowMinutes)M"
            }
        }

        var remainingPercent: Double {
            100.0 - usedPercent
        }

        var resetCountdown: String {
            let now = Date()
            let interval = resetsAt.timeIntervalSince(now)

            guard interval > 0 else { return "已重置" }

            let hours = Int(interval) / 3600
            let minutes = (Int(interval) % 3600) / 60

            if hours >= 24 {
                let days = hours / 24
                let remainingHours = hours % 24
                return "\(days)天\(remainingHours)小时后重置"
            } else if hours > 0 {
                return "\(hours)小时\(minutes)分钟后重置"
            } else {
                return "约\(minutes)分钟后重置"
            }
        }

        var timePercent: Double {
            let totalSeconds = Double(windowMinutes * 60)
            let remainingSeconds = resetsAt.timeIntervalSinceNow
            guard totalSeconds > 0 else { return 0 }
            return max(0, min(100, remainingSeconds / totalSeconds * 100))
        }

        var displayData: (remainingPercent: Double, countdown: String, timePercent: Double) {
            displayData(at: Date())
        }

        func displayData(at now: Date) -> (remainingPercent: Double, countdown: String, timePercent: Double) {
            // A passed reset time is not evidence of a new 100% allowance.
            guard resetsAt > now else { return (remainingPercent, "已重置", 0) }
            let currentResetsAt = resetsAt
            let currentRemainingPercent = remainingPercent

            let interval = currentResetsAt.timeIntervalSince(now)
            let hours = Int(interval) / 3600
            let minutes = (Int(interval) % 3600) / 60

            let countdown: String
            if hours >= 24 {
                let days = hours / 24
                let remainingHours = hours % 24
                countdown = "\(days)天\(remainingHours)小时后重置"
            } else if hours > 0 {
                countdown = String(format: "%d小时%02d分后重置", hours, minutes)
            } else {
                countdown = "约\(max(1, minutes))分钟后重置"
            }

            let currentTotalSeconds = Double(windowMinutes * 60)
            let currentRemainingSeconds = currentResetsAt.timeIntervalSince(now)
            let currentTimePercent = max(0, min(100, currentRemainingSeconds / currentTotalSeconds * 100))

            return (currentRemainingPercent, countdown, currentTimePercent)
        }
    }
}

extension DateFormatter {
    static let yyyyMMdd: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")
        return formatter
    }()
}
