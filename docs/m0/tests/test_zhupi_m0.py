"""python3 -m unittest discover tests"""
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest

SERVER = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "zhupi_m0.py")
META = "io.modelcontextprotocol/"


class ServerTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.log = os.path.join(self.dir.name, "events.jsonl")
        self.p = subprocess.Popen(
            [sys.executable, SERVER, "serve", "--wait", "2", "--log", self.log, "--code", "M0-abc"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, universal_newlines=True)

    def tearDown(self):
        self.p.stdin.close()
        self.p.wait(5)
        self.p.stdout.close()
        self.dir.cleanup()

    def send(self, method, rid=None, **params):
        message = {"jsonrpc": "2.0", "method": method, "params": params}
        if rid is not None:
            message["id"] = rid
        self.p.stdin.write(json.dumps(message) + "\n")
        self.p.stdin.flush()

    def read(self):
        return json.loads(self.p.stdout.readline())

    def call(self, rid, **arguments):
        self.send("tools/call", rid, name="request_review", arguments=dict(path="/r.md", **arguments))

    def test_legacy_round_answers_ping_while_waiting(self):
        self.send("initialize", 0, protocolVersion="2025-06-18")
        self.assertEqual(self.read()["result"]["protocolVersion"], "2025-06-18")
        self.send("notifications/initialized")
        start = time.time()
        self.call(1)
        self.send("ping", 2)
        self.assertEqual(self.read(), {"jsonrpc": "2.0", "id": 2, "result": {}})
        self.assertLess(time.time() - start, 1)
        reply = self.read()
        self.assertEqual(reply["id"], 1)
        self.assertGreaterEqual(time.time() - start, 2)
        self.assertIn("M0-abc", reply["result"]["content"][0]["text"])
        self.call(3, previous_session_id="m0-first")
        self.assertIn("通过", self.read()["result"]["content"][0]["text"])

    def test_modern_discover_and_version_error(self):
        self.send("server/discover", 1, _meta={META + "protocolVersion": "2026-07-28"})
        result = self.read()["result"]
        self.assertIn("2026-07-28", result["supportedVersions"])
        self.assertEqual(result["resultType"], "complete")
        self.send("tools/list", 2, _meta={META + "protocolVersion": "1900-01-01"})
        self.assertEqual(self.read()["error"]["code"], -32022)

    def test_cancel_sends_no_reply(self):
        self.call(1)
        self.send("notifications/cancelled", requestId=1)
        time.sleep(2.5)
        self.send("ping", 2)
        self.assertEqual(self.read()["id"], 2)

    def test_stdin_close_exits_while_waiting(self):
        self.call(1)
        self.p.stdin.close()
        self.assertEqual(self.p.wait(1.5), 0)


if __name__ == "__main__":
    unittest.main()
