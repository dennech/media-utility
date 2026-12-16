import Foundation

/// Resolve only known media shorteners, before the user can authorize a site session.
struct ShortLink: Sendable {
    private let source: URL
    private let service: SupportedService

    init?(_ url: URL) {
        guard let host = Self.secureHost(url) else { return nil }
        switch host {
        case "r2be.ru": service = .rutube
        case "vm.tiktok.com", "vt.tiktok.com": service = .tiktok
        case "on.soundcloud.com": service = .soundcloud
        default: return nil
        }
        source = url
    }

    private static func secureHost(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
              url.user == nil, url.password == nil else { return nil }
        return url.host(percentEncoded: true)?.lowercased()
    }

    private var invalidRedirect: DownloadError {
        .metadataFailed("Couldn’t open this short link safely. Paste the full link from \(service.displayName).")
    }

    func resolve() async throws -> URL {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        let session = URLSession(configuration: config, delegate: StopRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        do {
            return try await resolve { url in
                // r2be.ru rejects HEAD. Read only the GET response headers.
                let (bytes, response) = try await session.bytes(from: url)
                bytes.task.cancel()
                guard let http = response as? HTTPURLResponse,
                      [301, 302, 303, 307, 308].contains(http.statusCode),
                      let location = http.value(forHTTPHeaderField: "Location"),
                      let target = URL(string: location, relativeTo: url) else { throw invalidRedirect }
                return target.absoluteURL
            }
        } catch let error as URLError {
            if error.code == .cancelled { throw DownloadError.interrupted }
            switch error.code {
            case .serverCertificateHasBadDate, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid, .secureConnectionFailed:
                throw DownloadError.certificateVerificationFailed
            default:
                throw DownloadError.metadataFailed("Couldn’t reach the short link. Check your connection or paste the full media link.")
            }
        }
    }

    func resolve(redirect: (URL) async throws -> URL) async throws -> URL {
        var current = source
        var visited = Set<URL>()
        for _ in 0..<4 {
            try Task.checkCancellation()
            guard visited.insert(current).inserted else { throw invalidRedirect }
            let target = try await redirect(current)
            guard let host = Self.secureHost(target) else { throw invalidRedirect }
            if let next = ShortLink(target), next.service == service {
                current = target
                continue
            }
            switch (service, host) {
            case (.rutube, "rutube.ru"), (.rutube, "www.rutube.ru"):
                guard var parts = URLComponents(url: target, resolvingAgainstBaseURL: false) else { throw invalidRedirect }
                parts.host = "rutube.ru"
                parts.port = nil
                guard let url = parts.url else { throw invalidRedirect }
                return url
            case (.tiktok, "www.tiktok.com"), (.tiktok, "m.tiktok.com"), (.tiktok, "tiktok.com"),
                 (.soundcloud, "soundcloud.com"), (.soundcloud, "www.soundcloud.com"), (.soundcloud, "m.soundcloud.com"):
                return target
            default:
                throw invalidRedirect
            }
        }
        throw invalidRedirect
    }
}

private final class StopRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
