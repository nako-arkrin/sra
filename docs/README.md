# SRA Shared Core / 共享核心

在本机原生窗口中使用另一台设备上共享的应用，从 macOS 开始。

The shared core provides the portable Rust components and C ABI. The macOS app supplies Apple-style onboarding and native windows; it is built separately.

## 开发 / Development

```sh
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
cargo build --release -p sra-bindings
```

The loopback test uses UDP multicast DNS and QUIC on localhost. CI builds and verifies the universal macOS 14+ static library and C header without uploading artifacts. See the [bindings guide](../bindings/README.md) to generate a downloadable package on demand.

- [架构 / Architecture](architecture/README.md)
- [协议 / Protocol (unstable)](protocol/README.md)
- [Swift / C ABI integration](../bindings/README.md)
