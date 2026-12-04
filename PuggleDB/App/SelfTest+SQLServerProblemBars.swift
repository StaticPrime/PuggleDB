#if DEBUG
import AppKit
import PuggleDBKit

/// The bars SQL Server's Server Status and Database Properties show over what they read before, when reading again failed:
/// Try Again reads again, and × only closes the bar. The checks press the bars' buttons as VoiceOver does, through the
/// accessibility protocol's own methods, on the made-up `SampleSQLServer`. Check names start "sqlserver admin server: ".
extension SelfTest {
    /// Each Server Status pane's bar, with the refresh paused (so that only the bar's buttons read): once the refresh says
    /// it's paused, no reading of its own is still waiting to go; and once none of the readings asked for before (choosing
    /// a pane, the queries' source or mode, revealing a session), each waiting its turn, is left either.
    static func checkServerStatusProblemBars(_ model: SQLServerServerStatusModel, window: NSWindow?) async {
        guard let window else { return }
        let paneBefore = model.pane
        model.isPaused = true
        _ = await waitFor(5) { model.holdReason == "Paused." }
        model.notice = nil
        let problems: [(SQLServerServerStatusModel.Pane, ReferenceWritableKeyPath<SQLServerServerStatusModel, String?>)] =
            [(.processes, \.processesProblem), (.waits, \.waitsProblem), (.files, \.filesProblem), (.queries, \.queriesProblem), (.locks, \.locksProblem)]
        var wrong: [String] = []
        for (pane, problem) in problems {
            model.show(pane)
            try? await Task.sleep(for: .milliseconds(50))
            await model.tick()
            _ = await waitFor(10) { !model.isRefreshing && model.pendingReadings == 0 }
            wrong += await checkProblemBar(pane.rawValue, in: window, show: { model[keyPath: problem] = "The self-test’s reading failed." },
                                           isShown: { model[keyPath: problem] != nil }, lastReading: { model.lastRefresh })
            model[keyPath: problem] = nil
        }
        model.isPaused = false
        model.show(paneBefore)
        check("sqlserver admin server: a Server Status pane whose reading failed offers Try Again, which reads again, and its × only closes the bar",
              wrong.isEmpty, wrong.joined(separator: "; "))
    }

    /// Database Properties' bar, over a pane whose reading failed.
    static func checkDatabasePropertiesProblemBar(_ model: SQLServerDatabasePropertiesModel, window: NSWindow?) async {
        guard let window else { return }
        let wrong = await checkProblemBar(model.pane.rawValue, in: window, show: { model.paneProblem = "The self-test’s reading failed." },
                                          isShown: { model.paneProblem != nil })
        model.paneProblem = nil
        check("sqlserver admin server: a Database Properties pane whose reading failed offers Try Again, and its × only closes the bar",
              wrong.isEmpty, wrong.joined(separator: "; "))
    }

    /// Shows a failed reading's bar, presses its ×, then shows it again and presses Try Again; says what went wrong. With
    /// `lastReading` (when the tool last read the server), Try Again must read again and × never may.
    private static func checkProblemBar(_ name: String, in window: NSWindow, show: () -> Void, isShown: () -> Bool,
                                        lastReading: (() -> Date?)? = nil) async -> [String] {
        await asAssistiveApp {
            var wrong: [String] = []
            show()
            let dismiss = await accessibleButton("Dismiss", in: window)
            let before = lastReading?()
            if let dismiss { pressAccessibly(dismiss) }
            let closed = await waitFor(2) { !isShown() }
            try? await Task.sleep(for: .milliseconds(300))
            if dismiss == nil {
                wrong.append("\(name): no ×")
            } else if !closed || lastReading?() != before {
                wrong.append("\(name): × " + (closed ? "read the server again" : "left the bar"))
            }
            show()
            let retry = await accessibleButton("Try Again", in: window)
            let beforeRetry = lastReading?()
            if let retry { pressAccessibly(retry) }
            let read = await waitFor(3) { lastReading == nil || lastReading?() != beforeRetry }
            if retry == nil {
                wrong.append("\(name): no Try Again")
            } else if !read {
                wrong.append("\(name): Try Again didn’t read the server")
            }
            _ = await waitFor(3) { !isShown() }
            return wrong
        }
    }

    // MARK: Pressing buttons as VoiceOver does

    /// SwiftUI makes its accessibility elements once an assistive app asks for them: `body` runs as if one had.
    static func asAssistiveApp<T>(_ body: @MainActor () async -> T) async -> T {
        func assistive(_ on: Bool) {
            _ = NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: on), with: "AXEnhancedUserInterface" as NSString)
        }
        assistive(true)
        defer { assistive(false) }
        return await body()
    }

    /// The first button VoiceOver finds in `window` under `name`, once there is one (up to 2 seconds).
    static func accessibleButton(_ name: String, in window: NSWindow) async -> NSObject? {
        var found: NSObject?
        _ = await waitFor(2) {
            found = accessibleButtons(name, in: window).first
            return found != nil
        }
        return found
    }

    /// The buttons VoiceOver finds in `window` under `name`, read with the accessibility protocol's own methods (SwiftUI's
    /// elements answer them without telling Swift they conform to it).
    static func accessibleButtons(_ name: String, in window: NSWindow) -> [NSObject] {
        func get(_ element: NSObject, _ selector: Selector) -> AnyObject? {
            guard element.responds(to: selector) else { return nil }
            typealias Getter = @convention(c) (NSObject, Selector) -> Unmanaged<AnyObject>?
            return unsafeBitCast(element.method(for: selector), to: Getter.self)(element, selector)?.takeUnretainedValue()
        }
        func elements(under element: NSObject) -> [NSObject] {
            [element] + ((get(element, #selector(NSAccessibilityProtocol.accessibilityChildren)) as? [NSObject]) ?? []).flatMap(elements(under:))
        }
        guard let content = window.contentView else { return [] }
        return elements(under: content).filter {
            accessibilityText("accessibilityRole", of: $0) == NSAccessibility.Role.button.rawValue
                && accessibilityText("accessibilityLabel", of: $0) == name
        }
    }

    /// Presses an element as VoiceOver does.
    static func pressAccessibly(_ element: NSObject) {
        let selector = #selector(NSAccessibilityProtocol.accessibilityPerformPress)
        guard element.responds(to: selector) else { return }
        typealias Press = @convention(c) (NSObject, Selector) -> Bool
        _ = unsafeBitCast(element.method(for: selector), to: Press.self)(element, selector)
    }
}
#endif
