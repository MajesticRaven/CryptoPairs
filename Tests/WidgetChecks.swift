import SwiftUI
import WidgetKit

@main
struct WidgetChecks {
    static func main() {
        for family: WidgetFamily in [.systemMedium, .systemLarge] {
            let control = WidgetPage.controlSize(family: family)
            precondition(control == (family == .systemMedium ? 36 : 44))
            let rows = WidgetPage.capacity(family: family, textSize: .large)
            let accessible = WidgetPage.capacity(family: family, textSize: .accessibility5)
            precondition(rows == (family == .systemMedium ? 4 : 6))
            precondition(accessible == (family == .systemMedium ? 1 : 2))
            for count in [0, 1, 5, 7, 200] {
                for selection in [Int.min, 0, 1, 5, Int.max] {
                    let prepared = WidgetPage.indices(total: count, selection: selection, family: family)
                    precondition(prepared.count <= (family == .systemMedium ? 10 : 12))
                    for size in DynamicTypeSize.allCases {
                        let capacity = WidgetPage.capacity(family: family, textSize: size)
                        let page = WidgetPage(total: count, selection: selection, capacity: capacity)
                        precondition(prepared.isSuperset(of: page.range))
                        precondition(page.index >= 0 && page.index < page.count)
                        precondition(page.range.allSatisfy((0..<count).contains))
                    }
                }
            }
        }
        precondition(WidgetPage(total: 5, selection: 1, capacity: 4).range == 4..<5)
        precondition(WidgetPage(total: 5, selection: 1, capacity: 6).range == 0..<5)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Warsaw")!
        for (start, end) in [("2026-03-29T00:15:00Z", "2026-03-29T22:00:00Z"),
                             ("2026-10-25T00:15:00Z", "2026-10-25T23:00:00Z")] {
            let now = ISO8601DateFormatter().date(from: start)!
            let midnight = ISO8601DateFormatter().date(from: end)!
            let available = now.addingTimeInterval(1500)
            let schedule = WidgetTimelineSchedule(now: now, timestamps: [now], refreshAvailableAt: available,
                                                  retryStorage: false, calendar: calendar)
            precondition(schedule.dates == [now, available, midnight] && schedule.policy == .never)
            let coincident = WidgetTimelineSchedule(now: now, timestamps: [now], refreshAvailableAt: midnight,
                                                    retryStorage: false, calendar: calendar)
            precondition(coincident.dates == [now, midnight])
            let old = WidgetTimelineSchedule(now: now, timestamps: [now.addingTimeInterval(-86_400)],
                                             refreshAvailableAt: .distantPast, retryStorage: false, calendar: calendar)
            precondition(old.dates == [now])
            let staleChartAt = now.addingTimeInterval(601)
            let chartExpiresAt = now.addingTimeInterval(86_401)
            let chart = WidgetTimelineSchedule(now: now, timestamps: [now], refreshAvailableAt: nil,
                                               retryStorage: false, historyDates: [staleChartAt, chartExpiresAt, .distantPast],
                                               calendar: calendar)
            precondition(chart.dates == [now, staleChartAt, midnight, chartExpiresAt] && chart.policy == .never)
            let busy = WidgetTimelineSchedule(now: now, timestamps: [], refreshAvailableAt: nil,
                                              retryStorage: false, busyUntil: now + 60)
            precondition(busy.dates == [now, now + 60] && busy.policy == .after(now + 15))
            let expiring = WidgetTimelineSchedule(now: now, timestamps: [], refreshAvailableAt: nil,
                                                  retryStorage: false, busyUntil: now + 5)
            precondition(expiring.policy == .after(now + 5))
            let expired = WidgetTimelineSchedule(now: now, timestamps: [], refreshAvailableAt: nil,
                                                 retryStorage: false, busyUntil: now)
            precondition(expired.dates == [now] && expired.policy == .never)
            let failure = WidgetTimelineSchedule(now: now, timestamps: [], refreshAvailableAt: nil, retryStorage: true)
            precondition(failure.dates == [now] && failure.policy == .after(now.addingTimeInterval(1800)))
        }
        print("Passed 19 21 31 widget busy reload, adaptive capacities and control sizes.")
        print("Passed widget page bounds, Dynamic Type variants, cooldown, midnight and storage retry checks.")
    }
}
