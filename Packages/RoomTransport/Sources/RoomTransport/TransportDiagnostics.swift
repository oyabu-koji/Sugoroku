import Foundation

/// Anonymous transport events only. The owner supplies a private log directory.
public actor TransportDiagnostics {
    public enum Event: String, Codable, Sendable { case connected, disconnected, rejected, sample }
    private struct Entry: Encodable {
        let time: Date
        let event: Event
        let applicationBytes: Int
        let rttMilliseconds: Int
    }
    private let directory: URL
    private let segmentBytes: Int

    public init(directory: URL) {
        self.init(directory: directory, segmentBytes: 1024 * 1024)
    }

    init(directory: URL, segmentBytes: Int) {
        self.directory = directory
        self.segmentBytes = segmentBytes
    }

    private func file(_ generation: Int) -> URL {
        directory.appendingPathComponent("transport-\(generation).jsonl")
    }

    public func files() -> [URL] {
        (0..<5).reversed().map(file).filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    public func clear() throws {
        for url in files() { try FileManager.default.removeItem(at: url) }
    }

    public func record(_ event: Event, bytes: Int = 0, rttMilliseconds: Int = 0) throws {
        let entry = Entry(time: Date(), event: event, applicationBytes: bytes, rttMilliseconds: rttMilliseconds)
        let data = try JSONEncoder().encode(entry) + Data([10])
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        let current = file(0)
        if manager.fileExists(atPath: current.path),
           let size = try current.resourceValues(forKeys: [.fileSizeKey]).fileSize, size + data.count > segmentBytes {
            if manager.fileExists(atPath: file(4).path) { try manager.removeItem(at: file(4)) }
            for generation in (0..<4).reversed() where manager.fileExists(atPath: file(generation).path) {
                try manager.moveItem(at: file(generation), to: file(generation + 1))
            }
        }
        if manager.fileExists(atPath: current.path) {
            let handle = try FileHandle(forWritingTo: current)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } else { try data.write(to: current, options: [.atomic, .completeFileProtection]) }
    }
}
