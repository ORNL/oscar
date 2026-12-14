#!/usr/bin/env python3
"""
OSCAR-MIKE phone simulator.

Unlike the RS-350 and D5 mocks, which are servers the node dials, a phone dials the node: this is
an HTTP client of the node's phone upload endpoint (/sensorhub/buckets/mobile/<lane>), sending
what the OSCAR-MIKE app sends:
  * POST .../live, a JSON batch of readings, one sample per second: gamma (and neutron) rate,
    dose, alarm state and GPS fix of a walker following a waypoint route;
  * POST .../event when each alarm ends: the alarm summary as the multipart field "event" and,
    for a spectroscopic detector, the alarm's N42 as the file "foreground" (<eventId>.n42). In
    pager mode (an STE or Polimaster counter) no file is sent.
It sends Basic credentials until the node sets an OSCAR_SESSION cookie, then reuses the cookie; a
401 on the cookie goes back to Basic. On 4.0 a Basic request whose credentials were verified in the
last 30 s is answered from the node's credentials cache without a new session, so the cookie can
take up to 30 s to arrive (on 3.11 every Basic request set one). Readings that could not be sent
are kept and sent in order later, as the phone does after an outage.

The run repeats a timeline of --cycle seconds: walking with fixes, an alarm from --alarm-at for
--alarm-for seconds, then a GPS gap from --fix-gap-at for --fix-gap-for seconds in which counts
keep coming without a fix (the viewer's "Position as of" case).

Stdlib only. Usage:
    python3 -I phone_mock.py --url https://localhost --lane PHONE1 --user phone-1 \\
        --password-file phone-pw.txt --insecure [--mode d3s|pager] [--n42 alarm.n42] [--config cfg.json]
The password can also come from PHONE_PASSWORD. Config file (JSON) overrides DEFAULT_CONFIG keys.
"""
import argparse
import base64
import collections
import json
import math
import os
import random
import re
import ssl
import sys
import time
import urllib.error
import urllib.request
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_N42 = os.path.join(HERE, "..", "..", "include", "osh-oakridge-modules", "sensors",
                           "sensorhub-driver-phone", "src", "test", "resources", "phone",
                           "phone-d3s-alarm-4096.n42")
SESSION_COOKIE = "OSCAR_SESSION"
MAX_SAMPLES_PER_POST = 600
MAX_BACKLOG = 3600

DEFAULT_CONFIG = {
    "speed_mps": 1.4,
    "start_waypoint": 4,
    # The RS-350 mock's Arlington loop, joined at another gate so the two walkers do not overlap
    "route": [
        [38.88340, -77.06653],
        [38.87890, -77.06580],
        [38.87310, -77.06520],
        [38.86782, -77.06666],
        [38.86940, -77.07230],
        [38.87678, -77.07849],
        [38.88210, -77.07360],
        [38.88773, -77.06768],
        [38.88560, -77.06600],
    ],
    "cycle_s": 150,
    "alarm_at_s": 30,
    "alarm_for_s": 20,
    "fix_gap_at_s": 70,
    "fix_gap_for_s": 40,
    "post_every_s": 1,
    "d3s": {"kind": "d3s", "manufacturer": "Kromek", "model": "D3S", "serial": "SGM900001", "firmware": "2.1",
            "channels": 4096, "spectrum": True, "neutron": True,
            "background_cps": 150.0, "alarm_peak_cps": 950.0, "neutron_cps": 0.2,
            "usvh_per_cps": 0.00055, "drf": "Kromek-D3S", "nuclide": "Cs-137", "category": "Industrial"},
    "pager": {"kind": "ste", "manufacturer": "STE", "model": "PRD", "serial": "STE00042", "firmware": "1.0",
              "channels": 0, "spectrum": False, "neutron": False,
              "background_cps": 12.0, "alarm_peak_cps": 80.0, "neutron_cps": None,
              "usvh_per_cps": 0.008, "drf": None, "nuclide": None, "category": None},
}

M_PER_DEG_LAT = 111_320.0


def dist_m(lat1, lon1, lat2, lon2):
    dy = (lat2 - lat1) * M_PER_DEG_LAT
    dx = (lon2 - lon1) * M_PER_DEG_LAT * math.cos(math.radians(lat1))
    return math.hypot(dx, dy)


def poisson(lam):
    """Poisson sample; gaussian approximation for large lambda."""
    if lam > 50:
        return max(0, int(random.gauss(lam, math.sqrt(lam))))
    l, k, p = math.exp(-lam), 0, 1.0
    while True:
        p *= random.random()
        if p <= l:
            return k
        k += 1


def iso(t):
    """Epoch seconds as the phone writes times: 2026-11-26T12:00:00.000Z."""
    ms = int(round(t * 1000))
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(ms // 1000)) + ".%03dZ" % (ms % 1000)


class Walker:
    """Constant-speed waypoint follower, loops forever."""

    def __init__(self, route, speed_mps, start=0):
        self.route = route
        self.speed = speed_mps
        self.seg = start % len(route)
        self.seg_pos = 0.0

    def step(self, dt):
        remaining = self.speed * dt
        while remaining > 0:
            a = self.route[self.seg]
            b = self.route[(self.seg + 1) % len(self.route)]
            seg_len = dist_m(a[0], a[1], b[0], b[1])
            if self.seg_pos + remaining < seg_len:
                self.seg_pos += remaining
                remaining = 0
            else:
                remaining -= (seg_len - self.seg_pos)
                self.seg = (self.seg + 1) % len(self.route)
                self.seg_pos = 0.0

    def position(self):
        a = self.route[self.seg]
        b = self.route[(self.seg + 1) % len(self.route)]
        seg_len = max(dist_m(a[0], a[1], b[0], b[1]), 0.01)
        f = min(self.seg_pos / seg_len, 1.0)
        return a[0] + (b[0] - a[0]) * f, a[1] + (b[1] - a[1]) * f


class NodeClient:
    """The phone's side of the node: Basic until a session cookie arrives, then the cookie; 401 on it goes back to Basic."""

    def __init__(self, base_url, lane, user, password, ssl_context=None, timeout_s=15.0):
        base = base_url.rstrip("/")
        if base.endswith("/sensorhub"):
            base = base[: -len("/sensorhub")]
        self.lane_url = f"{base}/sensorhub/buckets/mobile/{lane}"
        self.basic = "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode()
        self.ssl_context = ssl_context
        self.timeout_s = timeout_s
        self.cookie = None
        self.basic_sent = 0

    def _send(self, method, url, headers, body):
        req = urllib.request.Request(url, data=body, method=method, headers=headers)
        try:
            with urllib.request.urlopen(req, context=self.ssl_context, timeout=self.timeout_s) as resp:
                return resp.status, resp.read().decode("utf-8", "replace"), resp.headers
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode("utf-8", "replace"), e.headers

    def call(self, method, path="", body=None, content_type=None):
        """(status, body text); status 0 when the node did not answer."""
        url = self.lane_url + path

        def attempt(with_cookie):
            headers = {"Accept": "application/json", "User-Agent": "oscar-phone-mock"}
            if content_type:
                headers["Content-Type"] = content_type
            if with_cookie and self.cookie:
                headers["Cookie"] = self.cookie
            else:
                headers["Authorization"] = self.basic
                self.basic_sent += 1
            try:
                status, text, resp_headers = self._send(method, url, headers, body)
            except (OSError, ValueError) as e:
                return 0, f"no answer: {e}"
            for value in resp_headers.get_all("Set-Cookie") or []:
                if value.startswith(SESSION_COOKIE + "="):
                    self.cookie = value.split(";", 1)[0]
            return status, text

        had_cookie = self.cookie is not None
        status, text = attempt(True)
        if status == 401 and had_cookie:
            self.cookie = None
            status, text = attempt(False)
        return status, text

    def post_json(self, path, obj):
        return self.call("POST", path, json.dumps(obj).encode(), "application/json")

    def post_event(self, event, n42_name=None, n42=None):
        boundary = "oscarmike-" + uuid.uuid4().hex
        parts = [f"--{boundary}\r\nContent-Disposition: form-data; name=\"event\"\r\n"
                 f"Content-Type: application/json; charset=utf-8\r\n\r\n".encode() + json.dumps(event).encode() + b"\r\n"]
        if n42 is not None:
            parts.append(f"--{boundary}\r\nContent-Disposition: form-data; name=\"foreground\"; filename=\"{n42_name}\"\r\n"
                         f"Content-Type: application/xml\r\n\r\n".encode() + n42 + b"\r\n")
        body = b"".join(parts) + f"--{boundary}--\r\n".encode()
        return self.call("POST", "/event", body, f"multipart/form-data; boundary={boundary}")


def stamp_n42(template, start, fix):
    """The fixture N42 dated to this alarm (Foreground first, Background two minutes before) at its position."""
    xml = re.sub(r'n42DocUUID="[^"]*"', f'n42DocUUID="{uuid.uuid4()}"', template, count=1)
    stamps = iter([iso(start), iso(start - 120)])
    xml = re.sub(r"<StartDateTime>[^<]*</StartDateTime>",
                 lambda m: f"<StartDateTime>{next(stamps, iso(start))}</StartDateTime>", xml)
    if fix:
        xml = re.sub(r"<LatitudeValue>[^<]*</LatitudeValue>", f"<LatitudeValue>{fix[0]:.7f}</LatitudeValue>", xml)
        xml = re.sub(r"<LongitudeValue>[^<]*</LongitudeValue>", f"<LongitudeValue>{fix[1]:.7f}</LongitudeValue>", xml)
    return xml


class Simulator:
    def __init__(self, cfg, mode, client, n42_template=None, log=print):
        self.cfg = cfg
        self.mode = mode
        self.det = cfg[mode]
        self.client = client
        self.n42_template = n42_template
        self.log = log
        self.walker = Walker(cfg["route"], cfg["speed_mps"], cfg.get("start_waypoint", 0))
        self.backlog = collections.deque(maxlen=MAX_BACKLOG)
        self.events = collections.deque()
        self.alarm = None
        self.t0 = None
        self.last_t = None
        self.last_post = None
        self.battery = 92.0
        self.stats = collections.Counter()

    def _phase(self, t):
        return (t - self.t0) % self.cfg["cycle_s"]

    def _alarm_level(self, t):
        """0 outside the alarm, else a triangle from the alarm's start to its end, 0..1."""
        c, a, n = self._phase(t), self.cfg["alarm_at_s"], self.cfg["alarm_for_s"]
        if not (a <= c < a + n):
            return 0.0
        x = (c - a) / max(n, 1)
        return max(0.2, 1.0 - abs(2 * x - 1))

    def _has_fix(self, t):
        c, g, n = self._phase(t), self.cfg["fix_gap_at_s"], self.cfg["fix_gap_for_s"]
        return not (n > 0 and g <= c < g + n)

    def sample(self, t):
        det = self.det
        level = self._alarm_level(t)
        lam = det["background_cps"] + level * (det["alarm_peak_cps"] - det["background_cps"])
        g_cps = float(poisson(lam))
        dose = round(g_cps * det["usvh_per_cps"], 4)
        n_cps = None
        if det["neutron"]:
            n_cps = round(poisson(det["neutron_cps"] * 10) / 10.0, 3)
        active = level > 0
        lat, lon = self.walker.position()
        s = {"t": iso(t), "gCps": g_cps, "doseUSvh": dose,
             "alarm": {"active": active, "kind": "GAMMA" if active else "NONE",
                       "level": (2 + int(level * 5)) if active and self.mode == "pager" else None}}
        if n_cps is not None:
            s["nCps"] = n_cps
        if self._has_fix(t):
            s["fix"] = {"lat": round(lat, 7), "lon": round(lon, 7), "alt": 21.0, "hAcc": 4.0, "t": iso(t)}
        self._track_alarm(t, active, g_cps, n_cps, dose, (lat, lon), s["alarm"]["level"])
        return s

    def _track_alarm(self, t, active, g_cps, n_cps, dose, pos, level):
        if active:
            if self.alarm is None:
                self.alarm = {"start": t, "fix": pos, "max_g": 0.0, "max_n": 0.0, "max_dose": 0.0, "level": 0}
                self.log(f"[phone-sim] ALARM at {pos[0]:.5f},{pos[1]:.5f}")
            a = self.alarm
            a["end"] = t
            a["max_g"] = max(a["max_g"], g_cps)
            a["max_n"] = max(a["max_n"], n_cps or 0.0)
            a["max_dose"] = max(a["max_dose"], dose)
            a["level"] = max(a["level"], level or 0)
        elif self.alarm is not None:
            self.events.append(self._event(self.alarm))
            self.alarm = None

    def _event(self, a):
        det = self.det
        event_id = time.strftime("%Y%m%dT%H%M%SZ", time.gmtime(a["start"])) + "-" + uuid.uuid4().hex[:4]
        event = {
            "v": 1, "eventId": event_id, "startTime": iso(a["start"]), "endTime": iso(a["end"] + 1),
            "alarmKind": "GAMMA", "alarmLevel": a["level"] or None,
            "maxGammaCps": round(a["max_g"], 1),
            "maxNeutronCps": round(a["max_n"], 2) if det["neutron"] else None,
            "neutronBackgroundCps": det["neutron_cps"] if det["neutron"] else None,
            "maxDoseUSvh": round(a["max_dose"], 4),
            "peakSigma": None,
            "alarmFix": {"lat": round(a["fix"][0], 7), "lon": round(a["fix"][1], 7)},
            "model": det["model"], "serial": det["serial"],
            "identification": det["nuclide"],
            "nuclides": ([{"name": det["nuclide"], "category": det["category"], "confidence": 90.0}]
                         if det["nuclide"] else []),
            "webId": {"enabled": False, "drf": det["drf"]},
        }
        n42 = None
        if det["spectrum"] and self.n42_template is not None:
            n42 = stamp_n42(self.n42_template, a["start"], a["fix"]).encode()
        return event, n42

    def batch(self, samples):
        det = self.det
        return {
            "v": 1,
            "device": {"appVersion": "phone-mock", "batteryPct": int(self.battery)},
            "detector": {"kind": det["kind"], "manufacturer": det["manufacturer"], "model": det["model"],
                         "serial": det["serial"], "firmware": det["firmware"], "batteryPct": 77,
                         "neutronCapable": det["neutron"], "spectrum": det["spectrum"],
                         "channels": det["channels"] if det["spectrum"] else 0},
            "samples": samples,
        }

    def step(self, t):
        """One second of the run: move, read, and send what is due."""
        if self.t0 is None:
            self.t0 = t
        elif self.last_t is not None:
            self.walker.step(t - self.last_t)
        self.last_t = t
        self.battery = max(5.0, self.battery - 0.003)
        self.backlog.append(self.sample(t))
        if self.last_post is None or t - self.last_post >= self.cfg["post_every_s"]:
            self.last_post = t
            self.send_live()
            self.send_events()

    def send_live(self):
        while self.backlog:
            chunk = list(self.backlog)[:MAX_SAMPLES_PER_POST]
            status, text = self.client.post_json("/live", self.batch(chunk))
            if status == 200:
                for _ in chunk:
                    self.backlog.popleft()
                self.stats["live_ok"] += 1
                continue
            self.stats["live_failed"] += 1
            if status in (400, 413):
                self.log(f"[phone-sim] live batch refused ({status}): {text[:200]}; dropped")
                for _ in chunk:
                    self.backlog.popleft()
            else:
                self.log(f"[phone-sim] live upload failed ({status}): {text[:200]}; {len(self.backlog)} kept")
            return

    def send_events(self):
        while self.events:
            event, n42 = self.events[0]
            status, text = self.client.post_event(event, event["eventId"] + ".n42" if n42 else None, n42)
            if status in (200, 201):
                reply = json.loads(text) if text.strip().startswith("{") else {}
                self.log(f"[phone-sim] event {event['eventId']} {reply.get('status')} as occupancy "
                         f"{reply.get('occupancyObsId')} (n42 {reply.get('n42')})")
                self.events.popleft()
                self.stats["events_ok"] += 1
                continue
            if status in (400, 409, 413):
                self.log(f"[phone-sim] event {event['eventId']} refused ({status}): {text[:200]}; dropped")
                self.events.popleft()
                self.stats["events_refused"] += 1
                continue
            self.log(f"[phone-sim] event {event['eventId']} not sent ({status}); retrying")
            return


def ssl_context(args):
    if args.insecure:
        return ssl._create_unverified_context()
    if args.cacert:
        return ssl.create_default_context(cafile=args.cacert)
    return None


def read_password(args):
    if args.password_file:
        with open(args.password_file) as f:
            return f.read().strip()
    pw = os.environ.get("PHONE_PASSWORD")
    if not pw:
        sys.exit("phone_mock: give --password-file or set PHONE_PASSWORD")
    return pw


def main(argv=None):
    ap = argparse.ArgumentParser(description="OSCAR-MIKE phone simulator (an HTTP client of the node)")
    ap.add_argument("--url", default=os.environ.get("PHONE_URL", "https://localhost"),
                    help="the node's address (default $PHONE_URL or https://localhost)")
    ap.add_argument("--lane", default=os.environ.get("PHONE_LANE", "PHONE1"), help="the phone lane's uniqueID")
    ap.add_argument("--user", default=os.environ.get("PHONE_USER", "phone-1"))
    ap.add_argument("--password-file")
    ap.add_argument("--insecure", action="store_true", help="accept the node's self-signed certificate")
    ap.add_argument("--cacert", help="CA file to trust instead")
    ap.add_argument("--mode", choices=["d3s", "pager"], default="d3s",
                    help="d3s: spectrum, neutrons and an N42 per alarm; pager: counts only, no file")
    ap.add_argument("--n42", default=DEFAULT_N42, help="N42 fixture sent with each d3s alarm")
    ap.add_argument("--config", help="JSON file overriding DEFAULT_CONFIG keys")
    ap.add_argument("--duration", type=float, default=0, help="stop after this many seconds (0: run until killed)")
    args = ap.parse_args(argv)

    cfg = json.loads(json.dumps(DEFAULT_CONFIG))
    if args.config:
        with open(args.config) as f:
            cfg.update(json.load(f))
    template = None
    if args.mode == "d3s":
        try:
            with open(args.n42, encoding="utf-8") as f:
                template = f.read()
        except OSError as e:
            sys.exit(f"phone_mock: cannot read the N42 fixture {args.n42}: {e} (use --n42, or --mode pager)")

    client = NodeClient(args.url, args.lane, args.user, read_password(args), ssl_context(args))
    sim = Simulator(cfg, args.mode, client, template, log=lambda m: print(m, flush=True))
    status, text = client.call("GET")
    print(f"[phone-sim] {client.lane_url} -> {status} {text[:200]}", flush=True)
    start = time.time()
    while not args.duration or time.time() - start < args.duration:
        t = time.time()
        sim.step(t)
        time.sleep(max(0.0, 1.0 - (time.time() - t)))
    print(f"[phone-sim] done: {dict(sim.stats)}; requests sent with Basic {client.basic_sent}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
