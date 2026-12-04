#!/bin/bash
# ==========================================================================
# 步骤 05  验证 7→8 结果（应为 Rocky Linux 8.x）
# --------------------------------------------------------------------------
# 前置：机器已重启完成（可 SSH 登录）
# 注意：这是中间跳的验证，**不要**卸载 leapp 工具链（下一跳还要用）
# ==========================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

mkdir -p "$LOGDIR"
exec > >(tee -a "$LOGDIR/05-verify-el8.log") 2>&1
audit_trap_install
audit_snapshot post-el8

echo "########## 步骤 05 开始 $(date '+%F %T') ##########"
require_root
detect_os

echo "===== 5.1 版本 ====="
grep -E '^(NAME|VERSION|VERSION_ID|ID)=' /etc/os-release
cat /etc/rocky-release 2>/dev/null
echo "  内核: $(uname -r)"
[ "$OS_ID" = "rocky" ] && [ "$OS_MAJOR" = "8" ] || die "当前不是 Rocky 8（ID=$OS_ID MAJOR=$OS_MAJOR），7→8 未成功"

echo "===== 5.2 核心组件 ====="
rpm -q glibc systemd dnf rpm openssh-server 2>/dev/null

echo "===== 5.3 服务（参与放行判定）====="
# 原来只打印 is-active 与 failed units 计数，不判定 —— 验证步骤等于没把关。
service_gate "05-verify-el8" || die "服务检查未通过：必查服务未 active 或存在 failed units"

echo "===== 5.4 网络（与升级前基线比对）====="
ip -4 -o addr show | awk '{print "  "$2" "$4}'
compare_ip_baseline || log_warn "IP 与升级前不一致，需人工确认"

echo "===== 5.5 仓库 ====="
dnf repolist --enabled 2>/dev/null | head -10

echo "===== 5.6 业务数据抽查 ====="
du -sh /opt/* 2>/dev/null | head -10

echo "===== 5.7 leapp 工具链（下一跳要用，必须还在）====="
rpm -qa | grep -E '^(leapp|python3-leapp|leapp-deps|leapp-upgrade|leapp-data)' | sort || log_warn "leapp 栈缺失，下一跳 06 会重新安装"

echo "########## 步骤 05 完成 $(date '+%F %T') ##########"
