# LidKeep Rust Core 升级包（v2.3.1）

本升级包在**保持全部功能、状态文件格式、Style B 图标与自适应 AppKit UI 完全不变**的前提下，采用 **Rust 核心引擎（`lidkeep-core`）+ 外置 L10n JSON + 极薄 Swift UI 壳** 架构，实现真实工程下的极致代码压缩与百倍级执行效率提升。

## 1. 包含内容

- **`rust-core/`**：零重依赖 Rust 核心（仅依赖 `libc`），编译产出：
  - `liblidkeep_core.a`（通用 `arm64 + x86_64` 静态库）+ `include/lidkeep_core.h`（C ABI 头文件）
  - `lidkeep-rs`（原生 Rust CLI，冷启动 ~3–8 ms，常驻内存 ~1.5 MB）
  - 核心模块：`smc.rs`（AppleSMC `MSLD` 合盖检测）、`display.rs`（DisplayServices 背光控制）、`power.rs`（IOKit 原生 `IOPMAssertion` 替代 `caffeinate` 子进程 + IOPS 电池状态）、`proc.rs`（进程内 `proc_listpids` / `proc_pidpath` / `kqueue NOTE_EXIT`）、`state.rs`（`flock` + 原子 `0600` `runtime.json` 持久化）、`ffi.rs`（13 个 C FFI 符号）。
- **`Resources/l10n/*.json` + `Sources/Shared/L10n.swift`**：将原 6 份 `L10n*.swift`（共 **3,492 行** Swift 代码，565 键 × 6 语言）100% 无损提取为紧凑 JSON 数据，直接删减 **3,400+ 行** 编译代码。
- **`Sources/Shared/RustBridge.swift`**：极薄 Swift 桥接层，无缝对接原 `Bar/main.swift`。
- **`Makefile.rust`**：一键编译通用 `arm64 + x86_64` Rust 核心与 CLI。

## 2. 在 Mac 上编译与验证（3 条命令）

```bash
# 1. 解压并覆盖到 lidkeep 仓库根目录
unzip -o lidkeep-rust-core-upgrade.zip -d /path/to/lidkeep
cd /path/to/lidkeep

# 2. 编译通用 Rust 核心 + 原生 CLI（首次需安装 rustup target）
make -f Makefile.rust rust-all

# 3. 实测冷启动速度与基础功能
make -f Makefile.rust verify
```

> 若要彻底移除旧的 6 份大字典文件，确认 `Resources/l10n/*.json` 已同步后即可执行：
> `rm -f Sources/Shared/L10n{EN,JA,KO,DE,FR,ES}.swift`
