"""Offline regression checks using synthetic, non-secret session values."""
import importlib.util
import os
from pathlib import Path
import sys
import tempfile
import unittest
from urllib.request import Request

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
import download_youtube as media


class RuntimeTests(unittest.TestCase):
    def setUp(self):
        # CI on Intel uses checksum-pinned standalone FFmpeg programs because
        # Homebrew no longer publishes Intel bottles. Only these tests override
        # tool discovery; the production CLI and default tests keep their
        # Homebrew provenance checks.
        directory = os.environ.get("MEDIA_UTILITY_TEST_FFMPEG_DIR")
        if not directory:
            return
        from unittest.mock import patch
        original = media.brew_tool
        tools = Path(directory).resolve(strict=True)
        paths = {name: (tools / name).resolve(strict=True) for name in ("ffmpeg", "ffprobe")}
        for path in paths.values():
            self.assertEqual(path.parent, tools)
            self.assertTrue(path.is_file() and os.access(path, os.X_OK))

        def test_tool(name, formula):
            if name in paths and formula == "ffmpeg":
                return paths[name]
            if name == "python3" and formula == "python":
                return Path(sys.executable).resolve(strict=True)
            return original(name, formula)

        patcher = patch.object(media, "brew_tool", side_effect=test_tool)
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_https_roots_are_verified_before_use(self):
        from unittest.mock import patch
        spec = importlib.util.spec_from_file_location("runtime", ROOT / "YouTubeUtilityApp/downloader_runtime.py")
        runtime = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(runtime)
        with tempfile.TemporaryDirectory() as temp, patch.dict(os.environ):
            engine, work = Path(temp) / "Engine", Path(temp) / "work"
            engine.mkdir()
            work.mkdir()
            source = engine / "ca-roots.pem"
            digest = runtime.hashlib.sha256(b"fixture").hexdigest()
            with self.assertRaises(SystemExit):
                runtime.configure_https(engine, work, digest)
            source.write_bytes(b"modified")
            with self.assertRaises(SystemExit):
                runtime.configure_https(engine, work, digest)
            self.assertFalse((work / "ca-roots.pem").exists())
            source.write_bytes(b"fixture")
            runtime.configure_https(engine, work, digest)
            source.write_bytes(b"modified")
            self.assertEqual(Path(os.environ["SSL_CERT_FILE"]).read_bytes(), b"fixture")
            self.assertEqual(Path(os.environ["SSL_CERT_DIR"]), work)

    def test_scoped_export(self):
        with tempfile.TemporaryDirectory() as tmp:
            src, dst = Path(tmp) / "in", Path(tmp) / "out"
            rows = ("# Netscape HTTP Cookie File\n"
                    "#HttpOnly_.youtube.com\tTRUE\t/\tFALSE\t0\tone\tfixture\n"
                    "youtube.com\tFALSE\t/\tTRUE\t0\ttwo\tfixture\n"
                    "other.invalid\tFALSE\t/\tTRUE\t0\tthree\tfixture\n")
            src.write_text(rows)
            media.write_scoped_cookies(src, "www.youtube.com", dst)
            self.assertEqual(dst.read_text().splitlines()[1:], ["#HttpOnly_www.youtube.com\tFALSE\t/\tTRUE\t0\tone\tfixture"])
            self.assertEqual(src.read_text(), rows)
            self.assertEqual(dst.stat().st_mode & 0o777, 0o600)

    def test_site_session_uses_only_its_own_profile_and_cookie_domains(self):
        from unittest.mock import patch
        from http.cookiejar import Cookie
        spec = importlib.util.spec_from_file_location("runtime", ROOT / "YouTubeUtilityApp/downloader_runtime.py")
        runtime = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(runtime)
        address = "https://media.example.invalid/watch"
        def cookie(domain, value, initial_dot):
            # Chrome's importer sets domain_specified=True even for host-only cookies.
            return Cookie(0, "id", value, None, False, domain, True, initial_dot, "/", True, True,
                          None, True, None, None, {}, False)
        with tempfile.TemporaryDirectory() as temp, patch.object(Path, "home", return_value=Path(temp)):
            with self.assertRaises(ValueError):
                runtime.site_profile(address)
            token = runtime.hashlib.sha256(b"media.example.invalid:443").hexdigest()
            root = Path(temp) / "Library/Application Support/Media Utility/Site Browsers" / token
            root.mkdir(mode=0o700, parents=True)
            (root / ".media-utility-site").write_text(token)
            alternate = Path(temp) / "unrelated"
            alternate.mkdir()
            (root / "Default").symlink_to(alternate)
            with self.assertRaises(ValueError):
                runtime.site_profile(address)
            (root / "Default").unlink()
            (root / "Default").mkdir()
            self.assertEqual(runtime.site_profile(address), (root / "Default").resolve())
            with self.assertRaises(ValueError):
                runtime.site_profile("https://media.example.invalid:8443/")
            dest = Path(temp) / "session.txt"
            runtime.write_site_session([cookie(".example.invalid", "selected", True),
                                        cookie("example.invalid", "unrelated", False),
                                        cookie("another.invalid", "unrelated", False)], address, dest)
            self.assertEqual(dest.read_text().splitlines()[1:], ["media.example.invalid\tFALSE\t/\tTRUE\t0\tid\tselected"])
            self.assertEqual(dest.stat().st_mode & 0o777, 0o600)
            with self.assertRaises(FileExistsError):
                runtime.write_site_session([cookie("media.example.invalid", "synthetic", False)], address, dest)

    def test_chrome_importer_respects_host_only_cookies(self):
        import subprocess
        command = media.yt_dlp_base_command(None)
        archive = command[command.index("-S") + 2]
        subprocess.run([command[0], "-I", "-S", "-B", __file__, "--chrome-cookies", archive], check=True)

    def test_anonymous_helper_policy_blocks_network_ffmpeg(self):
        import subprocess
        command = media.yt_dlp_base_command(None)
        archive = command[command.index("-S") + 2]
        subprocess.run([command[0], "-I", "-S", "-B", __file__, "--anonymous-policy", archive], check=True)

    def test_cli_base_flags_and_format_detection(self):
        cmd = media.yt_dlp_base_command(None)
        self.assertIn("--downloader", cmd)
        self.assertEqual(cmd[cmd.index("--downloader") + 1], "native")
        self.assertIn("--abort-on-unavailable-fragments", cmd)
        hls_ad = {"format_id": "ad", "vcodec": "none", "ext": "mp4", "protocol": "m3u8_native", "format_note": "English (AD)", "source_preference": -2}
        hls_audio = {"format_id": "aud", "vcodec": "none", "ext": "mp4", "protocol": "m3u8_native", "format_note": "English"}
        self.assertTrue(media.is_audio_only_format(hls_audio))
        self.assertEqual(media.pick_audio_format([hls_ad, hls_audio], "aac-first").format_id, "aud")
        storyboard = {"format_id": "sb0", "vcodec": "none", "acodec": "none", "ext": "mhtml", "protocol": "mhtml", "format_note": "audio storyboard"}
        self.assertFalse(media.is_audio_only_format(storyboard))
        self.assertEqual(media.vimeo_player_fallback_url("https://vimeo.com/22439234"), "https://player.vimeo.com/video/22439234")
        self.assertIsNone(media.vimeo_player_fallback_url("https://vimeo.com/22439234/hash"))
        self.assertIsNone(media.vimeo_player_fallback_url("http://vimeo.com/22439234"))

    def test_googlevideo_failover_policy(self):
        import subprocess
        command = media.yt_dlp_base_command(None)
        archive = command[command.index("-S") + 2]
        subprocess.run([command[0], "-I", "-S", "-B", __file__, "--ggc-failover", archive], check=True)

    def test_cli_aborts_on_missing_hls_fragment(self):
        import http.server
        import socketserver
        import subprocess
        import threading

        class MissingFragmentHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path == "/index.m3u8":
                    body = (
                        b"#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:1\n"
                        b"#EXTINF:1.0,\nseg1.ts\n#EXTINF:1.0,\nseg2.ts\n#EXTINF:1.0,\nseg3.ts\n#EXT-X-ENDLIST\n"
                    )
                    self.send_response(200)
                    self.send_header("Content-Type", "application/vnd.apple.mpegurl")
                    self.end_headers()
                    self.wfile.write(body)
                elif self.path in ("/seg1.ts", "/seg3.ts"):
                    self.send_response(200)
                    self.send_header("Content-Type", "video/mp2t")
                    self.end_headers()
                    self.wfile.write(b"\x47" + b"\x00" * 187)
                else:
                    self.send_response(404)
                    self.end_headers()

            def log_message(self, *args):
                pass

        with socketserver.TCPServer(("127.0.0.1", 0), MissingFragmentHandler) as server:
            port = server.server_address[1]
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                with tempfile.TemporaryDirectory() as tmp:
                    cmd = media.yt_dlp_base_command(None) + [
                        "--fragment-retries", "0", "-o", str(Path(tmp) / "out.%(ext)s"),
                        "--", f"http://127.0.0.1:{port}/index.m3u8",
                    ]
                    result = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                    self.assertNotEqual(result.returncode, 0)
            finally:
                server.shutdown()

    def test_cli_copies_h264_video_when_audio_is_opus(self):
        import subprocess
        from unittest.mock import patch

        ffmpeg = str(media.brew_tool("ffmpeg", "ffmpeg"))
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "h264_opus.mkv"
            target = Path(tmp) / "out.mov"
            subprocess.run([
                ffmpeg, "-nostdin", "-y", "-f", "lavfi", "-i", "testsrc=size=64x64:rate=10:duration=0.3",
                "-f", "lavfi", "-i", "sine=frequency=440:duration=0.3",
                "-f", "lavfi", "-i", "sine=frequency=880:duration=0.3",
                "-map", "0:v:0", "-map", "1:a:0", "-map", "2:a:0",
                "-c:v", "libx264", "-pix_fmt", "yuv420p",
                "-c:a:0", "aac", "-metadata:s:a:0", "language=fra", "-disposition:a:0", "0",
                "-c:a:1", "libopus", "-metadata:s:a:1", "language=eng", "-disposition:a:1", "default",
                str(source),
            ], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            recorded = []
            real_run = media.run_command

            def spy(command, capture_output=False):
                recorded.append(list(command))
                return real_run(command, capture_output=capture_output)

            with patch.object(media, "run_command", side_effect=spy):
                media.encode_mov(source, target, 18, "medium")
            ffmpeg_cmd = next(cmd for cmd in recorded if cmd[0] == "ffmpeg")
            self.assertIn("-nostdin", ffmpeg_cmd)
            mapped = [ffmpeg_cmd[i + 1] for i, tok in enumerate(ffmpeg_cmd) if tok == "-map"]
            self.assertEqual(mapped, ["0:0", "0:2"])
            self.assertEqual(ffmpeg_cmd[ffmpeg_cmd.index("-c:v") + 1], "copy")
            self.assertNotIn("libx264", ffmpeg_cmd)
            self.assertEqual(ffmpeg_cmd[ffmpeg_cmd.index("-c:a") + 1], "aac")
            out_streams = media.probe_streams(target)["streams"]
            self.assertEqual({s["codec_type"]: s["codec_name"] for s in out_streams}, {"video": "h264", "audio": "aac"})
            audio_out = next(s for s in out_streams if s["codec_type"] == "audio")
            self.assertEqual((audio_out.get("tags") or {}).get("language"), "eng")

    def test_existing_mov_survives_invalid_source(self):
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "media.mov"
            target.write_bytes(b"original")
            with self.assertRaises(Exception):
                media.convert_to_mov(Path(tmp) / "missing", target, 18, "medium", True)
            self.assertEqual(target.read_bytes(), b"original")

    def test_session_policy_in_isolated_child(self):
        import subprocess
        command = media.yt_dlp_base_command(None)
        archive = command[command.index("-S") + 2]
        subprocess.run([command[0], "-I", "-S", __file__, "--session", archive], check=True)

    def test_runtime_selects_compatible_youtube_player(self):
        import subprocess
        command = media.yt_dlp_base_command(None)
        archive = command[command.index("-S") + 2]
        subprocess.run([command[0], "-I", "-S", "-B", __file__, "--player", archive], check=True)


if __name__ == "__main__" and sys.argv[1:2] == ["--player"]:
    import runpy
    from unittest.mock import patch

    archive = sys.argv[2]
    sys.path.insert(0, archive)
    import yt_dlp
    from yt_dlp.extractor.youtube._video import YoutubeIE

    def check_player(arguments):
        options = yt_dlp.parse_options(arguments).ydl_opts
        with yt_dlp.YoutubeDL(options, auto_init=False) as downloader:
            extractor = YoutubeIE(downloader)
            for variant, expected in (("main", "tv"), ("tv_tcl", "tcl")):
                player_url = extractor._construct_player_url(player_id="deadbeef", variant=variant)
                assert extractor._get_player_id_variant_and_path(player_url)[1] == expected, player_url

    runtime = ROOT / "YouTubeUtilityApp/downloader_runtime.py"
    argv = [str(runtime), archive, "--ignore-config", "--no-remote-components", "--",
            "https://www.youtube.com/watch?v=abcdefghijk"]
    with patch.object(yt_dlp, "main", side_effect=check_player) as start, patch.object(sys, "argv", argv):
        runpy.run_path(str(runtime), run_name="__main__")
        start.assert_called_once()
elif __name__ == "__main__" and sys.argv[1:2] == ["--chrome-cookies"]:
    import sqlite3
    from unittest.mock import patch

    archive = sys.argv[2]
    sys.path.insert(0, archive)
    import yt_dlp.cookies as ytdlp_cookies
    spec = importlib.util.spec_from_file_location("media_runtime", ROOT / "YouTubeUtilityApp/downloader_runtime.py")
    runtime = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(runtime)

    class DummyDecryptor:
        _cookie_counts = {}
        def decrypt(self, encrypted_value):
            return encrypted_value.decode("utf-8")

    with tempfile.TemporaryDirectory() as temp:
        profile = Path(temp) / "Default"
        profile.mkdir()
        db = sqlite3.connect(profile / "Cookies")
        db.execute("CREATE TABLE meta (key TEXT, value TEXT)")
        db.execute("INSERT INTO meta VALUES ('version', '24')")
        db.execute("CREATE TABLE cookies (host_key TEXT, name TEXT, value TEXT, encrypted_value BLOB, path TEXT, expires_utc INTEGER, is_secure INTEGER)")
        db.execute("INSERT INTO cookies VALUES ('example.invalid', 'host_only', 'nope', X'', '/', 0, 1)")
        db.execute("INSERT INTO cookies VALUES ('.example.invalid', 'shared', 'ok', X'', '/', 0, 1)")
        db.commit()
        db.close()
        with patch.object(ytdlp_cookies, "get_cookie_decryptor", return_value=DummyDecryptor()):
            jar = ytdlp_cookies.extract_cookies_from_browser("chrome", profile=str(profile))
        dest = Path(temp) / "session.txt"
        runtime.write_site_session(jar, "https://www.example.invalid/watch", dest)
        rows = dest.read_text().splitlines()[1:]
        assert rows == ["www.example.invalid\tFALSE\t/\tTRUE\t0\tshared\tok"], rows
elif __name__ == "__main__" and sys.argv[1:2] == ["--anonymous-policy"]:
    import subprocess
    spec = importlib.util.spec_from_file_location("media_runtime", ROOT / "YouTubeUtilityApp/downloader_runtime.py")
    runtime = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(runtime)
    runtime.install_helper_policy(deno=None)
    try:
        subprocess.run(["ffmpeg", "-i", "https://example.invalid/live.m3u8"], check=False)
    except PermissionError:
        pass
    else:
        raise AssertionError("Anonymous network ffmpeg invocation was allowed")
elif __name__ == "__main__" and sys.argv[1:2] == ["--ggc-failover"]:
    import ssl
    from urllib.error import URLError
    from urllib.request import Request

    archive = sys.argv[2]
    sys.path.insert(0, archive)
    from yt_dlp.networking._urllib import HTTPHandler
    spec = importlib.util.spec_from_file_location("media_runtime", ROOT / "YouTubeUtilityApp/downloader_runtime.py")
    runtime = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(runtime)

    q_url = "https://rr1---sn-aaa-111.googlevideo.com/videoplayback?mn=sn-aaa-111,sn-bbb-222&itag=140"
    p_url = "https://rr2---sn-aaa-111.googlevideo.com/videoplayback/mn/sn-aaa-111,sn-bbb-222/file/seg.ts"
    assert runtime.googlevideo_fallback_host(q_url) == "rr1---sn-bbb-222.googlevideo.com"
    assert runtime.googlevideo_fallback_host(p_url) == "rr2---sn-bbb-222.googlevideo.com"
    for bad in [
        "http://rr1---sn-aaa-111.googlevideo.com/videoplayback?mn=sn-aaa-111,sn-bbb-222",
        "https://rr1---sn-aaa-111.googlevideo.com:8443/videoplayback?mn=sn-aaa-111,sn-bbb-222",
        "https://rr1---sn-aaa-111.googlevideo.com.example.invalid/videoplayback?mn=sn-aaa-111,sn-bbb-222",
        "https://rr1---sn-aaa-111.googlevideo.com/videoplayback?mn=sn-other,sn-bbb-222",
        "https://rr1---sn-aaa-111.googlevideo.com/videoplayback?mn=sn-aaa-111,evil.invalid",
    ]:
        assert runtime.googlevideo_fallback_host(bad) is None, bad

    seen = []
    def fake_open(self, connection, request, **kwargs):
        seen.append((request.host, dict(request.header_items())))
        if request.host == "rr1---sn-aaa-111.googlevideo.com":
            raise URLError(TimeoutError("The handshake operation timed out"))
        if request.host == "rr3---sn-cert-111.googlevideo.com":
            raise URLError(ssl.SSLCertVerificationError("certificate verify failed"))
        return request.host

    HTTPHandler.do_open = fake_open
    runtime.install_googlevideo_failover()
    def authed_req(url):
        req = Request(url, headers={"Authorization": "Bearer synthetic"})
        req.add_unredirected_header("Cookie", "selected=fixture")
        return req
    assert HTTPHandler.do_open(None, None, authed_req(q_url)) == "rr1---sn-bbb-222.googlevideo.com"
    assert [h for h, _ in seen] == ["rr1---sn-aaa-111.googlevideo.com", "rr1---sn-bbb-222.googlevideo.com"]
    assert "Cookie" not in seen[-1][1] and "Authorization" not in seen[-1][1]
    # Cached host should switch immediately and also strip Cookie/Authorization headers.
    assert HTTPHandler.do_open(None, None, authed_req(q_url)) == "rr1---sn-bbb-222.googlevideo.com"
    assert [h for h, _ in seen] == ["rr1---sn-aaa-111.googlevideo.com", "rr1---sn-bbb-222.googlevideo.com", "rr1---sn-bbb-222.googlevideo.com"]
    assert "Cookie" not in seen[-1][1] and "Authorization" not in seen[-1][1]
    # TLS certificate verification errors must NEVER fail over.
    cert_url = "https://rr3---sn-cert-111.googlevideo.com/videoplayback?mn=sn-cert-111,sn-bbb-222"
    try:
        HTTPHandler.do_open(None, None, Request(cert_url))
    except URLError as err:
        assert isinstance(err.reason, ssl.SSLCertVerificationError)
    else:
        raise AssertionError("TLS certificate error triggered failover")
elif __name__ == "__main__" and sys.argv[1:2] == ["--session"]:
    from urllib.request import Request
    archive = sys.argv[2]
    sys.path.insert(0, archive)
    from yt_dlp.cookies import YoutubeDLCookieJar
    from yt_dlp.networking._urllib import HTTPHandler
    spec = importlib.util.spec_from_file_location("media_runtime", ROOT / "YouTubeUtilityApp/downloader_runtime.py")
    runtime = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(runtime)
    with tempfile.TemporaryDirectory() as temp:
        row = Path(temp) / "fixture"
        row.write_text("# Netscape HTTP Cookie File\nmedia.example.invalid\tFALSE\t/\tTRUE\t0\tselected\tfixture\n")
        # Capture the final headers without opening a connection in this isolated process.
        HTTPHandler.do_open = lambda self, connection, request, **kwargs: dict(request.header_items())
        runtime.restrict_session("https://media.example.invalid/watch")
        def sent_headers(url):
            request = Request(url, headers={"Authorization": "Bearer synthetic"})
            request.add_unredirected_header("Cookie", "selected=fixture")
            return HTTPHandler.do_open(None, None, request)

        jar = YoutubeDLCookieJar(row)
        jar.load()
        assert jar.get_cookie_header("https://media.example.invalid/video") == "selected=fixture"
        # Third-party Set-Cookie responses must not mutate or delete cookies for the allowed origin (CVE-2026-124249).
        from email.message import Message
        class FakeResponse:
            def __init__(self, header):
                self._msg = Message()
                self._msg["Set-Cookie"] = header
            def info(self):
                return self._msg
        jar.extract_cookies(
            FakeResponse("selected=wiped; Domain=media.example.invalid; Path=/; Max-Age=0"),
            Request("https://other.invalid/redirect"),
        )
        assert jar.get_cookie_header("https://media.example.invalid/video") == "selected=fixture"
        assert sent_headers("https://media.example.invalid:443/video") == {
            "Cookie": "selected=fixture", "Authorization": "Bearer synthetic"}
        for url in ["http://media.example.invalid/video", "https://child.media.example.invalid/video",
                    "https://media.example.invalid:8443/video", "https://media.example.invalid:0/video",
                    "https://other.invalid/video"]:
            assert not jar.get_cookie_header(url)
            assert not sent_headers(url)
        import subprocess
        try:
            subprocess.run(["ffmpeg", "-cookies", "synthetic"], check=False)
        except PermissionError:
            pass
        else:
            raise AssertionError("External network downloader was allowed")
elif __name__ == "__main__":
    unittest.main()
