"""The simulated internet's mail client and browser: the webmail's API, submission and IMAP.

Standard library only, so the pinned Python image is all it needs. Every connection verifies TLS
against the test CA in $CA_FILE, as a real client would against the public ones. $WEBMAIL_BASE, such as
http://127.0.0.1:8090, sends the API calls there instead of to https://$WEBMAIL_HOST, for a webmail that
has no HTTPS of its own.

    client.py fetch URL [--cafile FILE]                 print a page once it answers
    client.py wait-https URL...                         wait until each URL answers with a valid certificate
    client.py login EMAIL PASSWORD                      print an access token
    client.py login-refused EMAIL PASSWORD              require 403 administrator_required
    client.py title URL TITLE                           require the page's <title> to be TITLE
    client.py site URL TEXT                             require the page to hold TEXT and to have been sent
                                                        the URL's host and this client's address in
                                                        X-Forwarded-For
    client.py redirect URL LOCATION                     require a permanent redirect to LOCATION
    client.py add-mailbox TOKEN ADDRESS PASSWORD        add a mailbox through the admin API
    client.py login-cookie EMAIL PASSWORD               sign in and print the session cookie's value
    client.py renew COOKIE                              require the session to still be signed in, as a
                                                        browser's is, and print a new access token
    client.py account-opens TOKEN ADDRESS               require the person's mailbox ADDRESS to list its
                                                        folders with its stored password, which stays ok
    client.py webmail-send TOKEN FROM TO SUBJECT        send through the webmail as the person's mailbox FROM
                                                        and require the copy in Sent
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
    client.py caldav HOST USER PASSWORD                 require /.well-known/caldav to lead to calendars that
                                                        answer the account's password and refuse a wrong one
    client.py sieve-starttls HOST                       require ManageSieve on 4190 with a valid certificate
                                                        after STARTTLS
    client.py set-filters TOKEN JSON                    save filter rules through the webmail and make them
                                                        the active script
    client.py set-auto-reply TOKEN JSON                 save the auto-reply through the webmail
    client.py filters-available TOKEN                   require the filters to be offered
    client.py filter-delivery TOKEN USER PASSWORD FOLDER SENDER_HOST SENDER SENDER_PASSWORD FILTERED PLAIN
                                                        watch USER's inbox through the webmail's live events,
                                                        send FILTERED and require it in FOLDER only, with no new
                                                        mail event for the inbox; then send PLAIN and require
                                                        it in the inbox with one
    client.py count HOST USER PASSWORD SUBJECT N SECONDS
                                                        require exactly N messages with SUBJECT in the inbox,
                                                        still N after SECONDS
    client.py expect HOST USER PASSWORD SUBJECT [FROM_DOMAIN]
                                                        wait for the message over IMAP (993); with
                                                        FROM_DOMAIN, require DKIM, SPF and DMARC to pass

The move from another mail server (IMAP on PORT, with TLS "tls" or "none" for the old server's plain
port):

"""

import base64
import http.client
import imaplib
import json
import os
import queue
import re
import smtplib
import socket
import ssl
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.cookiejar import CookieJar
from email.message import EmailMessage
from email.parser import BytesHeaderParser

WAIT_SECONDS = 240
# How often a wait looks again. Each look is one connection or request, cheap next to the delivery or
# start it waits for, so a short interval only ends the wait sooner.
POLL_SECONDS = 1


def context(cafile=None):
    return ssl.create_default_context(cafile=cafile or os.environ["CA_FILE"])


def fail(message):
    print(f"FAIL: {message}", file=sys.stderr)
    sys.exit(1)


# Keeps cookies across the calls of one command, as a browser does: setup's code cookie.
_opener = None


# The webmail's session cookie, whose name is from before the rename to Eigenpost.
SESSION_COOKIE = "imapio_session"
COOKIES = CookieJar()


def opener():
    global _opener
    if _opener is None:
        _opener = urllib.request.build_opener(
            urllib.request.HTTPSHandler(context=context()), urllib.request.HTTPCookieProcessor(COOKIES)
        )
    return _opener


def api(method, path, token=None, body=None):
    """Calls the webmail's API at https://$WEBMAIL_HOST and returns (status, decoded JSON or None)."""
    url = (os.environ.get("WEBMAIL_BASE") or f"https://{os.environ['WEBMAIL_HOST']}") + path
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
            time.sleep(POLL_SECONDS)
    sys.stdout.write(body.decode())


def get_once(url):
    """GETs url over HTTPS without following redirects, waiting for a valid certificate; returns
    (status, Location, body)."""
    parsed = urllib.parse.urlsplit(url)
    path = parsed.path or "/"
    if parsed.query:
        path += "?" + parsed.query
    deadline = time.time() + WAIT_SECONDS
    while True:
        conn = http.client.HTTPSConnection(parsed.hostname, parsed.port or 443, context=context(), timeout=10)
        try:
            conn.request("GET", path)
            response = conn.getresponse()
            return response.status, response.getheader("Location"), response.read().decode(errors="replace")
        except OSError as err:
            if time.time() > deadline:
                fail(f"{url}: {err}")
            time.sleep(POLL_SECONDS)
        finally:
            conn.close()


def own_address(host):
    """The address this client reaches host from, as the server sees it."""
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.connect((host, 443))
        return s.getsockname()[0]


def cmd_site(args):
    url, text = args
    host = urllib.parse.urlsplit(url).hostname
    status, _, body = get_once(url)
    if status != 200 or text not in body:
        fail(f"{url}: {status}, not the site: {body[:200]!r}")
    lines = body.splitlines()
    if f"Host: {host}" not in lines:
        fail(f"{url}: the site was not sent its Host: {body!r}")
    address = own_address(host)
    if f"X-Forwarded-For: {address}" not in lines:
        fail(f"{url}: the site was not sent the client's address {address}: {body!r}")
    print(f"{url}: forwarded, Host {host}, X-Forwarded-For {address}")


def cmd_redirect(args):
    url, location = args
    status, got, _ = get_once(url)
    if status != 308 or got != location:
        fail(f"{url}: {status} to {got}, want 308 to {location}")
    print(f"{url}: {status} to {got}")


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
                time.sleep(POLL_SECONDS)


def cmd_login(args):
    email, password = args
    status, body = api("POST", "/api/v1/auth/login", body={"email": email, "password": password})
    if status != 200 or not isinstance(body, dict) or body.get("status") != "ok":
        fail(f"login {email}: {status} {body}")
    print(body["accessToken"])


def cmd_login_cookie(args):
    email, password = args
    status, body = api("POST", "/api/v1/auth/login", body={"email": email, "password": password})
    if status != 200 or not isinstance(body, dict) or body.get("status") != "ok":
        fail(f"login {email}: {status} {body}")
    for cookie in COOKIES:
        if cookie.name == SESSION_COOKIE:
            print(cookie.value)
            return
    fail(f"login {email}: no {SESSION_COOKIE} cookie")


def cmd_renew(args):
    # Straight in the header: this client runs anew for every command, so its cookie jar is empty.
    request = urllib.request.Request(f"https://{os.environ['WEBMAIL_HOST']}/api/v1/auth/session")
    request.add_header("Cookie", f"{SESSION_COOKIE}={args[0]}")
    try:
        with urllib.request.urlopen(request, context=context(), timeout=30) as response:
            body = json.loads(response.read())
    except urllib.error.HTTPError as err:
        fail(f"session: {err.code} {err.read().decode(errors='replace')}")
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


def account_of(token, address):
    accounts = require("GET accounts", api("GET", "/api/v1/accounts", token), 200)["accounts"]
    for account in accounts:
        if address in (account.get("imapUsername"), account.get("address")):
            return account
    fail(f"no account {address} among {[a.get('imapUsername') for a in accounts]}")


def cmd_account_opens(args):
    token, address = args
    account = account_of(token, address)
    folders = require(f"GET {address}'s folders", api("GET", f"/api/v1/accounts/{account['id']}/folders", token), 200)
    if "INBOX" not in json.dumps(folders):
        fail(f"{address}'s folders have no INBOX: {folders}")
    status = account_of(token, address).get("credentialStatus")
    if status != "ok":
        fail(f"{address}'s credentialStatus: {status}")
    print(f"{address}: folders listed with its stored password; credentialStatus ok")


def cmd_webmail_send(args):
    token, sender, to, subject = args
    account = account_of(token, sender)
    body = require(f"send as {sender}", api("POST", f"/api/v1/accounts/{account['id']}/messages", token,
                                            {"from": sender, "to": [to], "subject": subject, "textBody": subject}), 200)
    if body.get("accepted") != [to] or body.get("sentCopyError"):
        fail(f"send as {sender}: {body}")
    print(f"sent through the webmail as {sender}: {subject}")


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


def send(host, user, password, to, subject):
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
            time.sleep(POLL_SECONDS)
    print(f"sent {subject!r} from {user} to {to}")


def cmd_send(args):
    send(*args)


def subjects(host, user, password, folder):
    """The subjects of the messages in a folder, None when it doesn't exist."""
    with imaplib.IMAP4_SSL(host, 993, ssl_context=context(), timeout=30) as imap:
        imap.login(user, password)
        status, _ = imap.select(f'"{folder}"', readonly=True)
        if status != "OK":
            return None
        _, found = imap.search(None, "ALL")
        out = []
        for num in found[0].split():
            _, parts = imap.fetch(num, "(BODY.PEEK[HEADER.FIELDS (SUBJECT)])")
            header = BytesHeaderParser().parsebytes(parts[0][1])
            out.append(str(header.get("Subject", "")).strip())
        return out


def cmd_count(args):
    host, user, password, subject, want, seconds = args
    want, seconds = int(want), int(seconds)
    deadline = time.time() + WAIT_SECONDS
    while (subjects(host, user, password, "INBOX") or []).count(subject) < want:
        if time.time() > deadline:
            fail(f"fewer than {want} {subject!r} for {user} within {WAIT_SECONDS}s")
        time.sleep(POLL_SECONDS)
    time.sleep(seconds)
    got = (subjects(host, user, password, "INBOX") or []).count(subject)
    if got != want:
        fail(f"{got} {subject!r} for {user}, want {want}")
    print(f"{user} has {want} {subject!r}, still after {seconds}s")


def propfind(host, path, user, password):
    """A Depth 0 PROPFIND for the signed-in principal, as a phone's calendar app starts; returns
    (status, body)."""
    body = (
        '<?xml version="1.0" encoding="utf-8"?>'
        '<d:propfind xmlns:d="DAV:"><d:prop><d:current-user-principal/></d:prop></d:propfind>'
    )
    auth = base64.b64encode(f"{user}:{password}".encode()).decode()
    conn = http.client.HTTPSConnection(host, 443, context=context(), timeout=30)
    try:
        conn.request("PROPFIND", path, body=body, headers={
            "Authorization": "Basic " + auth, "Depth": "0", "Content-Type": "application/xml; charset=utf-8"})
        response = conn.getresponse()
        return response.status, response.read().decode(errors="replace")
    finally:
        conn.close()


def cmd_caldav(args):
    host, user, password = args
    status, location, _ = get_once(f"https://{host}/.well-known/caldav")
    if status not in (301, 302, 303, 307, 308) or not location:
        fail(f"/.well-known/caldav on {host}: {status}, expected a redirect")
    path = urllib.parse.urlsplit(urllib.parse.urljoin(f"https://{host}/", location)).path
    status, body = propfind(host, path, user, password)
    if status != 207 or "current-user-principal" not in body:
        fail(f"PROPFIND {path} as {user}: {status} {body[:200]}")
    status, _ = propfind(host, path, user, password + "-wrong")
    if status != 401:
        fail(f"PROPFIND {path} with a wrong password: {status}, expected 401")
    print(path)


def cmd_sieve_starttls(args):
    (host,) = args
    with socket.create_connection((host, 4190), timeout=30) as raw:
        f = raw.makefile("rb")
        greeting = []
        while True:
            line = f.readline().decode().strip()
            greeting.append(line)
            if line.startswith(("OK", "NO", "BYE")) or not line:
                break
        if not greeting[-1].startswith("OK") or '"STARTTLS"' not in greeting:
            fail(f"{host}:4190 greeting: {greeting}")
        raw.sendall(b"STARTTLS\r\n")
        answer = f.readline().decode().strip()
        if not answer.startswith("OK"):
            fail(f"{host}:4190 STARTTLS: {answer}")
        with context().wrap_socket(raw, server_hostname=host) as tls:
            tf = tls.makefile("rb")
            capabilities = []
            while True:
                line = tf.readline().decode().strip()
                capabilities.append(line)
                if line.startswith(("OK", "NO", "BYE")) or not line:
                    break
            if not any(c.startswith('"SASL"') and "PLAIN" in c for c in capabilities):
                fail(f"{host}:4190 after STARTTLS: {capabilities}")
    print(f"{host}:4190 answers ManageSieve; STARTTLS with a valid certificate, then SASL offered")


def account_id(token):
    status, body = api("GET", "/api/v1/accounts", token)
    if status != 200:
        fail(f"GET accounts: {status} {body}")
    return body["accounts"][0]["id"]


def cmd_set_filters(args):
    token, rules = args
    account = account_id(token)
    body = require("PUT filters", api("PUT", f"/api/v1/accounts/{account}/filters", token, json.loads(rules)), 200)
    if not body.get("active"):
        body = require("activate filters", api("POST", f"/api/v1/accounts/{account}/filters/activate", token), 200)
    if not body.get("active"):
        fail(f"filters not active: {body}")
    print(f"filters saved and active: {[rule['name'] for rule in body['rules']]}")


def cmd_set_auto_reply(args):
    token, value = args
    account = account_id(token)
    body = require("PUT auto-reply", api("PUT", f"/api/v1/accounts/{account}/auto-reply", token, json.loads(value)),
                   200)
    print(f"auto-reply: on={body.get('on')} subject={body.get('subject')!r}")


def cmd_filters_available(args):
    (token,) = args
    account = require("GET accounts", api("GET", "/api/v1/accounts", token), 200)["accounts"][0]
    features = account.get("features")
    if features != {"filters": True, "autoReply": True}:
        fail(f"features: {features}")
    require("GET filters", api("GET", f"/api/v1/accounts/{account['id']}/filters", token), 200)
    print(f"filters and auto-reply offered: {features}")


def watch_events(token, account, folder, events):
    """Reads the webmail's live events for folder into the queue events, as (name, data) pairs; a
    ("connected", None) first."""
    url = f"https://{os.environ['WEBMAIL_HOST']}/api/v1/accounts/{account}/events?folder={folder}"
    request = urllib.request.Request(url)
    request.add_header("Authorization", f"Bearer {token}")
    try:
        with opener().open(request, timeout=WAIT_SECONDS) as response:
            name = None
            for raw in response:
                line = raw.decode().rstrip("\r\n")
                if line == ": connected":
                    events.put(("connected", None))
                elif line.startswith("event: "):
                    name = line[len("event: "):]
                elif line.startswith("data: ") and name:
                    events.put((name, json.loads(line[len("data: "):])))
                    name = None
    except (urllib.error.URLError, OSError) as err:
        events.put(("error", str(err)))


def next_event(events, until, wanted):
    """The next event named in wanted before the time until, or None."""
    while True:
        left = until - time.time()
        if left <= 0:
            return None
        try:
            name, data = events.get(timeout=left)
        except queue.Empty:
            return None
        if name == "error":
            fail(f"live events: {data}")
        if name in wanted:
            return name, data


def cmd_filter_delivery(args):
    token, user, password, folder, sender_host, sender, sender_password, filtered, plain = args
    host = os.environ["WEBMAIL_HOST"]
    account = account_id(token)
    events = queue.Queue()
    threading.Thread(target=watch_events, args=(token, account, "INBOX", events), daemon=True).start()
    if next_event(events, time.time() + 60, {"connected"}) is None:
        fail("the inbox's live events did not connect")

    send(sender_host, sender, sender_password, user, filtered)
    deadline = time.time() + WAIT_SECONDS
    while filtered not in (subjects(host, user, password, folder) or []):
        if time.time() > deadline:
            fail(f"{filtered!r} did not reach {folder} within {WAIT_SECONDS}s")
        time.sleep(POLL_SECONDS)
    print(f"{user} has {filtered!r} in {folder}")
    # The webmail watches the inbox with IMAP IDLE, which mox answers as a message is delivered, and
    # batches what it hears for a third of a second: a message in the inbox would show within a second
    # or two. The plain message below shows how long one takes; this waits several times that.
    quiet = 6
    event = next_event(events, time.time() + quiet, {"new"})
    if event is not None:
        fail(f"a new mail event for the inbox while the message was filed in {folder}: {event}")
    if filtered in (subjects(host, user, password, "INBOX") or []):
        fail(f"{filtered!r} is in the inbox too")
    print(f"no new mail event for the inbox in {quiet}s, and {filtered!r} is not in it")

    # The watch works: a message the filters don't touch raises one.
    send(sender_host, sender, sender_password, user, plain)
    sent = time.time()
    event = next_event(events, time.time() + WAIT_SECONDS, {"new"})
    if event is None:
        fail(f"no new mail event for {plain!r} within {WAIT_SECONDS}s")
    took = time.time() - sent
    if plain not in (subjects(host, user, password, "INBOX") or []):
        fail(f"{plain!r} is not in the inbox")
    print(f"{plain!r} arrived in the inbox with a new mail event {took:.1f}s after it was sent, its delivery included: {event[1]}")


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
            time.sleep(POLL_SECONDS)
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


# --- Moving in from another mail server ----------------------------------------------------------


LIST_LINE = re.compile(rb'^\((?P<attrs>[^)]*)\) (?:"(?:[^"\\]|\\.)*"|NIL) (?P<name>.+)$')
SPECIAL_USES = {"\\sent", "\\junk", "\\drafts", "\\trash", "\\archive", "\\all", "\\flagged"}


def folders(imap):
    """(name, special use or None) of every folder that can be opened."""
    status, lines = imap.list('""', "* RETURN (SPECIAL-USE)")
    if status != "OK":
        fail(f"LIST: {status} {lines}")
    out = []
    for line in lines:
        if isinstance(line, tuple):
            # A name sent as a literal.
            attrs, name = re.match(rb"^\(([^)]*)\)", line[0]).group(1), line[1]
        else:
            m = LIST_LINE.match(line)
            if not m:
                fail(f"LIST line: {line!r}")
            attrs, name = m.group("attrs"), m.group("name")
            if name.startswith(b'"'):
                name = name[1:-1].replace(b'\\"', b'"').replace(b"\\\\", b"\\")
        attrs = attrs.decode().lower().split()
        if "\\noselect" in attrs or "\\nonexistent" in attrs:
            continue
        use = next((a for a in attrs if a in SPECIAL_USES), None)
        out.append((name.decode(), use))
    return out


COMMANDS = {
    "fetch": cmd_fetch,
    "wait-https": cmd_wait_https,
    "login": cmd_login,
    "login-refused": cmd_login_refused,
    "title": cmd_title,
    "site": cmd_site,
    "redirect": cmd_redirect,
    "add-mailbox": cmd_add_mailbox,
    "mailboxes": cmd_mailboxes,
    "login-cookie": cmd_login_cookie,
    "renew": cmd_renew,
    "account-opens": cmd_account_opens,
    "webmail-send": cmd_webmail_send,
    "setup-refused": cmd_setup_refused,
    "setup": cmd_setup,
    "setup-step": cmd_setup_step,
    "put-setting": cmd_put_setting,
    "finish-setup": cmd_finish_setup,
    "setup-closed": cmd_setup_closed,
    "send": cmd_send,
    "expect": cmd_expect,
    "closed": cmd_closed,
    "caldav": cmd_caldav,
    "sieve-starttls": cmd_sieve_starttls,
    "set-filters": cmd_set_filters,
    "set-auto-reply": cmd_set_auto_reply,
    "filters-available": cmd_filters_available,
    "filter-delivery": cmd_filter_delivery,
    "count": cmd_count,
}

if __name__ == "__main__":
    if len(sys.argv) < 2 or sys.argv[1] not in COMMANDS:
        fail(__doc__)
    COMMANDS[sys.argv[1]](sys.argv[2:])
