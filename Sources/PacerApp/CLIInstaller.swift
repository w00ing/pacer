import Foundation

/// Installs the bundled `pacer` CLI as a symlink at `~/.local/bin/pacer`.
enum CLIInstaller {
    enum State: Equatable {
        case notInstalled
        /// The symlink points at this app's CLI.
        case installed
        /// A symlink exists but points somewhere else (e.g. another copy of Pacer).
        case linkedElsewhere(String)
        /// A regular file is in the way; we never overwrite it.
        case blockedByFile
    }

    enum InstallError: LocalizedError {
        case missingBundledCLI
        case blockedByFile(String)

        var errorDescription: String? {
            switch self {
            case .missingBundledCLI:
                "The command line tool is missing from this copy of Pacer."
            case .blockedByFile(let path):
                "\(path) already exists and is not a symlink. Remove it first."
            }
        }
    }

    static var linkURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".local/bin/pacer", directoryHint: .notDirectory)
    }

    static var bundledCLI: URL {
        Bundle.main.bundleURL.appending(path: "Contents/MacOS/pacer", directoryHint: .notDirectory)
    }

    static var displayPath: String { "~/.local/bin/pacer" }

    static func state() -> State {
        let fileManager = FileManager.default
        let linkPath = linkURL.path(percentEncoded: false)
        if let destination = try? fileManager.destinationOfSymbolicLink(atPath: linkPath) {
            let resolved = URL(fileURLWithPath: destination, relativeTo: linkURL.deletingLastPathComponent())
                .standardizedFileURL.path(percentEncoded: false)
            let bundled = bundledCLI.standardizedFileURL.path(percentEncoded: false)
            return resolved == bundled ? .installed : .linkedElsewhere(destination)
        }
        return fileManager.fileExists(atPath: linkPath) ? .blockedByFile : .notInstalled
    }

    /// Creates `~/.local/bin` if needed and (re)points the symlink at this app's CLI.
    @discardableResult
    static func install() throws -> URL {
        let fileManager = FileManager.default
        let bundledPath = bundledCLI.path(percentEncoded: false)
        guard fileManager.isExecutableFile(atPath: bundledPath) else {
            throw InstallError.missingBundledCLI
        }
        switch state() {
        case .installed:
            return linkURL
        case .blockedByFile:
            throw InstallError.blockedByFile(displayPath)
        case .linkedElsewhere:
            // Only our own kind of entry (a symlink) is replaced.
            try fileManager.removeItem(at: linkURL)
        case .notInstalled:
            break
        }
        try fileManager.createDirectory(at: linkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createSymbolicLink(atPath: linkURL.path(percentEncoded: false), withDestinationPath: bundledPath)
        return linkURL
    }
}
