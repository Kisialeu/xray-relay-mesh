import base64
import hashlib
import hmac
import logging
import os
import time
from http.cookies import SimpleCookie

from passlib.apache import HtpasswdFile

logger = logging.getLogger(__name__)

COOKIE_NAME = "bot_auth"
COOKIE_MAX_AGE = 30 * 24 * 3600
REALM = "Xray Stats"
HTPASSWD_FILE = os.environ.get("HTPASSWD_FILE", "/etc/nginx/.htpasswd")


def _read_htpasswd() -> bytes:
    try:
        with open(HTPASSWD_FILE, "rb") as fh:
            return fh.read()
    except OSError:
        return b""


def _signing_key(htpasswd: bytes) -> bytes:
    # Derived from the htpasswd content, so rotating the password (or file)
    # invalidates every previously issued session cookie.
    return hashlib.sha256(b"xray-web-bot-auth\0" + htpasswd).digest()


def verify_basic(username: str, password: str) -> bool:
    if not username or not password:
        return False
    htpasswd = _read_htpasswd()
    if not htpasswd:
        logger.warning("htpasswd file unavailable: %s", HTPASSWD_FILE)
        return False
    try:
        users = HtpasswdFile(HTPASSWD_FILE, new=False)
        return bool(users.check_password(username, password))
    except Exception:
        logger.warning("htpasswd verification failed", exc_info=True)
        return False


def parse_basic(header: str) -> tuple[str, str] | None:
    scheme, _, value = header.partition(" ")
    if scheme.lower() != "basic" or not value.strip():
        return None
    try:
        decoded = base64.b64decode(value.strip(), validate=True).decode("utf-8")
    except (ValueError, UnicodeDecodeError):
        return None
    if ":" not in decoded:
        return None
    username, _, password = decoded.partition(":")
    return username, password


def issue_cookie(username: str) -> str:
    htpasswd = _read_htpasswd()
    if not htpasswd:
        raise RuntimeError("htpasswd file is unavailable")
    expires = int(time.time()) + COOKIE_MAX_AGE
    user_part = base64.urlsafe_b64encode(username.encode("utf-8")).decode("ascii").rstrip("=")
    payload = f"v1.{user_part}.{expires}"
    signature = hmac.new(_signing_key(htpasswd), payload.encode("ascii"), hashlib.sha256).hexdigest()
    return (
        f"{COOKIE_NAME}={payload}.{signature}; Path=/; Max-Age={COOKIE_MAX_AGE}; "
        "HttpOnly; Secure; SameSite=Lax"
    )


def user_from_cookie(cookie_header: str) -> str | None:
    if not cookie_header:
        return None
    jar = SimpleCookie()
    try:
        jar.load(cookie_header)
    except Exception:
        return None
    morsel = jar.get(COOKIE_NAME)
    if morsel is None:
        return None
    parts = morsel.value.split(".")
    if len(parts) != 4 or parts[0] != "v1":
        return None
    try:
        expires = int(parts[2])
    except ValueError:
        return None
    if expires < time.time():
        return None
    htpasswd = _read_htpasswd()
    if not htpasswd:
        return None
    payload = ".".join(parts[:3])
    expected = hmac.new(_signing_key(htpasswd), payload.encode("ascii"), hashlib.sha256).hexdigest()
    if not hmac.compare_digest(expected, parts[3]):
        return None
    padded = parts[1] + "=" * (-len(parts[1]) % 4)
    try:
        username = base64.urlsafe_b64decode(padded).decode("utf-8")
    except (ValueError, UnicodeDecodeError):
        return None
    return username or None
