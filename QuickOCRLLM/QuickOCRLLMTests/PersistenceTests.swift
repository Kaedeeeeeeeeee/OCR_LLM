import Testing
import Foundation
@testable import Cheese__OCR

/// Uses a temporary directory only; never the app's real history or settings.
@MainActor
final class PersistenceTests {
    private let directory: URL
    private var configURL: URL { directory.appendingPathComponent("config.json") }
    private var historyURL: URL { directory.appendingPathComponent("history.json") }

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("PersistenceTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    /// A new view model on the same files stands in for a relaunch.
    private func launch() -> AppViewModel { AppViewModel(configURL: configURL, historyURL: historyURL) }

    private func write(_ json: String, to url: URL) throws { try Data(json.utf8).write(to: url) }

    @Test func clearHistoryEmptiesMemoryAndDiskAcrossRelaunch() throws {
        let app = launch()
        app.history.add("first", limit: 20)
        app.history.add("second", limit: 20)
        app.lastResult = "second"
        #expect(launch().history.items.map(\.text) == ["second", "first"])

        app.clearHistory()

        #expect(app.history.items.isEmpty)
        #expect(app.lastResult.isEmpty)
        #expect(try JSONDecoder().decode([OCRRecord].self, from: Data(contentsOf: historyURL)).isEmpty)
        #expect(launch().history.items.isEmpty)

        app.history.add("third", limit: 20)
        #expect(launch().history.items.map(\.text) == ["third"])
    }

    @Test func settingsChangesSurviveRelaunch() {
        let app = launch()
        app.config.maxHistory = 42
        app.config.autoCopy = false
        app.config.showNotification = false
        app.config.mascotStyle = "sleepy"

        let config = launch().config
        #expect(config.maxHistory == 42)
        #expect(!config.autoCopy)
        #expect(!config.showNotification)
        #expect(config.mascotStyle == "sleepy")

        app.config.mascotStyle = nil
        #expect(launch().config.mascotStyle == nil)
    }

    @Test func launchingAloneDoesNotWriteSettings() {
        _ = launch()
        #expect(!FileManager.default.fileExists(atPath: configURL.path))
    }

    @Test func missingFieldsUseDefaultsAndKeepTheRest() throws {
        try write(#"{"autoCopy":false}"#, to: configURL)
        #expect(launch().config == AppConfig(autoCopy: false))
    }

    @Test func invalidFieldDoesNotDiscardTheOthers() throws {
        try write(#"{"autoCopy":false,"maxHistory":"many","showNotification":null}"#, to: configURL)
        #expect(launch().config == AppConfig(autoCopy: false))
    }

    @Test(arguments: [(-5, 1), (0, 1), (100, 100), (5000, 100)])
    func historyLimitIsClamped(stored: Int, expected: Int) throws {
        try write(#"{"maxHistory":\#(stored)}"#, to: configURL)
        let app = launch()
        #expect(app.config.maxHistory == expected)
        app.history.add("text", limit: app.config.maxHistory)
        #expect(app.history.items.count == 1)
    }

    @Test(arguments: ["", "not json", "[]", #"{"autoCopy":"#])
    func corruptFilesFallBackAndStayUsable(contents: String) throws {
        try write(contents, to: configURL)
        try write(contents, to: historyURL)
        let app = launch()
        #expect(app.config == AppConfig())
        #expect(app.history.items.isEmpty)

        app.config.maxHistory = 30
        app.history.add("text", limit: 30)
        #expect(launch().config.maxHistory == 30)
        #expect(launch().history.items.map(\.text) == ["text"])
    }
}
