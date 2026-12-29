import Foundation
import WebKit

enum FetchError: LocalizedError {
    case invalidURL(String)
    case httpStatus(Int)
    case cloudflareChallenge(URL)
    case blocked
    case emptyContent
    case extractionFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let url): return "无效网址：\(url)"
        case .httpStatus(let code): return "服务器返回 HTTP \(code)"
        case .cloudflareChallenge: return "需要完成网站人机验证（Cloudflare）"
        case .blocked: return "网站已直接拒绝访问（Blocked）"
        case .emptyContent: return "页面未提取到正文内容"
        case .extractionFailed(let msg): return msg
        }
    }
}

final class HTTPExecutor: @unchecked Sendable {
    private let session: URLSession

    /// Safari version suffix derived from the running iOS version (e.g. "Version/18.6 Safari/604.1"),
    /// used by `WKWebViewConfiguration.applicationNameForUserAgent` so WebViews keep the real OS/WebKit UA.
    static let safariVersionSuffix: String = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "Version/\(v.majorVersion).\(v.minorVersion) Safari/604.1"
    }()

    /// Mobile Safari User-Agent aligned with the running iOS version so URLSession and WKWebView stay consistent.
    static let defaultMobileUA: String = {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let osToken = v.patchVersion > 0
            ? "\(v.majorVersion)_\(v.minorVersion)_\(v.patchVersion)"
            : "\(v.majorVersion)_\(v.minorVersion)"
        return "Mozilla/5.0 (iPhone; CPU iPhone OS \(osToken) like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/\(v.majorVersion).\(v.minorVersion) Mobile/15E148 Safari/604.1"
    }()

    init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        self.session = URLSession(configuration: config)
    }

    func fetch(_ spec: LegadoRequestSpec, timeoutSeconds: TimeInterval = 20, attachWebKitCookies: Bool = true) async throws -> (html: String, finalURL: URL) {
        guard let url = URL(string: spec.url),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw FetchError.invalidURL(spec.url)
        }

        var request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        request.httpMethod = spec.method
        request.setValue(Self.defaultMobileUA, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh;q=0.9,zh-TW;q=0.8", forHTTPHeaderField: "Accept-Language")

        for (k, v) in spec.headers {
            request.setValue(v, forHTTPHeaderField: k)
        }

        if let body = spec.body, spec.method != "GET" {
            request.httpBody = LegadoJSUtilities.encodeString(body, charset: spec.charset)
            if request.value(forHTTPHeaderField: "Content-Type") == nil {
                request.setValue("application/x-www-form-urlencoded; charset=\(spec.charset)", forHTTPHeaderField: "Content-Type")
            }
        }

        // Carry over cookies (including cf_clearance) from shared WKWebsiteDataStore when needed
        if attachWebKitCookies {
            let cookies = await readWebKitCookies(for: url)
            if !cookies.isEmpty {
                let cookieHeaders = HTTPCookie.requestHeaderFields(with: cookies)
                for (k, v) in cookieHeaders {
                    request.setValue(v, forHTTPHeaderField: k)
                }
            }
        }

        let (data, response) = try await session.data(for: request)
        let finalURL = response.url ?? url

        guard let http = response as? HTTPURLResponse else {
            throw FetchError.emptyContent
        }

        let html = decodeData(data, preferredCharset: spec.charset)
        let cfMitigated = http.value(forHTTPHeaderField: "cf-mitigated")?.lowercased()

        // Hard WAF block (e.g. "Sorry, you have been blocked" / Error 1020) cannot be solved via human challenge -> filter out immediately.
        if Self.looksLikeHardBlock(html: html) {
            throw FetchError.blocked
        }

        if cfMitigated == "challenge" || Self.looksLikeCloudflareChallenge(html: html, statusCode: http.statusCode) {
            throw FetchError.cloudflareChallenge(finalURL)
        }

        guard (200...299).contains(http.statusCode) else {
            throw FetchError.httpStatus(http.statusCode)
        }

        return (html, finalURL)
    }

    /// Detects permanent WAF / Cloudflare hard-block pages that offer no interactive CAPTCHA to solve.
    static func looksLikeHardBlock(html: String) -> Bool {
        let lower = html.lowercased()
        let hasInteractiveChallenge = lower.contains("challenges.cloudflare.com")
            || lower.contains("cf-turnstile")
            || lower.contains("_cf_chl_opt")
            || lower.contains("onloadturnstilecallback")
            || lower.contains("<title>just a moment...</title>")
        if hasInteractiveChallenge {
            return false
        }

        if lower.contains("sorry, you have been blocked")
            || lower.contains("you have been blocked")
            || lower.contains("why have i been blocked")
            || lower.contains("you are unable to access")
            || lower.contains("cf-error-details")
            || lower.contains("error 1020")
            || lower.contains("error 1006")
            || lower.contains("error 1007")
            || lower.contains("error 1008")
            || lower.contains("error 1015") {
            return true
        }
        if lower.contains("attention required") && lower.contains("cloudflare") {
            return true
        }
        if lower.contains("access denied") && (lower.contains("cloudflare") || lower.contains("error code")) {
            return true
        }
        return false
    }

    /// Detects solvable interactive Cloudflare / Turnstile human verification challenges.
    static func looksLikeCloudflareChallenge(html: String, statusCode: Int? = nil) -> Bool {
        if looksLikeHardBlock(html: html) {
            return false
        }
        let lower = html.lowercased()
        if lower.contains("challenges.cloudflare.com")
            || lower.contains("cf-turnstile")
            || lower.contains("_cf_chl_opt")
            || lower.contains("onloadturnstilecallback") {
            return true
        }
        if lower.contains("<title>just a moment...</title>")
            || lower.contains("enable javascript and cookies to continue")
            || lower.contains("verify you are human")
            || lower.contains("checking if the site connection is secure") {
            return true
        }
        return false
    }

    private func decodeData(_ data: Data, preferredCharset: String) -> String {
        if preferredCharset.contains("gb") {
            let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
            if let str = String(data: data, encoding: enc) { return str }
        }
        if preferredCharset.contains("big5") {
            let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))
            if let str = String(data: data, encoding: enc) { return str }
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        let gbEnc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        return String(data: data, encoding: gbEnc) ?? String(decoding: data, as: UTF8.self)
    }

    @MainActor
    private func readWebKitCookies(for url: URL) async -> [HTTPCookie] {
        let allCookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        guard let host = url.host?.lowercased() else { return [] }
        return allCookies.filter { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return host == domain || host.hasSuffix("." + domain)
        }
    }
}
