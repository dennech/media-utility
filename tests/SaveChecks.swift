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

    static func main() async throws {
        try await checkShortLinks()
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
