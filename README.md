# sra

**License: TBD** · [共享核心 / Shared core](docs/README.md)

Seamless Remote Applications. Run authorized apps on a remote device in native local windows, starting with macOS.

## macOS developer preview

Requires macOS 14 or later, Swift 5.10 or later, and a stable Rust toolchain
that supports edition 2024. From the repository root:

```sh
bash apps/macos/build-app.sh test
bash apps/macos/build-app.sh
open "apps/macos/dist/Seamless Remote Applications.app"
```

The script builds and verifies an ad-hoc signed app and creates
`apps/macos/dist/SRA-macOS.zip` for the build Mac’s architecture. This developer
preview is not notarized. If macOS blocks a downloaded build, build it locally
instead; don’t change your system security settings.

First-run setup lets you choose a Host, Client, or combined role. Hosts default to
sharing only selected apps, and can switch to sharing all apps from Settings.
The app picker scans system Applications (including Safari in the system
Cryptex), `/Applications`, and `~/Applications`, excluding menu-bar agents
marked `LSUIElement`. Different copies of an app are separate choices. Bundles
that are currently missing are unavailable, not shared; their exact selections
are restored if the same app at the same path becomes available. If upgrading from the
original preview, reselect your apps: its bundle-ID-only settings did not
identify a specific copy safely. Access to an
already-open window is a separate opt-in per paired device and applies only to
shared apps. It does not change display, sleep, login, or system security settings.

Select a nearby Mac in the Client launcher and click **Pair**. Compare the
six-digit codes on both Macs, then click **Approve Pairing** on the Host.
The Client only displays the code and can cancel. The shared core uses QUIC with pinned TLS 1.3;
device seeds and trusted peer keys persist in Keychain. Already-paired devices
reconnect automatically. **Forget Device** in Settings revokes trust.

To test on one Mac, open distinct developer profiles, then choose a Host role
in one instance and a Client role in the other:

```sh
app="apps/macos/dist/Seamless Remote Applications.app"
open -n "$app" --args --sra-profile Demo-Host
open -n "$app" --args --sra-profile Demo-Client
```

Paired Clients receive the Host's policy-filtered application catalog over the
local network. **All Applications** combines catalogs from nearby paired Macs
and labels each app with its source. Select a Mac in the sidebar to filter the
library. Apps from an offline Mac remain visible until the Client restarts,
but cannot be opened while it is offline. Interactive remote windows are not
available in this build.

## Acknowledgements / 致谢

- [OpenUU](https://github.com/onekb/OpenUU) (MIT) — inspiration for single-app window streaming, zero-copy `ScreenCaptureKit` / `VideoToolbox` / `AVSampleBufferDisplayLayer` rendering, and macOS remote control workflows.
- [Sunshine](https://github.com/LizardByte/Sunshine) — low-latency hardware video streaming architecture reference.
- [DeskPad](https://github.com/Stengo/DeskPad) — virtual display and desktop backdrop isolation reference.
- [Quinn](https://github.com/quinn-rs/quinn) & [rustls](https://github.com/rustls/rustls) — QUIC (BBR) and TLS 1.3 transport.
