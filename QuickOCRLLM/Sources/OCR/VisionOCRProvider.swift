import Foundation
import AppKit
import ImageIO
import os
import Darwin

/// Local Apple Vision OCR in a restartable, sandbox-inheriting helper.
/// Model failures and unresponsive native work cannot poison the menu bar app.
final class VisionOCRProvider: OCRProvider {
    let name = "Vision (Local)"

    /// Warm the models at launch, then keep the long-lived helper fresh in the background.
    static func prewarmInBackground() {
        VisionWarmScheduler.shared.start()
    }

    func recognize(imageData: Data, mode: OCRMode, languageHint: String?, timeout: TimeInterval) async throws -> String {
        try await VisionOCRService.shared.recognize(imageData: imageData, languageHint: languageHint, timeout: timeout)
    }
}

/// A warm helper can silently lose its model state over a long idle period
/// (observed after 16 days: the next capture had to recompile models for ~30 s).
/// Re-warming with a tiny synthetic image off the capture path discovers that,
/// and pays any recompilation, before the user captures. A healthy re-warm takes
/// about 0.5 s and the helper stays resident either way, so memory is unchanged.
@MainActor
private final class VisionWarmScheduler {
    static let shared = VisionWarmScheduler()
    /// Re-warm after this long without a successful warm-up or recognition.
    static let idleInterval: TimeInterval = 4 * 60 * 60
    /// On wake from sleep, re-warm unless the helper proved ready recently.
    static let wakeInterval: TimeInterval = 15 * 60
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?

    func start() {
        guard timer == nil else { return }
        refresh(ifIdleFor: 0)
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { VisionWarmScheduler.shared.refresh(ifIdleFor: VisionWarmScheduler.wakeInterval) }
        }
        let timer = Timer(timeInterval: 30 * 60, repeats: true) { _ in
            MainActor.assumeIsolated { VisionWarmScheduler.shared.refresh(ifIdleFor: VisionWarmScheduler.idleInterval) }
        }
        timer.tolerance = 5 * 60
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func refresh(ifIdleFor interval: TimeInterval) {
        Task(priority: .utility) { await VisionOCRService.shared.prewarm(ifIdleFor: interval) }
    }
}

private actor VisionOCRService {
    static let shared = VisionOCRService()
    private var warmup: Task<Void, Never>?
    /// Wall-clock time (so sleep counts as idle) the helper last proved ready.
    private var lastReady: Date?
    private let runner = OCRWorkerRunner()

    func prewarm(ifIdleFor interval: TimeInterval = 0) async {
        if let warmup { await warmup.value; return }
        if let lastReady, Date().timeIntervalSince(lastReady) < interval { return }
        // The task is actor-isolated, so it cannot finish before `warmup` is set.
        let task = Task {
            do {
                _ = try await runner.run(imageData: nil, languageHint: nil, timeout: 60)
                lastReady = Date()
            } catch {
                OCRWorkerRunner.logger.error("Vision warm-up failed: \(error.localizedDescription, privacy: .public)")
            }
            warmup = nil
        }
        warmup = task
        await task.value
    }

    func recognize(imageData: Data, languageHint: String?, timeout: TimeInterval) async throws -> String {
        // Don't compile the same cold models twice while a warm-up is running.
        await warmup?.value
        do {
            let text = try await runner.run(imageData: imageData, languageHint: languageHint, timeout: timeout)
            lastReady = Date()
            return text
        } catch {
            // A failed request may have killed the helper. Launch and warm its
            // replacement now instead of making the next capture pay the cold start.
            // A failed warm-up does not schedule another one.
            if !(error is CancellationError) {
                Task(priority: .utility) { await self.prewarm() }
            }
            throw error
        }
    }
}

nonisolated struct OCRWorkerResponse: Decodable, Sendable {
    struct Failure: Decodable, Sendable {
        let domain: String
        let code: Int
    }
    let text: String?
    let errors: [Failure]?
    let message: String?

    var canRetry: Bool {
        errors?.contains {
            ($0.domain == "TextRecognition.CRImageReaderError" && $0.code == 1)
                || ($0.domain == "com.apple.appleneuralengine" && $0.code == 16)
        } == true
    }
}

nonisolated struct OCRWorkerRunner: Sendable {
    nonisolated static let logger = Logger(subsystem: "com.cheeseocr.app", category: "OCR")
    var workerURL: URL? = Bundle.main.url(forAuxiliaryExecutable: "CheeseOCRWorker")
    var workerEnvironment: [String: String] = [:]
    /// Budget for a freshly launched helper and for the one recovery attempt.
    /// Cold model loading/recompilation on macOS 27 can take ~35 s.
    var coldStartAllowance: TimeInterval = 60
    private let session = OCRWorkerProcess()

    func run(imageData: Data?, languageHint: String?, timeout: TimeInterval) async throws -> String {
        guard let workerURL else { throw OCRProviderError.requestFailed("OCR helper is missing. Please reinstall Cheese OCR.") }
        if let imageData {
            guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
                  CGImageSourceGetCount(source) > 0 else { throw OCRProviderError.invalidResponse }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("CheeseOCR-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        // The helper has finished this request (or was terminated) before cleanup.
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("input.png")
        if let imageData { try imageData.write(to: input, options: .atomic) }
        let requestID = UUID().uuidString
        let started = ProcessInfo.processInfo.systemUptime
        // A normal request has the caller's budget. Model recovery gets one bounded
        // cold-start allowance, since recompilation on macOS 27 can exceed 20s.
        var deadline = started + max(0, timeout)
        for attempt in 1...2 {
            try Task.checkCancellation()
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw OCRProviderError.timedOut }
            let output = directory.appendingPathComponent("result-\(attempt).json")
            Self.logger.info("OCR request \(requestID, privacy: .public) attempt \(attempt) started (warmup=\(imageData == nil))")
            let status: Int32
            do {
                status = try await session.run(
                    executable: workerURL,
                    arguments: [imageData == nil ? "--warmup" : input.path, output.path, languageHint ?? ""],
                    environment: workerEnvironment,
                    timeout: remaining,
                    launchTimeout: coldStartAllowance
                )
            } catch OCRProviderError.timedOut where attempt == 1 {
                // A long-lived helper can lose its model state (observed after
                // days idle: an E5RT failure followed by a model recompilation
                // that outlives the deadline). The helper was already killed;
                // retry once in a fresh process with the cold-start budget.
                Self.logger.error("OCR request \(requestID, privacy: .public) timed out; retrying with a fresh Vision process")
                deadline = max(deadline, ProcessInfo.processInfo.systemUptime + coldStartAllowance)
                continue
            }
            if status != 0 {
                Self.logger.error("OCR request \(requestID, privacy: .public) worker exited with status \(status)")
                if attempt == 1 {
                    deadline = max(deadline, ProcessInfo.processInfo.systemUptime + coldStartAllowance)
                    continue
                }
                throw OCRProviderError.requestFailed("OCR engine stopped unexpectedly. Please try again.")
            }
            guard let data = try? Data(contentsOf: output),
                  let response = try? JSONDecoder().decode(OCRWorkerResponse.self, from: data) else {
                throw OCRProviderError.invalidResponse
            }
            if let text = response.text {
                Self.logger.info("OCR request \(requestID, privacy: .public) completed in \(ProcessInfo.processInfo.systemUptime - started, format: .fixed(precision: 3)) seconds (attempt \(attempt))")
                return text
            }
            let codes = response.errors?.map { "\($0.domain):\($0.code)" }.joined(separator: ",") ?? "unknown"
            Self.logger.error("OCR request \(requestID, privacy: .public) failed: \(codes, privacy: .public)")
            if response.canRetry {
                await session.reset()
                if attempt == 1 {
                    Self.logger.notice("Retrying OCR request \(requestID, privacy: .public) with a fresh Vision process")
                    deadline = max(deadline, ProcessInfo.processInfo.systemUptime + coldStartAllowance)
                    continue
                }
            }
            throw OCRProviderError.requestFailed(response.message ?? "OCR engine failed. Please try again.")
        }
        throw OCRProviderError.invalidResponse
    }
}

/// Serializes requests to one helper. Process state belongs to this queue; only
/// the per-request result is shared with the I/O and cancellation callbacks.
private nonisolated final class OCRWorkerProcess: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.cheeseocr.worker-process", qos: .userInitiated)
    private var process: Process?
    private var exited: DispatchGroup?
    private var input: Pipe?
    private var output: Pipe?

    private nonisolated final class Reply: @unchecked Sendable {
        enum Result { case ready, exited(Int32), cancelled }
        let semaphore = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var result: Result?
        func resolve(_ value: Result) {
            lock.lock()
            defer { lock.unlock() }
            if result == nil { result = value; semaphore.signal() }
        }
        var value: Result? {
            lock.lock()
            defer { lock.unlock() }
            return result
        }
    }

    /// `launchTimeout` replaces a shorter `timeout` when this request has to start
    /// a new helper, which must load (and possibly recompile) its models first.
    func run(executable: URL, arguments: [String], environment: [String: String],
             timeout: TimeInterval, launchTimeout: TimeInterval = 0) async throws -> Int32 {
        let reply = Reply()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do {
                        continuation.resume(returning: try self.execute(executable: executable, arguments: arguments,
                                                                       environment: environment, timeout: timeout,
                                                                       launchTimeout: launchTimeout, reply: reply))
                    } catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: { reply.resolve(.cancelled) }
    }

    private func execute(executable: URL, arguments: [String], environment: [String: String],
                         timeout: TimeInterval, launchTimeout: TimeInterval, reply: Reply) throws -> Int32 {
        if case .cancelled = reply.value { throw CancellationError() }
        var timeout = timeout
        if process?.isRunning != true {
            timeout = max(timeout, launchTimeout)
            stop()
            let child = Process()
            let inputPipe = Pipe()
            let outputPipe = Pipe()
            // A helper can exit between isRunning and write. EPIPE must become
            // a request error, not a SIGPIPE that terminates the menu bar app.
            _ = fcntl(inputPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            child.executableURL = executable
            child.environment = ProcessInfo.processInfo.environment.merging(environment) { _, value in value }
            child.standardInput = inputPipe
            child.standardOutput = outputPipe
            child.standardError = FileHandle.nullDevice
            let exited = DispatchGroup()
            exited.enter()
            child.terminationHandler = { _ in exited.leave() }
            try child.run()
            process = child
            self.exited = exited
            input = inputPipe
            output = outputPipe
        }
        guard process != nil, let input, let output else { throw OCRProviderError.invalidResponse }
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if !data.isEmpty { reply.resolve(.ready) }
            else { reply.resolve(.exited(70)) }
        }
        defer {
            output.fileHandleForReading.readabilityHandler = nil
        }
        do {
            var command = try JSONEncoder().encode(arguments)
            command.append(0x0a)
            try input.fileHandleForWriting.write(contentsOf: command)
        } catch {
            stop()
            return 70
        }
        if reply.semaphore.wait(timeout: .now() + timeout) == .timedOut {
            stop()
            throw OCRProviderError.timedOut
        }
        switch reply.value {
        case .ready: return 0
        case .exited(let status): stop(); return status == 0 ? 70 : status
        case .cancelled: stop(); throw CancellationError()
        case nil: stop(); throw OCRProviderError.invalidResponse
        }
    }

    func reset() async {
        await withCheckedContinuation { continuation in
            queue.async { self.stop(); continuation.resume() }
        }
    }

    private func stop() {
        output?.fileHandleForReading.readabilityHandler = nil
        if let process, process.isRunning {
            // SIGKILL makes the deadline independent of uncooperative native code.
            kill(process.processIdentifier, SIGKILL)
            // Foundation's waitUntilExit can hang when called from a different
            // run loop. The launch-time termination notification has a bound.
            _ = exited?.wait(timeout: .now() + 2)
        }
        try? input?.fileHandleForWriting.close()
        try? output?.fileHandleForReading.close()
        process = nil
        exited = nil
        input = nil
        output = nil
    }

    deinit {
        // Deinitialization may run on Swift's cooperative executor. Never block
        // it waiting for Process/CFRunLoop; Foundation reaps the killed child.
        output?.fileHandleForReading.readabilityHandler = nil
        if let process, process.isRunning { kill(process.processIdentifier, SIGKILL) }
        try? input?.fileHandleForWriting.close()
        try? output?.fileHandleForReading.close()
    }
}
