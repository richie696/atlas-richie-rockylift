#!/bin/bash
# ==========================================================================
# 步骤 09  验证 8→9 结果（应为 Rocky Linux 9.x）
# --------------------------------------------------------------------------
# 前置：机器已重启完成（可 SSH 登录）
# 注意：这是中间跳的验证，**不要**卸载 leapp 工具链（下一跳还要用）
# ==========================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

mkdir -p "$LOGDIR"
exec > >(tee -a "$LOGDIR/09-verify-el9.log") 2>&1
audit_trap_install
audit_snapshot post-el9

echo "########## 步骤 09 开始 $(date '+%F %T') ##########"
require_root
detect_os

echo "===== 9.1 版本 ====="
cat /etc/rocky-release 2>/dev/null
grep -E '^(NAME|VERSION|VERSION_ID|ID)=' /etc/os-release
echo -n "  rocky-release 包: "; rpm -q rocky-release
echo "  内核: $(uname -r)"
[ "$OS_ID" = "rocky" ] && [ "$OS_MAJOR" = "9" ] || die "当前不是 Rocky 9（ID=$OS_ID MAJOR=$OS_MAJOR），8→9 未成功"

echo "===== 9.2 核心组件 ====="
rpm -q glibc systemd dnf rpm openssh-server 2>/dev/null

echo "===== 9.3 服务（参与放行判定）====="
# 原来只打印不判定；chronyd 在 Rocky 9 上显示 inactive 的真因是 chrony 包未安装，
# service_gate 会区分「单元不存在（跳过）」与「服务真挂了（阻断）」。
service_gate "09-verify-el9" || die "服务检查未通过：必查服务未 active 或存在 failed units"

echo "===== 9.4 网络（与升级前基线比对）====="
ip -4 -o addr show | awk '{print "  "$2" "$4}'
ip route show | sed 's/^/  /'
compare_ip_baseline || log_warn "IP 与升级前不一致，需人工确认"

echo "===== 9.5 仓库 ====="
dnf repolist --enabled 2>/dev/null | head -12

echo "===== 9.6 业务数据抽查 ====="
du -sh /opt/* 2>/dev/null | head -10

echo "===== 9.7 旧内核留存 ====="
rpm -qa 'kernel*' | grep -E '(el8|el7)' | sort

echo "===== 9.8 leapp 工具链（下一跳要用，必须还在）====="
rpm -qa | grep -E '^(leapp|python3-leapp|leapp-deps|leapp-upgrade|leapp-data)' | sort || log_warn "leapp 栈缺失，下一跳 10 会重新安装"

echo "########## 步骤 09 完成 $(date '+%F %T') ##########"
