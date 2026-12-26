# 发行版矩阵

[English](../en/distributions.md) | [中文](distributions.md)

每个发行版有一个 `golden/<distro>/golden-image-setup-<distro>.sh` 模板，运行
共享的 A–F 定制流程；`golden/shared/` 存放生成器与辅助脚本。生成器把
`initramfs-nvmeof` 组件、GRUB 2.14 镜像与各发行版官方 Secure Boot 组件填入模板，
输出到 `dist/golden/`；CI 将其作为 `golden-image-setup` 构建产物上传。生成的脚本
单文件即可拷入母盘运行；GRUB 镜像按 `golden/shared/grub-efi.lock` 校验 SHA256。
组件变更后重新生成并校验：

```bash
bash golden/shared/build-grub-efi.sh
bash golden/shared/build-sb-components.sh
python3 golden/shared/embed-components.py
python3 test/shared/verify-embed.py
```

## 支持的发行版

| 发行版 | 版本 | 内核 | 验收 |
|---|---|---|---|
| Debian 12 | bookworm | 6.12（backports） | TLS 冷启动；源码构建 NVMe 用户态（workaround） |
| Debian 13 | 13.6.0 | 6.12（自带） | TLS 冷启动 |
| Ubuntu 24.04 | 24.04 LTS | 6.8（GA） | TLS 冷启动；源码构建 ktls-utils（workaround） |
| Ubuntu 26.04 | 26.04 LTS | 7.0（自带） | TLS 冷启动 |
| Fedora 44 | 44 | 6.19（自带） | TLS 冷启动；dracut 网络模块 override（workaround） |
| AlmaLinux 10.2 | 10.2 | 6.12（`CONFIG_NVME_TCP_TLS=y`） | TLS 冷启动；dracut 网络模块 override（workaround） |
| openSUSE Leap 16.0 | 16.0 | 6.12（`CONFIG_NVME_TCP_TLS=y`） | TLS 冷启动；dracut 网络模块 override（workaround） |
| Arch Linux | rolling（2026.11.01 ISO） | 7.3.6-arch1-1 | TLS 冷启动；源码构建 ktls-utils（workaround） |

8 个发行版均已通过真实控制面完成完整冷启动验收（7 个 Secure Boot + TPM，
Arch Linux 为非 Secure Boot）。验收运行使用各发行版原生的无人值守安装方式；
安装输入与本地 VM 工具不随仓库提供。A–F 从已安装系统开始。

三个发行版需要源码构建 NVMe 用户态工具（workaround）：Debian 12 构建
`ktls-utils`、`libnvme`、`nvme-cli`（源码约 1.24 MiB、产物约 6.22 MiB、构建依赖
约 50.2 MiB，位于 apt 之外）；Ubuntu 24.04 自带 `ktls-utils` 0.9 缺少
`gnutls_psk_*` 符号，改为源码构建 1.5.0；Arch 按固定标签构建 `ktls-utils` 1.5.0，
使用 mkinitcpio 钩子（`install/nvmeof`、`hooks/nvmeof`）并移除 `autodetect`。
Fedora、AlmaLinux、openSUSE Leap 使用 dracut，共享定制以有线网卡 allowlist 替换
`kernel-network-modules` 并 `--omit drm plymouth`；dracut 重排模块目录后需重验该
override。

## 验收判据

目标端记录两条控制器记录（固件段与内核段）：DH-HMAC-CHAP 路径为
`..., DH-HMAC-CHAP`，TLS 路径为 `..., TLS.`，且到数据端口的每条客户端连接首字节为
`0x16`，明文端口 4420 无包（由 `test/shared/pcap-flows.py` 判定）。串口出现登录提示。

## Secure Boot 引导链

除 Arch Linux 外，支持表中的发行版在 Secure Boot + TPM 下经控制面冷启动至登录提示。
阶段 E 安装发行版官方签名链（`golden/shared/sb-components.lock` 锁定包与 EFI 摘要）：
`EFI/BOOT/BOOTX64.EFI`（shim）、`grubx64.efi` 与两行 `grub.cfg`（按引导分区 UUID
搜索后加载发行版原生配置；openSUSE Leap 另装 `grub.efi`）。阶段 D 写入 SAN 与串口
参数并同步 BLS 条目；initramfs 按 NBCT/NBFT 目标地址族只配置 IPv4 或 IPv6。
Debian 12 锁定成对 shim 15.8 与 GRUB 2.06；Arch 仅嵌入通用 GRUB 镜像。

验收使用 OVMF Secure Boot 变量与 swtpm，冷启动至登录提示；未安装该链的盘被固件
拒绝（`0x7f22208f`）。当前固件在固定控制器构建矩阵之外，另通过 7 个发行版的 IPv6
引导路径验收，范围见[验证](verification.md)。

## A–F 定制流程

| 阶段 | 内容 |
|---|---|
| A | 系统与内核（需要时用 backports 内核；`ktls-utils` / `keyutils`） |
| B | `initramfs-nvmeof` 种子模块（NBFT/NBCT 消费、hostid 修复） |
| C | 系统配置（fstab root UUID、DHCP、hostname 占位） |
| D | GRUB 引导参数（`net.ifnames=0 ip=dhcp nvmeof_auto` + initrd 模块屏蔽） |
| E | 磁盘格式（4K 原生 GPT + 4K FAT32 ESP + GRUB；交互确认） |
| F | 无状态校验（盘内零身份硬编码） |

阶段 E 把盘转为 4K 语义，之后仅作为 SAN 4K 导出或 4Kn 设备可读。
`--skip-disk --yes` 只跳过 GPT/ESP 重建，仍刷新 ESP 内容。

## 新增发行版

1. 从最接近的现有变体派生脚本，核对安装器内核/initrd 文件名、无人值守引导参数与
   包管理源格式；目标盘使用 4K 逻辑块。
2. 用自有流程安装并关机。
3. 启动已安装盘，运行 A–F。
4. 运行隔离的宿主侧验收（见 [verification.md](verification.md)），不动生产桥与端口。
5. 组件变更后重新生成并校验，并运行 `test/test-nvmeof-connect.sh`。
