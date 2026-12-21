# Live Video

OSCAR 4.5.21 starts Lane Details video immediately from its lightweight primary GOP seed cache once the HLS stream has received a decodable H.264 keyframe. Until that point, the Viewer shows **Preparing live video** instead of presenting an empty player. For smooth playback across remote WAN, cellular, VPN, and Zero-Trust Federation Hub tunnels, FFmpeg maintains an RFC 8216-compliant 12-segment sliding playlist (`hls_list_size=12`, `hls_delete_threshold=6`, `program_date_time` for `#EXT-X-PROGRAM-DATE-TIME` cross-variant alignment) and serves both `.m3u8` manifests and `.ts` segments with `Cache-Control: no-store`. The Viewer pairs immediate single-segment live sync (`liveSyncDurationCount=1`, `testBandwidth=false`, `200 ms` initial startup retry polling, eager `hls.js` preloading, and `sessionStorage`/connection-informed `abrEwmaDefaultEstimate` with an `8 Mbps` desktop fallback) with deep cellular jitter headroom (`liveMaxLatencyDurationCount=10`, `maxBufferLength=18`, `maxBufferHole=1.5`, `nudgeMaxRetry=8`), debouncing brief transient stalls (`1.5 s`) before displaying a non-blocking **Buffering live video…** badge. When a camera configures an optional hardware low-bitrate RTSP substream, OSCAR serves a dynamic RFC 8216 multivariant `master.m3u8` (`High` + `Low`) immediately once the GOP-seeded primary stream is ready, with zero server-side software transcoding and zero idle substream sockets. Fast LAN/Wi-Fi/5G viewers open the hot GOP-seeded High stream immediately without cold-starting the substream, while mobile and weak-cellular viewers select Low directly (backed by a bounded `6.5 s` `low.m3u8` readiness wait that aborts immediately on failure for slow-GOP hardware cameras). If preparation or playback cannot recover within the bounded retry period, the Viewer shows a localized error and a **Retry** action.

> **Companion Video Guides:** Watch [Module 11 — Inspect Live Lane Camera Stream & Gamma/Neutron Waveforms (`11-live-lane-video-and-charts.mp4`)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/11-live-lane-video-and-charts.mp4) and [Module 13 — Adjudicate Event with 5-Frame Media, Daily File & Report (`13-event-details-adjudication-and-daily-file.mp4`)](https://github.com/ORNL/oscar-video-guides/blob/main/videos/13-event-details-adjudication-and-daily-file.mp4) in [VIDEO_GUIDES.md](VIDEO_GUIDES.md#11-live-lane-video-and-charts).

## Camera requirements

- The configured camera endpoint must be reachable by the OSCAR container and provide an H.264 video stream.
- Camera clocks and packet timestamps must advance continuously.
- Configure a closed GOP with a keyframe interval of one to two seconds. At 15 frames per second, a one-second interval is `15` frames.
- Do not depend on a keyframe interval longer than the desired live-video startup time. OSCAR discards packets received before the first keyframe so that the first HLS segment can be decoded independently.

### Dual-stream Adaptive Bitrate (ABR) for weak-cellular & mobile viewers

Field IP cameras (Axis, Bosch, Hikvision, Dahua, Hanwha, Reolink, and `ORNL/Camera-emulator`) encode a secondary low-bitrate H.264 substream in camera hardware (typically `480×360` or `640×360` at `10–15 fps`, `300–450 kbps`, 1-second closed GOP). OSCAR leverages that native substream for Adaptive Bitrate (ABR) HLS without running any server-side software transcoding:

- **Optional per-camera configuration:** Set **Low-Bandwidth Substream Path (Optional)** (`lowBitrateStreamPath` on `LaneSystem`, e.g., `/cam_01_low`, `/Streaming/Channels/102`, or a full `rtsp://` URL) in Admin Console (`/admin/`) UI, `config.json`, or the optional 7th camera CSV column (`LowBitrateStreamPath0` / `SubstreamPath0`). Leaving the field blank keeps single-stream `live.m3u8` behavior unchanged.
- **Zero idle overhead & zero transcoding:** Substream RTSP connections are opened **only** while an operator is actively watching live HLS on that camera (`0` idle sockets across 50 lanes when nobody is viewing) and are remuxed strictly via packet copy (`-c:v copy`). Non-H.264 substreams are rejected safely so the server never falls back to CPU-heavy transcoding.
- **Dynamic RFC 8216 `master.m3u8` & automatic fallback:** When a substream is configured, `HLSControl` opens the GOP-seeded primary `live.m3u8` synchronously, starts the substream `low.m3u8` asynchronously in the same `streams/<uid>/` directory, and serves a dynamic `master.m3u8` immediately (`0 ms` holdback) listing both `High` (`live.m3u8`) and `Low` (`low.m3u8`) variants with probed `RESOLUTION` and `BANDWIDTH`. If a weak-cellular client requests `low.m3u8` while a slow-GOP hardware substream is still warming its first keyframe, `HlsStreamHandler` waits up to `6.5 s` (aborting immediately on substream failure) before serving `200 OK` or falling back cleanly to `High`-only playback without ever blocking primary live video or alarm MP4 recording.
- **Client quality control:** Whenever `master.m3u8` exposes multiple tiers, OSCAR Viewer renders an accessible **Quality** selector (`Auto / High / Low`) in the corner of the player (`Auto` adapts continuously via `hls.js` / Safari native ABR; single-stream cameras keep the clean player chrome without a selector).

### Multi-camera lanes and per-lane camera limits

OSCAR supports multiple cameras on a single lane out of the box across CSV import/export, Admin Console (`/admin/`) configuration, live HLS viewing, Status of Health, and occupancy recording, subject to explicit per-event safety bounds in the five-frame retained-media gallery:

- **CSV import/export & Admin configuration (`0..N` sequential groups):** Lane CSVs accept any sequential number of six-column camera groups (`CameraType0..Password0`, `CameraType1..Password1`, `CameraType2..Password2`, …), and Admin Console (`/admin/`) stores cameras as an ordered `ffmpegConfig` list on each `LaneSystem`.
- **Live HLS, occupancy recording & health monitoring:** During an occupancy, `CameraRecordingCoordinator` triggers and collects MP4 recordings across all configured lane cameras in parallel (backed by a 64-thread `FileControl` pool and 16-thread `HLSControl` pool). In the Viewer, Live Lane Details (`VideoMedia`) streams one selected camera page at a time (`<` / `>` controls cleanly stop the prior stream and release its viewer lease before starting the next), while Dashboard and Status of Health render an independent connectivity indicator per camera.
- **Five-frame retained-media per-event limits:** Both the backend `/buckets/videos/media/{eventId}` endpoint (`MediaResourceHandler`) and the Viewer (`RetainedMedia.ts`) enforce three hard per-occupancy safety caps across all `5` published JPEG frames per camera (`1 MiB` JSON catalog max; `12 MiB`, `20 MP`, and `6,000 px` max per frame):
  1. **Maximum `8` cameras per event** (`MAX_MEDIA_SETS_PER_EVENT = 8`).
  2. **Maximum `120,000,000` total pixels per event** (`cameras × 5 frames × width × height ≤ 120,000,000` prior to 30-day secondary-frame pruning), which determines the resolution-dependent camera ceiling per lane:

| Camera Stream Resolution | Pixels per Camera (`×5` JPEGs) | Supported Cameras per Lane (Five-Frame Gallery) |
| --- | --- | --- |
| `1080p` (`1920×1080`) or lower | `10.4 MP` | **Up to `8` cameras** (`82.9 MP` total; bounded by the 8-camera cap) |
| `5 MP` (`3072×1728`) | `26.5 MP` | **Up to `4` cameras** (`106.2 MP` total; a 5th camera reaches `132.7 MP > 120 MP`) |
| `4K` (`3840×2160`) | `41.5 MP` | **Up to `2` cameras** (`82.9 MP` total; a 3rd camera reaches `124.4 MP > 120 MP`) |

  3. **Maximum `64 MiB` total JPEG bytes per event** across all published frames.
- **Fallback behavior if exceeded:** If a lane's published media sets exceed `8` cameras, `120 MP`, or `64 MiB` for an event, `/buckets/videos/media/{eventId}` rejects the response (`HTTP 400`) and Event Details falls back to legacy MP4 playback (`videoPaths`), which remains available only during the 24-hour MP4 rollback grace window. Keep multi-camera lanes within the resolution table above so long-term five-frame evidence remains viewable after source MP4 pruning.
- **Site-wide host & UI sizing:** Each configured camera module maintains an active packet-copy (`-c copy`) RTSP reader, so site-wide network ingress (~`1–2 Mbps` per `720p @ 15 fps` stream, ~`2.5–4 Mbps` per `1080p @ 15 fps` stream, or ~`4–8 Mbps` per `1080p @ 30 fps` stream), FFmpeg worker threads, and asynchronous JPEG extraction scale with total cameras across all lanes. See *Recommended hardware and capacity sizing* in [`dist/release/DEPLOYMENT.md`](../dist/release/DEPLOYMENT.md#recommended-hardware-and-capacity-sizing) for CPU, RAM, NVMe, and OS recommendations across `2–100` cameras and `1–50` RPMs. On narrow (`1280×800`) displays, Dashboard lane rows fit `3–4` camera status pills inline comfortably before wrapping onto a second line.

### Built-in loopback RTSP proxy

OSCAR embeds `mediamtx` inside the `oscar` container image (`/usr/local/bin/mediamtx`) and supervises it automatically on container loopback (`127.0.0.1`) whenever `rtsp://` or `rtsps://` camera streams are configured. Operators continue to configure and edit real camera hostnames, ports, credentials, and stream paths in Admin Console (`/admin/`) UI, `config.json`, and CSV imports/exports; internal loopback proxy URLs are never persisted or exported.

- **Single upstream socket per unique camera URL per node**: If multiple lanes or sensors on the same node reference the same normalized RTSP URL, OSCAR shares one upstream camera connection through `mediamtx` using lease-based reference counting.
- **Automatic RTSP URL normalization and clean `TEARDOWN`**: Accidental multiple leading slashes in RTSP paths (for example `//h264Preview_01_sub`) are collapsed to a single leading `/` before connecting, and stopping or editing a camera removes the unused proxy path so `mediamtx` sends an RTSP `TEARDOWN` immediately.
- **Truthful connection status, 4K burst buffering, and in-place recovery**: OSCAR configures `mediamtx` with `writeQueueSize: 4096` and `15 s` read/write timeouts (plus a `10 s` minimum live FFmpeg stream-probe floor) so high-bitrate 4K physical PoE cameras with multi-second keyframe intervals neither overflow reader queues nor drop upstream TCP sockets under load, isolates JNI `libavformat` from stalling on noisy or lossy field camera links even when only one lane module reads a camera, verifies upstream stream readiness before marking a camera `Online`, reconnects the FFmpeg stream processor in place without restarting the parent SensorHub module, and respawns `mediamtx` automatically if the child process ever exits unexpectedly.

The OSCAR camera emulator prepares its source assets with a one-second closed GOP and then republishes them with stream copy. This keeps the Raspberry Pi workload low while giving every emulated camera a predictable startup bound. The implementation is maintained in [ORNL/Camera-emulator](https://github.com/ORNL/Camera-emulator).

### Prepare and apply emulator assets

Run these commands from the Camera-emulator repository root before its first start, or after replacing either tracked source recording:

```sh
./scripts/prepare-assets.sh
./scripts/validate-assets.sh
docker compose up -d --no-deps --force-recreate publisher-rpm-1 publisher-rpm-2 publisher-rpm-1-low publisher-rpm-2-low
docker compose ps
```

`prepare-assets.sh` writes validated, ignored main (`RPM_1.mp4`, `RPM_2.mp4`) and low-bitrate substream (`RPM_1_low.mp4`, `RPM_2_low.mp4`, `480×360 @ 10 fps`, `~300–360 kbps`) derivatives under `assets/prepared/` atomically; it does not replace the tracked `assets/RPM_1.mp4` and `assets/RPM_2.mp4` sources. `validate-assets.sh` verifies H.264, dimensions, frame rate, bitrate ceilings, the leading random-access frame, every internal keyframe gap, and the loop seam. Recreate only the publisher containers so their existing FFmpeg processes open the new derivatives. MediaMTX and OSCAR do not need to be recreated or reset.

Preserve the emulator's `.env`, configuration, tracked source media, and all OSCAR deployment state. Do not add `--volumes`, delete Docker volumes, re-import lanes, or rerun OSCAR initialization for this media update. To deliberately rebuild otherwise-current derivatives after changing the preparation recipe, use `FORCE_PREPARE_ASSETS=1 ./scripts/prepare-assets.sh`, validate again, and recreate only the publisher services as shown above.

## Viewer behavior

The live-video panel has four explicit states:

| State | Meaning |
| --- | --- |
| Preparing live video | The start command succeeded and OSCAR is waiting for the first usable HLS playlist and keyframe. Initial playlist-not-found responses are expected in this state. |
| Playing | The browser loaded the playlist and is advancing decoded video. |
| Buffering live video… | Active playback hit a transient WAN or cellular dip exceeding `1.5 s`. Shown as a non-blocking translucent pill over the last video frame without triggering the startup preparation timeout. |
| Live video could not be played | Preparation or playback exhausted its bounded recovery attempts. Select **Retry** after checking the camera and network. |

- **Viewer recovery & CSP-safe playback:** The Viewer retries transient playlist/media failures without duplicating start commands, runs `hls.js` transmuxing on the main thread (`enableWorker: false`) for static-export CSP compatibility, and schedules automatic recovery retries (`[5 s, 15 s, 30 s, 60 s]`) on terminal playback errors alongside the manual **Retry** button.
- **Shared multi-operator HLS leases:** `HlsStreamHandler` tracks both playlist commands and `.ts` segment reads so active viewers are never reaped mid-stream. Leaving Lane Details or switching lanes releases that viewer's lease; when another operator is watching the same lane, the shared HLS muxer remains active until the last viewer leaves or times out.
- **Clean retry & cancellation:** Selecting **Retry** waits for the prior start attempt to settle, issues one stop, then issues one fresh start. Stopping while waiting for the first keyframe cancels cleanly, releases native resources, removes incomplete HLS files, and prevents queued packets from leaking into a later restart (real packet-write or cleanup errors still report).

## Occupancy recording integrity

- **Per-camera FIFO & generation-qualified paths:** Each camera serializes `OPEN`, `CLOSE`, and `CANCEL` commands in its own bounded FIFO (up to 4 pending commands) while different cameras progress independently. Every start writes to `<timestamp>-g<generation>.mp4` so reconnects or later occupancies never overwrite or claim an earlier clip.
- **Keyframe-gated `OPEN`:** `OPEN` stays pending until that exact generation muxes its first keyframe (dropping pre-keyframe mid-GOP packets, waiting at most `5 s`). Stop, write error, timeout, or stale generation cancels the output and removes its hidden partial. Because `CLOSE` queues behind `OPEN`, short occupancies still save their leading decodable keyframe instead of an empty header-only clip.
- **Authoritative `CLOSE` binding:** OSCAR attaches only the validated path returned by `CLOSE`, verifying exact lane, camera, and generation rather than scanning directories. Blank, duplicate, stale, cross-camera, missing, empty, or unfinalized paths fail closed rather than entering `videoPaths`.
- **Non-alarm cleanup & timeout quarantine:** Non-alarm occupancies cancel and remove unpublished clips. A `CLOSE` timeout quarantines that camera's FIFO from new recordings while still observing the underlying close so any late-arriving path is deleted rather than orphaned. The `8 s` watchdog starts only after a command reaches the FIFO head and any pre-submission alarm decision resolves.

## Acceptance test

1. Open Lane Details for a lane with a connected camera.
2. Confirm the panel first shows **Preparing live video**, then begins playing within the configured camera keyframe interval plus normal network latency.
3. Confirm the playback time advances and the first HLS segment begins with a keyframe and decodes without missing-SPS/PPS errors.
4. Repeat on the first, middle, and last configured lanes, then switch rapidly between two lanes and confirm the old stream is stopped.
5. Stop an emulator publisher or disconnect a test camera. Confirm the Viewer eventually shows **Live video could not be played** and a **Retry** action instead of remaining at `0:00` indefinitely.
6. Restore the source, select **Retry**, and confirm playback resumes.
7. Start or reconnect a test camera and immediately run a short alarm occupancy. Confirm OPEN is not acknowledged before a muxed keyframe and exactly one nonblank, unique `videoPaths` entry exists for each configured camera; every path must include a generation suffix, belong to that camera, exist, contain a leading keyframe, finalize, and decode in the browser.
8. Run a non-alarm occupancy and confirm its unpublished MP4 and any partial file are removed.
9. Trigger back-to-back alarms and a camera reconnect during recording. Confirm each alarm references only its own camera generations, no new orphan or partial appears, and every retained-media ledger row names the same event, lane, camera, and source clip with one successful attempt.
10. Queue a short-occupancy `CLOSE` behind a keyframe-gated `OPEN`, with each operation individually below eight seconds but their cumulative queue time above eight seconds. Confirm the camera is not quarantined and the next occupancy receives only its own generation-qualified path.
11. Let the bounded alarm/save decision consume eight seconds before submitting `CLOSE`. Confirm the pre-submission wait does not quarantine the camera and that `CLOSE` receives its own full operation timeout.
12. Exercise a delayed active close past the command timeout. Confirm later recording commands for that camera fail closed until cleanup completes and the late clip is removed rather than attached to another alarm.

## Troubleshooting

| Symptom | Checks |
| --- | --- |
| Camera streams H.265 / HEVC (`codec_name=hevc`) and live video stays blank | Run `ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,width,height,r_frame_rate rtsp://<CAM_IP>/<PATH>` from the server. OSCAR requires **H.264** (`codec_name=h264`) for zero-transcode 50-lane packet copy and universal browser playback (including Linux Snap Firefox). Switch Primary Stream (and optional low-bitrate Substream) from H.265/HEVC to **H.264**, 15 fps, 1–2 s closed GOP in the camera's web UI. See [TROUBLESHOOTING_GUIDE.md](TROUBLESHOOTING_GUIDE.md#4-live-video-rtsp-cameras--h264-vs-h265-hevc). |
| Preparing lasts longer than expected | Check camera connectivity, confirm the stream is H.264, and measure the source keyframe interval. A long GOP directly increases worst-case startup time. |
| Live video could not be played | Restore camera/network reachability, inspect FFmpeg reconnect logs, and select **Retry**. |
| Player remains at `0:00` | Confirm the deployed OSCAR 4.5.21 image includes the keyframe-gated HLS and Viewer recovery fixes; inspect the first segment for a leading keyframe and valid H.264 parameter sets. |
| Emulator playback is slow to start | Run the emulator asset-preparation and validation scripts, then recreate the publisher containers. Runtime publishing should continue to use stream copy rather than live transcoding. |
| Recordings fail after a live-video change | Treat this as a regression. Live HLS and MP4 share camera input but have separate output rules; run the recording acceptance test before release. |
| Alarm recording preparation times out | Confirm the camera produces an H.264 keyframe within five seconds and that the packet path has no write failure. OSCAR deliberately rejects the OPEN and removes the hidden partial instead of attaching a zero-packet MP4. |
| An alarm references a clip from another event or camera | Stop release qualification. Recordings are bound by lane, camera, event, and generation; inspect the per-camera command queue and recording-coordinator logs. Never repair the database by guessing a nearby filename. |
| A timed-out close later leaves an MP4 | Stop release qualification. The late authoritative result should be observed and removed after invalidation; capture the queue timeout and cleanup logs before restarting the camera module. |
