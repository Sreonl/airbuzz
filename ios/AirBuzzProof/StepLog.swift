// The on-screen step log. Kept in a file too, so buzzes run from Shortcuts while the app is closed show up.
// Copyright 2026 Misek AB. GPL-3.0.
import Foundation
import os

@MainActor
final class StepLog: ObservableObject {
    static let shared = StepLog()

    @Published private(set) var lines: [String] = []

    private let file: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("steplog.txt")
    }()
    private let logger = Logger(subsystem: "com.davort.airbuzz.iosproof", category: "steps")
    private let format: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private init() {
        if let text = try? String(contentsOf: file, encoding: .utf8) {
            lines = Array(text.split(separator: "\n").map(String.init).suffix(3000))
        }
    }

    var text: String { lines.joined(separator: "\n") }

    func add(_ message: String) {
        let line = "\(format.string(from: Date())) \(message)"
        lines.append(line)
        logger.log("\(line, privacy: .public)")
        if let data = (line + "\n").data(using: .utf8) {
            if let handle = try? FileHandle(forWritingTo: file) {
                handle.seekToEndOfFile()
                handle.write(data)
                try? handle.close()
            } else {
                try? data.write(to: file)
            }
        }
    }

    func clear() {
        lines.removeAll()
        try? FileManager.default.removeItem(at: file)
    }
}
