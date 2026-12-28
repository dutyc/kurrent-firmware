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

- SUSE dracut `95nvmf`：NBFT 消费逻辑
  （`nvme nbft show -o json` 解析、DHCP/静态判定、VLAN）
- open-iscsi `local-top/iscsi`（/usr/share/initramfs-tools/）：initramfs-tools
  集成形态（`iscsi_auto` 开关、`/run/net-*.conf` 写法、configure_networking）
- nvme-cli 上游 `nvmf-autoconnect/`：连接命令
  `nvme connect-all --nbft` 与 `nbft*` 接口命名生态

## 工作原理

内核启动参数 `nvmeof_auto`（对齐 `iscsi_auto`）启用自动消费：

1. 检测 ACPI 表 `/sys/firmware/acpi/tables/NBFT*`（内核已导出）
2. `nvme nbft show -H -o json` 解析（libnvme），逐 HFI 校验并生成管道分隔记录
   （`iface|mac|proto|family|vlan|ipaddr|prefix|netmask|gateway|dns0|dns1`）：
   MAC → 内核接口名（/sys/class/net 匹配）、DHCP/静态判定、VLAN、地址；
   适配层按分隔符读取字段，不执行 shell 求值。字段校验拒绝控制字符与非法
   数值；带非法 VLAN 的条目整条丢弃并使 `--entries` 返回非零，单个条目解析
   失败只跳过该条目并返回非零
3. 网络应用：`--target-adrfam` 汇总 NBCT `traddr` 与 NBFT HFI 的目标地址族；
   若同时存在 IPv4 与 IPv6 目标则报错并拒绝继续（单次引导只支持单一地址族），
   全部同族时只配置该族（避免单栈引导等待另一地址族）。DHCP 交
   `configure_networking`（dhcpcd/ipconfig）；静态手动应用：IPv6 使用前缀
   长度写入 `/run/net6-<iface>.conf`（`IPV6PROTO='none'`，不生成 IPv4 掩码），
   IPv4 写入 `/run/net-<iface>.conf`（`PROTO='none'`）
4. 应用 NBFT 静态网络配置时，链路、地址与网关路由任一步失败即返回非零并中止
   引导流程；IPv4 默认路由显式绑定目标接口。网络就绪判断限定在 NBFT 记录
   指定的引导接口（含按 MAC 延迟解析内核接口名）；只有不存在 NBFT 接口信息时
   才扫描其他非 loopback 接口
5. 连接 NVMe-oF 子系统：任一配置、解析或连接步骤失败即中止引导流程，
   不写入完成标记；检测固件注入的 NBCT 凭证表
   （`/sys/firmware/acpi/tables/NBCT*`，见 `patches/0009-nvmetcp-nbct-acpi-table.patch`）——逐表校验 ACPI
   签名、长度与计数，截断或长度不一致的表按失败处理，合法空表视为无会话；
   同一 `/sys/firmware/acpi/tables/NBCT*` 下的全部表均参与 `--target-adrfam`
   与连接。逐条 `nvme connect` 并附加 `--hostnqn`；DH-HMAC-CHAP 密钥写入权限
   0600 的临时 JSON 配置并通过 `--config` 传给 nvme-cli（不进入命令行参数与
   日志，连接后立即删除，仅随引导会话存活，避免内核侧二次 HTTP 取凭证；临时
   配置无法创建时该条目失败并使连接失败）；记录带 `tls_trsvcid` 时改为内核段
   传输加密：先把 `tls_psk`（hex）解码注入内核全局 `.nvme` keyring
   （`keyctl padd psk "NVMe0R01 <hostnqn> <subsysnqn>"`），再以 `--tls` 在 TLS
   端口重连；无 NBCT 表时回退 `nvme connect-all --nbft`
   （nvme-cli 2.5+；旧版自动降级 `connect-nbft`）。NBCT 固定宽度字段按首个 NUL
   截断并拒绝非打印 ASCII；`traddr` 须为合法 IPv4/IPv6 字面量（带 URI 方括号
   先归一化为裸地址；拒绝空白、控制字符、换行、zone id 与未指定地址），
   NQN/hostnqn、端口、VLAN、前缀与 TLS PSK 同样校验，数字字段拒绝前导零；
   端口/前缀不合法或 `keyctl link` 失败即跳过该条目并使连接失败；校验通过后
   以固定字符串匹配写入 `/etc/hosts` 供 tlshd 反查
6. 内核段 TLS 由共享运行时在同一个 `keyctl session` 中启动 tlshd 并执行
   `nvmeof-connect --connect`，使 tlshd 与 PSK 注入共享会话 keyring；tlshd、
   `keyctl` 或 `/etc/tlshd/config` 缺失时连接步骤失败闭合。dracut、mkinitcpio
   与 initramfs-tools 打包均拒绝缺少 tlshd/config、jq、ip、keyctl、nvme 或
   文件系统 NSS 模块/`nsswitch.conf` 的镜像

## 母盘安装（Debian/Ubuntu，initramfs-tools）

dracut 系（Fedora/AlmaLinux/openSUSE）由 `golden/shared/` 与对应发行版脚本生成
`95nvmeof` 后安装，不走本节命令。

```sh
# 1. 安装依赖
#    nvme-cli 连子系统；jq 解析 NBFT；keyutils 提供 keyctl（TLS-PSK 注入 .nvme keyring）；
#    ktls-utils 提供 tlshd（内核 TLS 握手 upcall，内核段 TLS 必需）；
#    hook 会连 /etc/tlshd/config、NSS 模块与 nsswitch.conf 一并装进 initramfs
#    （tlshd 缺该文件会立刻退出）；任一必需组件缺失时 hook 直接失败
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

# mock 驱动单测：NBCT 表校验与多表枚举、逐条 connect（带/不带密钥）、NBFT 回退、
# 坏条目跳过、字段 NUL 截断与校验、TLS 记录注入 PSK 并以 --tls 重连、
# IPv6 traddr 归一化、VLAN/jq 失败处理、keyctl link 失败与 --target-adrfam
bash ../test/test-nvmeof-connect.sh

# initramfs 适配层回归：dracut/mkinitcpio/initramfs-tools、失败闭合与嵌入校验
bash ../test/shared/test-golden-script-regressions.sh
bash ../test/archlinux/test-nvmeof-dhcp-iface.sh

# mock 解析测试（无 NBFT 表环境；mock 形态见 test/test-nvmeof-connect.sh）
PATH=<mock-bin>:$PATH NVMEOF_SYSFS_PATH=<mock-firmware> ./nvmeof-connect --entries
```

全链路验证（QEMU + nvmet + 装有本模块的 initramfs）见仓库验证记录。

说明：`nvmeof-connect` 用 POSIX sh 编写，dash/ash 与 bash 下语义一致。NBCT 是
固定宽度、NUL 填充的表：字段先校验为可打印 ASCII，再按首个 NUL 截断并拒绝
未终止字段，字段解析不依赖命令替换处理 NUL 的 shell 差异。RHEL 系无 dash，
dracut 钩子以 `bash` 调用；单测可用
`SHELL_UNDER_TEST=bash test/test-nvmeof-connect.sh` 覆盖验证。

## 上游纳入路径（种子退役条件）

- **主路径**：随 nvme-cli（linux-nvme）打包 initramfs 集成——仿 open-iscsi
  的打包形态（hooks/scripts 随应用包安装到 /usr/share/initramfs-tools/）。
  nvme-cli 上游已含用户态组件（nvmf-autoconnect：systemd units、
  65-persistent-net-nbft.rules），缺的正是 initramfs-tools 集成。
- **并行**：SUSE dracut 95nvmf NBFT 扩展上游化到 dracut-ng（覆盖 dracut 系
  发行版），本种子逻辑与其一致可交叉验证。
- **退役条件**：任一发行版官方包纳入后，薄适配层退役，核心脚本并入官方包。
