# Self-hosted SRA relay

Build with `cargo build --locked --release -p sra-relay`. The binary takes
`SEED_FILE LISTEN_ADDRESS ALLOWED_DEVICE_ID [ALLOWED_DEVICE_ID ...]`. Supply a
private file containing 32 random bytes for the relay identity; keep it stable
and separate from any Host or Client seed. The server prints its public device
ID at startup.

Use an explicit UDP listen address and list the public device IDs allowed to
register or route traffic. For local checks use a loopback address only. On
each participating device set the same relay address and pinned relay ID (see
the [bindings guide](../bindings/README.md)). No default public relay is used.

Relay allowlisting is not pairing. The endpoints still authenticate each
other and enforce revocation and sharing policy. The relay can see routing
metadata, timings and packet sizes, but application data stays encrypted
between the endpoints.
