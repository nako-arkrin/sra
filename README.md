# sra

**License: TBD** · [共享核心 / Shared core](docs/README.md)

Seamless Remote Applications. Run authorized apps on a remote device in native local windows, starting with macOS.

## macOS developer preview

Requires macOS 14 or later and Swift 5.10 or later. From the repository root:

```sh
swift test --package-path apps/macos
bash apps/macos/build-app.sh
open "apps/macos/dist/Seamless Remote Applications.app"
```

The script builds and verifies an ad-hoc signed app and creates
`apps/macos/dist/SRA-macOS.zip` for the build Mac’s architecture. This developer
preview is not notarized. If macOS blocks a downloaded build, build it locally
instead; don’t change your system security settings.

First-run setup lets you choose a Host, Client, or combined role. Hosts default to
sharing only selected apps, and can switch to sharing all apps from Settings.
The app picker scans system Applications, `/Applications`, and
`~/Applications`, excluding menu-bar agents marked `LSUIElement`. Access to an
already-open window is a separate opt-in per paired device and applies only to
shared apps. It does not change display, sleep, login, or system security settings.

This preview includes the native launcher, Bonjour browsing, and permission UI.
The Swift Host and session interfaces are not yet connected to shared-core
pairing, LAN app listing, or an interactive remote window. It does not yet meet
Phase 0 acceptance.
