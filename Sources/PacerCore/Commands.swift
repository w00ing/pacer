import Foundation
import Synchronization

public enum ExecutableLocator {
    public static func find(_ name: String, environment: [String: String]) -> URL? {
        let home = environment["HOME"] ?? NSHomeDirectory()
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let extra = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin",
                     "\(home)/.opencode/bin", "\(home)/.bun/bin", "\(home)/.npm-global/bin"]
        for dir in path + extra {
            let url = URL(filePath: dir).appending(component: name)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }
}

public protocol CommandRunner: Sendable {
    func run(_ executable: URL, _ arguments: [String], environment: [String: String],
             timeout: TimeInterval) async throws -> CommandResult
}

public struct CommandResult: Sendable {
    public var exitCode: Int32
    public var stdout: Data
    public var stderr: Data
    public init(exitCode: Int32, stdout: Data, stderr: Data) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

enum LineAction {
    case ignore, send(Data), finish(Data)
}

protocol CommandDialogue: Sendable {
    var opening: Data { get }
    mutating func receive(_ line: Data) throws -> LineAction
}

protocol InteractiveCommandRunner: CommandRunner {
    func run(_ executable: URL, _ arguments: [String], environment: [String: String],
             timeout: TimeInterval, dialogue: (any CommandDialogue)?) async throws -> CommandResult
}

public struct ProcessCommandRunner: InteractiveCommandRunner {
    public init() {}

    public func run(_ executable: URL, _ arguments: [String], environment: [String: String],
                    timeout: TimeInterval) async throws -> CommandResult {
        try await run(executable, arguments, environment: environment, timeout: timeout, dialogue: nil)
    }

    func run(_ executable: URL, _ arguments: [String], environment: [String: String], timeout: TimeInterval,
             dialogue: (any CommandDialogue)?) async throws -> CommandResult {
        let cancelled = Mutex(false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result {
                        try Self.execute(executable, arguments, environment, timeout, dialogue, cancelled)
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    private static func spawn(_ executable: URL, _ arguments: [String], _ environment: [String: String],
                              _ input: Pipe?, _ output: [Pipe]) throws -> pid_t {
        func check(_ code: Int32) throws {
            if code != 0 { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        }
        var attr: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        try check(posix_spawnattr_init(&attr))
        defer { posix_spawnattr_destroy(&attr) }
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)))
        try check(posix_spawnattr_setpgroup(&attr, 0))
        if let input {
            try check(posix_spawn_file_actions_adddup2(&actions, input.fileHandleForReading.fileDescriptor, STDIN_FILENO))
        } else {
            try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        }
        for (index, pipe) in output.enumerated() {
            try check(posix_spawn_file_actions_adddup2(&actions, pipe.fileHandleForWriting.fileDescriptor, Int32(index + 1)))
        }
        let path = executable.path
        var argv = ([path] + arguments).map { strdup($0) } + [nil]
        var envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }
        var pid: pid_t = 0
        try check(posix_spawn(&pid, path, &actions, &attr, &argv, &envp))
        return pid
    }

    private static func terminate(_ pid: pid_t) {
        kill(-pid, SIGTERM)
        let deadline = DispatchTime.now() + 0.5
        var status: Int32 = 0
        var reaped = false
        while DispatchTime.now() < deadline {
            if !reaped { reaped = waitpid(pid, &status, WNOHANG) == pid }
            if reaped && kill(-pid, 0) == -1 { return }
            usleep(10_000)
        }
        kill(-pid, SIGKILL)
        if !reaped { while waitpid(pid, &status, 0) == -1 && errno == EINTR {} }
    }

    private static func execute(_ executable: URL, _ arguments: [String], _ environment: [String: String],
                                _ timeout: TimeInterval, _ conversation: (any CommandDialogue)?,
                                _ cancelled: borrowing Mutex<Bool>) throws -> CommandResult {
        if cancelled.withLock({ $0 }) { throw CancellationError() }
        var dialogue = conversation
        let pipes = [Pipe(), Pipe()]
        let stdin = dialogue == nil ? nil : Pipe()
        let deadline = DispatchTime.now() + timeout
        let pid = try spawn(executable, arguments, environment, stdin, pipes)
        let input = stdin?.fileHandleForWriting
        var exited = false
        defer {
            try? input?.close()
            if !exited { terminate(pid) }
            for pipe in pipes { try? pipe.fileHandleForReading.close() }
        }
        try stdin?.fileHandleForReading.close()
        for pipe in pipes { try pipe.fileHandleForWriting.close() }
        if let input, let dialogue {
            _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
            try input.write(contentsOf: dialogue.opening)
        }
        var fds = pipes.map { pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        var buffers = [Data(), Data()]
        var chunk = [UInt8](repeating: 0, count: 16384)
        var status: Int32 = 0
        while DispatchTime.now() < deadline {
            if cancelled.withLock({ $0 }) { throw CancellationError() }
            if !exited { exited = waitpid(pid, &status, WNOHANG) == pid }
            // After exit, consume buffered output but never wait for descendants to close their pipes.
            let ready = poll(&fds, 2, exited ? 0 : 20)
            if ready == 0, exited {
                if dialogue != nil { throw ProviderError.badResponse("Command exited before replying.") }
                let code = status & 127 == 0 ? status >> 8 : 128 + (status & 127)
                return CommandResult(exitCode: code, stdout: buffers[0], stderr: buffers[1])
            }
            guard ready > 0 else { continue }
            for i in fds.indices where fds[i].revents != 0 {
                let count = read(fds[i].fd, &chunk, chunk.count)
                guard count > 0 else { fds[i].fd = -1; continue }
                buffers[i].append(contentsOf: chunk.prefix(count))
                guard buffers[i].count <= 8_388_608 else { throw ProviderError.badResponse("Command output too large.") }
                if i == 0, let input {
                    while let end = buffers[0].firstIndex(of: 10) {
                        let line = Data(buffers[0][..<end])
                        buffers[0].removeSubrange(...end)
                        switch try dialogue?.receive(line) {
                        case .send(let message): try input.write(contentsOf: message)
                        case .finish(let reply): return CommandResult(exitCode: 0, stdout: reply, stderr: Data())
                        case .ignore, nil: continue
                        }
                    }
                }
            }
        }
        throw ProviderError.network("Command timed out. Try again.")
    }
}
