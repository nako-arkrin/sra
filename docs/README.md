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
- [更新日志与版本号规范 / Changelog & Versioning](../CHANGELOG.md)

## 版本号规范 / Versioning

对外发布的客户端与应用包统一采用 **`vYY.MMDD.R`** 日期版本号（例如 `v26.1225.1`、`v26.1227.1`）：`YY` 为两位年份，`MMDD` 为四位补零月日，`R` 为当日正式发布序号（从 `1` 开始，与当日内部构建次数无关）。版本号记录何时发布，[`CHANGELOG.md`](../CHANGELOG.md) 记录具体变更内容。

> 注：Rust 工作区内部 `Cargo.toml` 固定保持 `0.1.0`（`publish = false`），因为 Cargo 的 SemVer 2.0 解析器不允许 `0105` 这类前导零月日段；用户可见版本号统一由应用包 `Info.plist`（`YY.MMDD.R`）与发布标签（`vYY.MMDD.R`）承载。
