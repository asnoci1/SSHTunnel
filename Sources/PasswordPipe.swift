import Foundation

// One reader, inside the session's private directory. Only the pipe path goes to ssh.
final class PasswordPipe {
    private(set) var path: String
    private let descriptor: Int32

    init(path: String, password: String) throws {
        self.path = path
        guard mkfifo(path, 0o600) == 0 else { throw POSIXError(.EIO) }
        descriptor = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            unlink(path)
            throw POSIXError(.EIO)
        }
        let data = Data(password.utf8)
        let fd = descriptor
        let count = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard count == data.count else { throw POSIXError(.EMSGSIZE) }
    }

    func assign(to pid: Int32) -> Bool {
        let assigned = path + ".\(pid)"
        guard rename(path, assigned) == 0 else { return false }
        path = assigned
        return true
    }

    deinit {
        close(descriptor)
        unlink(path)
    }
}
