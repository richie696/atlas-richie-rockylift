#!/bin/bash
# ==========================================================================
# 审计日志（由 lib/common.sh 末尾 source，所有步骤脚本自动可用）
# --------------------------------------------------------------------------
# 目的：升级出问题时能回答三件事 ——
#   1. 什么时候、按什么顺序跑了哪些步骤（时间线）；
#   2. 每一步的关键判断依据是什么（门禁计数、选中的镜像、解析出的目标版本、IP 基线）；
#   3. 失败现场在哪里（证据文件与日志路径）。
#
# 格式：单行、管道分隔、key=value，CentOS 7 的 bash 4.2 也能写，不依赖 jq：
#   <ISO8601>|sid=<会话>|step=<脚本>|event=<事件>|k=v|k=v
# 值里的换行会被压成空格、管道符会被换成逗号（保证一行一条）。
#
# 落盘位置：$UPGRADE_ROOT/audit/
#   audit.log            事件流（追加，不覆盖，跨重启保留）
#   snapshots/           升级前后 rpm 集合快照（带 sha256）
#   evidence/            失败现场的日志尾部副本
# /root/upgrade 不在升级事务的清理范围内，所以审计链能活过每一跳重启。
# ==========================================================================

AUDIT_DIR="${AUDIT_DIR:-$UPGRADE_ROOT/audit}"
AUDIT_FILE="${AUDIT_FILE:-$AUDIT_DIR/audit.log}"
AUDIT_EVIDENCE_DIR="${AUDIT_EVIDENCE_DIR:-$AUDIT_DIR/evidence}"
AUDIT_SNAPSHOT_DIR="${AUDIT_SNAPSHOT_DIR:-$AUDIT_DIR/snapshots}"
AUDIT_SID="${AUDIT_SID:-}"
AUDIT_STEP="${AUDIT_STEP:-$(basename "${0:-unknown}")}"
AUDIT_T0=""

audit_sanitize() { printf '%s' "${1:-}" | tr '\n|' ' ,'; }

audit_sha256() {
  local f="$1"
  [ -r "$f" ] || { echo na; return 0; }
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$f" 2>/dev/null | awk '{print $1}'
  else
    shasum -a 256 "$f" 2>/dev/null | awk '{print $1}'
  fi
}

# audit_event <事件名> [k=v ...]
audit_event() {
  local ev="${1:-event}"; shift 2>/dev/null || true
  local ts line kv k v
  [ -n "$AUDIT_SID" ] || AUDIT_SID="$(date +%Y%m%d-%H%M%S)-$$"
  ts=$(date '+%Y-%m-%dT%H:%M:%S%z')
  line="$ts|sid=$AUDIT_SID|step=$AUDIT_STEP|event=$ev"
  for kv in "$@"; do
    k="${kv%%=*}"; v="${kv#*=}"
    [ -n "$k" ] || continue
    line="$line|$k=$(audit_sanitize "$v")"
  done
  mkdir -p "$AUDIT_DIR" 2>/dev/null || return 0
  printf '%s\n' "$line" >> "$AUDIT_FILE" 2>/dev/null || true
  # 控制台提示一律走 stderr：audit_event 会被 resolve_target_release 这类
  # 「用 $( ) 捕获返回值」的函数调用，混进 stdout 会把返回值变成一串日志
  # （实测 2026-12-04：TARGET_RELEASE 会被解析成 "[2026-12-04"）。
  # 落盘到 audit.log 的记录不受影响。
  log_info "AUDIT $ev $*" >&2
}

audit_init() {
  mkdir -p "$AUDIT_DIR" "$AUDIT_EVIDENCE_DIR" "$AUDIT_SNAPSHOT_DIR" 2>/dev/null || true
  AUDIT_SID="$(date +%Y%m%d-%H%M%S)-$$"
  audit_event session_start \
    "host=$(hostname 2>/dev/null)" \
    "os=${OS_ID:-unknown}-${OS_VERSION_ID:-unknown}" \
    "kernel=$(uname -r)" \
    "pid=$$" \
    "target=${TARGET_MAJOR:-}" \
    "script_dir=${SCRIPT_DIR:-}"
}

# audit_step_begin / audit_step_end：记录步骤边界与耗时
audit_step_begin() {
  AUDIT_STEP="${1:-$AUDIT_STEP}"; shift 2>/dev/null || true
  AUDIT_T0=$(date +%s)
  audit_event step_begin "args=$*"
}

audit_step_end() {
  local step="${1:-$AUDIT_STEP}" rc="${2:-0}" dur=0
  [ -n "$AUDIT_T0" ] && dur=$(( $(date +%s) - AUDIT_T0 ))
  audit_event step_end "rc=$rc" "duration_s=$dur"
  [ "$rc" -eq 0 ] || audit_event failure "rc=$rc" "step=$step"
  AUDIT_T0=""
}

# audit_trap_install <步骤名>：给单步脚本装 EXIT 钩子，die/exit 都能留下 rc
audit_trap_install() {
  audit_step_begin "$@"
  trap 'audit_step_end "$AUDIT_STEP" "$?"' EXIT
}

# audit_snapshot <标签>：留存 rpm 集合快照（带 sha256），用于升级前后比对
audit_snapshot() {
  local label="${1:-snapshot}" f sum cnt
  mkdir -p "$AUDIT_SNAPSHOT_DIR" 2>/dev/null || return 0
  f="$AUDIT_SNAPSHOT_DIR/${label}-$(date +%Y%m%d-%H%M%S).txt"
  {
    echo "# label=$label"
    echo "# time=$(date '+%F %T')"
    echo "# kernel=$(uname -r)"
    echo "# os_release=$(tr '\n' ' ' < /etc/os-release 2>/dev/null)"
    echo "# rpm_count=$(rpm -qa 2>/dev/null | wc -l | tr -d ' ')"
    echo "## rpm -qa"
    rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\n' 2>/dev/null | sort
  } > "$f" 2>/dev/null || return 0
  sum=$(audit_sha256 "$f")
  cnt=$(rpm -qa 2>/dev/null | wc -l | tr -d ' ')
  audit_event snapshot "label=$label" "file=$f" "sha256=$sum" "rpm_count=$cnt"
}

# audit_evidence <名称> <源文件> [行数]：把失败现场复制进 audit/evidence/
audit_evidence() {
  local name="${1:-evidence}" src="${2:-}" n="${3:-200}" f
  [ -n "$src" ] || return 0
  if [ ! -r "$src" ]; then
    audit_event evidence_missing "name=$name" "src=$src"
    return 0
  fi
  mkdir -p "$AUDIT_EVIDENCE_DIR" 2>/dev/null || return 0
  f="$AUDIT_EVIDENCE_DIR/${name}-$(date +%Y%m%d-%H%M%S).tail"
  tail -n "$n" "$src" > "$f" 2>/dev/null || return 0
  audit_event evidence "name=$name" "src=$src" "file=$f" "lines=$n"
}

# audit_summary：打印时间线与异常（run-upgrade.sh --audit 用）
audit_summary() {
  [ -r "$AUDIT_FILE" ] || { echo "无审计日志: $AUDIT_FILE"; return 0; }
  echo "审计日志 : $AUDIT_FILE"
  echo "事件总数 : $(wc -l < "$AUDIT_FILE" | tr -d ' ')"
  echo "快照     : $(ls -1 "$AUDIT_SNAPSHOT_DIR" 2>/dev/null | wc -l | tr -d ' ') 份"
  echo "证据     : $(ls -1 "$AUDIT_EVIDENCE_DIR" 2>/dev/null | wc -l | tr -d ' ') 份"
  echo
  echo "=== 步骤时间线 ==="
  grep -E 'event=step_(begin|end)' "$AUDIT_FILE" | sed 's/|sid=[^|]*//'
  echo
  echo "=== 关键决策 ==="
  grep -E 'event=(gate|gate_fail|gate_log_missing|mirror|mirror_probe|mirror_fail|target_candidates|target_release|reboot|boot_entry|ip_baseline|ip_compare|preflight|snapshot)' "$AUDIT_FILE" | sed 's/|sid=[^|]*//'
  echo
  echo "=== 异常与证据 ==="
  grep -E 'event=(failure|evidence|evidence_missing|state)' "$AUDIT_FILE" | sed 's/|sid=[^|]*//'
  echo
  echo "=== 非零退出的步骤 ==="
  grep 'event=step_end' "$AUDIT_FILE" | grep -v 'rc=0' | sed 's/|sid=[^|]*//' || echo "(无)"
}

