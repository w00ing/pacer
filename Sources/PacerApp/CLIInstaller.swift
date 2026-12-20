import Foundation

/// Installs the bundled `pacer` CLI as a symlink at `~/.local/bin/pacer`.
enum CLIInstaller {
    enum State: Equatable {
        case notInstalled
        /// The symlink points at this app's CLI.
        case installed
        /// A symlink exists but points somewhere else (e.g. another copy of Pacer). Replacing it needs the user's OK.
        case linkedElsewhere(String)
        /// A regular file is in the way; we never overwrite it.
        case blockedByFile
    }

    enum InstallError: LocalizedError {
        case missingBundledCLI
        case blockedByFile(String)
        /// The link points somewhere else and the user has not confirmed replacing it.
        case linkedElsewhere(String)
        /// The link changed between the confirmation and the replacement.
        case changed(String)

        var errorDescription: String? {
            switch self {
            case .missingBundledCLI:
                "The command line tool is missing from this copy of Pacer."
            case .blockedByFile(let path):
                "\(path) already exists and is not a symlink. Remove it first."
            case .linkedElsewhere(let destination):
                "\(CLIInstaller.displayPath) points to \(destination)."
            case .changed(let path):
                "\(path) changed in the meantime. Nothing was replaced; check it and try again."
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

    /// Creates `~/.local/bin` if needed and points the symlink at this app's CLI.
    ///
    /// - Parameter replacing: the destination of an existing symlink the user agreed to replace. A link that points
    ///   anywhere else (including a link that changed after the user confirmed) is left alone.
    @discardableResult
    static func install(replacing confirmedDestination: String? = nil) throws -> URL {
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
        case .linkedElsewhere(let destination):
            guard let confirmedDestination else {
                throw InstallError.linkedElsewhere(destination)
            }
            try removeLink(expectedDestination: confirmedDestination)
        case .notInstalled:
            break
        }
        try fileManager.createDirectory(at: linkURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createSymbolicLink(atPath: linkURL.path(percentEncoded: false), withDestinationPath: bundledPath)
        return linkURL
    }

    /// Removes the link only if it is still a symlink to `expectedDestination`, checked right before removal.
    private static func removeLink(expectedDestination: String) throws {
        let fileManager = FileManager.default
        let linkPath = linkURL.path(percentEncoded: false)
        let attributes = try? fileManager.attributesOfItem(atPath: linkPath)
        guard attributes?[.type] as? FileAttributeType == .typeSymbolicLink,
              (try? fileManager.destinationOfSymbolicLink(atPath: linkPath)) == expectedDestination
        else {
            throw InstallError.changed(displayPath)
        }
        // removeItem on a symlink removes the link itself, never its target.
        try fileManager.removeItem(atPath: linkPath)
    }
}
