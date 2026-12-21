# Video transcoding

Server Settings has one Video Transcoding choice: CPU Only (default), Intel, AMD or NVIDIA. Vendor changes save immediately and request a quick capacity check with a two-minute deadline; they do not start full analysis. The legacy `hardwareDecoding` API field remains compatible, but a vendor-only update enables decoding automatically. CPU Only disables GPU processing.

Startup and Quick Test measure 360p SDR capacity, then check 720p within the remaining time budget. Full Test samples higher rungs and selected 240p paths, compares alternate drivers on representative inputs, and ends within its ten-minute budget. The server-wide slot ceiling follows validated 360p concurrency. Admission budgets mixed conversions using their measured demand and retains memory headroom. An Auto step up refused for capacity is logged at information level as `quality change declined`; the current stream continues.

[Auto quality](PLAYBACK.md#auto-quality) steps down after sustained buffering or frame loss. Exclusive replacements substitute their admission demand while shared renditions retain normal accounting. Dashboard history shows the confirmed trigger: manual change, healthy increase, sustained frame loss or persistent buffering. It does not attribute symptoms to hardware or network bottlenecks.

Quick and Full results remain separate. See Test Results shows the default backend, FFmpeg encoder and slot ceiling. Each completed case is saved immediately with its completion time. Later Full Tests run only missing or failed cases and results at least 24 hours old. A failed sample keeps earlier validated data; time paused for host pressure does not count against sample deadlines. Manual Full Test asks before pausing active streams.

Recommendation comparison uses only matching source/encoder/decode/tone-map
pipelines and ignores concurrency differences. It recommends Full Test only when a newer quick
result is verified differently, selects a different output height/frame rate, or
its one-stream speed differs from the full result by at least 25 percent.

Each steady-state
sample uses a half-second warmup and a two-second frame window (48 frames at
24 fps or 120 frames at 60 fps); borderline concurrent results retain the
independent confirmation sample and the same 1.3x real-time safety threshold.

Only repeatedly working, sustainable paths qualify. Selection prioritizes measured CPU cost, then GPU engine time when available, then output fidelity and validated simultaneous streams. CPU and GPU cost are normalized to one real-time stream. Reference SSIM compares the encoded candidate with a lossless software reference; it is a fidelity indicator, not a subjective HDR quality guarantee. Missing telemetry is unknown. Driver failures retain staged CPU fallbacks.

Intel uses the modern oneVPL runtime for QSV. Older GPUs can use VA-API where supported, including the i965 driver. After upgrading from the bundled Media SDK, the server ignores earlier Intel calibration results. Startup runs a quick check. Run Full Test again to refresh the remaining measurements.

Modern and legacy OpenCL implementations coexist behind the ICD loader. GPU decode/encode availability does not imply HDR tone-mapping support; fixed-function and OpenCL paths are measured separately. Host GPU devices/drivers are still required. Hardware results require validation on each vendor's devices; synthetic probes do not certify every media format.

Full Test measures the primary API's OpenCL HDR rungs independently, even when its fixed-function tone mapper is present but fails. Quick results remain usable for matching paths not yet covered by Full Test. A failed fixed-function case does not disable a separately validated OpenCL path.

1080p H.264 is measured with separate 30 fps and 60 fps clips. Sources at 30 fps or below, including 24 fps, use the 30 fps results, so a failed 1080p60 case does not cap them at 720p. 60 fps sources use only 60 fps results. Alternate backends are compared on the 60 fps clip. Existing results remain valid; the next Full Test measures the new cases.

Non-HDR HEVC is measured with a 1080p clip and a 4K 10-bit clip, both at 30 fps. A result applies only to sources no larger than its clip. Without the 4K clip, a 4K non-HDR source matched no result and used the whole server. When both clips match, admission uses the smaller clip's results. Alternate backends are compared on the 1080p clip only.

HDR fixtures include static mastering/light metadata. QSV VPP is excluded for sources without that metadata because FFmpeg can otherwise skip tone mapping silently; OpenCL or CPU processing remains available.

Viewing progress or refreshing client network capabilities does not cancel a benchmark. Scheduled tests yield before playback admission. Manual tests block new playback until they stop or complete.
