#!/usr/bin/env python3
"""
Aspect RPM Modbus TCP simulator (stdlib-only reference implementation).

Emulates the device side of OSH sensorhub-driver-aspect (j2mod Modbus TCP FC=0x03):
  - Registers 0..7   (DeviceDescriptionRegisters): signature 0xA5EC, len 8, monitor id 1,
                     monitor base address 100, monitor register count 21.
  - Registers 100..120 (MonitorRegisters, 21 x 16-bit big-endian Modbus words with
                     little-endian 32-bit int/float word order matching AspectSensor).

Supports both automatic periodic gamma/neutron alarm occupancy cycles (--cycle-s)
and on-demand deterministic occupancy injection via an optional loopback HTTP control
endpoint (--control-port, POST /trigger {"type":"gamma"|"neutron"|"gamma-neutron"|"none","duration_s":3}).

Usage:
    python3 aspect_mock.py [--bind 0.0.0.0] [--port 10502] [--unit-id 2] [--cycle-s 12] [--control-port 0]
"""
import argparse
import http.server
import json
import socket
import struct
import threading
import time

SIGNATURE = 0xA5EC
MONITOR_BASE = 100
MONITOR_COUNT = 21

INPUT_NONE = 0x0000
INPUT_OCCUP0 = 0x0001

CH_NONE = 0x0000
CH_ALARM1 = 0x0001
CH_READY = 0x0080


def _pack_u32_le_words(val: int):
    raw = struct.pack("<I", val & 0xFFFFFFFF)
    return struct.unpack("<HH", raw)


def _pack_f32_le_words(val: float):
    raw = struct.pack("<f", float(val))
    return struct.unpack("<HH", raw)


def encode_monitor_registers(
    time_elapsed: int,
    input_signals: int,
    gamma_status: int,
    gamma_count: int,
    gamma_bg: float,
    gamma_var: float,
    neutron_status: int,
    neutron_count: int,
    neutron_bg: float,
    neutron_var: float,
    object_count: int,
    object_mark: int = 0,
    object_speed: int = 0,
    output_signals: int = 0,
):
    regs = [0] * 21
    regs[0], regs[1] = _pack_u32_le_words(time_elapsed)
    regs[2] = input_signals & 0xFFFF
    regs[3] = gamma_status & 0xFFFF
    regs[4], regs[5] = _pack_u32_le_words(gamma_count)
    regs[6], regs[7] = _pack_f32_le_words(gamma_bg)
    regs[8], regs[9] = _pack_f32_le_words(gamma_var)
    regs[10] = neutron_status & 0xFFFF
    regs[11], regs[12] = _pack_u32_le_words(neutron_count)
    regs[13], regs[14] = _pack_f32_le_words(neutron_bg)
    regs[15], regs[16] = _pack_f32_le_words(neutron_var)
    regs[17] = object_count & 0xFFFF
    regs[18] = object_mark & 0xFFFF
    regs[19] = object_speed & 0xFFFF
    regs[20] = output_signals & 0xFFFF
    return regs


def build_modbus_read_response(tx_id: int, unit_id: int, fc: int, regs):
    byte_count = len(regs) * 2
    pdu_len = 3 + byte_count
    header = struct.pack(">HHHBBB", tx_id, 0, pdu_len, unit_id, fc, byte_count)
    payload = b"".join(struct.pack(">H", r & 0xFFFF) for r in regs)
    return header + payload


def build_modbus_exception(tx_id: int, unit_id: int, fc: int, ex_code: int):
    return struct.pack(">HHHBBB", tx_id, 0, 3, unit_id, (fc | 0x80) & 0xFF, ex_code & 0xFF)


class AspectSimulatorState:
    def __init__(self, cycle_s: float = 12.0, occupancy_s: float = 3.0):
        self.lock = threading.Lock()
        self.start_mono = time.monotonic()
        self.cycle_s = float(cycle_s)
        self.occupancy_s = float(occupancy_s)
        self.object_count = 0
        self._in_auto_occ = False
        self._manual_until = 0.0
        self._manual_kind = "gamma"

    def trigger_manual(self, kind: str = "gamma", duration_s: float = 3.0):
        with self.lock:
            now = time.monotonic()
            if now >= self._manual_until:
                self.object_count += 1
            self._manual_kind = kind
            self._manual_until = now + max(0.5, float(duration_s))
            return self.object_count

    def snapshot_registers(self):
        with self.lock:
            now = time.monotonic()
            elapsed_ms = int((now - self.start_mono) * 1000) & 0x7FFFFFFF

            occupied = False
            kind = "none"
            if now < self._manual_until:
                occupied = True
                kind = self._manual_kind
            elif self.cycle_s > 0:
                pos = (now - self.start_mono) % self.cycle_s
                if pos < self.occupancy_s and (now - self.start_mono) >= 2.0:
                    if not self._in_auto_occ:
                        self._in_auto_occ = True
                        self.object_count += 1
                    occupied = True
                    kind = "gamma" if (self.object_count % 2 == 1) else "gamma-neutron"
                else:
                    self._in_auto_occ = False

            gamma_bg = 115.0
            gamma_var = 10.5
            neutron_bg = 1.5
            neutron_var = 0.4

            if occupied:
                in_sig = INPUT_OCCUP0
                g_alarm = kind in ("gamma", "gamma-neutron")
                n_alarm = kind in ("neutron", "gamma-neutron")
                g_status = (CH_ALARM1 | CH_READY) if g_alarm else CH_READY
                n_status = (CH_ALARM1 | CH_READY) if n_alarm else CH_READY
                g_count = 4250 if g_alarm else 125
                n_count = 18 if n_alarm else 2
                speed = 5200
                out_sig = 0x0003 if (g_alarm or n_alarm) else 0x0000
            else:
                in_sig = INPUT_NONE
                g_status = CH_NONE
                n_status = CH_NONE
                g_count = 112
                n_count = 1
                speed = 0
                out_sig = 0

            return encode_monitor_registers(
                time_elapsed=elapsed_ms,
                input_signals=in_sig,
                gamma_status=g_status,
                gamma_count=g_count,
                gamma_bg=gamma_bg,
                gamma_var=gamma_var,
                neutron_status=n_status,
                neutron_count=n_count,
                neutron_bg=neutron_bg,
                neutron_var=neutron_var,
                object_count=self.object_count,
                object_mark=1 if occupied else 0,
                object_speed=speed,
                output_signals=out_sig,
            )


class AspectModbusServer:
    def __init__(self, bind: str, port: int, unit_id: int, state: AspectSimulatorState):
        self.bind = bind
        self.port = port
        self.unit_id = unit_id
        self.state = state
        self._stop = threading.Event()
        self._sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self._sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self._sock.bind((bind, port))
        self._sock.listen(16)
        self.actual_port = self._sock.getsockname()[1]

    def _recv_exact(self, conn: socket.socket, n: int) -> bytes:
        chunks = []
        rem = n
        while rem > 0:
            data = conn.recv(rem)
            if not data:
                return b""
            chunks.append(data)
            rem -= len(data)
        return b"".join(chunks)

    def _handle_client(self, conn: socket.socket):
        try:
            while not self._stop.is_set():
                mbap = self._recv_exact(conn, 6)
                if len(mbap) < 6:
                    break
                tx_id, proto_id, length = struct.unpack(">HHH", mbap)
                if proto_id != 0 or length < 6:
                    break
                body = self._recv_exact(conn, length)
                if len(body) < length:
                    break
                unit_id, fc, ref, word_count = struct.unpack(">BBHH", body[:6])

                # Accept configured unit_id or broadcast/wildcard unit 0/1/2 if unit_id == 0
                if (self.unit_id > 0 and unit_id != self.unit_id) or fc != 0x03:
                    conn.sendall(build_modbus_exception(tx_id, unit_id, fc, 0x02))
                    continue

                if ref == 0 and word_count == 8:
                    desc = [SIGNATURE, 8, 1, MONITOR_BASE, MONITOR_COUNT, 0, 0, 0]
                    conn.sendall(build_modbus_read_response(tx_id, unit_id, fc, desc))
                elif ref == MONITOR_BASE and word_count == MONITOR_COUNT:
                    regs = self.state.snapshot_registers()
                    conn.sendall(build_modbus_read_response(tx_id, unit_id, fc, regs))
                else:
                    conn.sendall(build_modbus_exception(tx_id, unit_id, fc, 0x02))
        except OSError:
            pass
        finally:
            try:
                conn.close()
            except OSError:
                pass

    def serve_forever(self):
        self._sock.settimeout(0.5)
        while not self._stop.is_set():
            try:
                conn, _addr = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            t = threading.Thread(target=self._handle_client, args=(conn,), daemon=True)
            t.start()

    def close(self):
        self._stop.set()
        try:
            self._sock.close()
        except OSError:
            pass


def start_control_http(bind: str, port: int, state: AspectSimulatorState):
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, format, *args):
            pass

        def do_GET(self):
            if self.path == "/health":
                payload = json.dumps({"ok": True, "objectCount": state.object_count}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(payload)
                return
            self.send_response(404)
            self.end_headers()

        def do_POST(self):
            if self.path == "/trigger":
                length = int(self.headers.get("Content-Length", "0") or "0")
                raw = self.rfile.read(min(length, 4096)) if length > 0 else b"{}"
                try:
                    data = json.loads(raw.decode("utf-8"))
                except ValueError:
                    data = {}
                kind = str(data.get("type", "gamma"))
                dur = float(data.get("duration_s", 3.0))
                obj_cnt = state.trigger_manual(kind=kind, duration_s=dur)
                payload = json.dumps({"triggered": kind, "duration_s": dur, "objectCount": obj_cnt}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(payload)
                return
            self.send_response(404)
            self.end_headers()

    srv = http.server.ThreadingHTTPServer((bind, port), Handler)
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    return srv


def main():
    parser = argparse.ArgumentParser(description="Aspect RPM Modbus TCP simulator")
    parser.add_argument("--bind", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=10502)
    parser.add_argument("--unit-id", type=int, default=2, help="Modbus unit ID (0 accepts any)")
    parser.add_argument("--cycle-s", type=float, default=12.0, help="Auto occupancy cycle seconds (0 to disable)")
    parser.add_argument("--occupancy-s", type=float, default=3.0, help="Auto occupancy duration seconds")
    parser.add_argument("--control-port", type=int, default=0, help="Optional HTTP trigger port (0 to disable)")
    args = parser.parse_args()

    state = AspectSimulatorState(cycle_s=args.cycle_s, occupancy_s=args.occupancy_s)
    srv = AspectModbusServer(args.bind, args.port, args.unit_id, state)
    ctrl = None
    if args.control_port > 0:
        ctrl = start_control_http("127.0.0.1", args.control_port, state)
    print(f"Aspect Modbus TCP mock listening on {args.bind}:{srv.actual_port} (unit_id={args.unit_id}, cycle_s={args.cycle_s})", flush=True)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        srv.close()
        if ctrl:
            ctrl.shutdown()


if __name__ == "__main__":
    main()
