#!/usr/bin/env bash
# =============================================================================
#  CLIProxyAPI + CPAMP (CPA Manager Plus) 一键安装脚本
#  - 无 Docker，root 直接安装，systemd 托管，开机自启
#  - 两个服务只监听本机，对外统一由 nginx 提供（80/443）
#  - 输入域名：nginx + Let's Encrypt 证书（HTTPS）
#  - 不输入域名：使用服务器公网 IP（HTTP）
#  支持系统：Ubuntu / Debian（x86_64 / arm64）
#
#  用法：bash install-cpa.sh
#  可选环境变量：
#    DOMAIN=example.com   跳过交互，直接使用该域名（DOMAIN=ip 表示用 IP）
#    GH_PROXY=https://xxx/  GitHub 下载加速前缀（国内服务器可用）
# =============================================================================
set -Eeuo pipefail

# ---------------- 可调整参数（一般不需要改） ----------------
CPA_REPO="router-for-me/CLIProxyAPI"
CPAMP_REPO="cpamp-hq/cpamp"
CPA_HOME="${CPA_HOME:-/opt/cliproxyapi}"
CPAMP_HOME="${CPAMP_HOME:-/opt/cpamp}"
SECRETS_DIR="${SECRETS_DIR:-/root/.cpa-secrets}"
CPA_PORT="${CPA_PORT:-8317}"
CPAMP_PORT="${CPAMP_PORT:-18317}"
HTTP_PORT="${HTTP_PORT:-80}"
CPA_SERVICE="${CPA_SERVICE:-cliproxyapi}"
CPAMP_SERVICE="${CPAMP_SERVICE:-cpamp}"
NGINX_CONF="${NGINX_CONF:-/etc/nginx/conf.d/cliproxyapi.conf}"
INFO_FILE="${INFO_FILE:-/root/cpa-install-info.txt}"
GH_PROXY="${GH_PROXY:-}"

# ---------------- 输出工具 ----------------
c_red=$'\033[31m'; c_grn=$'\033[32m'; c_yel=$'\033[33m'; c_cyn=$'\033[36m'; c_bld=$'\033[1m'; c_rst=$'\033[0m'
info()  { echo "${c_cyn}[信息]${c_rst} $*"; }
ok()    { echo "${c_grn}[完成]${c_rst} $*"; }
warn()  { echo "${c_yel}[警告]${c_rst} $*"; }
die()   { echo "${c_red}[错误]${c_rst} $*" >&2; exit 1; }
trap 'die "第 ${LINENO} 行执行失败，安装中止。"' ERR

TMP_DIR="$(mktemp -d /tmp/cpa-install.XXXXXX)"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

# ---------------- 前置检查 ----------------
[ "$(id -u)" -eq 0 ] || die "请使用 root 用户运行本脚本。"
command -v apt-get >/dev/null 2>&1 || die "目前只支持 Ubuntu / Debian 系统。"
command -v systemctl >/dev/null 2>&1 || die "系统缺少 systemd，无法安装。"

case "$(uname -m)" in
  x86_64|amd64)  ARCH=amd64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) die "不支持的 CPU 架构：$(uname -m)" ;;
esac

# ---------------- 交互：输入域名 ----------------
read_tty() { # 兼容 curl ... | bash 的执行方式
  local prompt="$1" __v=""
  if [ -r /dev/tty ]; then read -r -p "$prompt" __v </dev/tty || true; fi
  printf '%s' "$__v"
}

echo
echo "${c_bld}==== CLIProxyAPI + CPAMP 管理面板 一键安装 ====${c_rst}"
echo
if [ -z "${DOMAIN+x}" ]; then
  DOMAIN="$(read_tty "请输入域名（需已解析到本服务器，直接回车则使用服务器 IP）: ")"
fi
DOMAIN="$(echo "${DOMAIN:-}" | tr -d '[:space:]' | tr 'A-Z' 'a-z')"
DOMAIN="${DOMAIN#http://}"; DOMAIN="${DOMAIN#https://}"; DOMAIN="${DOMAIN%%/*}"
[ "$DOMAIN" = "ip" ] && DOMAIN=""
if [ -n "$DOMAIN" ] && ! [[ "$DOMAIN" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]]; then
  die "域名格式不正确：$DOMAIN"
fi

# ---------------- 安装依赖 ----------------
info "安装依赖（curl / openssl / nginx${DOMAIN:+ / certbot}）..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null
PKGS="curl ca-certificates tar openssl nginx iproute2"
[ -n "$DOMAIN" ] && PKGS="$PKGS certbot python3-certbot-nginx"
# shellcheck disable=SC2086
apt-get install -y -qq $PKGS >/dev/null
ok "依赖安装完成"

# ---------------- 公网 IP ----------------
PUBLIC_IP=""
for u in https://api.ipify.org https://ifconfig.me https://ipv4.icanhazip.com; do
  PUBLIC_IP="$(curl -4 -fsS -m 8 "$u" 2>/dev/null | tr -d '[:space:]' || true)"
  [[ "$PUBLIC_IP" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && break
  PUBLIC_IP=""
done
[ -z "$PUBLIC_IP" ] && PUBLIC_IP="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')"
[ -n "$PUBLIC_IP" ] || die "无法获取服务器 IP。"
info "服务器 IP：$PUBLIC_IP"

if [ -n "$DOMAIN" ]; then
  RESOLVED="$(getent ahostsv4 "$DOMAIN" 2>/dev/null | awk 'NR==1{print $1}' || true)"
  if [ -z "$RESOLVED" ]; then
    warn "域名 $DOMAIN 目前无法解析，证书申请可能失败。"
  elif [ "$RESOLVED" != "$PUBLIC_IP" ]; then
    warn "域名 $DOMAIN 解析到 $RESOLVED，与本机 IP $PUBLIC_IP 不一致（使用 CDN 时可忽略），证书申请可能失败。"
  else
    ok "域名 $DOMAIN 已正确解析到本机"
  fi
fi

# ---------------- 端口占用检查 ----------------
port_owner() { ss -lntpH "sport = :$1" 2>/dev/null | grep -oE 'users:\(\("[^"]+"' | head -1 | sed -e 's/users:(("//' -e 's/"$//' || true; }
for p in "$CPA_PORT" "$CPAMP_PORT"; do
  o="$(port_owner "$p")"
  if [ -n "$o" ] && [ "$o" != "cli-proxy-api" ] && [[ "$o" != cpa-manager-plu* ]]; then
    die "端口 $p 已被其他程序（$o）占用。"
  fi
done
for p in "$HTTP_PORT" 443; do
  o="$(port_owner "$p")"
  if [ -n "$o" ] && [ "$o" != "nginx" ]; then
    die "端口 $p 已被其他程序（$o）占用，请先停止它。"
  fi
done

# ---------------- 下载最新版本 ----------------
latest_tag() {
  local url
  url="$(curl -fsSL -o /dev/null -m 30 -w '%{url_effective}' "https://github.com/$1/releases/latest")" || return 1
  echo "${url##*/tag/}"
}
download() { # $1=url $2=out
  curl -fL --retry 3 -m 600 -sS -o "$2" "${GH_PROXY}$1" || die "下载失败：$1（国内服务器可设置 GH_PROXY 加速后重试）"
}

info "获取最新版本信息..."
CPA_TAG="$(latest_tag "$CPA_REPO")" || die "无法访问 GitHub 获取 CLIProxyAPI 版本。"
CPAMP_TAG="$(latest_tag "$CPAMP_REPO")" || die "无法访问 GitHub 获取 CPAMP 版本。"
info "CLIProxyAPI $CPA_TAG / CPAMP $CPAMP_TAG（$ARCH）"

mkdir -p "$TMP_DIR/cpa" "$TMP_DIR/cpamp"
download "https://github.com/$CPA_REPO/releases/download/$CPA_TAG/CLIProxyAPI_${CPA_TAG#v}_linux_${ARCH}.tar.gz" "$TMP_DIR/cpa.tgz"
download "https://github.com/$CPAMP_REPO/releases/download/$CPAMP_TAG/cpa-manager-plus_${CPAMP_TAG}_linux_${ARCH}.tar.gz" "$TMP_DIR/cpamp.tgz"
tar -xzf "$TMP_DIR/cpa.tgz" -C "$TMP_DIR/cpa"
tar -xzf "$TMP_DIR/cpamp.tgz" -C "$TMP_DIR/cpamp"
CPA_BIN_NEW="$(find "$TMP_DIR/cpa" -type f -name cli-proxy-api | head -1)"
CPA_EXAMPLE="$(find "$TMP_DIR/cpa" -type f -name config.example.yaml | head -1)"
CPAMP_BIN_NEW="$(find "$TMP_DIR/cpamp" -type f -name cpa-manager-plus | head -1)"
[ -n "$CPA_BIN_NEW" ] && [ -n "$CPA_EXAMPLE" ] && [ -n "$CPAMP_BIN_NEW" ] || die "安装包内容不完整。"
ok "下载完成"

# ---------------- 密钥 ----------------
mkdir -p "$SECRETS_DIR"; chmod 700 "$SECRETS_DIR"
gen_secret() { # $1=file $2=prefix $3=hex-bytes ；已存在则沿用
  if [ ! -s "$1" ]; then
    echo "$2$(openssl rand -hex "$3")" > "$1"
  fi
  chmod 600 "$1"
}
gen_secret "$SECRETS_DIR/api_key"            "sk-"    24
gen_secret "$SECRETS_DIR/cpa_management_key" ""       20
gen_secret "$SECRETS_DIR/cpamp_admin_key"    "cpamp_" 16
API_KEY="$(cat "$SECRETS_DIR/api_key")"
MGMT_KEY="$(cat "$SECRETS_DIR/cpa_management_key")"
ADMIN_KEY="$(cat "$SECRETS_DIR/cpamp_admin_key")"

# ---------------- 安装 CLIProxyAPI ----------------
info "安装 CLIProxyAPI 到 $CPA_HOME ..."
mkdir -p "$CPA_HOME/auths"
install -m 755 "$CPA_BIN_NEW" "$CPA_HOME/cli-proxy-api.new"
mv -f "$CPA_HOME/cli-proxy-api.new" "$CPA_HOME/cli-proxy-api"
cp -f "$CPA_EXAMPLE" "$CPA_HOME/config.example.yaml"

if [ -f "$CPA_HOME/config.yaml" ]; then
  info "检测到已有配置，保留原配置和账号数据（仅升级程序）"
else
  cfg="$CPA_HOME/config.yaml.tmp"
  sed -e '0,/^  host: ""/s//  host: "127.0.0.1"/' \
      -e "0,/^  port: 8317\$/s//  port: $CPA_PORT/" \
      -e '/^access:/,/^[a-z]/{/^    - "your-api-key-[0-9]*"/d}' \
      -e "/^access:/,/^[a-z]/{s|^  api-keys:.*|  api-keys:\n    - \"$API_KEY\"|}" \
      -e "/^management:/,/^[a-z]/{s|^  secret-key: .*|  secret-key: \"$MGMT_KEY\"|}" \
      -e "s|^  auth-dir: .*|  auth-dir: \"$CPA_HOME/auths\"|" \
      -e 's|^    usage-statistics-enabled: false|    usage-statistics-enabled: true|' \
      -e 's|^    redis-usage-queue-retention-seconds: 60$|    redis-usage-queue-retention-seconds: 600|' \
      "$CPA_EXAMPLE" > "$cfg"
  # 校验关键配置均已写入
  grep -q '^  host: "127.0.0.1"' "$cfg"            || die "配置生成失败：host"
  grep -q "^  port: $CPA_PORT\$" "$cfg"            || die "配置生成失败：port"
  grep -q "^    - \"$API_KEY\"" "$cfg"            || die "配置生成失败：api-keys"
  grep -q "^  secret-key: \"$MGMT_KEY\"" "$cfg"     || die "配置生成失败：secret-key"
  grep -q "^  auth-dir: \"$CPA_HOME/auths\"" "$cfg" || die "配置生成失败：auth-dir"
  grep -q 'your-api-key' <(grep -v '^\s*#' "$cfg") && die "配置生成失败：示例 Key 未清除"
  mv -f "$cfg" "$CPA_HOME/config.yaml"
fi
chmod 600 "$CPA_HOME/config.yaml"

cat > "/etc/systemd/system/$CPA_SERVICE.service" <<EOF
[Unit]
Description=CLIProxyAPI
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=$CPA_HOME
ExecStart=$CPA_HOME/cli-proxy-api -config $CPA_HOME/config.yaml
Restart=always
RestartSec=5
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF

# ---------------- 安装 CPAMP ----------------
info "安装 CPAMP 管理面板到 $CPAMP_HOME ..."
mkdir -p "$CPAMP_HOME/data"
install -m 755 "$CPAMP_BIN_NEW" "$CPAMP_HOME/cpa-manager-plus.new"
mv -f "$CPAMP_HOME/cpa-manager-plus.new" "$CPAMP_HOME/cpa-manager-plus"
if [ ! -f "$CPAMP_HOME/config.json" ]; then
  cat > "$CPAMP_HOME/config.json" <<EOF
{
  "httpAddr": "127.0.0.1:$CPAMP_PORT",
  "dataDir": "$CPAMP_HOME/data",
  "cpaUpstreamUrl": "http://127.0.0.1:$CPA_PORT",
  "managementKeyFile": "$SECRETS_DIR/cpa_management_key",
  "adminKeyFile": "$SECRETS_DIR/cpamp_admin_key"
}
EOF
fi
chmod 600 "$CPAMP_HOME/config.json"

cat > "/etc/systemd/system/$CPAMP_SERVICE.service" <<EOF
[Unit]
Description=CPA Manager Plus (CPAMP)
After=network-online.target $CPA_SERVICE.service
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=$CPAMP_HOME
Environment=CPA_MANAGER_CONFIG=$CPAMP_HOME/config.json
ExecStart=$CPAMP_HOME/cpa-manager-plus
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable "$CPA_SERVICE" "$CPAMP_SERVICE" >/dev/null 2>&1
systemctl restart "$CPA_SERVICE"
systemctl restart "$CPAMP_SERVICE"

wait_http() { # $1=url $2=name
  for _ in $(seq 1 30); do
    curl -s -o /dev/null -m 3 "$1" && return 0
    sleep 1
  done
  die "$2 启动失败，请查看日志：journalctl -u $3 -n 50"
}
wait_http "http://127.0.0.1:$CPA_PORT/" "CLIProxyAPI" "$CPA_SERVICE"
wait_http "http://127.0.0.1:$CPAMP_PORT/management.html" "CPAMP" "$CPAMP_SERVICE"
ok "CLIProxyAPI 和 CPAMP 已启动"

# ---------------- nginx ----------------
info "配置 nginx ..."
if [ -n "$DOMAIN" ]; then
  LISTEN_LINES="    listen $HTTP_PORT;
    listen [::]:$HTTP_PORT;
    server_name $DOMAIN;"
else
  # IP 模式：作为默认站点，移除系统自带的默认站点
  rm -f /etc/nginx/sites-enabled/default
  LISTEN_LINES="    listen $HTTP_PORT default_server;
    listen [::]:$HTTP_PORT default_server;
    server_name _;"
fi

cat > "$NGINX_CONF" <<EOF
# 由 install-cpa.sh 生成：CLIProxyAPI + CPAMP
map \$http_upgrade \$cpa_conn_upgrade_${CPA_PORT} { default upgrade; '' close; }

server {
$LISTEN_LINES

    client_max_body_size 200m;

    proxy_http_version 1.1;
    proxy_set_header Host \$host;
    proxy_set_header X-Real-IP \$remote_addr;
    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header Upgrade \$http_upgrade;
    proxy_set_header Connection \$cpa_conn_upgrade_${CPA_PORT};
    proxy_buffering off;
    proxy_request_buffering off;
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;

    # 管理面板 CPAMP
    location = / { return 302 /management.html; }
    location = /management.html      { proxy_pass http://127.0.0.1:$CPAMP_PORT; }
    location = /favicon.ico          { proxy_pass http://127.0.0.1:$CPAMP_PORT; }
    location = /apple-touch-icon.png { proxy_pass http://127.0.0.1:$CPAMP_PORT; }
    location /v0/                    { proxy_pass http://127.0.0.1:$CPAMP_PORT; }

    # 其余全部走 CLIProxyAPI（/v1、/v1beta 等）
    location / { proxy_pass http://127.0.0.1:$CPA_PORT; }
}
EOF

nginx -t >/dev/null 2>&1 || { nginx -t; die "nginx 配置检查失败。"; }
systemctl enable nginx >/dev/null 2>&1
systemctl restart nginx
ok "nginx 配置完成"

SCHEME="http"
HOST="$PUBLIC_IP"
[ "$HTTP_PORT" != "80" ] && HOST="$PUBLIC_IP:$HTTP_PORT"
if [ -n "$DOMAIN" ]; then
  HOST="$DOMAIN"
  info "申请 Let's Encrypt 证书 ..."
  if certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos \
       --register-unsafely-without-email --redirect --keep-until-expiring >"$TMP_DIR/certbot.log" 2>&1; then
    nginx -t >/dev/null 2>&1 && systemctl reload nginx
    systemctl enable --now certbot.timer >/dev/null 2>&1 || true
    SCHEME="https"
    ok "证书申请成功（自动续期已开启）"
  else
    warn "证书申请失败，暂时使用 HTTP 访问。失败原因："
    tail -n 8 "$TMP_DIR/certbot.log" | sed 's/^/    /'
    warn "请确认域名已解析到 $PUBLIC_IP 且 80 端口已放行，然后重新运行本脚本。"
  fi
fi

# ---------------- 最终检查 ----------------
BASE="$SCHEME://$HOST"
check_code="$(curl -s -o /dev/null -m 10 -w '%{http_code}' --resolve "${HOST%%:*}:$([ "$SCHEME" = https ] && echo 443 || echo "$HTTP_PORT"):127.0.0.1" "$BASE/management.html" || true)"
[ "$check_code" = "200" ] || warn "通过 nginx 访问面板返回 $check_code，请检查 nginx 配置。"

cat > "$INFO_FILE" <<EOF
CLIProxyAPI + CPAMP 安装信息（$(date '+%F %T')）
管理面板地址：$BASE/management.html
管理员密钥：  $ADMIN_KEY
API 地址：    $BASE/v1
API Key：     $API_KEY
CPA 管理密钥：$MGMT_KEY
EOF
chmod 600 "$INFO_FILE"

echo
echo "${c_grn}${c_bld}================ 安装完成 ================${c_rst}"
echo
echo "  管理面板地址：${c_bld}$BASE/management.html${c_rst}"
echo "  管理员密钥：  ${c_bld}$ADMIN_KEY${c_rst}"
echo
echo "  API 地址：    $BASE/v1"
echo "  API Key：     $API_KEY"
echo
echo "  以上信息已保存到：$INFO_FILE"
echo "  服务管理：systemctl status|restart $CPA_SERVICE $CPAMP_SERVICE"
echo
echo "${c_yel}${c_bld}  如云厂商有防火墙，请放行80和443端口${c_rst}"
echo
