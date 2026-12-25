import AppKit

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let environment = ProcessInfo.processInfo.environment
let prompt = CommandLine.arguments.dropFirst().joined(separator: " ")
let confirmation = environment["SSH_ASKPASS_PROMPT"] == "confirm" || prompt.contains("yes/no")
let question = prompt.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
if !confirmation, let base = environment["SSH_TUNNEL_PIPE"],
   question.hasSuffix("'s password:") || question == "password:" || question.hasSuffix(") password:") {
    let path = base + ".\(getppid())"
    for _ in 0..<10 {
        if !FileManager.default.fileExists(atPath: base) { break }
        usleep(10_000)
    }
    let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
    if fd >= 0 {
        defer { close(fd) }
        var info = stat()
        if fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFIFO,
           info.st_uid == getuid(), unlink(path) == 0 {
            var bytes = [UInt8](repeating: 0, count: 65536)
            let count = read(fd, &bytes, bytes.count)
            if count > 0 {
                FileHandle.standardOutput.write(Data(bytes.prefix(count)) + Data([10]))
                exit(0)
            }
        }
    }
}
let alert = NSAlert()
alert.messageText = "SSH · " + (environment["SSH_TUNNEL_NAME"] ?? "身份验证")
alert.informativeText = prompt
let password = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 25))
if !confirmation {
    alert.accessoryView = password
    alert.window.initialFirstResponder = password
}
alert.addButton(withTitle: confirmation ? "确认并继续" : "确定")
alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
let parent = getppid()
let timer = Timer(timeInterval: 0.5, repeats: true) { _ in
    if getppid() != parent || getppid() == 1 { exit(1) }
}
RunLoop.main.add(timer, forMode: .modalPanel)
app.activate(ignoringOtherApps: true)
guard alert.runModal() == .alertFirstButtonReturn else { exit(1) }
print(confirmation ? "yes" : password.stringValue)
