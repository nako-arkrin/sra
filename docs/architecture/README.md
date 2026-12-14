# Portable core architecture

| Crate | Responsibility |
|---|---|
| `sra-protocol` | Protobuf schema, length framing, capabilities and version ranges |
| `sra-security` | Ed25519 identity, pairing proof, short authentication string, allowlist and peer policy |
| `sra-transport` | Quinn, rustls TLS 1.3 server-key pinning, per-channel sequencing and prioritization |
| `sra-discovery` | DNS-SD advertise and browse; records are hints, not authentication |
| `sra-session` | Pairing, session admission/resume, app and window routing, permissions and frame delivery |
| `sra-platform-api` | Native capture/rendering, windows, app lifecycle, input, clipboard and other platform contracts; in-memory backend |
| `sra-graphics` | Adaptive window graphics: lossless 64×64 QOI tiles, scroll pixel reuse, on-demand hardware video with lossless recovery |
| `sra-input` | HID event validation, shortcut and DPI mapping, pressed-state tracking |
| `sra-bindings` | C ABI with callbacks for the native host and client |

## Host controls

Pairing is explicit on first connection: match the six-digit code displayed on both devices before approving. The Host keeps a single interactive session; its local user takes priority. The native backend must report local interaction and suppress injected input while it is active.

A paired device defaults to **Selected apps** (initially empty); **Open** lists and permits launching all discovered apps. The separate **Existing windows** switch defaults off: by default, windows already open at launch are not shared. With the switch enabled, clients can attach to already-open windows of shared apps only. Users can configure this before reconnecting to an unattended Host; no headless setting, prompt bypass or priority change exists. Plain-text clipboard synchronization is bidirectional only when enabled for the peer; it is off by default.

The native UI retains client windows in a reconnecting state for 30 seconds, as directed by the bindings events. Host apps continue running. Resume is scoped to the paired peer and session token, with fresh TLS and frame baselines. Client minimize pauses that window's capture without minimizing the Host window.

## Current limits

The portable core has no native capture, rendering, signing, onboarding or permissions UI. Native backends supply stable window and app-instance IDs, capabilities, capture, optional hardware video codecs and input handling. Wire types exist for audio/file-related capabilities and file transfer, but this version does not enable audio, file transfer, or virtual displays. Adaptive graphics keeps text and UI lossless (including static and live text beside embedded video via tile-aligned sub-rectangle `VideoFrame` + lossless QOI tiles, falling back to full lossless when a window cannot be cleanly partitioned), reuses cached client pixels on scroll via `ScrollRect`, and switches sustained video/animation to hardware encoding when `HARDWARE_VIDEO` is negotiated, recovering the video region losslessly once motion settles. Trust persistence is optional; the shell owns secret storage and policy persistence.
