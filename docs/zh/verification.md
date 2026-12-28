# 验证

[English](../en/verification.md) | [中文](verification.md)

验证分两层：仓库门禁（无需环境）与隔离的宿主侧冷启动验收（QEMU/OVMF + nvmet TLS 目标）。

## 仓库门禁

```bash
bash test/ci-gates.sh layout     # test/ 与 golden/ 目录布局规则
bash test/ci-gates.sh syntax     # 每个受跟踪脚本的 bash -n / sh -n
bash test/ci-gates.sh shellcheck # ShellCheck warning 级，按 shebang 选择方言
bash test/ci-gates.sh embed      # 重新生成内嵌载荷并校验其源
bash test/ci-gates.sh regress    # 母盘、Secure Boot 与 initramfs 回归
bash test/ci-gates.sh boot       # initramfs TLS 接线（tlshd 配置、kTLS 密码）
bash test/ci-gates.sh pcap       # pcap 流聚合测试
bash test/ci-gates.sh replay     # 补丁 0001..0014 对固定基线重放
bash test/ci-gates.sh build      # 完整构建 + dist/SHA256SUMS
```

`embed` 门禁缺 GRUB EFI 或 Secure Boot 组件时失败；`GOLDEN_EMBED_ALLOW_MISSING_ASSETS=1`
仅跳过生成校验并输出警告。`regress` 的 Secure Boot 测试需要 `openssl`、`sbsigntool`
与 `python3`，覆盖双产物、manifest、控制器规则与负向用例。

单测编入固件测试镜像并在 QEMU/OVMF 下运行：

```bash
make -C .cache/ipxe-upstream/src bin-x86_64-efi/tests.efi
bash test/shared/run-fw-selftests.sh .cache/ipxe-upstream/src/bin-x86_64-efi/tests.efi
```

脚本等待串口自测摘要，缺少 `Starting x86_64 self-tests` 或 `OK: all <N> tests passed`
即失败；需要 `qemu-system-x86` 与 `ovmf`。CI 在完整构建后执行上述命令。

## 验证范围

隔离 IPv6-only 验证使用 QEMU/OVMF + swtpm、测试签名密钥与测试引导 CA、dnsmasq
（仅 RA / DHCPv6 option 59，无 DHCPv4）与测试 HTTPS 桩，覆盖 option 59 动态控制器
发现、`/boot/phase`、`/devices/report`、`/devices/challenge`、`/boot-vars`、Secure Boot
菜单、TPM quote/attestation 与 `q-*` 快照的 `:uristring` 编码。

8 个发行版均已通过真实控制面完成完整冷启动验收（7 个 Secure Boot + TPM，
Arch Linux 为非 Secure Boot）。端到端双栈部署（`192.168.80.0/24` 与
`fd00:80::/64`）使用动态控制器发现的签名 Secure Boot 固件，在 QEMU/OVMF
Secure Boot + swtpm 下完成 7 个发行版（Debian 12、Debian 13、Ubuntu 24.04、
Ubuntu 26.04、Fedora 44、AlmaLinux 10.2、openSUSE Leap 16.0）的 IPv6 引导至
`login:`，台账记录 TPM 证明状态 `proven` 与 PCR 基线。

尚未验证：不声明 IPv4 的 IPv6-only 控制面部署、Arch Linux 的 IPv6 部署矩阵、真机硬件。

## TPM 证明与 EK 指纹手测

`test/manual/ak/` 提供 QEMU/OVMF + swtpm 自测。按 `test/manual/README.md` 构建内嵌
`test/manual/ak/ak-test.ipxe` 的固件并部署到 `diag/tmp/EFI/BOOT/BOOTX64.EFI`，然后运行：

```bash
bash test/manual/ak/run-qemu-ak.sh 1               # 首轮：akgen/akpub/ekpub/quote
bash test/manual/ak/run-qemu-ak.sh 2 --clean-nvram # 复用 AK 与 EK 指纹
bash test/manual/ak/run-qemu-ak.sh 2 --no-tpm      # 无 TPM：失败但不挂死
bash test/manual/ak/run-qemu-ak.sh 1 --ek-cert     # 预置假测试 EK 证书
bash test/manual/ak/build-firmware.sh --rsa-ak     # 临时构建 RSA-2048 AK 分支
bash test/manual/ak/run-qemu-ak.sh 1 --rsa-ak      # RSA-2048 AK：ak-type=rsa2048 与 RSASSA quote
```

`verify-ak-quote.py` 校验指纹格式、无 TPM 时的失败行为、EK 证书有无与 RSA AK 分支的
quote 签名（单独复核用 `--expect-ek-cert` / `--no-ek-cert`、`--expect-ak-type`）。
`build-firmware.sh --rsa-ak` 临时构建既有的 RSA-2048 分支，因为 swtpm 强制启用
NIST P-256 曲线。

## 隔离冷启动验收

隔离桥不动生产 `br0/4421`：

```bash
sudo bash test/shared/fwtest-net.sh setup            # br-fwtest + tap0fw
sudo bash test/shared/fwtest-nvmet-tls.sh setup <raw> <subnqn> <hostnqn> <DHHC> \
      192.168.81.1 4422 3                            # tls1.3 / required
TRSVCID=4422 bash test/shared/fwtest-boot.sh --nqn <subnqn> \
     --secret '<DHHC-1:..>' --psk <hex> --serial diag/x.serial --pcap diag/x.pcap
python3 test/shared/pcap-flows.py diag/x.pcap --port 4422 --secret '<DHHC-1:..>' --psk <hex>
```

通过判据：串口出现 `login:`；目标 dmesg 出现两行
`nvmet: Created nvm controller … , TLS.`；抓包脚本报告 `ALL_TLS_HANDSHAKE`、
`plaintext_markers=none`、`packets_to_4420=0`、`unclassified_truncated=0`。
