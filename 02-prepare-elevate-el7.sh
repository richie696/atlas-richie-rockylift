#!/bin/bash
# ==========================================================================
# 步骤 02  安装 7→8 升级工具链（ELevate + leapp + leapp-data）
# --------------------------------------------------------------------------
# 前置：已完成 01 并 reboot 进新内核
# 幂等：可重复执行
# 产出：leapp + leapp-upgrade + leapp-data-rocky
# ==========================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

mkdir -p "$LOGDIR" "$BKROOT"
exec > >(tee -a "$LOGDIR/02-prepare-elevate.log") 2>&1
audit_trap_install

echo "########## 步骤 02 开始 $(date '+%F %T') ##########"
require_root
detect_os
[ "$OS_ID" = "centos" ] && [ "$OS_MAJOR" = "7" ] || die "当前不是 CentOS 7（ID=$OS_ID MAJOR=$OS_MAJOR），终止"
log_info "系统: ${OS_NAME} ${OS_VERSION_ID}  内核: $(uname -r)"

echo "===== 2.1 写入 ELevate 仓库 ====="
# repo.the-eleva-te-project.org 已无 DNS，必须用 repo.almalinux.org/elevate/
cp -a /etc/yum.repos.d "$BKROOT/yum.repos.d.$(date +%Y%m%d-%H%M)" 2>/dev/null
cat > /etc/yum.repos.d/elevate-release.repo <<'EOF'
[elevate]
name=ELevate
baseurl=https://repo.almalinux.org/elevate/el7/x86_64/
gpgcheck=1
gpgkey=https://repo.almalinux.org/elevate/RPM-GPG-KEY-ELevate
enabled=1
EOF
yum clean all >/dev/null 2>&1
yum makecache 2>&1 | tail -3

echo "===== 2.2 安装 leapp 与升级包 ====="
# 【包名依据】ELevate el7 源里没有名为 leapp-upgrade 的包，实际包名是 leapp-upgrade-el7toel8。
# 实测（2026-12-04）安装成功后的包集合：
#   leapp-0.18.0-2.el7 / python2-leapp-0.18.0-2.el7 / leapp-deps-0.18.0-2.el7
#   leapp-upgrade-el7toel8-0.21.0-5.el7.elevate.6 / leapp-upgrade-el7toel8-deps-0.21.0-5.el7.elevate.6
#   leapp-data-rocky-0.6-15.el7.20241127
# 早期版本用 rpm -q leapp-upgrade 校验 —— 该名字只是虚拟 provide，rpm -q 查不到，
# 会把「安装成功」误判成失败并中断整条链。
yum install -y leapp python2-leapp leapp-deps leapp-upgrade-el7toel8 leapp-data-rocky 2>&1 | tail -10
for p in leapp python2-leapp leapp-upgrade-el7toel8 leapp-data-rocky; do
  rpm -q "$p" >/dev/null 2>&1 || die "$p 安装失败（检查 ELevate 源可达性与 GPG key）"
done
rpm -qa | grep -i leapp | sort

echo "===== 2.3 校验 ====="
leapp --version 2>&1 | head -2
[ -f /etc/leapp/files/repomap.json ] || die "repomap 缺失，leapp 数据文件不完整"
log_info "repomap 已就位"

echo "########## 步骤 02 完成 $(date '+%F %T') ##########"
echo ">>> 执行 03-preupgrade-el7toel8.sh"
