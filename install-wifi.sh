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
#       5) 创建 ARP 隔离 dispatcher（wlan0 与 eth0 同网段时避免 ARP 冲突）
# 不保存任何 WiFi 名称/密码，脚本运行后用 nmtui 交互式连接。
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

# ---------- 5. ARP 隔离 dispatcher（wlan0 与 eth0 同网段时避免 ARP 冲突） ----------
mkdir -p /etc/NetworkManager/dispatcher.d
cat > /etc/NetworkManager/dispatcher.d/99-wlan-arp <<'EOF'
#!/bin/sh
if [ "$1" = "wlan0" ] && [ "$2" = "up" ]; then
    sysctl -w net.ipv4.conf.wlan0.arp_filter=1 >/dev/null 2>&1
    sysctl -w net.ipv4.conf.wlan0.arp_announce=2 >/dev/null 2>&1
    sysctl -w net.ipv4.conf.wlan0.arp_ignore=1 >/dev/null 2>&1
fi
exit 0
EOF
chmod 755 /etc/NetworkManager/dispatcher.d/99-wlan-arp
chown root:root /etc/NetworkManager/dispatcher.d/99-wlan-arp

systemctl daemon-reload
systemctl enable uwe5621-wifi.service >/dev/null

# ---------- 6. 立即生效或提示重启 ----------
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
echo "下一步：连接 WiFi（交互式输入密码，脚本不保存任何 WiFi 配置）"
echo "  nmtui  ->  Activate a connection  ->  选择你的 WiFi  ->  输入密码"
echo "  或：nmcli --ask device wifi connect \"<SSID>\" ifname wlan0"
