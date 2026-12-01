"""The simulated internet's mail client and browser: the webmail's API, submission and IMAP.

Standard library only, so the pinned Python image is all it needs. Every connection verifies TLS
against the test CA in $CA_FILE, as a real client would against the public ones.

    client.py fetch URL [--cafile FILE]                 print a page once it answers
    client.py wait-https URL...                         wait until each URL answers with a valid certificate
    client.py login EMAIL PASSWORD                      print an access token
    client.py login-refused EMAIL PASSWORD              require 403 administrator_required
    client.py title URL TITLE                           require the page's <title> to be TITLE
    client.py add-mailbox TOKEN ADDRESS PASSWORD        add a mailbox through the admin API
    client.py mailboxes TOKEN DOMAIN                    print the domain's mailboxes
    client.py setup-refused                             require setup to be open and refuse without the code
    client.py setup CODE ADDRESS PASSWORD               give the code, choose the bundled server and create
                                                        the first administrator; print an access token
    client.py setup-step STEP                           require setup to be at STEP
    client.py put-setting TOKEN KEY JSON                set an admin app setting
    client.py finish-setup TOKEN                        end setup
    client.py setup-closed CODE                         require setup to be over and the code to answer 404
    client.py send HOST USER PASSWORD TO SUBJECT        send over submission (465)
    client.py closed HOST PORT...                       fail if any port answers from outside
    client.py expect HOST USER PASSWORD SUBJECT [FROM_DOMAIN]
                                                        wait for the message over IMAP (993); with
                                                        FROM_DOMAIN, require DKIM, SPF and DMARC to pass
"""

import imaplib
import json
import os
import re
import smtplib
import socket
import ssl
import sys
import time
import urllib.error
import urllib.request
from http.cookiejar import CookieJar
from email.message import EmailMessage
from email.parser import BytesHeaderParser

WAIT_SECONDS = 240


def context(cafile=None):
    return ssl.create_default_context(cafile=cafile or os.environ["CA_FILE"])


def fail(message):
    print(f"FAIL: {message}", file=sys.stderr)
    sys.exit(1)


# Keeps cookies across the calls of one command, as a browser does: setup's code cookie.
_opener = None


def opener():
    global _opener
    if _opener is None:
        _opener = urllib.request.build_opener(
            urllib.request.HTTPSHandler(context=context()), urllib.request.HTTPCookieProcessor(CookieJar())
        )
    return _opener


def api(method, path, token=None, body=None):
    """Calls the webmail's API at https://$WEBMAIL_HOST and returns (status, decoded JSON or None)."""
    url = f"https://{os.environ['WEBMAIL_HOST']}{path}"
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(url, data=data, method=method)
    request.add_header("Content-Type", "application/json")
    if token:
        request.add_header("Authorization", f"Bearer {token}")
    try:
        with opener().open(request, timeout=30) as response:
            raw = response.read()
            return response.status, json.loads(raw) if raw else None
    except urllib.error.HTTPError as err:
        raw = err.read()
        try:
            return err.code, json.loads(raw)
        except ValueError:
            return err.code, raw.decode(errors="replace")


def cmd_fetch(args):
    url = args[0]
    cafile = None
    if args[1:2] == ["--cafile"]:
        cafile = args[2]
    deadline = time.time() + WAIT_SECONDS
    while True:
        try:
            with urllib.request.urlopen(url, context=context(cafile), timeout=10) as response:
                body = response.read()
                break
        except (urllib.error.URLError, OSError) as err:
            if time.time() > deadline:
                fail(f"{url}: {err}")
            time.sleep(2)
    sys.stdout.write(body.decode())


def cmd_wait_https(urls):
    for url in urls:
        deadline = time.time() + WAIT_SECONDS
        last = None
        while True:
            try:
                with urllib.request.urlopen(url, context=context(), timeout=10) as response:
                    print(f"{url}: {response.status}")
                    break
            except urllib.error.HTTPError as err:
                # A status from the server means the certificate was accepted, which is all this waits for.
                print(f"{url}: {err.code}")
                break
            except (urllib.error.URLError, OSError) as err:
                last = err
                if time.time() > deadline:
                    fail(f"{url}: no valid certificate after {WAIT_SECONDS}s: {last}")
                time.sleep(3)


def cmd_login(args):
    email, password = args
    status, body = api("POST", "/api/v1/auth/login", body={"email": email, "password": password})
    if status != 200 or not isinstance(body, dict) or body.get("status") != "ok":
        fail(f"login {email}: {status} {body}")
    print(body["accessToken"])


def cmd_login_refused(args):
    email, password = args
    status, body = api("POST", "/api/v1/auth/login", body={"email": email, "password": password})
    if status != 403 or not isinstance(body, dict) or body.get("error") != "administrator_required":
        fail(f"login {email} at {os.environ['WEBMAIL_HOST']}: want 403 administrator_required, got {status} {body}")
    print(f"{email} refused at {os.environ['WEBMAIL_HOST']}: 403 administrator_required")


def cmd_title(args):
    url, want = args
    with urllib.request.urlopen(url, context=context(), timeout=30) as response:
        page = response.read().decode()
    found = re.search(r"<title>(.*?)</title>", page, re.S)
    got = found.group(1).strip() if found else None
    if got != want:
        fail(f"{url}: title {got!r}, want {want!r}")
    print(f"{url}: {got}")


def cmd_add_mailbox(args):
    token, address, password = args
    status, body = api("POST", "/api/v1/admin/mailboxes", token, {"address": address, "password": password})
    if status != 201:
        fail(f"add mailbox {address}: {status} {body}")
    print(json.dumps(body))


def cmd_mailboxes(args):
    token, domain = args
    status, body = api("GET", f"/api/v1/admin/mailboxes?domain={domain}", token)
    if status != 200:
        fail(f"list mailboxes {domain}: {status} {body}")
    for mailbox in body:
        print(mailbox["address"])


def require(what, got, status, error=None):
    """Fails unless the answer (status, body) has the status and, when given, the error code."""
    code, body = got
    if code != status or (error and (not isinstance(body, dict) or body.get("error") != error)):
        want = f"{status} {error}" if error else str(status)
        fail(f"{what}: want {want}, got {code} {body}")
    return body


def setup_state():
    return require("GET /api/v1/setup", api("GET", "/api/v1/setup"), 200)


def cmd_setup_refused(args):
    state = setup_state()
    if state.get("needed") is not True or state.get("step") != "code" or state.get("bundled") is not True:
        fail(f"setup before the code: {state}")
    require("server without the code", api("POST", "/api/v1/setup/server", body={"kind": "bundled"}), 403,
            "setup_code_invalid")
    require("administrator without the code",
            api("POST", "/api/v1/setup/administrator", body={"address": "x@example.com", "password": "x"}), 403,
            "setup_code_invalid")
    require("a wrong code", api("POST", "/api/v1/setup/code", body={"code": "AAAA-AAAA-AAAA-AAAA-AAAA-AAAA"}), 403,
            "setup_code_invalid")
    require("setup finish without a session", api("POST", "/api/v1/admin/setup/finish"), 401)
    print("setup open at step code; server, administrator and a wrong code refused with 403 setup_code_invalid")


def cmd_setup(args):
    code, address, password = args
    # As the page takes it from ?code=: case and dashes don't matter.
    require("the code", api("POST", "/api/v1/setup/code", body={"code": code.lower()}), 204)
    state = setup_state()
    if state.get("step") != "server":
        fail(f"after the code: {state}")
    server = require("the bundled server", api("POST", "/api/v1/setup/server", body={"kind": "bundled"}), 200)
    print(f"server: {json.dumps(server)}", file=sys.stderr)
    body = require("the first administrator",
                   api("POST", "/api/v1/setup/administrator", body={"address": address, "password": password}), 200)
    if body.get("status") != "ok" or not body.get("accessToken"):
        fail(f"the first administrator: {body}")
    print(body["accessToken"])


def cmd_setup_step(args):
    (want,) = args
    state = setup_state()
    if state.get("step") != want:
        fail(f"setup at {state.get('step')!r}, want {want!r}: {state}")
    print(f"setup at step {want}")


def cmd_put_setting(args):
    token, key, value = args
    body = require(f"PUT settings/{key}", api("PUT", f"/api/v1/admin/settings/{key}", token, json.loads(value)), 200)
    if body.get("source") != "dashboard":
        fail(f"settings/{key}: {body}")
    print(f"{key}: {json.dumps(body['value'])}")


def cmd_finish_setup(args):
    (token,) = args
    require("setup finish", api("POST", "/api/v1/admin/setup/finish", token), 204)
    print("setup finished")


def cmd_setup_closed(args):
    (code,) = args
    state = setup_state()
    if state.get("needed") is not False or state.get("step") != "done":
        fail(f"setup after finishing: {state}")
    require("the code after setup", api("POST", "/api/v1/setup/code", body={"code": code}), 404, "not_found")
    print("setup done; the code answers 404 not_found")


def cmd_send(args):
    host, user, password, to, subject = args
    message = EmailMessage()
    message["From"] = user
    message["To"] = to
    message["Subject"] = subject
    message.set_content(f"{subject}\n")
    deadline = time.time() + WAIT_SECONDS
    while True:
        try:
            with smtplib.SMTP_SSL(host, 465, context=context(), timeout=30) as smtp:
                smtp.login(user, password)
                smtp.send_message(message)
            break
        except (smtplib.SMTPException, OSError) as err:
            if time.time() > deadline:
                fail(f"send from {user} via {host}: {err}")
            time.sleep(3)
    print(f"sent {subject!r} from {user} to {to}")


def cmd_expect(args):
    host, user, password, subject = args[:4]
    from_domain = args[4] if len(args) > 4 else None
    deadline = time.time() + WAIT_SECONDS
    headers = None
    while headers is None:
        try:
            with imaplib.IMAP4_SSL(host, 993, ssl_context=context(), timeout=30) as imap:
                imap.login(user, password)
                imap.select("INBOX", readonly=True)
                _, found = imap.search(None, "SUBJECT", f'"{subject}"')
                ids = found[0].split()
                if ids:
                    _, parts = imap.fetch(ids[-1], "(BODY.PEEK[HEADER])")
                    headers = BytesHeaderParser().parsebytes(parts[0][1])
        except (imaplib.IMAP4.error, OSError) as err:
            if time.time() > deadline:
                fail(f"IMAP {user}@{host}: {err}")
        if headers is None:
            if time.time() > deadline:
                fail(f"{subject!r} did not reach {user} within {WAIT_SECONDS}s")
            time.sleep(3)
    print(f"{user} has {subject!r}")
    if not from_domain:
        return
    results = " ".join(headers.get_all("Authentication-Results", []))
    results = re.sub(r"\s+", " ", results)
    print(f"Authentication-Results: {results}")
    for check in ("dkim", "spf", "dmarc"):
        if not re.search(rf"\b{check}=pass\b", results):
            fail(f"{check} did not pass for mail from {from_domain}")
    if f"header.d={from_domain}" not in results and f"header.from={from_domain}" not in results:
        fail(f"the results are not for {from_domain}")
    print("dkim, spf and dmarc pass")


def cmd_closed(args):
    host, ports = args[0], args[1:]
    for port in ports:
        try:
            with socket.create_connection((host, int(port)), timeout=5):
                fail(f"{host}:{port} answers from outside")
        except OSError:
            print(f"{host}:{port} closed from outside")


COMMANDS = {
    "fetch": cmd_fetch,
    "wait-https": cmd_wait_https,
    "login": cmd_login,
    "login-refused": cmd_login_refused,
    "title": cmd_title,
    "add-mailbox": cmd_add_mailbox,
    "mailboxes": cmd_mailboxes,
    "setup-refused": cmd_setup_refused,
    "setup": cmd_setup,
    "setup-step": cmd_setup_step,
    "put-setting": cmd_put_setting,
    "finish-setup": cmd_finish_setup,
    "setup-closed": cmd_setup_closed,
    "send": cmd_send,
    "expect": cmd_expect,
    "closed": cmd_closed,
}

if __name__ == "__main__":
    if len(sys.argv) < 2 or sys.argv[1] not in COMMANDS:
        fail(__doc__)
    COMMANDS[sys.argv[1]](sys.argv[2:])
