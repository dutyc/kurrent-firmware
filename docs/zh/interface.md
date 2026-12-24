# 固件接口契约

[English](../en/interface.md) | [中文](interface.md)

本页是固件与 Kurrent 控制面之间的唯一契约：列出固件发送与消费的内容。
实现细节在补丁链与归档中。

## 引导链

默认固件（`embed/auto.ipxe`）先执行有界地址族初始化，再按优先级选择引导来源：

```
ifconf -c ipv6 --timeout 2000 → ifconf -c dhcp --timeout 3500 → ifopen
next-server → chain tftp://${next-server}/boot.ipxe
DHCPv6 option 59 → chain ${netX.dhcpv6/filename}
```

`--timeout` 单位为毫秒；缺失的地址族在超时后继续，双栈环境仍会配置 IPv4 与
IPv6。`next-server` 由 DHCP 提供，同机部署时即控制面地址；`next-server` 不存在
时使用 DHCPv6 option 59 下发的绝对 URL；两者都不存在时打印 IPv4、IPv6 地址与
option 59 状态后失败，不静默回落。`boot.ipxe` 之后的一切由控制面下发，固件
不内嵌业务脚本。

Secure Boot 固件（`embed/secureboot/`）：`auto.ipxe` 使用同一有界初始化，随后
链接内嵌的 `sb-boot.ipxe.cfg`（平台密钥注册门 + TPM 证明流程）与
`sb-menu.ipxe`（NVMe-oF 系统引导、shell、重启、退出）。固定
`CONTROLLER_IP` 时不依赖 `next-server`；未指定固定控制面且无 `next-server`
（例如纯 IPv6 环境）时明确失败并输出诊断。

## 控制面端点

以下端点均匿名并限速，对注册只读（注册只在窗口期经 `/devices/report` 发生）。

| 端点 | 请求 | 响应 |
|---|---|---|
| `GET /boot/phase` | — | 部署注册窗口开启时返回运行 `sbenroll` 的 `#!ipxe` 体；否则空体 |
| `GET /devices/enroll-report` | `mac`、`result` | `sbenroll` 之后消费 |
| `GET /devices/report` | 见下 | 空 `#!ipxe` 体 |
| `GET /devices/challenge` | `mac` | `#!ipxe` 体 `set nonce <64 hex>` |
| `GET /boot-vars` | 见下 | 设置引导变量的 `#!ipxe` 体（`?format=json` 返回 JSON） |

### `GET /devices/report`

固件设备上报（补丁 0004 + TPM 身份）：

```
mac, uuid, manufacturer, product, serial, cpumodel,
mem-total, mem-type, mem-speed, chip, busid,
ak_public, ak_name, ak_type, sb,
ek_public_fingerprint, ek_cert_fingerprint
```

`mem-total` / `mem-type` / `mem-speed` 来自 SMBIOS type 17；`chip` 是 PCI 网卡
设备名（`${net0/chip}`）。`ak_public` / `ak_name` / `ak_type` 是 TPM 证明密钥
身份，`sb` 是 EFI Secure Boot 状态（`1`/`0`）。

`ek_public_fingerprint` 是 EK 公钥 SubjectPublicKeyInfo DER 的 SHA-256（64 位
小写 hex），为身份必填参数：控制面在首次认领时用它固定 `tpm_fingerprint`。
`ek_cert_fingerprint` 是 TPM NV 中 EK 证书 DER 的 SHA-256（64 位小写 hex），
为可选参数；TPM 不含 EK 证书或读取失败时固件省略该参数。可选参数缺失时固件
不发送空值或字面量。

### `GET /boot-vars`

```
mac, hostname, nonce, attestation
```

`attestation` 是 URL 编码的 v2 证明信封 JSON，字段为 `version`（固定 `2`）、
`ak.type` / `ak.public`、`signature.alg` / `signature.value`、`quote` 与
`pcr.bank` / `pcr.selection`。`pcr.bank` 固定 `sha256`，`pcr.selection` 固定
`[0,2,4,7]`；`signature.alg` 由 `ak.type` 决定：`ecc_p256` 对应
`ecdsa-sha256-p256`，`rsa2048` 对应 `rsassa-pkcs1v15-sha256-2048`。

识别链为 `mac → 设备台账 → 绑定 worker`；`hostname` 仅作回退查找，不作为数据面
身份。凭据变量只在所发 nonce 的 TPM quote 验签通过后下发；未验签时只返回菜单
变量。

响应体设置的变量：

| 变量 | 含义 |
|---|---|
| `disk-nqn` | 默认盘的完整 NVMe 子系统 NQN |
| `base-iqn` | 由盘 IQN 派生的 iSCSI base 前缀（供 `initiator-iqn`） |
| `storager-ip` | 存储节点数据面地址（裸 IPv4/IPv6） |
| `data-plane-adrfam` | 数据面地址族（`ipv4` / `ipv6`；缺省按 `ipv4`） |
| `storager-uri-host` | URI 主机字段：IPv4 原样，IPv6 带方括号 |
| `iscsi-sep` | iSCSI root 连接符（stgt 为 `:::1:`，LIO 为 `::::`）；仅 nvmet 之外的后端 |
| `hostnqn` | 固件连接的 host NQN 覆盖值 |
| `nvmeof-secret` | DH-HMAC-CHAP 密钥（`DHHC-1:…`） |
| `nvmeof-tls-psk` | TLS 1.3 PSK（64 hex），由认证密钥派生 |
| `nvmeof-tls-port` | NVMe/TCP TLS 数据面端口 |
| `os`、`os-version` | 菜单默认系统标签 |
| `menu-default`、`menu-timeout` | 菜单行为 |

## TPM 证明与 EK 指纹

固件在 TPM 内创建证明密钥（`TPM2_CreatePrimary`，属性 `restricted | sign`，
持久化句柄 `0x81000001`；优先 ECC P-256，回退 RSA-2048）。无软件回退：没有
TPM 时命令以 `-ENODEV` / `-ENOENT` 失败。

EK 公钥优先从标准持久 EK 句柄 `0x81010001` / `0x81010002` 读取并校验 EK
属性；不可用时在 `TPM_RH_ENDORSEMENT` 下按 TCG 标准 EK 模板执行
`TPM2_CreatePrimary`（ECC P-256 优先，RSA-2048 回退，标准 authPolicy），读取
`outPublic` 后立即 `TPM2_FlushContext`，不持久化 EK。`ekpub` 计算
SHA-256(SPKI DER) 得到 `ek-public-fingerprint`（32 字节，hexraw 输出 64 位
小写 hex）。可选地从 NV 索引（RSA `0x01c00002` / ECC `0x01c0000a`）分块读取
EK 证书并边读边计算 SHA-256(DER)，得到 `ek-cert-fingerprint`；读取失败只省略
证书指纹，不阻断启动。

| 命令 | 结果 |
|---|---|
| `akgen` | 创建或报告已有密钥 |
| `akpub` | 导出 `ak-public`、`ak-name`、`ak-type`、`sb` |
| `ekpub` | 导出 `ek-public-fingerprint` 与（可取时）`ek-cert-fingerprint`；无 TPM 或 EK 采集失败返回非零，不做软件回退 |
| `quote <nonce>` | 对 PCR 0/2/4/7 执行一次 `TPM2_Quote`，导出 `quote` 与 `quote-sig` |
| `nvclear` | 清除非易失存储中的 `server-fingerprint` 与 `trust` |

六个证明设置（`ak-public`、`ak-name`、`ak-type`、`sb`、`quote`、`quote-sig`）
以 DHCP 标签 0x60-0x65 暴露，`ek-public-fingerprint` / `ek-cert-fingerprint`
使用标签 0x67 / 0x68，均仅本次引导有效；`sbenroll` 以标签 0x66 发布
`sbenroll-result`。`ekpub` 失败不影响 `akgen` / `akpub` / `quote`；引导脚本在
`akpub` 后执行 `ekpub`，失败继续引导。

## NVMe-oF 连接

URI 形态：

```
nvme://<storager-uri-host>:<trsvcid>/<nqn>[?secret=<DHHC-1 key>][&tls_psk=<hex>][&tls_trsvcid=<port>]
```

`data-plane-adrfam` 为 `ipv6` 时，控制面把 `storager-uri-host` 设为带方括号的
IPv6 地址；固件在建立 socket/TLS 连接和写入 NBCT `traddr` 前去掉方括号，内核
`nvme connect -a` 与 initramfs `/etc/hosts` 均使用裸 IPv6 地址。菜单脚本缺省
`data-plane-adrfam=ipv4`、`storager-uri-host=${storager-ip}`，仅 IPv4 目标设置
`netX/gateway ${storager-ip}`；IPv6 目标使用 RA/DHCPv6 路由。

当 URI 端口等于 `tls_trsvcid` 时，固件对该连接执行 TLS 1.3 PSK 握手（身份
`NVMe0R01 <hostnqn> <subsysnqn>`）；否则为明文连接，仅用于本地测试目标。
生产使用单一 TLS 端口；端口或密钥缺失时控制面不下发引导变量，无明文回退。

## NBCT 凭据接力

认证引导时，固件安装一张内存中的 ACPI 表，签名 `NBCT`，按会话携带
`traddr` / `trsvcid` / `nqn` / `hostnqn` / `secret` / `tls_trsvcid` / `tls_psk`。
`traddr` 以裸 IPv4/IPv6 地址保存。initramfs 种子模块（`initramfs-nvmeof/nvmeof-connect`）
读取该表，以 `nvme connect --dhchap-secret` 或 `--tls` 重连，并按目标地址族只配置
IPv4 或 IPv6（静态 IPv6 记录使用前缀长度，不生成 IPv4 掩码），内核段不再二次从
网络取凭据。
