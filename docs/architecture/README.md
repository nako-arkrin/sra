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
| `sra-relay` | Optional self-hosted packet relay; outer authenticated transport does not terminate the inner SRA session |

## Host controls

Pairing is explicit on first connection: match the six-digit code displayed on both devices before approving. The Host keeps a single interactive session; its local user takes priority. The native backend must report local interaction and suppress injected input while it is active.

A paired device defaults to **Selected apps** (initially empty); **Open** lists and permits launching all discovered apps. The separate **Existing windows** switch defaults off: by default, windows already open at launch are not shared. With the switch enabled, clients can attach to already-open windows of shared apps only. Users can configure this before reconnecting to an unattended Host; no headless setting, prompt bypass or priority change exists. Plain-text clipboard synchronization is bidirectional only when enabled for the peer; it is off by default.

The native UI retains client windows in a reconnecting state for 30 seconds, as directed by the bindings events. Host apps continue running. Resume is scoped to the paired peer and session token, with fresh TLS and frame baselines. After the grace period the Host keeps each trusted peer's last session (launch provenance and minimized windows, at most 16 peers, cleared on revocation) until the Host process exits, and the macOS client saves each Host's session ID so its next automatic connection, including after a relaunch, reopens the previous windows; minimized windows stay closed until the app is launched again. Client minimize pauses that window's capture without minimizing the Host window.

## Cross-network transport

The bindings try a LAN discovery address and then known direct UDP addresses before using an explicitly configured relay. A Host can register with the relay using an outbound connection. Both peers pin the relay's identity and prove possession of their own device keys. Operator authorization only permits forwarding; pairing, revocation, and window policy remain between the endpoints. The relay can observe device IDs, traffic timing and sizes, but never receives the keys for the inner QUIC session.

Direct connection requires a reachable Host UDP address. Automatic public-address discovery, NAT hole punching, and relay-side discovery are not implemented. The relay streams packet frames reliably, so packet loss on the relay link can increase latency.

## Current limits

The portable core has no native capture, rendering, signing, onboarding or permissions UI. Native backends supply stable window and app-instance IDs, capabilities, capture, optional hardware video codecs and input handling. The macOS preview supports authorized file transfer and opt-in app audio: the Host captures the selected app process with ScreenCaptureKit and the Client plays it with AVAudioEngine. Both audio toggles are off by default; there is no fallback to whole-device audio. Virtual displays are not enabled. Trust persistence is optional; the shell owns secret storage and policy persistence.

Notification sync for arbitrary macOS apps is not available: the public UserNotifications API can read only the calling app’s notifications. SRA does not read Notification Center’s private database or scrape its UI to bypass that limit.

Adaptive graphics reuses cached client pixels on scroll via `ScrollRect`. When `HARDWARE_VIDEO` is negotiated, sustained motion can use a tile-aligned sub-rectangle `VideoFrame` while separate text and UI tiles remain lossless. A window that cannot be cleanly partitioned falls back to lossless tiles, as does the video region once motion settles. Small text and edges drawn directly over complex video may still be lossy.
