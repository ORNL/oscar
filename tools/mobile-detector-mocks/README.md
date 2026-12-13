# Mobile detector simulators

Stand-ins for an RS-350 backpack, a Kromek D5 walker and an OSCAR-MIKE phone, so a Mobile
Detector System lane can be exercised without hardware. All are stdlib-only Python 3. The RS-350
and D5 mocks are TCP servers: point the lane's RPM host and port at the machine that runs them.
The phone mock is a client that posts to the node, as the phone does.

| Script | Device | Default port | Protocol |
|---|---|---|---|
| `rs350_mock.py` | RS-350 backpack | 10110 | Pushes one ANSI N42.42 (2011) document per second, framed STX…ETX. The driver only reads. |
| `d5_mock.py` | Kromek D5 RIID | 10111 | Answers the driver's polled Kromek serial requests over RFC 1055 SLIP framing (RadiometricsV1, RadiometricStatus with GPS, Status, About). |
| `phone_mock.py` | OSCAR-MIKE phone | none (client) | Posts JSON live batches to `/sensorhub/buckets/mobile/<lane>/live` once a second and each finished alarm to `…/event` (multipart, with its N42), signing in with Basic and then the `OSCAR_SESSION` cookie. |

```bash
python3 tools/mobile-detector-mocks/rs350_mock.py --port 10110
python3 tools/mobile-detector-mocks/d5_mock.py --port 10111
PHONE_PASSWORD=… python3 -I tools/mobile-detector-mocks/phone_mock.py --url https://localhost \
    --lane phone-1 --user phone-1 --insecure [--mode d3s|pager] [--n42 alarm.n42]
```

For the phone, first add a Mobile Detector lane of type **OSCAR-MIKE Phone** and a user with the
**OSCAR-MIKE Phone Upload** role (see `docs/PHONE_DETECTORS.md`). Its timeline repeats every
`--cycle` seconds: walking with fixes, an alarm, then a GPS gap in which counts keep coming without
a fix. `test_phone_mock.py` checks that everything it sends matches the contract fixtures in
`include/osh-oakridge-modules/sensors/sensorhub-driver-phone/src/test/resources/phone/contract/v1/`.

Each simulated walker loops a synthetic 1.2 km route near Oak Ridge, TN (the D5 runs it the
opposite way) at 1.4 m/s and reports its GPS position. Counts are Poisson background plus 1/r²
contributions from two hotspots on the route (Cs-137 and Co-60); while the expected rate exceeds
background × `alarm_factor`, the RS-350 documents carry alarm blocks and the D5 sets its gamma-CPS
alarm flag, so each pass by a hotspot produces an alarm occupancy on the lane.

Override any default with `--config cfg.json`: a JSON object with any subset of the script's
`DEFAULT_CONFIG` keys (`route`, `hotspots`, `speed_mps`, `background_gamma_cps`, `alarm_factor`,
`serial`, …).

Stopping a script and starting it again is the quickest way to test detector outages: the lane's
comm status, the RS-350 self-recovery and D5 reconnect supervisor, and the Comm Failure indicator in
the viewer.
