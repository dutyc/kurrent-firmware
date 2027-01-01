# 补丁集说明

[English](README.md) | [中文](README.zh-CN.md)

所有补丁基于**同一上游基线**生成；应用顺序 = 文件名顺序。

## 基线

- 上游仓库：`https://github.com/ipxe/ipxe.git`（国内可换 `https://gitee.com/mirrors/ipxe.git`）
- 基线提交：`280c195e4c592a4445d3f5d96b6465da7b5d03a4`（master）
- 重新生成补丁时，在构建缓存工作树（`.cache/ipxe-upstream`，已含补丁与修改）中：

  ```bash
  git -C .cache/ipxe-upstream diff > patches/NNNN-xxx.patch
  ```

## 补丁清单

| 补丁 | 修改文件 | 内容 |
|---|---|---|
| `0001-realtek-adaptation.patch` | `src/drivers/net/realtek.c`、`src/drivers/net/realtek.h`、`src/tests/realtek_test.c`（新）、`src/tests/tests.c` | Realtek 2.5/5GbE 适配：RTL8125 全系（芯片版本表、EPHY 初始化表、32 位中断寄存器、FETCH/PAUSE_SLOT、BAR 0x4808、TPPOLL_8125）+ RTL8126 5GbE（ICVerID 检测与 PHY 配置方法分派、共用 GPHY OCP/CSI 接口、PHY 静态配置表 ×3、ZRXDC/ASPM 配置） |
| `0002-makefile-ipxe-debug.patch` | `src/Makefile` | 新增 `DRIVERS_ipxe-debug`（继承全驱动集，修复 `obj_ipxe_debug` 链接失败）与 `DRIVERS_snponly-debug`（`snponly`）定义 |
| `0003-snponly-local-boot.patch` | `src/drivers/net/efi/snponly.c` | snponly 本地引导支持：链加载定位失败时（本地 UEFI 引导）回退接管全部 SNP/NII/MNP 设备，但排除 iPXE 自己安装的 SNP 句柄（防止递归创建 net0..netN）；PXE 链加载场景行为不变 |
| `0004-device-info-collection.patch` | `src/include/ipxe/smbios.h`、`src/interface/smbios/smbios_settings.c`、`src/drivers/bus/pci.c`、`src/tests/smbios_test.c`（新）、`src/tests/tests.c` | 设备信息采集：SMBIOS type 17 内存设置（`mem-total` 聚合已安装插槽、`mem-type` / `mem-speed` 取首个已安装插槽，容量解码覆盖 MB、bit 15 KB、`0x7FFF` 扩展大小与 `0xFFFF` 未知，自定义 fetch 及覆盖空插槽与各大小形式的自测）+ PCI `driver_name` 填充，使 `${net0/chip}` 输出设备表名（如 `RTL8125`） |
| `0005-nvmeof-adaptation.patch` | `src/config/config.c`、`src/config/general.h`、`src/include/ipxe/errfile.h`、`src/include/ipxe/nvmetcp.h`、`src/net/tcp/nvmetcp.c`、`src/net/tcp/nvmetcp_auth.c`、`src/tests/nvmetcp_test.c`、`src/tests/tests.c` | NVMe-oF（NVMe over TCP）SAN 协议支持：新增 nvmetcp 驱动（ICReq/ICResp 参数协商、Property Set（CC 寄存器）、Connect/Identify、块读写、R2T 流控、DH-HMAC-CHAP 认证、剥离凭证的 EFI 设备路径描述与 BlockIo 钩接）+ `SANBOOT_PROTO_NVME_TCP` 配置与单元测试。含认证与状态机修复（瞬态 `-EAGAIN` 处理、AuthReceive 发送幂等与 step 统一推进、`completed`/`rx_complete` 双标志 + `rx_cid` 命令 id 门控、Identify Namespace LBAF 偏移修正）、`hostnqn` 设置覆盖与项目域 Host NQN 默认值（控制面下发 `nqn.2026-12.com.hexchora:host.<worker_id>`；未显式设置时驱动回退为 `nqn.2026-12.com.hexchora:host.<uuid>` / `nqn.2026-12.com.hexchora:host.default`），以及与带方括号 IPv6 URI 主机在 socket/TLS 与 NBCT `traddr` 使用前的裸地址归一化。协议流程见文档站[引导链路](https://hexchora.github.io/docs/concepts/boot-chain.html)。 |
| `0006-efi-nvs-backend.patch` | `src/config/config_efi.c`、`src/core/nvo.c`、`src/interface/efi/efi_nvs.c`、`src/include/ipxe/dhcp.h`、`src/include/ipxe/errfile.h` | EFI 变量 NVS 后端：新增 `efi_nvs.c` 设置后端，持久化于 EFI NVRAM 变量（项目命名空间 GUID）——`server-fingerprint`（0x5f）设置重启保留；`nvo_save()` 现在会把被清空的 options 块也下发（零长度写 = 删除变量），缺了它删掉最后一项永远到不了存储 |
| `0007-tofu-fingerprint.patch` | `src/include/ipxe/tofu.h`、`src/net/tofu.c`、`src/net/tls.c`、`src/include/ipxe/errfile.h` | TOFU 指纹链路：首次 TLS 握手时接受未受信任的叶子证书并将其 SHA-256 指纹存储（镜像至 `trust` 设置）；一旦存在指纹，后续任何证书校验失败均致命 |
| `0008-nvclear-command.patch` | `src/hci/commands/nvclear_cmd.c`、`src/config/general.h`、`src/config/config.c`、`src/include/ipxe/errfile.h` | `nvclear`：一条命令清空非易失 options 块里的 `server-fingerprint` 与 `trust`，逐项报告（`cleared` / `not present` / 错误）。设置按 `nvo` 块内的名字定位——删裸名只会清掉内存副本；`NVCLEAR_CMD` 配置项 |
| `0009-nvmetcp-nbct-acpi-table.patch` | `src/drivers/block/nbct.c`（新）、`src/include/ipxe/nbct.h`（新）、`src/include/ipxe/errfile.h`、`src/include/ipxe/nvmetcp.h`、`src/net/tcp/nvmetcp.c`、`src/tests/nvmetcp_test.c` | NVMe 引导凭证表（NBCT）：sanboot 时按 iBFT 的 `acpi_model` 注册模式安装自定义 ACPI 表，每个 NVMe/TCP 会话一条定长记录（传输地址、子系统 NQN、host NQN、DH-HMAC-CHAP 密钥（未认证会话为空），以及内核段 TLS 交接参数 `tls_trsvcid`/`tls_psk`；字段写入前校验长度，132 字节 PSK 字段可容纳完整的 128 位十六进制字符密钥）；initramfs 侧 `nvmeof-connect`（见 `../initramfs-nvmeof/`）消费该表，以 `--hostnqn` 和携带 DH-HMAC-CHAP 密钥的临时 JSON 配置逐条重连，记录带 `tls_trsvcid` 时改为注入 PSK 并以 `--tls` 重连，避免二次网络获取凭证 |
| `0010-tls13-psk.patch` | `src/net/tls.c`、`src/include/ipxe/tls.h`、`src/net/tls13.c`（新）、`src/include/ipxe/tls13.h`（新）、`src/net/tcp/nvmetcp.c`、`src/include/ipxe/errfile.h`、`src/tests/tls13_test.c`（新）、`src/tests/tls13_conn_test.c`（新）、`src/tests/tests.c` | 固件引导段的 TLS 1.3（RFC 8446）预共享密钥客户端，分两层。原语层：RFC 8446 第 7.1 节密钥调度（`tls13_expand_label`、`tls13_derive_secret`、`tls13_early_secret`、`tls13_handshake_secret`、`tls13_master_secret`、`tls13_traffic_key`）、Finished/binder 构造（`tls13_finished`、`tls13_binder`）、ClientHello 构造器（`tls13_build_client_hello`：psk_dhe_ke、单套件、pre_shared_key 置尾、binder 覆盖截断 ClientHello，尺寸按 PSK identity 长度计算）、ServerHello 解析（`tls13_parse_server_hello`）、X25519 密钥交换（`tls13_generate_key`、`tls13_shared_secret`）、transcript 上下文（`struct tls13_handshake`）、RFC 8446 第 5.3 节记录保护（`tls13_nonce`、`tls13_seal`、`tls13_open`）与上游未提供的 TLS 1.3 扩展常量。连接层：`add_tls13_psk()`（`tls13.c`）作为字节流消费者与 socket 之间的过滤接口，重组跨记录拆分的握手消息、驱动握手并保护其后每一条记录；`nvmetcp` 仅在 `nvmetcp_use_tls()` 判真时把会话接入该过滤层，即引导 URI 带 `tls_psk=` **且** 连接端口等于 `tls_trsvcid`（TLS 交接参数在每次可加密引导时都会下发，故由端口而非参数有无决定固件连接本身是否加密），并推导 `NVMe0R01 <hostnqn> <subsysnqn>` 形式的 PSK identity。RFC 8448 自测（`tls13_test`，第 3、4 节 + ClientHello 扩展块结构遍历）；连接层自测（`tls13_conn_test`）以 mock socket 与 mock 消费者驱动连接层，服务端由测试自身扮演 |
| `0011-tpm-attestation.patch` | `src/interface/efi/efi_tpm2.c`（新）、`src/include/ipxe/efi/efi_tpm2.h`（新）、`src/hci/commands/ak_cmd.c`（新）、`src/config/general.h`、`src/config/config.c`、`src/include/ipxe/dhcp.h`、`src/include/ipxe/errfile.h` | TPM 2.0 设备证明与 EK 指纹。`efi_tpm2.c` 经 `EFI_TCG2_PROTOCOL.SubmitCommand()` 直接提交 TPM 2.0 命令：创建受限签名证明密钥（`TPM2_CreatePrimary`，优先 ECC P-256，回退 RSA-2048）、持久化（`TPM2_EvictControl`，句柄 `0x81000001`）并在之后每次开机复用——不存在覆盖已有 AK 的代码路径。它也从标准持久 EK 句柄 `0x81010001` / `0x81010002` 读取 EK 公钥并校验 EK 属性，不可用时在 `TPM_RH_ENDORSEMENT` 下按 TCG 标准 EK 模板执行 `TPM2_CreatePrimary`（ECC P-256 优先，RSA-2048 回退，标准 authPolicy），读取 `outPublic` 后立即 `TPM2_FlushContext`，不持久化 EK；EK 证书从 NV 索引（RSA `0x01c00002` / ECC `0x01c0000a`）分块读取并边读边计算 SHA-256，任何失败只省略证书指纹。`akgen` / `akpub` / `ekpub` / `quote <nonce>` 导出 SubjectPublicKeyInfo DER、TPM2B_NAME 与覆盖 PCR 0/2/4/7 的 TPMS_ATTEST quote（摘要与签名来自同一次 `TPM2_Quote` 调用；ECDSA DER 或 RSASSA-PKCS1-v1_5），并读取 EFI `SecureBoot` 全局变量给出安全启动状态以及 EK 指纹（SPKI DER 的 SHA-256 为 `ek-public-fingerprint`，证书 DER 的 SHA-256 为可选 `ek-cert-fingerprint`）。设置 `ak-public` / `quote` / `quote-sig` / `ak-name` / `ak-type` / `sb` 对应 DHCP 标签 0x60-0x65，`ek-public-fingerprint` / `ek-cert-fingerprint` 对应标签 0x67 / 0x68，仅存于本次开机的内存设置。无 TPM 时命令以 `-ENODEV` / `-ENOENT` 失败，没有软件回退，且 `ekpub` 失败不影响 `akgen` / `akpub` / `quote`。`AK_CMD` 配置项 |
| `0012-sbenroll.patch` | `src/hci/commands/sbenroll_cmd.c`（新）、`src/include/ipxe/sbenroll_data.h`（新）、`src/config/general.h`、`src/config/config.c`、`src/include/ipxe/dhcp.h`、`src/include/ipxe/errfile.h`、`src/tests/nvmetcp_test.c` | `sbenroll`：经 `EFI_RUNTIME_SERVICES.SetVariable()` 安装 Secure Boot 平台密钥层级——先 PK，再 KEK（PK 认证），最后 db（KEK 认证）。`EFI_VARIABLE_AUTHENTICATION_2` 载荷（普通写入与追加载荷）由 `build/sbenroll-gen.py` 在构建期用离线 PK/KEK 密钥生成，并通过 `src/include/ipxe/sbenroll_data.h` 编入镜像；镜像内只有证书与签名。命令幂等（PK 逐字节比较，KEK 与 db 的每个 ESL 独立判定包含，仅将缺失描述符追加到已有变量以保留其他条目；db 分散包含判定在 `nvmetcp_test.c` 中有测试），结果 `ok` / `foreign`（存在他人 PK，变量不动）/ `failed` 写入 `sbenroll-result` 设置（DHCP 标签 0x66）。普通构建保留桩头文件，结果 `failed` 且不触碰变量。`SBENROLL_CMD` 配置项（仅 EFI） |
| `0013-dhcpv6-bootfile-host.patch` | `src/net/udp/dhcpv6.c`、`src/include/ipxe/dhcpv6.h`、`src/include/ipxe/errfile.h`、`src/tests/dhcpv6_test.c`（新）、`src/tests/tests.c` | DHCPv6 option 59 主机派生：在 DHCPv6 设置块新增只读派生设置 `bootfile-host`（规范化裸 IPv4/IPv6 字面量）与 `bootfile-uri-host`（IPv6 带方括号），并在 `dhcpv6_fetch()` 通用 option 查找前处理。仅接受 `https://` 且主机为可用 IPv4 或带方括号 IPv6 字面量的 URL；拒绝 `http`/`tftp`、主机名、无方括号 IPv6、userinfo、CIDR/zone、IPv4-mapped IPv6 与不可用 IPv4/IPv6 地址（回环、未指定、链路本地、组播；IPv4 广播），允许 ULA。端口、路径、查询与 URL 片段均忽略；缺失返回 `-ENOENT`，非法返回 `-EINVAL` 并写 DBGC 诊断。新增 `dhcpv6_test` 自测覆盖合法 IPv4/IPv6/ULA 形式与全部拒绝路径 |
| `0014-ifconf-any-family.patch` | `src/usr/ifmgmt.c`、`src/include/usr/ifmgmt.h`、`src/hci/commands/ifmgmt_cmd.c`、`src/net/netdevice.c`、`src/include/ipxe/netdevice.h`、`src/include/ipxe/errfile.h`、`src/tests/ifconf_test.c`（新）、`src/tests/tests.c` | 并发地址族初始化：新增 `ifconf_any()`、`netdev_configure_cancel()` 与 `ifconf --any`，同时启动所有适用配置器，在首个成功后返回并取消其余配置。`ifconf_test` 自测以伪配置器验证取消保留已完成成功、挂起任务标记 `-ECANCELED`、全部失败后无成功状态，以及 `ifconf_any()` 首个成功返回并取消其余任务。启动脚本据此使 IPv4-only、IPv6-only 与 dual-stack 均不等待缺失地址族的超时；仅当 IPv6 未获得引导信息时回退 DHCPv4 |

上表为 **L1 补丁序列**，由 `build/build.sh` 与 `build/build-sb.sh` 共同应用。Secure Boot 构建额外应用第二个叠加补丁，普通 glob 不会匹配到它：

| 补丁 | 修改文件 | 内容 |
|---|---|---|
| `secureboot/0001-no-tofu.patch` | `src/net/tofu.c` | 固定引导 CA 时 TOFU 必须关闭。`tofu_fingerprint_present()` 恒报告"存在"，使不受信任的证书链直接致命，而不是被接受并存储。仅由 `build/build-sb.sh` 应用；每个 L1 构建保持 0007 的行为逐字节不变 |

> RTL8168 相关研究已于 2026-08 终止，补丁不含 8168 过滤或修复代码。
>
> 补丁集已于 2026-09-12 整理合并（原 12 个补丁重打包为补丁 0001-0009；仅修补前序补丁的已并入其源头补丁），并以干净基线重放验证：新序列最终树哈希与旧序列逐位一致（`2151e97b3d0b9029b03ae0f7a3dbfbe88930f206`）。补丁 0010（TLS 1.3 PSK）于 2026-10-06 后续追加；补丁 0003 于 2026-10-17 增加本地引导的 SNP 句柄排除。补丁 0008 于 2026-11-12 收窄为 `nvclear`，同时新增补丁 0011（TPM 2.0 证明），用 TPM 内的证明密钥取代软件私钥。补丁 0012（Secure Boot 密钥注册）于 2026-11-23 后续追加。补丁 0005 于 2026-12-22 增加带方括号 IPv6 URI 主机的裸地址归一化。补丁 0013（DHCPv6 option 59 主机派生）新增 `bootfile-host` / `bootfile-uri-host` 及对应自测。补丁 0014（经 `ifconf --any` 的并发地址族初始化）新增首个成功即返回并取消其余地址族配置的逻辑。当前 14 补丁序列（干净基线 + `0001`-`0014`）重放树哈希为 `149a8220e37f51d5939a465ed4f4205288a03935`；Secure Boot 叠加补丁位于 `secureboot/`，只由 `build/build-sb.sh` 应用，因此该树哈希仍描述每一个 L1 构建。

## 授权说明

- 除 `realtek.c`、`realtek.h` 外，补丁修改的上游文件继承 iPXE 的 GPL-2.0-or-later / UBDL 许可；`0004` 新增自测 `smbios_test.c` 沿用同一上游双许可；
- `0001` 中 RTL8125 适配部分（XID 版本表、EPHY 初始化、电源管理等）参考 Linux 内核 r8169 驱动（`drivers/net/ethernet/realtek/r8169_main.c`，GPL-2.0-only），该部分**仅按 GPL-2.0 授权**，不得以 UBDL 或更高版本许可再分发；
- `0001` 中 RTL8126 适配部分（PHY 静态配置表、GPHY OCP/CSI 接口、ZRXDC/ASPM 配置等）参考 Realtek r8126 驱动（`r8126_n.c`，GPL-2.0-only，Copyright 2025 Realtek Semiconductor Corp.）与 Linux 内核 r8169 驱动（`drivers/net/ethernet/realtek/r8169_main.c`，GPL-2.0-only），该部分**仅按 GPL-2.0 授权**，不得以 UBDL 或更高版本许可再分发；
- `0001` 修改的 `realtek.c`、`realtek.h` 包含上述 GPL-2.0-only 派生部分，文件头为 `FILE_LICENCE ( GPL2_ONLY )`；新增的 `realtek_test.c` 直接包含 `realtek.c`，同样声明为 `GPL2_ONLY`，三者均**仅按 GPL-2.0 授权**，不得以 UBDL 再分发；
- `0005` 中的 NVMe/TCP 驱动文件（`nvmetcp.c`、`nvmetcp_auth.c`、`nvmetcp.h`、`nvmetcp_test.c`）为 hexchora-firmware 实现，文件头 `FILE_LICENCE ( GPL2_ONLY )`，协议定义与状态机行为参考 Linux 内核 NVMe/TCP 实现（GPL-2.0），**仅按 GPL-2.0 授权**，不得以 UBDL 许可再分发；
- `0006`/`0007`/`0008` 中的设备信任新文件（`efi_nvs.c`、`tofu.c`、`tofu.h`、`nvclear_cmd.c`）为 hexchora-firmware 自研实现，文件头 `FILE_LICENCE ( GPL2_OR_LATER_OR_UBDL )`，与上游 iPXE 双许可一致；
- `0009` 中的 NBCT 新文件（`nbct.c`、`nbct.h`）为 hexchora-firmware 自研实现，文件头 `FILE_LICENCE ( BSD2 )`（类内核许可，对齐上游 iPXE `ibft.c` 的 ACPI 表先例）；
- `0010` 的 TLS 1.3 改动中，修改的既有文件（`tls.c`、`tls.h`、`errfile.h`、`tests.c`）携带 `FILE_LICENCE ( GPL2_OR_LATER_OR_UBDL )`；既有的 `nvmetcp.c` 携带 `FILE_LICENCE ( GPL2_ONLY )`，仍**仅按 GPL-2.0 授权**；新增文件（`tls13.c`、`tls13.h`）与自测（`tls13_test.c`、`tls13_conn_test.c`）携带 `FILE_LICENCE ( GPL2_OR_LATER_OR_UBDL )`；
- `0011` 的 TPM 证明新文件（`efi_tpm2.c`、`efi_tpm2.h`、`ak_cmd.c`）为 hexchora-firmware 自研实现，文件头 `FILE_LICENCE ( GPL2_OR_LATER_OR_UBDL )`；其中用到的 `EFI_TCG2_PROTOCOL` 定义取自 UEFI 规范的标准常量；
- `0012`（`sbenroll_cmd.c`、`sbenroll_data.h`）为 hexchora-firmware 自研实现，`FILE_LICENCE ( GPL2_OR_LATER_OR_UBDL )`；加入 `nvmetcp_test.c` 的 ESL 包含测试保持该文件的 `FILE_LICENCE ( GPL2_ONLY )`；`build/certs/MicrosoftUEFI-CA-2011.pem` 为公开的 Microsoft UEFI CA 2011 证书，作为信任锚随仓库分发；
- `0013` 修改的上游文件（`dhcpv6.c`、`dhcpv6.h`、`errfile.h`、`tests.c`）继承 iPXE 的 GPL-2.0-or-later / UBDL 许可；新增自测（`dhcpv6_test.c`）沿用同一上游双许可；
- `0014` 修改的上游文件（`ifmgmt.c`、`ifmgmt.h`、`ifmgmt_cmd.c`、`netdevice.c`、`netdevice.h`、`errfile.h`、`tests.c`）继承 iPXE 的 GPL-2.0-or-later / UBDL 许可；新增自测（`ifconf_test.c`）沿用同一上游双许可；
- `secureboot/0001-no-tofu.patch` 修改本项目的 `tofu.c`（GPL2_OR_LATER_OR_UBDL），不引入第三方代码；
- 本仓库整体遵循 GPL-2.0（见 `../LICENSE`），补丁头部均含 SPDX 声明。

## 升级上游基线流程

上游升级后补丁可能无法应用，按以下流程迁移：

1. 更新基线：

   ```bash
   git fetch https://github.com/ipxe/ipxe.git master
   git log FETCH_HEAD --oneline | head   # 确认新基线
   ```

2. 在构建缓存工作树（`.cache/ipxe-upstream`）中**在新基线上重新生成补丁**：

   ```bash
   # 在 .cache/ipxe-upstream 中：先检出新基线，再手动复现修改（或对照旧补丁），最后：
   git diff > patches/0001-realtek-adaptation.patch
   ```

   注意：**先应用旧补丁到新基线 → 手动解决冲突 → 再重新生成**，比手工重写更可靠；
   重新生成的补丁会覆盖头部许可注释，须从旧补丁头部复制保留（见上方"授权说明"）。
3. 更新 `build/build.sh` 中的 `UPSTREAM_COMMIT` 与本文档基线记录。

4. 运行 `./build/build.sh` 验证补丁可干净应用、产物功能正常（重点回归：8125/8126 引导）。

## 注意事项

- `embed/auto.ipxe` 属于**配置资产**（非源码补丁），改动无需重新生成补丁，直接修改 `../embed/auto.ipxe` 后重新构建即可
- 补丁需保持 `git apply --check` 通过；补丁与基线提交强绑定，`UPSTREAM_COMMIT` 变更前务必走升级流程
- 修补补丁时应在源头补丁上原地修改（从构建缓存工作树重新生成），而非追加"修复补丁的补丁"；如需分层修复，发布前须并回源头补丁
