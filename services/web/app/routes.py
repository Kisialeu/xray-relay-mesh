from flask import Flask, Response, jsonify, render_template, request

from . import webauth


def register_routes(app: Flask) -> None:
    @app.get("/")
    def index():
        return render_template("index.html")

    @app.get("/healthz")
    def healthz():
        return jsonify(ok=True)

    @app.get("/internal/bot-auth")
    def bot_auth():
        # Called by nginx auth_request for bot.<domain>. iOS Safari does not
        # resend cached Basic credentials on fetch/XHR, so a valid Basic login
        # is exchanged for a signed session cookie used by every later request.
        username = webauth.user_from_cookie(request.headers.get("Cookie", ""))
        set_cookie = None
        if not username:
            credentials = webauth.parse_basic(request.headers.get("Authorization", ""))
            if credentials and webauth.verify_basic(*credentials):
                username = credentials[0]
                set_cookie = webauth.issue_cookie(username)

        if username:
            response = Response(status=200)
            response.headers["X-Auth-User"] = username
            if set_cookie:
                response.headers["Set-Cookie"] = set_cookie
            return response
        response = Response(status=401)
        response.headers["WWW-Authenticate"] = f'Basic realm="{webauth.REALM}"'
        return response
