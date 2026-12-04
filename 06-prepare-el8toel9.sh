#!/bin/bash
# ==========================================================================
# 步骤 06  8→9 工具链准备：把 leapp 三件套对齐到「自洽组合」
# --------------------------------------------------------------------------
# 前置：机器已是 Rocky Linux 8.x
# 幂等：可重复执行
#
# 【为什么必须固定版本——这是 8→9 的核心卡点】
#   leapp 的 repomap 有两个独立维度必须同时匹配：
#     (1) 格式版本 version_format —— loader 里硬编码比较，不等就报
#         "The repository mapping file is invalid: Get 1.2.1 required 2.0.0"
#     (2) 数据流版本 provided_data_streams —— checkconsumedassets actor 会把
#         「主版本号不等于当前 leapp 消费的数据流主版本」判为 inhibitor
#   实测各版本组合（数据取自 RPM 包内文件，非二手结论）：
#     leapp-upgrade 0.21.0-5  格式1.2.1 数据流3.0  upgrade_paths 无 rocky
#     leapp-upgrade 0.22.0-3  格式1.2.1 数据流3.0  upgrade_paths 有 rocky  <= 唯一自洽
#     leapp-upgrade 0.23.0    格式1.3.0
#     leapp-upgrade 0.24.0-1  格式1.3.0 数据流4.0  upgrade_paths 无 rocky
#     leapp-upgrade 0.25.0-2  格式2.0.0 数据流5.0  upgrade_paths 有 rocky（但数据不匹配）
#   => 0.22.0-3.el8.elevate.1 是唯一「格式1.2.1 + 数据流3.0 + 含 rocky 路径」的版本
#
# 【为什么目标源必须走 leapp-data-rocky 的自定义源文件】
#   leapp 内部 _DISTRO_REPOFILES_MAP 明确：Rocky 8 用 Rocky-*.repo，
#   Rocky 9 用 rocky.repo / rocky-addons.repo —— 源文件布局不同，
#   所以 Rocky 9 的目标仓库只能由 /etc/leapp/files/leapp_upgrade_repositories.repo
#   （scancustomrepofile actor 扫描）提供，repo id 形如 rocky9-baseos。
#   这正是 leapp-data-rocky 提供的内容，也是本跳不能换成 Rocky 官方包的原因。
#
# 【可移植性】
#   固定版本来自 ELevate el8 源。如果本机没有该源（例如从 Rocky 8 起步、
#   没走过 02），本步会先补写 ELevate el8 源再装；仍取不到就明确报错，
#   不会静默装上一个不自洽的组合。
# ==========================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

mkdir -p "$LOGDIR"
exec > >(tee -a "$LOGDIR/06-prepare-el8toel9.log") 2>&1
audit_trap_install

echo "########## 步骤 06 开始 $(date '+%F %T') ##########"
require_root
detect_os
[ "$OS_ID" = "rocky" ] && [ "$OS_MAJOR" = "8" ] || die "当前不是 Rocky 8（ID=$OS_ID MAJOR=$OS_MAJOR），终止"
log_info "系统: ${OS_NAME} ${OS_VERSION_ID}  内核: $(uname -r)"

echo "===== 6.0 切换到实测最快的 Rocky 8 源 ====="
# 只改发行版仓库段的 baseurl；ELevate el8 源不在候选内（只核实了 repo.almalinux.org 一个源）
# 第二个参数是「下一跳大版本」：本跳的升级事务会靠 --releasever 复用同一份源文件取
# Rocky 9 的目标包，所以候选镜像必须在 Rocky 9 目标版本的 BaseOS repomd 上也返回 200；
# 缺目标版本的镜像会被淘汰并留下 mirror_reject 审计事件。
mirror_switch_rocky "$OS_VERSION_ID" 9

echo "===== 6.1 解除 dnf.conf 里对 leapp 的排除项 ====="
# 上一跳 7→8 的 leapp 会把 exclude=python2-leapp,...,leapp 写进 /etc/dnf/dnf.conf，
# 留着会导致本步根本装不上 EL8 版 leapp。
if grep -qE '^exclude=.*leapp' /etc/dnf/dnf.conf 2>/dev/null; then
  cp -a /etc/dnf/dnf.conf "$BKROOT/dnf.conf.$(date +%Y%m%d-%H%M)"
  sed -i 's/^exclude=.*leapp.*/exclude=snactor/' /etc/dnf/dnf.conf
  log_info "已修正 exclude 行: $(grep ^exclude /etc/dnf/dnf.conf)"
else
  log_info "无需修正: $(grep ^exclude /etc/dnf/dnf.conf 2>/dev/null || echo '(无 exclude)')"
fi

echo "===== 6.2 确保 ELevate el8 源可用 ====="
PINS="leapp-0.20.0-2.el8_10 python3-leapp-0.20.0-2.el8_10 leapp-deps-0.20.0-2.el8_10 leapp-upgrade-el8toel9-1:0.22.0-3.el8.elevate.1 leapp-upgrade-el8toel9-deps-1:0.22.0-3.el8.elevate.1"

# 「可取」= 已安装 或 源里可安装。
# 不能只用 dnf list --available：它只列未安装的包，幂等重跑时已经装好的固定版本
# 会被判成「取不到」（实测 2026-12-04：五个包全部 rpm -q 命中，却被判失败）。
pin_satisfied() {
  rpm -q "$1" >/dev/null 2>&1 && return 0
  dnf list --available "$1" >/dev/null 2>&1
}

MISSING=""
for spec in $PINS; do
  pin_satisfied "$spec" || MISSING="$MISSING $spec"
done
if [ -n "$MISSING" ]; then
  log_warn "以下固定版本当前既未安装也取不到:$MISSING"
  log_warn "尝试补写 ELevate el8 源后重试"
  cat > /etc/yum.repos.d/elevate-el8.repo <<'EOF'
[elevate-el8]
name=ELevate el8
baseurl=https://repo.almalinux.org/elevate/el8/x86_64/
gpgcheck=1
gpgkey=https://repo.almalinux.org/elevate/RPM-GPG-KEY-ELevate
enabled=1
EOF
  dnf makecache >/dev/null 2>&1 || true
  MISSING=""
  for spec in $PINS; do
    pin_satisfied "$spec" || MISSING="$MISSING $spec"
  done
  [ -z "$MISSING" ] || die "补源后仍取不到:$MISSING（需按 README 决策 2 重新确认自洽组合；ELevate 源会下架旧版本）"
fi
log_info "固定版本全部可取（已安装或源内可安装）"

echo "===== 6.3 安装自洽组合 ====="
# 只装还没装的：避免每次重跑都让 dnf 重算一遍事务
NEED_INSTALL=""
for spec in $PINS; do
  rpm -q "$spec" >/dev/null 2>&1 || NEED_INSTALL="$NEED_INSTALL $spec"
done
if [ -n "$NEED_INSTALL" ]; then
  log_info "需要安装:$NEED_INSTALL"
  dnf install -y --allowerasing $NEED_INSTALL 2>&1 | tail -12
else
  log_info "固定版本已全部安装，跳过 dnf install"
fi
# 安装后逐个校验，dnf 失败不能继续往下跑
for spec in $PINS; do
  rpm -q "$spec" >/dev/null 2>&1 || die "固定版本安装失败: $spec"
done
log_info "固定版本校验通过"
rpm -qa | grep -E '^(leapp|python3-leapp|leapp-deps|leapp-upgrade-el8toel9)' | sort

echo "===== 6.4 三方一致性校验 ====="
LOADER=/usr/share/leapp-repository/repositories/system_upgrade/common/libraries/repomaputils.py
CFG=/usr/share/leapp-repository/repositories/system_upgrade/common/libraries/config/__init__.py
FMT=$(grep -oE "VERSION_FORMAT = '[0-9.]+'" "$LOADER" 2>/dev/null | grep -oE "[0-9.]+")
STREAM=$(grep -oE "CONSUMED_DATA_STREAM_ID = '[0-9.]+'" "$CFG" 2>/dev/null | grep -oE "[0-9.]+")
MAPFMT=$(python3 -c "import json;print(json.load(open('/etc/leapp/files/repomap.json')).get('version_format'))")
MAPSTREAM=$(python3 -c "import json;print((json.load(open('/etc/leapp/files/repomap.json')).get('provided_data_streams') or ['?'])[0])")
PESSTREAM=$(python3 -c "import json;print((json.load(open('/etc/leapp/files/pes-events.json')).get('provided_data_streams') or ['?'])[0])")
MAJOR=$(echo "$STREAM" | cut -d. -f1)
echo "  loader 期望格式  : $FMT"
echo "  loader 消费数据流: $STREAM"
echo "  repomap 实际格式 : $MAPFMT"
echo "  repomap 数据流   : $MAPSTREAM"
echo "  pes-events 数据流: $PESSTREAM"
[ "$FMT" = "$MAPFMT" ] || die "repomap 格式不一致（loader 期望 $FMT，实际 $MAPFMT）"
echo "$MAPSTREAM" | grep -q "^$MAJOR\." || die "repomap 数据流主版本不一致（期望 $MAJOR.x，实际 $MAPSTREAM）"
echo "$PESSTREAM" | grep -q "^$MAJOR\." || die "pes-events 数据流主版本不一致（期望 $MAJOR.x，实际 $PESSTREAM）"
log_info "一致性校验通过"

echo "===== 6.5 校验 rocky 升级路径存在（按当前小版本查，不写死 8.10）====="
python3 - "$UPGRADE_PATHS_JSON" "$OS_VERSION_ID" <<'PYEOF'
import json, sys
path, cur = sys.argv[1], sys.argv[2]
data = json.load(open(path))
table = (data.get("rocky") or {}).get("default") or {}
print("  rocky 升级路径:", table)
hit = None
for key in (cur, cur.split(".")[0]):
    if key in table:
        hit = key
        break
if hit is None:
    raise SystemExit("  !! 当前版本 %s 不在 rocky 升级路径表里" % cur)
print("  当前版本 %s 的目标列表: %s" % (hit, table[hit]))
PYEOF

echo "===== 6.6 确认 Rocky 9 目标源定义存在 ====="
if [ ! -f /etc/leapp/files/leapp_upgrade_repositories.repo ]; then
  log_warn "缺少 leapp-data-rocky 提供的目标源文件，尝试补装"
  dnf install -y leapp-data-rocky 2>&1 | tail -5
fi
[ -f /etc/leapp/files/leapp_upgrade_repositories.repo ] || die "仍缺少 /etc/leapp/files/leapp_upgrade_repositories.repo（由 leapp-data-rocky 提供）"
grep -c '^\[rocky9-' /etc/leapp/files/leapp_upgrade_repositories.repo | xargs -I{} echo "  rocky9-* 目标源数量: {}"
grep -q '^\[rocky9-baseos\]' /etc/leapp/files/leapp_upgrade_repositories.repo || die "目标源里缺少 rocky9-baseos"

echo "===== 6.7 CLI 自检 ====="
leapp --version 2>&1 | head -2

echo "########## 步骤 06 完成 $(date '+%F %T') ##########"
echo ">>> 执行 07-preupgrade-el8toel9.sh 做 8→9 预检"
