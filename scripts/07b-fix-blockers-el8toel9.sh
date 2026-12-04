#!/bin/bash
# ==========================================================================
# 步骤 07b  清除 8→9 预检阻断项 / 事务冲突
# --------------------------------------------------------------------------
# 前置：已跑过 07，/var/log/leapp/leapp-report.txt 存在
# 幂等：可重复执行
#
# 四个已知阻断点（均已在实测中遇到并验证处置有效）：
#   1) vdo 包缺失 → VDO 检查无法执行 → inhibitor「Cannot perform the VDO check」
#      处置：装 vdo 让检查真跑（本机无 VDO 设备，检查自然通过）
#   2) 目标发行版产品证书缺失 → inhibitor「Cannot find the product certificate file」
#      处置：从 Rocky 官方 leapp-upgrade 包补 prod-certs/9.9（该证书只服务 RHSM，
#            Rocky 不用订阅管理，属于形式校验）
#   3) sshd_config 未被本地修改 → inhibitor「Possible problems with remote login using root」
#      处置：在 PermitRootLogin yes 行尾加注释，rpm 就不再替换该文件，root 密码登录保留
#   4) rocky-logos 目录→软链 → 事务测试报
#      "file /usr/share/redhat-logos from install of rocky-logos-90.17-1.el9 conflicts
#       with file from package rocky-logos-86.3-1.el8"
#      处置：升级前移除 el8 的 rocky-logos / rocky-backgrounds
#   5) firewalld AllowZoneDrifting=yes → inhibitor
#      「Firewalld Configuration AllowZoneDrifting Is Unsupported」（RHEL 9 已移除该选项）
#      处置：按 leapp 报告给出的 remediation 改成 no（2026-12-04 真机实测）
# ==========================================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "$SCRIPT_DIR/lib/common.sh"
LOGDIR=/root/upgrade/logs
PKGDIR=/root/upgrade/pkg
mkdir -p "$LOGDIR" "$PKGDIR"
exec > >(tee -a "$LOGDIR/07b-fix-blockers.log") 2>&1
audit_trap_install

echo "########## 步骤 07b 开始 $(date '+%F %T') ##########"

echo "===== 7b.1 安装 vdo（让 VDO 检查可执行） ====="
if ! rpm -q vdo > /dev/null 2>&1; then
  dnf install -y vdo 2>&1 | tail -5
else
  echo "  vdo 已安装: $(rpm -q vdo)"
fi

echo "===== 7b.2 补齐 prod-certs/9.9（取自 Rocky 官方 leapp-upgrade 包） ====="
CERTDIR=/usr/share/leapp-repository/repositories/system_upgrade/common/files/prod-certs
if [ ! -f "$CERTDIR/9.9/479.pem" ]; then
  cd "$PKGDIR" || exit 1
  dnf download --destdir="$PKGDIR" --repoid=appstream leapp-upgrade-el8toel9-0.25.0-1.el8_10 2>&1 | tail -3
  RPM=$(ls -1 "$PKGDIR"/leapp-upgrade-el8toel9-0.25.0-1.el8_10*.rpm 2>/dev/null | head -1)
  if [ -n "$RPM" ]; then
    TMP=$(mktemp -d)
    (cd "$TMP" && rpm2cpio "$RPM" | cpio -idm 2>/dev/null)
    SRC="$TMP/usr/share/leapp-repository/repositories/system_upgrade/common/files/prod-certs"
    for v in 9.8 9.9; do
      [ -d "$SRC/$v" ] && cp -a "$SRC/$v" "$CERTDIR/" && echo "  已补 $CERTDIR/$v"
    done
  else
    echo "!! 未能下载 Rocky 官方 leapp-upgrade 包，prod-certs 无法补齐"
  fi
else
  echo "  prod-certs/9.9 已存在"
fi
ls -l "$CERTDIR/9.9/479.pem" 2>/dev/null || echo "  !! 9.9/479.pem 仍缺失"

echo "===== 7b.3 sshd_config 加注释，保留 root 密码登录 ====="
if grep -qE '^PermitRootLogin yes$' /etc/ssh/sshd_config; then
  cp -a /etc/ssh/sshd_config "/root/upgrade/backup/sshd_config.bak-$(date +%Y%m%d-%H%M)"
  sed -i 's/^PermitRootLogin yes$/PermitRootLogin yes # leapp: keep root password login for in-place upgrade/' /etc/ssh/sshd_config
  echo "  已修改: $(grep -nE '^PermitRootLogin' /etc/ssh/sshd_config | head -1)"
elif grep -qE '^PermitRootLogin yes *#' /etc/ssh/sshd_config; then
  echo "  已是 modified 状态（带注释），跳过"
else
  echo "  !! 未找到 'PermitRootLogin yes'，请人工确认 sshd 策略"
fi
sshd -t && echo "  sshd 配置语法 OK"

echo "===== 7b.4 移除会与 Rocky 9 冲突的 rocky-logos / rocky-backgrounds ====="
for p in rocky-logos rocky-backgrounds; do
  if rpm -q "$p" > /dev/null 2>&1; then
    echo "  移除 $p（$(rpm -q "$p")）"
    dnf remove -y "$p" 2>&1 | tail -3
  else
    echo "  $p 不存在，跳过"
  fi
done

echo "===== 7b.5 确认 answerfile 无未答项 ====="
leapp answer --section check_vdo.confirm=True 2>&1 | tail -2
grep -v '^#' /etc/leapp/answers/answerfile 2>/dev/null | grep -v '^$' || echo "  (无生效项)"

echo "===== 7b.6 关闭 firewalld AllowZoneDrifting（RHEL 9 已移除该选项）====="
FWCONF=/etc/firewalld/firewalld.conf
if [ -f "$FWCONF" ] && grep -qE '^AllowZoneDrifting=' "$FWCONF"; then
  if grep -qE '^AllowZoneDrifting=no$' "$FWCONF"; then
    echo "  已是 AllowZoneDrifting=no，跳过"
  else
    cp -a "$FWCONF" "/root/upgrade/backup/firewalld.conf.bak-$(date +%Y%m%d-%H%M)"
    sed -i 's/^AllowZoneDrifting=.*/AllowZoneDrifting=no/' "$FWCONF"
    echo "  已修改: $(grep -nE '^AllowZoneDrifting=' "$FWCONF")"
  fi
else
  echo "  未找到 $FWCONF 或其中无 AllowZoneDrifting 行，跳过"
fi

echo "########## 步骤 07b 完成 $(date '+%F %T') ##########"
echo ">>> 重跑 07-preupgrade-el8toel9.sh，确认 Errors: 0 且 Inhibitors: 0"
