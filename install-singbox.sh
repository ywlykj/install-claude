#!/bin/sh
# sing-box 一键安装：AnyTLS+Reality 与 VLESS+Vision+Reality
# 兼容 Debian / Ubuntu / Alpine
# 用法: bash install-singbox.sh [节点名称] [anytls端口] [vless端口]
# 例:   bash install-singbox.sh 日本aws
#       bash install-singbox.sh 日本aws 63537 63538

set -e

SNI="www.amd.com"
NODE_NAME="${1:-$(hostname)}"
ANYTLS_PORT="${2:-63537}"
VLESS_PORT="${3:-63538}"

# 端口校验
for p in "$ANYTLS_PORT" "$VLESS_PORT"; do
    case "$p" in
        ''|*[!0-9]*) printf '\033[31m端口必须是数字: %s\033[0m\n' "$p"; exit 1 ;;
    esac
    if [ "$p" -lt 1 ] || [ "$p" -gt 65535 ]; then
        printf '\033[31m端口超出范围(1-65535): %s\033[0m\n' "$p"; exit 1
    fi
done
[ "$ANYTLS_PORT" != "$VLESS_PORT" ] || { printf '\033[31manytls 和 vless 端口不能相同\033[0m\n'; exit 1; }
CONF_DIR="/etc/sing-box"
CONF="$CONF_DIR/config.json"
MIN_VER="1.12.0"   # anytls 需要 sing-box 1.12 及以上

red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
step()  { printf '\033[36m==> %s\033[0m\n' "$*"; }

[ "$(id -u)" -eq 0 ] || { red "请用 root 运行"; exit 1; }

# ---------- 识别系统 ----------
if [ -f /etc/alpine-release ]; then
    OS=alpine
elif [ -f /etc/debian_version ]; then
    OS=debian
else
    red "不支持的系统，仅支持 Debian/Ubuntu/Alpine"; exit 1
fi
green "系统: $OS"

# ---------- 内存检查 ----------
MEM_MB=$(awk '/^MemTotal/{print int($2/1024)}' /proc/meminfo)
SWAP_MB=$(awk '/^SwapTotal/{print int($2/1024)}' /proc/meminfo)
# 容器里 /proc/meminfo 显示的是宿主机内存，真实上限要看 cgroup
CG_MAX=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || cat /sys/fs/cgroup/memory/memory.limit_in_bytes 2>/dev/null || echo max)
case "$CG_MAX" in
    ''|max) ;;
    *) CG_MB=$((CG_MAX / 1024 / 1024)); [ "$CG_MB" -lt "$MEM_MB" ] && MEM_MB=$CG_MB ;;
esac
IN_CONTAINER=0
if [ -f /run/.containerenv ] || [ -f /.dockerenv ] || [ -d /proc/vz ] \
    || tr '\0' '\n' < /proc/1/environ 2>/dev/null | grep -q '^container='; then
    IN_CONTAINER=1
fi
green "可用内存上限: ${MEM_MB}MB  Swap: ${SWAP_MB}MB  容器: $IN_CONTAINER"

# 小内存且无 swap 时尝试添加 256MB swap，防止内存耗尽把 sshd 杀掉
add_swap() {
    if [ "$IN_CONTAINER" = 1 ]; then echo "容器环境，跳过 swap"; return 0; fi
    [ "$MEM_MB" -lt 512 ] || return 0
    [ "$SWAP_MB" -eq 0 ] || return 0
    FREE_MB=$(df -Pm / | awk 'NR==2{print $4}')
    if [ "${FREE_MB:-0}" -lt 1024 ]; then
        red "磁盘剩余不足 1GB，跳过添加 swap"; return 0
    fi
    step "内存较小，尝试添加 256MB swap"
    if dd if=/dev/zero of=/swapfile_sb bs=1M count=256 >/dev/null 2>&1 \
        && chmod 600 /swapfile_sb \
        && mkswap /swapfile_sb >/dev/null 2>&1 \
        && swapon /swapfile_sb >/dev/null 2>&1; then
        grep -q '/swapfile_sb' /etc/fstab || echo '/swapfile_sb none swap sw 0 0' >> /etc/fstab
        if [ "$OS" = alpine ]; then rc-update add swap boot >/dev/null 2>&1 || true; fi
        green "swap 已启用"
    else
        swapoff /swapfile_sb >/dev/null 2>&1 || true
        rm -f /swapfile_sb
        red "当前环境不支持 swap（LXC/OpenVZ 常见），跳过"
    fi
}
add_swap

# ---------- 安装依赖 ----------
step "安装依赖"
if [ "$OS" = alpine ]; then
    apk update
    apk add --no-cache curl tar ca-certificates openrc coreutils
else
    apt-get update -y
    apt-get install -y curl tar ca-certificates
fi

# ---------- 工具函数 ----------
# 获取 sing-box 版本号（带超时，防止卡死）
sb_ver() {
    timeout 30 "$1" version 2>/dev/null | head -n1 | awk '{print $3}'
}

# 比较版本 $1 >= $2（只比较主版本和次版本）
ver_ge() {
    a1=$(echo "$1" | cut -d. -f1); a2=$(echo "$1" | cut -d. -f2)
    b1=$(echo "$2" | cut -d. -f1); b2=$(echo "$2" | cut -d. -f2)
    a1=${a1:-0}; a2=${a2:-0}; b1=${b1:-0}; b2=${b2:-0}
    [ "$a1" -gt "$b1" ] && return 0
    [ "$a1" -eq "$b1" ] && [ "$a2" -ge "$b2" ] && return 0
    return 1
}

# 从 GitHub 下载（放磁盘目录，不放可能是内存盘的 /tmp）
download_singbox() {
    case "$(uname -m)" in
        x86_64|amd64) ARCH=amd64 ;;
        aarch64|arm64) ARCH=arm64 ;;
        armv7*) ARCH=armv7 ;;
        i386|i686) ARCH=386 ;;
        *) red "不支持的架构: $(uname -m)"; exit 1 ;;
    esac
    step "获取 sing-box 最新版本号"
    VER=$(curl -fsSL --max-time 20 https://api.github.com/repos/SagerNet/sing-box/releases/latest \
        | grep '"tag_name"' | head -n1 | sed -E 's/.*"v([^"]+)".*/\1/')
    [ -n "$VER" ] || { red "获取 sing-box 最新版本失败"; exit 1; }

    PKG="sing-box-${VER}-linux-${ARCH}"
    WORK="/root/sb-install.$$"
    rm -rf "$WORK"; mkdir -p "$WORK"

    step "下载 sing-box v$VER ($ARCH)"
    curl -fL --retry 3 --connect-timeout 15 -o "$WORK/sb.tar.gz" \
        "https://github.com/SagerNet/sing-box/releases/download/v${VER}/${PKG}.tar.gz"

    step "解压（只解出主程序）"
    tar -xzf "$WORK/sb.tar.gz" -C "$WORK" "${PKG}/sing-box"
    rm -f "$WORK/sb.tar.gz"
    install -m 755 "$WORK/${PKG}/sing-box" /usr/local/bin/sing-box
    rm -rf "$WORK"
    SB=/usr/local/bin/sing-box
}

# ---------- 安装 sing-box ----------
SB=""
if [ "$OS" = alpine ]; then
    # 清理之前中断安装留下的残缺二进制，避免 PATH 里先找到它
    if [ -e /usr/local/bin/sing-box ] && ! timeout 10 /usr/local/bin/sing-box version >/dev/null 2>&1; then
        rm -f /usr/local/bin/sing-box
    fi
    step "尝试用 apk 安装 sing-box（Alpine 社区源）"
    if apk add --no-cache sing-box; then
        SB=/usr/bin/sing-box
        [ -x "$SB" ] || SB=$(command -v sing-box || true)
        V=$(sb_ver "$SB")
        if [ -n "$V" ] && ver_ge "$V" "$MIN_VER"; then
            green "apk 安装成功: v$V"
        else
            red "apk 版本 ${V:-未知} 不支持 anytls，改为从 GitHub 下载"
            apk del sing-box >/dev/null 2>&1 || true
            SB=""
        fi
    fi
    [ -n "$SB" ] || download_singbox

    step "写入 OpenRC 服务"
    if [ -x /sbin/supervise-daemon ] || command -v supervise-daemon >/dev/null 2>&1; then
        SUP_LINES='supervisor=supervise-daemon'
    else
        SUP_LINES='command_background=true
pidfile="/run/sing-box.pid"'
    fi
    cat > /etc/init.d/sing-box <<EOF
#!/sbin/openrc-run
name="sing-box"
description="sing-box service"
$SUP_LINES
command="$SB"
command_args="run -c $CONF"
output_log="/var/log/sing-box.log"
error_log="/var/log/sing-box.log"
depend() {
    need net
    after firewall
}
EOF
    chmod +x /etc/init.d/sing-box
else
    step "使用官方脚本安装 sing-box"
    curl -fsSL https://sing-box.app/install.sh | sh
    SB=$(command -v sing-box || echo /usr/bin/sing-box)
fi

step "检测 sing-box 能否正常运行"
VER_NOW=$(sb_ver "$SB")
[ -n "$VER_NOW" ] || { red "sing-box 无法运行（可能内存不足），请执行 free -m 查看"; exit 1; }
green "sing-box v$VER_NOW ($SB)"
ver_ge "$VER_NOW" "$MIN_VER" || { red "sing-box 版本过旧，不支持 anytls"; exit 1; }

# ---------- 随机生成参数 ----------
step "生成密钥 / short_id / UUID / 密码"
KEYS=$(timeout 30 "$SB" generate reality-keypair)
PRIVATE_KEY=$(echo "$KEYS" | awk '/PrivateKey/{print $2}')
PUBLIC_KEY=$(echo "$KEYS" | awk '/PublicKey/{print $2}')
SHORT_ID=$(timeout 30 "$SB" generate rand --hex 8)
UUID=$(timeout 30 "$SB" generate uuid)
ATPW=$(timeout 30 "$SB" generate rand --hex 10)
[ -n "$PRIVATE_KEY" ] && [ -n "$PUBLIC_KEY" ] && [ -n "$SHORT_ID" ] && [ -n "$UUID" ] && [ -n "$ATPW" ] \
    || { red "参数生成失败"; exit 1; }

# ---------- 写配置 ----------
step "写入配置 $CONF"
mkdir -p "$CONF_DIR"
cat > "$CONF" <<EOF
{
  "log": { "level": "warn", "timestamp": true },
  "inbounds": [
    {
      "type": "anytls",
      "tag": "anytls-reality",
      "listen": "::",
      "listen_port": $ANYTLS_PORT,
      "users": [ { "name": "user", "password": "$ATPW" } ],
      "padding_scheme": [
        "stop=8",
        "0=30-30",
        "1=100-400",
        "2=400-500,c,500-1000,c,500-1000,c,500-1000,c,500-1000",
        "3=9-9,500-1000",
        "4=500-1000",
        "5=500-1000",
        "6=500-1000",
        "7=500-1000"
      ],
      "tls": {
        "enabled": true,
        "server_name": "$SNI",
        "reality": {
          "enabled": true,
          "handshake": { "server": "$SNI", "server_port": 443 },
          "private_key": "$PRIVATE_KEY",
          "short_id": [ "$SHORT_ID" ]
        }
      }
    },
    {
      "type": "vless",
      "tag": "vless-reality",
      "listen": "::",
      "listen_port": $VLESS_PORT,
      "users": [ { "name": "user", "uuid": "$UUID", "flow": "xtls-rprx-vision" } ],
      "tls": {
        "enabled": true,
        "server_name": "$SNI",
        "reality": {
          "enabled": true,
          "handshake": { "server": "$SNI", "server_port": 443 },
          "private_key": "$PRIVATE_KEY",
          "short_id": [ "$SHORT_ID" ]
        }
      }
    }
  ],
  "outbounds": [ { "type": "direct", "tag": "direct" } ]
}
EOF

timeout 60 "$SB" check -c "$CONF" || { red "配置校验失败"; exit 1; }

# ---------- 开机自启并启动 ----------
step "设置开机自启并启动"
if [ "$OS" = alpine ]; then
    rc-update add sing-box default
    rc-service sing-box restart
    sleep 2
    rc-service sing-box status || { red "sing-box 启动失败"; tail -n 30 /var/log/sing-box.log 2>/dev/null; exit 1; }
else
    systemctl daemon-reload
    systemctl enable sing-box
    systemctl restart sing-box
    sleep 2
    systemctl is-active --quiet sing-box || { red "sing-box 启动失败"; journalctl -u sing-box --no-pager -n 30; exit 1; }
fi

# ---------- 获取公网 IP ----------
step "获取公网 IP"
IP=$(curl -s4 --max-time 5 https://api.ipify.org || true)
[ -n "$IP" ] || IP=$(curl -s4 --max-time 5 https://ip.sb || true)
if [ -z "$IP" ]; then
    IP6=$(curl -s6 --max-time 5 https://api64.ipify.org || true)
    [ -n "$IP6" ] && IP="[$IP6]"
fi
[ -n "$IP" ] || IP="你的服务器IP"

# ---------- URL 编码（支持中文节点名） ----------
urlencode() {
    printf '%s' "$1" | od -An -tx1 -v | tr -s ' \n' '\n\n' | while read -r h; do
        [ -z "$h" ] && continue
        case "$h" in
            3[0-9]|4[1-9a-f]|5[0-9a]|6[1-9a-f]|7[0-9a]|2d|2e|5f|7e)
                printf "\\$(printf '%03o' "0x$h")" ;;
            *) printf '%%%s' "$(echo "$h" | tr 'a-f' 'A-F')" ;;
        esac
    done
}
NAME_ENC=$(urlencode "$NODE_NAME")

ANYTLS_LINK="anytls://${ATPW}@${IP}:${ANYTLS_PORT}?security=reality&sni=${SNI}&fp=chrome&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&spx=%2F&type=tcp#${NAME_ENC}-anytls"
VLESS_LINK="vless://${UUID}@${IP}:${VLESS_PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${SNI}&fp=chrome&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&type=tcp&headerType=none#${NAME_ENC}-vless"

cat > "$CONF_DIR/links.txt" <<EOF
$ANYTLS_LINK
$VLESS_LINK
EOF

echo
green "========== 安装完成 =========="
echo "SNI        : $SNI"
echo "PublicKey  : $PUBLIC_KEY"
echo "ShortID    : $SHORT_ID"
echo "AnyTLS 端口: $ANYTLS_PORT  密码: $ATPW"
echo "VLESS  端口: $VLESS_PORT  UUID: $UUID"
echo
green "v2rayN 导入链接（已保存到 $CONF_DIR/links.txt）："
echo "$ANYTLS_LINK"
echo "$VLESS_LINK"
echo
echo "记得在云服务器安全组/防火墙放行 TCP $ANYTLS_PORT 和 $VLESS_PORT"
