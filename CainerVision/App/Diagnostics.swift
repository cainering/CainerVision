import Darwin
import Foundation
import MetricKit
import os
import UIKit

/// Lightweight, on-device crash diagnostics: a breadcrumb file that survives a crash, handlers that
/// record the exception or signal and a stack, and MetricKit crash diagnostics from Apple.
/// Everything stays on the phone until the user copies the report from the info sheet.
final class Diagnostics: NSObject, MXMetricManagerSubscriber {
    static let shared = Diagnostics()

    private let log = Logger(subsystem: "com.cainering.CainerVision", category: "diagnostics")
    private var directory: URL?
    private var installed = false

    /// True when the previous launch never reached the background cleanly.
    private(set) var previousRunEndedBadly = false
    private var status: [String: String] = [:]
    private let statusLock = NSLock()

    /// Safe to call from the render thread as well as the main thread.
    func setStatus(_ key: String, _ value: String) {
        statusLock.lock()
        if status[key] == value {
            statusLock.unlock()
            return
        }
        status[key] = value
        statusLock.unlock()
        record("status: \(key)=\(value)")
    }

    func sessionStatus() -> String {
        let info = Bundle.main.infoDictionary
        var lines = [
            "Build \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?"))"
        ]
        statusLock.lock()
        let snapshot = status
        statusLock.unlock()
        for key in ["Occlusion", "Occlusion setup", "Session config", "Cast shadow", "Light direction", "Grounding shadows", "Room mesh shadows", "Reflections", "Light estimation", "Reticle", "Last placement", "Seat check", "Character", "Library", "Scan"] {
            if let value = snapshot[key] {
                lines.append("\(key): \(value)")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func crumb(_ text: String) {
        shared.record(text)
    }

    static func setStatus(_ key: String, _ value: String) {
        shared.setStatus(key, value)
    }

    func install() {
        guard !installed else { return }
        installed = true
        let base = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent("CainerVision/Diagnostics", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.directory = directory

        let running = directory.appendingPathComponent("running.flag")
        let current = directory.appendingPathComponent("breadcrumbs.log")
        let previous = directory.appendingPathComponent("previous-breadcrumbs.log")
        let crash = directory.appendingPathComponent("crash.txt")
        let previousCrash = directory.appendingPathComponent("previous-crash.txt")

        previousRunEndedBadly = FileManager.default.fileExists(atPath: running.path)
        try? FileManager.default.removeItem(at: previous)
        if FileManager.default.fileExists(atPath: current.path) {
            try? FileManager.default.moveItem(at: current, to: previous)
        }
        try? FileManager.default.removeItem(at: previousCrash)
        if FileManager.default.fileExists(atPath: crash.path) {
            try? FileManager.default.moveItem(at: crash, to: previousCrash)
        }
        FileManager.default.createFile(atPath: running.path, contents: Data())

        breadcrumbFD = open(current.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        crashFD = open(crash.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        installHandlers()

        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.record("app: background")
            try? FileManager.default.removeItem(at: running)
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.record("app: foreground")
            FileManager.default.createFile(atPath: running.path, contents: Data())
        }
        MXMetricManager.shared.add(self)
        let info = Bundle.main.infoDictionary
        record("launch: \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?")) iOS \(UIDevice.current.systemVersion) \(Self.machine)")
        if previousRunEndedBadly { record("previous run did not end cleanly") }
    }

    func record(_ text: String) {
        let line = "\(Self.stamp()) [\(Thread.isMainThread ? "main" : "bg")] \(text)\n"
        log.info("\(text, privacy: .public)")
        guard breadcrumbFD >= 0, let data = line.data(using: .utf8) else { return }
        data.withUnsafeBytes { buffer in
            if let base = buffer.baseAddress {
                _ = write(breadcrumbFD, base, buffer.count)
            }
        }
    }

    /// Plain text for the info sheet: last-run breadcrumbs, any recorded crash, and MetricKit crash data.
    func report() -> String {
        guard let directory else { return "Diagnostics are not available." }
        var parts: [String] = []
        let info = Bundle.main.infoDictionary
        parts.append("CainerVision \(info?["CFBundleShortVersionString"] ?? "?") (\(info?["CFBundleVersion"] ?? "?")) on iOS \(UIDevice.current.systemVersion), \(Self.machine)")
        parts.append(sessionStatus())
        parts.append(previousRunEndedBadly ? "Last run: ended unexpectedly" : "Last run: ended normally")
        if let crash = Self.text(directory.appendingPathComponent("previous-crash.txt")), !crash.isEmpty {
            parts.append("--- Recorded crash ---\n" + crash)
        }
        if let crumbs = Self.text(directory.appendingPathComponent("previous-breadcrumbs.log")) {
            let lines = crumbs.split(separator: "\n", omittingEmptySubsequences: true).suffix(60)
            parts.append("--- Last run steps ---\n" + lines.joined(separator: "\n"))
        }
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files.filter({ $0.lastPathComponent.hasPrefix("metrickit-diagnostic-") }).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).suffix(2) {
            if let json = Self.text(file) {
                parts.append("--- \(file.lastPathComponent) ---\n" + String(json.prefix(9000)))
            }
        }
        return parts.joined(separator: "\n\n")
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        guard let directory else { return }
        for payload in payloads {
            let crashes = payload.crashDiagnostics?.count ?? 0
            record("metrickit: diagnostic payload, \(crashes) crash(es)")
            guard crashes > 0 || payload.hangDiagnostics?.isEmpty == false else { continue }
            let name = "metrickit-diagnostic-\(Int(Date().timeIntervalSince1970)).json"
            try? payload.jsonRepresentation().write(to: directory.appendingPathComponent(name), options: .atomic)
        }
    }

    func didReceive(_ payloads: [MXMetricPayload]) {}

    private func installHandlers() {
        NSSetUncaughtExceptionHandler { exception in
            Diagnostics.writeCrash("Uncaught exception \(exception.name.rawValue): \(exception.reason ?? "no reason")")
            Diagnostics.writeCrash(exception.callStackSymbols.joined(separator: "\n"))
        }
        for number in [SIGABRT, SIGILL, SIGSEGV, SIGBUS, SIGTRAP, SIGFPE] {
            signal(number) { signalNumber in
                Diagnostics.writeSignal(signalNumber)
                signal(signalNumber, SIG_DFL)
                raise(signalNumber)
            }
        }
    }

    private static func writeCrash(_ text: String) {
        guard crashFD >= 0 else { return }
        let line = text + "\n"
        line.withCString { pointer in
            _ = write(crashFD, pointer, strlen(pointer))
        }
    }

    private static func writeSignal(_ number: Int32) {
        guard crashFD >= 0 else { return }
        let header = "Signal \(number)\n"
        header.withCString { pointer in
            _ = write(crashFD, pointer, strlen(pointer))
        }
        var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 64)
        let count = backtrace(&frames, 64)
        backtrace_symbols_fd(&frames, count, crashFD)
    }

    private static func text(_ url: URL) -> String? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return String(decoding: data.suffix(40_000), as: UTF8.self)
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter.string(from: Date())
    }

    private static var machine: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) {
            String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }
}

private var breadcrumbFD: Int32 = -1
private var crashFD: Int32 = -1
