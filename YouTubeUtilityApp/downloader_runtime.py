"""Run the reviewed Unix zipapp with an isolated Python (-I -S)."""
import hashlib
import http.cookiejar
import json
import os
from pathlib import Path
import re
import ssl
import sys
from tempfile import TemporaryDirectory
from urllib.error import URLError
from urllib.parse import parse_qs, unquote, urlsplit, urlunsplit


def origin(url):
    parsed = urlsplit(url)
    port = parsed.port if parsed.port is not None else (443 if parsed.scheme == "https" else 80)
    return parsed.scheme, parsed.hostname, port


_GGC_HOST = re.compile(r"^(rr\d+---)(sn-[a-z0-9-]+)(\.googlevideo\.com)$")
_GGC_NODE = re.compile(r"^sn-[a-z0-9-]+$")
_GGC_PATH_MN = re.compile(r"/mn/([^/]+)")
_GGC_FAILOVER_INSTALLED = False


def googlevideo_fallback_host(url):
    """Return the signed secondary googlevideo.com edge host from `mn`, if present."""
    parsed = urlsplit(url)
    if parsed.scheme != "https" or parsed.port not in (None, 443) or parsed.username is not None or parsed.password is not None:
        return None
    host = (parsed.hostname or "").lower()
    match = _GGC_HOST.fullmatch(host)
    if not match:
        return None
    prefix, primary, suffix = match.groups()
    raw_mn = parse_qs(parsed.query).get("mn", [""])[0]
    if not raw_mn:
        path_match = _GGC_PATH_MN.search(parsed.path)
        raw_mn = unquote(path_match.group(1)) if path_match else ""
    nodes = raw_mn.split(",")
    if len(nodes) < 2 or nodes[0] != primary:
        return None
    fallback = nodes[1]
    if not _GGC_NODE.fullmatch(fallback) or fallback == primary:
        return None
    return prefix + fallback + suffix


def _rewrite_request_host(request, alt_host):
    parsed = urlsplit(request.full_url)
    request.full_url = urlunsplit((parsed.scheme, alt_host, parsed.path, parsed.query, parsed.fragment))
    request.host = alt_host
    for header in ("Host", "Cookie", "Authorization"):
        request.remove_header(header)


def install_googlevideo_failover():
    """Switch timed-out primary googlevideo.com GGC nodes to the signed secondary `mn` node."""
    global _GGC_FAILOVER_INSTALLED
    if _GGC_FAILOVER_INSTALLED:
        return
    from yt_dlp.networking._urllib import HTTPHandler

    failed_hosts = {}
    open_request = HTTPHandler.do_open

    def open_with_failover(handler, connection, request, **kwargs):
        url = request.full_url
        host = (urlsplit(url).hostname or "").lower()
        alt = googlevideo_fallback_host(url)
        if alt and host in failed_hosts:
            _rewrite_request_host(request, alt)
            return open_request(handler, connection, request, **kwargs)
        try:
            return open_request(handler, connection, request, **kwargs)
        except URLError as err:
            reason = err.reason
            if (alt and isinstance(reason, (TimeoutError, ConnectionError))
                    and not isinstance(reason, ssl.SSLError)):
                failed_hosts[host] = alt
                _rewrite_request_host(request, alt)
                return open_request(handler, connection, request, **kwargs)
            raise

    HTTPHandler.do_open = open_with_failover
    _GGC_FAILOVER_INSTALLED = True


_HELPER_POLICY_INSTALLED = False


def allowed_deno(arguments, engine):
    bundled = engine / "bin/deno"
    if bundled.is_file():
        return bundled.resolve()
    if "--cookies" in arguments:
        return None
    for index, arg in enumerate(arguments):
        if arg == "--js-runtimes" and index + 1 < len(arguments):
            spec = arguments[index + 1]
        elif arg.startswith("--js-runtimes="):
            spec = arg.split("=", 1)[1]
        else:
            continue
        if spec.startswith("deno:"):
            candidate = Path(spec[5:]).resolve()
            for prefix in (Path("/opt/homebrew/Cellar"), Path("/usr/local/Cellar")):
                if candidate.is_relative_to(prefix) and os.access(candidate, os.X_OK):
                    parts = candidate.relative_to(prefix).parts
                    if len(parts) == 4 and parts[0].split("@")[0] == "deno" and parts[2:] == ("bin", "deno"):
                        return candidate
    return None


def install_helper_policy(deno=None):
    """Forbid external network helpers (including unverified FFmpeg TLS) and restrict Deno to offline JS."""
    global _HELPER_POLICY_INSTALLED
    if _HELPER_POLICY_INSTALLED:
        return
    deno_path = Path(deno).resolve() if deno else None

    # External downloaders can bypass verified Python TLS or serialize cookies in argv.
    # Permit only local FFmpeg/ffprobe postprocessing and the offline Deno JS solver.
    def local_helpers(event, args):
        if event != "subprocess.Popen":
            return
        executable, argv, _, _ = args
        exe = os.fsdecode(executable)
        if deno_path and Path(exe).resolve() == deno_path:
            options = list(argv[1:])
            base = ["run", "--ext=js", "--no-code-cache", "--no-prompt", "--no-remote",
                    "--no-lock", "--node-modules-dir=none", "--no-config"]
            if options in (["--version"], ["-V"], base + ["--no-npm", "--cached-only", "-"]):
                return
            raise PermissionError("Only the offline JavaScript solver is available.")
        if Path(exe).name not in {"ffmpeg", "ffprobe"}:
            raise PermissionError("External helpers are disabled.")
        for index, argument in enumerate(argv):
            arg = os.fsdecode(argument)
            if arg in {"-cookies", "-headers"} or "://" in arg:
                raise PermissionError("This format requires an external network downloader.")
            if arg == "-i":
                if index + 1 >= len(argv):
                    raise PermissionError("Media postprocessing requires a local input file.")
                source = os.fsdecode(argv[index + 1]).removeprefix("file:")
                if not Path(source).is_file():
                    raise PermissionError("Media postprocessing requires a local file.")

    sys.addaudithook(local_helpers)
    _HELPER_POLICY_INSTALLED = True


def restrict_session(url, deno=None):
    """Apply to the pinned stdlib HTTP transport, including redirects."""
    from yt_dlp.cookies import YoutubeDLCookieJar
    from yt_dlp.networking._urllib import HTTPHandler

    allowed = origin(url)
    if allowed[0] != "https" or not allowed[1]:
        raise ValueError("Session cookies require an HTTPS media URL.")

    class SessionPolicy(http.cookiejar.DefaultCookiePolicy):
        def return_ok(self, cookie, request):
            return origin(request.full_url) == allowed and super().return_ok(cookie, request)

        def set_ok(self, cookie, request):
            return origin(request.full_url) == allowed and super().set_ok(cookie, request)

    initialize = YoutubeDLCookieJar.__init__

    def initialize_scoped(jar, *args, **kwargs):
        initialize(jar, *args, **kwargs)
        jar.set_policy(SessionPolicy(strict_ns_domain=SessionPolicy.DomainStrictNonDomain))

    YoutubeDLCookieJar.__init__ = initialize_scoped
    extract_cookies = YoutubeDLCookieJar.extract_cookies

    def extract_scoped(jar, response, request):
        # Block third-party Set-Cookie responses before make_cookies() can mutate or expire jar entries.
        if origin(request.full_url) != allowed:
            return
        return extract_cookies(jar, response, request)

    YoutubeDLCookieJar.extract_cookies = extract_scoped
    open_request = HTTPHandler.do_open

    def open_scoped(handler, connection, request, **kwargs):
        if origin(request.full_url) != allowed:
            for header in ("Cookie", "Authorization"):
                request.remove_header(header)
        return open_request(handler, connection, request, **kwargs)

    HTTPHandler.do_open = open_scoped
    install_helper_policy(deno)


def site_profile(url):
    """Resolve only the separate profile created by the app for this origin."""
    scheme, host, port = origin(url)
    parsed = urlsplit(url)
    if scheme != "https" or not host or parsed.username is not None or parsed.password is not None:
        raise ValueError("A secure site address is required.")
    token = hashlib.sha256(f"{host}:{port}".encode()).hexdigest()
    support = (Path.home() / "Library/Application Support").resolve()
    root = support / "Media Utility/Site Browsers" / token
    profile = root / "Default"
    marker = root / ".media-utility-site"
    if (profile.resolve() != profile or not profile.is_dir() or marker.is_symlink()
            or not marker.is_file() or marker.read_bytes() != token.encode()
            or root.stat().st_uid != os.getuid() or root.stat().st_mode & 0o077):
        raise ValueError("The separate site profile is unavailable.")
    return profile


def write_site_session(cookies, url, target):
    host = urlsplit(url).hostname
    rows = ["# Netscape HTTP Cookie File"]
    for cookie in cookies:
        domain = cookie.domain.lower().lstrip(".")
        if not domain or not (host == domain or (cookie.domain_initial_dot and host.endswith("." + domain))):
            continue
        if cookie.is_expired() or not cookie.name or not cookie.path.startswith("/"):
            continue
        fields = [cookie.path, cookie.name, cookie.value]
        if any(not isinstance(field, str) or any(ord(c) < 32 or ord(c) == 127 for c in field) for field in fields):
            continue
        label = "#HttpOnly_" if cookie.has_nonstandard_attr("HttpOnly") else ""
        rows.append("\t".join([label + host, "FALSE", cookie.path, "TRUE", str(cookie.expires or 0),
                                cookie.name, cookie.value]))
    if len(rows) == 1:
        raise ValueError("The site session is empty.")
    fd = os.open(target, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as stream:
        stream.write("\n".join(rows) + "\n")


def configure_https(engine, work, expected_digest):
    try:
        bundle = (engine / "ca-roots.pem").read_bytes()
    except OSError:
        sys.exit("HTTPS certificates are missing. Reinstall Media Utility.")
    if not bundle or hashlib.sha256(bundle).hexdigest() != expected_digest:
        sys.exit("HTTPS certificate checksum mismatch. Reinstall Media Utility.")
    # OpenSSL reads paths lazily. Give it just the verified bytes in our private workspace.
    verified = work / "ca-roots.pem"
    verified.write_bytes(bundle)
    os.environ["SSL_CERT_FILE"] = str(verified)
    os.environ["SSL_CERT_DIR"] = str(work)


def main():
    archive = Path(sys.argv[1])
    arguments = sys.argv[2:]
    lock = json.loads(Path(__file__).with_name("yt-dlp-lock.json").read_text())
    with archive.open("rb") as handle:
        payload = handle.read(16 * 1024 * 1024 + 1)
    if hashlib.sha256(payload).hexdigest() != lock["sha256"]:
        raise ValueError("Downloader checksum mismatch. Run script/install-tools.sh.")
    # Import the same bytes that passed verification, even if the installation changes.
    with TemporaryDirectory(prefix="media-utility-engine-") as work:
        engine = Path(__file__).resolve().parent / "Engine"
        if engine.is_dir():
            configure_https(engine, Path(work), lock["caBundleSHA256"])
        verified = Path(work) / "yt-dlp.zip"
        verified.write_bytes(payload)
        sys.path.insert(0, str(verified))
        import yt_dlp

        if arguments[:1] == ["--site-session"] and len(arguments) == 3:
            from yt_dlp.cookies import extract_cookies_from_browser
            try:
                profile = site_profile(arguments[1])
                # The official importer accepts an absolute profile and never searches other profiles.
                cookies = extract_cookies_from_browser("chrome", profile=str(profile))
                write_site_session(cookies, arguments[1], arguments[2])
            except Exception:
                sys.exit("The site session could not be prepared.")
            return
        install_googlevideo_failover()
        deno = allowed_deno(arguments, engine)
        if "--cookies" in arguments:
            restrict_session(arguments[-1], deno)
        else:
            install_helper_policy(deno)
        yt_dlp.main(arguments)


if __name__ == "__main__":
    main()
