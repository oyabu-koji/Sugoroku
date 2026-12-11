import Foundation
import Network
import XCTest
@testable import RoomTransport

final class StateExchangeTests: XCTestCase {
    /// Phase 0 probe only. Production match snapshots and ACK policy belong to the session layer.
    private struct InitialState: Equatable, Codable {
        let matchID: UUID
        let revision: Int
        let positions: [Int]
    }

    private struct Receipt: Equatable, Codable {
        let matchID: UUID
        let revision: Int
    }

    func testInitialStateAndReceiptsForTwoToFourPlayers() async throws {
        for players in 2...4 {
            let host = try RoomHost(localEndpoint: .hostPort(host: "127.0.0.1", port: .any))
            defer { host.close() }
            let ready = expectation(description: "local listener")
            let joined = expectation(description: "all guests joined")
            joined.expectedFulfillmentCount = players - 1
            var port: NWEndpoint.Port?
            var downstream: [NWConnection] = []
            host.start { result in port = try? result.get(); ready.fulfill() } admitted: {
                downstream.append($0)
                joined.fulfill()
            }
            await fulfillment(of: [ready], timeout: 5)
            let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: try XCTUnwrap(port))
            var clients: [NWConnection] = []
            defer { clients.forEach { $0.cancel() } }
            for _ in 1..<players { clients.append(try await RoomClient.join(endpoint, invitation: host.invitation)) }
            await fulfillment(of: [joined], timeout: 5)
            let snapshot = InitialState(matchID: UUID(), revision: 1, positions: Array(repeating: 0, count: players))
            let packet = try JSONEncoder().encode(snapshot)
            let start = ContinuousClock.now
            for connection in downstream { try await RoomChannel.send(packet, on: connection) }
            for client in clients {
                let bytes = try await RoomChannel.read(from: client)
                let received = try JSONDecoder().decode(InitialState.self, from: bytes)
                XCTAssertEqual(received, snapshot)
                let receipt = Receipt(matchID: received.matchID, revision: received.revision)
                try await RoomChannel.send(JSONEncoder().encode(receipt), on: client)
            }
            for connection in downstream {
                let bytes = try await RoomChannel.read(from: connection)
                XCTAssertEqual(try JSONDecoder().decode(Receipt.self, from: bytes),
                               Receipt(matchID: snapshot.matchID, revision: snapshot.revision))
            }
            print("Phase 0 loopback: \(players) players, state broadcast through last receipt: \(start.duration(to: .now))")
        }
    }
}
