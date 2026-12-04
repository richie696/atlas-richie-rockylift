#!/bin/bash
# ==========================================================================
# 镜像测速与切换（由 lib/common.sh 末尾 source，所有步骤脚本自动可用）
# --------------------------------------------------------------------------
# 目标：把各版本的安装源切到「本机实测最快」的那个，而不是写死某一个。
#
# 【候选清单的依据】
#   下列每个前缀都做过 repomd.xml 的 HTTP 探测，路径形态各不相同，不能混用：
#     CentOS 7（已 EOL，内容迁到 vault）：
#       https://mirrors.aliyun.com/centos-vault/7.9.2009
#       https://mirrors.tuna.tsinghua.edu.cn/centos-vault/7.9.2009
#       https://mirrors.ustc.edu.cn/centos-vault/7.9.2009
#       https://mirrors.nju.edu.cn/centos-vault/7.9.2009
#       https://mirrors.tencent.com/centos-vault/7.9.2009
#       https://mirrors.huaweicloud.com/centos-vault/7.9.2009
#     Rocky（<ver> = 8.10 / 9.9 / 10.3 等）：
#       https://mirrors.aliyun.com/rockylinux/<ver>
#       https://mirrors.ustc.edu.cn/rocky/<ver>
#       https://mirrors.nju.edu.cn/rocky/<ver>
#       https://mirrors.tencent.com/rocky/<ver>
#       https://mirrors.huaweicloud.com/rocky/<ver>
#       https://dl.rockylinux.org/pub/rocky/<ver>
#   已排除：
#     vault.centos.org          -> 实测 403
#     清华 rocky 镜像            -> /rocky/ 与 /rockylinux/ 均 404（只镜像 CentOS vault）
#     ELevate                    -> 只核实了 repo.almalinux.org 一个源，没有可切换的候选
#
# 【安全边界】
#   1. 先测速再切换：不可达的候选直接淘汰；
#   2. 切换前整目录备份 /etc/yum.repos.d；
#   3. 切换后必须 dnf/yum makecache 通过，不通过就还原并试下一个；
#   4. 全部失败 -> 还原原始配置并告警，绝不把机器留在「没有可用源」的状态；
#   5. 只改 baseurl/mirrorlist，不改 repo id、不改 gpgkey、不动第三方源；
#   6. baseurl 里保留 $releasever 与 $basearch —— leapp 靠 --releasever 把
#      Rocky 9 的源文件当 Rocky 10 的目标源用，写死版本号会让升级事务抓错包。
#   7. 调用方传入「下一跳大版本」时，候选镜像必须在目标版本的 BaseOS repomd
#      上也返回 200 才允许被选中 —— 升级事务复用同一份源文件取目标包，
#      只验当前版本会选中「只留当前版本、目标版本已下架」的镜像。
#      未传下一跳大版本时行为与改动前完全一致（01 的 CentOS 7 选源不受影响）。
#
# 【可覆盖项】
#   MIRROR_OVERRIDE  强制使用某个前缀（跳过测速）
#   MIRROR_MIN_KBPS  低于该速度的候选不用，默认 200
#   MIRROR_SKIP=1    完全跳过镜像切换
# ==========================================================================

MIRROR_MIN_KBPS="${MIRROR_MIN_KBPS:-200}"
MIRROR_SKIP="${MIRROR_SKIP:-0}"
MIRROR_OVERRIDE="${MIRROR_OVERRIDE:-}"
MIRROR_PREFIX=""
MIRROR_LABEL=""
MIRROR_SPEED=""

# mirror_candidates <centos7|rocky>：输出 "label|前缀"，前缀不含版本号
mirror_candidates() {
  case "${1:-}" in
    centos7)
      cat <<'EOF'
aliyun|https://mirrors.aliyun.com/centos-vault
tuna|https://mirrors.tuna.tsinghua.edu.cn/centos-vault
ustc|https://mirrors.ustc.edu.cn/centos-vault
nju|https://mirrors.nju.edu.cn/centos-vault
tencent|https://mirrors.tencent.com/centos-vault
huawei|https://mirrors.huaweicloud.com/centos-vault
EOF
      ;;
    rocky)
      cat <<'EOF'
aliyun|https://mirrors.aliyun.com/rockylinux
ustc|https://mirrors.ustc.edu.cn/rocky
nju|https://mirrors.nju.edu.cn/rocky
tencent|https://mirrors.tencent.com/rocky
huawei|https://mirrors.huaweicloud.com/rocky
official|https://dl.rockylinux.org/pub/rocky
EOF
      ;;
    *) return 1 ;;
  esac
}

# mirror_probe_speed <仓库根 URL> <仓库子路径>：输出 KB/s；不可达返回非 0
# 测速样本取 repomd.xml 里登记的 primary.xml.gz（几 MB），只拉前 2MB：
# repomd.xml 本身只有几 KB，用它测速基本测的是延迟而不是吞吐。
mirror_probe_speed() {
  local base="$1" rel="$2" repomd primary code speed
  repomd="$base/$rel/repodata/repomd.xml"
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$repomd" 2>/dev/null || echo 000)
  [ "$code" = "200" ] || return 1
  primary=$(curl -s --max-time 15 "$repomd" 2>/dev/null \
            | tr '>' '\n' \
            | grep -o 'href="[^"]*primary\.xml\.gz"' \
            | head -1 | sed 's/href="//; s/"$//')
  if [ -n "$primary" ]; then
    speed=$(curl -s -o /dev/null -r 0-2097151 -w '%{speed_download}' --max-time 20 \
            "$base/$rel/$primary" 2>/dev/null || echo 0)
  else
    speed=$(curl -s -o /dev/null -w '%{speed_download}' --max-time 15 "$repomd" 2>/dev/null || echo 0)
  fi
  speed="${speed%%.*}"
  [ -n "$speed" ] || return 1
  echo "$(( speed / 1024 ))"
}


# ---- 下一跳目标版本校验 ----
# 【为什么必须校验】
#   leapp 升级事务用 --releasever <target> 复用 /etc/yum.repos.d 里同一份源文件
#   （libraries/dnfplugin.py 的 --releasever api.current_actor().configuration.version.target），
#   而本文件写进去的 baseurl 保留 $releasever，所以事务取目标包走的就是
#   mirror_switch_rocky 选中的那个镜像 —— 选源时只探测「当前版本」不够。
#   实测 2026-12-04：Rocky 9 的 9.0~9.8 在阿里云与官方源的
#   BaseOS repomd 全部 404，只剩 9.9；同期 8.10 与 8 两个路径都返回 200。
#   一旦选中只保留当前版本的镜像，升级事务会在目标用户空间构建阶段抓不到包，
#   而 resolve_target_release 的官方源兜底救不了 —— 事务不会去官方源取包。
#
# 【判定口径必须与 resolve_target_release 一致】
#   候选版本顺序 = LEAPP_TARGET_RELEASE（若设）→ upgrade_paths.json 官方列表（-V 降序）
#                 → <next>.9 … <next>.0，去重保序；
#   resolve_target_release 取「第一个在生效源或官方源上返回 200 的版本」，
#   所以这里按同一顺序找「第一个在候选镜像或官方源上存在的版本」，
#   并要求该版本在候选镜像上必须返回 200。
#   官方源前缀与 lib/common.sh 的兜底保持同一个值。
MIRROR_OFFICIAL_PREFIX="${MIRROR_OFFICIAL_PREFIX:-https://dl.rockylinux.org/pub/rocky}"

# mirror_http_code <URL>：只输出三位 HTTP 返回码，取不到时为 000
mirror_http_code() {
  local url="$1" code
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$url" 2>/dev/null || true)
  code="${code:0:3}"
  [ -n "$code" ] || code=000
  printf '%s' "$code"
}

# mirror_next_target_candidates <下一跳大版本>：按 resolve_target_release 的顺序输出候选版本
mirror_next_target_candidates() {
  local next="$1" official="" v i seen="" raw=""
  if [ -r "${UPGRADE_PATHS_JSON:-}" ] && command -v python3 >/dev/null 2>&1; then
    official=$(python3 - "${UPGRADE_PATHS_JSON}" "${OS_VERSION_ID:-}" <<'PYEOF'
import json, sys
path, cur = sys.argv[1], sys.argv[2]
try:
    data = json.load(open(path))
except Exception:
    raise SystemExit(0)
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
  [ -n "${LEAPP_TARGET_RELEASE:-}" ] && raw="$raw ${LEAPP_TARGET_RELEASE}"
  for v in $(echo "$official" | tr ' ' '\n' | sort -V -r); do raw="$raw $v"; done
  for i in 9 8 7 6 5 4 3 2 1 0; do raw="$raw $next.$i"; done
  for v in $raw; do
    [ -n "$v" ] || continue
    case " $seen " in *" $v "*) continue ;; esac
    seen="$seen $v"
    printf '%s\n' "$v"
  done
}

# mirror_next_target_check <候选前缀> <下一跳大版本>
# 返回 0：该镜像上「resolve_target_release 会选中的目标版本」BaseOS repomd 返回 200
# 返回 1：不可取，此时 MIRROR_NEXT_VER / MIRROR_NEXT_REASON / MIRROR_NEXT_CODE 给出依据
#   reason=next_hop_missing_on_mirror  官方源有该版本、候选镜像没有 -> 事务会抓不到包
#   reason=no_next_hop_release         候选镜像与官方源都没有任何可用目标版本
mirror_next_target_check() {
  local prefix="$1" next="$2" v code off
  MIRROR_NEXT_VER=""; MIRROR_NEXT_REASON=""; MIRROR_NEXT_CODE=""
  while IFS= read -r v; do
    [ -n "$v" ] || continue
    code=$(mirror_http_code "$prefix/$v/BaseOS/x86_64/os/repodata/repomd.xml")
    MIRROR_NEXT_VER="$v"; MIRROR_NEXT_CODE="$code"
    [ "$code" = "200" ] && return 0
    off=$(mirror_http_code "$MIRROR_OFFICIAL_PREFIX/$v/BaseOS/x86_64/os/repodata/repomd.xml")
    if [ "$off" = "200" ]; then
      MIRROR_NEXT_REASON="next_hop_missing_on_mirror"
      return 1
    fi
  done <<EOF
$(mirror_next_target_candidates "$next")
EOF
  MIRROR_NEXT_REASON="no_next_hop_release"
  MIRROR_NEXT_VER="${MIRROR_NEXT_VER:-none}"
  MIRROR_NEXT_CODE="${MIRROR_NEXT_CODE:-000}"
  return 1
}

# mirror_rank <kind> <版本> <仓库子路径>：按速度降序输出 "KB/s|label|前缀"
mirror_rank() {
  local kind="$1" ver="$2" rel="$3" label prefix kbps tmp
  tmp=$(mktemp 2>/dev/null) || return 1
  while IFS='|' read -r label prefix; do
    [ -n "$prefix" ] || continue
    if kbps=$(mirror_probe_speed "$prefix/$ver" "$rel" 2>/dev/null); then
      log_info "  候选 $label: ${kbps} KB/s"
      echo "$kbps|$label|$prefix" >> "$tmp"
    else
      log_warn "  候选 $label: 不可达或测速失败，淘汰"
    fi
  done <<EOF
$(mirror_candidates "$kind")
EOF
  sort -t'|' -k1,1nr "$tmp" 2>/dev/null
  rm -f "$tmp" 2>/dev/null || true
}

# mirror_pick_centos7：设置 MIRROR（含版本号的完整 vault 根），供步骤 01 写源
# 规则：按测速降序取第一个「os/updates/extras 三个仓库都返回 200」的候选。
mirror_pick_centos7() {
  local ver="${1:-7.9.2009}" line kbps label prefix repo code ok
  MIRROR=""; MIRROR_LABEL=""; MIRROR_SPEED=""
  if [ -n "${CENTOS7_MIRROR:-}" ]; then
    MIRROR="$CENTOS7_MIRROR"; MIRROR_LABEL="CENTOS7_MIRROR"
    log_info "使用 CENTOS7_MIRROR 指定的镜像: $MIRROR"
    return 0
  fi
  if [ -n "$MIRROR_OVERRIDE" ]; then
    MIRROR="$MIRROR_OVERRIDE/$ver"; MIRROR_LABEL="override"
    log_info "使用 MIRROR_OVERRIDE 指定的镜像: $MIRROR"
    return 0
  fi
  if [ "$MIRROR_SKIP" = "1" ]; then
    MIRROR="https://mirrors.aliyun.com/centos-vault/$ver"; MIRROR_LABEL="default"
    log_warn "MIRROR_SKIP=1：不测速，沿用默认 $MIRROR"
    return 0
  fi
  command -v curl >/dev/null 2>&1 || { log_warn "无 curl，无法测速，沿用默认阿里云"; MIRROR="https://mirrors.aliyun.com/centos-vault/$ver"; MIRROR_LABEL="default"; return 0; }
  log_info "开始 CentOS 7 vault 镜像测速（样本: os/x86_64 的 primary.xml.gz 前 2MB）"
  while IFS='|' read -r kbps label prefix; do
    [ -n "$prefix" ] || continue
    if [ "$kbps" -lt "$MIRROR_MIN_KBPS" ]; then
      log_warn "  $label 仅 ${kbps} KB/s < 阈值 ${MIRROR_MIN_KBPS}，跳过"
      continue
    fi
    ok=1
    for repo in os updates extras; do
      code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$prefix/$ver/$repo/x86_64/repodata/repomd.xml" 2>/dev/null || echo 000)
      [ "$code" = "200" ] || { ok=0; log_warn "  $label 的 $repo 仓库返回 $code"; break; }
    done
    [ "$ok" = "1" ] || continue
    MIRROR="$prefix/$ver"; MIRROR_LABEL="$label"; MIRROR_SPEED="$kbps"
    log_info "选定最快可用镜像: $label（${kbps} KB/s） -> $MIRROR"
    audit_event mirror "kind=centos7" "label=$label" "prefix=$MIRROR" "kbps=$kbps"
    return 0
  done <<EOF
$(mirror_rank centos7 "$ver" "os/x86_64")
EOF
  log_warn "没有候选通过校验，回退到默认阿里云 vault"
  MIRROR="https://mirrors.aliyun.com/centos-vault/$ver"; MIRROR_LABEL="default"
  audit_event mirror "kind=centos7" "label=default" "prefix=$MIRROR" "reason=fallback"
  return 0
}

# mirror_apply_rocky <前缀> <版本>：把发行版仓库段的 baseurl 换到指定镜像
# 只处理「已启用 + id 可识别 + 镜像上该子路径真的返回 200」的段，其余一律不动。
mirror_apply_rocky() {
  local prefix="$1" ver="$2"
  python3 - "$prefix" "$ver" <<'PYEOF'
import glob, sys, urllib.request
prefix, ver = sys.argv[1], sys.argv[2]
SUB = {'baseos': 'BaseOS', 'appstream': 'AppStream', 'extras': 'extras',
       'crb': 'CRB', 'plus': 'plus', 'highavailability': 'HighAvailability',
       'nfv': 'NFV', 'rt': 'RT', 'devel': 'devel', 'debug': 'debug'}
def probe(sub):
    url = '%s/%s/%s/x86_64/os/repodata/repomd.xml' % (prefix, ver, sub)
    try:
        r = urllib.request.urlopen(url, timeout=15)
        code = r.getcode()
        r.close()
        return code == 200
    except Exception:
        return False
def split_sections(lines):
    secs, cur_id, cur_body = [], None, []
    for ln in lines:
        s = ln.strip()
        if s.startswith('[') and s.endswith(']'):
            secs.append((cur_id, cur_body))
            cur_id, cur_body = s[1:-1], [ln]
        else:
            cur_body.append(ln)
    secs.append((cur_id, cur_body))
    return secs
def is_enabled(body):
    for ln in body:
        k, _, v = ln.partition('=')
        if k.strip().lower() == 'enabled':
            return v.strip().lower() not in ('0', 'false', 'no')
    return True
def rewrite_body(body, sub):
    out, has_base = [], False
    for ln in body:
        k = ln.partition('=')[0].strip().lower()
        if k in ('mirrorlist', 'metalink'):
            out.append('# ' + ln + '   # mirror.sh: 停用，改用 baseurl')
            continue
        if k == 'baseurl':
            if not has_base:
                out.append('baseurl=%s/$releasever/%s/$basearch/os/' % (prefix, sub))
                has_base = True
            else:
                out.append('# ' + ln)
            continue
        out.append(ln)
    if not has_base:
        out.append('baseurl=%s/$releasever/%s/$basearch/os/' % (prefix, sub))
    return out
changed = 0
for path in sorted(glob.glob('/etc/yum.repos.d/*.repo')):
    text = open(path).read()
    if 'rocky' not in text.lower():
        continue
    out, hit = [], False
    for sid, body in split_sections(text.splitlines()):
        key = (sid or '').strip().lower()
        if key in SUB and is_enabled(body):
            sub = SUB[key]
            if probe(sub):
                body = rewrite_body(body, sub)
                hit = True
                print('  [%s] -> %s/$releasever/%s' % (sid, prefix, sub))
            else:
                print('  [%s] 保持原样（镜像上无 %s 或不可达）' % (sid, sub))
        out.extend(body)
    if hit:
        open(path, 'w').write('\n'.join(out) + '\n')
        changed += 1
        print('  已改写 %s' % path)
print('  改写文件数: %d' % changed)
PYEOF
}

# mirror_switch_rocky <当前版本> [下一跳大版本]：
# 测速 -> （可选）下一跳目标版本校验 -> 切换 -> makecache 校验 -> 失败还原并试下一个
# 全部失败时还原原始仓库配置并告警，绝不把机器留在没有可用源的状态。
# 传入下一跳大版本时，候选必须在「当前版本」与「下一跳目标版本」的 BaseOS repomd
# 上都返回 200；不满足的候选淘汰并写一条 mirror_reject 审计事件。
# 不传时行为与改动前完全一致。
mirror_switch_rocky() {
  local ver="${1:-${OS_VERSION_ID:-}}" next="${2:-}" stamp bk ranked line kbps label prefix
  [ -n "$ver" ] || { log_warn "未提供版本号，跳过镜像切换"; return 0; }
  [ "$MIRROR_SKIP" = "1" ] && { log_warn "MIRROR_SKIP=1：跳过镜像切换，沿用现有源"; return 0; }
  command -v curl >/dev/null 2>&1 || { log_warn "无 curl，无法测速，保持现有源"; return 0; }
  command -v python3 >/dev/null 2>&1 || { log_warn "无 python3，无法安全改写源文件，保持现有源"; return 0; }
  stamp=$(date +%Y%m%d-%H%M)
  bk="$BKROOT/repos.$stamp"
  cp -a /etc/yum.repos.d "$bk" 2>/dev/null || {
    log_warn "备份 /etc/yum.repos.d 失败，为安全起见不做切换"
    return 0
  }
  log_info "仓库配置已备份到 $bk"
  if [ -n "$MIRROR_OVERRIDE" ]; then
    log_info "使用 MIRROR_OVERRIDE: $MIRROR_OVERRIDE"
    mirror_apply_rocky "$MIRROR_OVERRIDE" "$ver"
    if dnf makecache >/dev/null 2>&1 || yum makecache >/dev/null 2>&1; then
      log_info "已切换到指定镜像并通过 makecache"
      state_set MIRROR "override|$MIRROR_OVERRIDE"
      audit_event mirror "kind=rocky" "ver=$ver" "label=override" "prefix=$MIRROR_OVERRIDE" "verify=makecache_ok"
      return 0
    fi
    log_warn "指定镜像 makecache 失败，还原原始配置"
    cp -a "$bk/." /etc/yum.repos.d/ 2>/dev/null || true
    return 0
  fi
  log_info "开始 Rocky $ver 镜像测速（样本: BaseOS/x86_64/os 的 primary.xml.gz 前 2MB）"
  [ -n "$next" ] && log_info "下一跳校验已启用：候选必须在 Rocky $next 目标版本的 BaseOS repomd 上返回 200"
  ranked=$(mirror_rank rocky "$ver" "BaseOS/x86_64/os")
  [ -n "$ranked" ] || { log_warn "没有任何候选镜像可达，保持现有源"; audit_event mirror_skip "ver=$ver" "reason=no_candidate"; return 0; }
  while IFS='|' read -r kbps label prefix; do
    [ -n "$prefix" ] || continue
    if [ "$kbps" -lt "$MIRROR_MIN_KBPS" ]; then
      log_warn "候选 $label 仅 ${kbps} KB/s < 阈值 ${MIRROR_MIN_KBPS}，跳过"
      continue
    fi
    if [ -n "$next" ]; then
      if mirror_next_target_check "$prefix" "$next"; then
        log_info "  $label 下一跳 Rocky $next 目标版本 $MIRROR_NEXT_VER 可取（BaseOS repomd 200）"
      else
        log_warn "  候选 $label 淘汰：下一跳 Rocky $next 目标版本不可取（ver=$MIRROR_NEXT_VER reason=$MIRROR_NEXT_REASON code=$MIRROR_NEXT_CODE）"
        audit_event mirror_reject "kind=rocky" "label=$label" "prefix=$prefix" "ver=$MIRROR_NEXT_VER" "reason=$MIRROR_NEXT_REASON" "code=$MIRROR_NEXT_CODE"
        continue
      fi
    fi
    log_info "尝试切换到 $label（${kbps} KB/s）: $prefix"
    mirror_apply_rocky "$prefix" "$ver"
    if dnf makecache >/dev/null 2>&1 || yum makecache >/dev/null 2>&1; then
      log_info "已切换到 $label（${kbps} KB/s），makecache 通过"
      state_set MIRROR "$label|$prefix"
      audit_event mirror "kind=rocky" "ver=$ver" "label=$label" "prefix=$prefix" "kbps=$kbps" "verify=makecache_ok"
      return 0
    fi
    log_warn "$label 切换后 makecache 失败，还原并尝试下一个"
    cp -a "$bk/." /etc/yum.repos.d/ 2>/dev/null || true
  done <<EOF
$ranked
EOF
  log_warn "所有候选都失败，已还原原始仓库配置（$bk）"
  audit_event mirror_fail "ver=$ver" "restored=$bk"
  return 0
}


