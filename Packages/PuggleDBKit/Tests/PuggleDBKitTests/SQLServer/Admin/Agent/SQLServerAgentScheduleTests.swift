import Foundation
import Testing
@testable import PuggleDBKit

/// SQL Server Agent schedules: msdb’s numbers both ways, the schedule in words, what Agent wouldn’t take, and PuggleDB’s
/// task schedules made into Agent schedules.
@Suite("SQL Server Agent schedules", .timeLimit(.minutes(1)))
struct SQLServerAgentScheduleTests {
    private static let start = SQLServerAgentDay(year: 2026, month: 11, day: 29)

    private static func roundTrip(_ schedule: SQLServerAgentSchedule) -> SQLServerAgentSchedule {
        let values = Dictionary(uniqueKeysWithValues: schedule.parameters.map { ($0.name, $0.value) })
        return SQLServerAgentSchedule(id: schedule.id, name: schedule.name, isEnabled: schedule.isEnabled, freqType: values["freq_type"]!,
                                      freqInterval: values["freq_interval"]!, freqSubdayType: values["freq_subday_type"]!,
                                      freqSubdayInterval: values["freq_subday_interval"]!, freqRelativeInterval: values["freq_relative_interval"]!,
                                      freqRecurrenceFactor: values["freq_recurrence_factor"]!, activeStartDate: values["active_start_date"]!,
                                      activeEndDate: values["active_end_date"]!, activeStartTime: values["active_start_time"]!,
                                      activeEndTime: values["active_end_time"]!)
    }

    @Test("Every kind of schedule goes to msdb’s numbers and back unchanged: catches a weekly schedule read back on the wrong days",
          arguments: [
            SQLServerAgentSchedule(name: "Once", frequency: .once(at: SQLServerAgentTime(hour: 3)), startDate: start),
            SQLServerAgentSchedule(name: "Daily", frequency: .daily(every: 2), dailyFrequency: .once(at: SQLServerAgentTime(hour: 2, minute: 30)), startDate: start),
            SQLServerAgentSchedule(name: "Weekly", frequency: .weekly(every: 2, on: [.monday, .thursday]), dailyFrequency: .once(at: SQLServerAgentTime(hour: 21, minute: 30)),
                                   startDate: start, endDate: SQLServerAgentDay(year: 2026, month: 12, day: 31)),
            SQLServerAgentSchedule(name: "Monthly", frequency: .monthly(every: 3, day: 15), dailyFrequency: .once(at: .midnight), startDate: start),
            SQLServerAgentSchedule(name: "Relative", frequency: .monthlyRelative(every: 1, week: .last, day: .weekday),
                                   dailyFrequency: .every(15, .minutes, from: SQLServerAgentTime(hour: 9), to: SQLServerAgentTime(hour: 17)), startDate: start),
            SQLServerAgentSchedule(name: "Agent", isEnabled: false, frequency: .whenAgentStarts, startDate: start),
            SQLServerAgentSchedule(name: "Idle", frequency: .whenIdle, startDate: start),
          ])
    func roundTrip(_ schedule: SQLServerAgentSchedule) {
        var expected = schedule
        if case .once = schedule.frequency { expected.dailyFrequency = .once(at: SQLServerAgentTime(hour: 3)) }
        if case .whenAgentStarts = schedule.frequency { expected.dailyFrequency = .once(at: .midnight) }
        #expect(Self.roundTrip(schedule) == expected)
    }

    @Test("A schedule’s numbers are the ones sp_add_schedule documents: catches a weekday bitmask or HHmmss time written wrong")
    func parameters() {
        let weekly = SQLServerAgentSchedule(name: "W", frequency: .weekly(every: 1, on: [.sunday, .saturday]),
                                            dailyFrequency: .every(2, .hours, from: SQLServerAgentTime(hour: 0, minute: 15), to: .endOfDay), startDate: Self.start)
        let values = Dictionary(uniqueKeysWithValues: weekly.parameters.map { ($0.name, $0.value) })
        #expect(values == ["freq_type": 8, "freq_interval": 65, "freq_subday_type": 8, "freq_subday_interval": 2, "freq_relative_interval": 0,
                           "freq_recurrence_factor": 1, "active_start_date": 20_261_129, "active_end_date": 99_991_231, "active_start_time": 1500,
                           "active_end_time": 235_959])
        let relative = SQLServerAgentSchedule(name: "R", frequency: .monthlyRelative(every: 2, week: .third, day: .friday), startDate: Self.start)
        let relativeValues = Dictionary(uniqueKeysWithValues: relative.parameters.map { ($0.name, $0.value) })
        #expect(relativeValues["freq_type"] == 32 && relativeValues["freq_interval"] == 6 && relativeValues["freq_relative_interval"] == 4
                && relativeValues["freq_recurrence_factor"] == 2)
        #expect(SQLServerAgentTime(encoded: 20_000) == SQLServerAgentTime(hour: 2) && SQLServerAgentDay(encoded: 0) == nil)
    }

    @Test("Schedules read in plain words, with their start and end: catches a schedule list of numbers")
    func summaries() {
        let posix = AdminDataTest.posix
        func words(_ frequency: SQLServerAgentSchedule.Frequency, _ daily: SQLServerAgentSchedule.DailyFrequency = .once(at: SQLServerAgentTime(hour: 2)),
                   end: SQLServerAgentDay? = nil) -> String {
            AdminDataTest.plain(SQLServerAgentSchedule(name: "S", frequency: frequency, dailyFrequency: daily, startDate: Self.start, endDate: end).summary(locale: posix))
        }
        #expect(words(.daily(every: 1)) == "Every day at 2:00 AM, from Nov 29, 2026")
        #expect(words(.daily(every: 3), .every(15, .minutes, from: .midnight, to: .endOfDay)) == "Every 3 days, every 15 minutes between 12:00 AM and 11:59:59 PM, from Nov 29, 2026")
        #expect(words(.weekly(every: 2, on: [.thursday, .monday]), end: SQLServerAgentDay(year: 2026, month: 12, day: 31))
            == "Every 2 weeks on Monday and Thursday at 2:00 AM, from Nov 29, 2026, until Dec 31, 2026")
        #expect(words(.monthly(every: 1, day: 1)) == "Day 1 of every month at 2:00 AM, from Nov 29, 2026")
        #expect(words(.monthlyRelative(every: 3, week: .last, day: .weekendDay), .every(1, .hours, from: .midnight, to: .endOfDay))
            == "The last weekend day of every 3 months, every hour between 12:00 AM and 11:59:59 PM, from Nov 29, 2026")
        #expect(words(.once(at: SQLServerAgentTime(hour: 15, minute: 5))) == "Once on Nov 29, 2026 at 3:05 PM")
        #expect(words(.whenAgentStarts) == "When SQL Server Agent starts" && words(.whenIdle) == "Whenever the CPUs become idle")
    }

    @Test("What SQL Server Agent wouldn’t take is said before saving: catches a weekly schedule without days and a 5-second repeat")
    func problems() {
        func problem(_ frequency: SQLServerAgentSchedule.Frequency, _ daily: SQLServerAgentSchedule.DailyFrequency = .once(at: .midnight), name: String = "S",
                     end: SQLServerAgentDay? = nil) -> String? {
            SQLServerAgentSchedule(name: name, frequency: frequency, dailyFrequency: daily, startDate: Self.start, endDate: end).problem
        }
        #expect(problem(.daily(every: 1)) == nil)
        #expect(problem(.daily(every: 1), name: " ") == "Give the schedule a name.")
        #expect(problem(.weekly(every: 1, on: [])) == "Choose at least one day of the week.")
        #expect(problem(.daily(every: 1), .every(5, .seconds, from: .midnight, to: .endOfDay)) == "SQL Server Agent repeats a schedule every 10 seconds at most.")
        #expect(problem(.daily(every: 1), .every(24, .hours, from: .midnight, to: .endOfDay))?.contains("23 hours") == true)
        #expect(problem(.daily(every: 1), .every(1, .hours, from: SQLServerAgentTime(hour: 18), to: SQLServerAgentTime(hour: 9))) == "The daily window must end after it starts.")
        #expect(problem(.daily(every: 1), end: SQLServerAgentDay(year: 2026, month: 1, day: 1)) == "The schedule must end after it starts.")
        #expect(problem(.whenIdle, .every(5, .seconds, from: .midnight, to: .endOfDay)) == nil)
    }

    @Test("Task schedules become Agent schedules at the same wall-clock times, a monthly one on several days one schedule each: catches a task’s 3 AM run moved by the Mac’s zone")
    func fromTaskSchedules() {
        let calendar = TaskTest.newYork
        let start = AdminDataTest.utc("2026-11-29T15:10:00Z") // 10:10 AM in New York
        func convert(_ recurrence: TaskSchedule.Recurrence, end: Date? = nil, enabled: Bool = true) -> [SQLServerAgentSchedule] {
            SQLServerAgentTaskJobs.schedules(for: TaskSchedule(recurrence: recurrence, start: start, end: end, isEnabled: enabled), name: "Nightly", calendar: calendar)
        }
        let daily = convert(.daily(hour: 3, minute: 0), end: AdminDataTest.utc("2027-01-01T04:59:00Z"))
        #expect(daily == [SQLServerAgentSchedule(name: "Nightly", frequency: .daily(every: 1), dailyFrequency: .once(at: SQLServerAgentTime(hour: 3)),
                                                 startDate: SQLServerAgentDay(year: 2026, month: 11, day: 29), endDate: SQLServerAgentDay(year: 2026, month: 12, day: 31))])
        #expect(convert(.weekly(weekdays: [2, 5], hour: 21, minute: 30))[0].frequency == .weekly(every: 1, on: [.monday, .thursday]))
        let monthly = convert(.monthly(days: [15, 1], hour: 6, minute: 0), enabled: false)
        #expect(monthly.map(\.name) == ["Nightly (day 1)", "Nightly (day 15)"] && monthly.map(\.frequency) == [.monthly(every: 1, day: 1), .monthly(every: 1, day: 15)])
        #expect(monthly.allSatisfy { !$0.isEnabled })
        #expect(convert(.every(minutes: 15))[0].dailyFrequency == .every(15, .minutes, from: SQLServerAgentTime(hour: 0, minute: 10), to: .endOfDay))
        #expect(convert(.every(minutes: 120))[0].dailyFrequency == .every(2, .hours, from: SQLServerAgentTime(hour: 0, minute: 10), to: .endOfDay))
        #expect(convert(.every(minutes: 2880))[0].frequency == .daily(every: 2))
        let once = convert(.once(AdminDataTest.utc("2026-12-24T23:30:00Z")))[0]
        #expect(once.frequency == .once(at: SQLServerAgentTime(hour: 18, minute: 30)) && once.startDate == SQLServerAgentDay(year: 2026, month: 12, day: 24))
    }
}
