#!/bin/sh
# ============================================================================
# B860AV5.1-M2 / S905L3B (GXLX3) UWE5621DS WiFi 安装脚本（需同目录 DTB，可独立安装）
#
# 适用：Armbian 6.18.66-ophub 内核（已内置 UWE5621DS WiFi 驱动 uwe5621_bsp_sdio + sprdwl_ng）
# 前置：把本脚本与 DTB 文件放在同一目录
# 内容：1) 部署同目录的 DTB: /boot/dtb/amlogic/meson-gxl-s905l3sb-b860av51m2.dtb
#          （wifi@1 compatible = "sprd,unisoc-wifi"，内核内置驱动按此匹配 SDIO 卡）
#          并把 /boot/uEnv.txt 的 FDT= 指向它（自动备份原文件）
#       2) 清理旧的外编 WiFi 模块残留（若有）
#       3) 修复 NetworkManager 插件属主，清理旧 supplicant 配置，改为 NM/nmtui 管理
#       4) 创建开机服务 uwe5621-wifi.service：在 NetworkManager 之前加载驱动
#       5) 清理旧的 ARP 隔离 dispatcher（99-wlan-arp），设置标准多网卡 ARP 参数
#          （arp_filter=0 / arp_ignore=1 / arp_announce=2），避免 ARP flux
#       6) 安装双网卡策略路由（gxlx3-policy-routing.service）：源 IP 为 wlan0 的
#          回包固定从 wlan0 出，避免拔掉网线未被内核检测到时 WiFi 断网
# 脚本不预置任何 SSID/密码；运行后用 nmtui 或 nmcli 连接，由 NetworkManager 管理凭据。
# 用法（root）：sh install-wifi.sh
# ============================================================================
set -eu

DTB_NAME="meson-gxl-s905l3sb-b860av51m2.dtb"
DTB_REL="/dtb/amlogic/$DTB_NAME"
DTB_DIR="/boot/dtb/amlogic"
DTB_PATH="$DTB_DIR/$DTB_NAME"
UENV="/boot/uEnv.txt"
TS="$(date +%s)"

if [ "$(id -u)" != "0" ]; then
    echo "请用 root 运行：sudo sh $0" >&2
    exit 1
fi
if [ "$(uname -m)" != "aarch64" ]; then
    echo "需在 arm64 盒子上运行" >&2
    exit 1
fi

KREL="$(uname -r)"
BSP=""
WLAN=""
for m in uwe5621_bsp_sdio uwe5622_bsp_sdio; do
    if modinfo "$m" >/dev/null 2>&1; then BSP="$m"; break; fi
done
modinfo sprdwl_ng >/dev/null 2>&1 && WLAN="sprdwl_ng"
if [ -z "$BSP" ] || [ -z "$WLAN" ]; then
    echo "!! 当前内核 ($KREL) 未内置 UWE5621 WiFi 驱动模块（需要 uwe5621_bsp_sdio + sprdwl_ng）" >&2
    echo "   需要 Armbian 6.18.x-ophub 内核，请先升级内核后再运行本脚本。" >&2
    exit 1
fi
echo "内核: $KREL  驱动模块: $BSP + $WLAN"

# ---------- 0. 固件检查（ophub 镜像通常自带） ----------
for f in /lib/firmware/wcnmodem.bin /lib/firmware/uwe5622/wcnmodem.bin \
         /lib/firmware/uwe5621ds/wcnmodem.bin /lib/firmware/uwe5621ds/uwe5621ds/wcnmodem.bin; do
    if [ -s "$f" ]; then
        echo "固件已存在: $f"
        break
    fi
done
[ -s /lib/firmware/uwe5621ds/wifi_56630001_3ant.ini ] || \
    echo "警告: 缺少 /lib/firmware/uwe5621ds/wifi_56630001_3ant.ini（若 WiFi 起不来请检查固件目录）"

# ---------- 1. 部署 DTB 并指定 uEnv.txt 的 FDT ----------
mkdir -p "$DTB_DIR"
TMP_DTB="/tmp/$DTB_NAME.$$"
# 从脚本同目录读取 DTB 文件（需与脚本放在一起）
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DTB_SRC="$SCRIPT_DIR/$DTB_NAME"
if [ ! -f "$DTB_SRC" ]; then
    echo "错误: 未找到 DTB 文件 [ $DTB_SRC ]" >&2
    echo "请把 $DTB_NAME 与 $0 放在同一目录后重试。" >&2
    exit 1
fi
cp "$DTB_SRC" "$TMP_DTB"
if [ -f "$DTB_PATH" ] && cmp -s "$TMP_DTB" "$DTB_PATH"; then
    rm -f "$TMP_DTB"
    echo "DTB 已是最新：$DTB_PATH"
else
    [ -f "$DTB_PATH" ] && cp -a "$DTB_PATH" "$DTB_PATH.bak.$TS"
    cp "$TMP_DTB" "$DTB_PATH"
    chmod 0644 "$DTB_PATH"
    rm -f "$TMP_DTB"
    echo "已部署 DTB：$DTB_PATH"
fi
if [ -f "$UENV" ]; then
    CUR_FDT="$(grep -E '^FDT=' "$UENV" | head -1 | cut -d= -f2-)"
    if [ "$CUR_FDT" != "$DTB_REL" ]; then
        cp -a "$UENV" "$UENV.bak.$TS"
        if grep -q '^FDT=' "$UENV"; then
            sed -i "s|^FDT=.*|FDT=$DTB_REL|" "$UENV"
        else
            echo "FDT=$DTB_REL" >> "$UENV"
        fi
        echo "已修改 $UENV: FDT=$DTB_REL （原: ${CUR_FDT:-无}）"
    fi
else
    echo "警告: 未找到 $UENV，请手动确认引导配置的 FDT 指向 $DTB_REL"
fi
sync

# ---------- 2. 清理旧的外编模块残留（避免与内核内置驱动冲突） ----------
EXTRA="/lib/modules/$KREL/extra"
if [ -d "$EXTRA" ]; then
    for f in uwe5621ds_bsp_sdio.ko uwe5622_bsp_sdio.ko uwe5621_bsp_sdio.ko sprdwl_ng.ko; do
        if [ -f "$EXTRA/$f" ]; then
            mkdir -p "/root/uwe-backup-$TS"
            mv "$EXTRA/$f" "/root/uwe-backup-$TS/"
            echo "已移走旧外编模块: $EXTRA/$f"
        fi
    done
    depmod -a 2>/dev/null || true
fi

# ---------- 3. 修复 NetworkManager 插件属主 + 清理旧 supplicant 配置 ----------
for d in /usr/lib/*/NetworkManager/* /usr/lib/NetworkManager/*; do
    [ -e "$d" ] && chown -R root:root "$d" 2>/dev/null || true
done
rm -f /etc/NetworkManager/conf.d/99-wlan.conf
rm -f /etc/wpa_supplicant/wpa_supplicant-wlan0.conf /etc/udhcpc-wlan0.script
if [ -f /etc/NetworkManager/NetworkManager.conf ]; then
    sed -i 's/^managed=false/managed=true/' /etc/NetworkManager/NetworkManager.conf
fi

# ---------- 4. 驱动加载服务（排在 NetworkManager 之前） ----------
cat > /etc/systemd/system/uwe5621-wifi.service <<EOF
[Unit]
Description=Load UWE5621DS WiFi driver before NetworkManager
After=local-fs.target
Before=NetworkManager.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStartPre=/sbin/modprobe cfg80211
ExecStartPre=/sbin/modprobe $BSP
ExecStartPre=/bin/sleep 2
ExecStartPre=/sbin/modprobe $WLAN
ExecStartPre=/bin/sleep 3
ExecStartPre=/sbin/ip link set wlan0 up
ExecStart=/bin/true

[Install]
WantedBy=multi-user.target
EOF

# ---------- 5. 整理 ARP 参数（避免 ARP flux + 允许 wlan0 正常应答） ----------
# 99-wlan-arp 的 arp_filter=1 会使 wlan0 不应答路由器的 ARP 探测；
# 而 arp_announce=0 会引发 ARP flux：eth0 用 wlan0 的 IP 作 ARP 源，
# 路由器把 wlan0 的 IP 绑定到 eth0 的 MAC，拔掉网线后 WiFi 无法通信。
# 正确组合：arp_filter=0、arp_ignore=1、arp_announce=2（标准多网卡同网段配置）。
if [ -f /etc/NetworkManager/dispatcher.d/99-wlan-arp ]; then
    mv /etc/NetworkManager/dispatcher.d/99-wlan-arp "/root/99-wlan-arp.disabled.$TS"
    echo "已移走旧 ARP 隔离脚本 -> /root/99-wlan-arp.disabled.$TS"
fi
cat > /etc/sysctl.d/99-armbian-arp.conf <<'EOF'
# 双网卡同网段时避免 ARP flux：不得用非出口接口的 IP 作 ARP 源地址
net.ipv4.conf.all.arp_announce = 2
net.ipv4.conf.default.arp_announce = 2
net.ipv4.conf.eth0.arp_announce = 2
net.ipv4.conf.wlan0.arp_announce = 2
EOF
chmod 0644 /etc/sysctl.d/99-armbian-arp.conf
sysctl -p /etc/sysctl.d/99-armbian-arp.conf >/dev/null 2>&1 || true
sysctl -w net.ipv4.conf.wlan0.arp_filter=0 >/dev/null 2>&1 || true
sysctl -w net.ipv4.conf.wlan0.arp_ignore=1 >/dev/null 2>&1 || true

# ---------- 6. 双网卡策略路由（避免物理拔网线时 WiFi 断网） ----------
# 该板载 PHY 为 irq=POLL，物理拔线时内核可能检测不到 eth0 掉线，路由表仍保留
# eth0 的默认路由（metric 100）。此时从 wlan0 进来的 SSH 请求，回包会走已拔线的
# eth0 发出而全部丢失。用策略路由把每个接口的源 IP 流量锁死在对应接口上，
# 不依赖内核的拔线检测；IP 从接口实际地址动态读取，不写死网段。
mkdir -p /etc/iproute2
grep -qE '^101[[:space:]]+wlan0$' /etc/iproute2/rt_tables 2>/dev/null || echo '101 wlan0' >> /etc/iproute2/rt_tables
grep -qE '^102[[:space:]]+eth0$'  /etc/iproute2/rt_tables 2>/dev/null || echo '102 eth0'  >> /etc/iproute2/rt_tables

cat > /usr/local/sbin/gxlx3-policy-routing.sh <<'EOF'
#!/bin/sh
# 双网卡同网段策略路由：源 IP 属于 wlan0 / eth0 的流量各自固定从对应网卡出。
# 按接口实际 DHCP 地址与网关动态生成，适用于不同网段/不同地址的设备。
set -eu

clean_table() {
    tbl="$1"
    i=0
    while [ "$i" -lt 10 ]; do
        ip rule del table "$tbl" 2>/dev/null || break
        i=$((i + 1))
    done
    ip route flush table "$tbl" 2>/dev/null || true
}

# 等待 DHCP 完成（最多 30 秒）
i=0
while [ "$i" -lt 30 ]; do
    W_CIDR="$(ip -4 -o addr show dev wlan0 scope global 2>/dev/null | awk '{print $4; exit}')"
    E_CIDR="$(ip -4 -o addr show dev eth0  scope global 2>/dev/null | awk '{print $4; exit}')"
    if [ -n "$W_CIDR" ] || [ -n "$E_CIDR" ]; then break; fi
    sleep 1
    i=$((i + 1))
done

clean_table 101
clean_table 102

# 直连子网前缀必须从内核路由表取规范化网络地址（形如 <网段>/<掩码位数>）；
# 不能直接用 ip addr 输出带主机位的 CIDR（形如 <本机IP>/<掩码位数>，主机位非零会被
# 内核拒绝，导致策略表里缺少直连路由、同网段回包绕到默认网关而失联）。
if [ -n "${W_CIDR:-}" ]; then
    W_IP="${W_CIDR%/*}"
    W_SUBNET="$(ip -4 -o route show dev wlan0 proto kernel scope link 2>/dev/null | awk '{print $1; exit}')"
    W_GW="$(ip route show default dev wlan0 2>/dev/null | awk '/via/ {print $3; exit}')"
    if [ -n "$W_SUBNET" ]; then
        ip route add "$W_SUBNET" dev wlan0 src "$W_IP" table 101 2>/dev/null || true
    fi
    if [ -n "$W_GW" ]; then
        ip route add default via "$W_GW" dev wlan0 src "$W_IP" table 101 2>/dev/null || true
    fi
    ip rule add from "$W_IP/32" table 101 priority 101 2>/dev/null || true
fi
if [ -n "${E_CIDR:-}" ]; then
    E_IP="${E_CIDR%/*}"
    E_SUBNET="$(ip -4 -o route show dev eth0 proto kernel scope link 2>/dev/null | awk '{print $1; exit}')"
    E_GW="$(ip route show default dev eth0 2>/dev/null | awk '/via/ {print $3; exit}')"
    if [ -n "$E_SUBNET" ]; then
        ip route add "$E_SUBNET" dev eth0 src "$E_IP" table 102 2>/dev/null || true
    fi
    if [ -n "$E_GW" ]; then
        ip route add default via "$E_GW" dev eth0 src "$E_IP" table 102 2>/dev/null || true
    fi
    ip rule add from "$E_IP/32" table 102 priority 102 2>/dev/null || true
fi
EOF
chmod 0755 /usr/local/sbin/gxlx3-policy-routing.sh

cat > /etc/systemd/system/gxlx3-policy-routing.service <<'EOF'
[Unit]
Description=Policy routing for dual NIC same subnet (wlan0/eth0)
After=NetworkManager.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/gxlx3-policy-routing.sh

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable gxlx3-policy-routing.service >/dev/null 2>&1 || true
/usr/local/sbin/gxlx3-policy-routing.sh 2>/dev/null || true
echo "已安装双网卡策略路由服务 gxlx3-policy-routing.service"

systemctl daemon-reload
systemctl enable uwe5621-wifi.service >/dev/null

# ---------- 7. 立即生效或提示重启 ----------
WIFI_DT_OK=0
COMPAT="/proc/device-tree/soc/apb@d0000000/mmc@70000/wifi@1/compatible"
if [ -f "$COMPAT" ] && tr '\0' ' ' < "$COMPAT" | grep -q 'sprd,unisoc-wifi'; then
    WIFI_DT_OK=1
fi

if [ "$WIFI_DT_OK" = "1" ]; then
    echo "当前 DTB 已含 WiFi 配置，立即加载驱动..."
    modprobe cfg80211 2>/dev/null || true
    modprobe "$BSP" 2>/dev/null || true
    sleep 2
    modprobe "$WLAN" 2>/dev/null || true
    sleep 3
    ip link set wlan0 up 2>/dev/null || true
    if ! nmcli -t -f DEVICE,STATE device status 2>/dev/null | grep -q '^wlan0:connected'; then
        echo "重启 NetworkManager 以使其接管 wlan0（若当前通过 WiFi SSH 会短暂断开）..."
        systemctl restart NetworkManager 2>/dev/null || true
        sleep 6
    fi
else
    echo "当前内核使用的 DTB 不含 WiFi 配置（已部署新 DTB 并更新 uEnv.txt）"
    echo "请先执行 reboot 重启一次；开机时 uwe5621-wifi.service 会自动加载驱动"
fi

echo "=== 驱动服务 ==="
systemctl --no-pager --full status uwe5621-wifi.service 2>/dev/null | head -8 || true
echo "=== 网络设备 ==="
nmcli -t -f DEVICE,TYPE,STATE,CONNECTION device status 2>/dev/null || true
echo "=== wlan0 ==="
ip -br link show wlan0 2>/dev/null || echo "wlan0 尚未出现（重启后再检查）"
echo ""
echo "下一步：连接 WiFi（由 NetworkManager 管理连接配置与凭据）"
echo "  nmtui  ->  Activate a connection  ->  选择你的 WiFi  ->  输入密码"
echo "  或：nmcli --ask device wifi connect \"<SSID>\" ifname wlan0"
