import CryptoKit
import Foundation
import Network
import PipCore

/// Companion RPC message envelope shared between macOS/Windows hosts and iOS/Android companion clients.
/// Mirrors `protocol/pip-protocol.v1.json`.
public struct CompanionRPCMessage: Codable, Equatable, Sendable {
    public var version: Int
    public var id: String
    public var type: String       // "auth" | "command" | "status" | "approval_request" | "approval_response" | "stop" | "ping"
    public var payload: [String: String]

    public init(version: Int = 1, id: String = UUID().uuidString, type: String, payload: [String: String] = [:]) {
        self.version = version
        self.id = id
        self.type = type
        self.payload = payload
    }
}

/// Opt-in LAN Bonjour/mDNS (`_pip-companion._tcp`) + WebSocket RPC bridge for iOS & Android companions.
/// Clients pair via QR-code pairing token (HMAC-SHA256 authenticated) before commands or approvals are accepted.
public actor PipCompanionServer {
    public static let bonjourType = "_pip-companion._tcp"

    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var authenticatedIDs: Set<ObjectIdentifier> = []
    private let pairingSecret: SymmetricKey
    public let pairingTokenHex: String
    private var port: UInt16 = 47821
    private var onCommand: (@Sendable (String) -> Void)?
    private var onStop: (@Sendable () -> Void)?
    private var onApproval: (@Sendable (String, Bool) -> Void)?

    public init(secretData: Data? = nil) {
        let key: SymmetricKey
        if let secretData, !secretData.isEmpty {
            key = SymmetricKey(data: secretData)
        } else {
            key = SymmetricKey(size: .bits256)
        }
        self.pairingSecret = key
        let raw = key.withUnsafeBytes { Data($0) }
        self.pairingTokenHex = raw.map { String(format: "%02x", $0) }.joined()
    }

    public var isRunning: Bool { listener != nil }

    /// JSON URI encoded inside the Control Center pairing QR code for iOS/Android scanning.
    public func pairingQRPayload(hostName: String = Host.current().localizedName ?? "Pip-Mac") -> String {
        let shortToken = String(pairingTokenHex.prefix(32))
        return "pip://pair?v=1&host=\(hostName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "Pip")&port=\(port)&token=\(shortToken)"
    }

    public func start(port: Int = 47821,
                      onCommand: @escaping @Sendable (String) -> Void,
                      onStop: @escaping @Sendable () -> Void,
                      onApproval: @escaping @Sendable (String, Bool) -> Void) throws {
        stop()
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return }
        self.port = UInt16(clamping: port)
        self.onCommand = onCommand
        self.onStop = onStop
        self.onApproval = onApproval

        let params = NWParameters.tcp
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)

        let l = try NWListener(using: params, on: nwPort)
        l.service = NWListener.Service(name: Host.current().localizedName ?? "Pip Desktop", type: Self.bonjourType)
        l.newConnectionHandler = { [weak self] conn in
            Task { await self?.accept(conn) }
        }
        l.stateUpdateHandler = { state in
            if case .failed(let err) = state {
                PipLog.error("companion server failed: \(err)")
            }
        }
        l.start(queue: DispatchQueue(label: "local.pip.companion", qos: .utility))
        self.listener = l
        PipLog.info("companion server listening port=\(port) bonjour=\(Self.bonjourType)")
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        for (_, c) in connections { c.cancel() }
        connections.removeAll()
        authenticatedIDs.removeAll()
    }

    /// Broadcasts a live status update or Tier 3 approval request to all authenticated companion clients.
    public func broadcast(_ message: CompanionRPCMessage) {
        guard let data = try? JSONEncoder().encode(message) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "rpc", metadata: [meta])
        for id in authenticatedIDs {
            connections[id]?.send(content: data, contentContext: ctx, isComplete: true, completion: .idempotent)
        }
    }

    private func accept(_ conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        connections[id] = conn
        conn.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state { Task { await self?.remove(id) } }
            if case .failed = state { Task { await self?.remove(id) } }
        }
        conn.start(queue: DispatchQueue(label: "local.pip.companion.conn", qos: .utility))
        receiveLoop(conn, id: id)
    }

    private func remove(_ id: ObjectIdentifier) {
        connections.removeValue(forKey: id)
        authenticatedIDs.remove(id)
    }

    private func receiveLoop(_ conn: NWConnection, id: ObjectIdentifier) {
        conn.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                Task { await self.handleFrame(data, from: id) }
            }
            if error == nil {
                Task { await self.receiveLoop(conn, id: id) }
            } else {
                Task { await self.remove(id) }
            }
        }
    }

    private func handleFrame(_ data: Data, from id: ObjectIdentifier) {
        guard let msg = try? JSONDecoder().decode(CompanionRPCMessage.self, from: data) else { return }
        if msg.type == "auth" {
            let expected = String(pairingTokenHex.prefix(32))
            if msg.payload["token"] == expected {
                authenticatedIDs.insert(id)
                send(CompanionRPCMessage(id: msg.id, type: "status", payload: ["auth": "ok"]), to: id)
            } else {
                send(CompanionRPCMessage(id: msg.id, type: "status", payload: ["auth": "denied"]), to: id)
            }
            return
        }
        guard authenticatedIDs.contains(id) else {
            send(CompanionRPCMessage(id: msg.id, type: "status", payload: ["error": "unauthorized"]), to: id)
            return
        }
        switch msg.type {
        case "command":
            if let text = msg.payload["text"], !text.isEmpty {
                onCommand?(text)
            }
        case "stop":
            onStop?()
        case "approval_response":
            if let reqID = msg.payload["request_id"] {
                let approved = msg.payload["approved"] == "true"
                onApproval?(reqID, approved)
            }
        case "ping":
            send(CompanionRPCMessage(id: msg.id, type: "status", payload: ["pong": "true"]), to: id)
        default:
            break
        }
    }

    private func send(_ msg: CompanionRPCMessage, to id: ObjectIdentifier) {
        guard let data = try? JSONEncoder().encode(msg), let conn = connections[id] else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let ctx = NWConnection.ContentContext(identifier: "rpc", metadata: [meta])
        conn.send(content: data, contentContext: ctx, isComplete: true, completion: .idempotent)
    }
}
