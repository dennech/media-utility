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
        for host in ["www.tiktok.com", "x.com", "twitter.com", "x.com.example.invalid", "example.invalid",
                     "www.youtube.com", "user@x.com", "www.tiktok.com:8443"] {
            let url = URL(string: "https://" + host + "/video")!
            let denied = coordinator.requestError("ERROR: HTTP Error 403", url: url, stage: .download, access: session)
            precondition(denied.permitsAnonymousRetry(for: url.absoluteString) == ["www.tiktok.com", "x.com", "twitter.com"].contains(host))
            precondition(!denied.permitsAnonymousRetry(for: url.absoluteString + "?different"))
            for problem in ["ERROR: HTTP Error 429", "ERROR: login required", "ERROR: CERTIFICATE_VERIFY_FAILED"] {
                let issue = coordinator.requestError(problem, url: url, stage: .metadata, access: session)
                precondition(!issue.permitsAnonymousRetry(for: url.absoluteString))
            }
        }
        precondition(DownloadCoordinator.vimeoPlayerFallbackURL(for: URL(string: "https://vimeo.com/22439234")!)?.absoluteString == "https://player.vimeo.com/video/22439234")
        precondition(DownloadCoordinator.vimeoPlayerFallbackURL(for: URL(string: "https://www.vimeo.com/22439234/")!)?.absoluteString == "https://player.vimeo.com/video/22439234")
        for invalid in ["http://vimeo.com/22439234", "https://vimeo.com/22439234/abcdef",
                        "https://vimeo.com.example.invalid/22439234", "https://vimeo.com:8443/22439234",
                        "https://player.vimeo.com/video/22439234"] {
            precondition(DownloadCoordinator.vimeoPlayerFallbackURL(for: URL(string: invalid)!) == nil)
        }
        let drmErr = coordinator.requestError("ERROR: This format is DRM protected", url: target, stage: .download, access: .anonymous)
        if case .unsupportedFormat(let msg) = drmErr { precondition(msg.contains("DRM")) } else { preconditionFailure("Expected DRM error") }
        _ = coordinator.requestCancellation()
        do {
            _ = try await coordinator.resolveMediaURL(short) { _ in }
            preconditionFailure("Canceled sign-in continued")
        } catch DownloadError.interrupted {}
        print("Passed anonymous 403 retry, consent scope, cancellation, redaction and network error checks.")
    }

    // Exercise the real selection and retry path without a network connection or a browser.
    static func checkPublicStreams(in root: URL) async throws {
        let fixture = root.appendingPathComponent("fixture")
        let log = root.appendingPathComponent("attempts")
        let script = #"""
        #!/bin/sh
        set -eu
        base="$(dirname "$0")"
        strict=no
        native=no
        while [ "$#" -gt 0 ]; do
          case "$1" in
            -f) shift; selection="$1" ;;
            -o) shift; target="$1" ;;
            --abort-on-unavailable-fragments) strict=yes ;;
            --downloader) shift; [ "$1" = "native" ] && native=yes ;;
            --cookies) exit 91 ;;
          esac
          shift
        done
        test ! -e "$target.part"
        touch "$target.part"
        echo "$selection $strict $native" >> "$base/attempts"
        cat "$base/denial" >&2
        exit 1
        """#
        try script.write(to: fixture, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
        let tools = Toolchain(runtime: fixture, deno: nil, python: fixture, ytDlp: fixture,
                              ffmpeg: fixture, ffprobe: fixture, ytDlpVersion: "test", trustState: .trusted("fixture"))
        let json = #"""
        {"original_language":"en","formats":[
          {"format_id":"137","protocol":"https","height":1080,"width":1920,"vcodec":"avc1","acodec":"none"},
          {"format_id":"140","protocol":"https","vcodec":"none","acodec":"mp4a","abr":128,"language":"en"},
          {"format_id":"270","protocol":"m3u8_native","height":1080,"width":1920,"vcodec":"avc1","acodec":"none"},
          {"format_id":"233","protocol":"m3u8_native","vcodec":"none","acodec":"mp4a","tbr":48,"language":"en"},
          {"format_id":"234","protocol":"m3u8_native","vcodec":"none","acodec":"mp4a","tbr":128,"language":"en"},
          {"format_id":"other","protocol":"m3u8_native","vcodec":"none","acodec":"mp4a","tbr":192,"language":"fr"}
        ]}
        """#
        let site = URL(string: "https://www.youtube.com/watch?v=abcdefghijk")!
        let forbidden = "ERROR: unable to download video data: HTTP Error 403: Forbidden"
        func attempts(_ mode: DownloadMode, data: String? = nil, address: URL? = nil, failure: String? = nil) async throws -> [String] {
            try Data().write(to: log)
            try Data((failure ?? forbidden).utf8).write(to: root.appendingPathComponent("denial"))
            let original = root.appendingPathComponent("existing." + mode.fileExtension)
            try Data("original".utf8).write(to: original)
            let url = address ?? site
            let metadata = try JSONDecoder().decode(VideoMetadata.self, from: Data((data ?? json).utf8))
            let request = PreparedDownload(requestURL: url, metadata: metadata, cookieAccessMode: .anonymous,
                                           toolchain: tools, sourceKind: .video, service: SupportedService(url: url))
            do {
                _ = try await DownloadCoordinator().performDownload(prepared: request, mode: mode,
                    videoSettings: .init(preset: .high, preserveOriginalWhenPossible: true),
                    destination: SaveDestination(original)) { _ in }
                preconditionFailure("A failed attempt was published")
            } catch DownloadError.authenticationRequired(let challenge) {
                precondition(challenge.requestURL == url && challenge.stage == .download)
            } catch DownloadError.certificateVerificationFailed {
                precondition(failure?.contains("CERTIFICATE_VERIFY_FAILED") == true)
            } catch DownloadError.downloadFailed(let reason) {
                precondition(reason.contains("429"))
            }
            let kept = try Data(contentsOf: original)
            precondition(kept == Data("original".utf8))
            return try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        }
        let movie = try await attempts(.videoMov)
        let sound = try await attempts(.audioWav)
        guard movie.map({ $0.components(separatedBy: " ")[0] }) == ["137+140","270+234"],
              sound.map({ $0.components(separatedBy: " ")[0] }) == ["140","234"],
              movie.allSatisfy({ $0.hasSuffix(" yes yes") }),
              sound.allSatisfy({ $0.hasSuffix(" yes yes") }) else {
            print("Unexpected anonymous stream attempts", movie, sound)
            throw DownloadError.downloadFailed("Missing bounded public stream retry")
        }
        let lower = json.replacingOccurrences(of: #""m3u8_native","height":1080"#, with: #""m3u8_native","height":720"#)
        let restricted = json.replacingOccurrences(of: #""format_id":"270""#, with: #""format_id":"270","has_drm":"maybe""#)
        let noBitrate = json.replacingOccurrences(of: #""acodec":"mp4a","tbr":48"#, with: #""ext":"mp4","format_note":"Default, low""#)
            .replacingOccurrences(of: #""acodec":"mp4a","tbr":128"#, with: #""ext":"mp4","format_note":"Default, high""#)
        let alternate = try await attempts(.audioWav, data: noBitrate)
        precondition(alternate.last == "234 yes yes")
        let hlsSplit = #"""
        {"title":"HLS Split","formats":[
          {"format_id":"hls-vid","protocol":"m3u8_native","height":1080,"width":1920,"vcodec":"avc1","acodec":"none","ext":"mp4"},
          {"format_id":"hls-ad","protocol":"m3u8_native","vcodec":"none","ext":"mp4","language":"en","format_note":"English (AD)","source_preference":-2},
          {"format_id":"hls-aud","protocol":"m3u8_native","vcodec":"none","ext":"mp4","language":"en","format_note":"English"}
        ]}
        """#
        let hlsAttempt = try await attempts(.videoMov, data: hlsSplit, address: URL(string: "https://example.invalid/hls")!)
        precondition(hlsAttempt == ["hls-vid+hls-aud yes yes"])
        let singleDirect = try JSONDecoder().decode(
            VideoMetadata.self,
            from: Data(#"{"id":"clip","title":"Direct Clip","format_id":"mp4","ext":"mp4","protocol":"https"}"#.utf8)
        )
        precondition(singleDirect.formats.count == 1 && singleDirect.formats[0].formatID == "mp4")
        let singleAttempt = try await attempts(.videoMov,
            data: #"{"id":"clip","title":"Direct Clip","format_id":"mp4","ext":"mp4","protocol":"https"}"#,
            address: URL(string: "https://example.invalid/direct.mp4")!)
        precondition(singleAttempt == ["mp4 yes yes"])
        let noMatchingAudio = json.replacingOccurrences(of: #""tbr":48,"language":"en""#, with: #""tbr":48,"language":"fr""#)
            .replacingOccurrences(of: #""tbr":128,"language":"en""#, with: #""tbr":128,"language":"fr""#)
        for rows in [try await attempts(.videoMov, data: lower), try await attempts(.audioWav, data: noMatchingAudio),
                     try await attempts(.videoMov, data: restricted),
                     try await attempts(.videoMov, address: URL(string: "https://example.invalid/clip")!),
                     try await attempts(.videoMov, failure: "ERROR: login required"),
                     try await attempts(.videoMov, failure: "ERROR: HTTP Error 429"),
                     try await attempts(.videoMov, failure: "ERROR: CERTIFICATE_VERIFY_FAILED HTTP Error 403")] {
            precondition(rows.count == 1)
        }
        print("Passed equivalent HLS fallback, language, resolution, consent boundaries and destination integrity.")
    }

    static func checkTranscodeAndProcessIsolation(in root: URL) async throws {
        // Verify ProcessRunner isolates TMPDIR when requested and closes interactive stdin.
        let customTmp = root.appendingPathComponent("managed-tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: customTmp, withIntermediateDirectories: false)
        let envCheck = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", #"test ! -t 0 && printf '%s' "$TMPDIR""#],
            temporaryDirectory: customTmp
        )
        precondition(envCheck.exitCode == 0 && envCheck.stdout == customTmp.path)

        // Verify H.264 + Opus preserves original video (-c:v copy) and only re-encodes audio (-c:a aac).
        let fakeYtdlp = root.appendingPathComponent("fake-ytdlp")
        let fakeFfprobe = root.appendingPathComponent("fake-ffprobe")
        let fakeFfmpeg = root.appendingPathComponent("fake-ffmpeg")
        let ffmpegLog = root.appendingPathComponent("ffmpeg-args")
        let ytdlpScript = #"""
        #!/bin/sh
        set -eu
        while [ "$#" -gt 0 ]; do
          case "$1" in
            -o) shift; tmpl="$1" ;;
          esac
          shift
        done
        out="$(printf '%s' "$tmpl" | sed 's/%(ext)s/mkv/')"
        printf 'synthetic-mkv' > "$out"
        """#
        let ffprobeScript = #"""
        #!/bin/sh
        printf '{"streams":[{"index":0,"codec_type":"video","codec_name":"h264","disposition":{"default":1}},{"index":1,"codec_type":"audio","codec_name":"aac","disposition":{"default":0}},{"index":2,"codec_type":"audio","codec_name":"opus","disposition":{"default":1}}],"format":{"duration":"2.0"}}'
        """#
        let ffmpegScript = #"""
        #!/bin/sh
        set -eu
        base="$(dirname "$0")"
        printf '%s\n' "$@" > "$base/ffmpeg-args"
        for last do :; done
        printf 'synthetic-output' > "$last"
        # The converter has already created staged data when cancellation arrives.
        printf 'out_time_us=1000000\nprogress=continue\n' >&2
        if [ -f "$base/fail-conversion" ]; then
          printf 'ERROR: synthetic conversion failure\n' >&2
          exit 1
        fi
        """#
        for (url, body) in [(fakeYtdlp, ytdlpScript), (fakeFfprobe, ffprobeScript), (fakeFfmpeg, ffmpegScript)] {
            try body.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        let tools = Toolchain(runtime: fakeYtdlp, deno: nil, python: fakeYtdlp, ytDlp: fakeYtdlp,
                              ffmpeg: fakeFfmpeg, ffprobe: fakeFfprobe, ytDlpVersion: "test", trustState: .trusted("fixture"))
        let metadata = try JSONDecoder().decode(VideoMetadata.self, from: Data(#"""
        {"title":"H264 Opus","formats":[
          {"format_id":"v1","protocol":"https","height":1080,"width":1920,"vcodec":"avc1","acodec":"none"},
          {"format_id":"a1","protocol":"https","vcodec":"none","acodec":"opus","abr":160}
        ]}
        """#.utf8))
        let dest = root.appendingPathComponent("h264-opus.mov")
        let req = PreparedDownload(requestURL: URL(string: "https://example.invalid/watch")!, metadata: metadata,
                                   cookieAccessMode: .anonymous, toolchain: tools, sourceKind: .video, service: .generic)
        let coordinator = DownloadCoordinator()
        coordinator.startRequest()
        _ = try await coordinator.performDownload(
            prepared: req,
            mode: .videoMov,
            videoSettings: .init(preset: .high, preserveOriginalWhenPossible: true),
            destination: SaveDestination(dest)
        ) { _ in }
        let args = try String(contentsOf: ffmpegLog, encoding: .utf8).split(separator: "\n").map(String.init)
        precondition(args.contains("-nostdin"))
        let mapValues = zip(args, args.dropFirst()).filter { $0.0 == "-map" }.map(\.1)
        precondition(mapValues == ["0:0", "0:2"])
        precondition(args.contains("-c:v") && args[args.firstIndex(of: "-c:v")! + 1] == "copy")
        precondition(!args.contains("libx264"))
        precondition(args.contains("-c:a") && args[args.firstIndex(of: "-c:a")! + 1] == "aac")
        print("Passed H.264+Opus stream-copy, default-track mapping, -nostdin and isolated TMPDIR checks.")

        // Exercise the real coordinator, progress parser and staging/publish path,
        // rather than requiring a live media service for cancellation coverage.
        let failFlag = root.appendingPathComponent("fail-conversion")
        for mode in DownloadMode.allCases {
            let existing = root.appendingPathComponent("preserve." + mode.fileExtension)
            let original = Data("original-".utf8) + Data(mode.fileExtension.utf8)
            try original.write(to: existing)
            coordinator.startRequest()
            do {
                _ = try await coordinator.performDownload(
                    prepared: req, mode: mode,
                    videoSettings: .init(preset: .high, preserveOriginalWhenPossible: false),
                    destination: SaveDestination(existing)
                ) { update in
                    if let fraction = update.processingFraction, fraction > 0 && fraction < 1 {
                        _ = coordinator.requestCancellation()
                    }
                }
                preconditionFailure("Canceled conversion was published")
            } catch DownloadError.interrupted {}
            let afterCancellation = try Data(contentsOf: existing)
            precondition(afterCancellation == original)

            try Data().write(to: failFlag)
            coordinator.startRequest()
            do {
                _ = try await coordinator.performDownload(
                    prepared: req, mode: mode,
                    videoSettings: .init(preset: .high, preserveOriginalWhenPossible: false),
                    destination: SaveDestination(existing)
                ) { _ in }
                preconditionFailure("Failed conversion was published")
            } catch DownloadError.conversionFailed {}
            try FileManager.default.removeItem(at: failFlag)
            let afterFailure = try Data(contentsOf: existing)
            precondition(afterFailure == original)

            coordinator.startRequest()
            _ = try await coordinator.performDownload(
                prepared: req, mode: mode,
                videoSettings: .init(preset: .high, preserveOriginalWhenPossible: false),
                destination: SaveDestination(existing)
            ) { _ in }
            let afterSuccess = try Data(contentsOf: existing)
            precondition(afterSuccess == Data("synthetic-output".utf8))
            print("Passed cancellation during conversion, failed conversion and successful retry for", mode.fileExtension)
        }
    }

    static func main() async throws {
        try await checkShortLinks()
        try await checkSessionRequests()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try await checkPublicStreams(in: root)
        try await checkTranscodeAndProcessIsolation(in: root)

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
