import Foundation
import Network
import XCTest
@testable import RoomTransport

final class DiscoveryTests: XCTestCase {
    // Bonjour exercises OS discovery in addition to the always-on local TCP/TLS suite.
    func testAdvertiseDiscoverAndJoin() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SUGOROKU_TEST_BONJOUR"] == "1",
                          "Enable explicitly on a machine or Simulator with local-network discovery.")
        let host = try RoomHost(advertise: true)
        defer { host.close() }
        let invitation = host.invitation
        let ready = expectation(description: "listening")
        let found = expectation(description: "matching advertised service")
        let accepted = expectation(description: "authenticated")
        var port: Result<NWEndpoint.Port, Error>?
        var session: NWConnection?
        host.start { result in port = result; ready.fulfill() } admitted: { connection in
            session = connection
            accepted.fulfill()
        }
        await fulfillment(of: [ready], timeout: 5)
        _ = try XCTUnwrap(port).get()
        let browser = RoomChannel.browser()
        defer { browser.cancel() }
        var discovered: NWEndpoint?
        browser.browseResultsChangedHandler = { results, _ in
            guard discovered == nil else { return }
            for result in results {
                if case let .service(name, _, _, _) = result.endpoint, name == invitation.serviceName {
                    discovered = result.endpoint
                    found.fulfill()
                    return
                }
            }
        }
        browser.start(queue: DispatchQueue(label: "Sugoroku.discovery-test"))
        await fulfillment(of: [found], timeout: 15)
        let client = try await RoomClient.join(XCTUnwrap(discovered), invitation: invitation)
        defer { client.cancel() }
        await fulfillment(of: [accepted], timeout: 5)
        let server = try XCTUnwrap(session)
        let state = Data(#"{"roomRevision":1}"#.utf8)
        try await RoomChannel.send(state, on: server)
        let received = try await RoomChannel.read(from: client)
        XCTAssertEqual(received, state)
    }
}
