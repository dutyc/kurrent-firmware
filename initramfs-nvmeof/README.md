# initramfs-nvmeof — NBFT/NBCT 消费模块（种子实现）

NBFT/NBCT（NVMe Boot Firmware Table / NVMe boot credentials table）消费模块。
`nvmeof-connect` 核心与 initramfs
框架无关；本目录提供 Debian/Ubuntu 的 initramfs-tools 集成，Fedora/AlmaLinux/
openSUSE 由 `golden/shared/golden-common.sh` 与各发行版脚本生成 dracut `95nvmeof`
模块，消费同一核心。
**种子定位**：实现仅供参考与上游提案，目标是由各发行版官方包自行纳入
（iBFT 先例：open-iscsi 包自带 `local-top/iscsi` + `iscsi_auto`，Debian/Ubuntu
同源继承，上游一处维护）。

## 组件结构

```
nvmeof-connect                    核心脚本（框架无关，POSIX sh）
nvmeof-runtime                    共享运行时（记录解析、网络应用、就绪等待、tlshd）
initramfs/hooks/nvmeof           initramfs-tools hook（打包依赖 + 模块）
initramfs/scripts/local-top/nvmeof  initramfs-tools local-top（框架适配 + 连接）
```

dracut 系不在本目录提供模块文件，`95nvmeof` 由 golden 脚本注入。

设计对齐：

- SUSE dracut `95nvmf`（thirdparty/dracut/modules.d/95nvmf/）：NBFT 消费逻辑
  （`nvme nbft show -o json` 解析、DHCP/静态判定、VLAN）
- open-iscsi `local-top/iscsi`（/usr/share/initramfs-tools/）：initramfs-tools
  集成形态（`iscsi_auto` 开关、`/run/net-*.conf` 写法、configure_networking）
- nvme-cli 上游 `nvmf-autoconnect/`（thirdparty/nvme-cli/）：连接命令
  `nvme connect-all --nbft` 与 `nbft*` 接口命名生态

## 工作原理

内核启动参数 `nvmeof_auto`（对齐 `iscsi_auto`）启用自动消费：

1. 检测 ACPI 表 `/sys/firmware/acpi/tables/NBFT*`（内核已导出）
2. `nvme nbft show -H -o json` 解析（libnvme），逐 HFI 校验并生成管道分隔记录
   （`iface|mac|proto|family|vlan|ipaddr|prefix|netmask|gateway|dns0|dns1`）：
   MAC → 内核接口名（/sys/class/net 匹配）、DHCP/静态判定、VLAN、地址；
   适配层按分隔符读取字段，不执行 shell 求值
3. 网络应用：`--target-adrfam` 汇总 NBCT `traddr` 与 NBFT HFI 的目标地址族；
   若同时存在 IPv4 与 IPv6 目标则报错并拒绝继续（单次引导只支持单一地址族），
   全部同族时只配置该族（避免单栈引导等待另一地址族）。DHCP 交
   `configure_networking`（dhcpcd/ipconfig）；静态手动应用：IPv6 使用前缀
   长度写入 `/run/net6-<iface>.conf`（`IPV6PROTO='none'`，不生成 IPv4 掩码），
   IPv4 写入 `/run/net-<iface>.conf`（`PROTO='none'`）
4. 连接 NVMe-oF 子系统：任一配置、解析或连接步骤失败即中止引导流程，
   不写入完成标记；检测固件注入的 NBCT 凭证表
   （`/sys/firmware/acpi/tables/NBCT*`，见 `patches/0009`）——存在则逐条
   `nvme connect` 并附加 `--dhchap-secret`/`--hostnqn`（密钥不落盘、仅随引导
   会话存活，避免内核侧二次 HTTP 取凭证）；记录带 `tls_trsvcid` 时改为内核段
   传输加密：先把 `tls_psk`（hex）解码注入内核全局 `.nvme` keyring（`keyctl
   padd psk "NVMe0R01 <hostnqn> <subsysnqn>"`），再以 `--tls` 在 TLS 端口重连
   （不再附 `--dhchap-secret`）；无 NBCT 表时回退 `nvme connect-all --nbft`
   （nvme-cli 2.5+；旧版自动降级 `connect-nbft`）。NBCT `traddr` 须为合法
   IPv4/IPv6 字面量（带 URI 方括号先归一化为裸地址；拒绝空白、控制字符、
   换行与 zone id）；端口与 TLS PSK 同样校验，校验通过后以固定字符串匹配写入
   `/etc/hosts` 供 tlshd 反查。

## 母盘安装（Debian/Ubuntu，initramfs-tools）

dracut 系（Fedora/AlmaLinux/openSUSE）由 `golden/shared/` 与对应发行版脚本生成
`95nvmeof` 后安装，不走本节命令。

```sh
# 1. 安装依赖
#    nvme-cli 连子系统；jq 解析 NBFT；keyutils 提供 keyctl（TLS-PSK 注入 .nvme keyring）；
#    ktls-utils 提供 tlshd（内核 TLS 握手 upcall，内核段 TLS 必需）；
#    hook 会连 /etc/tlshd/config 一并装进 initramfs（tlshd 缺该文件会立刻退出）
sudo apt install nvme-cli jq keyutils ktls-utils

# 2. 部署种子组件
sudo install -m 0755 nvmeof-connect /usr/local/sbin/
sudo install -Dm0644 nvmeof-runtime /usr/libexec/nvmeof-runtime
sudo install -m 0755 initramfs/hooks/nvmeof /usr/share/initramfs-tools/hooks/
sudo install -m 0755 initramfs/scripts/local-top/nvmeof \
    /usr/share/initramfs-tools/scripts/local-top/

# 3. GRUB 加启动参数（追加到 GRUB_CMDLINE_LINUX_DEFAULT）
#    ip=dhcp nvmeof_auto
#    静态场景：ip=<addr>::<gw>:<prefix>:<host>:<iface>:off
sudo update-grub && sudo update-initramfs -u
```

可选：`/etc/initramfs-tools/conf.d/nvme-cli` 写 `NO_NVMEOF_IN_INITRAMFS=yes`
可在打包时禁用（对齐 open-iscsi 的 `NO_ISCSI_IN_INITRAMFS`）。

## 测试

```sh
# 语法 + 辅助函数自检（无需 NBFT 表；NBCT 解析用合成表验证）
sh -n nvmeof-connect nvmeof-runtime initramfs/hooks/nvmeof initramfs/scripts/local-top/nvmeof
./nvmeof-connect --selftest

# mock 驱动单测：NBCT 逐条 connect（带/不带密钥）、NBFT 回退、坏条目跳过、
# TLS 记录注入 PSK 并以 --tls 重连、IPv6 traddr 归一化、字段校验与 --target-adrfam
bash ../test/test-nvmeof-connect.sh

# initramfs 适配层回归：dracut/mkinitcpio/initramfs-tools、失败闭合与嵌入校验
bash ../test/shared/test-golden-script-regressions.sh
bash ../test/archlinux/test-nvmeof-dhcp-iface.sh

# mock 解析测试（无 NBFT 表环境）
# 见 diag/tmp/nbft-test/bin/nvme 的 mock（SUSE 95nvmf 样例 JSON 形态）
PATH=<mock-bin>:$PATH NVMEOF_SYSFS_PATH=<mock-firmware> ./nvmeof-connect --entries
```

全链路验证（QEMU + nvmet + 装有本模块的 initramfs）见仓库验证记录。

说明：`nvmeof-connect` 用 POSIX sh 编写，dash/ash 与 bash 下语义一致。NBCT 是
固定宽度、NUL 填充的表，字段提取显式 `tr -d '\000'`（不再依赖命令替换在首个
NUL 处截断的 shell 语义——bash 4.4+ 会保留 NUL）。RHEL 系无 dash，dracut 钩子
以 `bash` 调用；单测可用 `SHELL_UNDER_TEST=bash test/test-nvmeof-connect.sh`
覆盖验证。

## 上游纳入路径（种子退役条件）

- **主路径**：随 nvme-cli（linux-nvme）打包 initramfs 集成——仿 open-iscsi
  的打包形态（hooks/scripts 随应用包安装到 /usr/share/initramfs-tools/）。
  nvme-cli 上游已含用户态组件（nvmf-autoconnect：systemd units、
  65-persistent-net-nbft.rules），缺的正是 initramfs-tools 集成。
- **并行**：SUSE dracut 95nvmf NBFT 扩展上游化到 dracut-ng（覆盖 dracut 系
  发行版），本种子逻辑与其一致可交叉验证。
- **退役条件**：任一发行版官方包纳入后，薄适配层退役，核心脚本并入官方包。
