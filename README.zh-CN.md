# Hexchora Firmware

[![License](https://img.shields.io/badge/License-GPL--2.0-green)](LICENSE)
[![GitHub stars](https://img.shields.io/github/stars/hexchora/hexchora-firmware)](https://github.com/hexchora/hexchora-firmware)
[![Platform](https://img.shields.io/badge/Platform-x86_64%20UEFI-0f766e)](https://hexchora.github.io/docs/tasks/build-firmware.html)
[![Upstream](https://img.shields.io/badge/Upstream-iPXE%20e6e51ccb-111111)](patches/README.zh-CN.md)
[![Patches](https://img.shields.io/badge/Patches-14-7c3aed)](patches/README.zh-CN.md)

[English](README.md) | [中文](README.zh-CN.md)

**Hexchora Firmware** 是 Hexchora（周流）的固件引擎——让裸机在引导层流动起来。核心是 NVMe-oF（NVMe over TCP）SAN 引导：原生 `nvmetcp` 驱动与 DH-HMAC-CHAP 认证配合带内引导凭证表（NBCT），让内核侧重连复用固件会话凭据，固件与 target 之间不再需要额外引导软件。

## 引导链路

固件通过 iPXE 的 `nvmetcp` 驱动经 TLS 1.3 PSK 连接 NVMe/TCP target，完成 DH-HMAC-CHAP 认证后引导系统盘；initramfs 读取 NBFT/NBCT 并以固件凭据重连 rootfs。完整流程见文档站的[引导链路](https://hexchora.github.io/docs/concepts/boot-chain.html)。

## 核心能力

Hexchora Firmware 提供 NVMe-oF SAN 引导、DH-HMAC-CHAP 认证与 NBCT 凭据接力，原生支持常用网卡并覆盖八个发行版的母盘矩阵；可选构建包括 Secure Boot 与无控制台 shell 形态。接口、实现参考与构建流程见[文档站](https://hexchora.github.io/docs/)。

## 快速开始

```bash
./build/build.sh                     # 完整构建：拉取源码 -> 应用补丁 -> 构建 -> 归档
./build/build.sh --no-console-shell  # 同时构建无控制台 shell 变体
```

环境要求 Linux + `git` / `make` / `gcc`；产物输出至 `dist/`（7 种 UEFI 形态 + `SHA256SUMS`；可选开关另增 7 个 `-noshell` 变体）。构建与部署步骤见文档站的[构建签名固件](https://hexchora.github.io/docs/tasks/build-firmware.html)与[交付签名固件](https://hexchora.github.io/docs/tasks/deploy-firmware.html)。

## 文档

完整文档见 Hexchora 文档站：

- [引导链路](https://hexchora.github.io/docs/concepts/boot-chain.html)
- [构建签名固件](https://hexchora.github.io/docs/tasks/build-firmware.html)
- [交付签名固件](https://hexchora.github.io/docs/tasks/deploy-firmware.html)
- [固件契约](https://hexchora.github.io/docs/reference/firmware-contract.html)
- [固件实现参考](https://hexchora.github.io/docs/reference/firmware-implementation.html)
- [发行版矩阵](https://hexchora.github.io/docs/reference/distributions.html)

本仓库保留的工程维护参考：

- [补丁集说明](patches/README.zh-CN.md) — 上游基线、补丁目录、升级流程与许可
- [发行版矩阵](docs/zh/distributions.md) — 母盘 workaround、A–F 流程与验收细节
- [验证](docs/zh/verification.md) — 仓库门禁、QEMU 自测与实验验收
- [母盘资源](golden/README.md) — 模板生成与内嵌组件

## 主仓库

**[Hexchora](https://github.com/hexchora/hexchora)**（周流）—— 把「无状态」贯彻到算力层本身的云原生平台：算力不绑定任何具体硬件，节点插电即活、可丢弃、可瞬间重建。同一理念的一体两面：Hexchora 让算力无状态，本仓库让引导固件流动。

## 社区与贡献

欢迎 Star / Watch / Issues / Pull Requests。与主仓库一致：**AI 可以写语法，架构必须由人理解**。

## 许可证

本仓库整体遵循 **[GPL-2.0](LICENSE)**，与上游 iPXE（GPL-2.0-or-later / UBDL 双许可）兼容；参考第三方驱动的适配部分**仅按 GPL-2.0 授权**，不得以 UBDL 或更高版本许可再分发——详见 [patches/README.zh-CN.md](patches/README.zh-CN.md)。
