#!/usr/bin/env bash
#=======================================================================#
#   L2TP/IPsec VPN 一键安装脚本（现代系统版）                             #
#                                                                       #
#   支持系统:                                                             #
#     - CentOS/RHEL 7.6+ / 8 / 9                                         #
#     - CentOS Stream 8/9、Rocky Linux 8/9、AlmaLinux 8/9、Oracle Linux   #
#     - Ubuntu 22.04 / 23.x / 24.04                                      #
#                                                                       #
#   用法:                                                                 #
#     bash l2tp-modern.sh              # 交互式安装                       #
#     bash l2tp-modern.sh -l           # 列出用户                         #
#     bash l2tp-modern.sh -a           # 添加用户                         #
#     bash l2tp-modern.sh -d           # 删除用户                         #
#     bash l2tp-modern.sh -m           # 修改密码                         #
#     bash l2tp-modern.sh -h           # 帮助                             #
#                                                                       #
#   安装后脚本会复制为 /usr/bin/l2tp，可直接用 l2tp -a 等命令管理用户      #
#   默认用户名/密码: NameQC（安装时直接回车即可）                           #
#=======================================================================#

set -o pipefail
PATH=/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin:$HOME/bin
export PATH

cur_dir="$(pwd)"
LOG="${cur_dir}/l2tp-install.log"
STAMP="$(date +%Y%m%d%H%M%S)"

DEFAULT_IPRANGE="192.168.18"
DNS1="223.5.5.5"
DNS2="114.114.114.114"

# ---------------------- 默认凭据（可直接修改）----------------------
# 安装时对"用户名/密码"直接回车即采用下面两个值
DEFAULT_USER="NameQC"
DEFAULT_PASS="NameQC"
# 预共享密钥：留空 = 每次随机生成；如需固定值填 "NameQC" 即可
DEFAULT_PSK="NameQC"

# -------------------------- 基础工具 --------------------------
msg()  { echo -e "$*"; }
log()  { echo "[$(date '+%F %T')] $*" | tee -a "$LOG"; }
die()  { echo "ERROR: $*" >&2; exit 1; }

backup_file() {
    local f="$1"
    [ -e "$f" ] && cp -a "$f" "${f}.bak.${STAMP}"
}

valid_ip() {
    [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS=.
    set -- $1
    [ "$1" -le 255 ] && [ "$2" -le 255 ] && [ "$3" -le 255 ] && [ "$4" -le 255 ]
}

rand() {
    head -c 64 /dev/urandom 2>/dev/null | base64 | tr -dc 'A-Za-z0-9' | head -c "${1:-16}"
}

rootness() {
    [ "$EUID" -eq 0 ] || die "请用 root 运行本脚本（sudo -i）"
}

# -------------------------- 系统识别 --------------------------
detect_os() {
    [ -r /etc/os-release ] || die "无法读取 /etc/os-release"
    # shellcheck source=/dev/null
    . /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_VER="${VERSION_ID:-}"
    OS_MAJOR="${OS_VER%%.*}"

    case "$OS_ID" in
        ubuntu)
            OS_FAMILY=deb
            PKG=apt
            case "$OS_MAJOR" in
                22|23|24) ;;
                *) die "仅支持 Ubuntu 22.x / 23.x / 24.x，当前为: ${OS_VER}" ;;
            esac
            ;;
        debian)
            OS_FAMILY=deb
            PKG=apt
            log "提示: 检测到 Debian ${OS_VER}，本脚本主要针对 Ubuntu 验证，继续尝试安装"
            ;;
        centos|rhel|rocky|almalinux|ol|oracle|cloudlinux|scientific)
            OS_FAMILY=rpm
            if command -v dnf >/dev/null 2>&1; then PKG=dnf; else PKG=yum; fi
            case "$OS_MAJOR" in
                7|8|9) ;;
                *) die "仅支持 RHEL 系 7 / 8 / 9，当前为: ${OS_VER}" ;;
            esac
            if [ "$OS_ID" = "centos" ] && [ "$OS_MAJOR" -eq 8 ]; then
                log "警告: CentOS Linux 8 已 EOL，原 yum 源可能失效；建议使用 Stream/Rocky/Alma 8"
            fi
            ;;
        *)
            die "不支持的发行版: ${OS_ID} ${OS_VER}"
            ;;
    esac
    log "系统: ${PRETTY_NAME:-$OS_ID $OS_VER} | 家族=${OS_FAMILY} | 包管理器=${PKG}"
}

get_network_info() {
    PUBLIC_IP="$(curl -fsS -4 --max-time 6 https://api.ipify.org 2>/dev/null \
        || curl -fsS -4 --max-time 6 https://ipv4.icanhazip.com 2>/dev/null \
        || wget -qO- -T 6 https://ipv4.icanhazip.com 2>/dev/null || true)"
    if ! valid_ip "$PUBLIC_IP"; then
        PUBLIC_IP="$(ip -4 -o addr show scope global 2>/dev/null | awk '{split($4,a,"/"); print a[1]; exit}')"
    fi
    valid_ip "$PUBLIC_IP" || die "无法获取公网 IP，请检查网络连通性"

    LOCAL_IP="$(ip -4 -o addr show scope global 2>/dev/null | awk '{split($4,a,"/"); print a[1]; exit}')"
    IFACE="$(ip -4 route 2>/dev/null | awk '$1=="default" {print $5; exit}')"
    [ -n "$IFACE" ] || IFACE="eth0"
}

check_tun() {
    if [ ! -e /dev/net/tun ]; then
        echo "警告: /dev/net/tun 不存在（OpenVZ 等环境可能不支持 IPsec），继续安装但连接可能失败。"
    fi
}

disable_selinux() {
    if [ "$OS_FAMILY" = "rpm" ] && [ -s /etc/selinux/config ] \
       && grep -q '^SELINUX=enforcing' /etc/selinux/config; then
        sed -i 's/^SELINUX=enforcing/SELINUX=disabled/' /etc/selinux/config
        setenforce 0 2>/dev/null || true
        log "已关闭 SELinux（enforcing -> disabled）"
    fi
}

# -------------------------- 交互配置 --------------------------
preinstall() {
    echo
    echo "=============================================================="
    echo " L2TP/IPsec VPN 一键安装  (${PRETTY_NAME:-$OS_ID})"
    echo "=============================================================="

    read -r -p "客户端 IP 网段前三位 [${DEFAULT_IPRANGE}]: " iprange
    iprange="${iprange:-$DEFAULT_IPRANGE}"
    [[ "$iprange" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] \
        || die "网段格式应为 x.x.x（例如 192.168.18）"

    local def_psk def_user def_pass psk_hint
    def_psk="${DEFAULT_PSK:-$(rand 24)}"
    def_user="${DEFAULT_USER}"
    def_pass="${DEFAULT_PASS}"
    psk_hint="回车则随机生成"
    [ -n "$DEFAULT_PSK" ] && psk_hint="${def_psk}"

    read -r -p "预共享密钥 PSK [${psk_hint}]: " mypsk
    mypsk="${mypsk:-$def_psk}"
    read -r -p "用户名 [${def_user}]: " username
    username="${username:-$def_user}"
    read -r -p "密码 [${def_pass}]: " password
    password="${password:-$def_pass}"

    cat <<EOF

  公网 IP       : ${PUBLIC_IP}
  本地 IP / 网卡: ${LOCAL_IP:-N/A} / ${IFACE}
  客户端地址池  : ${iprange}.2 - ${iprange}.254
  预共享密钥    : ${mypsk}
  用户名 / 密码 : ${username} / ${password}

EOF
    read -r -p "确认开始安装？[y/N] " ans
    case "$ans" in
        y|Y) ;;
        *) echo "已取消。"; exit 0 ;;
    esac
}

# -------------------------- 安装软件包 --------------------------
install_packages() {
    log "安装依赖包..."
    if [ "$OS_FAMILY" = "rpm" ]; then
        if [ "$OS_MAJOR" -eq 7 ]; then
            yum -y install epel-release || die "EPEL 源安装失败"
            yum -y install libreswan xl2tpd ppp lsof curl wget firewalld || die "软件包安装失败"
        else
            dnf -y install epel-release || log "警告: EPEL 安装失败，继续尝试系统源"
            dnf -y install libreswan xl2tpd ppp lsof curl wget firewalld || die "软件包安装失败"
        fi
    else
        export DEBIAN_FRONTEND=noninteractive
        apt-get update || die "apt-get update 失败，请检查软件源"
        apt-get -y install libreswan xl2tpd ppp iptables netfilter-persistent curl wget \
            || die "软件包安装失败"
    fi

    if ! command -v ipsec >/dev/null 2>&1 && [ ! -x /usr/sbin/ipsec ]; then
        die "ipsec 未安装成功"
    fi
    if ! command -v xl2tpd >/dev/null 2>&1 && [ ! -x /usr/sbin/xl2tpd ]; then
        die "xl2tpd 未安装成功"
    fi
    SWAN_MAJOR="$(ipsec --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -n1 | cut -d. -f1)"
    [ -n "$SWAN_MAJOR" ] || SWAN_MAJOR=4
    log "依赖安装完成（libreswan 主版本: ${SWAN_MAJOR}）"
}

# -------------------------- 写配置 --------------------------
config_ipsec() {
    log "写入 IPsec 配置..."
    backup_file /etc/ipsec.conf
    backup_file /etc/ipsec.secrets
    mkdir -p /etc/ipsec.d

    # 兼容 libreswan 3.x( CentOS 7 / Ubuntu 22 ) 与 4.x/5.x( CentOS 8/9、Ubuntu 24 )
    # virtual_private 需排除客户端地址池，否则 NAT 客户端的策略匹配会失败
    # ikev1-policy 仅 4.x 支持，3.x 遇到会直接解析失败
    local ikev1_line=""
    [ "${SWAN_MAJOR:-4}" -ge 4 ] && ikev1_line="    ikev1-policy=accept"

    cat > /etc/ipsec.conf <<EOF
version 2.0

config setup
${ikev1_line}
    virtual_private=%v4:10.0.0.0/8,%v4:192.168.0.0/16,%v4:172.16.0.0/12,%v4:!${iprange}.0/24
    uniqueids=no

conn L2TP-PSK
    authby=secret
    ikev2=never
    auto=add
    keyingtries=3
    rekey=no
    ikelifetime=24h
    salifetime=24h
    type=transport
    left=%defaultroute
    leftid=${PUBLIC_IP}
    leftprotoport=17/1701
    right=%any
    rightprotoport=17/%any
    pfs=no
    encapsulation=yes
    dpddelay=30
    dpdtimeout=300
    dpdaction=clear
    ike=aes256-sha2;modp2048,aes128-sha2;modp2048,aes256-sha1;modp2048,aes128-sha1;modp2048
    phase2alg=aes_gcm-null,aes128-sha1,aes256-sha1,aes256-sha2_512,aes128-sha2,aes256-sha2
    sha2-truncbug=no
EOF

    cat > /etc/ipsec.secrets <<EOF
%any %any : PSK "${mypsk}"
EOF
    chmod 600 /etc/ipsec.secrets
}

# RHEL 8/9 的 crypto-policies 默认禁用 SHA1，会导致 IKEv1( L2TP ) 握手失败
fix_nss_crypto_policy() {
    [ "$OS_FAMILY" = "rpm" ] || return 0
    local nss_conf="/etc/crypto-policies/back-ends/nss.config"
    [ -s "$nss_conf" ] || return 0
    local alg
    for alg in SHA1 SHA1/pkcs12-legacy des-ede3-cbc/pkcs12-legacy; do
        if ! grep -q "[:=]${alg}[:\"]" "$nss_conf"; then
            sed -i "/ALL allow=/s# allow=# allow=${alg}:#" "$nss_conf"
        fi
    done
    log "已放宽 NSS 加密策略以兼容 IKEv1"
}

config_xl2tpd() {
    log "写入 xl2tpd / ppp 配置..."
    mkdir -p /etc/xl2tpd /etc/ppp
    backup_file /etc/xl2tpd/xl2tpd.conf
    backup_file /etc/ppp/options.xl2tpd
    backup_file /etc/ppp/chap-secrets

    cat > /etc/xl2tpd/xl2tpd.conf <<EOF
[global]
port = 1701

[lns default]
ip range = ${iprange}.2-${iprange}.254
local ip = ${iprange}.1
require chap = yes
refuse pap = yes
require authentication = yes
name = l2tpd
ppp debug = yes
pppoptfile = /etc/ppp/options.xl2tpd
length bit = yes
EOF

    cat > /etc/ppp/options.xl2tpd <<EOF
+mschap-v2
ipcp-accept-local
ipcp-accept-remote
noccp
auth
mtu 1280
mru 1280
proxyarp
lcp-echo-failure 4
lcp-echo-interval 30
connect-delay 5000
ms-dns ${DNS1}
ms-dns ${DNS2}
EOF

    cat > /etc/ppp/chap-secrets <<EOF
# Secrets for authentication using CHAP
# client    server    secret    IP addresses
${username}    l2tpd    ${password}    *
EOF
    chmod 600 /etc/ppp/chap-secrets
}

config_sysctl() {
    log "配置内核转发参数..."
    backup_file /etc/sysctl.conf
    mkdir -p /etc/sysctl.d
    {
        echo "# Added by L2TP installer"
        echo "net.ipv4.ip_forward = 1"
        echo "net.ipv4.conf.all.accept_redirects = 0"
        echo "net.ipv4.conf.default.accept_redirects = 0"
        echo "net.ipv4.conf.all.send_redirects = 0"
        echo "net.ipv4.conf.default.send_redirects = 0"
        echo "net.ipv4.conf.all.accept_source_route = 0"
        echo "net.ipv4.conf.default.accept_source_route = 0"
        echo "net.ipv4.conf.all.rp_filter = 0"
        echo "net.ipv4.conf.default.rp_filter = 0"
        # 必须逐网卡关闭，否则 ipsec verify 仍会报 rp_filter ENABLED
        for each in $(ls /proc/sys/net/ipv4/conf/ 2>/dev/null); do
            echo "net.ipv4.conf.${each}.rp_filter = 0"
            echo "net.ipv4.conf.${each}.accept_redirects = 0"
            echo "net.ipv4.conf.${each}.send_redirects = 0"
        done
    } > /etc/sysctl.d/99-l2tp.conf
    sysctl --system >/dev/null 2>&1 || sysctl -p >/dev/null 2>&1 || true
    sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
    for each in $(ls /proc/sys/net/ipv4/conf/ 2>/dev/null); do
        sysctl -w "net.ipv4.conf.${each}.rp_filter=0" >/dev/null 2>&1 || true
    done
}

# -------------------------- 防火墙 / NAT --------------------------
ipt_add() {
    local chain="$1"
    shift
    iptables -C "$chain" "$@" 2>/dev/null || iptables -I "$chain" 1 "$@"
}

ipt_nat_add() {
    iptables -t nat -C POSTROUTING "$@" 2>/dev/null \
        || iptables -t nat -I POSTROUTING 1 "$@"
}

config_firewall() {
    log "配置防火墙与 NAT..."
    if [ "$OS_FAMILY" = "rpm" ]; then
        if ! systemctl is-active --quiet firewalld; then
            systemctl enable --now firewalld >/dev/null 2>&1 || true
        fi
        if systemctl is-active --quiet firewalld; then
            firewall-cmd --permanent --add-service=ipsec >/dev/null 2>&1 || true
            firewall-cmd --permanent --add-port=500/udp  >/dev/null 2>&1 || true
            firewall-cmd --permanent --add-port=4500/udp >/dev/null 2>&1 || true
            firewall-cmd --permanent --add-port=1701/udp >/dev/null 2>&1 || true
            firewall-cmd --permanent --add-masquerade    >/dev/null 2>&1 || true
            firewall-cmd --reload >/dev/null 2>&1 || true
            echo "----- 当前 firewalld 规则 -----"
            firewall-cmd --list-all 2>/dev/null || true
        else
            # 容器或精简系统无法运行 firewalld 时，回退到 iptables
            log "警告: firewalld 不可用，回退到 iptables"
            $PKG -y install iptables-services >/dev/null 2>&1 || true
            ipt_add INPUT -p udp --dport 500  -j ACCEPT
            ipt_add INPUT -p udp --dport 4500 -j ACCEPT
            ipt_add INPUT -p udp --dport 1701 -j ACCEPT
            ipt_add FORWARD -s "${iprange}.0/24" -j ACCEPT
            ipt_add FORWARD -d "${iprange}.0/24" -j ACCEPT
            ipt_nat_add -s "${iprange}.0/24" -o "$IFACE" -j MASQUERADE
            iptables-save > /etc/sysconfig/iptables
            systemctl enable iptables >/dev/null 2>&1 || true
            echo "----- 当前 iptables 规则 -----"
            iptables -S 2>/dev/null | head -30 || true
        fi
    else
        # Ubuntu: iptables/nftables 后端，规则落盘到 /etc/iptables/rules.v4
        ipt_add INPUT -p udp --dport 500  -j ACCEPT
        ipt_add INPUT -p udp --dport 4500 -j ACCEPT
        ipt_add INPUT -p udp --dport 1701 -j ACCEPT
        ipt_add FORWARD -s "${iprange}.0/24" -j ACCEPT
        ipt_add FORWARD -d "${iprange}.0/24" -j ACCEPT
        ipt_nat_add -s "${iprange}.0/24" -o "$IFACE" -j MASQUERADE
        mkdir -p /etc/iptables
        iptables-save > /etc/iptables/rules.v4
        systemctl enable netfilter-persistent >/dev/null 2>&1 || true
        echo "----- 当前 iptables 规则 -----"
        iptables -S 2>/dev/null | head -30 || true
    fi
}

# -------------------------- 启动服务 --------------------------
start_services() {
    log "启动 ipsec / xl2tpd ..."
    modprobe pppol2tp 2>/dev/null || true
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable ipsec xl2tpd >/dev/null 2>&1 || true
    systemctl reset-failed ipsec xl2tpd >/dev/null 2>&1 || true
    systemctl restart ipsec || die "ipsec 启动失败，请执行 journalctl -u ipsec -xe 排查"
    systemctl restart xl2tpd || die "xl2tpd 启动失败，请执行 journalctl -u xl2tpd -xe 排查"
    sleep 2
    systemctl is-active --quiet ipsec   || die "ipsec 服务未处于运行状态"
    systemctl is-active --quiet xl2tpd  || die "xl2tpd 服务未处于运行状态"
    log "服务已启动"
}

# -------------------------- 完成输出 --------------------------
finally() {
    echo
    log "执行 ipsec verify（部分 FAILED 提示可忽略，以能否连上为准）..."
    ipsec verify 2>&1 | tee -a "$LOG" || true

    cp -f "$0" /usr/bin/l2tp && chmod +x /usr/bin/l2tp

    echo
	echo "===================================================="
	echo "#           Telegram联系：@NameQC                   #"
	echo "#    全球服务器 免实名服务器 高防服务器 站群服务器     #"
	echo "#         Telegram双向机器人：@NameQCBot            #"
	echo "===================================================="
    echo "=============================================================="
    echo " 安装完成"
    echo "=============================================================="
    echo " 服务器 IP    : ${PUBLIC_IP}"
    echo " 预共享密钥   : ${mypsk}"
    echo " 用户名       : ${username}"
    echo " 密码         : ${password}"
    echo " 客户端网段   : ${iprange}.0/24"
    echo
    echo " 管理命令: l2tp -l 列表 | -a 添加 | -d 删除 | -m 改密"
    echo " 安装日志: ${LOG}"
    echo "=============================================================="
}

l2tp_install() {
    rootness
    detect_os
    get_network_info
    check_tun
    disable_selinux
    preinstall
    install_packages
    fix_nss_crypto_policy
    config_ipsec
    config_xl2tpd
    config_sysctl
    config_firewall
    start_services
    finally
}

# -------------------------- 用户管理 --------------------------
require_chap() {
    [ -f /etc/ppp/chap-secrets ] || die "未找到 /etc/ppp/chap-secrets，请先执行安装"
}

user_exists() {
    awk -v u="$1" '$1 == u {found=1} END {exit !found}' /etc/ppp/chap-secrets
}

list_users() {
    require_chap
    printf "%-24s %s\n" "USERNAME" "PASSWORD"
    printf "%-24s %s\n" "------------------------" "--------"
    grep -v '^#' /etc/ppp/chap-secrets | awk '{printf "%-24s %s\n", $1, $3}'
}

add_user() {
    require_chap
    local user pass tmppass
    while :; do
        read -r -p "请输入用户名: " user
        [ -n "$user" ] || { echo "用户名不能为空"; continue; }
        if user_exists "$user"; then
            echo "用户名 (${user}) 已存在，请换一个。"
        else
            break
        fi
    done
    pass="$(rand 16)"
    read -r -p "密码 [回车则随机生成]: " tmppass
    pass="${tmppass:-$pass}"
    printf '%s\tl2tpd\t%s\t*\n' "$user" "$pass" >> /etc/ppp/chap-secrets
    echo "已添加用户: ${user} / ${pass}"
}

del_user() {
    require_chap
    local user tmp
    while :; do
        read -r -p "请输入要删除的用户名: " user
        [ -n "$user" ] || { echo "用户名不能为空"; continue; }
        user_exists "$user" && break
        echo "用户 (${user}) 不存在，请重新输入。"
    done
    tmp="$(mktemp)"
    awk -v u="$user" '$1 != u' /etc/ppp/chap-secrets > "$tmp" \
        && cat "$tmp" > /etc/ppp/chap-secrets && rm -f "$tmp"
    echo "已删除用户: ${user}"
}

mod_user() {
    require_chap
    local user pass tmppass tmp
    while :; do
        read -r -p "请输入要改密的用户名: " user
        [ -n "$user" ] || { echo "用户名不能为空"; continue; }
        user_exists "$user" && break
        echo "用户 (${user}) 不存在，请重新输入。"
    done
    pass="$(rand 16)"
    read -r -p "新密码 [回车则随机生成]: " tmppass
    pass="${tmppass:-$pass}"
    tmp="$(mktemp)"
    awk -v u="$user" '$1 != u' /etc/ppp/chap-secrets > "$tmp" \
        && cat "$tmp" > /etc/ppp/chap-secrets && rm -f "$tmp"
    printf '%s\tl2tpd\t%s\t*\n' "$user" "$pass" >> /etc/ppp/chap-secrets
    echo "已修改用户 ${user} 的密码为: ${pass}"
}

usage() {
    echo "用法: $(basename "$0") [install|-l|--list|-a|--add|-d|--del|-m|--mod|-h|--help]"
    echo "  install      安装并配置 VPN（默认）"
    echo "  -l, --list   列出所有用户"
    echo "  -a, --add    添加用户"
    echo "  -d, --del    删除用户"
    echo "  -m, --mod    修改用户密码"
    echo "  -h, --help   显示帮助"
}

# -------------------------- 主流程 --------------------------
action="$1"
if [ -z "$action" ] && [ "$(basename "$0")" != "l2tp" ]; then
    action="install"
fi

case "$action" in
    install)    l2tp_install 2>&1 | tee -a "$LOG" ;;
    -l|--list)  list_users ;;
    -a|--add)   add_user ;;
    -d|--del)   del_user ;;
    -m|--mod)   mod_user ;;
    -h|--help)  usage ;;
    *)          usage; exit 1 ;;
esac
