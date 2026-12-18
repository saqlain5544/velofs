import Foundation

public struct CustomActionContext: Sendable, Equatable {
    public let focusedFile: URL?
    public let selectedFiles: [URL]
    public let currentDirectory: URL
    public let oppositePaneDirectory: URL?

    public init(
        focusedFile: URL? = nil,
        selectedFiles: [URL] = [],
        currentDirectory: URL,
        oppositePaneDirectory: URL? = nil
    ) {
        self.focusedFile = focusedFile
        self.selectedFiles = selectedFiles
        self.currentDirectory = currentDirectory
        self.oppositePaneDirectory = oppositePaneDirectory
    }
}

public struct CustomActionOutput: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let executablePath: String
    public let resolvedArguments: [String]
}

public enum CustomActionError: Error, Sendable, LocalizedError {
    case emptyCommand
    case executableNotFound(String)
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyCommand:
            return "Custom action command is empty."
        case .executableNotFound(let cmd):
            return "Executable not found or not executable: \(cmd)"
        case .launchFailed(let msg):
            return "Failed to launch custom action: \(msg)"
        }
    }
}

/// Executes user-defined actions directly via `Foundation.Process` argv arrays.
/// Never invokes `/bin/sh -c` or any shell string interpolation.
public enum CustomActionRunner {

    public static func resolveArguments(
        _ templates: [String],
        context: CustomActionContext
    ) -> [String] {
        let singleFile = context.focusedFile?.path ?? context.selectedFiles.first?.path ?? ""
        let dirPath = context.currentDirectory.path
        let pane2DirPath = context.oppositePaneDirectory?.path ?? ""
        let allFiles = context.selectedFiles.isEmpty
            ? (context.focusedFile.map { [$0.path] } ?? [])
            : context.selectedFiles.map(\.path)

        var resolved: [String] = []
        resolved.reserveCapacity(templates.count + allFiles.count)

        for token in templates {
            if token == "$FILES" {
                resolved.append(contentsOf: allFiles)
                continue
            }
            resolved.append(expandSinglePass(
                token,
                file: singleFile,
                dir: dirPath,
                pane2Dir: pane2DirPath
            ))
        }
        return resolved
    }

    private static func expandSinglePass(
        _ token: String,
        file: String,
        dir: String,
        pane2Dir: String
    ) -> String {
        var out = ""
        out.reserveCapacity(token.count)
        var idx = token.startIndex
        while idx < token.endIndex {
            let rem = token[idx...]
            if rem.hasPrefix("$PANE2_DIR") {
                out.append(pane2Dir)
                idx = token.index(idx, offsetBy: "$PANE2_DIR".count)
            } else if rem.hasPrefix("$FILE") {
                out.append(file)
                idx = token.index(idx, offsetBy: "$FILE".count)
            } else if rem.hasPrefix("$DIR") {
                out.append(dir)
                idx = token.index(idx, offsetBy: "$DIR".count)
            } else {
                out.append(token[idx])
                idx = token.index(after: idx)
            }
        }
        return out
    }

    public static func resolveExecutableURL(for command: String) throws -> URL {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CustomActionError.emptyCommand
        }

        let fm = FileManager.default
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("./") || trimmed.hasPrefix("../") || trimmed.hasPrefix("~") {
            let expanded = (trimmed as NSString).expandingTildeInPath
            if fm.isExecutableFile(atPath: expanded) {
                return URL(fileURLWithPath: expanded)
            }
            throw CustomActionError.executableNotFound(expanded)
        }

        let pathEnv = ProcessInfo.processInfo.environment["PATH"]
            ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        for dir in pathEnv.split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(dir), isDirectory: true)
                .appendingPathComponent(trimmed, isDirectory: false).path
            if fm.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        throw CustomActionError.executableNotFound(trimmed)
    }

    public static func run(
        rule: CustomActionRule,
        context: CustomActionContext
    ) async throws -> CustomActionOutput {
        let exeURL = try resolveExecutableURL(for: rule.command)
        let args = resolveArguments(rule.arguments, context: context)
        let cwd = context.currentDirectory

        return try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = exeURL
            process.arguments = args
            process.currentDirectoryURL = cwd

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            do {
                try process.run()
            } catch {
                throw CustomActionError.launchFailed(error.localizedDescription)
            }

            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            let stdoutStr = String(decoding: outData, as: UTF8.self)
            let stderrStr = String(decoding: errData, as: UTF8.self)

            return CustomActionOutput(
                exitCode: process.terminationStatus,
                stdout: stdoutStr,
                stderr: stderrStr,
                executablePath: exeURL.path,
                resolvedArguments: args
            )
        }.value
    }
}
