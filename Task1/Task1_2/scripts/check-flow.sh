#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

cd "$ROOT_DIR"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

pass() {
  echo "PASS: $*"
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "Required command '$1' is not installed"
}

require_cmd docker
require_cmd python3

echo "==> Preflight checks"

python3 -m json.tool keycloak/realm-export.json >/dev/null
pass "Keycloak realm export is valid JSON"

grep -q '"accessTokenLifespan": 120' keycloak/realm-export.json \
  && pass "Access token lifespan is set to 120 seconds" \
  || fail "Access token lifespan must be 120 seconds"

grep -q '"pkce.code.challenge.method": "S256"' keycloak/realm-export.json \
  && pass "PKCE S256 is configured in Keycloak realm" \
  || fail "PKCE S256 is missing in Keycloak realm"

grep -q '"alias": "CONFIGURE_TOTP"' keycloak/realm-export.json \
  && grep -q '"defaultAction": true' keycloak/realm-export.json \
  && pass "OTP required action is configured" \
  || fail "OTP required action is missing"

grep -q '"providerId": "ldap"' keycloak/realm-export.json \
  && grep -q 'ldap://openldap:389' keycloak/realm-export.json \
  && pass "LDAP federation is configured" \
  || fail "LDAP federation is missing"

grep -q '"alias": "yandex"' keycloak/realm-export.json \
  && grep -q 'https://oauth.yandex.ru/authorize' keycloak/realm-export.json \
  && pass "Yandex ID identity provider is configured" \
  || fail "Yandex ID identity provider is missing"

if grep -R "keycloak-js\|@react-keycloak/web\|Authorization.*Bearer\|keycloak.token" frontend/src frontend/package.json >/dev/null 2>&1; then
  fail "Frontend still contains direct Keycloak/token usage"
else
  pass "Frontend does not use Keycloak tokens directly"
fi

grep -R "credentials: 'include'" frontend/src >/dev/null \
  && pass "Frontend sends session cookie with API requests" \
  || fail "Frontend does not use credentials: 'include'"

docker compose config >/dev/null
pass "docker compose config is valid"

for service in api-gateway bionicpro-auth profile-service keycloak openldap frontend; do
  docker compose ps --services --filter status=running | grep -qx "$service" \
    || fail "$service is not running. Run scripts/deploy.sh first"
done
pass "Required services are running"

echo
echo "==> Smoke scenario"
echo "The script will create a temporary Keycloak user, complete login + OTP setup,"
echo "obtain the backend session cookie, download a protected report, and verify"
echo "that the profile was stored by profile-service."
echo

docker compose exec -T bionicpro-auth python - <<'PY'
import base64
import contextlib
import hashlib
import hmac
import html.parser
import json
import os
import random
import re
import string
import struct
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from http.cookiejar import CookieJar


BASE_URL = os.environ.get("BIONICPRO_BASE_URL", "http://api-gateway:3000")
KEYCLOAK_URL = os.environ.get("KEYCLOAK_URL", "http://keycloak:8080")
PUBLIC_BASE_URL = "http://localhost:3000"
PUBLIC_KEYCLOAK_URL = "http://localhost:8080"
REALM = "reports-realm"
ADMIN_REALM = "master"
ADMIN_USERNAME = os.environ.get("KEYCLOAK_ADMIN", "admin")
ADMIN_PASSWORD = os.environ.get("KEYCLOAK_ADMIN_PASSWORD", "admin")
SMOKE_PASSWORD = "SmokePass123!"


def fail(message):
    raise SystemExit(f"FAIL: {message}")


def passed(message):
    print(f"PASS: {message}")


def request_json(url, method="GET", data=None, headers=None, opener=None):
    body = None if data is None else json.dumps(data).encode()
    req_headers = {"Content-Type": "application/json"}
    if headers:
        req_headers.update(headers)
    request = urllib.request.Request(url, data=body, headers=req_headers, method=method)
    open_request = opener.open if opener else urllib.request.urlopen
    with open_request(request, timeout=15) as response:
        return response.status, json.loads(response.read().decode() or "{}")


def request_form(url, data, headers=None, opener=None):
    body = urllib.parse.urlencode(data).encode()
    req_headers = {"Content-Type": "application/x-www-form-urlencoded"}
    if headers:
        req_headers.update(headers)
    request = urllib.request.Request(url, data=body, headers=req_headers, method="POST")
    open_request = opener.open if opener else urllib.request.urlopen
    with open_request(request, timeout=15) as response:
        return response.status, response.read().decode()


def wait_for_http(url, name, attempts=45):
    for _ in range(attempts):
        try:
            with urllib.request.urlopen(url, timeout=5) as response:
                if response.status < 400:
                    passed(f"{name} is reachable")
                    return
        except Exception:
            time.sleep(2)
    fail(f"{name} is not reachable at {url}")


def admin_token():
    data = {
        "grant_type": "password",
        "client_id": "admin-cli",
        "username": ADMIN_USERNAME,
        "password": ADMIN_PASSWORD,
    }
    _, body = request_form(
        f"{KEYCLOAK_URL}/realms/{ADMIN_REALM}/protocol/openid-connect/token",
        data,
    )
    payload = json.loads(body)
    return payload["access_token"]


def keycloak_admin(method, path, token, data=None, expected=(200, 201, 204)):
    body = None if data is None else json.dumps(data).encode()
    request = urllib.request.Request(
        f"{KEYCLOAK_URL}/admin/realms/{REALM}{path}",
        data=body,
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
        },
        method=method,
    )
    try:
        with urllib.request.urlopen(request, timeout=15) as response:
            if response.status not in expected:
                fail(f"Unexpected Keycloak admin status {response.status} for {method} {path}")
            text = response.read().decode()
            return response, json.loads(text) if text else None
    except urllib.error.HTTPError as error:
        detail = error.read().decode()
        fail(f"Keycloak admin request failed: {method} {path}: {error.code} {detail}")


def create_smoke_user(token):
    suffix = "".join(random.choice(string.ascii_lowercase + string.digits) for _ in range(8))
    username = f"smoke.prothetic.{suffix}"
    email = f"{username}@example.com"

    payload = {
        "username": username,
        "email": email,
        "firstName": "Smoke",
        "lastName": "Prothetic",
        "enabled": True,
        "requiredActions": ["CONFIGURE_TOTP"],
        "credentials": [
            {
                "type": "password",
                "value": SMOKE_PASSWORD,
                "temporary": False,
            }
        ],
    }

    keycloak_admin("POST", "/users", token, payload, expected=(201,))
    _, users = keycloak_admin("GET", f"/users?username={urllib.parse.quote(username)}", token)
    user_id = users[0]["id"]

    _, roles = keycloak_admin("GET", "/roles/prothetic_user", token)
    keycloak_admin(
        "POST",
        f"/users/{user_id}/role-mappings/realm",
        token,
        [roles],
        expected=(204,),
    )
    return username, email, user_id


def delete_smoke_user(token, user_id):
    with contextlib.suppress(Exception):
        keycloak_admin("DELETE", f"/users/{user_id}", token, expected=(204,))


class FormParser(html.parser.HTMLParser):
    def __init__(self):
        super().__init__()
        self.forms = []
        self._current = None
        self.text = []

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        if tag == "form":
            self._current = {"action": attrs.get("action", ""), "method": attrs.get("method", "get"), "inputs": {}}
        elif tag == "input" and self._current is not None:
            name = attrs.get("name")
            if name:
                self._current["inputs"][name] = attrs.get("value", "")

    def handle_endtag(self, tag):
        if tag == "form" and self._current is not None:
            self.forms.append(self._current)
            self._current = None

    def handle_data(self, data):
        stripped = data.strip()
        if stripped:
            self.text.append(stripped)


def parse_first_form(html):
    parser = FormParser()
    parser.feed(html)
    if not parser.forms:
        fail("No form found on Keycloak page")
    return parser.forms[0], parser


def absolutize(url, current_url):
    return urllib.parse.urljoin(current_url, url.replace("&amp;", "&"))


def extract_totp_secret(html):
    patterns = [
        r'id=["\']kc-totp-secret-key["\'][^>]*>([^<]+)<',
        r'name=["\']totpSecret["\'][^>]*value=["\']([^"\']+)["\']',
    ]
    for pattern in patterns:
        match = re.search(pattern, html)
        if match:
            return re.sub(r"\s+", "", match.group(1).strip())

    candidates = re.findall(r"\b[A-Z2-7]{16,}\b", html.replace(" ", ""))
    if candidates:
        return candidates[0]

    fail("Cannot find TOTP secret on Keycloak OTP setup page")


def totp(secret, timestamp=None, digits=6, period=30):
    timestamp = int(time.time() if timestamp is None else timestamp)
    counter = int(timestamp / period)
    normalized = re.sub(r"[^A-Z2-7O01]", "", secret.upper())
    normalized = normalized.replace("0", "O").replace("1", "I")
    if len(normalized) < 16:
        fail(f"Extracted TOTP secret is invalid: {secret!r}")
    padding = "=" * ((8 - len(normalized) % 8) % 8)
    try:
        key = base64.b32decode(normalized + padding)
    except Exception:
        key = secret.encode()
    digest = hmac.new(key, struct.pack(">Q", counter), hashlib.sha1).digest()
    offset = digest[-1] & 0x0F
    code = struct.unpack(">I", digest[offset : offset + 4])[0] & 0x7FFFFFFF
    return str(code % (10**digits)).zfill(digits)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def smoke_login(username):
    jar = CookieJar()
    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))
    no_redirect = urllib.request.build_opener(
        urllib.request.HTTPCookieProcessor(jar),
        NoRedirect,
    )

    try:
        no_redirect.open(f"{BASE_URL}/auth/login", timeout=15)
    except urllib.error.HTTPError as error:
        if error.code != 302:
            fail(f"/auth/login returned unexpected status {error.code}")
        location = error.headers["Location"]
    else:
        fail("/auth/login must redirect to Keycloak")

    if not location.startswith(PUBLIC_KEYCLOAK_URL):
        fail(f"/auth/login redirect points to an unexpected location: {location}")

    keycloak_auth_url = KEYCLOAK_URL + location[len(PUBLIC_KEYCLOAK_URL):]
    parsed_auth = urllib.parse.urlparse(location)
    query = urllib.parse.parse_qs(parsed_auth.query)
    if query.get("code_challenge_method") != ["S256"] or not query.get("code_challenge"):
        fail(f"/auth/login redirect does not contain PKCE S256 parameters: {location}")
    passed("/auth/login starts Authorization Code + PKCE flow")

    with opener.open(keycloak_auth_url, timeout=15) as response:
        login_html = response.read().decode(errors="ignore")
        login_url = response.geturl()

    if "/protocol/openid-connect/auth" not in login_url:
        fail(f"Login did not reach Keycloak authorization page: {login_url}")
    passed("Browser is redirected from API Gateway to Keycloak authorization page")

    form, _ = parse_first_form(login_html)
    login_action = absolutize(form["action"], login_url)
    login_data = dict(form["inputs"])
    login_data.update({"username": username, "password": SMOKE_PASSWORD})

    with opener.open(
        urllib.request.Request(
            login_action,
            data=urllib.parse.urlencode(login_data).encode(),
            headers={"Content-Type": "application/x-www-form-urlencoded"},
            method="POST",
        ),
        timeout=15,
    ) as response:
        otp_html = response.read().decode(errors="ignore")
        otp_url = response.geturl()

    if "CONFIGURE_TOTP" not in otp_html and "totp" not in otp_html.lower():
        fail("Keycloak did not require OTP setup for the smoke user")
    passed("Keycloak requires OTP setup during first login")

    otp_form, _ = parse_first_form(otp_html)
    secret = otp_form["inputs"].get("totpSecret") or extract_totp_secret(otp_html)
    otp_action = absolutize(otp_form["action"], otp_url)
    otp_data = dict(otp_form["inputs"])
    otp_data.update(
        {
            "totp": totp(secret),
            "userLabel": "smoke-check",
            "submitAction": "Save",
        }
    )

    try:
        otp_response = no_redirect.open(
            urllib.request.Request(
                otp_action,
                data=urllib.parse.urlencode(otp_data).encode(),
                headers={"Content-Type": "application/x-www-form-urlencoded"},
                method="POST",
            ),
            timeout=20,
        )
    except urllib.error.HTTPError as error:
        if error.code != 302:
            fail(f"OTP submit returned unexpected status {error.code}")
        callback_location = error.headers["Location"]
    else:
        body = otp_response.read().decode(errors="ignore")
        _, parsed_error = parse_first_form(body)
        page_text = " | ".join(parsed_error.text[:12])
        fail(f"OTP submit must redirect to bionicpro-auth callback; Keycloak returned page text: {page_text}")

    if not callback_location.startswith(PUBLIC_BASE_URL + "/auth/callback"):
        fail(f"OTP flow did not return authorization code to callback: {callback_location}")
    passed("OTP setup succeeded and Keycloak returned an authorization code")

    callback_url = BASE_URL + callback_location[len(PUBLIC_BASE_URL):]

    try:
        no_redirect.open(callback_url, timeout=20)
    except urllib.error.HTTPError as error:
        if error.code != 302:
            fail(f"bionicpro-auth callback returned unexpected status {error.code}")
        final_url = error.headers["Location"]
        set_cookie = error.headers.get("Set-Cookie", "")
    else:
        fail("bionicpro-auth callback must redirect to frontend")

    if not final_url.startswith(PUBLIC_BASE_URL):
        fail(f"Login flow did not return to frontend: {final_url}")
    passed("bionicpro-auth exchanged authorization code and returned to frontend")

    if "bionicpro_session=" not in set_cookie:
        fail("bionicpro-auth did not set bionicpro_session cookie")
    if "Secure" not in set_cookie:
        fail("bionicpro_session cookie is not Secure")
    if "HttpOnly" not in set_cookie:
        fail("bionicpro_session cookie is not HttpOnly")

    match = re.search(r"bionicpro_session=([^;]+)", set_cookie)
    if not match:
        fail("Cannot parse bionicpro_session cookie")
    session_id = match.group(1)

    passed("bionicpro-auth sets HttpOnly Secure session cookie instead of returning tokens")

    return session_id

def expect_unauthorized(path):
    try:
        urllib.request.urlopen(f"{BASE_URL}{path}", timeout=10)
    except urllib.error.HTTPError as error:
        if error.code == 401:
            passed(f"{path} rejects requests without session cookie")
            return
        fail(f"{path} returned unexpected status {error.code}")
    fail(f"{path} must reject requests without session cookie")


def download_report(session_id, username):
    request = urllib.request.Request(
        f"{BASE_URL}/reports",
        headers={"Cookie": f"bionicpro_session={session_id}"},
        method="GET",
    )
    with urllib.request.urlopen(request, timeout=15) as response:
        body = response.read().decode()
        report = json.loads(body)
        rotated_cookie = response.headers.get("Set-Cookie", "")

    if report["owner"]["username"] != username:
        fail(f"Report owner mismatch: {report}")
    if "prostheses" not in report or not report["prostheses"]:
        fail(f"Report does not contain prosthesis data: {report}")
    if "bionicpro_session=" not in rotated_cookie:
        fail("Protected report response did not rotate session cookie")

    passed("Protected report is available only with backend session cookie")
    passed("Protected request rotates session id")


def verify_profile_from_container(subject, username):
    with urllib.request.urlopen(f"http://profile-service:8080/profiles/{subject}", timeout=5) as response:
        data = json.loads(response.read().decode())

    if data["subject"] != subject or data["username"] != username:
        fail(f"profile-service stored unexpected profile: {data}")
    passed("profile-service stored the profile after successful authentication")


def main():
    wait_for_http(f"{KEYCLOAK_URL}/realms/{REALM}/.well-known/openid-configuration", "Keycloak reports-realm discovery")
    wait_for_http(f"{BASE_URL}/", "API Gateway and frontend")

    token = admin_token()
    username, email, user_id = create_smoke_user(token)
    passed(f"Temporary Keycloak user created: {username}")

    try:
        expect_unauthorized("/auth/me")
        expect_unauthorized("/reports")

        session_id = smoke_login(username)
        download_report(session_id, username)

        _, users = keycloak_admin("GET", f"/users?username={urllib.parse.quote(username)}", token)
        subject = users[0]["id"]
        verify_profile_from_container(subject, username)
    finally:
        delete_smoke_user(token, user_id)
        passed("Temporary Keycloak user removed")


if __name__ == "__main__":
    main()
PY

echo
echo "Smoke scenario completed successfully."
