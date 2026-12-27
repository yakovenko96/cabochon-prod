import importlib.util
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

spec = importlib.util.spec_from_file_location("check_odoo_http", Path(__file__).parents[1] / "check_odoo_http.py")
health = importlib.util.module_from_spec(spec)
spec.loader.exec_module(health)
LOGIN = b'<form><input name="login"><input name="password" type="password"></form>'


class TestHttpHealth(unittest.TestCase):
    def serve(self, responder):
        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                responder(self)

            def log_message(self, *_args):
                pass

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return f"http://127.0.0.1:{server.server_port}/web/login?db=Prod"

    @staticmethod
    def reply(handler, status, body=b""):
        handler.send_response(status)
        handler.end_headers()
        handler.wfile.write(body)

    def test_database_selection_redirect_preserves_cookie(self):
        calls = []

        def respond(handler):
            calls.append(handler.headers.get("Cookie"))
            if not handler.headers.get("Cookie"):
                handler.send_response(302)
                handler.send_header("Location", handler.path)
                handler.send_header("Set-Cookie", "session_id=test-session; Path=/; HttpOnly")
                handler.end_headers()
            else:
                self.reply(handler, 200, LOGIN)

        ok, _detail = health.check_login(self.serve(respond), attempts=1)
        self.assertTrue(ok)
        self.assertEqual(calls, [None, "session_id=test-session"])

    def test_retries_temporary_startup_failure(self):
        calls = []

        def respond(handler):
            calls.append(1)
            self.reply(handler, 503 if len(calls) < 3 else 200, LOGIN)

        ok, _detail = health.check_login(self.serve(respond), attempts=3, delay=0)
        self.assertTrue(ok)
        self.assertEqual(len(calls), 3)

    def test_http_200_without_login_form_is_rejected(self):
        url = self.serve(lambda handler: self.reply(handler, 200, b'<a href="/web/login">login</a>'))
        ok, detail = health.check_login(url, attempts=1)
        self.assertFalse(ok)
        self.assertIn("login form missing", detail)

    def test_server_error_is_rejected(self):
        url = self.serve(lambda handler: self.reply(handler, 500))
        ok, detail = health.check_login(url, attempts=1)
        self.assertFalse(ok)
        self.assertIn("HTTP 500", detail)

    def test_unresolvable_redirect_loop_is_rejected(self):
        def respond(handler):
            handler.send_response(302)
            handler.send_header("Location", handler.path)
            handler.end_headers()

        ok, detail = health.check_login(self.serve(respond), attempts=1)
        self.assertFalse(ok)
        self.assertIn("HTTP 302", detail)


if __name__ == "__main__":
    unittest.main()
