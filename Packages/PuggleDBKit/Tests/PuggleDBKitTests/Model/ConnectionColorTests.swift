import Foundation
import Testing
@testable import PuggleDBKit

@Suite("Connection colors")
struct ConnectionColorTests {
    @Test("Preset names never change: renaming one would repaint every saved connection")
    func storedNamesAreStable() {
        #expect(ConnectionColor.allCases.map(\.rawValue)
            == ["red", "orange", "yellow", "green", "teal", "blue", "purple", "pink", "graphite"])
    }

    @Test("An unknown preset from a newer version decodes as graphite instead of failing the whole profile")
    func unknownPresetFallsBack() throws {
        let decoded = try JSONDecoder().decode([ConnectionColor].self, from: Data(#"["blue", "ultraviolet"]"#.utf8))
        #expect(decoded == [.blue, .graphite])
    }

    @Test("New connections start green, per the design system")
    func defaultIsGreen() {
        #expect(ConnectionColor.default == .green)
    }
}
