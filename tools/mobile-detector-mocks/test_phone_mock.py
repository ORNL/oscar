#!/usr/bin/env python3
"""python3 -I -m unittest discover -s tools/mobile-detector-mocks -p 'test_*.py'"""
import base64
import importlib.util
import json
import os
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("phone_mock", os.path.join(HERE, "phone_mock.py"))
pm = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pm)

USER, PASSWORD = "scratch-phone", "a-long-scratch-password"
BASIC = "Basic " + base64.b64encode(f"{USER}:{PASSWORD}".encode()).decode()

CONTRACT_DIR = os.environ.get("OSCAR_CONTRACT_DIR") or os.path.join(
    HERE, "..", "..", "include", "osh-oakridge-modules", "sensors", "sensorhub-driver-phone",
    "src", "test", "resources", "phone", "contract", "v1")


def shape(value):
    """The keys of a JSON value, nested; a list is the shape of its first element."""
    if isinstance(value, dict):
        return {k: shape(v) for k, v in value.items()}
    if isinstance(value, list):
        return [shape(value[0])] if value else []
    return None


def missing_keys(sent, contract, path=""):
    """Keys in what the mock sent that the contract fixture does not have."""
    out = []
    if isinstance(sent, dict) and isinstance(contract, dict):
        for k, v in sent.items():
            if k not in contract:
                out.append(path + k)
            else:
                out += missing_keys(v, contract[k], path + k + ".")
    elif isinstance(sent, list) and isinstance(contract, list) and sent and contract:
        out += missing_keys(sent[0], contract[0], path + "[].")
    return out


class FakeNode(BaseHTTPRequestHandler):
    """The node's side as the phone sees it: Basic opens a session, the cookie then authenticates."""

    def log_message(self, *args):
        pass

    def _handle(self, method):
        srv = self.server
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        auth = self.headers.get("Authorization")
        cookie = self.headers.get("Cookie")
        srv.requests.append((method, self.path, "basic" if auth else "cookie" if cookie else "none"))
        if srv.down > 0:
            srv.down -= 1
            return self._reply(503, {"status": 503})
        if cookie and srv.expire_cookie:
            srv.expire_cookie = False
            srv.session = None
            return self._reply(401, {"status": 401})
        if auth == BASIC:
            srv.session = f"s{len(srv.requests)}"
            set_cookie = f"{pm.SESSION_COOKIE}={srv.session}; Path=/; Secure; HttpOnly"
        elif cookie and srv.session and cookie == f"{pm.SESSION_COOKIE}={srv.session}":
            set_cookie = None
        else:
            return self._reply(401, {"status": 401})
        if not self.path.startswith("/sensorhub/buckets/mobile/PHONE1"):
            return self._reply(404, {"status": 404}, set_cookie)
        tail = self.path[len("/sensorhub/buckets/mobile/PHONE1"):]
        if method == "GET" and tail == "":
            return self._reply(200, {"laneUid": "urn:osh:system:lane:PHONE1", "started": True, "connected": False}, set_cookie)
        if method == "POST" and tail == "/live":
            batch = json.loads(body)
            srv.samples.extend(batch["samples"])
            srv.batches.append(batch)
            return self._reply(200, {"accepted": len(batch["samples"]), "dropped": 0}, set_cookie)
        if method == "POST" and tail == "/event":
            srv.events.append((self.headers.get("Content-Type"), body))
            return self._reply(201, {"status": "linked", "occupancyObsId": "obs1", "n42": "attached"}, set_cookie)
        return self._reply(404, {"status": 404}, set_cookie)

    def do_GET(self):
        self._handle("GET")

    def do_POST(self):
        self._handle("POST")

    def _reply(self, status, obj, set_cookie=None):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        if set_cookie:
            self.send_header("Set-Cookie", set_cookie)
        self.end_headers()
        self.wfile.write(data)


def short_cycle():
    cfg = json.loads(json.dumps(pm.DEFAULT_CONFIG))
    cfg.update({"cycle_s": 10, "alarm_at_s": 2, "alarm_for_s": 3, "fix_gap_at_s": 6, "fix_gap_for_s": 2,
                "post_every_s": 1})
    return cfg


class PhoneMockTest(unittest.TestCase):
    def setUp(self):
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), FakeNode)
        self.server.requests, self.server.samples, self.server.batches, self.server.events = [], [], [], []
        self.server.session, self.server.down, self.server.expire_cookie = None, 0, False
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"
        self.logs = []

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()

    def simulator(self, mode, template="<RadInstrumentData n42DocUUID=\"x\"><StartDateTime>old</StartDateTime>"
                                       "<StartDateTime>old</StartDateTime><LatitudeValue>0</LatitudeValue>"
                                       "<LongitudeValue>0</LongitudeValue></RadInstrumentData>"):
        client = pm.NodeClient(self.url, "PHONE1", USER, PASSWORD)
        return client, pm.Simulator(short_cycle(), mode, client, template if mode == "d3s" else None, log=self.logs.append)

    def run_for(self, sim, seconds, t0=1_795_000_000.0):
        for i in range(seconds):
            sim.step(t0 + i)

    def test_signs_in_once_then_reuses_the_session_cookie(self):
        client, sim = self.simulator("d3s")
        self.assertEqual(client.call("GET")[0], 200)
        self.run_for(sim, 12)
        kinds = [k for _, _, k in self.server.requests]
        self.assertEqual(kinds[0], "basic")
        self.assertTrue(all(k == "cookie" for k in kinds[1:]), kinds)
        self.assertEqual(client.basic_sent, 1)

    def test_a_refused_cookie_signs_in_again(self):
        client, sim = self.simulator("d3s")
        self.run_for(sim, 3)
        self.server.expire_cookie = True
        self.run_for(sim, 3, t0=1_795_000_003.0)
        self.assertEqual(client.basic_sent, 2)
        self.assertEqual(len(self.server.samples), 6, "nothing lost to the expired session")

    def test_walks_alarms_and_drops_fixes_on_the_timeline(self):
        _, sim = self.simulator("d3s")
        self.run_for(sim, 12)
        samples = self.server.samples
        self.assertEqual(len(samples), 12)
        self.assertEqual([s["alarm"]["active"] for s in samples[:6]], [False, False, True, True, True, False])
        self.assertEqual(["fix" in s for s in samples[5:9]], [True, False, False, True])
        self.assertTrue(all("nCps" in s for s in samples))
        times = [s["t"] for s in samples]
        self.assertEqual(times, sorted(times))
        self.assertTrue(times[0].endswith(".000Z"))
        first, later = samples[0]["fix"], samples[11]["fix"]
        self.assertNotEqual((first["lat"], first["lon"]), (later["lat"], later["lon"]), "the walker moves")
        detector = self.server.batches[0]["detector"]
        self.assertEqual((detector["model"], detector["channels"], detector["spectrum"]), ("D3S", 4096, True))

    def test_each_alarm_is_posted_as_an_event_with_its_n42(self):
        _, sim = self.simulator("d3s")
        self.run_for(sim, 12)
        self.assertEqual(len(self.server.events), 1)
        content_type, body = self.server.events[0]
        self.assertTrue(content_type.startswith("multipart/form-data; boundary="))
        text = body.decode()
        self.assertIn('name="event"', text)
        self.assertIn('name="foreground"; filename="', text)
        event = json.loads(text.split("\r\n\r\n", 1)[1].split("\r\n--", 1)[0])
        self.assertRegex(event["eventId"], r"^\d{8}T\d{6}Z-[0-9a-f]{4}$")
        self.assertIn(event["eventId"] + ".n42", text)
        self.assertEqual(event["alarmKind"], "GAMMA")
        self.assertEqual(event["nuclides"][0]["name"], "Cs-137")
        self.assertLess(event["startTime"], event["endTime"])
        self.assertIn("<StartDateTime>" + event["startTime"] + "</StartDateTime>", text, "the N42 is dated to the alarm")

    @unittest.skipUnless(os.path.isdir(CONTRACT_DIR), "contract fixtures not checked out (include/osh-oakridge-modules)")
    def test_what_the_mock_sends_is_in_the_shared_contract(self):
        _, sim = self.simulator("d3s")
        self.run_for(sim, 12)
        with open(os.path.join(CONTRACT_DIR, "live-batch.json")) as f:
            live = shape(json.load(f))
        with open(os.path.join(CONTRACT_DIR, "event.json")) as f:
            event = shape(json.load(f))
        for batch in self.server.batches:
            self.assertEqual(batch["v"], 1)
            self.assertEqual(missing_keys(shape(batch), live), [])
        _, body = self.server.events[0]
        sent = json.loads(body.decode().split("\r\n\r\n", 1)[1].split("\r\n--", 1)[0])
        self.assertEqual(missing_keys(shape(sent), event), [])

    def test_pager_mode_sends_counts_and_an_event_without_a_file(self):
        _, sim = self.simulator("pager")
        self.run_for(sim, 12)
        self.assertFalse(any("nCps" in s for s in self.server.samples))
        self.assertTrue(all(s["alarm"]["level"] for s in self.server.samples if s["alarm"]["active"]))
        self.assertEqual(self.server.batches[0]["detector"]["spectrum"], False)
        self.assertEqual(len(self.server.events), 1)
        text = self.server.events[0][1].decode()
        self.assertIn('name="event"', text)
        self.assertNotIn('name="foreground"', text)
        event = json.loads(text.split("\r\n\r\n", 1)[1].split("\r\n--", 1)[0])
        self.assertIsNotNone(event["alarmLevel"])
        self.assertEqual(event["nuclides"], [])

    def test_an_outage_is_caught_up_in_order(self):
        _, sim = self.simulator("d3s")
        self.run_for(sim, 2)
        self.server.down = 4
        self.run_for(sim, 6, t0=1_795_000_002.0)
        self.assertGreaterEqual(sim.stats["live_failed"], 3, "the node was down for several posts")
        times = [s["t"] for s in self.server.samples]
        self.assertEqual(len(times), 8, "every second arrives once the node answers again")
        self.assertEqual(times, sorted(times))
        self.assertEqual(len(set(times)), 8, "no sample sent twice")
        self.assertEqual(len(self.server.events), 1, "the alarm from the outage still arrives")
        self.assertEqual(len(sim.backlog), 0)

if __name__ == "__main__":
    unittest.main()
