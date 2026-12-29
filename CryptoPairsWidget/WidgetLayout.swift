import SwiftUI
import WidgetKit

struct WidgetPage {
    let count: Int
    let index: Int
    let range: Range<Int>

    init(total: Int, selection: Int, capacity: Int) {
        count = total == 0 ? 1 : 1 + (total - 1) / capacity
        index = min(max(0, selection), count - 1)
        let start = index * capacity
        range = start..<(start + min(capacity, total - start))
    }

    static func controlSize(family: WidgetFamily) -> CGFloat {
        family == .systemMedium ? 36 : 44
    }

    static func capacity(family: WidgetFamily, textSize: DynamicTypeSize) -> Int {
        if family == .systemMedium {
            if textSize.isAccessibilitySize { return 1 }
            if textSize >= .xxLarge { return 2 }
            return textSize >= .xLarge ? 3 : 4
        }
        if textSize.isAccessibilitySize { return 2 }
        return textSize >= .xxLarge ? 4 : 6
    }

    // One timeline may be rendered at more than one Dynamic Type size.
    static func indices(total: Int, selection: Int, family: WidgetFamily) -> Set<Int> {
        let capacities = Set(DynamicTypeSize.allCases.map { capacity(family: family, textSize: $0) })
        var indices: Set<Int> = []
        for capacity in capacities {
            indices.formUnion(WidgetPage(total: total, selection: selection, capacity: capacity).range)
        }
        return indices
    }
}

struct WidgetTimelineSchedule {
    let dates: [Date]
    let policy: TimelineReloadPolicy

    init(now: Date, timestamps: [Date], refreshAvailableAt: Date?, retryStorage: Bool,
         historyDates: [Date] = [], busyUntil: Date? = nil,
         calendar: Calendar = .current) {
        var entries: Set<Date> = [now]
        if let availableAt = refreshAvailableAt, availableAt > now {
            entries.insert(availableAt)
        }
        entries.formUnion(historyDates.filter { $0 > now })
        // Change time-only labels to dates at local midnight, also on 23- and 25-hour days.
        if let day = calendar.dateInterval(of: .day, for: now),
           timestamps.contains(where: { calendar.isDate($0, inSameDayAs: now) }) {
            entries.insert(day.end)
        }
        if let busyUntil, busyUntil > now {
            entries.insert(busyUntil)
            dates = entries.sorted()
            policy = .after(min(busyUntil, now.addingTimeInterval(15)))
            return
        }
        dates = entries.sorted()
        // Protected files may become readable after the first unlock, without an app launch.
        policy = retryStorage ? .after(now.addingTimeInterval(1800)) : .never
    }
}
