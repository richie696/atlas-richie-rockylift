#!/bin/bash
# ==========================================================================
# 步骤 03b  清除 7→8 预检阻断项
# --------------------------------------------------------------------------
# 前置：已跑过 03，/var/log/leapp/leapp-report.txt 存在
# 处置三类典型阻断：
#   1. RHEL8 已移除但仍加载着的内核驱动（从 leapp 报告解析，典型 pata_acpi / floppy）——不卸载会直接阻断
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
# 【2026-12-13 真机修正】原来写死只查 pata_acpi / ata_piix。真机上 leapp 报的却是
#   floppy（已加载、0 占用），于是这里打印「驱动状态 OK」，而预检仍被
#   「Leapp detected loaded kernel drivers which have been removed in RHEL 8」
#   这个 inhibitor 挡住，3 轮复检后整条链停下。
#   现在改为从 leapp 报告里解析被移除的驱动清单，写死的两个只作为兜底。
REMOVED=$(awk '
  /^Title: .*loaded kernel drivers which have been removed in RHEL 8/ { inblk=1; next }
  inblk && /^(Related links|Key:|-----)/ { inblk=0 }
  inblk && /^[[:space:]]+-[[:space:]]+[A-Za-z0-9_]+[[:space:]]*$/ { print $2 }
' "${LEAPP_REPORT:-/var/log/leapp/leapp-report.txt}" 2>/dev/null | sort -u)
REMOVED=$(printf '%s\n' $REMOVED pata_acpi ata_piix | sort -u)
echo "  候选已移除驱动: $(echo $REMOVED)"

STILL=""
for d in $REMOVED; do
  lsmod | awk '{print $1}' | grep -qx "$d" || continue
  echo "  卸载驱动: $d"
  # 先拉黑再卸载：floppy 是 udev 探测到虚拟软驱后自动加载的，只卸载会被重新拉起来
  printf 'blacklist %s\n' "$d" > "/etc/modprobe.d/leapp-removed-$d.conf"
  if modprobe -r "$d" 2>/dev/null; then
    echo "    已卸载（并写入 /etc/modprobe.d/leapp-removed-$d.conf 防止再次加载）"
  else
    echo "    !! 卸载失败（可能被占用），重建 initramfs 后重试"
    dracut -f >/dev/null 2>&1 || echo "    !! dracut 重建失败"
    modprobe -r "$d" 2>/dev/null && echo "    重试后已卸载" || echo "    !! 重试仍失败"
  fi
  lsmod | awk '{print $1}' | grep -qx "$d" && STILL="$STILL $d"
done
[ -n "$STILL" ] && echo "  !! 仍有已移除驱动处于加载态:$STILL" || echo "  驱动状态 OK"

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
