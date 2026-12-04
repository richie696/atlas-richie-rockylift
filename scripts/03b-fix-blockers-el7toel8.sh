#!/bin/bash
# ==========================================================================
# 步骤 03b  清除 7→8 预检阻断项
# --------------------------------------------------------------------------
# 前置：已跑过 03，/var/log/leapp/leapp-report.txt 存在
# 处置三类典型阻断：
#   1. RHEL8 已移除但仍加载着的内核驱动（典型 pata_acpi）——不卸载会直接阻断
#   2. answerfile 确认项（remove_pam_pkcs11_module_check）
#   3. EL7 版第三方包（docker-ce/containerd.io/kubectl 等）——目标版本无对应包
# 幂等：可重复执行
# ==========================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"
LOGDIR=/root/upgrade/logs
mkdir -p "$LOGDIR"
exec > >(tee -a "$LOGDIR/03b-fix-blockers.log") 2>&1
audit_trap_install

echo "########## 步骤 03b 开始 $(date '+%F %T') ##########"

echo "===== 3b.1 卸载 RHEL8 已移除的内核驱动 ====="
for d in $(lsmod | awk '{print $1}' | grep -E '^(pata_acpi|ata_piix)$'); do
  echo "  卸载驱动: $d"
  modprobe -r "$d" 2>/dev/null && echo "    已卸载" || echo "    !! 卸载失败（可能被占用）"
done
lsmod | grep -E '^(pata_acpi|ata_piix) ' && echo "  !! 仍有已移除驱动处于加载态" || echo "  驱动状态 OK"

echo "===== 3b.2 回答 answerfile 确认项 ====="
leapp answer --section remove_pam_pkcs11_module_check.confirm=True 2>&1 | tail -2
grep -v '^#' /var/log/leapp/answerfile 2>/dev/null | grep -v '^$' || echo "  (answerfile 无生效项)"

echo "===== 3b.3 移除 EL7 版第三方包 ====="
THIRD=$(rpm -qa | grep -E "^(docker-ce|docker-ce-cli|docker-ce-rootless-extras|docker-buildx-plugin|docker-compose-plugin|containerd.io|kubectl)$")
if [ -n "$THIRD" ]; then
  echo "  待移除: $THIRD"
  yum remove -y $THIRD 2>&1 | tail -5
else
  echo "  无第三方包"
fi

echo "########## 步骤 03b 完成 $(date '+%F %T') ##########"
echo ">>> 重跑 03-preupgrade-el7toel8.sh 确认 Inhibitors: 0"
