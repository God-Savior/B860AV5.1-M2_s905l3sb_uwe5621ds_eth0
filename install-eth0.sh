#!/bin/sh
# ============================================================================
# B860AV5.1-M2 / S905L3B (GXLX3) 板载有线 eth0 修复安装脚本（需同目录 DTB，可独立安装）
#
# 适用：Armbian 6.18.66-ophub 内核（需同目录 DTB 文件；DTB 含 eth0 节点启用配置）
# 前置：把本脚本与 DTB 文件放在同一目录
# 内容：1) 部署同目录的 DTB: /boot/dtb/amlogic/meson-gxl-s905l3sb-b860av51m2.dtb
#          并把 /boot/uEnv.txt 的 FDT= 指向它（自动备份原文件）
#       2) 安装 ETH_PLL 寄存器修复脚本 + 开机服务 gxlx3-eth-fix.service
#          （开机在 NetworkManager 之前执行：eth0 down -> 写寄存器 -> up）
#       3) 安装拔线检测兜底 gxlx3-eth-watchdog.service：本板 PHY 感知不到物理
#          拔线，拔线后 eth0 仍 UP 并保留僵尸 IP；watchdog 定期从 eth0 ping 网关，
#          连续失败自动断开释放假地址，插回网线后自动重连并刷新策略路由
# 用法（root）：sh install-eth0.sh
# 提示：对当前 eth0 立即生效时 eth0 会 down/up 约 1 秒；SSH 走 WiFi 不受影响。
#       若 SSH 走的是有线，请改用串口/本地终端执行，或接受短暂断线重连。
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
[ -e /dev/mem ] || echo "警告: /dev/mem 不存在，eth0 寄存器修复可能失败"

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

# ---------- 2. 安装寄存器修复脚本与开机服务 ----------
mkdir -p /usr/local/sbin
cat > /usr/local/sbin/gxlx3-eth-fix.py <<'GXLX3_PY_EOF'
#!/usr/bin/env python3
"""GXLX3 (S905L3B) 板载 RMII 内部 PHY 以太网 eth_pll 寄存器修复。

适用：中兴 B860AV5.1-M2（Amlogic S905L3B / GXLX3，Armbian 6.18 主线驱动）。
根因：主线 meson8b-dwmac / gxl-mdio-mux 不会像原厂 g12a-eth-dwmac 驱动那样
初始化 ETH_PLL 模拟寄存器（0xc883a000+0x44..0x88）。缺少该初始化时
DMA 软复位（DMA_BUS_MODE.SWR，0xc9411000 bit0）永远读回 1，
表现为 "Failed to reset the dma" + 每 5s "NETDEV WATCHDOG: transmit queue 0 timed out"。

用法：必须在 `ip link set eth0 down` 之后、`ip link set eth0 up` 之前运行。
本脚本只写寄存器（/dev/mem），不改网络配置。
"""
import mmap
import os
import struct
import sys
import time

ETH_PLL = 0xC883A000      # ETH_PLL / 模拟控制寄存器块
PRG_ETH0 = 0xC8834540     # HHI 以太网配置寄存器 (mc_val)
DEV_MEM = "/dev/mem"


def _write32(addr, val):
    fd = os.open(DEV_MEM, os.O_RDWR | os.O_SYNC)
    try:
        base = addr & ~0xFFF
        off = addr - base
        mem = mmap.mmap(fd, 0x1000, mmap.MAP_SHARED,
                        mmap.PROT_READ | mmap.PROT_WRITE, offset=base)
        try:
            mem[off:off + 4] = struct.pack("<I", val & 0xFFFFFFFF)
        finally:
            mem.close()
    finally:
        os.close(fd)


def _read32(addr):
    fd = os.open(DEV_MEM, os.O_RDONLY | os.O_SYNC)
    try:
        base = addr & ~0xFFF
        off = addr - base
        mem = mmap.mmap(fd, 0x1000, mmap.MAP_SHARED, mmap.PROT_READ,
                        offset=base)
        try:
            return struct.unpack("<I", mem[off:off + 4])[0]
        finally:
            mem.close()
    finally:
        os.close(fd)


def fix_eth_pll():
    p = ETH_PLL

    # 1) 复位到已知基值（与原厂驱动 dwmac_meson_cfg_pll 前的状态一致）
    _write32(p + 0x40, 0)
    _write32(p + 0x44, 0x001884A0)
    _write32(p + 0x48, 0x00001D42)
    _write32(p + 0x4C, 0x00000038)
    for off in (0x50, 0x54, 0x58, 0x5C, 0x60, 0x80, 0x84, 0x88):
        _write32(p + off, 0)

    # 2) PLL 起振序列：原厂 pll_val = <0x608200a0 0xea002000 0x150>/analog_version=1
    _write32(p + 0x44, 0x608200A0)
    _write32(p + 0x48, 0xEA002000)
    _write32(p + 0x4C, 0x00000150)
    _write32(p + 0x50, 0x00000000)
    _write32(p + 0x44, 0x708200A0)
    time.sleep(0.002)
    _write32(p + 0x44, 0x508200A0)
    _write32(p + 0x4C, 0x00000110)

    # 3) 模拟偏置（原厂 analog_val = <0x20200000 0xc002 0x23>）
    _write32(p + 0x58, 0x20200000)
    _write32(p + 0x5C, 0x0000C002)
    _write32(p + 0x60, 0x00000023)

    # 4) PHY 控制：CNTL0 / CNTL1 / CNTL2
    #    CNTL1=0x54047（MII_MODE=RMII|ST_MODE=3|PHYADD=8；GXLX3 上 bit8 置位=0x54147 会掉载波）
    _write32(p + 0x80, 0x33010180)
    v = 0x00054047
    _write32(p + 0x84, v | 0x100)
    _write32(p + 0x84, (v | 0x100) & ~0x40000)
    _write32(p + 0x84, v)
    #    CNTL2=0x220（GXLX3 内部 PHY 选择/时钟源；0x260 会掉载波）
    _write32(p + 0x88, 0x00000220)

    # 5) HHI 以太网配置（原厂 DTS mc_val=<0x4be04>）
    _write32(PRG_ETH0, 0x0004BE04)

    # 6) 短暂等待 PHY 状态稳定
    time.sleep(0.05)


def main():
    if os.geteuid() != 0:
        print("must run as root", file=sys.stderr)
        return 1
    if not os.path.exists(DEV_MEM):
        print("%s not found" % DEV_MEM, file=sys.stderr)
        return 1
    fix_eth_pll()
    print("eth_pll fixed: +0x44=0x%08x +0x48=0x%08x +0x4c=0x%08x +0x84=0x%08x "
          "+0x88=0x%08x PRG_ETH0=0x%08x" % (
              _read32(ETH_PLL + 0x44), _read32(ETH_PLL + 0x48),
              _read32(ETH_PLL + 0x4C), _read32(ETH_PLL + 0x84),
              _read32(ETH_PLL + 0x88), _read32(PRG_ETH0)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
GXLX3_PY_EOF
chmod 0755 /usr/local/sbin/gxlx3-eth-fix.py

cat > /usr/local/sbin/gxlx3-eth-fix.sh <<'GXLX3_SH_EOF'
#!/bin/sh
# 开机/手动修复 GXLX3 板载 eth0：等待网卡出现 -> down -> 写 eth_pll -> up
# 需要 root。用法：gxlx3-eth-fix.sh   （NetworkManager 会在 eth0 up 后自动 DHCP）
set -u
WAIT=${1:-300}
i=0
while [ ! -e /sys/class/net/eth0 ] && [ "$i" -lt "$WAIT" ]; do
    sleep 0.1
    i=$((i + 1))
done
if [ ! -e /sys/class/net/eth0 ]; then
    echo "eth0 not found, skip" >&2
    exit 0
fi
ip link set eth0 down
sleep 0.2
/usr/bin/python3 /usr/local/sbin/gxlx3-eth-fix.py
ip link set eth0 up
exit 0
GXLX3_SH_EOF
chmod 0755 /usr/local/sbin/gxlx3-eth-fix.sh

cat > /etc/systemd/system/gxlx3-eth-fix.service <<'GXLX3_SVC_EOF'
[Unit]
Description=GXLX3 onboard eth0 (RMII internal PHY) ETH_PLL register fix
Documentation=file:///usr/local/sbin/gxlx3-eth-fix.py
After=systemd-udevd.service systemd-modules-load.service local-fs.target
Before=NetworkManager.service network-pre.target
Wants=network-pre.target
ConditionPathExists=/dev/mem
ConditionPathExists=/usr/local/sbin/gxlx3-eth-fix.py

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh /usr/local/sbin/gxlx3-eth-fix.sh

[Install]
WantedBy=multi-user.target
GXLX3_SVC_EOF
chmod 0644 /etc/systemd/system/gxlx3-eth-fix.service

systemctl daemon-reload
systemctl enable gxlx3-eth-fix.service >/dev/null

# ---------- 3. 安装拔线检测兜底 watchdog ----------
# 本板 PHY（irq=POLL）感知不到物理拔线：拔线后 eth0 仍 UP 且保留 DHCP 地址，
# 表现为"僵尸 IP"。watchdog 定期从 eth0 ping 网关，连续 2 次失败自动断开；
# 断开后每 90s 尝试重连，插回网线自动恢复 DHCP 并刷新策略路由（若已安装）。
cat > /usr/local/sbin/gxlx3-eth-watchdog.sh <<'GXLX3_WD_EOF'
#!/bin/sh
# GXLX3 eth0 拔线假在线兜底 watchdog
# 背景：板载 PHY 为 irq=POLL 且链路状态寄存器感知不到物理拔线，拔掉网线后
#       eth0 仍显示 UP/LOWER_UP 并保留 DHCP 地址（僵尸 IP），误导路由器与监控。
# 逻辑：eth0 connected 时每 20s 从 eth0 ping 一次网关；连续 2 次失败判定为
#       拔线，nmcli disconnect 释放假地址；此后每 90s 尝试 reconnect（DHCP
#       成功即恢复），重连拿到 IP 后自动重跑策略路由（若已安装）。
set -u
LOG_TAG="gxlx3-eth-watchdog"
FAILS=0
LAST_IP=""

log() { logger -t "$LOG_TAG" "$1"; }

have_ip() { ip -4 addr show dev eth0 2>/dev/null | grep -q 'inet '; }

cur_ip() { ip -4 addr show dev eth0 2>/dev/null | awk '/inet /{print $2; exit}'; }

is_connected() { nmcli -t -f DEVICE,STATE device status 2>/dev/null | grep -q '^eth0:connected'; }

log "watchdog started"
while :; do
    if is_connected; then
        GW="$(ip route show default dev eth0 2>/dev/null | awk '/via/ {print $3; exit}')"
        if [ -n "$GW" ] && ping -I eth0 -c 1 -W 2 "$GW" >/dev/null 2>&1; then
            FAILS=0
        else
            FAILS=$((FAILS + 1))
            log "gateway ping via eth0 failed ($FAILS/2, gw=${GW:-none})"
            if [ "$FAILS" -ge 2 ]; then
                log "eth0 unreachable -> disconnect (releasing stale IP $(cur_ip 2>/dev/null || echo none))"
                nmcli device disconnect eth0 >/dev/null 2>&1 || true
                FAILS=0
            fi
        fi
        sleep 20
    else
        # 已断开：定期尝试重连（插回网线后 DHCP 成功即自动恢复）
        sleep 90
        log "eth0 down -> trying reconnect"
        nmcli device connect eth0 >/dev/null 2>&1 || true
        sleep 5
        if have_ip; then
            IP="$(cur_ip)"
            if [ "$IP" != "$LAST_IP" ]; then
                log "eth0 reconnected with $IP"
                LAST_IP="$IP"
            fi
            # 重连后按当前 IP 重跑策略路由（若已安装）
            if [ -x /usr/local/sbin/gxlx3-policy-routing.sh ]; then
                /usr/local/sbin/gxlx3-policy-routing.sh >/dev/null 2>&1 || true
            fi
        else
            LAST_IP=""
        fi
    fi
done
GXLX3_WD_EOF
chmod 0755 /usr/local/sbin/gxlx3-eth-watchdog.sh

cat > /etc/systemd/system/gxlx3-eth-watchdog.service <<'GXLX3_WD_SVC_EOF'
[Unit]
Description=GXLX3 eth0 cable-detect watchdog (PHY cannot sense unplug)
After=NetworkManager.service gxlx3-eth-fix.service
Wants=NetworkManager.service

[Service]
Type=simple
ExecStart=/bin/sh /usr/local/sbin/gxlx3-eth-watchdog.sh
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
GXLX3_WD_SVC_EOF
chmod 0644 /etc/systemd/system/gxlx3-eth-watchdog.service

systemctl daemon-reload
systemctl enable --now gxlx3-eth-watchdog.service >/dev/null

# ---------- 4. 立即生效或提示重启 ----------
if [ -e /sys/class/net/eth0 ]; then
    echo "检测到 eth0，立即应用（eth0 会 down/up 约 1 秒）..."
    systemctl restart gxlx3-eth-fix.service || true
    sleep 2
else
    echo "当前内核下没有 eth0（新 DTB 尚未生效，或系统非本机型）"
    echo "请执行 reboot 重启一次；开机时 gxlx3-eth-fix.service 会自动修复 eth0"
fi

echo "=== 服务状态 ==="
systemctl --no-pager --full status gxlx3-eth-fix.service 2>/dev/null | head -8 || true
systemctl is-enabled gxlx3-eth-watchdog.service 2>/dev/null && \
    echo "拔线检测兜底 gxlx3-eth-watchdog.service 已启用" || true
echo "=== eth0 ==="
ip -br addr show eth0 2>/dev/null || echo "eth0 尚未出现（重启后生效）"
echo "=== 检查 ==="
echo "Failed to reset the dma 次数: $(dmesg | grep -c 'Failed to reset the dma' || true)  (期望 0)"
echo "NETDEV WATCHDOG 次数:      $(dmesg | grep -c 'NETDEV WATCHDOG' || true)  (期望 0)"
echo "=== 路由 ==="
ip route 2>/dev/null | head -4 || true
echo ""
echo "安装完成。eth0 启动后由 NetworkManager 自动 DHCP；若 SSH 走有线断线，重连即可。"
