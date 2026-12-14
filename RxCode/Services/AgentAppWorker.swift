import Foundation
import IOKit
import IOKit.ps
import RxCodeCore

nonisolated enum AgentAppWorker {
    // Cache executable bytes only in memory. Each invocation gets a fresh working directory.
    private final class Binaries: @unchecked Sendable {
        let entries = NSCache<NSString, NSData>()
        init() { entries.totalCostLimit = 32 * 1024 * 1024 }
    }
    private static let binaries = Binaries()

    static func discard(_ code: AgentAppCode) {
        binaries.entries.removeObject(forKey: (code.id.uuidString + code.source) as NSString)
    }

    private static let profile = """
    (version 1)
    (deny default)
    (allow process-exec sysctl-read file-read-metadata file-map-executable)
    (allow file-read* (literal "/") (subpath "/System") (subpath "/usr") (subpath "/bin")
      (subpath "/Library/Apple") (subpath "/private/var/db/dyld") (subpath "/private/var/db/timezone")
      (literal "/dev/null") (literal "/dev/random") (literal "/dev/urandom") (subpath "/private/preboot/Cryptexes"))
    (allow file-write* (literal "/dev/null"))
    (allow mach-lookup (global-name "com.apple.system.logger") (global-name "com.apple.system.notification_center"))
    """

    private static func power() -> [String: Any] {
        let info = IOPSCopyPowerSourcesInfo().takeRetainedValue()
        let sources = IOPSCopyPowerSourcesList(info).takeRetainedValue() as NSArray
        var result: [String: Any] = [
            "source": IOPSGetProvidingPowerSourceType(info).takeUnretainedValue() as String,
            "battery": NSNull(), "charging": false, "readAt": Date().ISO8601Format()
        ]
        for item in sources {
            guard let details = IOPSGetPowerSourceDescription(info, item as CFTypeRef)?.takeUnretainedValue() as? [String: Any],
                  details[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = details[kIOPSCurrentCapacityKey] as? Int,
                  let max = details[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            result["battery"] = current * 100 / max
            result["charging"] = details[kIOPSIsChargingKey] as? Bool ?? false
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        var properties: Unmanaged<CFMutableDictionary>?
        if service != IO_OBJECT_NULL {
            defer { IOObjectRelease(service) }
            IORegistryEntryCreateCFProperties(service, &properties, kCFAllocatorDefault, 0)
        }
        var registry = properties?.takeRetainedValue() as? [String: Any] ?? [:]
        if result["source"] as? String == kIOPSBatteryPowerValue { registry["ExternalConnected"] = false }
        result.merge(telemetry(registry, now: Date())) { _, new in new }
        return result
    }

    // Battery controller readings can lag the host read. Never substitute adapter capacity for input.
    static func telemetry(_ registry: [String: Any], now: Date) -> [String: Any] {
        let readings = registry["PowerTelemetryData"] as? [String: Any]
        let adapter = registry["AdapterDetails"] as? [String: Any]
        var fields: [String: Any] = [
            "inputWatts": NSNull(), "loadWatts": NSNull(), "batteryWatts": NSNull(),
            "adapterRatedWatts": NSNull(), "telemetryAt": NSNull(), "stale": true
        ]
        // UpdateTime belongs to the battery record. Individual power readings have no sample clock.
        fields["batteryRecordAt"] = NSNull()
        guard let timestamp = registry["UpdateTime"] as? NSNumber, timestamp.doubleValue > 0,
              timestamp.doubleValue.isFinite else { return fields }
        let record = Date(timeIntervalSince1970: timestamp.doubleValue)
        fields["batteryRecordAt"] = record.ISO8601Format()
        fields["telemetryAt"] = fields["batteryRecordAt"] // Legacy alias for battery record time. Individual power field times are unknown.
        guard (0...90).contains(now.timeIntervalSince(record)) else { return fields }
        fields["stale"] = false
        let connected = registry["ExternalConnected"] as? Bool == true
        for (key, field) in [("SystemPowerIn", "inputWatts"), ("SystemLoad", "loadWatts"), ("BatteryPower", "batteryWatts")] {
            if !connected && key == "SystemPowerIn" { continue }
            guard let raw = readings?[key] as? NSNumber else { continue }
            // IOKit may encode a negative discharge in an unsigned 64-bit container.
            let watts = Double(Int64(bitPattern: raw.uint64Value)) / 1000
            if watts >= 0 || field == "batteryWatts" { fields[field] = watts }
        }
        if connected, let rated = adapter?["Watts"] as? NSNumber { fields["adapterRatedWatts"] = rated }
        return fields
    }

    static func execute(_ code: AgentAppCode, app: AgentApp, action: String) async throws -> [String: JSONValue] {
        var input: [String: JSONValue] = ["action": .string(action), "inputs": .object(app.inputs), "state": .object(app.state)]
        if code.power == true {
            input["power"] = try JSONDecoder().decode(JSONValue.self, from: JSONSerialization.data(withJSONObject: power()))
        }
        let data = try JSONEncoder().encode(input)
        let output: Data
        switch code.language {
        case .javascript:
            let script = """
            function run(args) {
              const handler = function(input) {
                \(code.source)
              };
              return JSON.stringify(handler(JSON.parse(args[0])));
            }
            """
            output = try await process(["/usr/bin/osascript", "-l", "JavaScript", "-e", script, String(decoding: data, as: UTF8.self)])
        case .swift:
            let temporary = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()).appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
            // Sandbox path parameters must match the kernel path, including /private/var.
            guard let path = realpath(temporary.path, nil) else { throw AgentAppError.unavailable }
            defer { free(path) }
            let folder = URL(fileURLWithPath: String(cString: path), isDirectory: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let binary = folder.appendingPathComponent("handler")
            let key = (code.id.uuidString + code.source) as NSString
            if let cached = binaries.entries.object(forKey: key) {
                try (cached as Data).write(to: binary)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
            } else {
                try await compile(code.source, in: folder, binary: binary)
                let bytes = try Data(contentsOf: binary)
                try Task.checkCancellation()
                binaries.entries.setObject(bytes as NSData, forKey: key, cost: bytes.count)
            }
            output = try await process([binary.path, String(decoding: data, as: UTF8.self)],
                                       extra: "(allow file-read* (literal (param \"BIN\")))", directory: folder)
        }
        return try JSONDecoder().decode([String: JSONValue].self, from: output)
    }

    private static func compile(_ body: String, in folder: URL, binary: URL) async throws {
        let file = folder.appendingPathComponent("main.swift")
        let source = """
        import Foundation
        func handle(_ input: [String: Any]) throws -> [String: Any] {
            \(body)
        }
        let input = try JSONSerialization.jsonObject(with: Data(CommandLine.arguments[1].utf8)) as! [String: Any]
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: handle(input)))
        """
        try source.write(to: file, atomically: true, encoding: .utf8)
        let compiler = try await tool(["-f", "swiftc"])
        let sdk = try await tool(["--sdk", "macosx", "--show-sdk-path"])
        let extra = """
        (allow process-fork)
        (allow file-read* (subpath "/Applications/Xcode.app") (subpath "/Library/Developer"))
        (allow file-read* file-write* (subpath (param "DIR")))
        """
        _ = try await process([compiler, "-sdk", sdk, "-module-cache-path", folder.appendingPathComponent("cache").path,
                               file.path, "-o", binary.path], extra: extra, directory: folder, timeout: 45)
    }

    private static func tool(_ args: [String]) async throws -> String {
        let value = try await process(["/usr/bin/xcrun"] + args, discovery: true)
        let path = String(decoding: value, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/") else { throw AgentAppError.invalid }
        return path
    }

    // Only fixed xcrun discovery commands run outside the worker sandbox.
    private static func process(_ args: [String], extra: String = "", directory: URL? = nil,
                                timeout: Int = 8, discovery: Bool = false) async throws -> Data {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: discovery ? args[0] : "/usr/bin/sandbox-exec")
        if discovery {
            task.arguments = Array(args.dropFirst())
        } else if let directory {
            let policy = directory.appendingPathComponent("worker.sb")
            try (profile + "\n" + extra).write(to: policy, atomically: true, encoding: .utf8)
            task.arguments = ["-D", "DIR=" + directory.path, "-D", "BIN=" + args[0], "-f", policy.path] + args
        } else {
            task.arguments = ["-p", profile] + args
        }
        task.environment = ["PATH": "/usr/bin:/bin", "TMPDIR": (directory?.path ?? "/var/empty") + "/",
                            "HOME": directory?.path ?? "/var/empty"]
        task.currentDirectoryURL = directory ?? URL(fileURLWithPath: "/")
        task.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        try Task.checkCancellation()
        try task.run()
        let timer = Task.detached {
            try await Task.sleep(for: .seconds(timeout))
            if task.isRunning { kill(task.processIdentifier, SIGKILL) }
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            let result = try await Task.detached {
                var output = Data()
                while let chunk = try pipe.fileHandleForReading.read(upToCount: 8192), !chunk.isEmpty {
                    output.append(chunk)
                    if output.count > 65536 {
                        if task.isRunning { kill(task.processIdentifier, SIGKILL) }
                        throw AgentAppError.invalid
                    }
                }
                task.waitUntilExit()
                guard task.terminationStatus == 0 else {
                    let detail = String(decoding: output.prefix(400), as: UTF8.self)
                    throw NSError(domain: "AgentApp", code: Int(task.terminationStatus), userInfo: [
                        NSLocalizedDescriptionKey: URL(fileURLWithPath: args[0]).lastPathComponent + ": " + (detail.isEmpty ? "Worker failed or timed out. Check Mac developer tools and sandbox support." : detail)
                    ])
                }
                return output
            }.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            if task.isRunning { kill(task.processIdentifier, SIGKILL) }
        }
    }
}
