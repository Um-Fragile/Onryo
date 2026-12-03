"""
Onryo – Authentication middleware and session management.

Design:
  - Admin password hash stored in app_settings table (key='admin_pw_hash', SHA-256)
  - Login returns a signed session token (HMAC-SHA256 over user:expiry)
  - Token passed as Authorization: Bearer <token> or session cookie
  - Token lifetime: 12 hours (configurable via ONRYO_SESSION_TTL_HOURS env var)
  - No external auth library – pure stdlib + fastapi

Usage in app.py:
    from backend.auth.auth import router as auth_router, require_auth
    app.include_router(auth_router)

    @app.get("/api/protected")
    async def protected(user: str = Depends(require_auth)):
        ...
"""

from __future__ import annotations

import hashlib
import hmac
import os
import time
from typing import Optional

from fastapi import APIRouter, Cookie, Depends, Header, HTTPException, Response, status
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from pydantic import BaseModel

from db.database import get_db

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

_SECRET = os.environ.get("ONRYO_SESSION_SECRET", "onryo-default-dev-secret-change-me")
if _SECRET == "onryo-default-dev-secret-change-me":
    import logging as _logging
    _logging.getLogger("onryo.auth").warning(
        "ONRYO_SESSION_SECRET is not set; using an insecure built-in default. "
        "install.sh generates one in /etc/onryo/onryo.env.")
_TTL_HOURS = int(os.environ.get("ONRYO_SESSION_TTL_HOURS", "12"))
_TTL_SECONDS = _TTL_HOURS * 3600
_BEARER = HTTPBearer(auto_error=False)

# Master on/off switch for authentication. Default ON. Set ONRYO_AUTH_ENABLED=0
# (or false/no/off) ONLY for trusted local development -- it disables every
# auth check, REST and WebSocket alike, leaving the whole API wide open.
_AUTH_ENABLED = os.environ.get("ONRYO_AUTH_ENABLED", "1").lower() not in (
    "0", "false", "no", "off",
)

# Password hashing: salted PBKDF2-HMAC-SHA256 (pure stdlib, no external deps).
# Stored format: "pbkdf2_sha256$<rounds>$<salt_hex>$<hash_hex>".
_PBKDF2_PREFIX = "pbkdf2_sha256"
_PBKDF2_ROUNDS = int(os.environ.get("ONRYO_PBKDF2_ROUNDS", "600000"))

# /api/* paths reachable without a token (everything else is gated).
_OPEN_API_PATHS = {"/api/auth/login"}

router = APIRouter(prefix="/api/auth", tags=["auth"])


# ---------------------------------------------------------------------------
# Token helpers
# ---------------------------------------------------------------------------

def _make_token(user: str) -> str:
    expiry = int(time.time()) + _TTL_SECONDS
    payload = f"{user}:{expiry}"
    sig = hmac.new(_SECRET.encode(), payload.encode(), hashlib.sha256).hexdigest()
    return f"{payload}:{sig}"


def _verify_token(token: str) -> Optional[str]:
    """Return username if token is valid and not expired, else None."""
    parts = token.split(":")
    if len(parts) != 3:
        return None
    user, expiry_str, sig = parts
    try:
        expiry = int(expiry_str)
    except ValueError:
        return None
    if time.time() > expiry:
        return None
    payload = f"{user}:{expiry_str}"
    expected = hmac.new(_SECRET.encode(), payload.encode(), hashlib.sha256).hexdigest()
    if not hmac.compare_digest(sig, expected):
        return None
    return user


# ---------------------------------------------------------------------------
# Password helpers
# ---------------------------------------------------------------------------

def _hash_pw(password: str, *, salt: bytes | None = None, rounds: int | None = None) -> str:
    """Return a salted PBKDF2-HMAC-SHA256 hash string for *password*."""
    if rounds is None:
        rounds = _PBKDF2_ROUNDS
    if salt is None:
        salt = os.urandom(16)
    dk = hashlib.pbkdf2_hmac("sha256", password.encode(), salt, rounds)
    return f"{_PBKDF2_PREFIX}${rounds}${salt.hex()}${dk.hex()}"


def _is_legacy_hash(stored: str) -> bool:
    """True for the old unsalted single-round SHA-256 hex digest format."""
    return bool(stored) and "$" not in stored


def _verify_pw(password: str, stored: str) -> bool:
    """Constant-time verify against either the PBKDF2 format or a legacy
    unsalted SHA-256 digest (so existing installs keep working; such hashes
    are upgraded in place on the next successful login)."""
    if not stored:
        return False
    if stored.startswith(_PBKDF2_PREFIX + "$"):
        try:
            _, rounds_s, salt_hex, hash_hex = stored.split("$")
            dk = hashlib.pbkdf2_hmac(
                "sha256", password.encode(), bytes.fromhex(salt_hex), int(rounds_s)
            )
        except (ValueError, TypeError):
            return False
        return hmac.compare_digest(dk.hex(), hash_hex)
    # Legacy unsalted SHA-256.
    return hmac.compare_digest(stored, hashlib.sha256(password.encode()).hexdigest())


def _get_stored_hash() -> Optional[str]:
    with get_db() as db:
        row = db.execute(
            "SELECT value FROM app_settings WHERE key='admin_pw_hash'"
        ).fetchone()
    return row["value"] if row else None


def _set_stored_hash(hash_value: str) -> None:
    with get_db() as db:
        db.execute(
            "INSERT INTO app_settings (key, value) VALUES ('admin_pw_hash', ?) "
            "ON CONFLICT(key) DO UPDATE SET value=excluded.value",
            (hash_value,),
        )


# ---------------------------------------------------------------------------
# FastAPI dependency
# ---------------------------------------------------------------------------

async def require_auth(
    credentials: Optional[HTTPAuthorizationCredentials] = Depends(_BEARER),
    session_token: Optional[str] = Cookie(default=None),
    x_onryo_token: Optional[str] = Header(default=None, alias="X-Onryo-Token"),
) -> str:
    """Dependency: resolve + validate a token from the Bearer header, the
    X-Onryo-Token header, or the session cookie (in that order)."""
    if not _AUTH_ENABLED:
        return "admin"

    token: Optional[str] = None

    if credentials and credentials.scheme == "Bearer":
        token = credentials.credentials
    elif x_onryo_token:
        token = x_onryo_token
    elif session_token:
        token = session_token

    if not token:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Not authenticated",
            headers={"WWW-Authenticate": "Bearer"},
        )

    user = _verify_token(token)
    if not user:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Token expired or invalid",
            headers={"WWW-Authenticate": "Bearer"},
        )
    return user


# ---------------------------------------------------------------------------
# Helpers for the HTTP auth-gate middleware and WebSocket endpoints
# ---------------------------------------------------------------------------

def request_token(request) -> Optional[str]:
    """Extract a token from a Starlette Request: Bearer header, X-Onryo-Token
    header, or session cookie (in that order)."""
    auth = request.headers.get("authorization", "")
    if auth.startswith("Bearer "):
        return auth[len("Bearer "):].strip()
    xt = request.headers.get("x-onryo-token")
    if xt:
        return xt
    return request.cookies.get("session_token")


def verify_ws_token(token: Optional[str]) -> Optional[str]:
    """Validate a token supplied on a WebSocket handshake (query param or
    cookie). Returns the username or None. Honors ONRYO_AUTH_ENABLED."""
    if not _AUTH_ENABLED:
        return "admin"
    if not token:
        return None
    return _verify_token(token)


# ---------------------------------------------------------------------------
# Auth endpoints
# ---------------------------------------------------------------------------

class LoginRequest(BaseModel):
    password: str


class LoginResponse(BaseModel):
    token: str
    expires_in: int


@router.post("/login", response_model=LoginResponse)
async def login(req: LoginRequest, response: Response):
    stored = _get_stored_hash()
    if stored is None:
        # First-run bootstrap: no admin password set yet (the installer or
        # /change-password will set one). Allow this login so a password can
        # be established.
        pass
    elif not _verify_pw(req.password, stored):
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Bad password")
    elif _is_legacy_hash(stored):
        # Password is correct but stored in the old unsalted format -- upgrade
        # it to salted PBKDF2 transparently now that we have the plaintext.
        _set_stored_hash(_hash_pw(req.password))
    token = _make_token("admin")
    # Also set an httponly cookie so the SPA can use it without JS token storage
    response.set_cookie(
        key="session_token",
        value=token,
        httponly=True,
        samesite="strict",
        max_age=_TTL_SECONDS,
    )
    return LoginResponse(token=token, expires_in=_TTL_SECONDS)


@router.post("/logout")
async def logout(response: Response, _user: str = Depends(require_auth)):
    response.delete_cookie("session_token")
    return {"ok": True}


@router.post("/change-password")
async def change_password(
    body: dict,
    _user: str = Depends(require_auth),
):
    # Require the current password when one is already set, so a merely-open
    # session can't silently change credentials without knowing the old one.
    stored = _get_stored_hash()
    if stored is not None and not _verify_pw(body.get("current_password", ""), stored):
        raise HTTPException(status_code=403, detail="Current password is incorrect")
    new_pw = body.get("new_password", "")
    if len(new_pw) < 8:
        raise HTTPException(status_code=400, detail="Password must be at least 8 characters")
    _set_stored_hash(_hash_pw(new_pw))
    return {"ok": True}


@router.get("/me")
async def me(user: str = Depends(require_auth)):
    return {"user": user}
