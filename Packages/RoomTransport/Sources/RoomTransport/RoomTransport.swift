import Network
import Security
import CryptoKit
import Foundation

struct Frame: Codable {
    let type: String
    let value: Data

    func encoded() throws -> Data {
        let json = try JSONEncoder().encode(self)
        var size = UInt32(json.count).bigEndian
        return withUnsafeBytes(of: &size) { Data($0) } + json
    }
}

extension NWConnection {
    func exactly(_ length: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            receive(minimumIncompleteLength: length, maximumLength: length) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else if let data, data.count == length { continuation.resume(returning: data) }
                else { continuation.resume(throwing: JoinError.frame) }
            }
        }
    }

    func readFrame() async throws -> Frame {
        let size = try await exactly(4).reduce(0) { $0 * 256 + Int($1) }
        guard (1...1024).contains(size) else { throw JoinError.frame }
        return try JSONDecoder().decode(Frame.self, from: await exactly(size))
    }

    func sendFrame(_ type: String, _ value: Data = Data()) async throws {
        let bytes = try Frame(type: type, value: value).encoded()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            send(content: bytes, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }
}

func parameters(identity: sec_identity_t? = nil, pin: Data? = nil) -> NWParameters {
    let tls = NWProtocolTLS.Options()
    let options = tls.securityProtocolOptions
    sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
    // A new join always authenticates the current room key in a full handshake.
    sec_protocol_options_set_tls_resumption_enabled(options, false)
    sec_protocol_options_set_tls_tickets_enabled(options, false)
    if let identity {
        sec_protocol_options_set_local_identity(options, identity)
    } else {
        sec_protocol_options_set_verify_block(options, { _, peer, finish in
            let trust = sec_trust_copy_ref(peer).takeRetainedValue()
            guard let certs = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
                  let leaf = certs.first, let key = SecCertificateCopyKey(leaf),
                  let actual = fingerprint(key), actual == pin,
                  SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
                  SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, nil)) == errSecSuccess else {
                finish(false)
                return
            }
            SecTrustSetNetworkFetchAllowed(trust, false)
            finish(SecTrustEvaluateWithError(trust, nil))
        }, DispatchQueue(label: "Sugoroku.pin"))
    }
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    let params = NWParameters(tls: tls, tcp: tcp)
    params.includePeerToPeer = true
    return params
}

public enum RoomClient {
    public static func join(_ endpoint: NWEndpoint, invitation: RoomInvitation) async throws -> NWConnection {
        let connection = NWConnection(to: endpoint, using: parameters(pin: invitation.pin))
        let queue = DispatchQueue(label: "Sugoroku.join")
        let deadline = DispatchWorkItem { connection.cancel() }
        queue.asyncAfter(deadline: .now() + 10, execute: deadline)
        defer { deadline.cancel() }
        connection.start(queue: queue)
        do {
            let challenge = try await connection.readFrame()
            guard challenge.type == "challenge", challenge.value.count == 32 else { throw JoinError.frame }
            let mac = HMAC<SHA256>.authenticationCode(for: invitation.transcript(challenge.value),
                                                      using: SymmetricKey(data: invitation.secret))
            try await connection.sendFrame("proof", Data(mac))
            let result = try await connection.readFrame()
            guard result.type == "accepted", result.value.isEmpty else { throw JoinError.denied }
            return connection
        } catch {
            connection.cancel()
            throw error
        }
    }
}

// Listener callbacks and all admission state are confined to queue.
public final class RoomHost: @unchecked Sendable {
    private let invitationLock = NSLock()
    private var currentInvitation: RoomInvitation
    public var invitation: RoomInvitation {
        invitationLock.withLock { currentInvitation }
    }
    private let listener: NWListener
    private let queue = DispatchQueue(label: "Sugoroku.host")
    private var pending = [ObjectIdentifier: NWConnection]()
    private let admittedConnections = NSHashTable<NWConnection>.weakObjects()
    private var failures = 0
    private var resumeAt = DispatchTime.now()
    private var closed = false

    public init(localEndpoint: NWEndpoint? = nil, advertise: Bool = false) throws {
        let identity = try RoomIdentity()
        currentInvitation = identity.invitation
        let config = parameters(identity: identity.tls)
        config.requiredLocalEndpoint = localEndpoint
        listener = try NWListener(using: config)
        if advertise { listener.service = NWListener.Service(name: identity.invitation.serviceName, type: RoomChannel.serviceType) }
    }

    public func start(ready: @escaping (Result<NWEndpoint.Port, Error>) -> Void,
                      admitted: @escaping (NWConnection) -> Void) {
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state, let port = self?.listener.port { ready(.success(port)) }
            if case .failed(let error) = state { ready(.failure(error)) }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, !self.closed, self.pending.count < 8, DispatchTime.now() >= self.resumeAt else {
                connection.cancel()
                return
            }
            let id = ObjectIdentifier(connection)
            let ticket = self.invitation
            self.pending[id] = connection
            connection.start(queue: self.queue)
            self.queue.asyncAfter(deadline: .now() + 10) { [weak self, weak connection] in
                guard let self, let connection, self.pending.removeValue(forKey: id) === connection else {
                    return
                }
                self.recordFailure()
                connection.cancel()
            }
            Task {
                do {
                    let nonce = try randomBytes(32)
                    try await connection.sendFrame("challenge", nonce)
                    let proof = try await connection.readFrame()
                    guard proof.type == "proof", HMAC<SHA256>.isValidAuthenticationCode(
                        proof.value, authenticating: ticket.transcript(nonce),
                        using: SymmetricKey(data: ticket.secret)) else { throw JoinError.denied }
                    let accepted = try Frame(type: "accepted", value: Data()).encoded()
                    self.queue.async {
                        // Admit and enqueue the response before a reissue can invalidate the ticket.
                        guard self.pending.removeValue(forKey: id) != nil, !self.closed else {
                            connection.cancel()
                            return
                        }
                        self.admittedConnections.add(connection)
                        connection.send(content: accepted, completion: .contentProcessed { error in
                            guard error == nil, !self.closed else {
                                connection.cancel()
                                return
                            }
                            admitted(connection)
                        })
                    }
                } catch {
                    self.queue.async {
                        if self.pending.removeValue(forKey: id) != nil, !self.closed {
                            self.recordFailure()
                        }
                        connection.cancel()
                    }
                }
            }
        }
        listener.start(queue: queue)
    }

    private func recordFailure() {
        failures += 1
        if failures >= 5 {
            resumeAt = .now() + 5
            failures = 0
        }
    }

    public func reissue() async throws -> RoomInvitation {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    guard !self.closed else { throw JoinError.denied }
                    let next = try RoomInvitation(pin: self.invitation.pin, secret: randomBytes(16))
                    self.invitationLock.withLock { self.currentInvitation = next }
                    for connection in self.pending.values { connection.cancel() }
                    self.pending.removeAll()
                    self.failures = 0
                    self.resumeAt = .now()
                    continuation.resume(returning: next)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func close() {
        queue.async {
            self.closed = true
            self.listener.cancel()
            for connection in self.pending.values { connection.cancel() }
            self.pending.removeAll()
            for connection in self.admittedConnections.allObjects { connection.cancel() }
        }
    }
}

// Length checks happen before allocating or decoding the application payload.
public enum RoomChannel {
    public static let serviceType = "_sugoroku._tcp"
    public static let maximumBytes = 256 * 1024

    public static func browser() -> NWBrowser {
        let config = NWParameters.tcp
        config.includePeerToPeer = true
        return NWBrowser(for: .bonjour(type: serviceType, domain: nil), using: config)
    }

    public static func read(from connection: NWConnection) async throws -> Data {
        let length = try await connection.exactly(4).reduce(0) { $0 * 256 + Int($1) }
        guard (1...maximumBytes).contains(length) else { throw JoinError.frame }
        return try await connection.exactly(length)
    }

    public static func send(_ payload: Data, on connection: NWConnection) async throws {
        guard (1...maximumBytes).contains(payload.count) else { throw JoinError.frame }
        var length = UInt32(payload.count).bigEndian
        let bytes = withUnsafeBytes(of: &length) { Data($0) } + payload
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: bytes, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }
}
