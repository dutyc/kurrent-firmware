# 验证

[English](../en/verification.md) | [中文](verification.md)

验证分两层：仓库门禁（无需环境）与隔离的宿主侧冷启动验收（QEMU/OVMF + nvmet
TLS 目标）。

## 仓库门禁

`test/ci-gates.sh` 运行 CI 与本地共享的检查：

```bash
bash test/ci-gates.sh syntax     # 每个受跟踪脚本的 bash -n / sh -n
bash test/ci-gates.sh shellcheck # ShellCheck error 级
bash test/ci-gates.sh embed      # 每个内嵌载荷与其源一致
bash test/ci-gates.sh boot       # initramfs TLS 接线（tlshd 配置、kTLS 密码）
bash test/ci-gates.sh pcap       # pcap 流聚合测试
bash test/ci-gates.sh replay     # 补丁 0001..0012 对固定基线重放
bash test/ci-gates.sh build      # 完整构建 + dist/SHA256SUMS
```

单测编入固件测试镜像并在 QEMU/OVMF 下运行：

```bash
make -C .cache/ipxe-upstream/src bin-x86_64-efi/tests.efi
```

全量套件在串口报告 `all 11762 tests passed`（`tls13` 110、`tls13conn` 27、
`nvmetcp` 101，加基线索）。

## TPM 证明与 EK 指纹手测

`test/manual/ak/` 提供 QEMU/OVMF + swtpm 的 TPM 证明与 EK 指纹自测。先按
`test/manual/README.md` 构建内嵌 `test/manual/ak/ak-test.ipxe` 的固件并部署到
`diag/tmp/EFI/BOOT/BOOTX64.EFI`，然后运行：

```bash
bash test/manual/ak/run-qemu-ak.sh 1               # 首轮：akgen/akpub/ekpub/quote
bash test/manual/ak/run-qemu-ak.sh 2 --clean-nvram # 复用 AK 与 EK 指纹
bash test/manual/ak/run-qemu-ak.sh 2 --no-tpm      # 无 TPM：失败但不挂死
bash test/manual/ak/run-qemu-ak.sh 1 --ek-cert     # 正向：预置假测试 EK 证书
bash test/manual/ak/build-firmware.sh --rsa-ak       # 临时构建选择 RSA-2048 AK 分支
bash test/manual/ak/run-qemu-ak.sh 1 --rsa-ak       # RSA-2048 AK：ak-type=rsa2048 与 RSASSA quote
```

每轮结束后脚本自动调用 `test/manual/ak/verify-ak-quote.py` 校验串口日志：
- `ekpub` 输出的 `ek-public-fingerprint` 必须是 64 位小写 hex；
  `ek-cert-fingerprint` 存在时也必须是 64 位小写 hex。
- 无 TPM（`--no-tpm`）时 `akgen` / `akpub` / `ekpub` / `quote` 全部失败、脚本
  到达 `AK-TEST-DONE`（不挂死），指纹设置为空。
- 无 EK 证书时 `ekpub` 仍成功并省略证书指纹，上报与引导可继续；带 `--ek-cert`
  时（`swtpm_setup --create-ek-cert` 预置假测试 CA 证书）必须输出证书指纹。
  `verify-ak-quote.py` 单独复核时用 `--expect-ek-cert` / `--no-ek-cert`
  指定证书指纹预期。
- 带 `--rsa-ak` 时，校验脚本要求 `ak-type=rsa2048`，并用 RSASSA-PKCS1-v1_5
  验证 quote 签名（单独复核用 `--expect-ak-type ecc_p256|rsa2048`）。
  `build-firmware.sh --rsa-ak` 从补丁树临时构建并选择既有的 RSA-2048 AK
  分支，因为 swtpm 必须保持强制启用的 NIST P-256 曲线，无法通过配置档拒绝
  ECC 密钥创建。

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
`plaintext_markers=none`、`packets_to_4420=0`。

各发行版的历史验收记录（pcap、串口日志与验证说明）保留在
`docs/zh/archive/` 中。
