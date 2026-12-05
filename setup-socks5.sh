#!/bin/sh
# =====================================================================
#  一键安装 SOCKS5 代理（Dante），支持 Debian / Ubuntu / Alpine
#  - 账号密码认证，随机生成（或自己指定）
#  - 开机自启（systemd / OpenRC）
#  - 系统 DNS 不可用时（如 53 端口被封）自动改用 DoH（dnscrypt-proxy，走 443）
#
#  用法:  sh setup-socks5.sh
#  可选环境变量:
#    SOCKS_PORT=53537        监听端口
#    SOCKS_USER=xxx          用户名（小写字母开头，仅小写字母/数字/_/-）
#    SOCKS_PASS=xxx          密码（仅字母/数字/._~-，避免 URL 转义）
#    PUBLIC_HOST=1.2.3.4     最终链接里显示的地址（NAT 机器建议手动指定）
#    FORCE_DOH=1             强制启用 DoH DNS
#  每次运行都会随机生成新账号密码（除非用 SOCKS_USER/SOCKS_PASS 指定），
#  并删除上一次脚本创建的旧代理账号，旧链接随之失效。
# =====================================================================

set -u
umask 022
export LC_ALL=C
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH

SOCKS_PORT=${SOCKS_PORT:-53537}
FORCE_DOH=${FORCE_DOH:-0}
PUBLIC_HOST=${PUBLIC_HOST:-}
SOCKS_USER=${SOCKS_USER:-}
SOCKS_PASS=${SOCKS_PASS:-}

TAG="# socks5-installer-temp"
LOG=/var/log/setup-socks5.log
CRED_FILE=/root/socks5-credentials.txt
DOH_UNIT=socks5-doh

info() { printf '\033[32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
has()  { command -v "$1" >/dev/null 2>&1; }
rand() { tr -dc "$1" </dev/urandom 2>/dev/null | head -c "$2"; }

cleanup() { [ -f /etc/hosts ] && sed -i "/$TAG\$/d" /etc/hosts 2>/dev/null; }
trap cleanup EXIT
trap 'exit 130' INT TERM

# ---------------------------------------------------------------------
# 0. 环境检查
# ---------------------------------------------------------------------
[ "$(id -u)" = 0 ] || die "请用 root 运行"

ID=""; ID_LIKE=""; PRETTY_NAME=""
# shellcheck disable=SC1091
[ -f /etc/os-release ] && . /etc/os-release
if [ -f /etc/alpine-release ] || [ "$ID" = alpine ]; then
    OS=alpine
elif [ "$ID" = debian ] || [ "$ID" = ubuntu ]; then
    OS=debian
else
    case " $ID_LIKE " in
        *" debian "*|*" ubuntu "*) OS=debian ;;
        *) die "不支持的系统: ${PRETTY_NAME:-unknown}（仅支持 Debian / Ubuntu / Alpine）" ;;
    esac
fi
info "系统: ${PRETTY_NAME:-$ID}"

if [ "$OS" = debian ]; then
    if has systemctl && [ -d /run/systemd/system ]; then INIT=systemd; else INIT=sysv; fi
else
    INIT=openrc
    has rc-update || die "Alpine 上没有 OpenRC（rc-update），无法设置开机自启"
fi

case "$SOCKS_PORT" in ''|*[!0-9]*) die "端口无效: $SOCKS_PORT" ;; esac
{ [ "$SOCKS_PORT" -ge 1 ] && [ "$SOCKS_PORT" -le 65535 ]; } || die "端口无效: $SOCKS_PORT"

# 账号：指定 > 随机（每次都新生成）
OLD_USER=""
[ -s "$CRED_FILE" ] && OLD_USER=$(head -n1 "$CRED_FILE" | cut -d: -f1)
if [ -z "$SOCKS_USER" ]; then
    while :; do
        SOCKS_USER="s5u$(rand a-z0-9 6)"
        id "$SOCKS_USER" >/dev/null 2>&1 || break
    done
fi
[ -n "$SOCKS_PASS" ] || SOCKS_PASS="$(rand A-Za-z0-9 16)"
case "$SOCKS_USER" in [a-z_]*) ;; *) die "用户名需以小写字母开头" ;; esac
case "$SOCKS_USER" in *[!a-z0-9_-]*) die "用户名只能包含小写字母、数字、_、-" ;; esac
case "$SOCKS_PASS" in *[!A-Za-z0-9._~-]*) die "密码只能包含字母、数字和 . _ ~ -" ;; esac
[ "${#SOCKS_PASS}" -ge 6 ] || die "密码至少 6 位"

# ---------------------------------------------------------------------
# 1. DNS 检测 / DoH 引导
# ---------------------------------------------------------------------
dns_ok() { timeout 8 getent hosts "$1" >/dev/null 2>&1; }

# 只用于引导阶段：通过 HTTPS 查 DNS（apt/apk 自身会校验包签名）
http_json() {
    if has curl; then
        curl -sk -m 8 -H 'accept: application/dns-json' "$1"
    elif has wget; then
        wget -q -T 8 --no-check-certificate --header 'accept: application/dns-json' -O- "$1"
    else
        return 1
    fi
}
doh_a() {
    for url in "https://1.1.1.1/dns-query?name=$1&type=A" "https://8.8.8.8/resolve?name=$1&type=A"; do
        ip=$(http_json "$url" 2>/dev/null | tr ',' '\n' \
             | sed -n 's/^"data":"\([0-9][0-9.]*\)".*/\1/p' | head -n1)
        [ -n "$ip" ] && { echo "$ip"; return 0; }
    done
    return 1
}

mirror_hosts() {
    if [ "$OS" = alpine ]; then
        files=/etc/apk/repositories
    else
        files=$(ls /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources 2>/dev/null)
    fi
    # shellcheck disable=SC2086
    [ -n "$files" ] && grep -hv '^[[:space:]]*#' $files 2>/dev/null \
        | grep -oE 'https?://[^/[:space:]]+' | sed 's#^.*://##; s#^.*@##; s#:.*$##' | sort -u
}

NEED_DOH=0
if [ "$FORCE_DOH" = 1 ]; then
    NEED_DOH=1; info "FORCE_DOH=1，强制使用 DoH"
elif dns_ok www.google.com || dns_ok www.baidu.com || dns_ok deb.debian.org; then
    info "系统 DNS 正常"
else
    NEED_DOH=1; warn "系统 DNS 不可用（53 端口可能被封），将改用 DoH（443）"
fi

if [ "$NEED_DOH" = 1 ]; then
    for h in $(mirror_hosts); do
        dns_ok "$h" && continue
        if hip=$(doh_a "$h"); then
            echo "$hip $h $TAG" >> /etc/hosts
            info "临时 hosts: $h -> $hip"
        elif ! has curl && ! has wget; then
            die "DNS 不可用，且系统没有 curl/wget，无法引导安装。请先修复 DNS。"
        else
            warn "DoH 也解析不了 $h，后续安装可能失败"
        fi
    done
fi

# ---------------------------------------------------------------------
# 2. 安装软件包
# ---------------------------------------------------------------------
if [ "$OS" = alpine ]; then
    SOCKS_CONF=/etc/sockd.conf
    SOCKS_SVC=sockd
    # dnscrypt-proxy 在 community 仓库
    if [ "$NEED_DOH" = 1 ] && ! grep -q '^[^#]*/community' /etc/apk/repositories; then
        main=$(grep '^[^#]*/main' /etc/apk/repositories | head -n1)
        [ -n "$main" ] && echo "${main%/main}/community" >> /etc/apk/repositories && info "已启用 community 仓库"
    fi
    PKGS="dante-server dante-server-openrc curl ca-certificates"
    [ "$NEED_DOH" = 1 ] && PKGS="$PKGS dnscrypt-proxy dnscrypt-proxy-openrc"
    info "安装: $PKGS"
    apk update >>"$LOG" 2>&1 || warn "apk update 有报错，详见 $LOG"
    # shellcheck disable=SC2086
    apk add $PKGS >>"$LOG" 2>&1 || die "apk add 失败，详见 $LOG"
else
    SOCKS_CONF=/etc/danted.conf
    SOCKS_SVC=danted
    export DEBIAN_FRONTEND=noninteractive
    PKGS="dante-server curl ca-certificates"
    [ "$NEED_DOH" = 1 ] && PKGS="$PKGS dnscrypt-proxy"
    info "安装: $PKGS"
    apt-get update >>"$LOG" 2>&1 || warn "apt-get update 有报错，详见 $LOG"
    # 包的 postinst 会用默认配置启动 danted 而失败，这里忽略，后面用我们的配置重启
    # shellcheck disable=SC2086
    apt-get install -y -qq -o Dpkg::Options::=--force-confold $PKGS >>"$LOG" 2>&1 || true
    has danted || die "dante-server 安装失败，详见 $LOG（Ubuntu 需要启用 universe 仓库）"
    has curl   || die "curl 安装失败"
fi
cleanup

# ---------------------------------------------------------------------
# 3. DoH（仅在需要时）
# ---------------------------------------------------------------------
write_doh_conf() {
    cat > "$1" <<'EOF'
# generated by setup-socks5.sh
listen_addresses = ["127.0.0.1:53"]
server_names = ["cf", "google"]
ipv4_servers = true
ipv6_servers = false
doh_servers = true
dnscrypt_servers = false
require_dnssec = false
require_nolog = false
require_nofilter = false
netprobe_timeout = 0
cache = true

[static]
  [static.cf]
  stamp = "sdns://AgEAAAAAAAAABzEuMS4xLjEAEmNsb3VkZmxhcmUtZG5zLmNvbQovZG5zLXF1ZXJ5"
  [static.google]
  stamp = "sdns://AgEAAAAAAAAABzguOC44LjgACmRucy5nb29nbGUKL2Rucy1xdWVyeQ"
EOF
}

# 让系统 DNS 指向 127.0.0.1，并防止 DHCP 改回去
point_dns_local() {
    [ -e /etc/resolv.conf.socks5.bak ] || cp -P /etc/resolv.conf /etc/resolv.conf.socks5.bak 2>/dev/null
    rm -f /etc/resolv.conf
    printf 'nameserver 127.0.0.1\noptions timeout:3 attempts:2\n' > /etc/resolv.conf
    if [ -f /etc/dhcpcd.conf ] && ! grep -q '^nohook resolv.conf' /etc/dhcpcd.conf; then
        echo 'nohook resolv.conf' >> /etc/dhcpcd.conf
    fi
    if [ -f /etc/dhcp/dhclient.conf ] && ! grep -q 'supersede domain-name-servers 127.0.0.1' /etc/dhcp/dhclient.conf; then
        echo 'supersede domain-name-servers 127.0.0.1;' >> /etc/dhcp/dhclient.conf
    fi
    if [ "$OS" = alpine ]; then
        mkdir -p /etc/udhcpc
        grep -q '^RESOLV_CONF=' /etc/udhcpc/udhcpc.conf 2>/dev/null \
            || echo 'RESOLV_CONF="no"' >> /etc/udhcpc/udhcpc.conf
    fi
}
restore_dns() {
    [ -e /etc/resolv.conf.socks5.bak ] || [ -L /etc/resolv.conf.socks5.bak ] || return 0
    rm -f /etc/resolv.conf && cp -P /etc/resolv.conf.socks5.bak /etc/resolv.conf
}

if [ "$NEED_DOH" = 1 ]; then
    if [ "$OS" = alpine ]; then
        DOH_CONF=/etc/dnscrypt-proxy/dnscrypt-proxy.toml
        [ -f "$DOH_CONF.orig" ] || cp "$DOH_CONF" "$DOH_CONF.orig" 2>/dev/null
        write_doh_conf "$DOH_CONF"
        rc-update add dnscrypt-proxy default >/dev/null 2>&1
        rc-service dnscrypt-proxy restart >/dev/null 2>&1 || warn "dnscrypt-proxy 启动失败"
    else
        [ "$INIT" = systemd ] || die "非 systemd 的 Debian/Ubuntu 暂不支持 DoH 自启"
        DOH_BIN=$(command -v dnscrypt-proxy) || die "dnscrypt-proxy 安装失败（Ubuntu 需要启用 universe 仓库）"
        mkdir -p /etc/$DOH_UNIT
        DOH_CONF=/etc/$DOH_UNIT/dnscrypt-proxy.toml
        write_doh_conf "$DOH_CONF"
        # 停用发行版自带的 socket 激活单元，改用我们自己的服务
        systemctl disable --now dnscrypt-proxy.socket dnscrypt-proxy.service >/dev/null 2>&1
        systemctl mask dnscrypt-proxy.socket dnscrypt-proxy.service >/dev/null 2>&1
        cat > /etc/systemd/system/$DOH_UNIT.service <<EOF
[Unit]
Description=DoH DNS forwarder for SOCKS5 (dnscrypt-proxy)
Wants=network-online.target nss-lookup.target
After=network-online.target
Before=nss-lookup.target $SOCKS_SVC.service

[Service]
ExecStart=$DOH_BIN -config $DOH_CONF
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable $DOH_UNIT >/dev/null 2>&1
        systemctl restart $DOH_UNIT || warn "$DOH_UNIT 启动失败"
    fi
    sleep 3
    point_dns_local
    if dns_ok www.google.com || dns_ok www.baidu.com; then
        info "DoH 正常，系统 DNS 已改为 127.0.0.1"
    else
        warn "DoH 解析测试失败，已恢复原 DNS 配置"
        restore_dns
    fi
fi

# ---------------------------------------------------------------------
# 4. 账号 + Dante 配置
# ---------------------------------------------------------------------
NOLOGIN=$(command -v nologin 2>/dev/null || echo /bin/false)
if ! id "$SOCKS_USER" >/dev/null 2>&1; then
    if [ "$OS" = alpine ]; then
        adduser -D -H -s "$NOLOGIN" "$SOCKS_USER" >/dev/null 2>&1
    else
        useradd -M -s "$NOLOGIN" "$SOCKS_USER" >/dev/null 2>&1
    fi
    id "$SOCKS_USER" >/dev/null 2>&1 || die "创建用户 $SOCKS_USER 失败"
fi
echo "$SOCKS_USER:$SOCKS_PASS" | chpasswd >/dev/null 2>&1 || die "设置密码失败"

# 删除上一次脚本创建的旧代理账号（仅限不可登录的账号，避免误删真实用户）
if [ -n "$OLD_USER" ] && [ "$OLD_USER" != "$SOCKS_USER" ] && [ "$OLD_USER" != root ] \
   && id "$OLD_USER" >/dev/null 2>&1; then
    old_shell=$(getent passwd "$OLD_USER" | cut -d: -f7)
    case "$old_shell" in
        */nologin|*/false)
            if [ "$OS" = alpine ]; then deluser "$OLD_USER" >/dev/null 2>&1; else userdel "$OLD_USER" >/dev/null 2>&1; fi
            id "$OLD_USER" >/dev/null 2>&1 && warn "旧账号 $OLD_USER 删除失败" || info "已删除旧代理账号: $OLD_USER"
            ;;
        *) warn "上次的账号 $OLD_USER 可以登录系统，不自动删除" ;;
    esac
fi

printf '%s:%s\n' "$SOCKS_USER" "$SOCKS_PASS" > "$CRED_FILE"
chmod 600 "$CRED_FILE"

IFACE=$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
IFACE=${IFACE:-eth0}

[ -f "$SOCKS_CONF.orig" ] || cp "$SOCKS_CONF" "$SOCKS_CONF.orig" 2>/dev/null
cat > "$SOCKS_CONF" <<EOF
# generated by setup-socks5.sh
logoutput: syslog
internal: 0.0.0.0 port = $SOCKS_PORT
external: $IFACE
socksmethod: username
user.privileged: root
user.unprivileged: nobody

client pass {
    from: 0.0.0.0/0 to: 0.0.0.0/0
    log: error
}
socks pass {
    from: 0.0.0.0/0 to: 0.0.0.0/0
    command: connect
    socksmethod: username
    log: error
}
EOF

# ---------------------------------------------------------------------
# 5. 开机自启 + 启动
# ---------------------------------------------------------------------
case "$INIT" in
    openrc)
        rc-update add $SOCKS_SVC default >/dev/null 2>&1
        rc-service $SOCKS_SVC restart >/dev/null 2>&1 || die "$SOCKS_SVC 启动失败，查看 /var/log/messages"
        ;;
    systemd)
        # 网络就绪后再启动，失败自动重试（避免开机时网卡还没 IP 导致启动失败）
        mkdir -p /etc/systemd/system/$SOCKS_SVC.service.d
        cat > /etc/systemd/system/$SOCKS_SVC.service.d/socks5.conf <<EOF
[Unit]
Wants=network-online.target
After=network-online.target $DOH_UNIT.service

[Service]
Restart=on-failure
RestartSec=3
EOF
        systemctl daemon-reload
        systemctl enable $SOCKS_SVC >/dev/null 2>&1
        systemctl restart $SOCKS_SVC || die "$SOCKS_SVC 启动失败，查看: journalctl -u $SOCKS_SVC -n 30"
        ;;
    sysv)
        update-rc.d $SOCKS_SVC defaults >/dev/null 2>&1
        service $SOCKS_SVC restart >/dev/null 2>&1 || die "$SOCKS_SVC 启动失败"
        ;;
esac

# 防火墙放行
if has ufw && ufw status 2>/dev/null | grep -q 'Status: active'; then
    ufw allow "$SOCKS_PORT/tcp" >/dev/null 2>&1 && info "ufw 已放行 $SOCKS_PORT/tcp"
fi
if has firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port="$SOCKS_PORT/tcp" >/dev/null 2>&1
    firewall-cmd --reload >/dev/null 2>&1 && info "firewalld 已放行 $SOCKS_PORT/tcp"
fi
sleep 1

# ---------------------------------------------------------------------
# 6. 自检
# ---------------------------------------------------------------------
P_OK="socks5h://$SOCKS_USER:$SOCKS_PASS@127.0.0.1:$SOCKS_PORT"
P_BAD="socks5h://$SOCKS_USER:wrong-pass@127.0.0.1:$SOCKS_PORT"
code() { curl -s -m 10 -o /dev/null -w '%{http_code}' "$@" 2>/dev/null; }

info "自检（经 SOCKS5）"
SOCKS_WORKS=0
for u in https://www.google.com https://www.baidu.com https://1.1.1.1/cdn-cgi/trace; do
    c=$(code -x "$P_OK" "$u")
    printf '    %-34s %s\n' "$u" "$c"
    case "$c" in 000|'') ;; *) SOCKS_WORKS=1 ;; esac
done
c=$(code -x "$P_BAD" https://www.baidu.com)
printf '    %-34s %s\n' "错误密码（应为 000）" "$c"
case "$c" in 000|'') ;; *) warn "错误密码也能连上，认证配置有问题"; SOCKS_WORKS=0 ;; esac

# ---------------------------------------------------------------------
# 7. 输出
# ---------------------------------------------------------------------
is_ipv4() { echo "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; }
if [ -z "$PUBLIC_HOST" ]; then
    for u in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
        ip=$(curl -4 -s -m 6 "$u" 2>/dev/null | tr -d ' \r\n')
        is_ipv4 "$ip" && { PUBLIC_HOST=$ip; break; }
    done
fi
if [ -z "$PUBLIC_HOST" ]; then
    ip=$(curl -s -m 6 https://1.1.1.1/cdn-cgi/trace 2>/dev/null | sed -n 's/^ip=//p')
    is_ipv4 "$ip" && PUBLIC_HOST=$ip
fi
if [ -z "$PUBLIC_HOST" ]; then
    PUBLIC_HOST=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
fi
PUBLIC_HOST=${PUBLIC_HOST:-服务器IP}

URL="socks5h://$SOCKS_USER:$SOCKS_PASS@$PUBLIC_HOST:$SOCKS_PORT"
echo
echo "  账号密码已保存到 $CRED_FILE；NAT 机器的入口 IP/端口可能与下面不同，可用 PUBLIC_HOST=x.x.x.x 重跑指定。"
echo
if [ "$SOCKS_WORKS" = 1 ]; then
    echo "已安装完成：$URL"
else
    echo "安装完成但自检未通过：$URL"
    exit 1
fi
