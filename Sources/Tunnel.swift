import Foundation

struct ForwardRule: Identifiable, Codable, Equatable {
    var id = UUID()
    var listenPort = ""
    var targetPort = ""
    var note: String?

    var noteText: String {
        get { note ?? "" }
        set { note = newValue.isEmpty ? nil : newValue }
    }

    var arguments: [String] {
        ["-L", "127.0.0.1:\(listenPort):127.0.0.1:\(targetPort)"]
    }
}

struct Tunnel: Identifiable, Codable, Equatable {
    var id = UUID()
    var name = ""
    var host = ""
    var user = ""
    var sshPort = ""
    var rules = [ForwardRule()]

    init() {}

    private enum Legacy: String, CodingKey { case listenPort, targetPort }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        host = try values.decode(String.self, forKey: .host)
        user = try values.decode(String.self, forKey: .user)
        sshPort = try values.decode(String.self, forKey: .sshPort)
        if let saved = try values.decodeIfPresent([ForwardRule].self, forKey: .rules) {
            rules = saved
        } else {
            let old = try decoder.container(keyedBy: Legacy.self)
            rules = [try ForwardRule(listenPort: old.decode(String.self, forKey: .listenPort),
                                     targetPort: old.decode(String.self, forKey: .targetPort))]
        }
    }

    var destination: String { user.isEmpty ? host : "\(user)@\(host)" }
    var serverLabel: String { sshPort.isEmpty ? destination : "\(destination):\(sshPort)" }
    var ports: String { rules.map(\.listenPort).joined(separator: "、") }

    func normalized() -> Tunnel {
        var copy = self
        copy.name = name.trimmed
        copy.host = host.trimmed.withoutBrackets
        copy.user = user.trimmed
        copy.sshPort = sshPort.trimmed
        for index in copy.rules.indices {
            let rule = rules[index]
            copy.rules[index].noteText = rule.noteText.trimmed
            copy.rules[index].listenPort = rule.listenPort.trimmed
            copy.rules[index].targetPort = rule.targetPort.trimmed
        }
        return copy
    }

    var validationIssue: String? {
        guard !name.isEmpty else { return "请输入隧道名称。" }
        guard Self.validHost(host) else { return "请输入有效的 SSH 主机地址或配置别名。" }
        guard user.isEmpty || (!user.hasPrefix("-") && user.range(of: #"^[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil) else {
            return "SSH 用户名可使用英文字母、数字、下划线、点和连字符。"
        }
        guard sshPort.isEmpty || Self.validPort(sshPort) else { return "SSH 端口必须在 1 到 65535 之间。" }
        guard !rules.isEmpty else { return "请添加转发规则。" }
        var listeners = Set<Int>()
        for (index, rule) in rules.enumerated() {
            let prefix = "第 \(index + 1) 条规则："
            guard Self.validPort(rule.listenPort), let port = Int(rule.listenPort) else {
                return prefix + "本地端口必须在 1 到 65535 之间。"
            }
            guard listeners.insert(port).inserted else {
                return prefix + "本地端口 \(port) 重复。"
            }
            guard Self.validPort(rule.targetPort) else { return prefix + "目标端口必须在 1 到 65535 之间。" }
        }
        return nil
    }

    func connectionArguments(socket: String) -> [String] {
        var arguments = [
            "-N", "-T", "-n", "-M", "-S", socket,
            "-o", "ControlPersist=no",
            "-o", "ClearAllForwardings=yes",
            "-o", "ForkAfterAuthentication=no",
            "-o", "PermitLocalCommand=no",
            "-o", "RemoteCommand=none",
            "-o", "RequestTTY=no",
            "-o", "StrictHostKeyChecking=ask",
            "-o", "BatchMode=no",
            "-o", "PubkeyAuthentication=no",
            "-o", "PasswordAuthentication=yes",
            "-o", "PreferredAuthentications=password",
            "-o", "NumberOfPasswordPrompts=1",
            "-o", "ConnectTimeout=15",
            "-o", "ServerAliveInterval=20",
            "-o", "ServerAliveCountMax=3"
        ]
        if !sshPort.isEmpty { arguments += ["-p", sshPort] }
        if !user.isEmpty { arguments += ["-l", user] }
        return arguments + ["--", host]
    }

    private static func validPort(_ value: String) -> Bool {
        value.range(of: #"^[0-9]{1,5}$"#, options: .regularExpression) != nil
            && (1...65535).contains(Int(value) ?? 0)
    }

    private static func validHost(_ value: String) -> Bool {
        if value.contains(":") {
            var address = in6_addr()
            let parts = value.split(separator: "%", omittingEmptySubsequences: false)
            guard parts.count <= 2, let addressText = parts.first,
                  inet_pton(AF_INET6, String(addressText), &address) == 1 else { return false }
            return parts.count == 1 || parts[1].range(of: #"^[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil
        }
        return !value.hasPrefix("-")
            && value.range(of: #"^[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }

    var withoutBrackets: String {
        hasPrefix("[") && hasSuffix("]") ? String(dropFirst().dropLast()) : self
    }
}
