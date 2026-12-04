#!/bin/bash
# ==========================================================================
# 步骤 13  验证 9→10 结果并清理升级遗留（应为 Rocky Linux 10.x）
# --------------------------------------------------------------------------
# 前置：机器已重启完成（可 SSH 登录），且这是本次升级链的最后一跳
# 产出：/root/upgrade/logs/13-verify-el10.log
#
# 【本步会动系统的三处清理，都是有实测依据的】
#   1. 卸载 Rocky 10 已合并/不再提供的 el9 残留包：
#      iprutils（并入 iproute 7.x）、python3-setuptools-wheel（并入 python3-setuptools 69.x）
#      —— leapp 升级后报告点名「Some packages from the original OS have not been upgraded」。
#   2. 修正 CentOS 7 遗留的畸形源文件（末行裸 URL 缺 gpgkey= 前缀，
#      dnf 解析整文件失败后跳过，导致每条 dnf 命令都打 failed loading 警告）。
#   3. 卸载 el9 的 leapp 工具链：升级到 Rocky 10 后它已经不可用
#      （实测 leapp --version 直接报 importlib StopIteration，python3.9 也不在了）。
#      注意：只在本跳是最后一跳时才卸；--to 9 的场景请用 09，不要执行本步的清理。
# ==========================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

mkdir -p "$LOGDIR" "$BKROOT"
exec > >(tee -a "$LOGDIR/13-verify-el10.log") 2>&1
audit_trap_install
audit_snapshot post-el10

echo "########## 步骤 13 开始 $(date '+%F %T') ##########"
require_root
detect_os

echo "===== 13.1 版本 ====="
cat /etc/rocky-release 2>/dev/null
grep -E '^(NAME|VERSION|VERSION_ID|ID)=' /etc/os-release
echo -n "  rocky-release 包: "; rpm -q rocky-release
echo "  内核: $(uname -r)"
[ "$OS_ID" = "rocky" ] && [ "$OS_MAJOR" = "10" ] || die "当前不是 Rocky 10（ID=$OS_ID MAJOR=$OS_MAJOR），本步不适用"

echo "===== 13.2 核心组件 ====="
rpm -q glibc systemd dnf rpm openssh-server 2>/dev/null
systemctl --version | head -1

echo "===== 13.3 服务（参与放行判定）====="
# 原来只打印不判定；chronyd 在 Rocky 10 上同样是 chrony 包未安装，
# service_gate 会区分「单元不存在（跳过）」与「服务真挂了（阻断）」。
service_gate "13-verify-el10" || die "服务检查未通过：必查服务未 active 或存在 failed units"

echo "===== 13.4 网络（静态 IP 必须保住）====="
ip -4 -o addr show | awk '{print "  "$2" "$4}'
ip route show | sed 's/^/  /'
compare_ip_baseline || log_warn "IP 与升级前不一致，需人工确认（见上方明细）"
log_info "keyfile 格式（Rocky 10 只认这个）:"
ls -l /etc/NetworkManager/system-connections/ 2>/dev/null | sed 's/^/  /'
echo -n "  残留 ifcfg 文件数: "; ls /etc/sysconfig/network-scripts/ 2>/dev/null | grep -c '^ifcfg-' || true

echo "===== 13.5 仓库（必须指向 10.x）====="
dnf repolist --enabled 2>/dev/null | head -12
echo -n "  /etc/dnf/vars/releasever: "; cat /etc/dnf/vars/releasever 2>/dev/null || echo "(未设置，由 dnf 取 rocky-release 版本)"
echo "  Rocky 10 GPG key:"
rpm -qa gpg-pubkey* --qf "    %{SUMMARY}\n" | grep -i rocky || true
ls -l /etc/pki/rpm-gpg/ 2>/dev/null | grep -i rocky | sed 's/^/  /'

echo "===== 13.5b 切换到实测最快的 Rocky 10 源 ====="
mirror_switch_rocky "$OS_VERSION_ID"

echo "===== 13.6 依赖完整性 ====="
dnf check 2>&1 | tail -3

echo "===== 13.7 卸载 Rocky 10 已并包的 el9 残留 ====="
for p in iprutils python3-setuptools-wheel; do
  if rpm -q "$p" >/dev/null 2>&1; then
    log_info "发现残留: $(rpm -q "$p") -> 卸载"
    dnf remove -y "$p" 2>&1 | tail -3
  else
    log_info "$p 已清理"
  fi
done
echo -n "  替代包: "; rpm -q iproute python3-setuptools 2>&1 | tr '\n' ' '; echo

echo "===== 13.8 修正畸形源文件（CentOS 7 遗留）====="
shopt -s nullglob
for KF in /etc/yum.repos.d/*.repo; do
  [ -f "$KF" ] || continue
  grep -qE '^https?://[^ ]*\.gpg$' "$KF" || continue
  cp -a "$KF" "$BKROOT/$(basename "$KF").bak-$(date +%Y%m%d-%H%M)"
  sed -i 's|^\(https\?://[^ ]*\.gpg\)$|gpgkey=\1|' "$KF"
  log_info "已修正 $KF（末行裸 URL 补上 gpgkey= 前缀）"
done
shopt -u nullglob
dnf repolist --enabled 2>&1 | grep -i "failed loading" \
  && log_warn "仍有源文件解析失败" || log_info "无源文件解析失败警告"

echo "===== 13.9 卸载已失效的 el9 leapp 工具链 ====="
# 【2026-12-04 真机实测】本跳的 leapp 在升级事务里会把 exclude 写回 /etc/dnf/dnf.conf：
#   exclude=leapp-upgrade-el9toel10,leapp,python3-leapp,snactor,leapp-upgrade-el9toel10-fapolicyd
# dnf 的 exclude 对 remove 一视同仁，不摘掉就会
#   "All matches were filtered out by exclude filtering" -> Nothing to do
# 卸载静默失败，leapp 命令留在系统上（不可用：importlib StopIteration）。
# 06 / 10 都做了同类修正，本步必须同样先摘掉。
if grep -qE '^exclude=.*leapp' /etc/dnf/dnf.conf 2>/dev/null; then
  cp -a /etc/dnf/dnf.conf "$BKROOT/dnf.conf.$(date +%Y%m%d-%H%M)" 2>/dev/null
  sed -i 's/^exclude=.*leapp.*/exclude=snactor/' /etc/dnf/dnf.conf
  log_info "已修正 exclude 行: $(grep '^exclude' /etc/dnf/dnf.conf | head -1)"
else
  log_info "无需修正 exclude: $(grep '^exclude' /etc/dnf/dnf.conf 2>/dev/null | head -1 || echo '(无 exclude)')"
fi

# 包名要覆盖 el10 的依赖包：升级后残留的是 leapp-deps-el10 / leapp-repository-deps-el10，
# 只列 leapp-deps 会漏掉它们。
LEAPP_PKGS=""
for p in leapp python3-leapp leapp-deps leapp-deps-el10 leapp-repository-deps-el10 \
         leapp-upgrade-el9toel10 leapp-upgrade-el9toel10-deps leapp-data-rocky; do
  rpm -q "$p" >/dev/null 2>&1 && LEAPP_PKGS="$LEAPP_PKGS $p"
done
if [ -n "$LEAPP_PKGS" ]; then
  log_info "卸载:$LEAPP_PKGS"
  dnf remove -y $LEAPP_PKGS 2>&1 | tail -8
  if command -v leapp >/dev/null 2>&1; then
    log_warn "leapp 命令仍在（$(command -v leapp)），rpm 之外还有残留文件"
  else
    log_info "leapp 命令已移除"
  fi
  rpm -qa | grep -iE 'leapp' | sort || log_info "无 leapp 包残留"
else
  log_info "没有 leapp 残留包"
fi

echo "===== 13.10 libdb 处置确认（Rocky 10 不含 libdb）====="
rpm -q libdb libdb-utils 2>&1 | head -4

echo "===== 13.11 业务数据抽查 ====="
du -sh /opt/* 2>/dev/null | head -10

echo "===== 13.12 旧内核留存（回滚窗口内建议保留）====="
rpm -qa 'kernel*' | grep -E '(el9|el8)' | sort

echo "===== 13.13 容器运行时 ====="
rpm -q podman docker 2>&1 | head -4

echo "===== 13.14 leapp 日志（留作升级证据）====="
ls -la /var/log/leapp/ 2>/dev/null | head -10

echo "########## 步骤 13 完成 $(date '+%F %T') ##########"
