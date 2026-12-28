import Foundation
import CryptoKit
import UIKit
import WebKit

/// Memory + disk cover image cache that shares `WKWebsiteDataStore` cookies (including Cloudflare clearance) and Referer headers.
final class CoverImageCache: @unchecked Sendable {
    static let shared = CoverImageCache()

    private let memoryCache = NSCache<NSString, UIImage>()
    private let cacheDir: URL
    private let fileManager = FileManager.default
    private var inFlightTasks: [String: Task<UIImage?, Never>] = [:]
    private let lock = NSLock()

    private init() {
        memoryCache.countLimit = 120
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first!
        self.cacheDir = caches.appendingPathComponent("NovelReaderCovers", isDirectory: true)
        try? fileManager.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    func cachedImageSync(for urlString: String) -> UIImage? {
        if let mem = memoryCache.object(forKey: urlString as NSString) {
            return mem
        }
        let path = diskURL(for: urlString)
        if let data = try? Data(contentsOf: path), let img = UIImage(data: data) {
            memoryCache.setObject(img, forKey: urlString as NSString)
            return img
        }
        return nil
    }

    func loadImage(urlString: String, referer: String? = nil) async -> UIImage? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return nil }

        if let cached = cachedImageSync(for: trimmed) {
            return cached
        }

        let existingTask: Task<UIImage?, Never>? = lock.withLock { inFlightTasks[trimmed] }
        if let existingTask {
            return await existingTask.value
        }

        let task = Task<UIImage?, Never> { [weak self] in
            guard let self else { return nil }
            defer {
                self.lock.withLock { _ = self.inFlightTasks.removeValue(forKey: trimmed) }
            }

            if let data = await self.downloadImageData(url: url, referer: referer),
               let img = UIImage(data: data) {
                self.saveToCache(data: data, image: img, key: trimmed)
                return img
            }
            return nil
        }

        lock.withLock { inFlightTasks[trimmed] = task }
        return await task.value
    }

    private func downloadImageData(url: URL, referer: String?) async -> Data? {
        let cookies = await fetchSharedCookies(for: url)

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue(HTTPExecutor.defaultMobileUA, forHTTPHeaderField: "User-Agent")
        request.setValue("image/avif,image/webp,image/apng,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        if let referer, !referer.isEmpty {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        } else if let scheme = url.scheme, let host = url.host {
            request.setValue("\(scheme)://\(host)/", forHTTPHeaderField: "Referer")
        }

        if !cookies.isEmpty {
            let headers = HTTPCookie.requestHeaderFields(with: cookies)
            for (k, v) in headers {
                request.setValue(v, forHTTPHeaderField: k)
            }
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse,
               (200..<300).contains(http.statusCode),
               data.count > 200,
               UIImage(data: data) != nil {
                return data
            }
        } catch {
            // Fall through to WebView fetch fallback
        }

        // Fallback: fetch inside WebView context (handles strict CF/TLS/Referer checks)
        if let data = await WebSessionManager.shared.fetchImageData(url: url),
           data.count > 200,
           UIImage(data: data) != nil {
            return data
        }

        return nil
    }

    @MainActor
    private func fetchSharedCookies(for url: URL) async -> [HTTPCookie] {
        let store = WKWebsiteDataStore.default().httpCookieStore
        let all = await store.allCookies()
        guard let host = url.host?.lowercased() else { return [] }
        return all.filter { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return host == domain || host.hasSuffix("." + domain)
        }
    }

    private func saveToCache(data: Data, image: UIImage, key: String) {
        memoryCache.setObject(image, forKey: key as NSString)
        let path = diskURL(for: key)
        try? data.write(to: path, options: .atomic)
    }

    private func diskURL(for key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return cacheDir.appendingPathComponent("\(digest).img")
    }
}
