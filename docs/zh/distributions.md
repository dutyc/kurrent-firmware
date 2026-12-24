# 发行版矩阵

[English](../en/distributions.md) | [中文](distributions.md)

每个发行版有一个 `golden/<distro>/golden-image-setup-<distro>.sh` 模板，运行
共享的 A–F 定制流程；宿主侧辅助脚本与生成器在 `golden/shared/` 下。构建期
生成器把 `initramfs-nvmeof` 组件、GRUB 2.14 镜像与各发行版官方的 Secure Boot
组件填入模板，输出到 `dist/golden/`；CI 的 `golden` 任务把该目录连同
`SHA256SUMS` 作为 `golden-image-setup` 构建产物上传。生成的脚本单文件即可
拷入母盘运行。GRUB 镜像从 `grub-efi-2.14` Release 取用，并按
`golden/shared/grub-efi.lock` 校验 SHA256。组件变更后重新生成：

```bash
bash golden/shared/build-grub-efi.sh
bash golden/shared/build-sb-components.sh
python3 golden/shared/embed-components.py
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

验收运行使用各发行版原生的无人值守安装方式；安装输入与本地 VM 工具不随仓库提供。
安装按使用者自己的流程完成，A–F 从已安装系统开始。

三个发行版需要源码构建 NVMe 用户态工具，因为其发行版没有打包 TLS 能力的组件：

- Debian 12（bookworm）构建 `ktls-utils`、`libnvme`、`nvme-cli`；代价记录在
  [验收记录](archive/debian12-tls-coldboot-verification.md)（源码约 1.24 MiB、
  落盘产物约 6.22 MiB、母盘保留约 50.2 MiB 构建依赖；三个组件在 apt 之外，
  不会升级或打补丁）。
- Ubuntu 24.04 自带 ktls-utils 0.9，其 `tlshd` 缺少 `gnutls_psk_*` 符号，
  内核 TLS 握手报 `-5`；定制脚本 purge 后源码构建固定版本 ktls-utils 1.5.0。
- Arch Linux 为滚动发行版；矩阵以 2026.11.01 ISO 与内核 7.3.6-arch1-1 为实测
  基线，定制脚本按固定标签与提交构建 ktls-utils 1.5.0；initramfs 使用
  mkinitcpio 钩子（`install/nvmeof`、`hooks/nvmeof`），移除 `autodetect`，并经
  `dhcpcd` 获取地址。

Fedora、AlmaLinux 与 openSUSE Leap 使用 dracut，其 `kernel-network-modules`
会拉入整个 `drivers/net`（`--no-hostonly` 下还会经 `kernel-modules` 拉入 GPU
模块）。dracut 没有受支持的参数能约束该集合，共享定制用固定有线网卡 allowlist
替换 `kernel-network-modules` 的 `module-setup.sh` 并 `--omit drm plymouth`
（plymouth 依赖 drm，须一并排除）。initramfs 因此只含 allowlist 内的有线网卡
驱动，无线、USB 网卡与 GPU/DRM 模块被排除；
dracut 重排模块目录时需重验该 override。

## 验收判据

目标端记录 **两条** 控制器记录——固件段与内核段各一条。DH-HMAC-CHAP 路径记录
`..., DH-HMAC-CHAP`；TLS 路径记录 `..., TLS.`，并加抓包判据：到数据端口的每条
客户端连接首字节为 `0x16`，明文端口 4420 的包数为 0（由
`test/shared/pcap-flows.py` 判定）。串口出现登录提示。

## Secure Boot 引导链

除 Arch Linux 外，支持表中的发行版在 Secure Boot + TPM 下经控制面冷启动到
登录提示。生成的脚本在阶段 E 安装发行版官方的签名引导链：

- `golden/shared/build-sb-components.sh` 按 `golden/shared/sb-components.lock`
  取用各发行版官方软件包，锁定包 URL、包 SHA256、包内成员路径与 EFI SHA256；
  解包后校验 shim 由 Microsoft UEFI CA 2011 签名，并按 GRUB 签名者证书与
  shim 内嵌 vendor CA 的签发关系校验 GRUB。产物在 `dist/sb/<distro>/`，
  构建期填入 `EMBED_B64_SHIM` 与 `EMBED_B64_GRUB`。
- ESP 布局为 `EFI/BOOT/BOOTX64.EFI`（shim）、`EFI/BOOT/grubx64.efi`
  （发行版签名 GRUB）与仅含两行的 `EFI/BOOT/grub.cfg`：按引导分区 UUID
  搜索后 `configfile` 发行版原生配置。AlmaLinux 与 Fedora 使用
  `/boot/grub2/grub.cfg`，Debian 与 Ubuntu 使用 `/boot/grub/grub.cfg`；
  openSUSE Leap 的 shim 请求 `grub.efi`，脚本同时安装该名称的副本。
  Secure Boot 分支不向 ESP 复制内核与 initrd，发行版的 `grub.cfg` 与 BLS
  条目为权威。
- 阶段 D 把 SAN 与串口参数（`net.ifnames=0 ip=dhcp rd.neednet=1 nvmeof_auto
  systemd.mask=NetworkManager.service console=ttyS0,115200`，LVM 根另加
  `rd.lvm.lv=<vg>/<lv>`）写入发行版 GRUB 配置；使用 BLS 的发行版经
  `grubby --update-kernel=ALL` 同步到 `/boot/loader/entries/*.conf`。
  initramfs 按 NBCT/NBFT 目标地址族只配置 IPv4 或 IPv6，避免单栈引导等待
  另一地址族。
- Debian 12 的 shim 与 GRUB 必须成对，锁固定为 shim 15.8 与 GRUB 2.06；
  其 initramfs 需含 `tlshd` 与支持 `--tls` 的 nvme-cli。
- Arch Linux 尚无官方组件集，生成的脚本只嵌入通用 GRUB 镜像。

验收使用 OVMF Secure Boot 变量与 swtpm，经部署的控制面冷启动至登录提示；
同一流程下未安装该链的盘被固件拒绝（`0x7f22208f`）。

## A–F 定制流程

| 阶段 | 内容 |
|---|---|
| A | 系统与内核（需要时用 backports 内核；`ktls-utils` / `keyutils`） |
| B | `initramfs-nvmeof` 种子模块（NBFT/NBCT 消费、hostid 修复） |
| C | 系统配置（fstab root UUID、DHCP、hostname 占位） |
| D | GRUB 引导参数（`net.ifnames=0 ip=dhcp nvmeof_auto` + initrd 模块屏蔽） |
| E | 磁盘格式（4K 原生 GPT + 4K FAT32 ESP + GRUB；交互确认） |
| F | 无状态校验（盘内零身份硬编码） |

阶段 E 把盘转为 4K 语义，之后盘仅作为 SAN 4K 导出或 4Kn 设备可读。
`--skip-disk --yes` 只跳过 GPT/ESP 重建，仍刷新 ESP 内容。

## 新增发行版

1. 从最接近的现有变体派生脚本，逐项核对参数（安装器内核/initrd 文件名、
   使用无人值守安装器时的引导参数、包管理源格式）；目标盘用 4K 逻辑块。
2. 用自有流程安装并关机。
3. 用使用者自己的 VM 或虚拟化方式启动已安装盘，运行 A–F。
4. 运行隔离的宿主侧验收（见 [verification.md](verification.md)）；生产桥与端口不动。
5. 组件变更后重新生成并校验，并运行 `test/test-nvmeof-connect.sh`。

各发行版的排障说明保留在归档中。
