import Foundation
import WebKit

/// 仅向指定空间的独立 WKWebsiteDataStore 导入与当前 AI 域名匹配的 Cookie（支持 Netscape cookies.txt 与 JSON）。
enum CookieImportService {
    enum ImportError: Error, LocalizedError {
        case emptyInput
        case unsupportedFormat
        case noMatchingDomainCookies(String)

        var errorDescription: String? {
            switch self {
            case .emptyInput:
                return "Cookie 内容为空"
            case .unsupportedFormat:
                return "未能识别 Cookie 格式（支持 Netscape cookies.txt 或 JSON 数组）"
            case .noMatchingDomainCookies(let aiLabel):
                return "未找到属于 \(aiLabel) 域名的有效 Cookie，已跳过无关站点数据"
            }
        }
    }

    struct ParsedCookie: Sendable {
        let domain: String
        let path: String
        let secure: Bool
        let httpOnly: Bool
        let expiresDate: Date?
        let name: String
        let value: String
    }

    static func parseCookies(from rawText: String) throws -> [ParsedCookie] {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ImportError.emptyInput }
        if trimmed.hasPrefix("[") || trimmed.hasPrefix("{") {
            if let jsonCookies = parseJSON(trimmed), !jsonCookies.isEmpty {
                return jsonCookies
            }
        }
        let netscape = parseNetscape(trimmed)
        if !netscape.isEmpty {
            return netscape
        }
        throw ImportError.unsupportedFormat
    }

    static func filterCookies(_ cookies: [ParsedCookie], for ai: AIProvider, customHost: String?) -> [ParsedCookie] {
        cookies.filter { ai.cookieDomainAllowed($0.domain, customHost: customHost) }
    }

    @MainActor
    static func importCookies(from rawText: String, into space: Space) async throws -> Int {
        let parsed = try parseCookies(from: rawText)
        let allowed = filterCookies(parsed, for: space.ai, customHost: space.customHost)
        guard !allowed.isEmpty else {
            throw ImportError.noMatchingDomainCookies(space.ai.label)
        }
        let dataStore = WKWebsiteDataStore(forIdentifier: space.dataStoreID)
        let cookieStore = dataStore.httpCookieStore
        var imported = 0
        var httpOnlyCount = 0
        for item in allowed {
            var props: [HTTPCookiePropertyKey: Any] = [
                .domain: item.domain,
                .path: item.path.isEmpty ? "/" : item.path,
                .name: item.name,
                .value: item.value,
            ]
            if item.secure {
                props[.secure] = "TRUE"
            }
            if item.httpOnly {
                props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE"
            }
            if let expires = item.expiresDate {
                props[.expires] = expires
            }
            if let cookie = HTTPCookie(properties: props) {
                await cookieStore.setCookie(cookie)
                imported += 1
                if item.httpOnly { httpOnlyCount += 1 }
            }
        }
        guard imported > 0 else {
            throw ImportError.noMatchingDomainCookies(space.ai.label)
        }
        RuntimeAuditLog.shared.record(
            module: "CookieImport",
            status: .ok,
            detail: "ai=\(space.ai.rawValue) imported=\(imported) httpOnly=\(httpOnlyCount)"
        )
        return imported
    }

    private static func parseNetscape(_ text: String) -> [ParsedCookie] {
        var result: [ParsedCookie] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            // Netscape 格式允许 #HttpOnly_ 前缀，普通 # 开头为注释
            let isHttpOnly = line.hasPrefix("#HttpOnly_")
            let normalized: String
            if isHttpOnly {
                normalized = String(line.dropFirst("#HttpOnly_".count))
            } else if line.hasPrefix("#") {
                continue
            } else {
                normalized = line
            }
            let cols = normalized.components(separatedBy: "\t")
            guard cols.count >= 7 else { continue }
            let domain = cols[0].trimmingCharacters(in: .whitespaces)
            let path = cols[2].trimmingCharacters(in: .whitespaces)
            let secure = cols[3].trimmingCharacters(in: .whitespaces).uppercased() == "TRUE"
            let expEpoch = TimeInterval(cols[4].trimmingCharacters(in: .whitespaces)) ?? 0
            let name = cols[5]
            let value = cols[6...].joined(separator: "\t")
            guard !domain.isEmpty, !name.isEmpty else { continue }
            let expiresDate = expEpoch > 0 ? Date(timeIntervalSince1970: expEpoch) : nil
            result.append(ParsedCookie(
                domain: domain,
                path: path.isEmpty ? "/" : path,
                secure: secure,
                httpOnly: isHttpOnly,
                expiresDate: expiresDate,
                name: name,
                value: value
            ))
        }
        return result
    }

    private static func parseJSON(_ text: String) -> [ParsedCookie]? {
        guard let data = text.data(using: .utf8),
              let raw = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let items: [[String: Any]]
        if let arr = raw as? [[String: Any]] {
            items = arr
        } else if let dict = raw as? [String: Any], let arr = dict["cookies"] as? [[String: Any]] {
            items = arr
        } else {
            return nil
        }
        var result: [ParsedCookie] = []
        for item in items {
            guard let domain = item["domain"] as? String, !domain.isEmpty,
                  let name = item["name"] as? String, !name.isEmpty,
                  let value = item["value"] as? String else { continue }
            let path = (item["path"] as? String) ?? "/"
            let secure = (item["secure"] as? Bool) ?? false
            let httpOnly = (item["httpOnly"] as? Bool) ?? (item["httponly"] as? Bool) ?? false
            let expEpoch = (item["expirationDate"] as? Double)
                ?? (item["expires"] as? Double)
                ?? 0
            let expiresDate = expEpoch > 0 ? Date(timeIntervalSince1970: expEpoch) : nil
            result.append(ParsedCookie(
                domain: domain,
                path: path.isEmpty ? "/" : path,
                secure: secure,
                httpOnly: httpOnly,
                expiresDate: expiresDate,
                name: name,
                value: value
            ))
        }
        return result
    }
}
