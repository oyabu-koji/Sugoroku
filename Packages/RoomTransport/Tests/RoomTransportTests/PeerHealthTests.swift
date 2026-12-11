import Foundation
import XCTest
@testable import RoomTransport

final class PeerHealthTests: XCTestCase {
    func testLateOrUnmatchedPongCannotReviveConnection() throws {
        let start = ContinuousClock.now
        var peer = PeerHealth(connectedAt: start)
        XCTAssertNil(peer.ping(at: start))
        let id = try XCTUnwrap(peer.ping(at: start + .seconds(1)))
        XCTAssertNil(peer.ping(at: start + .seconds(2)))
        XCTAssertNil(peer.receivePong(id + 1, at: start + .seconds(2)))
        XCTAssertEqual(peer.status(at: start + .seconds(3)), .responsive)
        XCTAssertEqual(peer.status(at: start + .seconds(12)), .delayed)
        XCTAssertEqual(peer.status(at: start + .seconds(13)), .expired)
        XCTAssertNil(peer.receivePong(id, at: start + .seconds(13)))
        XCTAssertNil(peer.ping(at: start + .seconds(14)))
    }

    func testMatchingPongRefreshesDeadlineOnce() throws {
        let start = ContinuousClock.now
        var peer = PeerHealth(connectedAt: start)
        let id = try XCTUnwrap(peer.ping(at: start + .seconds(1)))
        XCTAssertEqual(peer.receivePong(id, at: start + .seconds(4)), .seconds(3))
        XCTAssertNil(peer.receivePong(id, at: start + .seconds(5)))
        XCTAssertNotNil(peer.ping(at: start + .seconds(5)))
        XCTAssertEqual(peer.status(at: start + .seconds(16)), .delayed)
    }

    func testLogRotationAndDeletion() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = TransportDiagnostics(directory: directory, segmentBytes: 130)
        for i in 0..<12 { try await store.record(.sample, bytes: i) }
        let urls = await store.files()
        XCTAssertEqual(urls.count, 5)
        for url in urls {
            let data = try Data(contentsOf: url)
            XCTAssertLessThanOrEqual(data.count, 130)
            for line in data.split(separator: 10) {
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
                XCTAssertEqual(Set(object.keys), ["time", "event", "applicationBytes", "rttMilliseconds"])
            }
        }
        try await store.clear()
        let remaining = await store.files()
        XCTAssertTrue(remaining.isEmpty)
    }
}
