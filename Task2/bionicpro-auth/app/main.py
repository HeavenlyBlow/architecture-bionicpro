import base64
import hashlib
import hmac
import json
import os
import secrets
import time
from urllib.parse import urlencode
from typing import Any

import httpx
from fastapi import Cookie, FastAPI, HTTPException, Request, Response
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import JSONResponse, RedirectResponse


KEYCLOAK_PUBLIC_URL = os.getenv("KEYCLOAK_PUBLIC_URL", "http://localhost:8080")
KEYCLOAK_INTERNAL_URL = os.getenv("KEYCLOAK_INTERNAL_URL", "http://keycloak:8080")
KEYCLOAK_REALM = os.getenv("KEYCLOAK_REALM", "reports-realm")
KEYCLOAK_CLIENT_ID = os.getenv("KEYCLOAK_CLIENT_ID", "bionicpro-auth")
KEYCLOAK_CLIENT_SECRET = os.getenv("KEYCLOAK_CLIENT_SECRET", "change-me")
AUTH_STATE_SECRET = os.getenv("AUTH_STATE_SECRET", KEYCLOAK_CLIENT_SECRET)
PUBLIC_BASE_URL = os.getenv("PUBLIC_BASE_URL", "http://localhost:3000")
FRONTEND_URL = os.getenv("FRONTEND_URL", "http://localhost:3000")
PROFILE_SERVICE_URL = os.getenv("PROFILE_SERVICE_URL", "http://profile-service:8080")
REPORTS_API_URL = os.getenv("REPORTS_API_URL", "http://reports-api:8080")
SESSION_COOKIE = os.getenv("SESSION_COOKIE", "bionicpro_session")
LOGIN_STATE_COOKIE = os.getenv("LOGIN_STATE_COOKIE", "bionicpro_login_state")
COOKIE_SECURE = os.getenv("COOKIE_SECURE", "true").lower() == "true"
SESSION_TTL_SECONDS = int(os.getenv("SESSION_TTL_SECONDS", "3600"))
LOGIN_STATE_TTL_SECONDS = int(os.getenv("LOGIN_STATE_TTL_SECONDS", "300"))

AUTHORIZATION_ENDPOINT = (
    f"{KEYCLOAK_PUBLIC_URL}/realms/{KEYCLOAK_REALM}/protocol/openid-connect/auth"
)
TOKEN_ENDPOINT = (
    f"{KEYCLOAK_INTERNAL_URL}/realms/{KEYCLOAK_REALM}/protocol/openid-connect/token"
)
USERINFO_ENDPOINT = (
    f"{KEYCLOAK_INTERNAL_URL}/realms/{KEYCLOAK_REALM}/protocol/openid-connect/userinfo"
)
LOGOUT_ENDPOINT = (
    f"{KEYCLOAK_INTERNAL_URL}/realms/{KEYCLOAK_REALM}/protocol/openid-connect/logout"
)
REDIRECT_URI = f"{PUBLIC_BASE_URL}/auth/callback"

app = FastAPI(title="BionicPRO Auth")
app.add_middleware(
    CORSMiddleware,
    allow_origins=[FRONTEND_URL],
    allow_credentials=True,
    allow_methods=["GET", "POST", "OPTIONS"],
    allow_headers=["Content-Type"],
)

login_states: dict[str, dict[str, Any]] = {}
sessions: dict[str, dict[str, Any]] = {}


def now() -> int:
    return int(time.time())


def b64url(value: bytes) -> str:
    return base64.urlsafe_b64encode(value).rstrip(b"=").decode("ascii")


def b64url_decode(value: str) -> bytes:
    value += "=" * (-len(value) % 4)
    return base64.urlsafe_b64decode(value.encode("ascii"))


def new_token_urlsafe() -> str:
    return secrets.token_urlsafe(48)


def sign_login_state(payload: dict[str, Any]) -> str:
    encoded = b64url(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
    signature = hmac.new(
        AUTH_STATE_SECRET.encode("utf-8"),
        encoded.encode("ascii"),
        hashlib.sha256,
    ).digest()
    return f"{encoded}.{b64url(signature)}"


def verify_login_state(cookie_value: str | None, state: str) -> dict[str, Any] | None:
    if not cookie_value or "." not in cookie_value:
        return None

    encoded, signature = cookie_value.rsplit(".", 1)
    expected_signature = b64url(
        hmac.new(
            AUTH_STATE_SECRET.encode("utf-8"),
            encoded.encode("ascii"),
            hashlib.sha256,
        ).digest()
    )
    if not hmac.compare_digest(signature, expected_signature):
        return None

    try:
        payload = json.loads(b64url_decode(encoded))
    except Exception:
        return None

    if payload.get("state") != state or int(payload.get("expires_at", 0)) <= now():
        return None
    return payload


def build_pkce_pair() -> tuple[str, str]:
    verifier = b64url(secrets.token_bytes(32))
    challenge = b64url(hashlib.sha256(verifier.encode("ascii")).digest())
    return verifier, challenge


def token_exp(token: str) -> int:
    try:
        payload = token.split(".")[1]
        payload += "=" * (-len(payload) % 4)
        data = json.loads(base64.urlsafe_b64decode(payload.encode("ascii")))
        return int(data.get("exp", 0))
    except Exception:
        return 0


def token_payload(token: str) -> dict[str, Any]:
    try:
        payload = token.split(".")[1]
        payload += "=" * (-len(payload) % 4)
        return json.loads(base64.urlsafe_b64decode(payload.encode("ascii")))
    except Exception:
        return {}


def set_session_cookie(response: Response, session_id: str) -> None:
    response.set_cookie(
        key=SESSION_COOKIE,
        value=session_id,
        max_age=SESSION_TTL_SECONDS,
        httponly=True,
        secure=COOKIE_SECURE,
        samesite="lax",
        path="/",
    )


def set_login_state_cookie(response: Response, state: str, verifier: str) -> None:
    response.set_cookie(
        key=LOGIN_STATE_COOKIE,
        value=sign_login_state(
            {
                "state": state,
                "code_verifier": verifier,
                "expires_at": now() + LOGIN_STATE_TTL_SECONDS,
            }
        ),
        max_age=LOGIN_STATE_TTL_SECONDS,
        httponly=True,
        secure=COOKIE_SECURE,
        samesite="lax",
        path="/auth/callback",
    )


def clear_login_state_cookie(response: Response) -> None:
    response.delete_cookie(key=LOGIN_STATE_COOKIE, path="/auth/callback")


def clear_session_cookie(response: Response) -> None:
    response.delete_cookie(key=SESSION_COOKIE, path="/")


def cleanup() -> None:
    current = now()
    expired_states = [
        key for key, value in login_states.items() if value["expires_at"] <= current
    ]
    for key in expired_states:
        login_states.pop(key, None)

    expired_sessions = [
        key for key, value in sessions.items() if value["expires_at"] <= current
    ]
    for key in expired_sessions:
        sessions.pop(key, None)


async def exchange_code(code: str, verifier: str) -> dict[str, Any]:
    async with httpx.AsyncClient(timeout=10) as client:
        response = await client.post(
            TOKEN_ENDPOINT,
            data={
                "grant_type": "authorization_code",
                "client_id": KEYCLOAK_CLIENT_ID,
                "client_secret": KEYCLOAK_CLIENT_SECRET,
                "code": code,
                "redirect_uri": REDIRECT_URI,
                "code_verifier": verifier,
            },
            headers={"Content-Type": "application/x-www-form-urlencoded"},
        )
    if response.status_code >= 400:
        raise HTTPException(status_code=401, detail="Token exchange failed")
    return response.json()


async def refresh_tokens(session: dict[str, Any]) -> None:
    async with httpx.AsyncClient(timeout=10) as client:
        response = await client.post(
            TOKEN_ENDPOINT,
            data={
                "grant_type": "refresh_token",
                "client_id": KEYCLOAK_CLIENT_ID,
                "client_secret": KEYCLOAK_CLIENT_SECRET,
                "refresh_token": session["refresh_token"],
            },
            headers={"Content-Type": "application/x-www-form-urlencoded"},
        )
    if response.status_code >= 400:
        raise HTTPException(status_code=401, detail="Session refresh failed")
    payload = response.json()
    session["access_token"] = payload["access_token"]
    session["refresh_token"] = payload.get("refresh_token", session["refresh_token"])
    session["access_token_expires_at"] = token_exp(session["access_token"])


async def fetch_userinfo(access_token: str) -> dict[str, Any]:
    async with httpx.AsyncClient(timeout=10) as client:
        response = await client.get(
            USERINFO_ENDPOINT,
            headers={"Authorization": f"Bearer {access_token}"},
        )
    if response.status_code >= 400:
        claims = token_payload(access_token)
        if claims.get("sub"):
            return claims
        raise HTTPException(status_code=401, detail="Cannot read user profile")
    return response.json()


async def save_profile(userinfo: dict[str, Any]) -> None:
    payload = {
        "subject": userinfo.get("sub", ""),
        "username": userinfo.get("preferred_username", ""),
        "email": userinfo.get("email"),
        "firstName": userinfo.get("given_name"),
        "lastName": userinfo.get("family_name"),
        "source": userinfo.get("identity_provider", "keycloak"),
        "rawProfile": userinfo,
    }
    async with httpx.AsyncClient(timeout=10) as client:
        response = await client.post(f"{PROFILE_SERVICE_URL}/profiles", json=payload)
    if response.status_code >= 400:
        raise HTTPException(status_code=502, detail="Cannot save user profile")


async def get_active_session(session_id: str | None) -> tuple[str, dict[str, Any]]:
    cleanup()
    if not session_id or session_id not in sessions:
        raise HTTPException(status_code=401, detail="Not authenticated")

    session = sessions[session_id]
    if session["expires_at"] <= now():
        sessions.pop(session_id, None)
        raise HTTPException(status_code=401, detail="Session expired")

    if session["access_token_expires_at"] <= now() + 10:
        await refresh_tokens(session)

    new_session_id = new_token_urlsafe()
    sessions[new_session_id] = session
    sessions.pop(session_id, None)
    return new_session_id, session


@app.get("/auth/login")
async def login() -> RedirectResponse:
    cleanup()
    state = new_token_urlsafe()
    verifier, challenge = build_pkce_pair()
    login_states[state] = {
        "code_verifier": verifier,
        "expires_at": now() + LOGIN_STATE_TTL_SECONDS,
    }
    auth_url = f"{AUTHORIZATION_ENDPOINT}?{urlencode({
        'response_type': 'code',
        'client_id': KEYCLOAK_CLIENT_ID,
        'redirect_uri': REDIRECT_URI,
        'scope': 'openid profile email',
        'state': state,
        'code_challenge': challenge,
        'code_challenge_method': 'S256',
    })}"
    response = RedirectResponse(auth_url, status_code=302)
    set_login_state_cookie(response, state, verifier)
    return response


@app.get("/auth/callback")
async def callback(
    code: str,
    state: str,
    bionicpro_login_state: str | None = Cookie(default=None, alias=LOGIN_STATE_COOKIE),
) -> RedirectResponse:
    cleanup()
    login_state = login_states.pop(state, None) or verify_login_state(
        bionicpro_login_state,
        state,
    )
    if not login_state:
        raise HTTPException(status_code=401, detail="Invalid login state")

    token_payload = await exchange_code(code, login_state["code_verifier"])
    userinfo = await fetch_userinfo(token_payload["access_token"])
    await save_profile(userinfo)

    session_id = new_token_urlsafe()
    sessions[session_id] = {
        "access_token": token_payload["access_token"],
        "refresh_token": token_payload["refresh_token"],
        "access_token_expires_at": token_exp(token_payload["access_token"]),
        "expires_at": now() + SESSION_TTL_SECONDS,
        "user": userinfo,
    }

    response = RedirectResponse(FRONTEND_URL, status_code=302)
    set_session_cookie(response, session_id)
    clear_login_state_cookie(response)
    return response


@app.get("/auth/me")
async def me(
    bionicpro_session: str | None = Cookie(default=None, alias=SESSION_COOKIE)
) -> JSONResponse:
    new_session_id, session = await get_active_session(bionicpro_session)
    user = session["user"]
    response = JSONResponse(
        {
            "subject": user.get("sub"),
            "username": user.get("preferred_username"),
            "email": user.get("email"),
            "roles": user.get("realm_access", {}).get("roles", []),
        }
    )
    set_session_cookie(response, new_session_id)
    return response


@app.post("/auth/logout")
async def logout(
    bionicpro_session: str | None = Cookie(default=None, alias=SESSION_COOKIE)
) -> JSONResponse:
    session = sessions.pop(bionicpro_session, None) if bionicpro_session else None
    if session:
        async with httpx.AsyncClient(timeout=10) as client:
            await client.post(
                LOGOUT_ENDPOINT,
                data={
                    "client_id": KEYCLOAK_CLIENT_ID,
                    "client_secret": KEYCLOAK_CLIENT_SECRET,
                    "refresh_token": session["refresh_token"],
                },
                headers={"Content-Type": "application/x-www-form-urlencoded"},
            )
    response = JSONResponse({"status": "logged_out"})
    clear_session_cookie(response)
    return response


@app.get("/reports")
async def reports(
    request: Request,
    bionicpro_session: str | None = Cookie(default=None, alias=SESSION_COOKIE),
) -> JSONResponse:
    new_session_id, session = await get_active_session(bionicpro_session)
    user = session["user"]

    async with httpx.AsyncClient(timeout=10) as client:
        report_response = await client.get(
            f"{REPORTS_API_URL}/reports/me",
            headers={
                "X-User-Subject": user.get("sub", ""),
                "X-User-Username": user.get("preferred_username", ""),
            },
        )

    if report_response.status_code == 404:
        raise HTTPException(status_code=404, detail="Report is not ready for this user")
    if report_response.status_code >= 400:
        raise HTTPException(status_code=502, detail="Reports API request failed")

    report = report_response.json()
    response = JSONResponse(report)
    set_session_cookie(response, new_session_id)
    return response


@app.get("/health")
async def health() -> dict[str, str]:
    return {"status": "ok"}
