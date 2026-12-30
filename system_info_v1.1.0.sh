#!/bin/bash
# ======================================================================
# Author: 魏姚 | Email: qluogxbd@gmail.com
# Original: 2025-02-15 / 1.0.3
# Version: 1.1.0 (2026-12-30)
# Description: 系统初始化与数据库实验环境优化，优先适配 Anolis OS 8.10
# 保留原作者及菜单编号；默认不删除业务数据、不关闭安全功能、不覆盖发行版源。
# ======================================================================
# 兼容 sh system_info.sh（必须在 Bash 专有语法之前）。
if [ -z "${BASH_VERSION:-}" ]; then exec /bin/bash "$0" "$@"; fi
set +o posix
set -o pipefail
export LC_ALL=C
umask 077
VERSION_NUMBER=1.1.0
OS_TYPE=unknown VERSION_ID=unknown PM= FAMILY= BACKUP_DIR=

info(){ printf '[INFO] %s\n' "$*"; }
ok(){ printf '[ OK ] %s\n' "$*"; }
warn(){ printf '[WARN] %s\n' "$*" >&2; }
err(){ printf '[FAIL] %s\n' "$*" >&2; }
have(){ command -v "$1" >/dev/null 2>&1; }
ask(){ local answer; read -r -p "$1 [y/N]: " answer || return 1; [[ $answer == y || $answer == Y ]]; }
new_backup(){
    mkdir -p /var/backups/system_info || return 1
    BACKUP_DIR=$(mktemp -d /var/backups/system_info/"$(date +%Y%m%d-%H%M%S)".XXXXXX) || return 1
    info "备份目录：$BACKUP_DIR"
}
backup(){ local p=$1; [[ -e $p || -L $p ]] || return 0; cp -a --parents -- "$p" "$BACKUP_DIR/"; }
restore(){ local p=$1; if [[ -e $BACKUP_DIR$p || -L $BACKUP_DIR$p ]]; then cp -a --remove-destination -- "$BACKUP_DIR$p" "$p"; else rm -f -- "$p"; fi; }
write_file(){ # stdin -> file; 保留已有文件权限/属主，并尽量恢复 SELinux 上下文
    local p=$1 tmp
    tmp=$(mktemp "${p%/*}/.system-info.XXXXXX") || return 1
    if ! cat > "$tmp"; then rm -f "$tmp"; return 1; fi
    if [[ -e $p ]]; then chmod --reference="$p" "$tmp" && chown --reference="$p" "$tmp" || { rm -f "$tmp"; return 1; }; else chmod 0644 "$tmp" || { rm -f "$tmp"; return 1; }; fi
    # 避免悄悄替换符号链接。
    if [[ -L $p ]]; then rm -f "$tmp"; err "拒绝覆盖符号链接 $p"; return 1; fi
    mv -f -- "$tmp" "$p" || { rm -f "$tmp"; return 1; }
    if have restorecon; then restorecon "$p" >/dev/null 2>&1 || warn "restorecon $p 失败"; fi
    return 0
}
detect_os(){
    local ID= VERSION_ID= ID_LIKE= PRETTY_NAME=
    if [[ -r /etc/os-release ]]; then . /etc/os-release
    elif [[ -r /etc/centos-release ]]; then ID=centos; VERSION_ID=$(grep -oE '[0-9]+(\.[0-9]+)+' /etc/centos-release | head -1)
    elif [[ -r /etc/kylin-release ]]; then ID=kylin; fi
    OS_TYPE=${ID:-unknown}; OS_VERSION=${VERSION_ID:-unknown}; OS_PRETTY=${PRETTY_NAME:-$OS_TYPE $OS_VERSION}
    case $OS_TYPE in
        anolis|centos|rhel|rocky|almalinux|kylin|opencloudos|ol|alinux|fedora|openeuler)
            FAMILY=rpm; if have dnf; then PM=dnf; elif have yum; then PM=yum; fi ;;
        ubuntu|debian) FAMILY=deb; if have apt-get; then PM=apt-get; fi ;;
        *) err "未识别发行版：$OS_TYPE；不自动修改系统"; return 1 ;;
    esac
    [[ -n $PM ]] || { err '未找到包管理器'; return 1; }
    if [[ $OS_TYPE == centos && ${OS_VERSION%%.*} == 6 ]]; then warn 'CentOS 6 已停止维护，现代 systemd/chrony 功能仅尽力兼容。'; fi
    return 0
}

# ------------------ 软件源与软件安装 ------------------
repo_check(){
    local output rc
    info "检测 $OS_TYPE $OS_VERSION 的现有 $PM 软件源（不修改 repo 文件）"
    if [[ $PM == dnf ]]; then
        output=$(dnf -q repolist --enabled 2>&1); rc=$?; printf '%s\n' "$output"
        ((rc==0)) && grep -Eq '^repo id[[:space:]]+' <<< "$output" && awk '/^repo id[[:space:]]/{f=1;next} f&&NF{n++} END{exit !(n>0)}' <<< "$output" || { err '无可用的启用仓库，或 repolist 失败'; return 1; }
        dnf --setopt=timeout=10 --setopt=retries=1 '--setopt=*.skip_if_unavailable=False' --refresh makecache || { err 'DNF 元数据刷新失败，请检查网络、DNS、时间、证书及仓库配置'; return 1; }
    elif [[ $PM == yum ]]; then
        output=$(yum repolist enabled 2>&1); rc=$?; printf '%s\n' "$output"
        ((rc==0)) && ! grep -Eq '^repolist:[[:space:]]*0[[:space:]]*$' <<< "$output" || { err 'YUM 仓库不可用'; return 1; }
        yum --setopt=timeout=10 --setopt=retries=1 '--setopt=*.skip_if_unavailable=False' makecache || return 1
    else
        apt-get -o Acquire::Retries=1 -o Acquire::http::Timeout=15 -o Acquire::https::Timeout=15 -o APT::Update::Error-Mode=any update || return 1
    fi
    ok '软件源检测通过（元数据可获取，不代表所有软件包均存在）'
}
set_yum_repo(){
    if repo_check; then ok '保留当前发行版软件源，无需重新配置'; return 0; fi
    if [[ $OS_TYPE == anolis ]]; then
        warn 'Anolis OS 优先使用系统自带 BaseOS/AppStream 等仓库，不替换为 CentOS/RHEL 源。'
        rpm -q anolis-release || true
        rpm -V anolis-release || true
        ls -l /etc/yum.repos.d/ 2>/dev/null || true
        info '若原生源损坏，可使用匹配版本的安装 ISO / anolis-release RPM 恢复；不自动混源。'
        return 1
    fi
    warn '保留旧源。CentOS EOL 系统请使用匹配发行版本的归档源；Ubuntu 请使用当前代号对应的源。'
    info '本版本不自动下载或覆盖第三方 repo；修复原生源后重新执行检测。'
    return 1
}
installed(){ if [[ $FAMILY == rpm ]]; then rpm -q "$1" >/dev/null 2>&1; else [[ $(dpkg-query -W -f='${Status}' "$1" 2>/dev/null) == 'install ok installed' ]]; fi; }
install_packages(){ local p; local -a need=(); for p in "$@"; do installed "$p" || need+=("$p"); done; ((${#need[@]})) || { ok '所需软件包已安装'; return 0; }; "$PM" install -y "${need[@]}"; }
install_optional(){ local p failed=0; for p in "$@"; do installed "$p" && continue; if ! "$PM" install -y "$p"; then warn "可选软件包未安装：$p"; failed=1; fi; done; return "$failed"; }
set_epel_repo(){
    if [[ $OS_TYPE == anolis ]]; then
        info 'Anolis 8 优先使用发行版自己的扩展仓库，不默认配置 EPEL。'
        ask '是否尝试安装 Anolis 官方扩展仓库 anolis-epao-release？' || return 0
        install_packages anolis-epao-release && repo_check
    elif [[ $FAMILY == rpm ]]; then
        if [[ $OS_TYPE == kylin || $OS_TYPE == openeuler || $OS_TYPE == fedora ]]; then warn '不自动引入其他发行版 EPEL 源，请使用厂商支持的扩展仓库'; return 1; fi
        ask '是否从现有源安装 epel-release（不强制覆盖已有仓库）？' || return 0
        install_packages epel-release && repo_check
    else info 'APT 系统不使用 EPEL'; fi
}
install_system_base_software(){
    local -a base optional
    if [[ $FAMILY == rpm ]]; then
        base=(vim-enhanced net-tools iproute wget curl unzip tar rsync chrony)
        optional=(lrzsz dos2unix tree screen bind-utils tcpdump)
    else
        base=(vim net-tools iproute2 wget curl unzip tar rsync chrony)
        optional=(lrzsz dos2unix tree screen dnsutils tcpdump)
    fi
    install_packages "${base[@]}" || { err '基础软件安装失败'; return 1; }
    install_optional "${optional[@]}" || { warn '基础软件已安装，但部分可选软件失败'; return 1; }
    ok '基础及可选软件安装完成'
}
install_system_other_software(){
    if [[ $FAMILY == rpm ]]; then
        install_packages gcc gcc-c++ make cmake git openssl-devel libxml2-devel ncurses-devel zlib-devel autoconf automake || return 1
        if [[ ${OS_VERSION%%.*} == 6 || ( $OS_TYPE == centos && ${OS_VERSION%%.*} == 7 ) ]]; then install_optional python-devel mtr telnet sysstat; else install_optional python3-devel mtr telnet sysstat; fi
    else
        install_packages build-essential cmake git libssl-dev libxml2-dev libncurses-dev zlib1g-dev autoconf automake python3-dev || return 1
        install_optional mtr-tiny telnet sysstat
    fi
}

# ------------------ 网络：输入校验与后端选择 ------------------
ipv4_int(){ local v=$1 a b c d x; [[ $v =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1; IFS=. read -r a b c d <<< "$v"; for x in "$a" "$b" "$c" "$d"; do ((10#$x<=255)) || return 1; [[ $x == 0 || $x != 0* ]] || return 1; done; printf '%u\n' "$(( (10#$a<<24) | (10#$b<<16) | (10#$c<<8) | 10#$d ))"; }
mask_prefix(){ local m=$1 n i count=0 zero=0 bit; if [[ $m =~ ^[0-9]{1,2}$ ]]; then ((10#$m>=1 && 10#$m<=32)) || return 1; printf '%s\n' "$((10#$m))"; return; fi; n=$(ipv4_int "$m") || return 1; for ((i=31;i>=0;i--)); do bit=$(( (n>>i)&1 )); if ((bit)); then ((zero==0)) || return 1; count=$((count+1)); else zero=1; fi; done; ((count>0)) || return 1; printf '%s\n' "$count"; }
valid_host_ip(){ local n mask host; n=$(ipv4_int "$1") || return 1; ((n>0 && n<3758096384 && (n>>24)!=127 && (n>>24)!=0)) || return 1; if (($2<31)); then mask=$(( (1<<(32-$2))-1 )); host=$((n&mask)); ((host!=0 && host!=mask)) || return 1; fi; }
network_nm(){
    local dev=$1 addr=$2 gw=$3 dns=$4 uuid kind existing
    kind=$(nmcli -g GENERAL.TYPE device show "$dev") || return 1
    [[ $kind == ethernet ]] || { err '仅自动修改普通 Ethernet 网卡；bond/bridge/VLAN 请人工配置'; return 1; }
    uuid=$(nmcli -t -f UUID,DEVICE connection show --active | awk -F: -v dev="$dev" '$2==dev{print $1}') || return 1
    if [[ $uuid == *$'\n'* ]]; then err '发现多个活跃连接，拒绝猜测 profile'; return 1; fi
    if [[ -z $uuid || $uuid == -- ]]; then
        nmcli -f NAME,UUID,TYPE,DEVICE connection show
        read -r -p '网卡未激活，请输入对应已有 Ethernet 连接的 UUID（空则取消）：' uuid || return 1
        [[ $uuid =~ ^[0-9a-fA-F-]{36}$ ]] || return 1
        existing=$(nmcli -g connection.interface-name connection show uuid "$uuid") || return 1
        [[ $existing == "$dev" ]] || { err '连接没有明确绑定到所选网卡，拒绝修改'; return 1; }
    fi
    [[ $(nmcli -g connection.type connection show uuid "$uuid") == 802-3-ethernet ]] || { err '不是普通 Ethernet profile'; return 1; }
    local master
    master=$(nmcli -g connection.master connection show uuid "$uuid" 2>/dev/null) || return 1
    [[ -z $master || $master == -- ]] || { err '该连接属于 bond/bridge 等上层设备'; return 1; }
    new_backup || return 1
    backup /etc/NetworkManager/system-connections && backup /etc/sysconfig/network-scripts || return 1
    nmcli connection show uuid "$uuid" > "$BACKUP_DIR/nm-profile-before.txt" || return 1
    # 拒绝覆盖复杂静态路由和策略路由；普通 PVE 网卡由 NM 原地更新 profile。
    local routes rules oldaddr
    oldaddr=$(nmcli -g ipv4.addresses connection show uuid "$uuid") || return 1
    if [[ $oldaddr == *$'\n'* || $oldaddr == *,* ]]; then warn "该连接有多个静态 IPv4 地址：$oldaddr"; ask '确认用新地址替换所有现有 IPv4 地址？' || return 0; fi
    routes=$(nmcli -g ipv4.routes connection show uuid "$uuid") || return 1
    rules=$(nmcli -g ipv4.routing-rules connection show uuid "$uuid" 2>/dev/null) || rules=
    if [[ -n ${routes//--/} || -n ${rules//--/} ]]; then warn '该 profile 存在自定义路由/策略路由，请先人工核对；本脚本不修改'; return 1; fi
    local never=no; [[ -z $gw ]] && never=yes
    nmcli connection modify uuid "$uuid" connection.autoconnect yes ipv4.method manual ipv4.addresses "$addr" ipv4.gateway "$gw" ipv4.dns "$dns" ipv4.ignore-auto-dns yes ipv4.never-default "$never" || return 1
    ok "已保存持久化 profile：$uuid；其他网卡及 IPv6 配置不修改"
    if [[ -d /etc/cloud/cloud.cfg.d ]]; then warn '若使用 PVE Cloud-Init 管理网络，重启后可能覆盖配置，请核对 Cloud-Init 设置'; fi
    printf '生效命令：nmcli connection up uuid %s ifname %s\n' "$uuid" "$dev"
    if [[ -n ${SSH_CONNECTION:-}${SSH_TTY:-} ]]; then warn '检测到 SSH 会话，不自动激活；请在 PVE 控制台执行上述命令'; return 0; fi
    if ask '是否立即激活此连接（可能短暂断网）？'; then nmcli connection up uuid "$uuid" ifname "$dev" || { err '激活失败，原配置见备份目录，请从控制台恢复'; return 1; }; ip -br address show dev "$dev"; ip -4 route show dev "$dev"; fi
}
network_ifcfg(){
    local dev=$1 addr=$2 gw=$3 dns=$4 p tmp d1 d2
    p=/etc/sysconfig/network-scripts/ifcfg-$dev
    [[ -f $p && ! -L $p ]] || { err "没有现有 ifcfg：$p，拒绝创建猜测配置"; return 1; }
    if grep -Eq '^[[:space:]]*(MASTER|SLAVE|BRIDGE|BONDING_OPTS|TEAM_MASTER|VLAN)[[:space:]]*=' "$p" || [[ -e /etc/sysconfig/network-scripts/route-$dev || -e /etc/sysconfig/network-scripts/rule-$dev ]]; then err '复杂网卡/路由，拒绝自动修改'; return 1; fi
    new_backup && backup "$p" || return 1
    tmp=$(mktemp) || return 1
    read -r d1 d2 <<< "$dns"
    if ! awk '!/^[[:space:]]*(DEVICE|ONBOOT|BOOTPROTO|IPADDR[0-9]*|PREFIX[0-9]*|NETMASK[0-9]*|GATEWAY[0-9]*|DNS[0-9]+|PEERDNS|DEFROUTE)[[:space:]]*=/' "$p" > "$tmp"; then rm -f "$tmp"; return 1; fi
    { printf '\nDEVICE=%s\nONBOOT=yes\nBOOTPROTO=none\nIPADDR=%s\nPREFIX=%s\nPEERDNS=no\n' "$dev" "${addr%/*}" "${addr#*/}"; if [[ -n $gw ]]; then printf 'GATEWAY=%s\nDEFROUTE=yes\n' "$gw"; else printf 'DEFROUTE=no\n'; fi; [[ -z $d1 ]] || printf 'DNS1=%s\n' "$d1"; [[ -z $d2 ]] || printf 'DNS2=%s\n' "$d2"; } >> "$tmp"
    if ! write_file "$p" < "$tmp"; then rm -f "$tmp"; return 1; fi; rm -f "$tmp"
    ok "已保存 $p；未重启网络。请在控制台重启所选网卡或虚拟机。"
}
network_netplan(){
    local dev=$1 addr=$2 gw=$3 dns=$4
    have python3 && python3 -c 'import yaml' 2>/dev/null || { err '需要 python3 和 PyYAML（python3-yaml）；未修改网络'; return 1; }
    new_backup && backup /etc/netplan || return 1
    # 精确匹配单一现有 ethernets 条目，拒绝 match/set-name/跨文件复杂合并。
    local p
    p=$(python3 - "$dev" "$addr" "$gw" "$dns" <<'PY'
import glob, os, sys, tempfile, yaml, stat
name, address, gateway, dns = sys.argv[1:]
found=[]; complex_config=False
for p in sorted(glob.glob('/etc/netplan/*.yaml')+glob.glob('/etc/netplan/*.yml')):
    with open(p) as f: data=yaml.safe_load(f) or {}
    net=data.get('network',{}) or {}
    for k,v in (net.get('ethernets',{}) or {}).items():
        v=v or {}
        if k==name: found.append((p,data,v))
        if 'match' in v or 'set-name' in v: complex_config=True
    for section in ('bridges','bonds','vlans','vrfs'):
        for v in (net.get(section,{}) or {}).values():
            v=v or {}
            if name in (v.get('interfaces',[]) or []) or v.get('link')==name: complex_config=True
if complex_config or len(found)!=1:
    sys.exit('Netplan 存在复杂匹配/上层接口，或没有唯一网卡条目；拒绝自动修改')
p,data,v=found[0]
if os.path.islink(p): sys.exit('拒绝覆盖符号链接')
if v.get('routing-policy'): sys.exit('存在策略路由，拒绝覆盖')
# 接受已有的普通 IPv4 默认路由（含脚本自己上次写入的路由）；复杂路由不动。
old_routes=v.get('routes',[]) or []
keep_routes=[]; defaults=0
for route in old_routes:
    if not isinstance(route,dict): sys.exit('复杂 routes 格式，请人工修改')
    dest=str(route.get('to','')); via=str(route.get('via',''))
    if dest in ('default','0.0.0.0/0') and via and ':' not in via and set(route)<= {'to','via'}:
        defaults+=1
    elif ':' in dest or (dest=='default' and ':' in via):
        keep_routes.append(route)
    else: sys.exit('存在自定义 IPv4 路由，拒绝覆盖')
if defaults>1: sys.exit('存在多条 IPv4 默认路由，拒绝覆盖')
# 保留 IPv6 静态地址、IPv6 DNS、其他网卡和未涉及的属性。
v['dhcp4']=False
old=v.get('addresses',[]) or []
if any(not isinstance(x,str) for x in old): sys.exit('复杂 addresses 格式，请人工修改')
v['addresses']=[x for x in old if ':' in x]+[address]
v.pop('gateway4',None); v.pop('dhcp4-overrides',None)
if gateway: keep_routes.append({'to':'default','via':gateway})
if keep_routes: v['routes']=keep_routes
else: v.pop('routes',None)
ns=v.get('nameservers',{}) or {}
ns['addresses']=[x for x in (ns.get('addresses',[]) or []) if ':' in str(x)]+dns.split()
v['nameservers']=ns
s=os.stat(p); fd,tmp=tempfile.mkstemp(prefix='.system-info-',dir=os.path.dirname(p))
try:
    with os.fdopen(fd,'w') as f: yaml.safe_dump(data,f,default_flow_style=False,allow_unicode=True,sort_keys=False)
    os.chmod(tmp,0o600); os.chown(tmp,s.st_uid,s.st_gid); os.replace(tmp,p)
finally:
    if os.path.exists(tmp): os.unlink(tmp)
print(p)
PY
) || return 1
    if ! netplan generate; then restore "$p"; netplan generate || true; err 'Netplan 校验失败，已尝试恢复原文件'; return 1; fi
    ok "已保存 $p（YAML 注释可能被重新序列化）；未应用网络"
    warn '如果文件由 cloud-init 管理，重启后可能被覆盖，请核实 cloud-init 配置。'
    if [[ -n ${SSH_CONNECTION:-}${SSH_TTY:-} ]]; then warn 'SSH 会话不自动应用；请在 PVE 控制台执行 netplan try'; return 0; fi
    if ask '是否立即使用 netplan try 测试配置？'; then
        if ! netplan try --timeout 60; then restore "$p"; netplan generate || true; err '未确认网络变更，已尝试恢复原文件'; return 1; fi
    fi
}
set_static_ip(){
    local dev addr ip prefix gw dns1 dns2 dns n g mask other
    ip -br link 2>/dev/null || ip link show
    ip -4 addr show; ip -4 route show
    read -r -p '网卡名称（如 ens18、eth0、enp1s0；q 返回）：' dev || return 1
    [[ $dev == q ]] && return 0
    [[ $dev =~ ^[a-zA-Z0-9_.-]{1,15}$ && $dev != lo && -e /sys/class/net/$dev ]] || { err '网卡不存在或不允许修改'; return 1; }
    if [[ -e /sys/class/net/$dev/master || -e /sys/class/net/$dev/bridge || -e /sys/class/net/$dev/bonding || -e /proc/net/vlan/$dev ]]; then err '复杂网卡不自动修改'; return 1; fi
    read -r -p 'IPv4 地址（如 192.168.1.50/24 或 192.168.1.50）：' addr || return 1
    ip=${addr%/*}; if [[ $addr == */* ]]; then prefix=${addr#*/}; else read -r -p '前缀或子网掩码（24 或 255.255.255.0）：' prefix || return 1; fi
    prefix=$(mask_prefix "$prefix") && valid_host_ip "$ip" "$prefix" || { err 'IP 或子网掩码非法'; return 1; }
    read -r -p 'IPv4 网关（留空则不设置默认路由）：' gw || return 1
    if [[ -n $gw ]]; then
        valid_host_ip "$gw" "$prefix" || { err '网关地址非法'; return 1; }
        n=$(ipv4_int "$ip"); g=$(ipv4_int "$gw"); mask=$(( (4294967295 << (32-prefix)) & 4294967295 ))
        (( (n&mask)==(g&mask) && n!=g )) || { err '网关不在同一子网或与本机 IP 相同；/32 或 on-link 特殊路由请人工配置'; return 1; }
        other=$(ip -4 route show default | awk -v d="$dev" '{for(i=1;i<NF;i++)if($i=="dev" && $(i+1)!=d)print}')
        if [[ -n $other ]]; then printf '%s\n' "$other"; ask '其他网卡已有默认路由，仍然配置本接口网关？' || return 0; fi
    fi
    read -r -p 'DNS1（留空表示不配置）：' dns1 || return 1
    read -r -p 'DNS2（可留空）：' dns2 || return 1
    for n in "$dns1" "$dns2"; do [[ -z $n ]] || valid_host_ip "$n" 32 || { err 'DNS 地址非法'; return 1; }; done
    dns="$dns1${dns1:+${dns2:+ }}$dns2"
    info "网卡=$dev 地址=$ip/$prefix 网关=${gw:-无} DNS=${dns:-无}"
    ask '确认写入持久化网络配置？' || return 0
    # Ubuntu 的 Netplan 是配置源，即使后端为 NetworkManager 也优先修改 Netplan。
    if [[ $FAMILY == deb ]] && have netplan && [[ -d /etc/netplan ]]; then network_netplan "$dev" "$ip/$prefix" "$gw" "$dns"
    elif have nmcli && have systemctl && systemctl is-active --quiet NetworkManager; then network_nm "$dev" "$ip/$prefix" "$gw" "$dns"
    elif [[ $FAMILY == rpm ]]; then network_ifcfg "$dev" "$ip/$prefix" "$gw" "$dns"
    else err '未找到受支持的网络配置后端'; return 1; fi
}

# ------------------ Chrony ------------------
chrony_status(){
    have chronyc || { err '未安装 chrony'; return 1; }
    local src track svc=chronyd
    [[ $FAMILY == deb ]] && svc=chrony
    if have systemctl; then systemctl is-active "$svc" || return 1; else service "$svc" status || return 1; fi
    src=$(chronyc -n sources 2>&1) || { printf '%s\n' "$src"; return 1; }; printf '%s\n' "$src"
    track=$(chronyc tracking 2>&1) || { printf '%s\n' "$track"; return 1; }; printf '%s\n' "$track"
    grep -Eq '^\^\*' <<< "$src" && grep -Eq '^Leap status[[:space:]]*:[[:space:]]*Normal' <<< "$track" || { warn '尚未选定有效 NTP server（^*），或 Leap status 非 Normal'; return 1; }
    ok 'Chrony 时钟源同步正常'
}
service_present(){ local state; state=$(systemctl show -p LoadState --value "$1" 2>/dev/null) || return 1; [[ $state == loaded || $state == masked ]]; }
set_ntp_server(){
    local svc=chronyd conf=/etc/chrony.conf ntps line s step=no old
    local -a servers stopped=() enabled_before=()
    [[ $FAMILY == deb ]] && { svc=chrony; conf=/etc/chrony/chrony.conf; }
    if ! installed chrony; then install_packages chrony || return 1; fi
    [[ -f $conf && ! -L $conf ]] || { err "缺少常规 Chrony 配置文件 $conf"; return 1; }
    if chrony_status; then ask '现有 Chrony 已同步，是否仍要更换时间源？' || return 0; fi
    read -r -p 'NTP 服务器（空格分隔；回车使用 ntp.aliyun.com ntp.tencent.com；可填 PVE/内网 IP）：' ntps || return 1
    [[ -n $ntps ]] || ntps='ntp.aliyun.com ntp.tencent.com'
    read -r -a servers <<< "$ntps"
    ((${#servers[@]})) || return 1
    for s in "${servers[@]}"; do
        if [[ $s =~ ^[0-9.]+$ ]]; then ipv4_int "$s" >/dev/null || { err "无效 NTP IP：$s"; return 1; }
        elif [[ ! $s =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]{0,251}[a-zA-Z0-9])?$ || $s == *..* ]]; then err "无效 NTP 地址：$s（支持主机名/IPv4）"; return 1; fi
    done
    if grep -Eq '^[[:space:]]*(allow|local|peer|refclock|include|confdir|sourcedir|bindaddress)[[:space:]]' "$conf"; then warn '现有配置含服务端/外部片段等选项；本操作将改为独立 NTP 客户端配置。'; ask '确认替换此配置（已备份机制）？' || return 0; fi
    if ask '确认本机为新建实验机且允许启动初期校正时间（makestep 1.0 3）？'; then step=yes; else info '不主动配置时间跳变；较大偏差可能需要更久才能校正'; fi
    new_backup && backup "$conf" && backup /etc/crontab || return 1
    # 不使用 local stratum，避免将未同步的本机误判为正常 NTP 源。
    if ! { printf '# Managed by system_info %s\n' "$VERSION_NUMBER"; for s in "${servers[@]}"; do printf 'server %s iburst\n' "$s"; done; printf 'driftfile /var/lib/chrony/drift\nrtcsync\n'; [[ $step != yes ]] || printf 'makestep 1.0 3\n'; printf 'logdir /var/log/chrony\n'; } | write_file "$conf"; then return 1; fi
    # 仅移除原 1.0.3 写入的每五分钟 ntpdate 任务；其余任务原样保留。
    if [[ -f /etc/crontab ]] && grep -Eq '^[[:space:]]*\*/5[[:space:]]+\*[[:space:]]+\*[[:space:]]+\*[[:space:]]+\*[[:space:]]+root[[:space:]]+/usr/sbin/ntpdate[[:space:]]' /etc/crontab; then
        old=$(mktemp) || { restore "$conf"; return 1; }
        if ! awk '!/^[[:space:]]*\*\/5[[:space:]]+\*[[:space:]]+\*[[:space:]]+\*[[:space:]]+\*[[:space:]]+root[[:space:]]+\/usr\/sbin\/ntpdate[[:space:]]/' /etc/crontab > "$old" || ! write_file /etc/crontab < "$old"; then rm -f "$old"; restore "$conf"; return 1; fi
        rm -f "$old"; info '已移除旧版脚本添加的 ntpdate 定时任务'
    fi
    if have systemctl; then
        for s in ntpd.service ntp.service ntpsec.service systemd-timesyncd.service; do
            service_present "$s" || continue
            if systemctl is-active --quiet "$s"; then stopped+=("$s"); fi
            if systemctl is-enabled --quiet "$s" 2>/dev/null; then enabled_before+=("$s"); fi
            if ! systemctl disable --now "$s"; then warn "无法关闭冲突服务 $s"; restore "$conf"; restore /etc/crontab; for s in "${enabled_before[@]}"; do systemctl enable "$s" || true; done; for s in "${stopped[@]}"; do systemctl start "$s" || true; done; return 1; fi
        done
        if ! systemctl enable "$svc" || ! systemctl restart "$svc"; then
            err 'Chrony 服务启动失败，尝试恢复原始配置'; restore "$conf"; restore /etc/crontab
            systemctl stop "$svc" || true
            if ((${#stopped[@]}==0)); then systemctl start "$svc" || true; fi
            for s in "${enabled_before[@]}"; do systemctl enable "$s" || true; done
            for s in "${stopped[@]}"; do systemctl start "$s" || true; done
            return 1
        fi
    else
        if have chkconfig; then chkconfig ntpd off 2>/dev/null || true; service ntpd stop 2>/dev/null || true; chkconfig "$svc" on || return 1; fi
        if ! service "$svc" restart; then restore "$conf"; restore /etc/crontab; return 1; fi
    fi
    info '等待 Chrony 选源（最多约 60 秒），不通过 ping 判断 NTP 可用性'
    chronyc burst 4/4 >/dev/null 2>&1 || true
    chronyc waitsync 12 0 0 5 || warn '同步等待超时；已保留配置以便继续排查'
    if ! chrony_status; then warn '检查 DNS、UDP 123、PVE 防火墙和 NTP 服务；可改为内网时钟源。'; return 1; fi
    if grep -R -nE '^[^#]*ntpdate([[:space:]]|$)' /etc/cron.d /var/spool/cron 2>/dev/null; then warn '发现其他 ntpdate 定时任务，请人工核对，未删除'; fi
    return 0
}

# ------------------ 其他系统设置 ------------------
set_hostname(){ local h; read -r -p '新主机名（例如 ob-manager；留空取消）：' h || return 1; [[ -n $h ]] || return 0; [[ ${#h} -le 63 && $h =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?$ ]] || { err '仅接受合法的单段主机名'; return 1; }; new_backup && backup /etc/hostname && backup /etc/sysconfig/network || return 1; if have hostnamectl; then hostnamectl set-hostname "$h"; else err '此系统请手工持久化主机名'; return 1; fi; }
set_timezone(){ local tz; read -r -p '时区（默认 Asia/Shanghai）：' tz || return 1; tz=${tz:-Asia/Shanghai}; [[ $tz != /* && $tz != *..* && -f /usr/share/zoneinfo/$tz ]] || { err '无效时区'; return 1; }; have timedatectl || { err '没有 timedatectl，需人工设置'; return 1; }; new_backup && backup /etc/localtime && backup /etc/timezone || return 1; timedatectl set-timezone "$tz"; }
set_locale(){
    if ! locale -a | grep -Eiq '^en_US\.(utf8|utf-8)$'; then
        if [[ $FAMILY == rpm ]]; then if [[ ${OS_VERSION%%.*} == 6 || ( $OS_TYPE == centos && ${OS_VERSION%%.*} == 7 ) ]]; then install_packages glibc-common || return 1; else install_packages glibc-langpack-en || return 1; fi
        else install_packages locales && locale-gen en_US.UTF-8 || return 1; fi
    fi
    locale -a | grep -Eiq '^en_US\.(utf8|utf-8)$' || { err 'en_US.UTF-8 尚不可用'; return 1; }
    new_backup && backup /etc/locale.conf && backup /etc/default/locale || return 1
    if [[ $FAMILY == deb ]]; then update-locale LANG=en_US.UTF-8; elif have localectl; then localectl set-locale LANG=en_US.UTF-8; else err '需要人工修改旧版系统 locale'; return 1; fi
}
set_selinux(){
    [[ -f /etc/selinux/config ]] && have getenforce || { info '未启用 SELinux 或不适用'; return 0; }
    warn '关闭 SELinux 降低安全性，仅限隔离实验机。'; ask '确认禁用 SELinux（永久设置可能需要重启）？' || return 0
    new_backup && backup /etc/selinux/config || return 1
    local temp; temp=$(mktemp) || return 1
    awk '!/^[[:space:]]*SELINUX[[:space:]]*=/{print} END{print "SELINUX=disabled"}' /etc/selinux/config > "$temp" && write_file /etc/selinux/config < "$temp" || { rm -f "$temp"; return 1; }; rm -f "$temp"
    if [[ $(getenforce) == Enforcing ]]; then setenforce 0 || { restore /etc/selinux/config; return 1; }; fi
    ok '已设置永久禁用；当前状态如下'; getenforce
}
set_firewall(){
    warn '关闭防火墙可能暴露 SSH、数据库和管理端口；不会清空 iptables/nftables 规则。'
    ask '确认只在隔离实验机关闭系统防火墙？' || return 0
    if have systemctl && service_present firewalld.service; then systemctl disable --now firewalld
    elif have ufw; then ufw disable
    else warn '没有检测到 firewalld 或 ufw，不修改其他防火墙'; return 1; fi
}
set_ssh(){
    local p=/etc/ssh/sshd_config port= temp svc=sshd effective
    have sshd && [[ -f $p && ! -L $p ]] && have systemctl || { err '不支持当前 SSH 配置方式'; return 1; }
    [[ $FAMILY == deb ]] && svc=ssh
    if [[ ${1:-} != auto ]] && ask '是否修改 SSH 端口（仅建议控制台操作）？'; then
        [[ -z ${SSH_CONNECTION:-}${SSH_TTY:-} ]] || { err 'SSH 会话中不自动修改端口，请使用控制台'; return 1; }
        read -r -p '新端口（1024-65535）：' port || return 1
        [[ $port =~ ^[0-9]{4,5}$ ]] && ((10#$port>=1024 && 10#$port<=65535)) || { err '端口非法'; return 1; }
        port=$((10#$port)); warn '请先自行配置 SELinux 端口策略及防火墙放行；脚本不自动关闭安全机制。'; ask '确认已准备好新端口？' || return 0
    fi
    new_backup && backup "$p" || return 1
    temp=$(mktemp) || return 1
    # 将全局 UseDNS 放在文件开头，保持 Match 块及其他设置不变；端口仅在显式选择时修改。
    if ! awk -v port="$port" 'BEGIN{print "UseDNS no"; if(port!="") print "Port "port} /^[[:space:]]*[Mm][Aa][Tt][Cc][Hh][[:space:]]/{m=1} !m && tolower($1)=="usedns"{next} !m && port!="" && tolower($1)=="port"{next} {print}' "$p" > "$temp" || ! write_file "$p" < "$temp"; then rm -f "$temp"; return 1; fi; rm -f "$temp"
    if ! sshd -t || ! effective=$(sshd -T) || ! grep -qx 'usedns no' <<< "$effective" || { [[ -n $port ]] && ! grep -qx "port $port" <<< "$effective"; }; then restore "$p"; err 'SSH 配置检查失败或被 Include 等配置覆盖，已恢复'; return 1; fi
    if ! systemctl reload "$svc"; then restore "$p"; systemctl reload "$svc" || true; err 'SSH reload 失败，已尝试恢复'; return 1; fi
    ok 'SSH 配置已验证并 reload'
}
sysctl_optimize(){
    local p=/etc/sysctl.d/90-system-info-db.conf key value cur temp failed=0 k i
    local -a entries=('fs.aio-max-nr=1048576' 'net.core.somaxconn=4096' 'net.ipv4.tcp_max_syn_backlog=4096' 'net.core.netdev_max_backlog=4096' 'net.ipv4.tcp_syncookies=1' 'vm.swappiness=10') keys=() vals=() before=()
    have sysctl || return 1
    new_backup && mkdir -p /etc/sysctl.d && backup "$p" || return 1
    temp=$(mktemp) || return 1
    printf '# Managed by system_info; conservative database lab profile\n' > "$temp"
    for k in "${entries[@]}"; do key=${k%%=*}; value=${k#*=}; cur=$(sysctl -n "$key" 2>/dev/null) || { warn "跳过不支持参数 $key"; continue; }; [[ $cur =~ ^[0-9]+$ ]] || continue
        case $key in fs.aio-max-nr|net.core.somaxconn|net.ipv4.tcp_max_syn_backlog|net.core.netdev_max_backlog) ((cur>value)) && value=$cur;; esac
        printf '%s = %s\n' "$key" "$value" >> "$temp"; keys+=("$key"); vals+=("$value"); before+=("$cur")
    done
    if ! write_file "$p" < "$temp"; then rm -f "$temp"; return 1; fi; rm -f "$temp"
    for ((i=0;i<${#keys[@]};i++)); do sysctl -w "${keys[i]}=${vals[i]}" || { failed=1; break; }; done
    if ((failed)); then for ((i=0;i<${#keys[@]};i++)); do sysctl -w "${keys[i]}=${before[i]}" || warn "运行值恢复失败：${keys[i]}"; done; restore "$p"; err 'sysctl 应用失败，已尝试回滚'; return 1; fi
    if grep -R -nE '^[[:space:]]*net\.ipv4\.tcp_tw_recycle[[:space:]]*=' /etc/sysctl.conf /etc/sysctl.d 2>/dev/null; then warn '检测到旧版 tcp_tw_recycle 配置，请人工清理（新内核已移除）'; fi
    info '未修改 IP 转发、IPv6、TCP timestamps、全局端口范围或 hugepages；其他 sysctl 文件可能在重启时覆盖本设置。'
    ok "内核参数已应用：$p"
}
other_optimize(){
    local u p=/etc/security/limits.d/90-system-info-db.conf
    read -r -p '配置数据库用户资源限制（默认 admin）：' u || return 1; u=${u:-admin}
    [[ $u =~ ^[a-zA-Z_][a-zA-Z0-9_-]{0,30}$ ]] || { err '用户名非法'; return 1; }
    if ! id "$u" >/dev/null 2>&1; then warn "用户 $u 尚未创建；规则将在用户创建并重新登录后适用"; fi
    new_backup && mkdir -p /etc/security/limits.d && backup "$p" || return 1
    { printf '# Managed by system_info; PAM session limits\n'; printf '%s soft nofile 655350\n%s hard nofile 655350\n%s soft nproc 65535\n%s hard nproc 65535\n' "$u" "$u" "$u" "$u"; } | write_file "$p" || return 1
    ok '已设置数据库用户 PAM limits；重新登录后检查 ulimit，systemd/Docker 服务需另设 limits。'
}
clean_old_database_file(){
    local p; local -a pkgs=()
    warn '只检查已安装的 MySQL/MariaDB 服务端包；不搜索删除同名目录，不删除数据目录。'
    if [[ $FAMILY == rpm ]]; then while IFS= read -r p; do [[ -n $p ]] && pkgs+=("$p"); done < <(rpm -qa --qf '%{NAME}\n' | grep -Ei '^(mysql-server|mysql-community-server|mysql-commercial-server|mariadb-server|MariaDB-server|percona-server-server)(-[0-9.]+)?$' | sort -u)
    else while IFS= read -r p; do [[ -n $p ]] && pkgs+=("$p"); done < <(dpkg-query -W -f='${Package}\t${Status}\n' | awk -F '\t' '$2=="install ok installed" && $1 ~ /^(mysql-server|mysql-community-server|mariadb-server|percona-server-server)(-[0-9.]+)?$/ {print $1}') ; fi
    ((${#pkgs[@]})) || { ok '没有识别到常见数据库服务端包'; return 0; }
    printf '候选包：%s\n' "${pkgs[@]}"; warn '卸载可能停止数据库服务并删除依赖；请确认实例已备份并阅读包管理器事务。'
    ask '继续交由包管理器交互卸载（不 purge）？' || return 0
    "$PM" remove "${pkgs[@]}"
}

# ------------------ OceanBase 非破坏性预检查 ------------------
precheck(){
    local bad=0 p arch
    printf '\n===== %s | %s | %s =====\n' "$OS_PRETTY" "$(uname -r)" "$(uname -m)"
    free -h 2>/dev/null || true; df -hT; ip -4 addr show; ip -4 route show
    arch=$(uname -m)
    if [[ $arch == x86_64 || $arch == i?86 ]]; then if grep -qw avx /proc/cpuinfo; then ok 'CPU 支持 AVX'; else err '未检测到 AVX；PVE 检查宿主机并将 VM CPU 类型设为 host 后冷启动'; bad=1; fi; else info '非 x86 架构，AVX 不适用；请确认企业版安装包架构'; fi
    chrony_status || bad=1
    for p in /home /data/1 /data/log1 /log/1; do
        if have findmnt && findmnt -n -M "$p" >/dev/null 2>&1; then ok "独立挂载点：$p"; findmnt -n -M "$p"; elif [[ -d $p ]]; then warn "$p 存在但不是独立挂载点"; else info "$p 不存在（按实际安装规划决定是否创建）"; fi
    done
    info '当前进程文件句柄限制：'; ulimit -n; sysctl fs.aio-max-nr vm.swappiness 2>/dev/null || true
    if have getenforce; then info "SELinux: $(getenforce)"; fi
    if have systemctl && service_present firewalld.service; then systemctl is-active firewalld || true; fi
    if have docker; then info 'Docker 版本及数据目录（仅查询）：'; docker --version; docker info --format '{{.DockerRootDir}}' 2>/dev/null || true; fi
    info '此检查仅为本地部署辅助，不代替 OAT 官方全量预检。'
    return "$bad"
}
all_optimize(){
    local failed=0 f
    info '默认优化：保留软件源和安全机制；不会修改 IP、主机名、SSH 端口或卸载数据库。'
    ask '确认开始初始化？' || return 0
    # 源不通时仍继续不依赖安装包的步骤，最后报告失败。
    if set_yum_repo; then install_system_base_software || failed=1; else failed=1; warn '跳过常用软件安装；已安装的 Chrony 仍可尝试配置'; fi
    for f in set_timezone set_locale set_ntp_server sysctl_optimize; do if ! "$f"; then warn "步骤 $f 未完成"; failed=1; fi; done
    if ! set_ssh auto; then warn 'SSH 优化未完成'; failed=1; fi
    if ask '是否额外配置数据库用户 PAM limits？'; then other_optimize || failed=1; fi
    if ((failed)); then warn '初始化存在失败/未完成步骤，请检查以上输出'; return 1; fi
    ok '默认初始化步骤完成（未执行未授权的可选安全修改）'
}
menu(){ cat <<EOF
============================================================
 系统优化脚本 v$VERSION_NUMBER | $OS_PRETTY | $PM
============================================================
 [0]  设置静态网卡配置        [1]  设置主机名
 [2]  执行默认优化            [3]  关闭 SELinux（可选）
 [4]  关闭防火墙（可选）      [5]  优化 SSH 配置
 [6]  检测软件源/修复提示     [7]  扩展仓库（可选）
 [8]  安装系统常用软件        [9]  设置时区
 [10] 设置系统字符集          [11] 检测软件源连通性
 [12] 配置 Chrony 时钟源       [13] 系统内核优化
 [14] 安装系统扩展软件        [15] 数据库用户资源限制
 [16] 检查/卸载旧数据库包     [17] 退出
 [18] OceanBase 辅助预检查（只读）
============================================================
EOF
}
main(){
    local choice fn
    case ${1:-} in --help|-h) printf 'Usage: bash %s [--check|--repo-check|--help]\n' "$0"; return 0;; ''|--check|--repo-check) ;; *) err '不支持的参数'; return 2;; esac
    [[ $EUID == 0 ]] || { err '请使用 root 执行'; return 1; }
    detect_os || return 1
    case ${1:-} in --check) precheck; return $?;; --repo-check) repo_check; return $?;; esac
    while true; do
        menu; read -r -p '请选择：' choice || return 0
        case $choice in
            0) fn=set_static_ip;; 1) fn=set_hostname;; 2) fn=all_optimize;; 3) fn=set_selinux;; 4) fn=set_firewall;; 5) fn=set_ssh;; 6) fn=set_yum_repo;; 7) fn=set_epel_repo;; 8) fn=install_system_base_software;; 9) fn=set_timezone;; 10) fn=set_locale;; 11) fn=repo_check;; 12) fn=set_ntp_server;; 13) fn=sysctl_optimize;; 14) fn=install_system_other_software;; 15) fn=other_optimize;; 16) fn=clean_old_database_file;; 17|q) return 0;; 18) fn=precheck;; *) warn '无效选项'; continue;; esac
        if ! "$fn"; then err "操作 $choice 未完成，请检查日志"; fi
        printf '\n'
    done
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
