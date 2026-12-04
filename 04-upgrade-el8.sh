#!/bin/bash
# ==========================================================================
# 步骤 04  执行 7→8 升级（leapp upgrade）并重启
# --------------------------------------------------------------------------
# 前置：步骤 03 预检通过（Errors=0 且 Inhibitors=0）
# 行为：后台跑 leapp upgrade，等事务就绪后重启
#       升级事务在 initramfs 中完成，机器会重启两次（进升级环境 → 进新系统）
#
# 【硬门禁】
#   预检结果必须从 leapp 标准输出日志解析 —— 报告文件里没有 Errors/Inhibitors 行，
#   早期版本直接 grep 报告文件等于空转，永远放行。
#
# 【与驱动的分工】
#   UPGRADE_DRIVER=1 时本步只把事务准备好、不自己重启，由驱动统一重启；
#   人工单独执行本步时（无该变量）会自己重启。
# ==========================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

mkdir -p "$LOGDIR"
# 必须与 03 实际写入的 OUT 同名（03 写的是 03-preupgrade-el7toel8.out）；
# 写成 03-preupgrade.out 会让 leapp_gate 读不到文件、静默退到报告正文计数，
# 审计里还会记下一个不存在的日志路径。
PRELOG="$LOGDIR/03-preupgrade-el7toel8.out"
OUT="$LOGDIR/leapp-upgrade-el8.out"
exec > >(tee -a "$LOGDIR/04-upgrade-el8.log") 2>&1
audit_trap_install

echo "########## 步骤 04 开始 $(date '+%F %T') ##########"
require_root
detect_os

echo "===== 4.1 预检硬门禁 ====="
leapp_gate "$PRELOG" 0

echo "===== 4.2 启动 leapp upgrade（后台） ====="
setsid nohup leapp upgrade > "$OUT" 2>&1 < /dev/null &
echo $! > "$UPGRADE_ROOT/leapp-el8.pid"
log_info "已启动，输出: $OUT"

echo "===== 4.3 等待事务完成（下载 + 构建 initramfs，通常 15~40 分钟） ====="
n=0
while pgrep -f "/usr/bin/leapp upgrade" >/dev/null 2>&1; do
  n=$((n+1))
  [ "$n" -le 90 ] || die "等待超过 90 分钟仍未结束，请人工查看 $OUT"
  sleep 60
  echo "  ... $(date '+%T') $(tail -1 "$OUT" 2>/dev/null | cut -c1-110)"
done

echo "===== 4.4 结果校验 ====="
tail -20 "$OUT"
grep -q 'Reboot the system to continue' "$OUT" || die "leapp upgrade 未给出「Reboot the system to continue」，事务未完成（见 $OUT）"
leapp_upgrade_staged || die "未生成 /boot/initramfs-upgrade*.img，升级事务未就绪"
log_info "升级事务已就绪"
ensure_upgrade_boot_entry

if [ "${UPGRADE_DRIVER:-0}" = "1" ]; then
  log_info "由驱动接管重启（UPGRADE_DRIVER=1），本步到此为止"
  echo "########## 步骤 04 完成 $(date '+%F %T') ##########"
  exit 0
fi

echo "===== 4.5 重启进入升级环境 ====="
reboot_or_prompt "进入 leapp 升级环境"
echo "########## 步骤 04 结束 $(date '+%F %T') ##########"
