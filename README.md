<img width="1280" height="1351" alt="image" src="https://github.com/user-attachments/assets/c2dac96b-2606-4ea6-bbe3-278ab4ecb532" /># B860AV5.1-M2（S905L3B / GXLX3）Armbian WiFi 与有线网安装说明

适用设备：中兴 B860AV5.1-M2（Amlogic S905L3B / S905L3SB，2GB 内存，内部 RMII PHY + UWE5621DS WiFi）
适用系统：Armbian，内核 **6.18.66-ophub**（aarch64；其它 6.18.x-ophub 内核只要内置驱动模块存在也可用）

---
## 最简安装说明
```bash
一、准备工具
S905短接神器
USB转有线网卡
二、镜像U盘配置
安装能U盘启动的安卓系统，使用Rufus工具将Armbian镜像写入空白U盘
将meson-gxl-s905l3sb-b860av51m2.dtb文件放入U盘路径dtb/amlogic/下
编辑U盘内的uEnv.txt文件，将其中的dtb配置项修改为meson-gxl-s905l3sb-b860av51m2.dtb
复制u-boot-s905x-s912.bin文件，将其重命名为uboot.ext后存入U盘
三、联网调试
将制作完成的U盘插入机顶盒，同时把USB转有线网卡接好网线后插入设备，用adb shell reboot update或开心电视助手V6触发U盘启动
登录路由器后台查询该机顶盒分配的IP地址，使用MobaXterm、FinalShell等SSH工具远程连接设备
四、驱动修复
将install-wifi.sh、install-eth0.sh、meson-gxl-s905l3sb-b860av51m2.dtb三个文件上传至设备任意目录，在该目录下依次执行以下命令：
sh ./install-wifi.sh 修复WiFi驱动
sh ./install-eth0.sh 修复有线网卡驱动
确认网络连接正常后，执行armbian-install命令将系统写入EMMC存储，按照提示填写对应参数：
Input ID 项填写0
SoC Name 项填写s905l3b
DTB Name 项填写meson-gxl-s905l3b-b860av51m2.dtb
UBOOT_OVERLOAD Name 项填写u-boot-s905x-s912.bin
MAINLINE_UBOOT 和 BOOTLOADER_IMG 两项无需填写，直接按回车键跳过即可。
```
---

## 文件清单

| 文件 | 说明 |
|---|---|
| `install-wifi.sh` | **WiFi 安装脚本**（需与 DTB 同目录，可独立安装） |
| `install-eth0.sh` | **有线网安装脚本**（需与 DTB 同目录，可独立安装） |
| `meson-gxl-s905l3sb-b860av51m2.dtb` | **配套设备树（必须与脚本放在一起）**，两个脚本共用这一份 |
| `meson-gxl-s905l3sb-b860av51m2.dts` | 设备树源码（用 `dtc -I dts -O dtb -o meson-gxl-s905l3sb-b860av51m2.dtb meson-gxl-s905l3sb-b860av51m2.dts` 可重新编译） |

> 另有 `install-emmc-boot.sh`（根目录随附）：仅作者自用，用于恢复被手动 `setenv` 改坏的原厂 U-Boot env，**不属于通用安装材料**，按本文档安装无需使用它。

两个安装脚本**互相独立**，可以只装其中一个，也可以都装（先装哪个都行；两者共用同一份 DTB，后运行的只会校验、不会覆盖）。

安装脚本的通用说明：
- 把脚本和 `meson-gxl-s905l3sb-b860av51m2.dtb` **放在同一目录**一起拷到盒子（例如都放 `/tmp/`），再用 root 执行 `sh /tmp/install-wifi.sh` 或 `sh /tmp/install-eth0.sh`。脚本会从自身所在目录读取 DTB；若找不到会明确提示。
- 脚本会自动：部署 DTB 到 `/boot/dtb/amlogic/meson-gxl-s905l3sb-b860av51m2.dtb`，并把 `/boot/uEnv.txt` 的 `FDT=` 指向它（原文件自动备份为 `*.bak.<时间戳>`）。
- 若当前内核运行的 DTB 还没生效（脚本会提示），执行一次 `reboot` 即可；重启后相关服务会自动完成初始化和加载。

---

## 一、WiFi 安装（`install-wifi.sh`）

前提：系统已是 Armbian 6.18.x-ophub，内核自带 `uwe5621_bsp_sdio`（或 `uwe5622_bsp_sdio`）与 `sprdwl_ng` 模块；ophub 镜像自带 WiFi 固件（`/lib/firmware/wcnmodem.bin`、`/lib/firmware/uwe5621ds/*.ini`）。

```bash
# 1. 把脚本和 DTB 一起传到盒子同一目录（IP 换成你的盒子地址）
scp install-wifi.sh meson-gxl-s905l3sb-b860av51m2.dtb root@<盒子IP>:/tmp/

# 2. SSH 登录盒子（root）后执行
sh /tmp/install-wifi.sh
```

- 若输出提示需要重启：执行 `reboot`，等盒子重启完再继续下一步。
- 重启后 `wlan0` 会自动出现（服务 `uwe5621-wifi.service` 在 NetworkManager 之前加载驱动）。
- 连接 WiFi：由 NetworkManager 接管，按系统默认机制保存连接配置与凭据（脚本本身不预置任何 SSID 或密码）。
  - `nmtui` → **Activate a connection** → 选择你的 WiFi → 输入密码
  - 或：`nmcli --ask device wifi connect "<SSID>" ifname wlan0`
- 验证：
  ```bash
  nmcli -t -f DEVICE,TYPE,STATE,CONNECTION device status   # wlan0 应出现，连上后为 connected
  ip -br addr show wlan0
  ```

脚本做了这些事：部署 DTB（`wifi@1` 的 compatible 为 `sprd,unisoc-wifi`，内核内置驱动按此匹配 SDIO 卡）；备份并移走 `extra/` 下旧的外编 WiFi 模块（若之前装过）；修复 NetworkManager 插件文件属主（否则 NM 会跳过 WiFi 插件，nmtui 看不到 WiFi）；清理旧的独立 supplicant 配置并让 NM 接管；创建开机服务 `uwe5621-wifi.service`；清理旧的 `99-wlan-arp` 脚本并设置标准 ARP 参数（`arp_filter=0`、`arp_ignore=1`、`arp_announce=2`，通过 `/etc/sysctl.d/99-armbian-arp.conf` 持久化），避免 `arp_filter=1` 使 wlan0 不应答探测，以及 `arp_announce=0` 引起的 ARP flux；安装双网卡策略路由脚本 `/usr/local/sbin/gxlx3-policy-routing.sh` 与开机服务 `gxlx3-policy-routing.service`，按接口实际地址动态把源 IP 属于 `wlan0` / `eth0` 的流量分别锁死在对应网卡，避免物理拔网线时 WiFi 回包误走已断开的 eth0（详见第五节）。策略表里的**直连子网前缀必须从内核路由表取规范化网络地址**（形如 `<网段>/<掩码位数>`，可从 `ip -4 -o route show dev <iface> proto kernel scope link` 获得），不能直接用 `ip addr` 输出带主机位的 CIDR（形如 `<本机IP>/<掩码位数>`）——后者主机位非零会被内核拒绝，导致同网段回包绕到默认网关而失联。

---

## 二、有线网安装（`install-eth0.sh`）

```bash
# 1. 把脚本和 DTB 一起传到盒子同一目录
scp install-eth0.sh meson-gxl-s905l3sb-b860av51m2.dtb root@<盒子IP>:/tmp/

# 2. SSH 登录盒子（root）后执行
sh /tmp/install-eth0.sh
```

- 若当前系统下已经有 `eth0`：脚本会**立即生效**（eth0 会 down/up 约 1 秒，SSH 走 WiFi 不受影响；若 SSH 走有线会短暂断开，重连即可）。
- 若提示当前没有 `eth0`（旧 DTB 下 eth0 被禁用）：执行一次 `reboot`；重启时开机服务 `gxlx3-eth-fix.service` 会在 NetworkManager 之前自动修复 eth0，随后 NM 自动通过 DHCP 获取地址。
- 验证：
  ```bash
  systemctl is-enabled gxlx3-eth-fix.service                 # enabled
  systemctl is-active  gxlx3-eth-fix.service                 # active (exited)
  systemctl is-active  gxlx3-eth-watchdog.service            # active (running)
  ip -br addr show eth0                                      # 应有 DHCP 地址
  ping -I eth0 -c 2 <网关IP>                                 # 应能通
  dmesg | grep -c 'Failed to reset the dma'                  # 期望 0
  ```

脚本做了这些事：部署 DTB 并设置 `/boot/uEnv.txt` 的 `FDT=`；安装 `/usr/local/sbin/gxlx3-eth-fix.py`、`/usr/local/sbin/gxlx3-eth-fix.sh` 和开机服务 `/etc/systemd/system/gxlx3-eth-fix.service`。该服务在开机时（NetworkManager 之前）等待 `eth0` 出现 → `ip link set eth0 down` → 用 `/dev/mem` 写入 ETH_PLL 寄存器 → `ip link set eth0 up`，之后由 NetworkManager 自动 DHCP。**不需要重编内核或驱动。** 同时安装拔线检测兜底 `gxlx3-eth-watchdog.service`（本板 PHY 感知不到物理拔线，详见第五节）：watchdog 定期从 `eth0` ping 网关，连续 2 次失败自动断开 `eth0` 释放假地址，插回网线后每 90 秒自动尝试重连，重连成功拿到 IP 后自动刷新双网卡策略路由（若已安装）。

---

## 三、armbian-install 安装到内部 eMMC 的选项

若要让系统脱离 U 盘、长期住在 eMMC 里，可在 U 盘系统下运行 `armbian-install`，选安装到内部存储（eMMC）。提示选项建议如下：

| 提示 | 选择 |
|---|---|
| 选择安装目标 | `eMMC` / 内部存储（对应 `mmcblk2`） |
| SoC 类型 | `s905l3b` |
| DTB | `meson-gxl-s905l3sb-b860av51m2`（本目录这份） |
| UBOOT_OVERLOAD | `u-boot-s905x-s912.bin` |
| MAINLINE_UBOOT / BOOTLOADER_IMG | 留空 |
| ID | `0`（若出现） |

> 注意：`armbian-install` 会**清空 eMMC**（原安卓系统会丢失），安装前务必备份重要数据。装完后断电上电即可从 eMMC 启动（机型原厂 `bootcmd` 已包含 eMMC 启动链，无需手动改 U-Boot env）。

---

## 四、手动部署 DTB（可选）

两个安装脚本会读取同目录的 DTB 并自动完成这一步；如需手动操作：

```bash
cp meson-gxl-s905l3sb-b860av51m2.dtb /boot/dtb/amlogic/
# 修改 /boot/uEnv.txt 中这一行为：
# FDT=/dtb/amlogic/meson-gxl-s905l3sb-b860av51m2.dtb
reboot
```

---

## 五、常见问题与解决方案（简要）

| 问题 | 原因 | 解决方案 |
|---|---|---|
| WiFi 不识别 / 搜不到 / 连不上 | 内核内置 UWE5621 驱动按设备树 `wifi@1` 的 `compatible = "sprd,unisoc-wifi"` 匹配 SDIO 卡，旧设备树里的 compatible 不被识别；之前的外编驱动方案本身未完成、且与外编 `.ko` 残留冲突；部分镜像 NetworkManager 插件属主不是 root，导致 nmtui 看不到 WiFi | 换用设备树 `wifi@1 = "sprd,unisoc-wifi"` + `sdio-pwrseq` 增加 1 秒上电延时；清理外编模块；修复 NM 插件属主；开机服务在 NM 之前加载 `uwe5621_bsp_sdio` + `sprdwl_ng`；用 nmtui 连接 |
| 有线 `eth0` 不能用：日志反复 `Failed to reset the dma`，随后每约 5 秒 `NETDEV WATCHDOG: transmit queue 0 timed out` → 复位死循环，无法 DHCP/收发 | 主线 6.18 的 `meson8b-dwmac` / `gxl-mdio-mux` 不初始化板载内部 PHY 的 ETH_PLL 模拟寄存器（`0xc883a000+0x44..0x88` 及 `PRG_ETH0 0xc8834540`），DMA 软复位位（`DMA_BUS_MODE.SWR`）永远读回 1 | 开机服务在 NetworkManager 之前执行：`eth0 down` → 写 ETH_PLL 寄存器（PLL 起振序列 `0x44/0x48/0x4c/0x50`、模拟偏置 `0x58/0x5c/0x60`、PHY 控制 `0x80=0x33010180`、`0x84=0x54047`、`0x88=0x220`、`PRG_ETH0=0x4be04`）→ `eth0 up`；之后 100Mbps/Full、DHCP 与收发正常，无 watchdog |
| eMMC（`mmc2` / `mmcblk2`）高速读失败 | 该板 8bit、HS200 或 24MHz 以上报 `unexpected status 0x800900`、`switch to bus width 4 failed` 或 `HW reset error -110`；根因是时钟上限而非位宽（20MHz 的 4bit 已验证稳定） | 设备树改为 4bit / 20MHz legacy（内核分频后实际 12MHz），实测 64MB×2 md5 一致、256MB 跳转读取正常、无 I/O 错误，约 5.5MB/s（原 1MHz 为 0.43MB/s）；eMMC 可作数据盘/系统盘，速度提升约 12 倍 |
| 拔掉网线后 WiFi 也断网、SSH 连不上 wlan0 的 IP | 双重原因：① `arp_announce=0` 引发 ARP flux，eth0 用 wlan0 的 IP 作 ARP 源地址，路由器把 wlan0 的 IP 绑定到 eth0 的 MAC；② 板载 PHY 为 `irq=POLL`，物理拔线时内核和 NetworkManager 都检测不到 eth0 掉线，eth0 的默认路由（metric 100）仍留在路由表里，导致从 wlan0 进来的请求回包误走已拔线的 eth0（非对称路由）。仅用 `nmcli con down` 模拟拔线会主动删路由，所以模拟能通、物理拔线仍断 | ① 设置标准 ARP 参数 `arp_filter=0`、`arp_ignore=1`、`arp_announce=2`（`/etc/sysctl.d/99-armbian-arp.conf` 持久化）；② 安装策略路由 `gxlx3-policy-routing.service`：按接口实际地址动态建表 101(wlan0)/102(eth0)，`ip rule add from <IP>/32 table <表>` 把两个源 IP 的回包各自锁死在对应网卡，不依赖拔线检测。**注意**：每个策略表必须同时包含直连子网路由（从 `ip route show dev <iface> proto kernel scope link` 取规范化前缀，形如 `<网段>/<掩码位数> dev wlan0 src <IP>`）和 `default via <网关> dev <iface>`；若误用 `ip addr` 输出带主机位的 CIDR（形如 `<本机IP>/<掩码位数>`）作前缀，内核会拒绝添加，同网段回包绕默认网关导致设备全网失联。**物理拔网线实测通过**，SSH 连 wlan0 的 IP 正常 |
| 拔掉网线后 `eth0` 仍显示 UP 并保留一个无法使用的「僵尸 IP」（登录横幅多显示一个地址、路由器列表被误导） | 板载 PHY（`irq=POLL`）感知不到物理拔线：拔线后 `carrier_changes` 不增加、内核仍认为链路 Up，NetworkManager 不释放 DHCP 地址（开机时拿到的地址一直挂着），发往该地址的包从 `eth0` 出去进黑洞 | 安装 `gxlx3-eth-watchdog.service`（随 `install-eth0.sh` 部署）：每 20 秒从 `eth0` ping 一次网关，连续 2 次失败判定为拔线，自动 `nmcli device disconnect eth0` 释放假地址；此后每 90 秒自动尝试重连，插回网线 DHCP 成功即恢复，并自动重跑策略路由适配新地址。日志在 `journalctl -t gxlx3-eth-watchdog`。拔线后约 40 秒内自动清理，也可手动 `nmcli device disconnect eth0` 立即释放。**为什么不用内核中断**：主线内核的 `meson-gxl.c` PHY 驱动支持链路中断（设备树给 PHY 节点加 `interrupts = <GIC_SPI 9 IRQ_TYPE_LEVEL_HIGH>` 即可让 `irq=POLL` 变 `irq=32`），且 GXL 系列原版芯片（如 Khadas VIM）实测有效；但本板 S905L3B（GXLX3）实测拔线时该中断计数始终为 0（中断线未接到此 silicon），且该 PHY 拔线后状态寄存器冻结（`mii-tool`/`ethtool` 直读寄存器也仍报 link ok），因此内核层无解，只能用用户态 watchdog 兜底 |
| 有线与 WiFi 同时开启时路由/ARP 干扰，或路由器设备列表里某条连接时有时无 | 两块网卡接同一路由器、同一网段时，部分家用路由器会把它们归为同一台设备，周期性重算在线列表，只在 DHCP 事件时临时登记，随后把其中一条（或两条）清掉；另外 `arp_filter=1` 会导致 wlan0 不应答路由器探测 | 有线默认路由 metric 100、WiFi metric 600（默认外网走有线，WiFi 作备份）；**不要**给 wlan0 设 `arp_filter=1`；给 eth0 固定 `cloned-mac-address` 避免随机 MAC 变化。**实测结论**：给两个连接设不同 DHCP 主机名、定时 ping 保活都只能延缓，无法让两条长期共存；若要求路由器列表稳定显示，只保留一条链路（停用另一块网卡），或让 WiFi 与有线分处不同网段 |

**实测验证要点**：系统可从 eMMC 启动；`wlan0` 与 `eth0` 均可正常获取 DHCP 地址并联网；策略路由 `gxlx3-policy-routing.service` 生效后，物理拔掉网线时 wlan0 的 SSH 与联网保持正常；拔线检测兜底 `gxlx3-eth-watchdog.service` 会在拔线后约 40 秒内自动断开 `eth0`、释放假地址，插回网线后自动重连恢复；`Failed to reset the dma` 与 `NETDEV WATCHDOG` 计数均为 0；开机时 eth 修复服务与 WiFi 驱动服务均在 NetworkManager 之前运行。部分路由器对同一设备双网卡同网段连接的列表刷新机制有限，可能出现某条连接在管理页面暂时不显示，但不影响实际网络通信。

---
ttl连线图
<img width="1280" height="1351" alt="image" src="https://github.com/user-attachments/assets/d3e59e80-ecf4-4d8c-a774-66d3bc8b385a" />

