# sra

**License: TBD** · [共享核心 / Shared core](docs/README.md) · [更新日志 / Changelog](CHANGELOG.md)

Seamless Remote Applications. Run authorized apps on a remote device in native local windows — or open an on-demand macOS Screen Sharing desktop window — starting with macOS.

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
local network, Tailscale, or direct hole-punched QUIC connections. **All Applications** combines catalogs from paired Macs
and labels each app with its source. Select a Mac in the sidebar to filter the
library. Apps from an offline Mac remain visible until the Client restarts,
but cannot be opened while it is offline. Authorized peers can open shared apps in seamless local windows and, when explicitly enabled per device on the Host, open a full **Screen Sharing** desktop window.

## Versioning & Releases / 版本号规范

SRA uses **`vYY.MMDD.R`** date-based release versions (CalVer), for example `v26.1225.1` or `v26.1227.1`:

- **`YY`**: 2-digit release year (`26` for 2026).
- **`MMDD`**: 4-digit zero-padded release month and day (`0101`–`1231`).
- **`R`**: Release ordinal of that day starting at `1`. Even if 100 internal builds happen during development on the same day, the first official release of the day is `vYY.MMDD.1`; if a same-day follow-up release ships, it increments to `vYY.MMDD.2`.

**Version numbers record *when* a release shipped; [CHANGELOG.md](CHANGELOG.md) records *what* changed.** To stamp a specific release version when packaging:

```sh
SRA_VERSION=v26.1227.1 bash apps/macos/build-app.sh
```

## Acknowledgements / 致谢

- [OpenUU](https://github.com/onekb/OpenUU) (MIT) — inspiration for single-app window streaming, zero-copy `ScreenCaptureKit` / `VideoToolbox` / `AVSampleBufferDisplayLayer` rendering, and macOS remote control workflows.
- [Sunshine](https://github.com/LizardByte/Sunshine) — low-latency hardware video streaming architecture reference.
- [DeskPad](https://github.com/Stengo/DeskPad) — virtual display and desktop backdrop isolation reference.
- [Quinn](https://github.com/quinn-rs/quinn) & [rustls](https://github.com/rustls/rustls) — QUIC (BBR) and TLS 1.3 transport.
