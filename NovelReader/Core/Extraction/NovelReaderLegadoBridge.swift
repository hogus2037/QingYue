import Foundation
import WebKit
@_exported import LegadoJSKit
@_exported import LegadoKit

/// Connects `LegadoKit` / `LegadoJSKit` runtime callbacks (`java.ajax`, `java.webView`, `cookie`, `source.variable`)
/// to NovelReader's shared `WKWebsiteDataStore`, `WebSessionManager`, and persistent `UserDefaults` storage.
enum NovelReaderLegadoBridge {
    private static let networkBridge = HostNetworkBridge()
    private static let storageBridge = HostStorageBridge()

    static func install() {
        LegadoRuleEngine.configure(
            networkBridge: networkBridge,
            storageBridge: storageBridge
        )
    }

    // MARK: - Network Bridge

    private final class HostNetworkBridge: LegadoNetworkBridge, @unchecked Sendable {
        private let session: URLSession

        var userAgent: String { HTTPExecutor.defaultMobileUA }

        init() {
            let cfg = URLSessionConfiguration.default
            cfg.timeoutIntervalForRequest = 12
            cfg.timeoutIntervalForResource = 20
            self.session = URLSession(configuration: cfg)
        }

        func performRequest(_ request: LegadoHTTPRequest, timeoutSeconds: TimeInterval) -> LegadoHTTPResponse {
            guard let url = URL(string: request.url),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                return LegadoHTTPResponse(url: request.url, statusCode: 0, body: "")
            }

            let clampedTimeout = min(max(3, timeoutSeconds), 8)
            var urlReq = URLRequest(url: url, timeoutInterval: clampedTimeout)
            urlReq.httpMethod = request.method.uppercased()
            urlReq.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            for (k, v) in request.headers {
                urlReq.setValue(v, forHTTPHeaderField: k)
            }

            // Attach shared WebKit cookies (e.g. cf_clearance) when safely off MainThread
            if urlReq.value(forHTTPHeaderField: "Cookie") == nil {
                let cookieStr = NovelReaderLegadoBridge.storageBridge.getCookie(for: url.absoluteString)
                if !cookieStr.isEmpty {
                    urlReq.setValue(cookieStr, forHTTPHeaderField: "Cookie")
                }
            }

            if let body = request.body, urlReq.httpMethod != "GET" && urlReq.httpMethod != "HEAD" {
                urlReq.httpBody = LegadoJSUtilities.encodeString(body, charset: request.charset)
                if urlReq.value(forHTTPHeaderField: "Content-Type") == nil {
                    urlReq.setValue("application/x-www-form-urlencoded; charset=\(request.charset)", forHTTPHeaderField: "Content-Type")
                }
            }

            let sem = DispatchSemaphore(value: 0)
            var result = LegadoHTTPResponse(url: url.absoluteString, statusCode: 0, body: "")

            let task = session.dataTask(with: urlReq) { data, response, _ in
                let http = response as? HTTPURLResponse
                let finalURL = response?.url?.absoluteString ?? url.absoluteString
                let statusCode = http?.statusCode ?? 0
                var respHeaders: [String: String] = [:]
                if let allHeaders = http?.allHeaderFields {
                    for (k, v) in allHeaders {
                        respHeaders[String(describing: k)] = String(describing: v)
                    }
                }
                let decoded = data.map { LegadoJSUtilities.decodeData($0, charset: request.charset) } ?? ""
                result = LegadoHTTPResponse(url: finalURL, statusCode: statusCode, body: decoded, headers: respHeaders)
                sem.signal()
            }
            task.resume()
            if sem.wait(timeout: .now() + clampedTimeout + 0.5) == .timedOut {
                task.cancel()
            }
            return result
        }

        func evaluateInWebView(html: String?, url: String?, js: String?) -> String? {
            guard !Thread.isMainThread, let urlStr = url, let targetURL = URL(string: urlStr) else {
                return nil
            }
            let sem = DispatchSemaphore(value: 0)
            var fetched: String?
            Task { @MainActor in
                if let (pageHTML, _) = try? await WebSessionManager.shared.fetchHTML(url: targetURL, timeoutSeconds: 9, highPriority: false) {
                    fetched = pageHTML
                }
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 10)
            return fetched
        }
    }

    // MARK: - Storage Bridge (WebKit Cookies + UserDefaults Source Variables + Memory Cache)

    private final class HostStorageBridge: LegadoStorageBridge, @unchecked Sendable {
        private let memory = InMemoryLegadoStorageBridge()
        private let sourceVarPrefix = "legado.sourceVar."

        func getCookie(for urlOrTag: String) -> String {
            let mem = memory.getCookie(for: urlOrTag)
            guard !Thread.isMainThread else { return mem }

            let host = URL(string: urlOrTag)?.host?.lowercased()
                ?? urlOrTag.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !host.isEmpty else { return mem }

            let sem = DispatchSemaphore(value: 0)
            var webKitCookieHeader = ""
            Task { @MainActor in
                let all = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
                let matching = all.filter { cookie in
                    let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    return host == domain || host.hasSuffix("." + domain)
                }
                webKitCookieHeader = matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 1.5)

            if webKitCookieHeader.isEmpty { return mem }
            if mem.isEmpty { return webKitCookieHeader }
            return "\(webKitCookieHeader); \(mem)"
        }

        func setCookie(_ cookie: String, for urlOrTag: String) {
            memory.setCookie(cookie, for: urlOrTag)
        }

        func removeCookie(for urlOrTag: String) {
            memory.removeCookie(for: urlOrTag)
        }

        func getCache(key: String) -> String? {
            memory.getCache(key: key)
        }

        func putCache(key: String, value: String, ttlSeconds: Int) {
            memory.putCache(key: key, value: value, ttlSeconds: ttlSeconds)
        }

        func deleteCache(key: String) {
            memory.deleteCache(key: key)
        }

        func getSourceVariable(sourceUrl: String) -> String {
            UserDefaults.standard.string(forKey: sourceVarPrefix + sourceUrl) ?? ""
        }

        func setSourceVariable(_ value: String, sourceUrl: String) {
            UserDefaults.standard.set(value, forKey: sourceVarPrefix + sourceUrl)
        }
    }
}
