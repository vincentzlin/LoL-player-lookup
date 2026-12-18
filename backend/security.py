"""HTTP hardening: security headers, NUL-byte rejection and a small per-client rate limit.

All three are plain ASGI-style FastAPI middlewares registered in ``backend.main``.
"""
import time

from fastapi import Request
from fastapi.responses import JSONResponse

from backend.config import RATE_LIMIT_PER_MIN, TRUST_PROXY

# Champion squares come from Riot's Data Dragon CDN; everything else is same-origin.
CSP = "; ".join([
    "default-src 'self'",
    "script-src 'self'",
    "style-src 'self' 'unsafe-inline'",     # the JS sets a few inline style attributes
    "img-src 'self' data: https://ddragon.leagueoflegends.com",
    "connect-src 'self'",
    "object-src 'none'",
    "base-uri 'none'",
    "form-action 'self'",
    "frame-ancestors 'none'",
])

_HEADERS = {
    "Strict-Transport-Security": "max-age=31536000",
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Referrer-Policy": "strict-origin-when-cross-origin",
    "Permissions-Policy": "camera=(), microphone=(), geolocation=()",
}

# FastAPI's interactive docs load their JS/CSS from a CDN, so they get no CSP.
_NO_CSP_PREFIXES = ("/docs", "/redoc")


async def security_headers(request: Request, call_next):
    response = await call_next(request)
    for k, v in _HEADERS.items():
        response.headers.setdefault(k, v)
    if not request.url.path.startswith(_NO_CSP_PREFIXES):
        response.headers.setdefault("Content-Security-Policy", CSP)
    return response


async def reject_nul_bytes(request: Request, call_next):
    """400 for a NUL byte anywhere in the path or query string.

    PostgreSQL text can't hold NUL, so such a value used to reach the driver and
    surface as a 500. No legitimate name, split or game id contains one.
    """
    raw = request.scope.get("raw_path", b"") + b"?" + request.scope.get("query_string", b"")
    if b"\x00" in raw or b"%00" in raw.lower():
        return JSONResponse({"detail": "Invalid character in request."}, status_code=400)
    return await call_next(request)


# ip -> (window start, request count). Fixed one-minute windows; pruned when large.
_hits: dict[str, tuple[float, int]] = {}
_MAX_TRACKED = 10_000


def _client_ip(request: Request) -> str:
    if TRUST_PROXY:
        xff = request.headers.get("x-forwarded-for", "")
        if xff:
            return xff.split(",")[-1].strip()
    return request.client.host if request.client else "unknown"


async def rate_limit(request: Request, call_next):
    if RATE_LIMIT_PER_MIN <= 0 or not request.url.path.startswith("/api"):
        return await call_next(request)
    now = time.monotonic()
    if len(_hits) > _MAX_TRACKED:
        for k in [k for k, (start, _) in _hits.items() if now - start >= 60]:
            del _hits[k]
    ip = _client_ip(request)
    start, count = _hits.get(ip, (now, 0))
    if now - start >= 60:
        start, count = now, 0
    count += 1
    _hits[ip] = (start, count)
    if count > RATE_LIMIT_PER_MIN:
        retry = max(1, int(60 - (now - start)))
        return JSONResponse({"detail": "Too many requests, slow down."},
                            status_code=429, headers={"Retry-After": str(retry)})
    return await call_next(request)
