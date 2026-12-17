#!/usr/bin/env python3
"""Unit tests for aspect_mock.py Modbus TCP wire protocol compatibility with sensorhub-driver-aspect."""
import socket
import struct
import threading
import unittest

import aspect_mock


def modbus_read(sock: socket.socket, tx_id: int, unit_id: int, ref: int, count: int):
    req = struct.pack(">HHHBBHH", tx_id, 0, 6, unit_id, 0x03, ref, count)
    sock.sendall(req)
    hdr = sock.recv(6)
    rx_tx, proto, length = struct.unpack(">HHH", hdr)
    assert rx_tx == tx_id and proto == 0
    body = b""
    while len(body) < length:
        body += sock.recv(length - len(body))
    return body


class AspectMockProtocolTest(unittest.TestCase):
    def test_device_description_and_monitor_occupancy_alarm(self):
        state = aspect_mock.AspectSimulatorState(cycle_s=0.0)
        srv = aspect_mock.AspectModbusServer("127.0.0.1", 0, 2, state)
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        try:
            with socket.create_connection(("127.0.0.1", srv.actual_port), timeout=5) as s:
                # 1. Read DeviceDescriptionRegisters (0..7)
                desc_body = modbus_read(s, 1, 2, 0, 8)
                unit, fc, bc = struct.unpack(">BBB", desc_body[:3])
                self.assertEqual((unit, fc, bc), (2, 0x03, 16))
                regs = struct.unpack(">8H", desc_body[3:])
                self.assertEqual(regs[:5], (0xA5EC, 8, 1, 100, 21))

                # 2. Trigger gamma-neutron occupancy and read MonitorRegisters (100..120)
                state.trigger_manual(kind="gamma-neutron", duration_s=5.0)
                mon_body = modbus_read(s, 2, 2, 100, 21)
                unit, fc, bc = struct.unpack(">BBB", mon_body[:3])
                self.assertEqual((unit, fc, bc), (2, 0x03, 42))
                mregs = struct.unpack(">21H", mon_body[3:])
                self.assertEqual(mregs[2], aspect_mock.INPUT_OCCUP0)
                self.assertTrue(mregs[3] & aspect_mock.CH_ALARM1)
                self.assertTrue(mregs[10] & aspect_mock.CH_ALARM1)
                gamma_count = struct.unpack("<I", struct.pack("<HH", mregs[4], mregs[5]))[0]
                neutron_count = struct.unpack("<I", struct.pack("<HH", mregs[11], mregs[12]))[0]
                self.assertEqual(gamma_count, 4250)
                self.assertEqual(neutron_count, 18)
                self.assertEqual(mregs[17], 1)

                # 3. Wrong unit ID returns Modbus exception 0x83 / 0x02
                err_body = modbus_read(s, 3, 9, 0, 8)
                self.assertEqual(struct.unpack(">BBB", err_body[:3]), (9, 0x83, 0x02))
        finally:
            srv.close()


if __name__ == "__main__":
    unittest.main()
