import Darwin
import Foundation
import SwiftUI

enum ConnectionState: Equatable {
    case idle, connecting, connected, stopping, failed

    var title: String {
        switch self {
        case .idle: return "未连接"
        case .connecting: return "正在连接"
        case .connected: return "运行中"
        case .stopping: return "正在断开"
        case .failed: return "连接失败"
        }
    }

    var active: Bool { self == .connecting || self == .connected || self == .stopping }
}

struct ConnectionStatus {
    var state = ConnectionState.idle
    var testPassed = false
    var log = ""

    mutating func append(_ message: String) {
        log = String((log + message).suffix(24_000))
    }
}

@MainActor
final class TunnelController: ObservableObject {
    @Published private var saved: [SavedConnection]?
    private var entries: [SavedConnection] = []
    var tunnels: [Tunnel] { entries.map(\.tunnel) }

    func password(for id: UUID) -> String {
        entries.first { $0.tunnel.id == id }?.password ?? ""
    }
    @Published private(set) var statuses: [UUID: ConnectionStatus] = [:]
    @Published var storageError: String?

    private let store: ProjectStore
    private let askpass: URL
    private var socketDirectory: URL?
    private var sessions: [UUID: Session] = [:]
    private var storageReadable = true
    private let storageKey = "saved-tunnels-v1"

    private final class Session {
        let tunnel: Tunnel
        let process: Process
        let socket: URL
        var passwordPipe: PasswordPipe?
        var timer: Timer?
        var forward: Process?
        var activeRules = Set<UUID>()
        var discard = false
        var testing = false
        var testPassed = false
        var stopping = false
        var forwardFailed = false

        init(tunnel: Tunnel, process: Process, socket: URL) {
            self.tunnel = tunnel
            self.process = process
            self.socket = socket
        }
    }

    init(store: ProjectStore = ProjectStore(),
         defaults: UserDefaults = .standard,
         askpass: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ssh-askpass")) {
        self.store = store
        self.askpass = askpass
        do {
            saved = try store.load()
            if let saved {
                entries = saved
            } else if let data = defaults.data(forKey: storageKey) {
                let legacy = try JSONDecoder().decode([Tunnel].self, from: data)
                entries = legacy.map { SavedConnection(tunnel: $0, password: "") }
            }
        } catch {
            storageReadable = false
            storageError = "无法读取连接配置。\(error.localizedDescription)"
        }
    }

    private func persist(_ updated: [SavedConnection]) throws {
        try store.write(updated, replacing: saved)
        entries = updated
        saved = updated
    }

    func save(_ tunnel: Tunnel, password: String) throws {
        guard storageReadable else { throw POSIXError(.EINVAL) }
        guard !status(tunnel.id).state.active else { throw POSIXError(.EBUSY) }
        var updated = entries
        let entry = SavedConnection(tunnel: tunnel, password: password)
        if let index = updated.firstIndex(where: { $0.tunnel.id == tunnel.id }) {
            updated[index] = entry
        } else {
            updated.append(entry)
        }
        try persist(updated)
        statuses[tunnel.id] = nil
    }

    func delete(_ id: UUID) -> Bool {
        guard storageReadable, !status(id).state.active else { return false }
        do {
            try persist(entries.filter { $0.tunnel.id != id })
            statuses[id] = nil
            return true
        } catch {
            storageError = error.localizedDescription
            return false
        }
    }

    func status(_ id: UUID) -> ConnectionStatus { statuses[id] ?? ConnectionStatus() }

    func discardTest(_ id: UUID) {
        if let session = sessions[id] {
            session.discard = true
            stop(id)
            return
        }
        statuses[id] = nil
    }

    func start(_ tunnel: Tunnel, testing: Bool = false, password: String? = nil) {
        guard sessions[tunnel.id] == nil else { return }
        statuses[tunnel.id] = ConnectionStatus(state: .connecting, log: "正在连接 \(tunnel.serverLabel)…\n")
        if let message = tunnel.validationIssue {
            fail(tunnel.id, message)
            return
        }
        do {
            let secret = password ?? self.password(for: tunnel.id)
            guard !secret.isEmpty else {
                fail(tunnel.id, testing ? "请输入 SSH 密码。" : "请点击「编辑」，填写 SSH 密码并保存。")
                return
            }
            let socket = try directory().appendingPathComponent(tunnel.id.uuidString.prefix(16) + ".sock")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = tunnel.connectionArguments(socket: socket.path)
            var environment = ProcessInfo.processInfo.environment
            environment["SSH_ASKPASS"] = askpass.path
            environment["SSH_ASKPASS_REQUIRE"] = "force"
            environment["SSH_TUNNEL_NAME"] = tunnel.name
            let session = Session(tunnel: tunnel, process: process, socket: socket)
            let pipe = try PasswordPipe(path: socket.path + ".password", password: secret)
            session.passwordPipe = pipe
            environment["SSH_TUNNEL_PIPE"] = pipe.path
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice

            session.testing = testing
            sessions[tunnel.id] = session
            try launch(process, for: session) { [weak self] session, code in
                self?.finished(session, code: code)
            }
            if let pipe = session.passwordPipe {
                // A ProxyJump child must never consume the destination password.
                if !pipe.assign(to: process.processIdentifier) {
                    session.passwordPipe = nil
                }
            }
            let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self, weak session] _ in
                MainActor.assumeIsolated { [weak self, weak session] in
                    guard let self, let session else { return }
                    self.openForwardIfReady(session)
                }
            }
            session.timer = timer
            RunLoop.main.add(timer, forMode: .common)
            RunLoop.main.add(timer, forMode: .eventTracking)
        } catch {
            sessions[tunnel.id] = nil
            fail(tunnel.id, error.localizedDescription)
        }
    }

    func stop(_ id: UUID) {
        guard let session = sessions[id], !session.stopping else { return }
        session.stopping = true
        session.timer?.invalidate()
        update(id, state: .stopping, message: "正在断开…\n")
        terminate(session)
    }

    func shutdown() {
        for session in sessions.values {
            session.timer?.invalidate()
            terminate(session)
        }
        if let socketDirectory { try? FileManager.default.removeItem(at: socketDirectory) }
    }

    private func terminate(_ session: Session) {
        if let forward = session.forward, forward.isRunning { forward.terminate() }
        if session.process.isRunning { session.process.terminate() }
    }

    private func directory() throws -> URL {
        if let socketDirectory { return socketDirectory }
        var path = Array("/tmp/sshtunnel.XXXXXXXX".utf8CString)
        guard let result = mkdtemp(&path) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let created = URL(fileURLWithPath: String(cString: result), isDirectory: true)
        socketDirectory = created
        return created
    }

    func activeRules(for id: UUID) -> Set<UUID> {
        sessions[id]?.activeRules ?? []
    }

    func canChangePorts(_ id: UUID) -> Bool {
        guard let session = sessions[id] else { return true }
        return status(id).state == .connected && session.forward == nil && !session.stopping
    }

    func setPort(_ ruleID: UUID, in tunnelID: UUID, enabled: Bool) {
        guard canChangePorts(tunnelID),
              var tunnel = tunnels.first(where: { $0.id == tunnelID }),
              let rule = tunnel.rules.first(where: { $0.id == ruleID }),
              activeRules(for: tunnelID).contains(ruleID) != enabled else { return }
        guard let session = sessions[tunnelID] else {
            tunnel.rules = [rule]
            start(tunnel)
            return
        }
        if !enabled && session.activeRules.count == 1 {
            stop(tunnelID)
        } else {
            changeForwarding(session, rules: [rule], enabled: enabled)
        }
    }

    private func openForwardIfReady(_ session: Session) {
        guard session.timer != nil, !session.stopping, session.process.isRunning,
              FileManager.default.fileExists(atPath: session.socket.path) else { return }
        session.timer?.invalidate()
        session.timer = nil
        session.passwordPipe = nil
        changeForwarding(session, rules: session.tunnel.rules, enabled: true)
    }

    private func changeForwarding(_ session: Session, rules: [ForwardRule], enabled: Bool) {
        let forward = Process()
        let id = session.tunnel.id
        let ports = rules.map(\.listenPort).joined(separator: "、")
        let operation = enabled ? "开启" : "停止"
        forward.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        forward.arguments = [
            "-F", "/dev/null", "-S", session.socket.path, "-O", enabled ? "forward" : "cancel",
            "-o", "ExitOnForwardFailure=yes"
        ] + rules.flatMap(\.arguments) + ["--", "localhost"]
        forward.standardInput = FileHandle.nullDevice
        forward.standardOutput = FileHandle.nullDevice
        session.forward = forward
        update(id, message: "正在\(operation)端口 \(ports)…\n")
        do {
            try launch(forward, for: session) { [weak self] session, code in
                guard let self, !session.stopping, session.process.isRunning else { return }
                session.forward = nil
                if code != 0 {
                    self.forwardFailed(session, message: "无法\(operation)端口 \(ports)（退出代码 \(code)）。")
                } else if session.testing {
                    session.testPassed = true
                    self.stop(id)
                } else {
                    if enabled {
                        session.activeRules.formUnion(rules.map(\.id))
                    } else {
                        session.activeRules.subtract(rules.map(\.id))
                    }
                    self.update(id, state: .connected, message: "已\(operation)端口 \(ports)\n")
                }
            }
        } catch {
            session.forward = nil
            forwardFailed(session, message: "无法\(operation)端口 \(ports)：\(error.localizedDescription)")
        }
    }

    private func forwardFailed(_ session: Session, message: String) {
        update(session.tunnel.id, message: message + "\n")
        guard session.activeRules.isEmpty else { return }
        session.forwardFailed = true
        terminate(session)
    }

    private func finished(_ session: Session, code: Int32) {
        let id = session.tunnel.id
        session.timer?.invalidate()
        if let forward = session.forward, forward.isRunning { forward.terminate() }
        try? FileManager.default.removeItem(at: session.socket)
        sessions[id] = nil
        if session.discard {
            statuses[id] = nil
        } else if session.testPassed {
            var result = status(id)
            result.testPassed = true
            result.state = .idle
            result.append("测试成功，SSH 登录和端口转发均已建立，测试连接已关闭。\n")
            statuses[id] = result
        } else if session.stopping {
            update(id, state: .idle, message: "隧道已断开。\n")
        } else if session.forwardFailed {
            update(id, state: .failed)
        } else {
            fail(id, "SSH 连接已结束（退出代码 \(code)）。")
        }
    }

    private func launch(_ process: Process, for session: Session,
                        completion: @escaping (Session, Int32) -> Void) throws {
        let pipe = Pipe()
        let reader = pipe.fileHandleForReading
        let console = DispatchQueue(label: "local.sshtunnel.stderr")
        process.standardError = pipe
        @Sendable func append(_ data: Data) {
            let message = String(decoding: data, as: UTF8.self)
            DispatchQueue.main.async { [weak self, weak session] in
                guard let self, let session, self.sessions[session.tunnel.id] === session else { return }
                self.update(session.tunnel.id, message: message)
            }
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: reader.fileDescriptor, queue: console)
        // OpenSSH may run a ProxyCommand that inherits stderr. Never block waiting for it.
        let flags = fcntl(reader.fileDescriptor, F_GETFL)
        if flags >= 0 { _ = fcntl(reader.fileDescriptor, F_SETFL, flags | O_NONBLOCK) }
        @Sendable func drain() {
            var buffer = [UInt8](repeating: 0, count: 4096)
            for _ in 0..<64 {
                let count = read(reader.fileDescriptor, &buffer, buffer.count)
                guard count > 0 else { break }
                append(Data(buffer.prefix(count)))
            }
        }
        source.setEventHandler {
            if source.data == 0 {
                source.cancel()
            } else {
                drain()
            }
        }
        process.terminationHandler = { process in
            console.async {
                source.cancel()
                drain()
                DispatchQueue.main.async { [weak self, weak session] in
                    guard let self, let session, self.sessions[session.tunnel.id] === session else { return }
                    completion(session, process.terminationStatus)
                }
            }
        }
        source.resume()
        do {
            try process.run()
        } catch {
            source.cancel()
            process.terminationHandler = nil
            throw error
        }
    }

    private func fail(_ id: UUID, _ message: String) {
        update(id, state: .failed, message: message + "\n")
    }

    private func update(_ id: UUID, state: ConnectionState? = nil, message: String = "") {
        var value = status(id)
        if let state { value.state = state }
        value.append(message)
        statuses[id] = value
    }
}
