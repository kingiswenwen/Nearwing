# 第三方组件与来源

邻翼远程采用 [AGPL-3.0-only](LICENSE)。本页记录仓库中的源码来源、构建时获取的组件和应用包中可查阅的许可文件。各第三方组件的许可文本和版权声明以相应版本的上游文件为准。

## RustDesk

[核心清单](Core/Cargo.toml) 将 `lingju-core` 的许可标记为 `AGPL-3.0-only`。[上游许可原文](Core/vendor/rustdesk/LICENCE) 为 GNU Affero General Public License 第 3 版。打包时该文件复制到应用的 `Contents/Resources/LICENCE`。

仓库中的 [RustDesk 源码片段](Core/vendor/rustdesk/) 来自 [RustDesk 1.5.5](https://github.com/rustdesk/rustdesk/tree/c8fcee54fa301850cbe22190e0c2dc38ba4f67bf)。可运行 `make vendor` 检查[校验清单](Core/vendor/rustdesk/SHA256SUMS)中的四个文件。

| 本地文件 | 对应上游路径 |
| --- | --- |
| `connection.rs` | `src/ui_session_interface.rs` 第 101–153 行 |
| `image.rs` | `libs/scrap/src/common/mod.rs` 第 60–103 行 |
| `message.proto` | `libs/base/protos/message.proto` |
| `LICENCE` | `LICENCE` |

[传输构建脚本](Transport/prepare.py) 另行读取以下两个固定提交，在 `.build/sdk-check/` 中生成工作区。

- [rustdesk/rustdesk](https://github.com/rustdesk/rustdesk/tree/c8fcee54fa301850cbe22190e0c2dc38ba4f67bf) 的 `c8fcee54fa301850cbe22190e0c2dc38ba4f67bf`。脚本导出 `libs/base`，校验并选取客户端、公共协议及 KCP 代码，接入本项目的连接请求与错误处理。
- [rustdesk/hbb_common](https://github.com/rustdesk/hbb_common/tree/4aa4ed26519b15ede45ca3fa5b955c687b4cd3ae) 的 `4aa4ed26519b15ede45ca3fa5b955c687b4cd3ae`。脚本导出 Rust 源码、协议和构建文件，移除预置公共服务器、默认 ICE 服务和外部地址解析回退。

## 媒体库

[媒体构建脚本](Core/native/build_media.sh) 和 [libyuv 构建脚本](Core/native/build_yuv.sh) 获取以下源码并生成静态库。[打包规则](Makefile) 将许可和专利文件原样复制至应用的 `Contents/Resources/`。

| 组件 | 构建版本 | 应用包内文件 |
| --- | --- | --- |
| [libvpx](https://github.com/webmproject/libvpx/tree/v1.17.0) | `v1.17.0`，源码归档按脚本内 SHA-256 校验 | `LICENSE-libvpx`、`PATENTS-libvpx` |
| [libaom](https://aomedia.googlesource.com/aom/+/b141d9c45db236335351c8a4b2a14b3ade27c937) | `b141d9c45db236335351c8a4b2a14b3ade27c937` | `LICENSE-libaom`、`PATENTS-libaom` |
| [libyuv](https://chromium.googlesource.com/libyuv/libyuv/+/0faf8dd0e004520a61a603a4d2996d5ecc80dc3f) | `0faf8dd0e004520a61a603a4d2996d5ecc80dc3f` | `LICENSE-libyuv`、`PATENTS-libyuv` |

## 其他依赖与工具

- **Rust 依赖** [Core/Cargo.lock](Core/Cargo.lock) 与 [Transport/Cargo.lock](Transport/Cargo.lock) 记录包版本、仓库来源和 Git 提交。[传输清单模板](Transport/Cargo.toml.in) 列出 WebRTC、Tungstenite 等上游补丁。构建环境中存在指定的 Homebrew 静态库时，Makefile 会为传输构建提供 libsodium 路径。
- **打包工具** [DMG 依赖清单](App/dmg-requirements.txt) 固定了 `ds-store` 和 `mac-alias` 的版本与校验值。它们用于生成 Finder 布局。构建 libaom 时若没有本地 CMake，脚本会下载并校验 CMake 3.31.6。
- **可选部署模板** [环境示例](Deploy/RustDesk/.env.example) 固定了 RustDesk Server OSS 容器镜像的版本和摘要。Mac 应用包不含服务端镜像。

以上记录未覆盖所有间接依赖的许可文本。对外分发前仍需按实际构建产物核对依赖、版权声明和对应源码，确认修改说明及源码获取方式，并单独确认品牌资产的授权范围。


## Sparkle

带更新功能的发行版嵌入 [Sparkle 2.11.2](https://github.com/sparkle-project/Sparkle/releases/tag/2.11.2)。构建脚本校验上游发行归档的 SHA-256，保留框架及其随附许可，并将上游 [LICENSE](https://github.com/sparkle-project/Sparkle/blob/2.11.2/LICENSE) 放在应用的 `Contents/Resources/LICENSE-Sparkle`。未启用更新渠道的应用不嵌入该框架。
