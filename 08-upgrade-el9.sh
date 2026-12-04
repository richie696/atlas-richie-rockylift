#!/bin/bash
# ==========================================================================
# 步骤 08  执行 8→9 升级（leapp upgrade）并重启
# --------------------------------------------------------------------------
# 前置：步骤 07 预检通过（Errors=0 且 Inhibitors=0）
# 行为：后台跑 leapp upgrade，等事务就绪后重启
#
# 【目标版本不写死】
#   由 lib/common.sh 的 resolve_target_release 决定：
#     先读官方 upgrade_paths.json 里 rocky 8.x 登记的目标列表，
#     再逐个探测镜像上是否真的存在（老小版本会被下架，repomd.xml 返回 404）。
#   命中官方列表 -> 不传任何 LEAPP_DEVEL_* 变量；
#   未命中（例如官方只登记到 9.6、镜像只剩 9.9）-> 才带
#   LEAPP_DEVEL_TARGET_RELEASE + LEAPP_UNSUPPORTED=1。
#   这样同一套脚本在别的机器/别的镜像状态下不会把升级打成「非官方路径」。
# ==========================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

mkdir -p "$LOGDIR"
# 与 07 实际写入的 OUT 同名（见 04 的同类修正）
PRELOG="$LOGDIR/07-preupgrade-el8toel9.out"
OUT="$LOGDIR/leapp-upgrade-el9.out"
exec > >(tee -a "$LOGDIR/08-upgrade-el9.log") 2>&1
audit_trap_install

echo "########## 步骤 08 开始 $(date '+%F %T') ##########"
require_root
detect_os

echo "===== 8.1 预检硬门禁 ====="
leapp_gate "$PRELOG" 0

echo "===== 8.2 目标版本与变量 ====="
RESOLVED=$(resolve_target_release 9) || die "找不到可用的 Rocky 9 目标版本（镜像探测全失败）"
TARGET_RELEASE="${RESOLVED%% *}"
OFFICIAL="${RESOLVED##* }"
if [ "$OFFICIAL" = "official" ]; then
  log_info "目标 Rocky $TARGET_RELEASE 属官方支持路径：不传 LEAPP_DEVEL_*/LEAPP_UNSUPPORTED"
else
  log_warn "目标 Rocky $TARGET_RELEASE 不在官方路径表内：本次带 LEAPP_DEVEL_TARGET_RELEASE + LEAPP_UNSUPPORTED=1"
fi

echo "===== 8.3 启动 leapp upgrade（后台） ====="
if [ "$OFFICIAL" = "official" ]; then
  setsid nohup leapp upgrade > "$OUT" 2>&1 < /dev/null &
else
  setsid nohup env LEAPP_DEVEL_TARGET_RELEASE="$TARGET_RELEASE" LEAPP_UNSUPPORTED=1 \
    leapp upgrade > "$OUT" 2>&1 < /dev/null &
fi
echo $! > "$UPGRADE_ROOT/leapp-el9.pid"
log_info "已启动，目标 Rocky $TARGET_RELEASE，输出: $OUT"

echo "===== 8.4 等待事务完成（通常 15~40 分钟） ====="
n=0
while pgrep -f "/usr/bin/leapp upgrade" >/dev/null 2>&1; do
  n=$((n+1))
  [ "$n" -le 90 ] || die "等待超过 90 分钟仍未结束，请人工查看 $OUT"
  sleep 60
  echo "  ... $(date '+%T') $(tail -1 "$OUT" 2>/dev/null | cut -c1-110)"
done

echo "===== 8.5 结果校验 ====="
tail -20 "$OUT"
grep -q 'Reboot the system to continue' "$OUT" || die "leapp upgrade 未给出「Reboot the system to continue」，事务未完成（见 $OUT）"
leapp_upgrade_staged || die "未生成 /boot/initramfs-upgrade*.img，升级事务未就绪"
log_info "升级事务已就绪"
ensure_upgrade_boot_entry

if [ "${UPGRADE_DRIVER:-0}" = "1" ]; then
  log_info "由驱动接管重启（UPGRADE_DRIVER=1），本步到此为止"
  echo "########## 步骤 08 完成 $(date '+%F %T') ##########"
  exit 0
fi

echo "===== 8.6 重启进入升级环境 ====="
reboot_or_prompt "进入 leapp 升级环境"
echo "########## 步骤 08 结束 $(date '+%F %T') ##########"
