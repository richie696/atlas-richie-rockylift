#!/bin/bash
# ==========================================================================
# 步骤 10  9→10 工具链准备：换成 Rocky 官方 el9toel10 组合
# --------------------------------------------------------------------------
# 前置：机器已是 Rocky Linux 9.x
# 幂等：可重复执行
#
# 【本步解决的两个历史遗留坑，都是上一跳留下的】
#   坑 1：/etc/dnf/dnf.conf 里的 exclude 列表
#     8→9 那一跳结束时，leapp 把本跳要用的包写进了排除项：
#       exclude=python3-leapp,leapp-upgrade-el8toel9,snactor,leapp
#     dnf 的 exclude 对 install/remove/download 一视同仁，所以 9→10 的
#     leapp 系包「查不到、装不上、也卸不掉」—— 必须先把它摘掉。
#   坑 2：ELevate 源里的 epoch:1 包会盖过官方包
#     ELevate 的 el9toel10 是 1:0.25.0-2.el9.elevate.2（epoch=1），
#     与官方 0.25.0-2.el9_9 相比 epoch 更大，dnf 会优先选它。
#     本步直接把 ELevate.repo 置 enabled=0，从源头上断掉这条路。
#
# 【为什么用官方包而不是 ELevate 的 el9toel10】
#   官方 leapp-upgrade-el9toel10-0.25.0-2.el9_9 自带完整的目标版本元数据：
#     repomap.json        version_format=2.0.0  provided_data_streams=["5.0"]
#     upgrade_paths.json  rocky: 9.9 -> ["10.3"]（官方支持路径）
#     prod-certs/10.0~10.3、distro/rocky/rpm-gpg/10/RPM-GPG-KEY-Rocky-10
#   Rocky 9 与 Rocky 10 的签名密钥不同，Rocky-10 key 由官方包随包分发，
#   leapp 在建目标用户空间时自动 import，gpgcheck 不需要手工绕过。
# ==========================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

mkdir -p "$LOGDIR" "$BKROOT"
exec > >(tee -a "$LOGDIR/10-prepare-el9toel10.log") 2>&1
audit_trap_install

echo "########## 步骤 10 开始 $(date '+%F %T') ##########"
require_root
detect_os
[ "$OS_ID" = "rocky" ] && [ "$OS_MAJOR" = "9" ] || die "当前不是 Rocky 9（ID=$OS_ID MAJOR=$OS_MAJOR），终止"
log_info "系统: ${OS_NAME} ${OS_VERSION_ID}  内核: $(uname -r)"

echo "===== 10.1 备份 dnf.conf 与第三方源 ====="
TS=$(date +%Y%m%d-%H%M)
cp -a /etc/dnf/dnf.conf "$BKROOT/dnf.conf.$TS" 2>/dev/null && log_info "已备份 /etc/dnf/dnf.conf"
for r in /etc/yum.repos.d/ELevate.repo /etc/yum.repos.d/elevate*.repo /etc/yum.repos.d/docker-ce.repo; do
  if [ -f "$r" ]; then
    cp -a "$r" "$BKROOT/$(basename "$r").$TS" && log_info "已备份 $r"
  fi
done

echo "===== 10.2 摘掉 dnf.conf 里对 leapp 的排除项 ====="
if grep -qE '^exclude=.*leapp' /etc/dnf/dnf.conf 2>/dev/null; then
  sed -i 's/^exclude=.*leapp.*/exclude=snactor/' /etc/dnf/dnf.conf
  log_info "已修正 exclude 行为: $(grep ^exclude /etc/dnf/dnf.conf)"
else
  log_info "当前 exclude: $(grep ^exclude /etc/dnf/dnf.conf 2>/dev/null | head -1)"
fi

echo "===== 10.3 禁用 ELevate / docker-ce 源 ====="
for r in /etc/yum.repos.d/ELevate.repo /etc/yum.repos.d/elevate*.repo /etc/yum.repos.d/docker-ce.repo; do
  if [ -f "$r" ]; then
    # 该文件里每个源小节都可能带 enabled=1，统一改写成 enabled=0
    sed -i 's/^enabled=.*/enabled=0/' "$r"
    log_info "$r -> 仍为 enabled=1 的行数: $(grep -c '^enabled=1' "$r" || true)"
  fi
done

echo "===== 10.4 卸载 8→9 遗留的 leapp 栈 ====="
for p in leapp-upgrade-el8toel9 leapp-upgrade-el8toel9-deps leapp-data-rocky leapp-deps-el9 leapp-repository-deps-el8 leapp-repository-deps-el9 leapp python3-leapp; do
  if rpm -q "$p" >/dev/null 2>&1; then
    log_info "卸载 $p ($(rpm -q "$p"))"
    dnf remove -y "$p" 2>&1 | tail -2
  fi
done

echo "===== 10.5 清掉 8→9 时代遗留的自定义目标源 ====="
# leapp-data-rocky 留下的 leapp_upgrade_repositories.repo 是 8→9 的 ELevate 专用物
# （rocky9-* 目标源），9→10 走官方包时用它会指错源，必须清掉。
# 注意：只动 *.repo，官方包自带的 json 数据文件不能动。
for f in /etc/leapp/files/*.repo; do
  [ -e "$f" ] || continue
  mv "$f" "$BKROOT/$(basename "$f").$TS" && log_info "已移出 $f"
done

echo "===== 10.5b 切换到实测最快的 Rocky 9 源 ====="
# 9→10 的 leapp 工具链来自发行版仓库，换快源直接缩短本跳下载时间；
# baseurl 保留 $releasever，leapp 仍能靠 --releasever 把它当 Rocky 10 目标源用。
# 第二个参数是「下一跳大版本」：升级事务复用同一份源文件取 Rocky 10 的目标包，
# 所以候选镜像必须在 Rocky 10 目标版本的 BaseOS repomd 上也返回 200；
# 缺目标版本的镜像会被淘汰并留下 mirror_reject 审计事件。
mirror_switch_rocky "$OS_VERSION_ID" 10

echo "===== 10.6 安装 Rocky 官方 9→10 工具链 ====="
dnf install -y \
  leapp-0.22.0-1.el9 \
  python3-leapp-0.22.0-1.el9 \
  leapp-deps-0.22.0-1.el9 \
  leapp-upgrade-el9toel10-0.25.0-2.el9_9 \
  leapp-upgrade-el9toel10-deps-0.25.0-2.el9_9 2>&1 | tail -15
for p in leapp python3-leapp leapp-deps leapp-upgrade-el9toel10; do
  rpm -q "$p" >/dev/null 2>&1 || die "$p 安装失败（固定版本取不到时需按 README 决策 5 重新确认组合）"
done

echo "===== 10.7 三件套一致性校验 ====="
LOADER=/usr/share/leapp-repository/repositories/system_upgrade/common/actors/targetcontentresolver/libraries/repomap_loader.py
CFG=/usr/share/leapp-repository/repositories/system_upgrade/common/libraries/config/__init__.py
FMT=$(grep -oE "VERSION_FORMAT = '[0-9.]+'" "$LOADER" 2>/dev/null | grep -oE "[0-9.]+")
STREAM=$(grep -oE "CONSUMED_DATA_STREAM_ID = '[0-9.]+'" "$CFG" 2>/dev/null | grep -oE "[0-9.]+")
MAPFMT=$(python3 -c "import json;print(json.load(open('/etc/leapp/files/repomap.json')).get('version_format'))")
MAPSTREAM=$(python3 -c "import json;print((json.load(open('/etc/leapp/files/repomap.json')).get('provided_data_streams') or ['?'])[0])")
PESSTREAM=$(python3 -c "import json;print((json.load(open('/etc/leapp/files/pes-events.json')).get('provided_data_streams') or ['?'])[0])")
MAJOR=$(echo "$STREAM" | cut -d. -f1)
echo "  loader 期望格式   : $FMT"
echo "  loader 消费数据流 : $STREAM"
echo "  repomap 实际格式  : $MAPFMT"
echo "  repomap 数据流    : $MAPSTREAM"
echo "  pes-events 数据流 : $PESSTREAM"
[ "$FMT" = "$MAPFMT" ] || die "repomap 格式不一致（loader 期望 $FMT，实际 $MAPFMT）"
echo "$MAPSTREAM" | grep -q "^$MAJOR\." || die "repomap 数据流主版本不一致（期望 $MAJOR.x，实际 $MAPSTREAM）"
echo "$PESSTREAM" | grep -q "^$MAJOR\." || die "pes-events 数据流主版本不一致（期望 $MAJOR.x，实际 $PESSTREAM）"
log_info "一致性校验通过"

echo "===== 10.8 打印当前版本的官方升级路径（目标小版本由 11/12 解析，这里只做确认）====="
python3 - "$UPGRADE_PATHS_JSON" "$OS_VERSION_ID" <<'PYEOF'
import json, sys
path, cur = sys.argv[1], sys.argv[2]
data = json.load(open(path))
table = (data.get("rocky") or {}).get("default") or {}
print("  rocky 升级路径表:", table)
hit = None
for key in (cur, cur.split(".")[0]):
    if key in table:
        hit = key
        break
if hit is None:
    raise SystemExit("  !! 当前版本 %s 不在 rocky 升级路径表里" % cur)
print("  当前版本 %s 的官方目标列表: %s" % (hit, table[hit]))
PYEOF

echo "===== 10.9 CLI 与数据文件自检 ====="
leapp --version 2>&1 | head -2
log_info "/etc/leapp/files 内容:"
ls -la /etc/leapp/files/
log_info "Rocky 10 GPG key（官方包自带，leapp 自动 import）:"
ls -l /usr/share/leapp-repository/repositories/system_upgrade/common/files/distro/rocky/rpm-gpg/10/ 2>/dev/null \
  || log_warn "未找到官方包自带的 Rocky-10 key 目录，目标事务的 gpgcheck 可能失败"

echo "########## 步骤 10 完成 $(date '+%F %T') ##########"
echo ">>> 执行 11-preupgrade-el9toel10.sh 做 9→10 预检"
