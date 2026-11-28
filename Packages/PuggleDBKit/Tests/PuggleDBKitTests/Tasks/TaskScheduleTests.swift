import Foundation
import Testing
@testable import PuggleDBKit

/// When schedules run, in fixed calendars and time zones: each recurrence, clock changes both ways in both hemispheres
/// and at midnight, month ends and leap years, start and end, and turning a schedule off.
@Suite("Task schedules")
struct TaskScheduleTests {
    private let longAgo = TaskTest.utc("2020-01-01T00:00:00Z")

    private func next(_ recurrence: TaskSchedule.Recurrence, after date: String, start: String = "2020-01-01T00:00:00Z", end: String? = nil,
                      zone: String = "America/New_York") -> String? {
        let schedule = TaskSchedule(recurrence: recurrence, start: TaskTest.utc(start), end: end.map(TaskTest.utc))
        return TaskTest.text(schedule.nextRun(after: TaskTest.utc(date), calendar: TaskTest.calendar(zone)))
    }

    /// The first `count` runs after `date`, each found from the one before.
    private func runs(_ recurrence: TaskSchedule.Recurrence, after date: String, count: Int, zone: String = "America/New_York") -> [String] {
        let schedule = TaskSchedule(recurrence: recurrence, start: longAgo)
        var found: [String] = []
        var last = TaskTest.utc(date)
        while found.count < count, let run = schedule.nextRun(after: last, calendar: TaskTest.calendar(zone)) {
            found.append(TaskTest.text(run) ?? "")
            last = run
        }
        return found
    }

    // MARK: Once

    @Test("Once runs at its date when that's still to come, and never again: catches a past once running every time the app opens")
    func once() {
        let date = TaskTest.utc("2026-11-28T08:00:00Z")
        #expect(next(.once(date), after: "2026-11-27T20:00:00Z") == "2026-11-28T08:00:00Z")
        #expect(next(.once(date), after: "2026-11-28T08:00:00Z") == nil)
        #expect(next(.once(date), after: "2026-11-29T00:00:00Z") == nil)
        // Never before its start.
        #expect(next(.once(date), after: "2026-11-27T20:00:00Z", start: "2026-11-28T09:00:00Z") == nil)
    }

    // MARK: Every

    @Test("Every N minutes counts from its start, whatever the time asked from: catches runs drifting to the time of the last run")
    func everyIsAnchored() {
        let every15 = TaskSchedule.Recurrence.every(minutes: 15)
        #expect(next(every15, after: "2026-11-27T15:30:00Z", start: "2026-11-27T15:07:00Z") == "2026-11-27T15:37:00Z")
        #expect(next(every15, after: "2026-11-27T15:36:59Z", start: "2026-11-27T15:07:00Z") == "2026-11-27T15:37:00Z")
        // Strictly after: a run at an occurrence finds the next one.
        #expect(next(every15, after: "2026-11-27T15:37:00Z", start: "2026-11-27T15:07:00Z") == "2026-11-27T15:52:00Z")
        // Before its start, the start itself.
        #expect(next(every15, after: "2026-11-27T10:00:00Z", start: "2026-11-27T15:07:00Z") == "2026-11-27T15:07:00Z")
        // Days later, still on the start's minutes.
        #expect(next(.every(minutes: 60), after: "2026-12-03T09:00:00Z", start: "2026-11-27T15:07:00Z") == "2026-12-03T09:07:00Z")
        #expect(next(.every(minutes: 0), after: "2026-11-27T15:30:00Z") == nil)
        #expect(next(.every(minutes: -5), after: "2026-11-27T15:30:00Z") == nil)
    }

    @Test("A start with a fraction of a second counts to the second, as the file keeps it: catches a run due again after the library is read back")
    func startToTheSecond() {
        let schedule = TaskSchedule(recurrence: .every(minutes: 10), start: TaskTest.utc("2026-11-27T15:00:00.600Z"))
        let calendar = TaskTest.newYork
        #expect(TaskTest.text(schedule.nextRun(after: TaskTest.utc("2026-11-27T14:59:59Z"), calendar: calendar)) == "2026-11-27T15:00:00Z")
        // A run that started at the occurrence and was saved to the second doesn't find it again.
        #expect(TaskTest.text(schedule.nextRun(after: TaskTest.utc("2026-11-27T15:00:00Z"), calendar: calendar)) == "2026-11-27T15:10:00Z")
    }

    @Test("Every hour is every real hour across a change of the clocks: catches an hourly task skipping or doubling at the change")
    func everyAcrossClockChanges() {
        let start = "2026-03-08T05:00:00Z"
        #expect(next(.every(minutes: 60), after: "2026-03-08T06:30:00Z", start: start) == "2026-03-08T07:00:00Z")
        #expect(next(.every(minutes: 60), after: "2026-11-01T05:30:00Z", start: start) == "2026-11-01T06:00:00Z")
    }

    // MARK: Daily

    @Test("Daily runs at its time today when it's still to come, else tomorrow, in the calendar's time zone")
    func daily() {
        #expect(next(.daily(hour: 3, minute: 0), after: "2026-11-27T07:00:00Z") == "2026-11-27T08:00:00Z")
        #expect(next(.daily(hour: 3, minute: 0), after: "2026-11-27T08:00:00Z") == "2026-11-28T08:00:00Z")
        #expect(next(.daily(hour: 3, minute: 0), after: "2026-11-27T07:00:00Z", zone: "Asia/Kolkata") == "2026-11-27T21:30:00Z")
        #expect(next(.daily(hour: 24, minute: 0), after: "2026-11-27T07:00:00Z") == nil)
        #expect(next(.daily(hour: 3, minute: 60), after: "2026-11-27T07:00:00Z") == nil)
        // Across the end of a month and of a year.
        #expect(runs(.daily(hour: 23, minute: 30), after: "2026-12-30T12:00:00Z", count: 3) == [
            "2026-12-31T04:30:00Z", "2027-01-01T04:30:00Z", "2027-01-02T04:30:00Z",
        ])
    }

    @Test("A daily time the clocks skip runs as much later as they went forward, once: catches a task that never runs on the change's day")
    func dailyWhenClocksGoForward() {
        // New York, Mar 8, 2026: 2:00 AM becomes 3:00 AM, so 2:30 AM is 3:30 AM.
        #expect(runs(.daily(hour: 2, minute: 30), after: "2026-03-06T12:00:00Z", count: 3) == [
            "2026-03-07T07:30:00Z", "2026-03-08T07:30:00Z", "2026-03-09T06:30:00Z",
        ])
        // Sydney, Oct 4, 2026: the southern spring.
        #expect(runs(.daily(hour: 2, minute: 15), after: "2026-10-02T00:00:00Z", count: 3, zone: "Australia/Sydney") == [
            "2026-10-02T16:15:00Z", "2026-10-03T16:15:00Z", "2026-10-04T15:15:00Z",
        ])
        // Havana, Mar 8, 2026: midnight becomes 1:00 AM, so the day itself starts late.
        #expect(runs(.daily(hour: 0, minute: 30), after: "2026-03-07T00:00:00Z", count: 3, zone: "America/Havana") == [
            "2026-03-07T05:30:00Z", "2026-03-08T05:30:00Z", "2026-03-09T04:30:00Z",
        ])
    }

    @Test("A daily time the clocks repeat runs the first time only: catches a task running twice the night they go back")
    func dailyWhenClocksGoBack() {
        // New York, Nov 1, 2026: 1:30 AM happens at 5:30 and 6:30 UTC.
        #expect(runs(.daily(hour: 1, minute: 30), after: "2026-10-31T12:00:00Z", count: 2) == ["2026-11-01T05:30:00Z", "2026-11-02T06:30:00Z"])
        // Asked from between the two, the next day's.
        #expect(next(.daily(hour: 1, minute: 30), after: "2026-11-01T06:00:00Z") == "2026-11-02T06:30:00Z")
        // Sydney, Apr 5, 2026: 2:30 AM happens at 15:30 and 16:30 UTC the day before.
        #expect(runs(.daily(hour: 2, minute: 30), after: "2026-04-04T00:00:00Z", count: 2, zone: "Australia/Sydney") == [
            "2026-04-04T15:30:00Z", "2026-04-05T16:30:00Z",
        ])
    }

    // MARK: Weekly

    @Test("Weekly runs on its weekdays, numbered from Sunday, and finds the next week: catches weekdays counted from Monday")
    func weekly() {
        // Mondays and Thursdays at 9:30 PM, asked on Tuesday, Nov 24, 2026.
        let mondaysAndThursdays = TaskSchedule.Recurrence.weekly(weekdays: [2, 5], hour: 21, minute: 30)
        #expect(runs(mondaysAndThursdays, after: "2026-11-24T12:00:00Z", count: 3) == [
            "2026-11-27T02:30:00Z", "2026-12-01T02:30:00Z", "2026-12-04T02:30:00Z",
        ])
        #expect(runs(.weekly(weekdays: [1], hour: 9, minute: 0), after: "2026-11-24T12:00:00Z", count: 2) == ["2026-11-29T14:00:00Z", "2026-12-06T14:00:00Z"])
        #expect(runs(.weekly(weekdays: [7], hour: 9, minute: 0), after: "2026-11-24T12:00:00Z", count: 1) == ["2026-11-28T14:00:00Z"])
        #expect(next(.weekly(weekdays: [], hour: 9, minute: 0), after: "2026-11-24T12:00:00Z") == nil)
        #expect(next(.weekly(weekdays: [0, 8], hour: 9, minute: 0), after: "2026-11-24T12:00:00Z") == nil)
        // Across the clocks going forward: still 9:30 PM local.
        #expect(runs(.weekly(weekdays: [1], hour: 21, minute: 30), after: "2026-03-01T12:00:00Z", count: 2) == ["2026-03-02T02:30:00Z", "2026-03-09T01:30:00Z"])
    }

    // MARK: Monthly

    @Test("A month without the chosen day runs on its last day, once, in leap years too: catches February skipped or run twice")
    func monthEnds() {
        let lastDay = TaskSchedule.Recurrence.monthly(days: [31], hour: 6, minute: 0)
        #expect(runs(lastDay, after: "2027-01-01T12:00:00Z", count: 4) == [
            "2027-01-31T11:00:00Z", "2027-02-28T11:00:00Z", "2027-03-31T10:00:00Z", "2027-04-30T10:00:00Z",
        ])
        #expect(runs(lastDay, after: "2028-02-01T12:00:00Z", count: 1) == ["2028-02-29T11:00:00Z"])
        // The 30th and 31st are both February's last day: one run.
        #expect(runs(.monthly(days: [30, 31], hour: 6, minute: 0), after: "2027-02-01T12:00:00Z", count: 3) == [
            "2027-02-28T11:00:00Z", "2027-03-30T10:00:00Z", "2027-03-31T10:00:00Z",
        ])
        // The 29th is February's own in a leap year, its last day otherwise.
        #expect(runs(.monthly(days: [29], hour: 6, minute: 0), after: "2027-02-01T12:00:00Z", count: 1) == ["2027-02-28T11:00:00Z"])
        #expect(runs(.monthly(days: [29], hour: 6, minute: 0), after: "2028-02-01T12:00:00Z", count: 2) == ["2028-02-29T11:00:00Z", "2028-03-29T10:00:00Z"])
    }

    @Test("Monthly runs on each chosen day in order, and leaves out days that can't be")
    func monthly() {
        #expect(runs(.monthly(days: [15, 1], hour: 6, minute: 0), after: "2026-11-15T12:00:00Z", count: 3) == [
            "2026-12-01T11:00:00Z", "2026-12-15T11:00:00Z", "2027-01-01T11:00:00Z",
        ])
        #expect(runs(.monthly(days: [0, 32, 10], hour: 6, minute: 0), after: "2026-11-15T12:00:00Z", count: 1) == ["2026-12-10T11:00:00Z"])
        #expect(next(.monthly(days: [], hour: 6, minute: 0), after: "2026-11-15T12:00:00Z") == nil)
        #expect(next(.monthly(days: [0, 40], hour: 6, minute: 0), after: "2026-11-15T12:00:00Z") == nil)
    }

    // MARK: Start, end and off

    @Test("Runs are never before the start, and an occurrence at the start counts: catches a schedule starting a day late")
    func start() {
        #expect(next(.daily(hour: 3, minute: 0), after: "2026-11-27T00:00:00Z", start: "2026-11-28T10:00:00Z") == "2026-11-29T08:00:00Z")
        #expect(next(.daily(hour: 3, minute: 0), after: "2026-11-27T00:00:00Z", start: "2026-11-28T08:00:00Z") == "2026-11-28T08:00:00Z")
        #expect(next(.weekly(weekdays: [2, 5], hour: 21, minute: 30), after: "2026-11-24T12:00:00Z", start: "2026-11-28T00:00:00Z") == "2026-12-01T02:30:00Z")
    }

    @Test("Nothing runs after the end, and a run at the end itself does: catches a schedule that never stops")
    func end() {
        let daily = TaskSchedule.Recurrence.daily(hour: 3, minute: 0)
        #expect(next(daily, after: "2026-11-28T08:00:00Z", end: "2026-11-29T12:00:00Z") == "2026-11-29T08:00:00Z")
        #expect(next(daily, after: "2026-11-29T08:00:00Z", end: "2026-11-29T12:00:00Z") == nil)
        #expect(next(daily, after: "2026-11-28T08:00:00Z", end: "2026-11-29T08:00:00Z") == "2026-11-29T08:00:00Z")
        #expect(next(.every(minutes: 30), after: "2026-11-28T08:00:00Z", start: "2026-11-28T07:00:00Z", end: "2026-11-28T08:15:00Z") == nil)
    }

    @Test("A schedule that's off never runs")
    func disabled() {
        for recurrence in [TaskSchedule.Recurrence.once(TaskTest.utc("2030-01-01T00:00:00Z")), .every(minutes: 5), .daily(hour: 3, minute: 0),
                           .weekly(weekdays: [2], hour: 3, minute: 0), .monthly(days: [1], hour: 3, minute: 0)] {
            let schedule = TaskSchedule(recurrence: recurrence, start: longAgo, isEnabled: false)
            #expect(schedule.nextRun(after: TaskTest.utc("2026-11-27T00:00:00Z"), calendar: TaskTest.newYork) == nil)
        }
    }

    // MARK: Summaries

    private func summary(_ recurrence: TaskSchedule.Recurrence, start: String = "2026-01-01T05:00:00Z", end: String? = nil, locale: String = "en_US",
                         now: String = "2026-11-27T12:00:00Z") -> String {
        let schedule = TaskSchedule(recurrence: recurrence, start: TaskTest.utc(start), end: end.map(TaskTest.utc))
        return TaskTest.plain(schedule.summary(calendar: TaskTest.newYork, locale: Locale(identifier: locale), now: TaskTest.utc(now)))
    }

    @Test("Summaries say each kind of schedule in a few words, in the calendar's time zone")
    func summaries() {
        #expect(summary(.once(TaskTest.utc("2026-11-28T08:00:00Z"))) == "Once on Nov 28, 2026 at 3:00 AM")
        #expect(summary(.every(minutes: 15)) == "Every 15 minutes")
        #expect(summary(.every(minutes: 1)) == "Every minute")
        #expect(summary(.every(minutes: 60)) == "Every hour")
        #expect(summary(.every(minutes: 120)) == "Every 2 hours")
        #expect(summary(.every(minutes: 90)) == "Every 90 minutes")
        #expect(summary(.every(minutes: 1_450)) == "Every 1,450 minutes")
        #expect(summary(.every(minutes: 1_500)) == "Every 25 hours")
        #expect(summary(.daily(hour: 3, minute: 0)) == "Every day at 3:00 AM")
        #expect(summary(.weekly(weekdays: [5, 2], hour: 21, minute: 30)) == "Mondays and Thursdays at 9:30 PM")
        #expect(summary(.weekly(weekdays: [1, 4, 7], hour: 12, minute: 0)) == "Sundays, Wednesdays and Saturdays at 12:00 PM")
        #expect(summary(.weekly(weekdays: Set(1...7), hour: 8, minute: 15)) == "Every day at 8:15 AM")
        #expect(summary(.weekly(weekdays: Set(2...6), hour: 8, minute: 15)) == "Weekdays at 8:15 AM")
        #expect(summary(.weekly(weekdays: [1, 7], hour: 8, minute: 15)) == "Weekends at 8:15 AM")
        #expect(summary(.weekly(weekdays: [], hour: 8, minute: 15)) == "Never")
        #expect(summary(.monthly(days: [0, 40], hour: 8, minute: 15)) == "Never")
        #expect(summary(.daily(hour: 24, minute: 0)) == "Never")
        #expect(summary(.every(minutes: 0), end: "2027-01-01T04:59:00Z") == "Never")
        #expect(summary(.monthly(days: [15, 1], hour: 6, minute: 0)) == "On the 1st and 15th of each month at 6:00 AM")
        #expect(summary(.monthly(days: [2, 3, 11, 22, 23], hour: 6, minute: 0)) == "On the 2nd, 3rd, 11th, 22nd and 23rd of each month at 6:00 AM")
        #expect(summary(.monthly(days: [31], hour: 6, minute: 0)) == "On the last day of each month at 6:00 AM")
        #expect(summary(.monthly(days: [1, 31], hour: 6, minute: 0)) == "On the 1st and last day of each month at 6:00 AM")
    }

    @Test("A summary adds the end, and the start while it's to come, with a time only when it isn't a whole day's")
    func summaryLimits() {
        let daily = TaskSchedule.Recurrence.daily(hour: 3, minute: 0)
        #expect(summary(daily, end: "2027-01-01T04:59:00Z") == "Every day at 3:00 AM, until Dec 31, 2026")
        #expect(summary(daily, end: "2026-12-31T23:00:00Z") == "Every day at 3:00 AM, until Dec 31, 2026 at 6:00 PM")
        #expect(summary(daily, start: "2026-12-01T05:00:00Z") == "Every day at 3:00 AM, from Dec 1, 2026")
        #expect(summary(.every(minutes: 30), start: "2026-12-01T14:15:00Z", end: "2026-12-02T05:00:00Z") == "Every 30 minutes, from Dec 1, 2026 at 9:15 AM, until Dec 2, 2026")
        // A start that's past says nothing.
        #expect(summary(daily, start: "2026-11-01T05:00:00Z") == "Every day at 3:00 AM")
        #expect(summary(.once(TaskTest.utc("2026-12-24T23:00:00Z")), start: "2026-12-01T05:00:00Z") == "Once on Dec 24, 2026 at 6:00 PM")
    }

    @Test("Dates and times follow the locale: catches 12-hour times forced on a 24-hour region")
    func summaryLocales() {
        #expect(summary(.weekly(weekdays: [2, 5], hour: 21, minute: 30), locale: "en_GB") == "Mondays and Thursdays at 21:30")
        #expect(summary(.once(TaskTest.utc("2026-11-28T08:00:00Z")), locale: "en_GB").hasPrefix("Once on 28 Nov 2026 at "))
    }
}
