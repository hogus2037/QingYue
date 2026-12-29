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
    private var placeholderVerdicts: [String: Bool] = [:]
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
        if urlString.hasPrefix("file://"), let fileURL = URL(string: urlString),
           let data = try? Data(contentsOf: fileURL), let img = UIImage(data: data) {
            memoryCache.setObject(img, forKey: urlString as NSString)
            return img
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
        if url.isFileURL {
            return nil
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

    // MARK: - Placeholder cover detection

    /// Site assets that are obviously a generic "no cover" picture (skip downloading them at all).
    static func looksLikePlaceholderURL(_ urlString: String) -> Bool {
        let lower = urlString.lowercased()
        let markers = [
            "nocover", "no_cover", "no-cover", "nopic", "no_pic", "no-pic",
            "noimg", "no_img", "nobook", "default_cover", "defaultcover",
            "placeholder", "none.jpg", "none.png", "none.gif", "none.webp"
        ]
        return markers.contains { lower.contains($0) }
    }

    /// Detects near-blank / uniform "暂无封面" pictures so the UI can draw a generated cover instead.
    /// Result is memoized per URL because the analysis touches pixels.
    func isPlaceholderImage(_ image: UIImage, key: String) -> Bool {
        if let cached = lock.withLock({ placeholderVerdicts[key] }) { return cached }
        let verdict = Self.analyzeIsBlank(image)
        lock.withLock { placeholderVerdicts[key] = verdict }
        return verdict
    }

    private static func analyzeIsBlank(_ image: UIImage) -> Bool {
        let side = 24
        guard let cgImage = image.cgImage else { return false }
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels,
            width: side,
            height: side,
            bitsPerComponent: 8,
            bytesPerRow: side * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))

        var sum = 0.0
        var sumSq = 0.0
        let count = Double(side * side)
        for i in 0..<(side * side) {
            let r = Double(pixels[i * 4])
            let g = Double(pixels[i * 4 + 1])
            let b = Double(pixels[i * 4 + 2])
            let luma = 0.299 * r + 0.587 * g + 0.114 * b
            sum += luma
            sumSq += luma * luma
        }
        let mean = sum / count
        let variance = max(0, sumSq / count - mean * mean)
        let stdDev = variance.squareRoot()

        // Almost no detail at all, or a bright blank card with a faint watermark.
        if stdDev < 6 { return true }
        if mean > 225 && stdDev < 22 { return true }
        return false
    }

    private func saveToCache(data: Data, image: UIImage, key: String) {
        memoryCache.setObject(image, forKey: key as NSString)
        let path = diskURL(for: key)
        try? data.write(to: path, options: .atomic)
    }

    /// Total on-disk size of cached cover images, in bytes.
    func diskBytes() -> Int64 {
        let urls = (try? fileManager.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return urls.reduce(0) { sum, url in
            sum + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    /// Wipes memory + disk cover cache (covers are re-fetched lazily on next display).
    func clearAll() {
        lock.withLock {
            memoryCache.removeAllObjects()
            placeholderVerdicts.removeAll()
            inFlightTasks.removeAll()
        }
        let urls = (try? fileManager.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil)) ?? []
        for url in urls {
            try? fileManager.removeItem(at: url)
        }
    }

    private func diskURL(for key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return cacheDir.appendingPathComponent("\(digest).img")
    }
}
