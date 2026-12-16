import Foundation

@main
struct SaveChecks {
    static func mustFail(_ action: () throws -> Void) {
        var failed = false
        do { try action() } catch { failed = true }
        precondition(failed)
    }

    static func checkShortLinks() async throws {
        let source = URL(string: "https://r2be.ru/example?r=wd")!
        let link = ShortLink(source)!
        let next = URL(string: "https://r2be.ru/second")!
        let destination = URL(string: "https://www.rutube.ru:443/video/synthetic/?t=1&x=a%2Bb")!
        var requests: [URL] = []
        let resolved = try await link.resolve { url in
            requests.append(url)
            return url == source ? next : destination
        }
        precondition(requests == [source, next])
        precondition(resolved.absoluteString == "https://rutube.ru/video/synthetic/?t=1&x=a%2Bb")
        precondition(SupportedService(url: resolved) == .rutube)
        precondition(ShortLink(resolved) == nil)
        for address in ["http://r2be.ru/id", "https://r2be.ru.example.invalid/id",
                        "https://r2be.ru:8443/id", "https://user@r2be.ru/id"] {
            precondition(ShortLink(URL(string: address)!) == nil)
        }
        for address in ["http://rutube.ru/video/id", "https://rutube.ru.example.invalid/id",
                        "https://user@rutube.ru/id", "https://rutube.ru:8443/id", "https://127.0.0.1/",
                        "https://vm.tiktok.com/id", "https://www.tiktok.com/id", source.absoluteString] {
            var count = 0
            do {
                _ = try await link.resolve { _ in
                    count += 1
                    return URL(string: address)!
                }
                preconditionFailure("Unexpected short link destination")
            } catch DownloadError.metadataFailed { precondition(count == 1) }
        }
        var hops = 0
        do {
            _ = try await link.resolve { _ in
                hops += 1
                return URL(string: "https://r2be.ru/hop\(hops)")!
            }
            preconditionFailure("Redirect limit was ignored")
        } catch DownloadError.metadataFailed { precondition(hops == 4) }

        for (input, target) in [("https://vm.tiktok.com/id", "https://www.tiktok.com/video/id"),
                                ("https://vt.tiktok.com/id", "https://m.tiktok.com/video/id"),
                                ("https://on.soundcloud.com/id", "https://soundcloud.com/artist/track")] {
            let short = ShortLink(URL(string: input)!)!
            let actual = try await short.resolve { _ in URL(string: target)! }
            precondition(actual.absoluteString == target)
        }
        let coordinator = DownloadCoordinator()
        do {
            _ = try await coordinator.prepareDownload(urlString: source.absoluteString,
                cookieAccessMode: .cookiesFile(URL(fileURLWithPath: "/unused"))) { _ in }
            preconditionFailure("An authenticated retry must use the resolved site")
        } catch DownloadError.invalidURL {}
        precondition(DownloadCoordinator.isCertificateError("ERROR: [SSL: CERTIFICATE_VERIFY_FAILED]"))
        precondition(!DownloadCoordinator.isCertificateError("ERROR: login required"))
        print("Passed short link, redirect boundary and certificate error checks.")
    }

    static func checkSessionRequests() async throws {
        let coordinator = DownloadCoordinator()
        let session = CookieAccessMode.cookiesFile(URL(fileURLWithPath: "/unused"))
        let short = "https://youtu.be/abcdefghijk"
        let target = try await coordinator.resolveMediaURL(short) { _ in }
        precondition(target.absoluteString == "https://www.youtube.com/watch?v=abcdefghijk")
        let authorized = try await coordinator.resolveMediaURL(target.absoluteString, cookieAccessMode: session) { _ in }
        precondition(authorized == target)
        for invalid in [short, "https://user@example.invalid/movie", "file:///example.mov"] {
            do {
                _ = try await coordinator.resolveMediaURL(invalid, cookieAccessMode: session) { _ in }
                preconditionFailure("Unresolved or invalid site accepted with cookies")
            } catch DownloadError.invalidURL {}
        }
        let insecure = URL(string: "http://example.invalid/movie")!
        do {
            _ = try await coordinator.resolveMediaURL(insecure.absoluteString, cookieAccessMode: session) { _ in }
            preconditionFailure("HTTP site accepted with cookies")
        } catch DownloadError.insecureSession {}
        for stage in [AuthChallengeStage.metadata, .download] {
            func problem(_ output: String, _ mode: CookieAccessMode = .anonymous, url: URL? = nil) -> DownloadError {
                coordinator.requestError(output, url: url ?? target, stage: stage, access: mode)
            }
            for denial in ["ERROR: unable to download video data: HTTP Error 403: Forbidden",
                           "ERROR: [generic] HTTP 403", "ERROR: 403 Forbidden"] {
                guard case .authenticationRequired(let prompt) = problem(denial) else {
                    preconditionFailure("Missing consent offer")
                }
                precondition(prompt.requestURL == target && prompt.stage == stage && prompt.promptMessage.contains("403"))
                guard case .insecureSession = problem(denial, url: insecure) else {
                    preconditionFailure("Offered cookies on HTTP")
                }
                let repeated = problem(denial, session)
                if case .authenticationRequired = repeated { preconditionFailure("Repeated 403 prompt") }
                precondition(repeated.localizedDescription.contains("403"))
                precondition(repeated.localizedDescription.contains("Download without cookies"))
            }
            for output in ["ERROR: HTTP Error 401: Unauthorized", "ERROR: Sign in to confirm you’re not a bot",
                           "ERROR: Private video. Use --cookies-from-browser"] {
                guard case .authenticationRequired = problem(output) else { preconditionFailure("Missing sign-in") }
            }
            for (output, hint) in [
                ("WARNING: HTTP Error 403\nERROR: HTTP Error 429: Too Many Requests", "429"),
                ("ERROR: [youtube] 403: Requested format is not available", "stream"),
                ("ERROR: HTTP Error 403\nERROR: HTTP Error 404: Not Found", "link"),
                ("ERROR: [SSL: CERTIFICATE_VERIFY_FAILED] HTTP Error 403", "secure connection"),
                ("ERROR: Connection timed out. Use --cookies-from-browser", "too long"),
                ("ERROR: HTTP Error 503", "later"),
                ("ERROR: unable to download webpage: nodename nor servname provided", "address"),
                ("ERROR: Connection reset by peer", "network"),
                ("ERROR: Unsupported URL: https://example.invalid/403?secret", "full link"),
                ("ERROR: Authorization: Bearer secret", "media tool"),
                ("ERROR: /private/var/folders/secret/session.txt", "media tool"),
                ("WARNING: HTTP Error 403", "failed")
            ] {
                let error = problem(output)
                switch (stage, error) {
                case (.metadata, .metadataFailed), (.download, .downloadFailed), (_, .certificateVerificationFailed): break
                default: preconditionFailure("Unexpected session offer or failure stage")
                }
                precondition(error.localizedDescription.contains(hint) && !error.localizedDescription.contains("secret"))
            }
        }
        _ = coordinator.requestCancellation()
        do {
            _ = try await coordinator.resolveMediaURL(short) { _ in }
            preconditionFailure("Canceled sign-in continued")
        } catch DownloadError.interrupted {}
        print("Passed anonymous 403 retry, consent scope, cancellation, redaction and network error checks.")
    }

    static func main() async throws {
        try await checkShortLinks()
        try await checkSessionRequests()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        try await withThrowingTaskGroup(of: Void.self) { children in
            for _ in 0..<32 {
                children.addTask {
                    let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/true"), arguments: [])
                    precondition(result.exitCode == 0)
                }
            }
            try await children.waitForAll()
        }

        let coordinator = DownloadCoordinator()
        for ext in ["mov", "wav"] {
            let original = root.appendingPathComponent("media." + ext)
            let stage = root.appendingPathComponent("stage." + ext)
            let old = Data("original".utf8)
            let new = Data("converted".utf8)
            try old.write(to: original)
            let destination = try SaveDestination(original)
            coordinator.startRequest()
            try Data().write(to: stage)
            mustFail { try coordinator.publish(staged: stage, to: destination) }
            try new.write(to: stage)
            _ = coordinator.requestCancellation()
            mustFail { try coordinator.publish(staged: stage, to: destination) }
            let afterCancel = try Data(contentsOf: original)
            precondition(afterCancel == old)
            coordinator.startRequest()
            try coordinator.publish(staged: stage, to: destination)
            let afterSuccess = try Data(contentsOf: original)
            precondition(afterSuccess == new)
            let competing = root.appendingPathComponent("racing." + ext)
            let absent = try SaveDestination(competing)
            try old.write(to: competing)
            try new.write(to: stage)
            mustFail { try coordinator.publish(staged: stage, to: absent) }
            let retained = try Data(contentsOf: competing)
            precondition(retained == old)
        }

        let short = URL(string: "https://youtu.be/abcdefghijk?t=7")!
        precondition(SupportedService.mediaURL(short).absoluteString == "https://www.youtube.com/watch?v=abcdefghijk&t=7")
        for string in ["https://youtu.be.example.invalid/abcdefghijk", "https://other.invalid/watch",
                       "https://www.youtube.com:8443/watch?v=abcdefghijk"] {
            let address = URL(string: string)!
            precondition(SupportedService.mediaURL(address) == address)
        }

        let source = root.appendingPathComponent("export")
        let target = root.appendingPathComponent("scoped")
        let rows = "# Netscape HTTP Cookie File\n.youtube.com\tTRUE\t/\tFALSE\t0\tselected\tfixture\nother.invalid\tFALSE\t/\tTRUE\t0\tomitted\tfixture\n"
        try Data(rows.utf8).write(to: source)
        try CookieFileValidator.writeScopedCopy(from: source, host: "www.youtube.com", to: target)
        let filtered = try String(contentsOf: target, encoding: .utf8)
        precondition(filtered.contains("www.youtube.com\tFALSE\t/\tTRUE") && !filtered.contains("omitted"))
        let untouched = try String(contentsOf: source, encoding: .utf8)
        precondition(untouched == rows)
        print("Passed MOV/WAV commit, cancellation, empty output, competing destination and scoped cookie checks.")

        if CommandLine.arguments.count >= 2 {
            let address = CommandLine.arguments[1]
            coordinator.startRequest()
            let media = try await coordinator.prepareDownload(urlString: address, cookieAccessMode: .anonymous) { _ in }
            for mode in DownloadMode.allCases {
                let file = root.appendingPathComponent("integration." + mode.fileExtension)
                let saved = try await coordinator.performDownload(prepared: media, mode: mode,
                    videoSettings: .init(preset: .high, preserveOriginalWhenPossible: true),
                    destination: SaveDestination(file)) { _ in }
                let info = try await ProcessRunner.run(executable: media.toolchain.ffprobe,
                    arguments: ["-v", "error", "-show_entries", "stream=codec_type,codec_name", "-of", "csv=p=0", saved.path])
                precondition(info.exitCode == 0 && info.stdout.contains(mode == .audioWav ? "pcm_s16le" : "video"))
                print("Verified", mode.fileExtension, info.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
                let successful = try Data(contentsOf: file)
                coordinator.startRequest()
                var cancelled = false
                do {
                    _ = try await coordinator.performDownload(prepared: media, mode: mode,
                        videoSettings: .init(preset: .high, preserveOriginalWhenPossible: false),
                        destination: SaveDestination(file)) { update in
                            if update.processingFraction != nil { _ = coordinator.requestCancellation() }
                        }
                } catch DownloadError.interrupted { cancelled = true }
                let afterCancel = try Data(contentsOf: file)
                precondition(cancelled && afterCancel == successful)
                print("Canceled conversion preserved", mode.fileExtension)
                coordinator.startRequest()
                if CommandLine.arguments.count == 3 {
                    let broken = try await coordinator.prepareDownload(urlString: CommandLine.arguments[2], cookieAccessMode: .anonymous) { _ in }
                    var failed = false
                    do {
                        _ = try await coordinator.performDownload(prepared: broken, mode: mode,
                            videoSettings: .init(preset: .high, preserveOriginalWhenPossible: true),
                            destination: SaveDestination(file)) { _ in }
                    } catch { failed = true }
                    let afterFailure = try Data(contentsOf: file)
                    precondition(failed && afterFailure == successful)
                    print("Failed conversion preserved", mode.fileExtension)
                }

            }
        }
    }
}
