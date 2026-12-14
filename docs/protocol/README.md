# SRA wire protocol — unstable

This protocol and its C ABI are under development; compatibility is not guaranteed. The [schema](../../core/protocol/sra.proto) defines DeviceID, SessionID, AppID, AppInstanceID, WindowID and StreamID and the message union.

1. DNS-SD `_sra._udp.local.` resolves a UDP address and advertised device ID (SHA-256 of the 32-byte Ed25519 public key). Treat this as untrusted input until pairing.
2. Connect over QUIC/TLS 1.3 with ALPN `sra/1`. The server presents a self-signed Ed25519 certificate; the client verifies its key hash against the selected device ID and TLS verifies possession of the key. Never substitute a discovered ID for a different saved pin.
3. Both roles exchange commitments, then reveal their Ed25519 public keys, fresh nonces and signatures bound to the TLS exporter and distinct roles. Confirm the same six-digit code on both sides when not already paired. Only mutually approved identities are recorded in the allowlist. Do not approve a pairing merely because its DNS-SD record has a familiar display name.
4. Exchange supported version ranges and capabilities. Choose the highest common version and intersect capabilities. Send `SESSION_OPEN` or an authenticated `SESSION_RESUME`. The Host responds with the session ID, initial window snapshot and `SessionReady`.
5. App and window control is authorized by the Host per device, independent of capability negotiation. Control and graphics are independently ordered; buffer graphics that arrive before window creation. A full QOI frame establishes a baseline. A gap before a delta prompts `STREAM_RESYNC`; stale frames are ignored.

The client opens four bidirectional streams, each prefixed with a single-byte channel tag: control (0), input (1), graphics (2), clipboard (3). All channels are reliable in this implementation. Each direction uses a 4-byte big-endian nonzero length and the protobuf envelope. Receive limits are 8 MiB for control, 64 KiB for input, 48 MiB for graphics (Host to Client only) and 2 MiB for clipboard. Sequence numbers start at one and must increment by one per stream direction. No 0-RTT or graphics datagrams are used.

A lost session retains Host apps and per-session launch provenance for a 30-second grace period, not a live input or graphics stream. Resumption follows the same identity exchange with persisted trust and fresh nonces; old stream sequences and stale window texture state are not reused.

The Host signals current clipboard permission on control. The Client must not send clipboard data before receiving an enable signal. Enabling sharing does not send pre-existing clipboard contents.

When both peers negotiate `AUDIO`, the Client can subscribe or unsubscribe with `AudioSubscription` on control. The Host sends only while subscribed and only for allowed app instances with a shared window. Audio is process-wide: a window created by the session in a previously running app is not enough to authorize its sound unless the Host also allows access to open windows. The native Host may withhold audio if sharing is disabled or capture is unavailable.

The audio channel uses bounded QUIC DATAGRAMs, not the reliable streams above. Each datagram contains one protobuf envelope (no length prefix, envelope sequence zero) with an `AudioBlock`: app instance ID, nonzero session-local sequence, and exactly 480 little-endian signed 16-bit mono samples at 48 kHz (10 ms). Earlier or duplicate blocks for the same app instance are dropped; lost blocks are not retransmitted. A new connection or resumed session starts a fresh subscription and sequence.

Host-to-Client `STREAM_RESYNC` on the graphics channel reports a capture failure. It is ordered with the affected stream's frames. Keep the window but indicate that its image is stale until the next full frame. Until the Host sends that frame, it blocks pointer motion, new button presses, and scroll deltas to that window, but still releases held buttons without moving the pointer.
