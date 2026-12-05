import Foundation

/// 轻量级本地运行轨迹记录（仅记录模块步骤名，绝不记录订阅链接、密码或聊天内容）。
/// 存放于受保护的 `Application Support/Kairo/Logs/Kairo-trace.log`（排除备份、严格 128 KB 上限、7 天过期轮转）。
enum CrashTrace {
    static let maxBytes = 131_072
    static let maxAgeSeconds: TimeInterval = 7 * 24 * 3600

    private static let queue = DispatchQueue(label: "com.ema.kairo.trace")
    nonisolated(unsafe) private(set) static var lastError: LogError?

    enum LogError: LocalizedError, Equatable {
        case invalidLegacyLog
        case invalidTargetLog
        case contentMismatch
        case protectionFailed(String)
        case backupExclusionFailed(String)
        case writeFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidLegacyLog:
                return "旧日志文件格式无效或已损坏，已保留原文件。"
            case .invalidTargetLog:
                return "目标日志文件格式无效或已损坏，已保留旧日志。"
            case .contentMismatch:
                return "迁移后日志内容回读校验不一致，已保留旧日志。"
            case .protectionFailed(let msg):
                return "无法设置日志文件保护属性：\(msg)"
            case .backupExclusionFailed(let msg):
                return "无法设置日志文件备份排除属性：\(msg)"
            case .writeFailed(let msg):
                return "日志文件写入失败：\(msg)"
            }
        }
    }

    enum MigrationOutcome: Equatable {
        case noLegacy
        case keptExistingValidTarget(cleanedLegacy: Bool)
        case migrated
        case skippedInvalidLegacy
        case skippedInvalidTarget
        case failed(LogError)
    }

    static func logDirectory() -> URL {
        SecureFileStore.protectedConfigDirectory().appendingPathComponent("Logs", isDirectory: true)
    }

    static func logURL() -> URL {
        logDirectory().appendingPathComponent("Kairo-trace.log", isDirectory: false)
    }

    static func legacyLogURL() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("Kairo-trace.log", isDirectory: false)
    }

    static func log(_ message: String) {
        let target = logURL()
        let legacy = legacyLogURL()
        queue.sync {
            _ = migrateLegacyLogIfNeeded(to: target, legacyURL: legacy)
            _ = writeLine(message, to: target)
        }
    }

    /// 显式应用文件保护等级与备份排除属性；任何一步失败均抛出明确错误，绝不静默假定已生效。
    static func applyFileProtection(to url: URL) throws {
        do {
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: url.path
            )
        } catch {
            throw LogError.protectionFailed(error.localizedDescription)
        }
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try mutableURL.setResourceValues(values)
        } catch {
            throw LogError.backupExclusionFailed(error.localizedDescription)
        }
    }

    /// 验证日志文件完整且符合 CrashTrace 日志格式（非空、无非法控制字符、合法 UTF-8、含有效 `[ISO8601] 消息` 行）。
    static func isValidLogFile(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        return isValidLogData(data)
    }

    static func isValidLogData(_ data: Data) -> Bool {
        guard !data.isEmpty, !data.contains(0) else { return false }
        guard let text = String(data: data, encoding: .utf8) else { return false }
        for scalar in text.unicodeScalars {
            if scalar.value < 0x20 && scalar != "\n" && scalar != "\r" && scalar != "\t" {
                return false
            }
        }
        let lines = text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { line -> Substring in
                line.last == "\r" ? line.dropLast() : line
            }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !lines.isEmpty else { return false }

        // 所有保留日志行都必须严格符合 `[ISO8601] 消息` 格式
        return lines.allSatisfy { isFormattedLogLine($0) }
    }

    private static func isFormattedLogLine(_ line: Substring) -> Bool {
        guard line.first == "[" else { return false }
        guard let closeRange = line.range(of: "] ") else { return false }
        let tsStart = line.index(after: line.startIndex)
        guard tsStart < closeRange.lowerBound else { return false }
        let timestamp = String(line[tsStart..<closeRange.lowerBound])
        guard parseISO8601Timestamp(timestamp) != nil else { return false }
        let message = line[closeRange.upperBound...]
        return message.contains { !$0.isWhitespace }
    }

    private static func parseISO8601Timestamp(_ raw: String) -> Date? {
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        if let date = standard.date(from: raw) {
            return date
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: raw)
    }

    static func expectedMigratedData(from oldData: Data, maxBytes: Int = CrashTrace.maxBytes) -> Data? {
        guard maxBytes > 0, isValidLogData(oldData) else { return nil }
        let candidate: Data
        if oldData.count > maxBytes {
            var slice = utf8SafeSuffix(oldData, maxBytes: maxBytes)
            // 若截断后首行残缺且内部存在换行，对齐到下一条完整 `[时间戳]` 行开头
            if let text = String(data: slice, encoding: .utf8),
               let firstLine = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first,
               !isFormattedLogLine(firstLine),
               let newlineIndex = slice.firstIndex(of: 0x0A) {
                let afterNewline = slice.index(after: newlineIndex)
                if afterNewline < slice.endIndex {
                    slice = Data(slice[afterNewline...])
                }
            }
            candidate = slice
        } else {
            candidate = oldData
        }
        guard !candidate.isEmpty, candidate.count <= maxBytes, isValidLogData(candidate) else {
            return nil
        }
        return candidate
    }

    @discardableResult
    static func migrateLegacyLogIfNeeded(
        to target: URL,
        legacyURL: URL,
        maxBytes: Int = CrashTrace.maxBytes,
        directoryProtector: (URL) throws -> Void = SecureFileStore.ensureProtectedDirectory,
        attributeApplier: (URL) throws -> Void = CrashTrace.applyFileProtection(to:)
    ) -> MigrationOutcome {
        let fm = FileManager.default
        guard fm.fileExists(atPath: legacyURL.path) else {
            return .noLegacy
        }

        if fm.fileExists(atPath: target.path) {
            // 新日志存在时：必须通过完整性与格式验证，且保护属性生效，才允许清理旧日志；绝不覆盖已有新日志
            guard isValidLogFile(target) else {
                lastError = .invalidTargetLog
                return .skippedInvalidTarget
            }
            do {
                try directoryProtector(target.deletingLastPathComponent())
                try attributeApplier(target)
                try fm.removeItem(at: legacyURL)
                lastError = nil
                return .keptExistingValidTarget(cleanedLegacy: true)
            } catch let logErr as LogError {
                lastError = logErr
                return .failed(logErr)
            } catch {
                // 保护属性确认失败或清理旧日志失败时，均不得假定安全属性已生效
                let mapped = LogError.protectionFailed(error.localizedDescription)
                lastError = mapped
                return .failed(mapped)
            }
        }

        guard let oldData = try? Data(contentsOf: legacyURL),
              let expectedData = expectedMigratedData(from: oldData, maxBytes: maxBytes) else {
            lastError = .invalidLegacyLog
            return .skippedInvalidLegacy
        }

        do {
            try directoryProtector(target.deletingLastPathComponent())
            try expectedData.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try attributeApplier(target)

            let actualData = try Data(contentsOf: target)
            guard actualData == expectedData else {
                try? fm.removeItem(at: target)
                lastError = .contentMismatch
                return .failed(.contentMismatch)
            }
            guard isValidLogData(actualData) else {
                try? fm.removeItem(at: target)
                lastError = .invalidTargetLog
                return .failed(.invalidTargetLog)
            }

            try? fm.removeItem(at: legacyURL)
            lastError = nil
            return .migrated
        } catch let logErr as LogError {
            try? fm.removeItem(at: target)
            lastError = logErr
            return .failed(logErr)
        } catch {
            try? fm.removeItem(at: target)
            let mapped = LogError.writeFailed(error.localizedDescription)
            lastError = mapped
            return .failed(mapped)
        }
    }

    @discardableResult
    static func writeLine(
        _ message: String,
        to url: URL,
        maxBytes: Int = CrashTrace.maxBytes,
        maxAgeSeconds: TimeInterval = CrashTrace.maxAgeSeconds,
        now: Date = Date(),
        directoryProtector: (URL) throws -> Void = SecureFileStore.ensureProtectedDirectory,
        attributeApplier: (URL) throws -> Void = CrashTrace.applyFileProtection(to:)
    ) -> Bool {
        guard maxBytes > 0 else { return false }
        let ts = ISO8601DateFormatter().string(from: now)
        let data = boundedLogLineData(timestamp: ts, message: message, maxBytes: maxBytes)
        guard !data.isEmpty else { return false }

        let fm = FileManager.default
        let parent = url.deletingLastPathComponent()
        do {
            try directoryProtector(parent)
        } catch {
            lastError = .protectionFailed(error.localizedDescription)
            return false
        }

        do {
            if fm.fileExists(atPath: url.path) {
                guard isValidLogFile(url) else {
                    lastError = .invalidTargetLog
                    return false
                }
                let attrs = try? fm.attributesOfItem(atPath: url.path)
                let size = (attrs?[.size] as? NSNumber)?.intValue ?? 0
                let modDate = (attrs?[.modificationDate] as? Date) ?? now
                let expired = now.timeIntervalSince(modDate) > maxAgeSeconds
                if size + data.count > maxBytes || expired {
                    try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                } else {
                    let handle = try FileHandle(forWritingTo: url)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: data)
                }
            } else {
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
            try attributeApplier(url)
            lastError = nil
            return true
        } catch let logErr as LogError {
            lastError = logErr
            return false
        } catch {
            lastError = .writeFailed(error.localizedDescription)
            return false
        }
    }

    /// 严格将「[时间戳] 消息\n」控制在 maxBytes 以内（含时间戳与换行符）。
    private static func boundedLogLineData(timestamp: String, message: String, maxBytes: Int) -> Data {
        let prefix = "[\(timestamp)] "
        let suffix = "\n"
        let full = prefix + message + suffix
        if let fullData = full.data(using: .utf8), fullData.count <= maxBytes {
            return fullData
        }
        let overhead = prefix.utf8.count + suffix.utf8.count
        if overhead >= maxBytes {
            return Data(full.utf8.prefix(maxBytes))
        }
        let budget = maxBytes - overhead
        var truncated = Data()
        for ch in message {
            let chBytes = String(ch).utf8
            if truncated.count + chBytes.count > budget { break }
            truncated.append(contentsOf: chBytes)
        }
        var result = Data(prefix.utf8)
        result.append(truncated)
        result.append(contentsOf: suffix.utf8)
        return result
    }

    private static func utf8SafeSuffix(_ data: Data, maxBytes: Int) -> Data {
        guard data.count > maxBytes else { return data }
        var slice = Data(data.suffix(maxBytes))
        // 丢弃开头可能被截断的 UTF-8 续字节（10xxxxxx）
        while let first = slice.first, (first & 0xC0) == 0x80 {
            slice.removeFirst()
        }
        return slice
    }
}
