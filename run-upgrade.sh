#!/bin/bash
# ==========================================================================
# 通用原地升级驱动：CentOS 7 → Rocky 8 → Rocky 9 → Rocky 10
# --------------------------------------------------------------------------
# 用法（在目标服务器上以 root 执行）：
#   bash run-upgrade.sh                 执行/续跑下一步（幂等，可反复执行）
#   bash run-upgrade.sh --status        只看当前状态与下一步该做什么
#   bash run-upgrade.sh --dry-run       只打印将执行的步骤，不动系统
#   bash run-upgrade.sh --audit         打印审计时间线、关键决策与异常
#   bash run-upgrade.sh --to 10         目标大版本（默认 10）
#   bash run-upgrade.sh --no-reboot     到重启点只提示，不自动重启
#   bash run-upgrade.sh --auto-resume   装 systemd 单元并立即由它启动升级（一条命令跑到底）
#   bash run-upgrade.sh --clear-failed  排查完后清掉驱动失败标记（原内容另存为 .bak-*）
#
# 【设计要点】
#   1. 自动判定：按 /etc/os-release（CentOS 7 再看 /etc/centos-release）
#      判定当前处于哪一跳，不要求人工指定起点。
#   2. 跨重启续跑：leapp 升级要重启两次，脚本本身活不过重启；
#      所以每次重启后重新执行同一条命令即可，驱动会按系统实际状态继续，
#      不会重复跑已完成的跳。
#   3. 收敛循环：预检 → 处置阻断 → 复检，最多 3 轮；仍不通就停下来要人工处理。
#   4. 硬门禁：Errors 与 Inhibitors 必须为 0 才允许进入升级事务。
#      判定依据是 leapp 的标准输出日志，不是报告文件（原因见 scripts/lib/common.sh）。
#   5. 事务就绪判定：以 /boot/initramfs-upgrade.x86_64.img 是否存在为准。
#      leapp 在升级成功后会清掉它和对应引导项，所以它存在就等于「等重启」。
# ==========================================================================
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
. "$SCRIPT_DIR/scripts/lib/common.sh"

TARGET_MAJOR=10
MODE=run
while [ $# -gt 0 ]; do
  case "$1" in
    --status)      MODE=status ;;
    --dry-run)     MODE=dry ;;
    --audit)       MODE=audit ;;
    --no-reboot)   export UPGRADE_NO_REBOOT=1 ;;
    --auto-resume) MODE=auto-resume ;;
    --clear-failed) MODE=clear-failed ;;
    --to)          TARGET_MAJOR="${2:-10}"; shift ;;
    --to=*)        TARGET_MAJOR="${1#--to=}" ;;
    -h|--help)     sed -n '2,26p' "$0"; exit 0 ;;
    *)             die "未知参数: $1（用 --help 看用法）" ;;
  esac
  shift
done

require_root
mkdir -p "$LOGDIR" "$BKROOT"
detect_os

REBOOTING=0
on_exit() {
  local rc=$?
  audit_event driver_exit "rc=$rc" "rebooting=$REBOOTING" "mode=$MODE"
  audit_step_end "run-upgrade.sh" "$rc"
  [ "$REBOOTING" -eq 1 ] && return 0
  [ "$rc" -ne 0 ] || return 0
  # 只读/演练模式不动系统，绝不能写失败标记：
  # --status / --audit 常被接给 head/less（SIGPIPE，rc=141），一旦写标记，
  # 下一次真正的升级会被自己的标记硬停（本次 8→9 就是这样被拦下的）。
  case "$MODE" in
    status|audit|dry|clear-failed)
      log_warn "模式 $MODE 下以 rc=$rc 退出，不写失败标记"
      return 0
      ;;
  esac
  if [ "$rc" -eq 141 ]; then
    log_warn "rc=141（SIGPIPE）通常是输出被 head/less 关闭，不写失败标记"
    return 0
  fi
  echo "FAILED at $(date '+%F %T') rc=$rc" >> "$FAILED_MARK"
  log_err "已写入失败标记 $FAILED_MARK；排查后删除它再重跑 run-upgrade.sh"
  audit_event failure "rc=$rc" "mark=$FAILED_MARK"
  audit_evidence run-upgrade "$LOGDIR/run-upgrade.log" 200
  [ -r "$LEAPP_REPORT" ] && audit_evidence leapp-report "$LEAPP_REPORT" 120
  systemctl disable rocky-upgrade-resume.service 2>/dev/null || true
}
trap on_exit EXIT

# 只读模式不把输出灌进 run-upgrade.log（--audit 的汇总不该污染升级日志）
case "$MODE" in
  status|audit) ;;
  *) exec > >(tee -a "$LOGDIR/run-upgrade.log") 2>&1 ;;
esac

log_info "系统: ${OS_NAME:-unknown} ${OS_VERSION_ID}（ID=$OS_ID）  内核: $(uname -r)  目标: Rocky $TARGET_MAJOR"

# ---- 步骤执行器 ----
run_step() {
  local s="$1"; shift
  [ -f "$SCRIPT_DIR/scripts/$s" ] || die "缺少步骤脚本: $SCRIPT_DIR/scripts/$s"
  if [ "$MODE" = dry ]; then log_info "[dry-run] 将执行 $s $*"; return 0; fi
  log_info ">>> 执行 $s $*"
  local t0 rc
  t0=$(date +%s)
  audit_event driver_step_begin "step=$s" "args=$*"
  bash "$SCRIPT_DIR/scripts/$s" "$@"
  rc=$?
  audit_event driver_step_end "step=$s" "rc=$rc" "duration_s=$(( $(date +%s) - t0 ))"
  [ "$rc" -eq 0 ] || die "$s 失败（rc=$rc），已停止；排查后重跑 run-upgrade.sh"
}

# ---- 预检收敛循环：预检 → 处置阻断 → 复检 ----
preupgrade_loop() {
  local pre="$1" fix="$2" max="${3:-3}" i=0 logf
  logf="$LOGDIR/$(basename "$pre" .sh).out"
  if [ "$MODE" = dry ]; then
    log_info "[dry-run] 预检循环: $pre →（有阻断）$fix → $pre，最多 $max 轮"
    return 0
  fi
  while :; do
    i=$((i+1))
    [ "$i" -le "$max" ] || die "连续 $max 轮预检仍有阻断项，需人工处置（详见 $LEAPP_REPORT）"
    run_step "$pre"
    if leapp_counts_from_log "$logf"; then
      :
    else
      log_warn "未从 $logf 解析到汇总行，改用报告正文计数"
      leapp_counts_from_report || die "既无 leapp 输出日志也无报告文件，无法判定预检结果"
    fi
    log_info "第 $i 轮预检: Errors=$LEAPP_ERRORS Inhibitors=$LEAPP_INHIBITORS"
    audit_event preupgrade_round "round=$i" "errors=$LEAPP_ERRORS" "inhibitors=$LEAPP_INHIBITORS" "log=$logf"
    # 预检轮次也要留下 gate / gate_fail 事件与证据：
    # 03/07/11 按设计永远 exit 0（放行权交给驱动），不会调 leapp_gate；
    # 若驱动也不记录，有阻断的那一轮在审计里就只剩一个计数，出问题时无法回溯现场。
    audit_event gate "round=$i" "errors=$LEAPP_ERRORS" "inhibitors=$LEAPP_INHIBITORS" "allow=0" "log=$logf" "report=$LEAPP_REPORT"
    if [ "$LEAPP_ERRORS" -eq 0 ] && [ "$LEAPP_INHIBITORS" -eq 0 ]; then
      log_info "预检通过"
      return 0
    fi
    audit_event gate_fail "round=$i" "errors=$LEAPP_ERRORS" "inhibitors=$LEAPP_INHIBITORS" "allow=0"
    audit_evidence "leapp-report-round$i" "$LEAPP_REPORT" 120
    log_warn "存在阻断项，执行 $fix 后复检"
    run_step "$fix"
  done
}

# ---- 各跳 ----
# 升级步骤由驱动统一管重启：传 UPGRADE_DRIVER=1 让 04/08/12 只准备事务、不自己重启，
# 驱动在确认升级 initramfs 就绪后再重启，避免驱动进程被重启打断。
finish_upgrade_step() {
  local s="$1"
  UPGRADE_DRIVER=1 run_step "$s"
  if [ "$MODE" = dry ]; then return 0; fi
  leapp_upgrade_staged || die "$s 结束但没有生成 $LEAPP_UPGRADE_INITRAMFS，升级事务未就绪"
  log_info "升级事务已就绪（$LEAPP_UPGRADE_INITRAMFS 存在）"
  audit_event upgrade_staged "initramfs=$LEAPP_UPGRADE_INITRAMFS"
  REBOOTING=1
  reboot_or_prompt "进入 leapp 升级环境"
}

hop_7to8() {
  run_step 02-prepare-elevate-el7.sh
  preupgrade_loop 03-preupgrade-el7toel8.sh 03b-fix-blockers-el7toel8.sh
  finish_upgrade_step 04-upgrade-el8.sh
}
hop_8to9() {
  run_step 06-prepare-el8toel9.sh
  preupgrade_loop 07-preupgrade-el8toel9.sh 07b-fix-blockers-el8toel9.sh
  finish_upgrade_step 08-upgrade-el9.sh
}
hop_9to10() {
  run_step 10-prepare-el9toel10.sh
  preupgrade_loop 11-preupgrade-el9toel10.sh 11b-fix-blockers-el9toel10.sh
  finish_upgrade_step 12-upgrade-el9toel10.sh
}

# ---- 下一步描述（--status 用）----
next_action() {
  if leapp_upgrade_staged; then echo "重启进入 leapp 升级环境（事务已就绪）"; return; fi
  if kernel_reboot_pending; then echo "重启进入新内核（已安装 $(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' kernel | sort -V | tail -1)）"; return; fi
  case "$OS_ID:$OS_MAJOR" in
    centos:7) echo "01 换源+升 7.9 → 02/03/03b/04 完成 7→8" ;;
    rocky:8)  echo "06/07/07b/08 完成 8→9" ;;
    rocky:9)  echo "10/11/11b/12 完成 9→10" ;;
    rocky:10) echo "13 验证（已到目标大版本）" ;;
    *)        echo "未知组合，需人工判断" ;;
  esac
}

AUDIT_STEP="run-upgrade.sh"
audit_step_begin run-upgrade.sh
audit_event decision "os=$OS_ID" "major=$OS_MAJOR" "version=$OS_VERSION_ID" "target=$TARGET_MAJOR" "mode=$MODE" "next=$(next_action)"

# ---- --clear-failed：清掉驱动自己的失败标记（不碰 leapp 的）----
# 失败标记是驱动自己写的硬停条件，排查完就该由驱动自己清掉并留审计，
# 而不是让人手工 rm / mv。原内容另存为 FAILED.bak-<时间戳> 备查。
if [ "$MODE" = clear-failed ]; then
  if [ -f "$FAILED_MARK" ]; then
    BAK="$FAILED_MARK.bak-$(date +%Y%m%d-%H%M%S)"
    cp -a "$FAILED_MARK" "$BAK"
    rm -f "$FAILED_MARK"
    log_info "已清除失败标记 $FAILED_MARK（原内容另存为 $BAK）"
    audit_event clear_failed "mark=$FAILED_MARK" "backup=$BAK"
  else
    log_info "没有失败标记，无需清除"
    audit_event clear_failed "mark=none"
  fi
  exit 0
fi

# ---- 硬停条件 ----
[ -f "$FAILED_MARK" ] && die "存在失败标记 $FAILED_MARK：$(tail -1 "$FAILED_MARK")；排查后删除该文件再继续"
[ -f "$LEAPP_FAILED_MARK" ] && die "leapp 升级事务失败（$LEAPP_FAILED_MARK）：按 README 回滚要点处理"

# ---- 目标版本 CPU 微架构预检（链条起点 fail-fast）----
# Rocky 9 需要 x86-64-v2、Rocky 10 需要 x86-64-v3，而 leapp 只在对应那一跳的预检里
# 才判定 —— 硬件不满足时，前面所有跳都会被白跑一遍（真机实测约 2 小时）。
# 判据与 leapp 的 check_microarchitecture actor 1:1 对齐，详见 common.sh。
case "$MODE" in
  run|auto-resume|dry) check_target_cpu "$TARGET_MAJOR" "$MODE" ;;
esac

# ---- --auto-resume：装续跑单元 ----
if [ "$MODE" = auto-resume ]; then
  UNIT=/etc/systemd/system/rocky-upgrade-resume.service
  cat > "$UNIT" <<EOF
[Unit]
Description=Resume in-place OS upgrade driver after reboot
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash $SCRIPT_DIR/run-upgrade.sh --to $TARGET_MAJOR
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable rocky-upgrade-resume.service
  # 【2026-12-04 修正】单元里绝不能放 ExecStopPost 自我禁用：
  #   真机探针（Rocky 10.3 / systemd 257）实测：oneshot 仍在 activating 时被 stop，
  #   主进程被 SIGTERM 杀掉后 ExecStopPost 照样执行；systemd v257 的
  #   service_enter_signal() 中 STOP_SIGTERM / STOP_SIGKILL 分支直接
  #   service_enter_stop_post()，且 service.c 没有任何关机豁免。
  #   后果：04/08/12 触发升级事务重启时单元会被 disable，下一次启动不再续跑，
  #   多跳链在第一跳之后就断了。
  # 现在禁用只由驱动显式完成：
  #   · 到达目标大版本并跑完 05/09/13 -> 显式 disable（见下方「到达目标」分支）；
  #   · 任一步失败 -> on_exit 写失败标记并 disable；
  #   · 重启路径（REBOOTING=1）-> 不 disable，保证重启后继续续跑。
  log_info "已安装并启用 $UNIT：重启后自动续跑；正常到达目标或失败时由驱动显式停用，不会重复执行"
  # 【一键】装完单元立刻由它启动本次升级，一条命令就能跑完整条多跳链：
  #   驱动从第一跳起就运行在 systemd 之下，之后每次重启由单元自动续跑，
  #   不需要人再敲第二条命令。systemctl start 对 oneshot 会一直等到单元结束
  #   （或被升级重启打断），语义与前台直接跑驱动一致。
  log_info "立即由 $UNIT 启动本次升级（一条命令跑到底）"
  systemctl start rocky-upgrade-resume.service \
    || die "续跑单元启动失败，见 journalctl -u rocky-upgrade-resume.service"
  exit 0
fi

# ---- --audit ----
if [ "$MODE" = audit ]; then
  audit_summary
  exit 0
fi

# ---- --status ----
if [ "$MODE" = status ]; then
  echo "当前系统   : ${OS_NAME:-unknown} ${OS_VERSION_ID}（ID=$OS_ID）"
  echo "运行内核   : $(uname -r)"
  echo "目标大版本 : Rocky $TARGET_MAJOR"
  echo "升级事务   : $( leapp_upgrade_staged && echo '已就绪，等待重启' || echo '无挂起事务' )"
  echo "失败标记   : $( { [ -f "$FAILED_MARK" ] || [ -f "$LEAPP_FAILED_MARK" ]; } && echo '有（需人工处理）' || echo '无' )"
  echo "下一步     : $(next_action)"
  exit 0
fi

# ---- 待重启的既有状态 ----
if leapp_upgrade_staged; then
  log_info "检测到 $LEAPP_UPGRADE_INITRAMFS：升级事务已就绪，直接重启"
  REBOOTING=1
  reboot_or_prompt "进入 leapp 升级环境"
  exit 0
fi
if kernel_reboot_pending; then
  log_info "已安装新内核但当前运行的是 $(uname -r)"
  REBOOTING=1
  reboot_or_prompt "进入新内核"
  exit 0
fi

# ---- 每跳升级后先做该跳验收，再决定是否继续 ----
# 【2026-12-13 真机发现】原来 05/09 只在「到达目标大版本」分支里跑，所以 --to 10 的
#   多跳链里，7→8 和 8→9 之后根本没有验收：本次真机 20:13 升到 Rocky 8.10 后，
#   日志里没有「步骤 05」/ service_gate / ip_compare，审计里也只有 pre-el7 快照、
#   没有 post-el8，驱动直接进了 06。
#   后果：某一跳把系统搞坏（IP 变了、sshd 没起来）不会被当场发现，而是带着坏底座
#   继续跑下一跳；而且下一跳的 record_ip_baseline 会覆盖掉原始 CentOS 7 的基线。
#   现在：只要当前是 Rocky，就先跑对应大版本的验收脚本；只有到达目标才停用单元。
if [ "$OS_ID" = "rocky" ]; then
  log_info "当前 Rocky $OS_MAJOR：先执行该跳验收脚本"
  # 验收前先把升级流程自己留下的单元清掉（leapp 的 leapp_resume.service 在链条
  # 被阻断时不会由它的 removeresumeservice actor 清理，会让 failed units 恒不为 0）。
  # 这不是放宽门禁：service_gate 仍然要求 failed units 为 0，详见 common.sh。
  [ "$MODE" = dry ] || cleanup_upgrade_leftovers
  case "$OS_MAJOR" in
    8)  run_step 05-verify-el8.sh ;;
    9)  run_step 09-verify-el9.sh ;;
    10) run_step 13-verify-el10.sh ;;
    *)  log_warn "没有适用于 Rocky $OS_MAJOR 的验证脚本，跳过验证" ;;
  esac
  if [ "${OS_MAJOR:-0}" -ge "$TARGET_MAJOR" ]; then
    # 续跑正常结束：显式停用续跑单元（原因见 --auto-resume 处的说明，不能交给 ExecStopPost）
    if [ "$MODE" != dry ] && systemctl disable rocky-upgrade-resume.service 2>/dev/null; then
      audit_event resume_unit_disabled "reason=target_reached" "major=$OS_MAJOR"
      log_info "续跑单元 rocky-upgrade-resume.service 已停用（正常到达目标），下次重启不再重复执行"
    fi
    log_info "全部完成"
    exit 0
  fi
  log_info "Rocky $OS_MAJOR 验收通过，继续向 Rocky $TARGET_MAJOR 推进"
fi

# ---- 分派 ----
case "$OS_ID:$OS_MAJOR" in
  centos:7)
    run_step 01-prepare-centos7.sh
    if kernel_reboot_pending; then
      REBOOTING=1
      reboot_or_prompt "进入 7.9 新内核"
      exit 0
    fi
    hop_7to8
    ;;
  rocky:8)  hop_8to9 ;;
  rocky:9)  hop_9to10 ;;
  *)
    die "未识别的系统组合 ID=$OS_ID MAJOR=$OS_MAJOR（VERSION_ID=$OS_VERSION_ID），需人工判断"
    ;;
esac