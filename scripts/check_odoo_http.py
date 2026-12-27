"""Check the Odoo login form, preserving the database-selection session cookie."""

import argparse
import http.cookiejar
import time
import urllib.error
import urllib.parse
import urllib.request
from html.parser import HTMLParser


class LoginFormParser(HTMLParser):
    def __init__(self):
        super().__init__()
        self.inputs = set()

    def handle_starttag(self, tag, attrs):
        if tag == "input":
            self.inputs.add(dict(attrs).get("name"))


def check_login(url, *, attempts=30, timeout=3, delay=1):
    # ensure_db() can redirect to the same URL after setting session.db. Without
    # a cookie jar, each redirect creates another session and never reaches login.
    opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
    detail = "No response"
    for attempt in range(attempts):
        try:
            with opener.open(url, timeout=timeout) as response:
                parser = LoginFormParser()
                parser.feed(response.read().decode("utf-8", errors="replace"))
                if response.status == 200 and {"login", "password"}.issubset(parser.inputs):
                    return True, "HTTP 200; Odoo login form is available"
                detail = f"HTTP {response.status}; login form missing"
        except urllib.error.HTTPError as error:
            detail = f"HTTP {error.code}; {error.reason}"
            error.close()
        except (OSError, urllib.error.URLError) as error:
            detail = f"{type(error).__name__}: {error}"
        if attempt + 1 < attempts:
            time.sleep(delay)
    return False, detail


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--database", required=True)
    parser.add_argument("--port", type=int, default=8069)
    parser.add_argument("--attempts", type=int, default=30)
    parser.add_argument("--timeout", type=float, default=3)
    parser.add_argument("--delay", type=float, default=1)
    args = parser.parse_args()
    if args.attempts < 1 or args.timeout <= 0 or args.delay < 0 or not 1 <= args.port <= 65535:
        parser.error("Invalid retry, timeout or port settings")
    url = f"http://127.0.0.1:{args.port}/web/login?{urllib.parse.urlencode({'db': args.database})}"
    ok, detail = check_login(url, attempts=args.attempts, timeout=args.timeout, delay=args.delay)
    print(f"{'ODOO_HTTP_OK' if ok else 'ODOO_HTTP_FAILED'}: {detail}")
    raise SystemExit(0 if ok else 1)


if __name__ == "__main__":
    main()
