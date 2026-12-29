import Foundation
import Security

struct WebDAVConfig: Codable, Equatable, Sendable {
    var serverURL: String
    var username: String
    var folderName: String
    var lastBackupAt: Double?

    static let defaultNutstoreURL = "https://dav.jianguoyun.com/dav/"

    static let empty = WebDAVConfig(
        serverURL: defaultNutstoreURL,
        username: "",
        folderName: "QingYue",
        lastBackupAt: nil
    )

    var isConfigured: Bool {
        !serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static let storageKey = "novel_reader.webdav_config.v1"

    static func load() -> WebDAVConfig {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(WebDAVConfig.self, from: data) else {
            return .empty
        }
        return decoded
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}

struct WebDAVBackupFile: Identifiable, Hashable, Sendable {
    var id: String { href }
    let name: String
    let href: String
    let size: Int64?
    let lastModified: Date?
}

enum WebDAVError: LocalizedError {
    case invalidURL
    case missingCredentials
    case unauthorized
    case httpStatus(Int, String)
    case emptyResponse

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "WebDAV 服务器地址格式无效"
        case .missingCredentials:
            return "请先填写 WebDAV 账号和应用密码"
        case .unauthorized:
            return "账号或应用密码认证失败（HTTP 401/403）"
        case .httpStatus(let code, let detail):
            return detail.isEmpty ? "WebDAV 请求失败（HTTP \(code)）" : "WebDAV 请求失败（HTTP \(code)：\(detail)）"
        case .emptyResponse:
            return "服务器返回空内容"
        }
    }
}

enum WebDAVKeychain {
    private static let service = "qingyue.webdav.credentials"
    private static let account = "default"

    static func savePassword(_ password: String) {
        let data = Data(password.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        guard !password.isEmpty else { return }

        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(attrs as CFDictionary, nil)
    }

    static func loadPassword() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

final class WebDAVClient: @unchecked Sendable {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func testConnection(config: WebDAVConfig, password: String) async throws {
        let baseURL = try normalizedBaseURL(from: config.serverURL)
        let authHeader = try makeBasicAuthHeader(username: config.username, password: password)

        var req = URLRequest(url: baseURL, timeoutInterval: 15)
        req.httpMethod = "PROPFIND"
        req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        req.setValue("0", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Self.propfindBody

        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw WebDAVError.emptyResponse
        }
        switch http.statusCode {
        case 200, 204, 207:
            return
        case 401, 403:
            throw WebDAVError.unauthorized
        default:
            throw WebDAVError.httpStatus(http.statusCode, HTTPURLResponse.localizedString(forStatusCode: http.statusCode))
        }
    }

    func ensureFolder(config: WebDAVConfig, password: String) async throws -> URL {
        let folderURL = try makeFolderURL(config: config)
        let authHeader = try makeBasicAuthHeader(username: config.username, password: password)

        var req = URLRequest(url: folderURL, timeoutInterval: 15)
        req.httpMethod = "MKCOL"
        req.setValue(authHeader, forHTTPHeaderField: "Authorization")

        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw WebDAVError.emptyResponse
        }
        // 201 Created, 405 Method Not Allowed (already exists), 301/200/204
        if [200, 201, 204, 301, 405].contains(http.statusCode) {
            return folderURL
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw WebDAVError.unauthorized
        }
        throw WebDAVError.httpStatus(http.statusCode, "创建目录失败")
    }

    func uploadBackup(data: Data, filename: String, config: WebDAVConfig, password: String) async throws {
        let folderURL = try await ensureFolder(config: config, password: password)
        let fileURL = folderURL.appendingPathComponent(filename)
        let authHeader = try makeBasicAuthHeader(username: config.username, password: password)

        var req = URLRequest(url: fileURL, timeoutInterval: 30)
        req.httpMethod = "PUT"
        req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = data

        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw WebDAVError.emptyResponse
        }
        if (200..<300).contains(http.statusCode) {
            return
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw WebDAVError.unauthorized
        }
        throw WebDAVError.httpStatus(http.statusCode, "上传备份失败")
    }

    func listBackups(config: WebDAVConfig, password: String) async throws -> [WebDAVBackupFile] {
        let folderURL = try makeFolderURL(config: config)
        let authHeader = try makeBasicAuthHeader(username: config.username, password: password)

        var req = URLRequest(url: folderURL, timeoutInterval: 20)
        req.httpMethod = "PROPFIND"
        req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Self.propfindBody

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw WebDAVError.emptyResponse
        }
        if http.statusCode == 404 {
            return []
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw WebDAVError.unauthorized
        }
        guard (200..<300).contains(http.statusCode) else {
            throw WebDAVError.httpStatus(http.statusCode, "拉取云端备份列表失败")
        }

        let files = Self.parsePropfindXML(data)
            .filter { $0.name.lowercased().hasSuffix(".json") }
            .sorted { lhs, rhs in
                if let l = lhs.lastModified, let r = rhs.lastModified, l != r {
                    return l > r
                }
                return lhs.name > rhs.name
            }
        return files
    }

    func downloadBackup(file: WebDAVBackupFile, config: WebDAVConfig, password: String) async throws -> Data {
        let baseURL = try normalizedBaseURL(from: config.serverURL)
        let authHeader = try makeBasicAuthHeader(username: config.username, password: password)

        let targetURL: URL
        if file.href.lowercased().hasPrefix("http://") || file.href.lowercased().hasPrefix("https://"),
           let direct = URL(string: file.href) {
            targetURL = direct
        } else if let resolved = URL(string: file.href, relativeTo: baseURL)?.absoluteURL {
            targetURL = resolved
        } else {
            let folderURL = try makeFolderURL(config: config)
            targetURL = folderURL.appendingPathComponent(file.name)
        }

        var req = URLRequest(url: targetURL, timeoutInterval: 30)
        req.httpMethod = "GET"
        req.setValue(authHeader, forHTTPHeaderField: "Authorization")

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw WebDAVError.emptyResponse
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw WebDAVError.unauthorized
        }
        guard (200..<300).contains(http.statusCode) else {
            throw WebDAVError.httpStatus(http.statusCode, "下载云端备份失败")
        }
        guard !data.isEmpty else {
            throw WebDAVError.emptyResponse
        }
        return data
    }

    // MARK: - Helpers

    private func normalizedBaseURL(from raw: String) throws -> URL {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw WebDAVError.invalidURL }
        if !trimmed.hasSuffix("/") { trimmed.append("/") }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw WebDAVError.invalidURL
        }
        return url
    }

    private func makeFolderURL(config: WebDAVConfig) throws -> URL {
        let baseURL = try normalizedBaseURL(from: config.serverURL)
        let cleanedFolder = config.folderName
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !cleanedFolder.isEmpty else { return baseURL }
        var folderURL = baseURL
        for component in cleanedFolder.split(separator: "/") {
            folderURL.appendPathComponent(String(component), isDirectory: true)
        }
        return folderURL
    }

    private func makeBasicAuthHeader(username: String, password: String) throws -> String {
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty, !password.isEmpty else {
            throw WebDAVError.missingCredentials
        }
        let token = Data("\(user):\(password)".utf8).base64EncodedString()
        return "Basic \(token)"
    }

    private static let propfindBody = Data("""
    <?xml version="1.0" encoding="utf-8" ?>
    <D:propfind xmlns:D="DAV:">
      <D:prop>
        <D:displayname/>
        <D:getcontentlength/>
        <D:getlastmodified/>
        <D:resourcetype/>
      </D:prop>
    </D:propfind>
    """.utf8)

    static func parsePropfindXML(_ data: Data) -> [WebDAVBackupFile] {
        let delegate = PropfindXMLDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.files
    }
}

private final class PropfindXMLDelegate: NSObject, XMLParserDelegate {
    var files: [WebDAVBackupFile] = []

    private var inResponse = false
    private var currentTag = ""
    private var currentText = ""

    private var href = ""
    private var displayName = ""
    private var contentLength: Int64?
    private var lastModified: Date?
    private var isCollection = false

    private static let rfc1123Formatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return df
    }()

    private static let isoFormatter = ISO8601DateFormatter()

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = localName(elementName)
        currentTag = local
        currentText = ""

        if local == "response" {
            inResponse = true
            href = ""
            displayName = ""
            contentLength = nil
            lastModified = nil
            isCollection = false
        } else if inResponse && local == "collection" {
            isCollection = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inResponse {
            currentText.append(string)
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = localName(elementName)
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        if inResponse {
            switch local {
            case "href":
                href = trimmed
            case "displayname":
                displayName = trimmed
            case "getcontentlength":
                contentLength = Int64(trimmed)
            case "getlastmodified":
                lastModified = Self.rfc1123Formatter.date(from: trimmed) ?? Self.isoFormatter.date(from: trimmed)
            case "response":
                if !isCollection && !href.isEmpty {
                    let fallbackName = URL(string: href)?.lastPathComponent.removingPercentEncoding
                        ?? href.split(separator: "/").last.map(String.init)?.removingPercentEncoding
                        ?? href
                    let name = displayName.isEmpty ? fallbackName : displayName
                    if !name.isEmpty {
                        files.append(WebDAVBackupFile(
                            name: name,
                            href: href,
                            size: contentLength,
                            lastModified: lastModified
                        ))
                    }
                }
                inResponse = false
            default:
                break
            }
        }
        currentText = ""
        currentTag = ""
    }

    private func localName(_ elementName: String) -> String {
        if let idx = elementName.lastIndex(of: ":") {
            return String(elementName[elementName.index(after: idx)...]).lowercased()
        }
        return elementName.lowercased()
    }
}
