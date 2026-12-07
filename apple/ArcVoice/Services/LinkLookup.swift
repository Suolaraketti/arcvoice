import Foundation
import ImageIO
import LinkPresentation
import UniformTypeIdentifiers

/// Looks up a book from a link she pasted: reads that one page, and the
/// cover picture it names, and nothing else. No account, no service in
/// between, nothing remembered: the page is asked for the way Safari would
/// ask for it, with no cookies kept afterwards.
///
/// Never throws for a page that could not be read. What went wrong comes
/// back in plain words with whatever was found, so she can always go on and
/// type the details herself. Only cancelling throws.
enum LinkLookup {

    struct Result: Sendable {
        /// The address she gave, tidied ("https://" added).
        var link: URL
        /// Where the page ended up after redirects (a short Amazon link
        /// becomes the book's page).
        var page: URL
        var details = LinkDetails()
        /// The cover picture's bytes, as downloaded.
        var picture: Data?
        /// Why nothing (or not everything) could be read, for the screen.
        var problem: String?

        /// The name the link is saved under.
        var label: String { LinkDetails.linkLabel(for: page, siteName: details.siteName) }
    }

    /// The largest page read: well above a store's book page, small enough
    /// that a wrong link (a video, a big file) stops quickly.
    static let pageLimit = 3 * 1024 * 1024
    static let pictureLimit = 12 * 1024 * 1024

    // MARK: - Links

    /// The first web address in what she pasted, which may be a whole
    /// message ("Request an ARC here: https://…"), with "https://" added
    /// if she typed it without.
    static func link(in text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        #if DEBUG
        if trimmed.hasPrefix("file://") { return URL(string: trimmed) }
        #endif
        if let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            let range = NSRange(trimmed.startIndex..., in: trimmed)
            for match in detector.matches(in: trimmed, range: range) {
                guard var url = match.url, url.scheme == "http" || url.scheme == "https" || url.scheme == nil else { continue }
                if url.scheme == nil, let full = URL(string: "https://" + url.absoluteString) { url = full }
                if url.host != nil { return url }
            }
        }
        // A bare "goodreads.com/book/…" the detector did not take.
        return ArcLink(label: "", url: trimmed).openable
    }

    // MARK: - Looking up

    static func lookUp(_ link: URL) async throws -> Result {
        var result = Result(link: link, page: link)
        let page: Download
        do {
            page = try await download(link, accept: "text/html,application/xhtml+xml;q=0.9,*/*;q=0.8", limit: pageLimit)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            result.problem = words(for: error)
            // Offline or a link that goes nowhere: the preview service
            // would fail the same way.
            if let error = error as? URLError, [.notConnectedToInternet, .cannotFindHost, .dataNotAllowed,
                                                .internationalRoamingOff, .unsupportedURL].contains(error.code) {
                return result
            }
            try await fallBack(&result)
            return result
        }
        result.page = page.url

        if page.isPicture {
            // A link straight to a picture: that is the cover.
            if TrackerPictures.canRead(page.data) { result.picture = page.data }
            return result
        }
        if let status = page.status, status >= 400 {
            result.problem = status == 404 || status == 410
                ? "That page doesn't exist anymore. Check the link."
                : "The site didn't let ArcVoice read this page."
            if status == 404 || status == 410 { return result }
        } else {
            let html = text(of: page)
            let pageURL = page.url
            result.details = await Task.detached(priority: .userInitiated) {
                LinkDetails.read(html, from: pageURL)
            }.value
        }
        try Task.checkCancellation()

        if result.details.title.isEmpty && result.details.imageURL == nil {
            try await fallBack(&result)
        }
        if result.picture == nil, let image = result.details.imageURL {
            result.picture = try await picture(at: image)
        }
        return result
    }

    /// For the entry screen: the picture the page at this link shows, if any.
    static func picture(forPageAt link: URL) async throws -> (picture: Data?, problem: String?) {
        let found = try await lookUp(link)
        return (found.picture, found.picture == nil ? (found.problem ?? "This page doesn't show a picture to use.") : nil)
    }

    /// When the page itself gave nothing: Apple's link previews (what
    /// Messages shows for a link) sometimes get a title and a picture
    /// where a plain request does not.
    private static func fallBack(_ result: inout Result) async throws {
        #if DEBUG
        if result.link.isFileURL || UserDefaults.standard.string(forKey: "ArcsLinkPage") != nil { return }
        #endif
        let provider = LPMetadataProvider()
        provider.timeout = 10
        let link = result.link
        let metadata: LPLinkMetadata
        do {
            metadata = try await withTaskCancellationHandler {
                try await provider.startFetchingMetadata(for: link)
            } onCancel: {
                provider.cancel()
            }
        } catch {
            try Task.checkCancellation()
            return
        }
        try Task.checkCancellation()
        if let title = metadata.title, !title.isEmpty {
            // Through the same tidying, so "Instagram" and "Log in" are dropped.
            let page = "<html><head><title>\(title.replacingOccurrences(of: "<", with: "&lt;"))</title></head></html>"
            let found = LinkDetails.read(page, from: metadata.url ?? link)
            if result.details.title.isEmpty { result.details.title = found.title }
            if result.details.author.isEmpty { result.details.author = found.author }
            if result.details.series.isEmpty { result.details.series = found.series }
            if result.details.description.isEmpty, !found.description.isEmpty {
                result.details.description = found.description
                result.details.hashtags = found.hashtags
                if result.details.release.isEmpty { result.details.release = found.release }
            }
        }
        if result.picture == nil, let provider = metadata.imageProvider {
            result.picture = await data(from: provider)
        }
        // Found after all: what went wrong first no longer matters.
        if !result.details.title.isEmpty || result.picture != nil { result.problem = nil }
    }

    private static func data(from provider: NSItemProvider) async -> Data? {
        await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                continuation.resume(returning: data.flatMap { TrackerPictures.canRead($0) ? $0 : nil })
            }
        }
    }

    /// The cover. A picture that cannot be had is not a problem worth
    /// mentioning: the rest of the details still are.
    private static func picture(at url: URL) async throws -> Data? {
        do {
            let found = try await download(url, accept: "image/*", limit: pictureLimit)
            guard (found.status ?? 200) < 400, TrackerPictures.canRead(found.data) else { return nil }
            return found.data
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    // MARK: - Downloading

    private struct Download: Sendable {
        var url: URL
        var data: Data
        var status: Int?
        var mimeType: String?
        var textEncoding: String?

        var isPicture: Bool { mimeType?.lowercased().hasPrefix("image/") == true }
    }

    /// Safari on a Mac, so sites send the same page a person sees. A phone's
    /// Safari gets cut-down pages from some stores.
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    private static func download(_ url: URL, accept: String, limit: Int) async throws -> Download {
        #if DEBUG
        // `-ArcsLinkPage <file>`: any page asked for is that saved page, for
        // checking the screen without the web.
        if !url.isFileURL, !accept.hasPrefix("image"),
           let saved = UserDefaults.standard.string(forKey: "ArcsLinkPage") {
            return Download(url: url, data: try Data(contentsOf: URL(fileURLWithPath: saved)), status: 200, mimeType: "text/html")
        }
        if url.isFileURL {
            // A saved page or picture (`-ArcsLink file://…`).
            let data = try Data(contentsOf: url)
            let isPicture = ["jpg", "jpeg", "png", "heic", "webp"].contains(url.pathExtension.lowercased())
            return Download(url: url, data: data, status: 200, mimeType: isPicture ? "image/jpeg" : "text/html")
        }
        #endif
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")

        let receiver = Receiver(limit: limit)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        configuration.waitsForConnectivity = false
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                receiver.start(task, continuation: continuation)
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// Collects a page as it arrives and stops at the size limit. Redirects
    /// are followed as URLSession does by default.
    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        // Touched on the session's own one-at-a-time queue; the
        // continuation, handed over from another thread, under the lock.
        private let limit: Int
        private var data = Data()
        private var response: HTTPURLResponse?
        private var plainResponse: URLResponse?
        private var reachedLimit = false
        private var tooBig = false
        private var continuation: CheckedContinuation<Download, Error>?
        private let lock = NSLock()

        init(limit: Int) { self.limit = limit }

        func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<Download, Error>) {
            lock.lock()
            self.continuation = continuation
            lock.unlock()
            task.resume()
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            plainResponse = response
            self.response = response as? HTTPURLResponse
            if response.expectedContentLength > Int64(limit) * 4 {
                // A film or an app, not a page or a picture.
                tooBig = true
                completionHandler(.cancel)
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            self.data.append(data)
            if self.data.count >= limit {
                reachedLimit = true
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            guard let continuation else { return }
            if let error, !reachedLimit {
                continuation.resume(throwing: tooBig ? LookupProblem.tooBig : error)
                return
            }
            let url = task.currentRequest?.url ?? task.originalRequest?.url ?? URL(fileURLWithPath: "/")
            continuation.resume(returning: Download(
                url: response?.url ?? url, data: data, status: response?.statusCode,
                mimeType: plainResponse?.mimeType, textEncoding: plainResponse?.textEncodingName))
        }
    }

    private enum LookupProblem: Error {
        case tooBig
    }

    // MARK: - Text

    /// The page's text in the encoding it names, else UTF-8.
    private static func text(of page: Download) -> String {
        var encodingName = page.textEncoding
        if encodingName == nil {
            // <meta charset="windows-1252"> near the top.
            let start = String(decoding: page.data.prefix(4096), as: UTF8.self)
            if let range = start.range(of: #"charset\s*=\s*["']?([A-Za-z0-9_\-]+)"#, options: [.regularExpression, .caseInsensitive]) {
                encodingName = start[range].split(separator: "=").last.map {
                    String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                }
            }
        }
        if let name = encodingName?.lowercased(), name != "utf-8", name != "utf8" {
            let cfEncoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if cfEncoding != kCFStringEncodingInvalidId {
                let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
                if let text = String(data: page.data, encoding: encoding) { return text }
            }
        }
        // Repairs a character cut in half at the size limit.
        return String(decoding: page.data, as: UTF8.self)
    }

    /// What went wrong, for her.
    static func words(for error: Error) -> String {
        if case LookupProblem.tooBig = error { return "That link is a large file, not a web page." }
        guard let error = error as? URLError else { return "The page couldn't be read." }
        switch error.code {
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
            return "You seem to be offline. Check your connection and try again."
        case .timedOut:
            return "The page took too long to answer."
        case .cannotFindHost, .dnsLookupFailed, .unsupportedURL, .badURL:
            return "That site couldn't be found. Check the link."
        case .cannotConnectToHost, .networkConnectionLost:
            return "The site didn't answer. Try again in a moment."
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
            return "The site's connection isn't secure, so ArcVoice didn't read it."
        case .httpTooManyRedirects, .redirectToNonExistentLocation:
            return "That link keeps sending ArcVoice somewhere else."
        default:
            return "The page couldn't be read."
        }
    }
}
