@preconcurrency import Foundation
import AgentAudit
import CoreGraphics
import ImageIO


// MARK: - Vision Verification
extension AgentViewModel {
    /// Capture a screenshot of the frontmost window and return base64-encoded PNG data.
    /// Used by the vision loop to auto-verify UI actions.
    nonisolated static func captureVerificationScreenshot() async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let tempPath = NSTemporaryDirectory() + "agent_vision_\(UUID().uuidString).png"
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                process.arguments = ["-x", "-t", "png", tempPath]
                process.currentDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory())
                var env = ProcessInfo.processInfo.environment
                env["HOME"] = NSHomeDirectory()
                let extraPaths = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
                env["PATH"] = extraPaths + ":" + (env["PATH"] ?? "")
                process.environment = env
                do {
                    try process.run()
                    process.waitUntilExit()
                    guard process.terminationStatus == 0,
                          let data = try? Data(contentsOf: URL(fileURLWithPath: tempPath)) else
                    {
                        continuation.resume(returning: nil)
                        return
                    }
                    // Resize to 50% to save tokens
                    let resized = Self.resizeImageData(data, scale: 0.5)
                    let base64 = resized.base64EncodedString()
                    try? FileManager.default.removeItem(atPath: tempPath)
                    continuation.resume(returning: base64)
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Resize image data by a scale factor (e.g. 0.5 = 50%).
    nonisolated private static func resizeImageData(_ data: Data, scale: CGFloat) -> Data {
        guard scale < 1.0,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return data }
        let newW = Int(CGFloat(image.width) * scale)
        let newH = Int(CGFloat(image.height) * scale)
        guard newW > 0, newH > 0 else { return data }
        guard let ctx = CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return data }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        guard let resized = ctx.makeImage() else { return data }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, "public.png" as CFString, 1, nil) else { return data }
        CGImageDestinationAddImage(dest, resized, nil)
        CGImageDestinationFinalize(dest)
        return mutableData as Data
    }
}

// MARK: - Shell Execution Tools
extension AgentViewModel {

    /// Execute a command via UserService XPC with streaming output.
    /// Falls back to in-process execution when working directory is TCC-protected.
    func executeViaUserAgent(
        command: String,
        workingDirectory: String = "",
        silent: Bool = false
    ) async -> (status: Int32, output: String)
    {
        resetStreamCounters()
        userServiceActive = true
        userWasActive = true
        // The stream callbacks fire outside this task, where the task-local owner
        // is gone. A tab task (it logs the returned output itself) gets no live
        // stream, so its command output never lands in the main log.
        let streamsToMain = TabLogRouter.current == nil
        // Prepend cd to ensure shell runs in the right directory
        let dir = workingDirectory.isEmpty ? taskProjectFolder : workingDirectory
        let fullCommand = Self.prependWorkingDirectory(command, projectFolder: dir)

        // TCC-protected folders must run in-process (app has permissions, launch agent doesn't)
        let result: (status: Int32, output: String)
        if Self.isTCCProtectedPath(dir) || Self.needsTCCPermissions(command) {
            result = await Self.executeTCCStreaming(command: fullCommand, workingDirectory: dir) { [weak self] chunk in
                guard streamsToMain else { return }
                Task { @MainActor in self?.appendRawOutput(chunk) }
            }
        } else {
            // Per-call handler: one shared handler sent every concurrent command's
            // output (other tabs' included) to whichever task installed it last.
            var stream: (@MainActor @Sendable (String) -> Void)?
            if !silent, streamsToMain {
                stream = { [weak self] chunk in
                    guard let self else { return }
                    self.appendRawOutput(chunk)
                }
            }
            result = await userService.execute(command: fullCommand, workingDirectory: dir, onOutput: stream)
        }
        userServiceActive = false

        // Remember what was streamed live so handlers that log their return value
        // (ToolDispatch.handleNativeTool) don't print the same text a second time.
        lastStreamedOutput = (silent || !streamsToMain) ? "" : result.output

        // Only show exit code on real errors (not cancellation, not success)
        if result.status > 0 {
            appendLog("exit code: \(result.status)")
        }
        flushLog()
        return result
    }

    /// True when `output` is the exact text executeViaUserAgent already streamed
    /// live into the activity log for the tool currently being dispatched.
    /// Callers use this to avoid logging the same command output twice.
    func outputWasStreamed(_ output: String) -> Bool {
        let streamed = lastStreamedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !streamed.isEmpty else { return false }
        return output.trimmingCharacters(in: .whitespacesAndNewlines) == streamed
    }

    /// Returns true if the path is under a TCC-protected folder that the launch agent can't access.
    nonisolated static func isTCCProtectedPath(_ path: String) -> Bool {
        let expanded = (path as NSString).expandingTildeInPath
        let home = NSHomeDirectory()
        let protected = ["/Documents", "/Desktop", "/Downloads"]
        return protected.contains { expanded.hasPrefix(home + $0) }
    }

    /// / Normalize a workingDirectory to an actual directory path. If the caller / accidentally passed a file path
    /// (e.g. project_folder set to a `.swift` / file by mistake), strip the filename so Process() / XPC don't crash with / "Not a directory" when they try to chdir into it. Empty stays empty.
    nonisolated static func normalizeWorkingDirectory(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: path, isDirectory: &isDir) {
            return isDir.boolValue ? path : (path as NSString).deletingLastPathComponent
        }
        return path
    }

    /// Runs a command in the Agent app process to inherit TCC permissions
    /// (Automation, Accessibility, ScreenRecording).
    nonisolated static func executeTCC(command rawCommand: String, workingDirectory: String = "") async -> (status: Int32, output: String) {
        let command = repairScreenshotNarrowSpaces(rawCommand)
        let workingDirectory = normalizeWorkingDirectory(workingDirectory)
        // Hard local guardrail — refuses catastrophic commands like `rm -rf /` BEFORE the Process is even constructed.
        // The verdict string is shaped to be informative to the LLM, so it understands why the command was rejected and can pick a narrower target on the retry instead of looping the same broken request.
        let verdict = ShellSafetyService.check(command, projectFolder: workingDirectory)
        if !verdict.allowed {
            AuditLog.log(.shell, "BLOCKED [\(verdict.rule ?? "?")]: \(command.prefix(200))")
            return (-1, verdict.reason ?? "Refused: command blocked by Agent! shell safety guardrail.")
        }
        // Optional Jev second opinion — no-op unless a TypeSafe key is set and
        // "Consult Jev before tools" is on. Fail-open: nil means allow.
        if let jevReason = await JevAdvisor.shellBlockReason(command: command, workingDirectory: workingDirectory) {
            AuditLog.log(.shell, "BLOCKED [jev]: \(command.prefix(200))")
            return (-1, jevReason)
        }

        return await Self.runCancellable { box, continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: AppConstants.shellPath)
                process.arguments = ["-c", command]

                if !workingDirectory.isEmpty {
                    process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
                }

                var env = ProcessInfo.processInfo.environment
                env["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path
                // Export the project folder so shell commands can read $AGENT_PROJECT_FOLDER the same way agent scripts
                // do. Falls back to $HOME when no working dir is provided so the var is ALWAYS defined.
                env["AGENT_PROJECT_FOLDER"] = workingDirectory.isEmpty
                    ? FileManager.default.homeDirectoryForCurrentUser.path
                    : workingDirectory
                let extraPaths = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
                env["PATH"] = extraPaths + ":" + (env["PATH"] ?? "")
                process.environment = env

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                do {
                    try process.run()
                } catch {
                    continuation.resume(returning: (-1, "Failed to launch: \(error.localizedDescription)"))
                    return
                }
                box.set(process)
                let timeoutSeconds = AppConstants.shellCommandTimeout
                box.armTimeout(timeoutSeconds)

                // Drain both pipes concurrently (sequential reads deadlock past 64 KB) and never
                // block on EOF after the shell exits — orphaned background jobs can hold them open.
                let stdoutReader = PipeReader(stdoutPipe.fileHandleForReading)
                let stderrReader = PipeReader(stderrPipe.fileHandleForReading)
                process.waitUntilExit()
                let stdoutData = stdoutReader.finish()
                let stderrData = stderrReader.finish()
                let timedOut = box.disarmTimeout()

                var output = String(data: stdoutData, encoding: .utf8) ?? ""
                let errStr = String(data: stderrData, encoding: .utf8) ?? ""
                if !errStr.isEmpty {
                    if !output.isEmpty { output += "\n" }
                    output += errStr
                }
                if timedOut {
                    AuditLog.log(.shell, "TIMEOUT after \(Int(timeoutSeconds))s: \(command.prefix(200))")
                    if !output.isEmpty { output += "\n" }
                    output += AppConstants.shellTimeoutNotice(timeoutSeconds)
                    continuation.resume(returning: (124, output))
                    return
                }

                continuation.resume(returning: (process.terminationStatus, output))
            }
        }
    }

    /// Drains a pipe on its own thread. `finish()` is called after the shell exits and waits
    /// only a short grace for EOF: a background job (`cmd &`, or an npx/node child that outlived
    /// a `perl alarm` wrapper) re-parented to launchd keeps the write end open forever and is no
    /// longer in the process tree the timeout kills — blocking on EOF here hung a task for 9h.
    final class PipeReader: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var finished = false
        private let eof = DispatchSemaphore(value: 0)

        init(_ handle: FileHandle, onChunk: (@Sendable (String) -> Void)? = nil) {
            DispatchQueue.global().async { [self] in
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    lock.lock()
                    let live = !finished
                    if live { data.append(chunk) }
                    lock.unlock()
                    if live, let onChunk, let text = String(data: chunk, encoding: .utf8) { onChunk(text) }
                }
                eof.signal()
            }
        }

        /// Wait up to `grace` seconds for EOF, then stop collecting and return what was read.
        func finish(grace: TimeInterval = 2) -> Data {
            _ = eof.wait(timeout: .now() + grace)
            lock.lock(); defer { lock.unlock() }
            finished = true
            return data
        }
    }

    /// Holds the in-process `Process` so a Swift Task cancellation can kill it (and its
    /// whole descendant tree). If cancel arrives before `run()` completes, the kill is
    /// applied as soon as the process is registered.
    final class ProcessBox: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false
        private var timedOut = false
        private var timeoutItem: DispatchWorkItem?
        func set(_ p: Process) {
            lock.lock()
            process = p
            let killNow = cancelled
            lock.unlock()
            if killNow { ProcessTree.kill(rootPID: p.processIdentifier) }
        }
        func cancel() {
            lock.lock()
            cancelled = true
            let p = process
            lock.unlock()
            if let p, p.isRunning { ProcessTree.kill(rootPID: p.processIdentifier) }
        }
        /// Kill the process tree after `seconds` (AppConstants.shellCommandTimeout; <= 0 = never).
        /// The killed pipes hit EOF, so the caller's reads return with whatever partial output exists.
        func armTimeout(_ seconds: TimeInterval) {
            guard seconds > 0 else { return }
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.lock.lock()
                self.timedOut = true
                let p = self.process
                self.lock.unlock()
                if let p, p.isRunning { ProcessTree.kill(rootPID: p.processIdentifier) }
            }
            lock.lock(); timeoutItem = item; lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: item)
        }
        /// Cancel the pending timer; returns true when the timeout already fired.
        func disarmTimeout() -> Bool {
            lock.lock(); defer { lock.unlock() }
            timeoutItem?.cancel()
            timeoutItem = nil
            return timedOut
        }
    }

    /// Bridge a blocking Process launch to Swift concurrency WITH cancellation: when the
    /// surrounding Task is cancelled (stop() / stopTabTask()), the process tree is killed,
    /// which unblocks the pipe reads / waitUntilExit inside `body` so it resumes normally.
    nonisolated static func runCancellable(
        _ body: @escaping @Sendable (ProcessBox, CheckedContinuation<(Int32, String), Never>) -> Void
    ) async -> (status: Int32, output: String) {
        let box = ProcessBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in body(box, continuation) }
        } onCancel: {
            box.cancel()
        }
    }

    /// Run a command in the Agent app process with streaming output.
    /// Inherits TCC permissions (Automation, Accessibility, ScreenRecording).
    nonisolated static func executeTCCStreaming(
        command: String,
        workingDirectory: String = "",
        onOutput: @escaping @Sendable (String) -> Void
    ) async -> (status: Int32, output: String)
    {
        let workingDirectory = normalizeWorkingDirectory(workingDirectory)
        // Same guardrail as executeTCC — refuse catastrophic commands before
        // the Process is constructed.
        let verdict = ShellSafetyService.check(command, projectFolder: workingDirectory)
        if !verdict.allowed {
            AuditLog.log(.shell, "BLOCKED [\(verdict.rule ?? "?")]: \(command.prefix(200))")
            let msg = verdict.reason ?? "Refused: command blocked by Agent! shell safety guardrail."
            onOutput(msg)
            return (-1, msg)
        }
        // Optional Jev second opinion — no-op unless a TypeSafe key is set and
        // "Consult Jev before tools" is on. Fail-open: nil means allow.
        if let jevReason = await JevAdvisor.shellBlockReason(command: command, workingDirectory: workingDirectory) {
            AuditLog.log(.shell, "BLOCKED [jev]: \(command.prefix(200))")
            onOutput(jevReason)
            return (-1, jevReason)
        }

        return await Self.runCancellable { box, continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: AppConstants.shellPath)
                process.arguments = ["-c", command]

                if !workingDirectory.isEmpty {
                    process.currentDirectoryURL = URL(fileURLWithPath: workingDirectory)
                }

                var env = ProcessInfo.processInfo.environment
                env["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path
                // Export AGENT_PROJECT_FOLDER for streamed shell commands (same contract
                // as the non-streaming executeTCC and as agent scripts).
                env["AGENT_PROJECT_FOLDER"] = workingDirectory.isEmpty
                    ? FileManager.default.homeDirectoryForCurrentUser.path
                    : workingDirectory
                // Ensure common tool paths are in PATH
                let extraPaths = "\(FileManager.default.homeDirectoryForCurrentUser.path)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
                env["PATH"] = extraPaths + ":" + (env["PATH"] ?? "")
                process.environment = env

                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe

                do {
                    try process.run()
                } catch {
                    let msg = "Failed to launch: \(error.localizedDescription)"
                    onOutput(msg)
                    continuation.resume(returning: (-1, msg))
                    return
                }
                box.set(process)
                let timeoutSeconds = AppConstants.shellCommandTimeout
                box.armTimeout(timeoutSeconds)

                // Stream output chunks as they arrive. The reader runs on its own thread so an
                // orphaned background job holding the pipe open can't block us past shell exit.
                let reader = PipeReader(pipe.fileHandleForReading, onChunk: onOutput)
                process.waitUntilExit()
                var collected = String(data: reader.finish(), encoding: .utf8) ?? ""
                if box.disarmTimeout() {
                    AuditLog.log(.shell, "TIMEOUT after \(Int(timeoutSeconds))s: \(command.prefix(200))")
                    let notice = (collected.isEmpty ? "" : "\n") + AppConstants.shellTimeoutNotice(timeoutSeconds)
                    collected += notice
                    onOutput(notice)
                    continuation.resume(returning: (124, collected))
                    return
                }

                continuation.resume(returning: (process.terminationStatus, collected))
            }
        }
    }

    /// Returns true if the command contains osascript and needs TCC.
    nonisolated static func isOsascriptCommand(_ command: String) -> Bool {
        command.contains("osascript") || command.contains("/usr/bin/osascript")
    }

    /// / Returns true if the command needs TCC permissions (must run in-process). / The Launch Agent and Daemon are
    /// separate processes with separate bundle IDs / and typically NO TCC grants. Add new keywords for any TCC-touching binary.
    nonisolated static func needsTCCPermissions(_ command: String) -> Bool {
        let lower = command.lowercased()
        return lower.contains("osascript")           // AppleScript / JXA CLI
            || lower.contains("applescript")         // any literal mention
            || lower.contains("nsapplescript")       // Foundation API name
            || lower.contains("jxa")                 // JavaScript for Automation alias
            || lower.contains("scriptingbridge")     // SBApplication-using binaries
            || lower.contains("tell application")    // literal AppleScript embedded in heredoc
            || lower.contains("do shell script")     // AppleScript that wraps shell
            || lower.contains("screencapture")       // Screen Recording TCC
            || lower.contains("accessibility")       // AX TCC
            || lower.contains("axorcist")            // AX library binary
            || lower.contains("automation")          // Automation TCC
            || lower.contains("agentscript")         // agent script dylibs (use ScriptingBridge)
            || lower.contains("appleevent")          // raw Apple Events
            || lower.contains("automator")           // Automator workflows (Apple Events)
            || lower.contains("shortcuts run")       // Shortcuts CLI (often needs Automation)
    }

}
