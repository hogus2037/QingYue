import UIKit
import UniformTypeIdentifiers

@objc(ShareViewController)
final class ShareViewController: UIViewController {

    private static let metaPasteboardType = "org.qingyue.share.meta"
    private static let dataPasteboardType = "org.qingyue.share.data"

    private struct SharePayloadMeta: Codable {
        let token: String
        let filename: String
    }

    private let statusLabel = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let doneButton = UIButton(type: .system)
    private var hasStarted = false

    private static let fileTypePriority: [String] = [
        "org.idpf.epub-container",
        UTType.pdf.identifier,
        "public.cbz",
        "com.macitbetter.cbz-archive",
        UTType.json.identifier,
        UTType.plainText.identifier,
        UTType.zip.identifier,
        UTType.fileURL.identifier,
        UTType.package.identifier,
        UTType.data.identifier
    ]

    override func viewDidLoad() {
        super.viewDidLoad()
        setupUI()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !hasStarted else { return }
        hasStarted = true
        Task { await processSharedItems() }
    }

    private func setupUI() {
        view.backgroundColor = UIColor.black.withAlphaComponent(0.35)

        let card = UIView()
        card.backgroundColor = .secondarySystemBackground
        card.layer.cornerRadius = 16
        card.layer.cornerCurve = .continuous
        card.translatesAutoresizingMaskIntoConstraints = false

        spinner.startAnimating()
        spinner.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.text = "正在导入到轻阅…"
        statusLabel.font = .preferredFont(forTextStyle: .subheadline)
        statusLabel.textColor = .label
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 4
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        doneButton.setTitle("关闭", for: .normal)
        doneButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        doneButton.isHidden = true
        doneButton.addTarget(self, action: #selector(closeExtension), for: .touchUpInside)
        doneButton.translatesAutoresizingMaskIntoConstraints = false

        let stack = UIStackView(arrangedSubviews: [spinner, statusLabel, doneButton])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        card.addSubview(stack)
        view.addSubview(card)

        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 300),
            card.widthAnchor.constraint(greaterThanOrEqualToConstant: 210),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 22),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -20),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20)
        ])
    }

    @objc private func closeExtension() {
        extensionContext?.completeRequest(returningItems: nil)
    }

    // MARK: - Process Shared Items

    private func processSharedItems() async {
        guard let inputItems = extensionContext?.inputItems as? [NSExtensionItem] else {
            showFailure("未接收到分享内容")
            return
        }

        let providers = inputItems.flatMap { $0.attachments ?? [] }
        guard !providers.isEmpty else {
            showFailure("分享内容为空")
            return
        }

        // 1. Try loading a shared document / book file (EPUB, PDF, TXT, CBZ, JSON, or exploded EPUB folder)
        var lastError: String?
        for provider in providers {
            if let matchedType = Self.fileTypePriority.first(where: { provider.hasItemConformingToTypeIdentifier($0) }) {
                do {
                    if let payload = try await loadFilePayload(provider: provider, typeIdentifier: matchedType) {
                        let token = UUID().uuidString
                        let meta = SharePayloadMeta(token: token, filename: payload.filename)
                        let metaData = try JSONEncoder().encode(meta)

                        UIPasteboard.general.setItems(
                            [[
                                Self.metaPasteboardType: metaData,
                                Self.dataPasteboardType: payload.data
                            ]],
                            options: [
                                .localOnly: true,
                                .expirationDate: Date().addingTimeInterval(120)
                            ]
                        )

                        let handoffURL = URL(string: "qingyue://share-inbox?token=\(token)")!
                        if openHostApp(url: handoffURL) {
                            try? await Task.sleep(for: .milliseconds(250))
                            extensionContext?.completeRequest(returningItems: nil)
                        } else {
                            spinner.stopAnimating()
                            statusLabel.text = "已准备好导入「\(payload.filename)」，请打开「轻阅」自动完成导入。"
                            doneButton.isHidden = false
                        }
                        return
                    }
                } catch {
                    lastError = error.localizedDescription
                }
            }
        }

        // 2. Fallback: check for a shared web URL (e.g. Safari book source JSON or Apple Books Store link)
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let sharedURL = await loadWebURL(from: provider), !sharedURL.isFileURL {
                if sharedURL.host?.lowercased() == "books.apple.com" {
                    showFailure("Apple Books 商店购买的受保护图书仅分享商店链接，系统不允许导出原文件；自己导入的无 DRM 图书（EPUB / PDF）可直接分享到轻阅。")
                    return
                }
                var comps = URLComponents(string: "qingyue://import")!
                comps.queryItems = [URLQueryItem(name: "url", value: sharedURL.absoluteString)]
                if let handoff = comps.url, openHostApp(url: handoff) {
                    try? await Task.sleep(for: .milliseconds(250))
                    extensionContext?.completeRequest(returningItems: nil)
                    return
                }
            }
        }

        showFailure(lastError ?? "未检测到支持的图书或书源文件（TXT / EPUB / PDF / CBZ / JSON）")
    }

    private func showFailure(_ message: String) {
        spinner.stopAnimating()
        statusLabel.text = message
        doneButton.isHidden = false
    }

    // MARK: - Attachment Extraction

    private func loadFilePayload(
        provider: NSItemProvider,
        typeIdentifier: String
    ) async throws -> (filename: String, data: Data)? {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { sourceURL, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let sourceURL else {
                    continuation.resume(returning: nil)
                    return
                }

                // Read synchronously inside the callback before iOS deletes the temporary file.
                var filename = sourceURL.lastPathComponent
                if filename.isEmpty {
                    let ext = UTType(typeIdentifier)?.preferredFilenameExtension ?? "dat"
                    filename = "shared.\(ext)"
                }

                do {
                    var isDir: ObjCBool = false
                    let data: Data
                    if FileManager.default.fileExists(atPath: sourceURL.path, isDirectory: &isDir), isDir.boolValue {
                        data = try Self.zipDirectoryStore(at: sourceURL)
                    } else {
                        data = try Data(contentsOf: sourceURL)
                    }
                    guard !data.isEmpty else {
                        continuation.resume(returning: nil)
                        return
                    }
                    continuation.resume(returning: (filename, data))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func loadWebURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let str = item as? String, let url = URL(string: str) {
                    continuation.resume(returning: url)
                } else if let data = item as? Data, let str = String(data: data, encoding: .utf8), let url = URL(string: str) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// Packages an unzipped directory bundle (such as Apple Books exploded `.epub`) into an uncompressed ZIP archive.
    private static func zipDirectoryStore(at dirURL: URL) throws -> Data {
        let fm = FileManager.default
        let basePath = dirURL.standardizedFileURL.path
        guard let enumerator = fm.enumerator(
            at: dirURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw NSError(domain: "QingYueShare", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法读取共享图书目录"])
        }

        var entries: [(path: String, data: Data)] = []
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let fullPath = fileURL.standardizedFileURL.path
            var rel = fullPath.hasPrefix(basePath) ? String(fullPath.dropFirst(basePath.count)) : fileURL.lastPathComponent
            if rel.hasPrefix("/") { rel.removeFirst() }
            if let d = try? Data(contentsOf: fileURL) {
                entries.append((rel, d))
            }
        }
        return buildStoreZip(entries: entries)
    }

    private static func buildStoreZip(entries: [(path: String, data: Data)]) -> Data {
        var archive = Data()
        var centralDir = Data()

        func appendUInt16(_ data: inout Data, _ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendUInt32(_ data: inout Data, _ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func crc32(_ data: Data) -> UInt32 {
            var crc: UInt32 = 0xFFFF_FFFF
            for b in data {
                crc ^= UInt32(b)
                for _ in 0..<8 {
                    crc = (crc & 1) != 0 ? ((crc >> 1) ^ 0xEDB8_8320) : (crc >> 1)
                }
            }
            return ~crc
        }

        for item in entries {
            let pathData = Data(item.path.utf8)
            let localOffset = UInt32(archive.count)
            let crc = crc32(item.data)
            let size = UInt32(item.data.count)

            appendUInt32(&archive, 0x0403_4b50)
            appendUInt16(&archive, 20)
            appendUInt16(&archive, 0)
            appendUInt16(&archive, 0)
            appendUInt16(&archive, 0)
            appendUInt16(&archive, 0)
            appendUInt32(&archive, crc)
            appendUInt32(&archive, size)
            appendUInt32(&archive, size)
            appendUInt16(&archive, UInt16(pathData.count))
            appendUInt16(&archive, 0)
            archive.append(pathData)
            archive.append(item.data)

            appendUInt32(&centralDir, 0x0201_4b50)
            appendUInt16(&centralDir, 20)
            appendUInt16(&centralDir, 20)
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt32(&centralDir, crc)
            appendUInt32(&centralDir, size)
            appendUInt32(&centralDir, size)
            appendUInt16(&centralDir, UInt16(pathData.count))
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt16(&centralDir, 0)
            appendUInt32(&centralDir, 0)
            appendUInt32(&centralDir, localOffset)
            centralDir.append(pathData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDir.count)
        archive.append(centralDir)

        appendUInt32(&archive, 0x0605_4b50)
        appendUInt16(&archive, 0)
        appendUInt16(&archive, 0)
        appendUInt16(&archive, UInt16(entries.count))
        appendUInt16(&archive, UInt16(entries.count))
        appendUInt32(&archive, cdSize)
        appendUInt32(&archive, cdOffset)
        appendUInt16(&archive, 0)

        return archive
    }

    @discardableResult
    private func openHostApp(url: URL) -> Bool {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:], completionHandler: nil)
                return true
            }
            responder = current.next
        }
        return false
    }
}
