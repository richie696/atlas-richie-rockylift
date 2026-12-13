#!/bin/bash
# ==========================================================================
# 公共函数库（由 run-upgrade.sh 与各步骤脚本 source）
# --------------------------------------------------------------------------
# 约定：
#   - 本文件不改调用方的 set 选项
#   - 所有判定都给出可核对的依据，不做「看起来像」的推断
# ==========================================================================

UPGRADE_ROOT="${UPGRADE_ROOT:-/root/upgrade}"
LOGDIR="${LOGDIR:-$UPGRADE_ROOT/logs}"
BKROOT="${BKROOT:-$UPGRADE_ROOT/backup}"
STATEFILE="${STATEFILE:-$UPGRADE_ROOT/state.env}"
FAILED_MARK="${FAILED_MARK:-$UPGRADE_ROOT/FAILED}"
LEAPP_REPORT="${LEAPP_REPORT:-/var/log/leapp/leapp-report.txt}"
LEAPP_UPGRADE_INITRAMFS="${LEAPP_UPGRADE_INITRAMFS:-/boot/initramfs-upgrade.x86_64.img}"
LEAPP_FAILED_MARK="${LEAPP_FAILED_MARK:-/var/lib/leapp/.leapp_upgrade_failed}"
UPGRADE_PATHS_JSON="${UPGRADE_PATHS_JSON:-/usr/share/leapp-repository/repositories/system_upgrade/common/files/upgrade_paths.json}"

_ts() { date '+%F %T'; }
log_info() { echo "[$(_ts)] [INFO ] $*"; }
log_warn() { echo "[$(_ts)] [WARN ] $*"; }
log_err()  { echo "[$(_ts)] [ERROR] $*" >&2; }
die()      { log_err "$*"; audit_event failure "msg=$*" "rc=1"; exit 1; }

require_root() {
  [ "$(id -u)" -eq 0 ] || die "必须以 root 执行（当前 uid=$(id -u)）"
}

# ---- 系统版本探测 ----
# CentOS 7 的 /etc/os-release 里 VERSION_ID 只有 "7"，
# 真正的小版本在 /etc/centos-release（如 "CentOS Linux release 7.9.2009"）。
detect_os() {
  OS_ID="unknown"; OS_NAME=""; OS_VERSION_ID=""; OS_MAJOR=""; OS_MINOR=""
  if [ -r /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    OS_ID="${ID:-unknown}"; OS_NAME="${NAME:-}"; OS_VERSION_ID="${VERSION_ID:-}"
  fi
  if [ "$OS_ID" = "centos" ] && [ -r /etc/centos-release ]; then
    local v
    v=$(sed -n 's/.*release \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' /etc/centos-release | head -1)
    [ -n "$v" ] && OS_VERSION_ID="$v"
  fi
  case "$OS_VERSION_ID" in
    *.*) OS_MAJOR="${OS_VERSION_ID%%.*}"; OS_MINOR="${OS_VERSION_ID#*.}" ;;
    "")  OS_MAJOR=""; OS_MINOR="" ;;
    *)   OS_MAJOR="$OS_VERSION_ID"; OS_MINOR="" ;;
  esac
}

# ---- 是否已装新内核但还没重启 ----
kernel_reboot_pending() {
  local newest running
  newest=$(rpm -q --qf '%{VERSION}-%{RELEASE}.%{ARCH}\n' kernel 2>/dev/null | sort -V | tail -1)
  running=$(uname -r)
  [ -n "$newest" ] && [ "$newest" != "$running" ]
}

# ---- leapp 报告判定 ----
# 【为什么不能只读报告文件】
#   leapp 只把 "Errors:" / "Inhibitors:" 汇总行打印到标准输出
#   （leapp/utils/output.py 的 _print_reports_summary），
#   /var/log/leapp/leapp-report.txt 里没有这两行 —— 早期版本的门禁脚本
#   直接 grep 报告文件里的这两行，结果是空转：永远判定为「无阻断」。
#   因此主依据是 leapp 命令的标准输出日志，报告文件只作兜底。
leapp_counts_from_log() {
  local f="$1"
  LEAPP_ERRORS=""; LEAPP_INHIBITORS=""
  [ -r "$f" ] || return 1
  LEAPP_ERRORS=$(grep -oE '^[[:space:]]+Errors:[[:space:]]+[0-9]+' "$f" | tail -1 | grep -oE '[0-9]+$')
  LEAPP_INHIBITORS=$(grep -oE '^[[:space:]]+Inhibitors:[[:space:]]+[0-9]+' "$f" | tail -1 | grep -oE '[0-9]+$')
  [ -n "$LEAPP_ERRORS" ] && [ -n "$LEAPP_INHIBITORS" ]
}

# 兜底：报告正文每条形如 "Risk Factor: <severity> (<flag>)"
# （模板见 leapp/utils/report.py；flag 取值来自 leapp.reporting.Groups，
#   INHIBITOR='inhibitor'、_ERROR='error'）
leapp_counts_from_report() {
  LEAPP_ERRORS=0; LEAPP_INHIBITORS=0
  [ -r "$LEAPP_REPORT" ] || return 1
  LEAPP_INHIBITORS=$(grep -c '^Risk Factor:.*(inhibitor)' "$LEAPP_REPORT" 2>/dev/null || true)
  LEAPP_ERRORS=$(grep -c '^Risk Factor:.*(error)' "$LEAPP_REPORT" 2>/dev/null || true)
  LEAPP_INHIBITORS="${LEAPP_INHIBITORS:-0}"; LEAPP_ERRORS="${LEAPP_ERRORS:-0}"
}

# leapp_gate <leapp 标准输出日志> [允许的 inhibitor 数，默认 0]
leapp_gate() {
  local logf="$1" allow="${2:-0}" log_exists=0
  [ -r "$logf" ] && log_exists=1
  if ! leapp_counts_from_log "$logf"; then
    log_warn "未能从 $logf 解析到汇总行，改用报告正文计数（$LEAPP_REPORT）"
    # 兜底本身是设计内的，但「主依据文件根本不存在」必须留痕：
    # 否则审计里会记下一个不存在的日志路径，回溯时被误导。
    [ "$log_exists" -eq 1 ] || audit_event gate_log_missing "log=$logf"
    leapp_counts_from_report || die "既无 leapp 输出日志也无报告文件，无法判定预检结果"
  fi
  log_info "leapp 判定: Errors=$LEAPP_ERRORS Inhibitors=$LEAPP_INHIBITORS（依据 $logf）"
  audit_event gate "errors=$LEAPP_ERRORS" "inhibitors=$LEAPP_INHIBITORS" "allow=$allow" "log=$logf" "log_exists=$log_exists" "report=$LEAPP_REPORT"
  if [ "$LEAPP_ERRORS" -ne 0 ] || [ "$LEAPP_INHIBITORS" -gt "$allow" ]; then
    audit_event gate_fail "errors=$LEAPP_ERRORS" "inhibitors=$LEAPP_INHIBITORS" "allow=$allow"
    audit_evidence leapp-report "$LEAPP_REPORT" 120
  fi
  [ "$LEAPP_ERRORS" -eq 0 ] || die "存在 $LEAPP_ERRORS 个 Error，禁止进入升级事务（详见 $LEAPP_REPORT）"
  [ "$LEAPP_INHIBITORS" -le "$allow" ] || die "存在 $LEAPP_INHIBITORS 个 Inhibitor，禁止进入升级事务（详见 $LEAPP_REPORT）"
}

# ---- 状态文件 ----
state_get() {
  [ -r "$STATEFILE" ] || return 1
  grep -E "^$1=" "$STATEFILE" | tail -1 | cut -d= -f2-
}
state_set() {
  mkdir -p "$(dirname "$STATEFILE")"
  touch "$STATEFILE"
  grep -v "^$1=" "$STATEFILE" > "$STATEFILE.tmp" 2>/dev/null || true
  printf '%s=%s\n' "$1" "$2" >> "$STATEFILE.tmp"
  mv "$STATEFILE.tmp" "$STATEFILE"
  audit_event state "key=$1" "value=$2"
}

# ---- 目标小版本解析 ----
# 规则（与实测一致）：
#   1. 官方 upgrade_paths.json 里当前版本登记的目标列表 = 官方支持路径
#   2. 镜像上必须真的存在（repomd.xml 返回 200），因为老小版本会被下架
#   3. 命中官方列表 -> 不需要任何 LEAPP_DEVEL_* 变量；
#      未命中 -> 需要 LEAPP_DEVEL_TARGET_RELEASE + LEAPP_UNSUPPORTED=1
#
# 【2026-12-04 真机实测后的两条修正】
#   (a) 探测源必须跟随「本机当前生效的发行版源」，不能写死 dl.rockylinux.org。
#       步骤 06 已用 lib/mirror.sh 把 Rocky 源切到实测最快的镜像（本机是阿里云），
#       升级事务也是从这些源取包；在另一个源上探测到 200，不代表事务取得到包。
#   (b) 兜底候选必须覆盖到 <next>.9。老小版本会被下架：实测镜像上
#       9.0~9.8 的 BaseOS repomd 全部返回 404，只剩 9.9；
#       而官方 upgrade_paths.json 只登记到 9.6。兜底只到 next.3 就会「全失败」。
#   (c) 不带 devel 变量时 leapp 取 target_versions[-1]
#       （leapp/cli/commands/command_utils.py 的 get_target_version），
#       8.10 下即 9.6 —— 9.6 已下架，所以解析结果必须指向真实存在的版本。

# 取出本机当前生效的发行版源前缀（形如 https://mirrors.aliyun.com/rockylinux）
# 只认「baseurl 里带 $releasever 且路径含 /BaseOS/」的行：未启用的段一律只有
# mirrorlist，不会命中，因此不会误取到停用源。
mirror_active_prefix() {
  local u
  u=$(grep -hE '^[[:space:]]*baseurl=' /etc/yum.repos.d/*.repo 2>/dev/null \
      | sed 's/^[[:space:]]*baseurl=//' \
      | grep -E '/BaseOS/' | grep -F '$releasever' | head -1)
  [ -n "$u" ] || return 1
  printf '%s\n' "${u%%/\$releasever*}"
}

# 探测顺序：当前生效源优先，官方源兜底（去重）
mirror_probe_prefixes() {
  local p seen=""
  for p in "$(mirror_active_prefix 2>/dev/null)" "https://dl.rockylinux.org/pub/rocky"; do
    [ -n "$p" ] || continue
    case " $seen " in *" $p "*) continue ;; esac
    seen="$seen $p"
    printf '%s\n' "$p"
  done
}

# mirror_has_release <版本>：任一探测源上 BaseOS repomd 返回 200 即算存在。
# 命中的源记在 MIRROR_HIT_PREFIX，供 resolve_target_release 写入审计。
# 无论成败都留一条 mirror_probe 事件，失败时能直接看到每个源的真实返回码。
mirror_has_release() {
  local v="$1" prefix code hit=0 detail=""
  MIRROR_HIT_PREFIX=""
  while IFS= read -r prefix; do
    [ -n "$prefix" ] || continue
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 \
           "$prefix/$v/BaseOS/x86_64/os/repodata/repomd.xml" 2>/dev/null || echo 000)
    detail="$detail ${prefix#*//}=${code}"
    if [ "$code" = "200" ]; then
      hit=1
      MIRROR_HIT_PREFIX="$prefix"
      break
    fi
  done < <(mirror_probe_prefixes)
  audit_event mirror_probe "ver=$v" "hit=$hit" "codes=$(echo "$detail" | tr -s ' ')"
  [ "$hit" = "1" ]
}

# resolve_target_release <下一个大版本>
# 输出： "<target> <official|unsupported>"；找不到可用版本时返回非 0
resolve_target_release() {
  local next="$1" official="" want="${LEAPP_TARGET_RELEASE:-}"
  if [ -r "$UPGRADE_PATHS_JSON" ]; then
    official=$(python3 - "$UPGRADE_PATHS_JSON" "$OS_VERSION_ID" <<'PYEOF'
import json, sys
path, cur = sys.argv[1], sys.argv[2]
data = json.load(open(path))
for distro in ("rocky", "centos"):
    table = (data.get(distro) or {}).get("default") or {}
    for key in (cur, cur.split(".")[0]):
        if key in table:
            print(" ".join(table[key]))
            raise SystemExit(0)
print("")
PYEOF
)
  fi
  local raw=() uniq=() v i seen=""
  [ -n "$want" ] && raw+=("$want")
  for v in $(echo "$official" | tr ' ' '\n' | sort -V -r); do raw+=("$v"); done
  # 兜底覆盖到 <next>.9：老小版本会被下架，官方表通常只登记到较旧的小版本
  for i in 9 8 7 6 5 4 3 2 1 0; do raw+=("$next.$i"); done
  for v in "${raw[@]}"; do
    [ -n "$v" ] || continue
    case " $seen " in *" $v "*) continue ;; esac
    seen="$seen $v"
    uniq+=("$v")
  done
  audit_event target_candidates "next=$next" "cand=$(echo "${uniq[*]}" | tr ' ' ',')"
  local picked=""
  for v in "${uniq[@]}"; do
    if mirror_has_release "$v"; then picked="$v"; break; fi
  done
  [ -n "$picked" ] || return 1
  local mode="unsupported"
  echo " $official " | grep -q " $picked " && mode="official"
  audit_event target_release "next=$next" "picked=$picked" "mode=$mode" \
              "probe_prefix=${MIRROR_HIT_PREFIX:-}" "official_list=$official"
  echo "$picked $mode"
}

# ---- 服务与 failed units 门禁 ----
# 【为什么需要】05 / 09 / 13 原来只打印 `systemctl is-active` 与 failed units 计数，
# 不参与放行判定 —— 验证步骤等于没把关。实测 2026-12-04：Rocky 9 上 `chronyd` 显示
# inactive，真因是 **chrony 包未安装**（`package chrony is not installed`），
# 既会被误读成「服务挂了」，又没有任何机制把真正的故障挡下来。
#
# 判定口径：
#   1. 必查服务（SERVICE_GATE_REQUIRED）必须 active，否则阻断；
#   2. 单元不存在（包未安装）的服务跳过并提示，不算失败 —— chronyd 就是这种情况；
#   3. 可选服务（SERVICE_GATE_OPTIONAL）非 active 只告警，不阻断；
#   4. `systemctl --failed` 必须为 0，否则阻断。
# 返回 0 = 放行；非 0 = 有阻断，调用方应 die。
SERVICE_GATE_REQUIRED="${SERVICE_GATE_REQUIRED:-sshd NetworkManager}"
SERVICE_GATE_OPTIONAL="${SERVICE_GATE_OPTIONAL:-chronyd}"
service_gate() {
  local label="${1:-service}" svc bad=0 skipped="" failed=0 state
  for svc in $SERVICE_GATE_REQUIRED $SERVICE_GATE_OPTIONAL; do
    if ! systemctl list-unit-files "$svc.service" --no-legend 2>/dev/null | grep -q .; then
      log_info "  $svc 单元不存在（包未安装），跳过"
      skipped="$skipped $svc"
      continue
    fi
    if systemctl is-active --quiet "$svc"; then
      log_info "  $svc active"
    else
      state=$(systemctl is-active "$svc" 2>&1 | head -1)
      log_warn "  $svc 未 active：$state"
      case " $SERVICE_GATE_REQUIRED " in
        *" $svc "*) bad=$((bad+1)) ;;
        *) log_warn "  $svc 属可选服务，不阻断" ;;
      esac
    fi
  done
  failed=$(systemctl --failed --no-legend --plain 2>/dev/null | wc -l | tr -d ' ')
  [ -n "$failed" ] || failed=0
  echo "  failed units: $failed"
  if [ "$failed" -gt 0 ]; then
    systemctl --failed --no-legend --plain 2>/dev/null | head -10 | sed 's/^/    /'
    bad=$((bad+1))
  fi
  audit_event service_gate "label=$label" "bad=$bad" "failed_units=$failed" "skipped=${skipped# }"
  [ "$bad" -eq 0 ]
}

# ---- 前置校验 ----
preflight() {
  require_root
  local free
  free=$(df -Pm / | awk 'NR==2{print $4}')
  audit_event preflight "root_free_mb=$free"
  [ "${free:-0}" -ge 10240 ] || die "根分区可用空间 ${free}MB < 10GB，升级会失败"
  if grep -qE '^PermitRootLogin (no|prohibit-password)' /etc/ssh/sshd_config 2>/dev/null; then
    log_warn "sshd 未允许 root 密码登录，升级过程可能失联；确认有控制台/带外访问"
  fi
  command -v systemctl >/dev/null 2>&1 || die "非 systemd 系统，不适用本套脚本"
}

# ---- 重启或提示 ----
reboot_or_prompt() {
  local why="${1:-}"
  audit_event reboot "why=$why" "auto=${UPGRADE_NO_REBOOT:-0}" "kernel=$(uname -r)"
  if [ "${UPGRADE_NO_REBOOT:-0}" = "1" ]; then
    log_warn "已到重启点（$why），但指定了不自动重启：请手动执行 systemctl reboot"
    return 0
  fi
  log_info "即将重启（$why），10 秒后执行；Ctrl-C 可取消"
  sync
  sleep 10
  systemctl reboot || reboot
  return 0
}

# ---- 确认默认引导项指向升级 initramfs ----
# leapp 正常会自己把默认引导项设成升级内核；这里只做确认与兜底修正，
# 避免「事务就绪但重启后进的是旧系统」。
ensure_upgrade_boot_entry() {
  command -v grubby >/dev/null 2>&1 || { log_warn "无 grubby，跳过引导项确认"; return 0; }
  local def idx
  def=$(grubby --default-kernel 2>/dev/null || true)
  audit_event boot_entry "default=$def"
  case "$def" in
    *upgrade*) log_info "默认引导项已是升级内核: $def"; return 0 ;;
  esac
  idx=$(grubby --info=ALL 2>/dev/null | awk '/^index=/{i=$0} /initramfs-upgrade/{print i; exit}' | cut -d= -f2)
  if [ -n "$idx" ]; then
    grubby --set-default "$idx" && log_info "默认引导项已改为 index=$idx（升级 initramfs）"
    audit_event boot_entry "set_index=$idx"
  else
    log_warn "未找到升级 initramfs 对应的引导项，请人工确认 GRUB 配置"
  fi
}

# ---- 升级前 IP 基线（供验证步骤比对网络是否保住）----
record_ip_baseline() {
  state_set PRE_IP "$(ip -4 -o addr show | awk '{print $2" "$4}' | sort | tr '\n' ' ')"
  state_set PRE_OS "${OS_ID:-unknown}-${OS_VERSION_ID:-unknown}"
  log_info "已记录升级前 IP 基线: $(state_get PRE_IP)"
  audit_event ip_baseline "ip=$(state_get PRE_IP)" "os=${OS_ID:-unknown}-${OS_VERSION_ID:-unknown}"
}

compare_ip_baseline() {
  local pre now
  pre=$(state_get PRE_IP 2>/dev/null || true)
  now=$(ip -4 -o addr show | awk '{print $2" "$4}' | sort | tr '\n' ' ')
  if [ -z "$pre" ]; then
    log_warn "没有升级前 IP 基线（$(basename "$STATEFILE") 无 PRE_IP），跳过比对"
    return 0
  fi
  if [ "$pre" = "$now" ]; then
    log_info "IP 与升级前完全一致: $now"
    audit_event ip_compare "result=same" "ip=$now"
  else
    log_warn "IP 与升级前不一致！升级前=[$pre] 当前=[$now]"
    audit_event ip_compare "result=changed" "before=$pre" "now=$now"
    return 1
  fi
}

# ---- 升级事务是否已就绪（等待重启）----
# leapp 在升级成功后会清掉升级 initramfs 与对应引导项，
# 所以「升级 initramfs 存在」就等价于「事务已就绪、等待重启」。
# 用 glob 而不是写死文件名，兼容不同跳/架构的命名差异。
leapp_upgrade_staged() {
  compgen -G "/boot/initramfs-upgrade*.img" >/dev/null 2>&1
}

# ---- 基础环境依赖：检查 + 缺失即装 ----
# 为什么需要：最小化安装的 CentOS 7 常常缺 python3 / dnf / grubby。
#   缺了不报错、只是静默降级 —— 例如 mirror_switch_rocky 在无 python3 时只
#   log_warn「保持现有源」，升级事务随后可能在目标用户空间构建阶段抓不到包。
#   所以必须在第一跳开始前补齐，而不是等某一跳失败再回头查。
#
# 用法：
#   ensure_prereqs pre    换源前：只检查「不装就无法安全换源」的硬依赖；
#                         缺了先用现有源尝试安装，仍缺则终止（绝不盲换源）。
#   ensure_prereqs post   换源并把系统升到 7.9 之后（01 的 1.6）：用已就绪的源补齐全部依赖；
#                         dnf 本身用 yum 引导安装，装好并验活后其余依赖才改用 dnf。
#                         绝不能放在 yum update 之前：7.9 的 dnf 栈在 7.5 用户空间上跑不起来（见 dnf_usable）。
#
# 命令 → 提供它的包（CentOS 7 / RHEL 7 系）
prereq_pkg() {
  case "$1" in
    bash) echo bash ;;
    yum) echo yum ;;
    rpm) echo rpm ;;
    systemctl) echo systemd ;;
    ip) echo iproute ;;
    curl) echo curl ;;
    awk) echo gawk ;;
    sed) echo sed ;;
    grep) echo grep ;;
    find) echo findutils ;;
    tar) echo tar ;;
    gzip) echo gzip ;;
    nmcli) echo NetworkManager ;;
    python3) echo python3 ;;
    dnf) echo dnf ;;
    grubby) echo grubby ;;
    lsblk) echo util-linux ;;
    ping) echo iputils ;;
    sort|uniq|cut|tr|wc|date|uname|df|du|tee|sha256sum|readlink) echo coreutils ;;
    *) echo "" ;;
  esac
}

# ---- dnf 是否真的可用（命令存在 != 能执行）----
# 【2026-12-13 真机实测，CentOS 7.5.1804】
#   从 7.9 vault 装上 dnf 之后，`command -v dnf` 是成功的，但 `dnf --version` 直接崩：
#     ImportError: /lib64/libmodulemd.so.1: undefined symbol: g_log_structured_standard
#   当时本机 glib2 是 2.54.2-2.el7，
#   `nm -D --defined-only /lib64/libglib-2.0.so.0 | grep -c g_log_structured_standard` 结果为 0；
#   而 vault 的 updates 提供 glib2-2.56.1-9.el7_9。
#   结论：7.9 的 dnf 栈装到还没升到 7.9 的用户空间上必然不可用。
#   处置：01 把 post 档挪到「1.5 yum update 升到 7.9」之后的 1.6；
#   并且选包管理器一律看「能不能执行」，绝不只看「命令在不在」。
#
# 【2026-12-13 真机实测，同一台机器，dnf 装得完全正确时】
#   即使 dnf 没问题，`dnf --version` 在中文 locale 下也会崩：
#     File "/usr/lib/python2.7/site-packages/dnf/cli/cli.py", line 137, in print_versions
#       sm_ui_time(pkg.installtime)))
#     UnicodeDecodeError: 'ascii' codec can't decode byte 0xe5 in position 4
#   sm_ui_time 在 zh_CN 下把日期格式化成「2026年12月13日」，第 4 个字节正是「年」
#   （0xe5 开头），Python 2 再用 ascii 解码就抛异常。本机 /etc/locale.conf 就是
#   LANG="zh_CN.UTF-8"，systemd 会把它传给续跑单元里的驱动进程，于是 dnf_usable
#   误判「不可用」，还会多跑一次无谓的 yum reinstall。
#   实测边界：repolist / list / check-update / makecache 在中文 locale 下全部正常，
#   只有 --version 会崩；LC_ALL=C 能覆盖 LANG 并让 --version 返回 0。
#   所以凡是探测 dnf 版本，一律用 ASCII 安全 locale。
dnf_usable() {
  command -v dnf >/dev/null 2>&1 || return 1
  LC_ALL=C LANG=C dnf --version >/dev/null 2>&1
}

PREREQ_PRE="bash yum rpm systemctl ip curl"
PREREQ_REQUIRED="bash yum rpm systemctl ip curl awk sed grep sort uniq find du df date uname tr cut wc tee tar gzip nmcli python3 dnf"
PREREQ_OPTIONAL="sha256sum grubby lsblk ping"

_prereq_missing() {
  local out="" c
  for c in $1; do
    command -v "$c" >/dev/null 2>&1 || out="$out $c"
  done
  echo "${out# }"
}

ensure_prereqs() {
  local mode="${1:-post}" list missing pkgs="" pm c pkg still req_still="" opt_still="" logf dnf_state="n/a"
  case "$mode" in
    pre)  list="$PREREQ_PRE" ;;
    post) list="$PREREQ_REQUIRED $PREREQ_OPTIONAL" ;;
    *)    die "ensure_prereqs: 未知模式 $mode（只支持 pre / post）" ;;
  esac
  logf="$LOGDIR/prereq-install.log"
  mkdir -p "$LOGDIR"

  # ---- 先定包管理器：post 档要先把 dnf 引导出来并验活 ----
  if [ "$mode" = post ]; then
    if ! command -v dnf >/dev/null 2>&1; then
      log_info "缺少 dnf：先用 yum 引导安装（装好后其余依赖改用 dnf）"
      if yum install -y dnf >>"$logf" 2>&1; then
        dnf_state=installed
        log_info "dnf 已装好：$(command -v dnf)"
      else
        tail -15 "$logf" 2>/dev/null
        die "dnf 引导安装失败（yum），详见 $logf"
      fi
    else
      dnf_state=present
    fi
    if dnf_usable; then
      pm=dnf
    else
      log_warn "dnf 存在但不可用：$(LC_ALL=C LANG=C dnf --version 2>&1 | tail -1)"
      log_info "用 yum 重装 dnf 栈（dnf / python2-libdnf / libdnf）后再验一次"
      yum reinstall -y dnf python2-libdnf libdnf >>"$logf" 2>&1 || log_warn "yum reinstall 返回非 0，继续复核"
      if dnf_usable; then
        dnf_state=repaired
        pm=dnf
        log_info "dnf 重装后可用：$(LC_ALL=C LANG=C dnf --version 2>&1 | head -1)"
      else
        dnf_state=broken
        pm=yum
        log_warn "dnf 仍不可用：其余依赖改用 yum 安装"
        log_warn "（CentOS 7 跳只有 01 与 lib/mirror.sh 用到 dnf，且 mirror.sh 自带 yum 回退）"
      fi
    fi
  else
    if dnf_usable; then pm=dnf; else pm=yum; fi
  fi

  missing=$(_prereq_missing "$list")
  if [ -z "$missing" ]; then
    log_info "基础依赖齐备（mode=$mode，pm=$pm）"
    audit_event prereq "mode=$mode" "pm=$pm" "dnf_state=$dnf_state" "missing=none" "installed=none" "still_required=none" "still_optional=none"
    return 0
  fi
  log_warn "缺少基础依赖（mode=$mode）：$missing"

  for c in $missing; do
    pkg=$(prereq_pkg "$c")
    [ -n "$pkg" ] && pkgs="$pkgs $pkg"
  done
  pkgs=$(printf '%s\n' $pkgs | sort -u | tr '\n' ' ')
  if [ -n "$pkgs" ]; then
    log_info "用 $pm 安装缺失依赖对应的包：$pkgs"
    if ! $pm install -y $pkgs >>"$logf" 2>&1; then
      tail -15 "$logf" 2>/dev/null
      log_warn "$pm 安装返回非 0，继续复核实际还缺什么"
    fi
  else
    log_warn "缺失项没有对应的包映射，跳过安装：$missing"
  fi

  still=$(_prereq_missing "$list")
  for c in $still; do
    case " $PREREQ_OPTIONAL " in
      *" $c "*) opt_still="$opt_still $c" ;;
      *)        req_still="$req_still $c" ;;
    esac
  done
  req_still="${req_still# }"; opt_still="${opt_still# }"

  audit_event prereq "mode=$mode" "pm=$pm" "dnf_state=$dnf_state" "missing=${missing// /,}" "installed=${pkgs// /,}" "still_required=${req_still:-none}" "still_optional=${opt_still:-none}"

  [ -n "$opt_still" ] && log_warn "可选依赖仍缺失（不阻断）：$opt_still"
  if [ -n "$req_still" ]; then
    if [ "$mode" = pre ]; then
      die "必需依赖仍缺失：$req_still（mode=pre，pm=$pm，详见 $logf）；换源前无法自举，请先手工安装或提供可用源"
    fi
    die "必需依赖仍缺失：$req_still（mode=$mode，pm=$pm，详见 $logf）"
  fi
  log_info "基础依赖已补齐（mode=$mode）"
  return 0
}

# ---- 目标大版本的 CPU 微架构要求：链条起点就 fail-fast ----
# 【2026-12-13 真机发现，10.20.1.239】
#   本机是 `QEMU Virtual CPU version 2.5+`，/proc/cpuinfo 里没有 avx2 / bmi1 / bmi2 /
#   f16c / fma / abm / movbe / xsave。Rocky 10 要求 x86-64-v3，leapp 的
#   `check_microarchitecture` actor 直接出 inhibitor（Sevity HIGH），
#   结果链条跑完 7→8、8→9 两跳（真机约 2 小时）才在最后一步停下。
#   该 actor 没有任何跳过开关：源码只有 `missing_flags -> _inhibit_upgrade`，
#   没有环境变量、answerfile 或配置分支（读的是目标机实际安装的
#   /usr/share/leapp-repository/repositories/system_upgrade/common/actors/
#   checkmicroarchitecture/libraries/checkmicroarchitecture.py，leapp-0.22.0-1.el9）。
#   强行绕过只会得到一个跑不起来的系统 —— 缺指令集时二进制会 Illegal instruction。
#
# 判据与该 actor 1:1 对齐（常量同名同值），绝不自己加严：
#   X86_64_BASELINE_FLAGS / X86_64_V2_FLAGS / X86_64_V3_FLAGS
CPU_FLAGS_BASELINE="cmov cx8 fpu fxsr mmx syscall sse sse2"
CPU_FLAGS_V2="cx16 lahf_lm popcnt pni sse4_1 sse4_2 ssse3"
CPU_FLAGS_V3="avx2 bmi1 bmi2 f16c fma abm movbe xsave"

cpu_info_flags() {
  [ -r /proc/cpuinfo ] || return 1
  awk '/^flags[[:space:]]*:/{ sub(/^flags[[:space:]]*:/, ""); print; exit }' /proc/cpuinfo
}

cpu_model_name() {
  [ -r /proc/cpuinfo ] || { echo unknown; return; }
  awk '/^model name[[:space:]]*:/{ sub(/^model name[[:space:]]*:/, ""); gsub(/^[ \t]+/, ""); print; exit }' /proc/cpuinfo
}

cpu_missing_flags() {
  local need="$1" have f missing=""
  have=" $(cpu_info_flags || true) "
  for f in $need; do
    case "$have" in *" $f "*) ;; *) missing="$missing $f" ;; esac
  done
  printf '%s' "${missing# }"
}

# 用法：check_target_cpu <target_major> <mode>
#   mode=run / auto-resume → 不满足即 die（链条起点就停，不白跑前面的跳）；
#   mode=dry              → 只告警，不终止。
#   已到达目标大版本时不做判定（那一跳已经不需要再升）。
check_target_cpu() {
  local target="${1:-10}" mode="${2:-run}" level need missing
  # leapp 只对目标大版本 9 / 10 有微架构要求，其他目标它自己也不检查
  case "$target" in
    9)  level="x86-64-v2"; need="$CPU_FLAGS_BASELINE $CPU_FLAGS_V2" ;;
    10) level="x86-64-v3"; need="$CPU_FLAGS_BASELINE $CPU_FLAGS_V2 $CPU_FLAGS_V3" ;;
    *)  return 0 ;;
  esac
  [ "${OS_MAJOR:-0}" -ge "$target" ] 2>/dev/null && return 0
  if [ "$(uname -m)" != "x86_64" ]; then
    log_info "架构 $(uname -m) 不是 x86_64：跳过 CPU 微架构预检（与 leapp 一致）"
    return 0
  fi
  if ! cpu_info_flags >/dev/null 2>&1; then
    log_warn "读不到 /proc/cpuinfo 的 flags 行：跳过 CPU 微架构预检（交给 leapp 预检判定）"
    return 0
  fi
  missing="$(cpu_missing_flags "$need")"
  if [ -z "$missing" ]; then
    audit_event cpu_gate "target=$target" "level=$level" "result=ok" "missing=none"
    log_info "CPU 满足 Rocky $target 的 $level 要求（$(cpu_model_name)）"
    return 0
  fi
  audit_event cpu_gate "target=$target" "level=$level" "result=blocked" "missing=${missing// /,}" "mode=$mode"
  log_err "CPU 不满足 Rocky $target 的 $level 要求，缺失标志：$missing"
  if [ "$mode" = dry ]; then
    log_warn "[dry-run] 不终止；真实执行时会在链条起点就停下"
    return 0
  fi
  die "目标 Rocky $target 需要 $level，本机 CPU（$(cpu_model_name)）不满足。
处置：在虚拟化平台把本机 vCPU 型号改为 host-passthrough 或 Haswell 及以上（或换一台满足 $level 的机器）后重跑。
     leapp 的 check_microarchitecture 没有跳过开关，绕过只会得到一个跑不起来的系统。"
}

# ---- 清理升级流程自己留下的 systemd 单元 ----
# 【2026-12-13 真机发现，10.20.1.239】
#   leapp 在升级事务里装 leapp_resume.service，等升级完成后的首次启动
#   （FirstBootPhaseTag.After）才由 remove_systemd_resume_service actor 移除它。
#   真机上 8→9 跳明明成功了，但 leapp_resume.service 在 21:12:20 跑
#   `leapp3 upgrade --resume` 时以 exit 1 结束
#   （ModelViolationError: The value of "distro" field is None），
#   FirstBoot 阶段没跑完，单元就残留成 enabled + failed。
#   后果：systemctl --failed 恒不为 0，05/09/13 的 service_gate 永远过不去 ——
#   即使系统本身完全健康（真机 sshd / NetworkManager / chronyd 全部 active）。
#
# 动作与 leapp 自己的 removeresumeservice library 1:1 对齐
# （读自 github.com/oamg/leapp-repository 的 libraries/removeresumeservice.py）：
#   systemctl disable leapp_resume.service
#   删除 /etc/systemd/system/leapp_resume.service
#   删除 multi-user.target.wants / default.target.wants 下的同名链接
# leapp 自己不做 daemon-reload 与 reset-failed（它在 FirstBoot 阶段里，后续流程会覆盖）；
# 我们要过「failed units 必须为 0」的硬门禁，所以必须补这两步。
#
# 注意：这是补上 leapp 本该做的清理，绝不放宽门禁 —— service_gate 仍然要求
#       systemctl --failed 为 0，其他任何 failed 单元照样阻断验收。
LEAPP_RESUME_UNIT=leapp_resume.service
LEAPP_RESUME_PATH=/etc/systemd/system/$LEAPP_RESUME_UNIT

cleanup_upgrade_leftovers() {
  local removed=no
  if [ -f "$LEAPP_RESUME_PATH" ]; then
    systemctl disable "$LEAPP_RESUME_UNIT" >/dev/null 2>&1 || true
    rm -f "$LEAPP_RESUME_PATH" \
          "/etc/systemd/system/multi-user.target.wants/$LEAPP_RESUME_UNIT" \
          "/etc/systemd/system/default.target.wants/$LEAPP_RESUME_UNIT"
    systemctl daemon-reload >/dev/null 2>&1 || true
    removed=yes
    log_info "已按 leapp removeresumeservice 的动作清理 $LEAPP_RESUME_UNIT（disable + 删单元与 .wants 链接）"
  fi
  # 残留的 failed 状态必须清掉，否则 service_gate 看到的仍是 failed。
  systemctl reset-failed "$LEAPP_RESUME_UNIT" >/dev/null 2>&1 || true
  # 驱动自己的续跑单元：到达目标后会 disable，但失败过的单元会一直留 failed 状态。
  systemctl reset-failed rocky-upgrade-resume.service >/dev/null 2>&1 || true
  # grep -c 在 0 命中时退出码为 1，不能再接 `|| echo 0`（会写出 "0 0" 进审计）。
  audit_event cleanup_leftovers "leapp_resume_removed=$removed" "failed_units_now=$(systemctl --failed --no-legend 2>/dev/null | grep -c . || true)"
}

# ---- 审计日志（必须先于 mirror.sh：镜像决策要写审计事件）----
LIBDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/audit.sh
. "$LIBDIR/audit.sh"
# ---- 镜像测速与切换（所有步骤脚本自动可用）----
# shellcheck source=lib/mirror.sh
. "$LIBDIR/mirror.sh"

# 每个进程（驱动或单步脚本）启动即开一个审计会话
audit_init