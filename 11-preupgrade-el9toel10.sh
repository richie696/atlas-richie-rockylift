#!/bin/bash
# ==========================================================================
# 步骤 11  9→10 预检（leapp preupgrade）
# --------------------------------------------------------------------------
# 前置：步骤 10 完成（Rocky 官方 el9toel10 工具链已装好）
# 产出：$LOGDIR/11-preupgrade-el9toel10.out（leapp 标准输出，含 Errors/Inhibitors 汇总行）
#      /var/log/leapp/leapp-report.txt（条目正文）
#
# 【判定依据】
#   leapp 只把 "Errors:" / "Inhibitors:" 汇总行打印到标准输出，报告文件里没有；
#   所以本步把标准输出 tee 到 .out 文件，并从那里解析计数（见 lib/common.sh）。
#   本步永远 exit 0：是否放行由调用方（驱动或人）决定，避免驱动在循环里被中断。
#   人工执行时如需「有阻断就返回非 0」，加 LEAPP_PREUPGRADE_STRICT=1。
# ==========================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

mkdir -p "$LOGDIR"
OUT="$LOGDIR/11-preupgrade-el9toel10.out"
exec > >(tee -a "$LOGDIR/11-preupgrade-el9toel10.log") 2>&1
audit_trap_install

echo "########## 步骤 11 开始 $(date '+%F %T') ##########"
require_root
detect_os
log_info "系统: ${OS_NAME:-unknown} ${OS_VERSION_ID}（ID=$OS_ID）  内核: $(uname -r)"
record_ip_baseline

# 目标小版本由 resolve_target_release 决定：官方路径表 + 镜像上真实存在。
# 命中官方列表 -> 不传 LEAPP_DEVEL_*；未命中 -> 带 LEAPP_DEVEL_TARGET_RELEASE + LEAPP_UNSUPPORTED=1。
# 【依据】leapp/cli/commands/command_utils.py 的 vet_upgrade_path：设了 LEAPP_DEVEL_TARGET_RELEASE
# 就直接按原值用，不与 upgrade_paths_map 校验。
RESOLVED=$(resolve_target_release 10) || die "找不到可用的 Rocky 10 目标版本（镜像探测全失败）"
TARGET_RELEASE="${RESOLVED%% *}"
OFFICIAL="${RESOLVED##* }"
if [ "$OFFICIAL" = "official" ]; then
  log_info "目标 Rocky $TARGET_RELEASE 在官方 upgrade_paths.json 内：不使用 LEAPP_DEVEL_* 变量"
else
  log_warn "目标 Rocky $TARGET_RELEASE 不在官方路径表内：需要 LEAPP_DEVEL_TARGET_RELEASE + LEAPP_UNSUPPORTED=1"
fi
if env | grep -qE '^LEAPP_DEVEL_|^LEAPP_UNSUPPORTED'; then
  log_warn "当前 shell 里已有 LEAPP_DEVEL_*/LEAPP_UNSUPPORTED 变量，本次预检会显式清掉以免干扰判定"
fi

echo "===== 运行 leapp preupgrade ====="
if [ "$OFFICIAL" = "official" ]; then
  env -u LEAPP_DEVEL_TARGET_RELEASE -u LEAPP_UNSUPPORTED \
    leapp preupgrade 2>&1 | tee "$OUT" | tail -30
else
  env LEAPP_DEVEL_TARGET_RELEASE="$TARGET_RELEASE" LEAPP_UNSUPPORTED=1 \
    leapp preupgrade 2>&1 | tee "$OUT" | tail -30
fi

echo "===== 判定 ====="
if leapp_counts_from_log "$OUT"; then
  log_info "计数来源: leapp 标准输出 $OUT"
else
  log_warn "未从 $OUT 解析到汇总行，改用报告正文计数"
  leapp_counts_from_report || die "既无 leapp 输出日志也无报告文件，无法判定预检结果"
fi
echo "  Errors     : $LEAPP_ERRORS"
echo "  Inhibitors : $LEAPP_INHIBITORS"
echo "===== 报告条目 ====="
grep -E '^Title:' "$LEAPP_REPORT" 2>/dev/null | sed 's/^Title:/  - /' || echo "  （无）"

if [ "$LEAPP_ERRORS" -eq 0 ] && [ "$LEAPP_INHIBITORS" -eq 0 ]; then
  echo ">>> 预检通过，可执行 12-upgrade-el9toel10.sh"
else
  echo ">>> 存在阻断项：请执行 11b-fix-blockers-el9toel10.sh 后重跑本步"
  if [ "${LEAPP_PREUPGRADE_STRICT:-0}" = "1" ]; then exit 1; fi
fi
echo "########## 步骤 11 完成 $(date '+%F %T') ##########"
exit 0
