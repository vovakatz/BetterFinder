import Foundation

struct ProcessResult: Sendable {
    let stdout: String
    let stderr: String
    let exitCode: Int32
}

/// Runs command-line tools in the background.
nonisolated enum ProcessRunner {
    /// `exitCode` is -1 if the tool couldn't be started, and `stderr` says why.
    ///
    /// A tool that runs others needs `toolPath` from `LoginShell` to find them.
    static func run(
        _ path: String,
        arguments: [String],
        currentDirectory: URL? = nil,
        toolPath: String? = nil
    ) async -> ProcessResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runBlocking(
                    path, arguments: arguments, currentDirectory: currentDirectory, toolPath: toolPath
                ))
            }
        }
    }

    private static func runBlocking(
        _ path: String, arguments: [String], currentDirectory: URL?, toolPath: String?
    ) -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        if let toolPath {
            process.environment = ProcessInfo.processInfo.environment.merging(["PATH": toolPath]) { $1 }
        }
        if let currentDirectory {
            // `Process` throws an Objective-C exception, which Swift can't
            // catch, when given a non-file URL such as network://.
            guard currentDirectory.isFileURL else {
                return ProcessResult(stdout: "", stderr: "Not a local folder.", exitCode: -1)
            }
            process.currentDirectoryURL = currentDirectory
        }
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            return ProcessResult(stdout: "", stderr: error.localizedDescription, exitCode: -1)
        }

        // Read both pipes before waiting. A pipe holds about 64 KB, and once
        // it's full the tool stops until someone reads it.
        let errorOutput = Output()
        let group = DispatchGroup()
        group.enter()
        Thread.detachNewThread { [group] in
            errorOutput.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        let output = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        process.waitUntilExit()

        return ProcessResult(
            stdout: String(decoding: output, as: UTF8.self),
            stderr: String(decoding: errorOutput.data, as: UTF8.self),
            exitCode: process.terminationStatus
        )
    }

    /// Written by one thread, then read by another after `group.wait()`.
    private final class Output: @unchecked Sendable {
        var data = Data()
    }
}
