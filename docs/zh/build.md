# 构建与产物

[English](../en/build.md) | 中文

固件从固定的上游 iPXE 基线（`e6e51ccb`）加补丁链 `patches/0001-0012` 构建。
`build/build.sh` 应用补丁、内嵌 `embed/auto.ipxe`、构建 UEFI 目标并写入 `dist/`，
附带校验清单。

## 产物

| 产物 | 引导环境 | 说明 |
|---|---|---|
| `dist/pxe-uefi/ipxe.efi` | UEFI PXE | 原生驱动；引导脚本经 DHCP/TFTP 下发 |
| `dist/pxe-uefi/snponly.efi` | UEFI PXE/本地 | 仅 SNP；链式加载失败时回退接管全部 SNP/NII/MNP 设备（补丁 0003） |
| `dist/pxe-uefi/ipxe-debug.efi` | UEFI PXE | 调试构建（`DEBUG=realtek:3`） |
| `dist/pxe-uefi/snponly-debug.efi` | UEFI PXE | 调试构建（`DEBUG=realtek:3`） |
| `dist/direct-uefi/ipxe.efi` | UEFI 本地 | 内嵌 `embed/auto.ipxe` |
| `dist/direct-uefi/snponly.efi` | UEFI 本地 | 内嵌、仅 SNP |
| `dist/direct-uefi/ipxe-debug.efi` | UEFI 本地 | 调试构建（`DEBUG=realtek:3`） |

`dist/SHA256SUMS` 列出各产物的 SHA-256 校验和，在 `dist/` 内用
`sha256sum -c SHA256SUMS` 校验。

## 无控制台 shell 构建

`build/build.sh --no-console-shell`（等价于 `NO_CONSOLE_SHELL=1`）在同一目录
额外构建七个 `-noshell` 产物，并把全部十四个产物写入 `dist/SHA256SUMS`。
不传该选项时，构建流程与上述七个默认产物路径保持不变。

该变体移除 `shell` 命令并关闭 Ctrl-B 入口，本地引导镜像内嵌
`embed/auto-noshell.ipxe`；内嵌的本地引导与 Secure Boot 脚本在网络或菜单失败时
改为重启，不进入命令行。这是面向物理控制台暴露场景的安全加固选项；默认构建
保留 shell 供调试使用。

命名规则为默认产物名在扩展名前加 `-noshell`，例如
`dist/pxe-uefi/ipxe-noshell.efi`、`dist/pxe-uefi/snponly-debug-noshell.efi`
与 `dist/direct-uefi/snponly-noshell.efi`。

查看 `nvmetcp` 驱动日志用 `DEBUG=nvmetcp:3` 重建；认证模块是独立源文件，
需用 `DEBUG=nvmetcp,nvmetcp_auth:3`。

## Secure Boot 形态

可选签名形态由 `build/build-sb.sh` 单独构建，不替换上面七个产物；它应用相同
的 L1 补丁系列与 `patches/secureboot/` 叠加补丁，把签名产物与 manifest 写入
`dist/secureboot/`。

| 变量 | 含义 |
|---|---|
| `SB_KEY`、`SB_CERT` | 产物签名密钥/证书（离线保存） |
| `SB_PK_KEY`、`SB_PK_CERT`、`SB_KEK_KEY`、`SB_KEK_CERT` | 平台密钥注册材料；只有证书与签名进入镜像 |
| `SB_MS_UEFI_CA_CERT` | 加入 `db` 的 Microsoft UEFI CA 2011 证书 |
| `BOOT_CA_CERT` | 引导 CA（PEM，`basicConstraints CA:TRUE`）；同时内嵌证书与指纹 |
| `BOOT_HTTPS_PORT` | 内嵌到镜像的引导端点端口（默认 4443） |
| `CONTROLLER_IP` | 固定控制面 IPv4/IPv6 字面量；默认取 DHCP `next-server`。使用 `python3` `ipaddress` 规范化，拒绝 CIDR、zone、IPv4-mapped、链路本地、未指定、组播与回环地址 |
| `KURRENT_SB_TARGET` | `snponly`（默认）或 `ipxe`（全驱动首跳） |
| `KURRENT_SB_NO_CONSOLE_SHELL` | 设为 `1` 时额外产出签名的 `<target>-sb-noshell.efi` |
| `KURRENT_SB_OUT_DIR` | 输出目录；默认 `dist/secureboot` |

在 L1 补丁系列之外，构建应用 `patches/secureboot/0001-no-tofu.patch` 覆盖层，
使错误 CA 的握手被拒绝，而不是在首次接触时被接受并固定。输出：

```
dist/secureboot/
  snponly-sb.efi
  pxe-uefi/snponly-sb.efi
  direct-uefi/snponly-sb.efi
  manifest.json
  SHA256SUMS
```

`KURRENT_SB_TARGET=ipxe` 产出 `ipxe-sb.efi`，布局相同。设置
`KURRENT_SB_NO_CONSOLE_SHELL=1` 时另加 `<target>-sb-noshell.efi` 及其两个目录
副本，manifest 记录其文件名、大小与 SHA-256。两个目录副本与根产物逐字节一致。
manifest 记录规范化后的控制面地址 `controller`、URL 主机形式
`controller_url_host`（IPv6 带方括号）与来源 `controller_source`（`fixed` 或
`dhcp`）。`tools/verify-sb.sh` 校验签名、校验清单、manifest（含可选的
no-shell 字段），以及输出中没有密钥或 PEM 文件。

签名镜像在 Setup Mode（或关闭 Secure Boot）下启动，部署注册窗口开启时运行
`sbenroll` 写入 PK/KEK/db 后重启进入验签引导。引导流程同时执行设备身份采集
（`akgen` / `akpub` / `quote`）与 EK 指纹采集（`ekpub` 随签名产物内嵌）。
`sbenroll` / `/boot/phase` 契约、`/devices/report` 参数与降级语义（无 TPM 失败、
无 EK 证书时省略证书指纹）见 [interface.md](interface.md)。

## 网卡支持

原生驱动适配高性能网卡（2.5G 及以上）；普通 100M/1G 网卡保持上游基线支持。

- **原生驱动**：Intel e1000e / I210 / I211 / I350 / I219 / I225 / I226、
  82599 / X540 / X550 / X710 / E810；Realtek RTL8136–8169、RTL8125（补丁 0001，
  已实测）、RTL8126（补丁 0001，构建验证，真机待测）；Marvell/Aquantia AQC；
  Broadcom tg3 / bnx2 / bnxt；virtio / vmxnet3 / ENA / GVE / netvsc；所列 USB
  网卡类别。
- **协议层**（`snponly.efi`）：自带 UEFI SNP 引导 ROM 的网卡无需原生移植——
  Mellanox ConnectX-4/5/6/7 与 Broadcom bnx2x。它们带有 SNP 的 iSCSI 挂起风险。
- **不支持**：Realtek USB RTL8152/8153/8156；现代 Wi-Fi。
- **有条件**：部分 Realtek RTL8168 版本原生初始化挂起（走 SNP 回退）。实测记录在
  归档中。

## 母盘辅助脚本

`golden/*/golden-image-setup-*.sh` 是模板，`EMBED_B64_*` 为空；构建期由
生成器把运行期组件、`golden/shared/` 源与 GRUB 2.14 镜像填入，输出到
`dist/golden/`；CI 的 `golden` 任务把该目录连同 `SHA256SUMS` 作为
`golden-image-setup` 构建产物上传。生成的脚本仍是单文件，可直接拷入
母盘运行。

GRUB 镜像不入库：`golden/shared/build-grub-efi.sh` 从 `grub-efi-2.14`
Release 下载并按 `golden/shared/grub-efi.lock` 校验 SHA256；`--from-file`
使用本地副本，`--rebuild` 用固定 Ubuntu 包在宿主重建。组件变更后重新生成
并校验：

```bash
bash golden/shared/build-grub-efi.sh
python3 golden/shared/embed-components.py
python3 test/shared/verify-embed.py
```
