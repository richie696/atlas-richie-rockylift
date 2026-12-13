#!/bin/bash
# ==========================================================================
# 步骤 01  CentOS 7.x 准备：换源前硬依赖预检 + 基线备份 + 换源 + 升到 7.9.2009 + 依赖补齐（dnf 由 yum 引导）
# --------------------------------------------------------------------------
# 前置：机器为 CentOS 7.5 ~ 7.9
# 幂等：可重复执行；每次执行前会重新备份仓库配置
# 结束：若装了新内核，必须 reboot 进入新内核后再执行 02（驱动会自动判断）
#
# 【可移植性】
#   镜像地址可用 CENTOS7_MIRROR 覆盖（默认清华 vault）。
#   换源前先探测三个仓库的 repomd.xml 是否真的返回 200 ——
#   换成不可达的源会让机器彻底失去包管理能力，必须先探后换。
# ==========================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"

STAMP=$(date +%Y%m%d-%H%M)
BK="$BKROOT/$STAMP"
mkdir -p "$LOGDIR" "$BK"
exec > >(tee -a "$LOGDIR/01-prepare-centos7.log") 2>&1
audit_trap_install
audit_snapshot pre-el7

# 镜像不写死：按本机实测速度在 6 个已验证的 vault 候选里选最快且三个仓库都可用的那个。
# CENTOS7_MIRROR / MIRROR_OVERRIDE 仍可强制指定；MIRROR_SKIP=1 可跳过测速。
mirror_pick_centos7 7.9.2009

echo "########## 步骤 01 开始 $(date '+%F %T') ##########"
require_root
detect_os
[ "$OS_ID" = "centos" ] && [ "$OS_MAJOR" = "7" ] || die "当前不是 CentOS 7（ID=$OS_ID MAJOR=$OS_MAJOR），终止"
log_info "系统: ${OS_NAME} ${OS_VERSION_ID}  内核: $(uname -r)"
log_info "使用镜像: $MIRROR"

echo "===== 1.0 换源前硬依赖检查（缺了无法安全换源）====="
ensure_prereqs pre

echo "===== 1.1 探测镜像可达性（先探后换）====="
for repo in os updates extras; do
  url="$MIRROR/$repo/x86_64/repodata/repomd.xml"
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$url" || echo 000)
  echo "  $repo -> $code  ($url)"
  [ "$code" = "200" ] || die "镜像不可达：$url 返回 $code；换 CENTOS7_MIRROR 后重试"
done

echo "===== 1.2 基线备份 -> $BK ====="
cp -a /etc/yum.repos.d "$BK/yum.repos.d"
cp -a /etc/redhat-release /etc/centos-release /etc/hosts /etc/passwd /etc/group "$BK/" 2>/dev/null
rpm -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort > "$BK/rpm-list.txt"
systemctl list-units --type=service --state=running --no-pager > "$BK/services-running.txt" 2>/dev/null
systemctl list-unit-files > "$BK/services-all.txt" 2>/dev/null
df -h > "$BK/df.txt"; ip addr > "$BK/ip-addr.txt"
record_ip_baseline
log_info "备份完成: $BK"

echo "===== 1.3 写入 vault 源 ====="
# 背景：mirrorlist.centos.org 已无 DNS；国内镜像把 7.x 内容迁到了 /centos-vault/，
#       老路径 /centos/7.x/ 全部 404。本地缓存的元数据里存的是已消失的绝对 URL，
#       所以必须清缓存 + 换 baseurl，否则 yum 必然 404。
mkdir -p "$BK/old-repos"
for f in /etc/yum.repos.d/*.repo; do
  [ -f "$f" ] && mv "$f" "$BK/old-repos/" 2>/dev/null
done
log_warn "原有源文件（含 EPEL 等）已移到 $BK/old-repos；升级期间只用 vault 源"
cat > /etc/yum.repos.d/CentOS-Base.repo <<EOF
[base]
name=CentOS-7.9.2009 - Base
baseurl=$MIRROR/os/x86_64/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-7

[updates]
name=CentOS-7.9.2009 - Updates
baseurl=$MIRROR/updates/x86_64/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-7

[extras]
name=CentOS-7.9.2009 - Extras
baseurl=$MIRROR/extras/x86_64/
gpgcheck=1
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-7

[centosplus]
name=CentOS-7.9.2009 - Plus
baseurl=$MIRROR/centosplus/x86_64/
gpgcheck=1
enabled=0
gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-CentOS-7
EOF

echo "===== 1.4 刷新 vault 源缓存 ====="
yum clean all >/dev/null 2>&1
yum makecache 2>&1 | tail -3
# 【2026-12-13 真机修正】依赖补齐不能放在这里：此刻系统还是 7.5，
#   7.9 vault 的 dnf 栈装上来会因为 glib2 版本不足直接崩（详见 lib/common.sh 的 dnf_usable）。
#   所以 post 档挪到 1.5 把系统升到 7.9 之后的 1.6。

echo "===== 1.5 升级系统到 7.9.2009 ====="
# 【2026-12-04 修正】原来写成 `yum update -y 2>&1 | tail -8`：
#   1) 管道会吞掉 yum 的退出码（拿到的是 tail 的），事务失败不会让本步失败；
#   2) 只靠后面的「版本是否 7.9」断言兜底，而幂等重跑时版本本来就已经是 7.9，
#      源坏了、事务报错也会静默通过 —— 这是升级链第一步，不能静默。
# 现在：退出码 + 输出里的错误行 + 版本断言三重判定，全量输出留档。
UPDATELOG="$LOGDIR/01-yum-update.log"
if ! yum update -y > "$UPDATELOG" 2>&1; then
  tail -15 "$UPDATELOG"
  die "yum update 事务失败（退出码非 0），详见 $UPDATELOG"
fi
tail -8 "$UPDATELOG"
# 【2026-12-13 真机修正】门禁不能把 yum/Python 的 locale 警告当成错误：
#   非交互 SSH 会话里 yum 第一行就会打 `Failed to set locale, defaulting to C`，
#   它以 `Failed` 开头，会被下面的正则命中。真机实测：事务退出码 0、日志末行是
#   `Complete!`、系统已到 7.9.2009、新内核 3.10.0-1160.119.1.el7_9 已装好，
#   却因为这一行被整步判失败。所以先滤掉已知良性行，剩下还有命中才算真的出错。
ERRLINES=$(grep -nE '^(Error|Failed|错误|失败)' "$UPDATELOG" | grep -v 'Failed to set locale' || true)
if [ -n "$ERRLINES" ]; then
  echo "$ERRLINES" | head -10
  die "yum update 输出含错误行，详见 $UPDATELOG"
fi
VER=$(sed -n 's/.*release \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' /etc/centos-release | head -1)
log_info "当前版本: $(cat /etc/centos-release)  内核: $(uname -r)"
audit_event yum_update "log=$UPDATELOG" "version=$VER"
[ "$VER" = "7.9" ] || die "升级后版本仍不是 7.9（实际 $VER），检查源与事务日志"

echo "===== 1.6 基础依赖补齐（dnf 由 yum 引导安装，其余改用 dnf）====="
# 必须放在 1.5 之后：只有系统已经是 7.9（glib2 2.56.x），7.9 vault 的 dnf 栈才跑得起来。
ensure_prereqs post
if dnf_usable; then
  log_info "dnf 可用：$(LC_ALL=C LANG=C dnf --version 2>&1 | head -1)"
else
  log_warn "dnf 不可用（详见 $LOGDIR/prereq-install.log）：其余依赖已改用 yum 安装"
fi

if kernel_reboot_pending; then
  log_warn "已安装新内核但当前运行的是旧内核：必须重启后再执行 02"
fi

echo "########## 步骤 01 完成 $(date '+%F %T') ##########"
echo ">>> reboot 进入新内核后执行 02-prepare-elevate-el7.sh（驱动会自动判断并重启）"
