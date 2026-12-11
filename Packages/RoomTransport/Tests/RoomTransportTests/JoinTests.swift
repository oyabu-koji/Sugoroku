import CryptoKit
import Foundation
import Network
import XCTest
@testable import RoomTransport

final class JoinTests: XCTestCase {
    private func room(accept: Bool) async throws -> (RoomHost, NWEndpoint) {
        let host = try RoomHost(localEndpoint: .hostPort(host: "127.0.0.1", port: .any))
        let ready = expectation(description: "listener ready")
        var bound: Result<NWEndpoint.Port, Error>?
        host.start { result in
            bound = result
            ready.fulfill()
        } admitted: { _ in
            if !accept { XCTFail("Unexpected authenticated connection") }
        }
        await fulfillment(of: [ready], timeout: 5)
        let port = try XCTUnwrap(bound).get()
        return (host, .hostPort(host: "127.0.0.1", port: port))
    }

    func testApplicationNamespace() throws {
        let invite = try RoomIdentity().invitation
        XCTAssertEqual(RoomChannel.serviceType, "_sugoroku._tcp")
        XCTAssertTrue(invite.manualCode.hasPrefix("SG1."))
        let otherApp = "OM1." + invite.manualCode.dropFirst(4)
        XCTAssertThrowsError(try RoomInvitation(code: otherApp))
        XCTAssertThrowsError(try RoomInvitation(qrData: Data(otherApp.utf8)))
    }

    func testQR() async throws {
        let (host, endpoint) = try await room(accept: true)
        defer { host.close() }
        let invitation = try RoomInvitation(qrData: Data(host.invitation.qrPayload.utf8))
        let connection = try await RoomClient.join(endpoint, invitation: invitation)
        connection.cancel()
    }

    func testManual() async throws {
        let (host, endpoint) = try await room(accept: true)
        defer { host.close() }
        let invitation = try RoomInvitation(code: host.invitation.manualCode)
        let connection = try await RoomClient.join(endpoint, invitation: invitation)
        connection.cancel()
    }

    func testWrongPinAndWrongSecret() async throws {
        let (host, endpoint) = try await room(accept: false)
        defer { host.close() }
        let other = try RoomIdentity().invitation
        for invitation in [RoomInvitation(pin: other.pin, secret: host.invitation.secret),
                           RoomInvitation(pin: host.invitation.pin, secret: other.secret)] {
            do {
                let connection = try await RoomClient.join(endpoint, invitation: invitation)
                connection.cancel()
                XCTFail("Unexpected acceptance")
            } catch { }
        }
    }

    func testReplayOnFreshConnection() async throws {
        let (host, endpoint) = try await room(accept: true)
        defer { host.close() }
        let invitation = host.invitation
        func connect() -> NWConnection {
            let c = NWConnection(to: endpoint, using: parameters(pin: invitation.pin))
            c.start(queue: DispatchQueue(label: "test.replay"))
            return c
        }
        let first = connect()
        defer { first.cancel() }
        let challenge = try await first.readFrame()
        let proof = Data(HMAC<SHA256>.authenticationCode(for: invitation.transcript(challenge.value),
                                                       using: SymmetricKey(data: invitation.secret)))
        try await first.sendFrame("proof", proof)
        let accepted = try await first.readFrame()
        XCTAssertEqual(accepted.type, "accepted")
        let second = connect()
        defer { second.cancel() }
        let next = try await second.readFrame()
        XCTAssertNotEqual(next.value, challenge.value)
        try await second.sendFrame("proof", proof)
        do {
            _ = try await second.readFrame()
            XCTFail("Response data after replay")
        } catch { }
    }

    private func write(_ bytes: Data, to connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: bytes, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    func testPreAuthProfileAndOversizeAreClosed() async throws {
        let (host, endpoint) = try await room(accept: false)
        defer { host.close() }
        for oversized in [false, true] {
            let c = NWConnection(to: endpoint, using: parameters(pin: host.invitation.pin))
            defer { c.cancel() }
            c.start(queue: DispatchQueue(label: "test.quarantine"))
            let challenge = try await c.readFrame()
            XCTAssertEqual(challenge.type, "challenge")
            if oversized {
                try await write(Data([0, 0, 4, 1]), to: c)
            } else {
                try await c.sendFrame("profile", Data([1]))
            }
            do {
                _ = try await c.readFrame()
                XCTFail("Application data before authentication")
            } catch { }
        }
    }

    func testFragmentedProof() async throws {
        let (host, endpoint) = try await room(accept: true)
        defer { host.close() }
        let c = NWConnection(to: endpoint, using: parameters(pin: host.invitation.pin))
        defer { c.cancel() }
        c.start(queue: DispatchQueue(label: "test.fragment"))
        let challenge = try await c.readFrame()
        let proof = Data(HMAC<SHA256>.authenticationCode(for: host.invitation.transcript(challenge.value),
                                                       using: SymmetricKey(data: host.invitation.secret)))
        let frame = try Frame(type: "proof", value: proof).encoded()
        try await write(frame.prefix(2), to: c)
        try await write(frame.dropFirst(2).prefix(3), to: c)
        try await write(frame.dropFirst(5), to: c)
        let response = try await c.readFrame()
        XCTAssertEqual(response.type, "accepted")
    }

    func testAdmissionCooldownPreservesEstablishedSession() async throws {
        let host = try RoomHost(localEndpoint: .hostPort(host: "127.0.0.1", port: .any))
        defer { host.close() }
        let ready = expectation(description: "ready")
        let admitted = expectation(description: "established")
        var port: NWEndpoint.Port?
        var established: NWConnection?
        host.start { result in
            port = try? result.get()
            ready.fulfill()
        } admitted: { connection in
            if established == nil {
                established = connection
                admitted.fulfill()
            }
        }
        await fulfillment(of: [ready], timeout: 5)
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: try XCTUnwrap(port))
        let client = try await RoomClient.join(endpoint, invitation: host.invitation)
        defer { client.cancel() }
        await fulfillment(of: [admitted], timeout: 5)
        let wrong = RoomInvitation(pin: host.invitation.pin, secret: try randomBytes(16))
        for _ in 0..<5 {
            do {
                let c = try await RoomClient.join(endpoint, invitation: wrong)
                c.cancel()
                XCTFail("Wrong credential accepted")
            } catch { }
        }
        do {
            let c = try await RoomClient.join(endpoint, invitation: host.invitation)
            c.cancel()
            XCTFail("Cooldown missing")
        } catch { }
        try await XCTUnwrap(established).sendFrame("ping")
        let ping = try await client.readFrame()
        XCTAssertEqual(ping.type, "ping")
        try await Task.sleep(nanoseconds: 5_100_000_000)
        let resumed = try await RoomClient.join(endpoint, invitation: host.invitation)
        resumed.cancel()
    }

    func testReissuedInvitation() async throws {
        let (host, endpoint) = try await room(accept: true)
        defer { host.close() }
        let old = host.invitation
        let pending = NWConnection(to: endpoint, using: parameters(pin: old.pin))
        defer { pending.cancel() }
        pending.start(queue: DispatchQueue(label: "test.reissue"))
        let challenge = try await pending.readFrame()
        XCTAssertEqual(challenge.type, "challenge")
        let new = try await host.reissue()
        do {
            _ = try await pending.readFrame()
            XCTFail("Pending connection received a frame after reissue")
        } catch { }
        XCTAssertEqual(new.pin, old.pin)
        XCTAssertNotEqual(new.secret, old.secret)
        do {
            let c = try await RoomClient.join(endpoint, invitation: old)
            c.cancel()
            XCTFail("Revoked invitation accepted")
        } catch { }
        let c = try await RoomClient.join(endpoint, invitation: new)
        c.cancel()
    }

    func testPreviousRoomCredentialsExpire() async throws {
        let (old, _) = try await room(accept: false)
        let oldTicket = old.invitation
        old.close()
        let (current, endpoint) = try await room(accept: false)
        defer { current.close() }
        XCTAssertNotEqual(oldTicket.pin, current.invitation.pin)
        XCTAssertNotEqual(oldTicket.secret, current.invitation.secret)
        do {
            let connection = try await RoomClient.join(endpoint, invitation: oldTicket)
            connection.cancel()
            XCTFail("Previous room accepted")
        } catch { }
    }

    func testShortCodeRejected() {
        XCTAssertThrowsError(try RoomInvitation(code: "123456"))
    }
}

extension JoinTests {
    func testApplicationFramingSplitCombinedAndBounded() async throws {
        let host = try RoomHost(localEndpoint: .hostPort(host: "127.0.0.1", port: .any))
        defer { host.close() }
        let listener = expectation(description: "ready")
        let joined = expectation(description: "admitted")
        var port: NWEndpoint.Port?
        var session: NWConnection?
        host.start { result in port = try? result.get(); listener.fulfill() } admitted: { session = $0; joined.fulfill() }
        await fulfillment(of: [listener], timeout: 5)
        let c = try await RoomClient.join(.hostPort(host: "127.0.0.1", port: XCTUnwrap(port)), invitation: host.invitation)
        defer { c.cancel() }
        await fulfillment(of: [joined], timeout: 5)
        let socket = try XCTUnwrap(session)
        // Exercise the app channel in both directions after admission, with JSON independent of game rules.
        let state = ["revision": 1, "turn": 2]
        try await RoomChannel.send(JSONEncoder().encode(state), on: socket)
        let received = try await RoomChannel.read(from: c)
        XCTAssertEqual(try JSONDecoder().decode([String: Int].self, from: received), state)
        try await RoomChannel.send(JSONEncoder().encode(["ack": 1]), on: c)
        let reply = try await RoomChannel.read(from: socket)
        XCTAssertEqual(try JSONDecoder().decode([String: Int].self, from: reply), ["ack": 1])
        try await write(Data([0,0]), to: c)
        try await write(Data([0,2,65]), to: c)
        try await write(Data([66,0,0,0,1,67]), to: c)
        let a = try await RoomChannel.read(from: socket)
        let b = try await RoomChannel.read(from: socket)
        XCTAssertEqual(a, Data([65,66]))
        XCTAssertEqual(b, Data([67]))
        try await write(Data([0,4,0,1]), to: c)
        do { _ = try await RoomChannel.read(from: socket); XCTFail("accepted oversized application payload") }
        catch JoinError.frame {}
    }
}
