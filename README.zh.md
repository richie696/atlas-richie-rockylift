# Atlas Richie RockyLift

> [English](README.md) | 简体中文
>
> **CentOS 7 → Rocky Linux 8 / 9 / 10 原地升级驱动**：基于 ELevate + leapp，逐跳推进、跨重启续跑、硬门禁、镜像选源与结构化审计。
> Atlas Richie 是作者的个人品牌，RockyLift 是本项目名。

> 实测基线：**CentOS Linux 7.5.1804 → Rocky 8.10 → Rocky 9.9 → Rocky 10.3 (Red Quartz)**（测试机全链跑通）。
> 现在这套脚本由 **`run-upgrade.sh` 统一驱动**：在目标服务器上以 root 执行一条命令，
> 驱动自动判定当前处于哪一跳、跨重启续跑，直到到达目标大版本。
> 每一个步骤脚本仍可**单独执行**，日志统一落在 `/root/upgrade/logs/`。

## 📖 目录

- [🚀 怎么用](#-怎么用)
- [🗺️ 流程与状态机](#-流程与状态机)
- [📦 脚本清单](#-脚本清单)
- [🧩 关键技术决策](#-关键技术决策)
- [🚧 阻断项与处置](#-阻断项与处置)
- [⚠️ 回滚要点](#-回滚要点)
- [🔍 验收清单](#-验收清单)
- [🐛 本轮修掉的脚本缺陷](#-本轮修掉的脚本缺陷)
- [📝 审计日志](#-审计日志)
- [⚡ 最快源切换](#-最快源切换)
- [🧩 尚未自动化的两处](#-尚未自动化的两处)
- [🧪 验证状态（重要）](#-验证状态重要)
- [📎 参考](#-参考)
- [🤝 贡献](#-贡献)
- [🔐 安全上报](#-安全上报)
- [📄 许可](#-许可)

---

## 🚀 怎么用

### 1. 部署到目标服务器

```bash
# 在目标服务器上（root）
mkdir -p /root/upgrade/scripts
# 把本目录整个传上去（run-upgrade.sh、lib/、01~13 全部脚本）
# 例如从跳板机：scp -r atlas-richie-rockylift/* root@<目标机>:/root/upgrade/scripts/
```

> 目录名与仓库名一致：`atlas-richie-rockylift`。旧名 `rocky9-upgrade`（脚本集最初只为 9→10 那一跳写的）与 `centos-to-rocky-upgrade` 均为历史遗留。
> 关键约束：`run-upgrade.sh` 必须在 `scripts/` 的上一层；16 个步骤脚本与 `scripts/lib/` 必须同级放在 `scripts/` 内（步骤脚本用相对路径 source 公共库）。

### 2. 一条命令跑到底（跨重启续跑）

```bash
cd /root/upgrade/scripts
bash run-upgrade.sh --status     # 先看当前状态与下一步该做什么（不动系统）
bash run-upgrade.sh --dry-run    # 再看将执行哪些步骤（不动系统）
bash run-upgrade.sh              # 真正执行；到重启点会自己重启
# 机器起来后，再执行同一条命令即可继续（驱动按系统实际状态续跑）
```

| 参数 | 作用 |
|---|---|
| （无） | 执行/续跑下一步 |
| `--status` | 只打印当前系统、挂起事务、失败标记、下一步 |
| `--dry-run` | 只打印将执行的步骤，不动系统 |
| `--audit` | 打印审计时间线、关键决策、异常与证据路径 |
| `--to N` | 目标大版本，默认 `10`；`--to 9` 表示只升到 Rocky 9 就停。与 `--auto-resume` 合用时，该目标会被写进续跑单元的 `ExecStart`（见下方说明） |
| `--no-reboot` | 到重启点只提示，不自动重启（想自己挑窗口重启时用） |
| `--auto-resume` | **一条命令跑到底**：装好 systemd 续跑单元后**立即由它启动本次升级**，驱动从第一跳起就跑在 systemd 之下，之后每次重启自动续跑。单元的 `ExecStart` 带 `--to <当前解析出的目标大版本>`，重启后不会越过该目标继续升级 |
| `--clear-failed` | 排查完后清掉驱动写下的失败标记（原内容另存为 `FAILED.bak-<时间戳>`）；只清驱动自己的，不碰 leapp 的失败标记 |

### 3. 三种执行形态

| 形态 | 命令 | 适用场景 |
|---|---|---|
| 驱动全自动 | `bash run-upgrade.sh` | 常规升级；重启后重复执行同一条命令 |
| 驱动 + 自动续跑（推荐） | `bash run-upgrade.sh --auto-resume [--to N]` 一条命令 | 多跳长链路、想零人工干预；装完单元立即开跑，之后每次重启自动续跑；失败会自动停用单元并留失败标记，不会无限重启 |
| 逐步手工 | `bash scripts/10-prepare-el9toel10.sh`、`bash scripts/11-preupgrade-el9toel10.sh` … | 排障、只想做某一跳、想逐步确认 |

#### `--auto-resume` 与 `--to` 组合时的目标语义

`--auto-resume` 生成的单元会把**本次解析出的目标大版本**写进 `ExecStart`，形如：

```ini
ExecStart=/bin/bash /root/upgrade/scripts/run-upgrade.sh --to 9
```

因此 `bash run-upgrade.sh --auto-resume --to 9` 装出来的单元，在**每一次重启后都只会续跑到 Rocky 9 并执行 `09` 验证**，不会越过你指定的目标继续往 Rocky 10 升（不带 `--to` 时写进单元的就是默认目标 `10`）。

| 场景 | 行为 |
|---|---|
| `--auto-resume`（不带 `--to`） | 单元写 `--to 10`，重启后一路续跑到 Rocky 10 |
| `--auto-resume --to 9` | 单元写 `--to 9`，到 Rocky 9 就停并跑 `09` 验证；重启不会自动冲向 Rocky 10 |
| 之后想改目标 | 重新执行一次 `bash run-upgrade.sh --auto-resume --to <新目标>` 覆盖单元，再 `systemctl daemon-reload`（脚本本身会做） |

装完可以用 `systemctl cat rocky-upgrade-resume.service` 确认 `ExecStart` 里的 `--to` 与预期一致。

> ⚠️ 升级前必须有**快照或全量备份**：leapp 不提供自动回滚，这是唯一可靠退路。
> 升级窗口内业务需停机（每一跳重启两次）。

---

## 🗺️ 流程与状态机

```mermaid
flowchart TD
    A[run-upgrade.sh] --> B{探测系统}
    B -->|CentOS 7| C[01 换源+升7.9<br/>必要时重启]
    C --> D[02 装 ELevate leapp]
    D --> E[03 预检 与 03b 清阻断<br/>最多3轮收敛]
    E -->|Errors=0 Inhibitors=0| F[04 leapp upgrade<br/>重启两次]
    F --> G[05 验证 Rocky 8]
    G --> H[06 对齐 leapp 自洽组合]
    H --> I[07 预检 与 07b 清阻断]
    I -->|0/0| J[08 leapp upgrade<br/>重启两次]
    J --> K[09 验证 Rocky 9]
    K --> L[10 换官方 el9toel10 栈]
    L --> M[11 预检 与 11b 清阻断]
    M -->|0/0| N[12 leapp upgrade<br/>重启两次]
    N --> O[13 验证 Rocky 10 + 清理遗留]
    B -->|Rocky 8| H
    B -->|Rocky 9| L
    B -->|Rocky 10| O
    O --> P[完成]
```

驱动每次启动都按**系统实际状态**决定下一步，不依赖记忆：

| 检测到的状态 | 驱动的判断依据 | 动作 |
|---|---|---|
| `/boot/initramfs-upgrade*.img` 存在 | leapp 升级成功后会自动清掉它和引导项，所以它存在＝事务已就绪 | 直接重启进升级环境 |
| `/var/lib/leapp/.leapp_upgrade_failed` 存在 | 升级事务失败 | 硬停，按回滚要点处理 |
| `/root/upgrade/FAILED` 存在 | 驱动上次运行失败 | 硬停，排查后删除该文件再继续 |
| 已装新内核但 `uname -r` 是旧的 | 需要先进新内核（01 之后） | 重启 |
| `ID=centos MAJOR=7` | 起点 | 走 01 → 02/03/03b/04 |
| `ID=rocky MAJOR=8 / 9` | 中间跳 | 走对应跳 |
| `ID=rocky MAJOR>=目标` | 已到目标 | 执行对应验证脚本（05/09/13） |

---

## 📦 脚本清单

| # | 脚本 | 作用 | 关键产出 |
|---|---|---|---|
| — | `run-upgrade.sh` | **通用驱动**：自动判定跳数、预检收敛循环、跨重启续跑、硬门禁 | `logs/run-upgrade.log`、`state.env` |
| — | `scripts/lib/common.sh` | 公共库：日志、版本探测、leapp 判定、目标版本解析、前置校验、重启 | — |
| — | `scripts/lib/mirror.sh` | **镜像测速与切换**：按本机实测速度选最快源，失败自动还原 | `state.env` 的 `MIRROR` |
| — | `scripts/lib/audit.sh` | **审计日志**：结构化事件流、步骤边界、快照与证据留存、时间线汇总 | `audit/audit.log` 等 |
| 01 | `scripts/01-prepare-centos7.sh` | **换源前硬依赖预检（缺则安装）** + 基线备份 + 探测镜像可达性 + 换 vault 源 + 升到 7.9.2009 + **依赖补齐（dnf 由 yum 引导）** | `backup/<时间戳>/`、`logs/prereq-install.log` |
| 02 | `scripts/02-prepare-elevate-el7.sh` | 写 ELevate el7 源，装 leapp / leapp-upgrade / leapp-data-rocky | leapp 可用 |
| 03 | `scripts/03-preupgrade-el7toel8.sh` | 7→8 预检，记录升级前 IP 基线 | `logs/03-preupgrade-el7toel8.out` |
| 03b | `scripts/03b-fix-blockers-el7toel8.sh` | 卸已移除驱动 / 答确认项 / 移除 EL7 第三方包 | 阻断项清零 |
| 04 | `scripts/04-upgrade-el8.sh` | 7→8 升级事务 + 确认引导项 + 重启 | `logs/leapp-upgrade-el8.out` |
| 05 | `scripts/05-verify-el8.sh` | 验证 Rocky 8 + IP 基线比对 | 验收日志 |
| **06** | **`scripts/06-prepare-el8toel9.sh`** | **把 leapp 三件套对齐到唯一自洽组合（8→9 的核心卡点）** | repomap 1.2.1 + 数据流 3.0 |
| 07 | `scripts/07-preupgrade-el8toel9.sh` | 8→9 预检，**目标小版本自动解析** | `logs/07-preupgrade-el8toel9.out` |
| 07b | `scripts/07b-fix-blockers-el8toel9.sh` | 装 vdo / 补 prod-certs / sshd 加注释 / 删 rocky-logos | 阻断项清零 |
| 08 | `scripts/08-upgrade-el9.sh` | 8→9 升级事务 + 重启 | `logs/leapp-upgrade-el9.out` |
| 09 | `scripts/09-verify-el9.sh` | 验证 Rocky 9 + IP 基线比对 | 验收日志 |
| **10** | **`scripts/10-prepare-el9toel10.sh`** | **换 Rocky 官方 el9toel10 栈：修 exclude / 禁 ELevate 源 / 卸 el8toel9 残留** | leapp 0.22.0 + el9toel10 0.25.0 |
| 11 | `scripts/11-preupgrade-el9toel10.sh` | 9→10 预检，**目标小版本自动解析** | `logs/11-preupgrade-el9toel10.out` |
| 11b | `scripts/11b-fix-blockers-el9toel10.sh` | 移 dhclient 遗留配置 / **ifcfg→keyfile（动态识别网卡）** / 卸未签名包 / 清断链 / libdb 评估 | 阻断项清零 |
| 12 | `scripts/12-upgrade-el9toel10.sh` | 9→10 升级事务 + 重启 | `logs/leapp-upgrade-el10.out` |
| 13 | `scripts/13-verify-el10.sh` | 验证 Rocky 10 + 清理三处遗留（并包残留 / 畸形源文件 / 失效 leapp 栈） | 验收日志 |

## 🧩 关键技术决策

### 1. 两层结构：通用驱动 + 可单独执行的步骤脚本

| 层 | 承担什么 | 为什么这样切 |
|---|---|---|
| `run-upgrade.sh` | 判定当前处于哪一跳、预检收敛循环、跨重启续跑、统一重启、失败硬停 | 升级链路的难点不在任何单条命令，而在于「现在该做哪一步」和「什么时候能重启」。把这些判断集中在一处，步骤脚本就退化成幂等的单一动作 |
| `01`~`13` | 各自只做一件事，日志各自落盘 | 排障时能只重跑某一步；驱动出问题时也能退回手工逐步执行，不至于整套作废 |
| `scripts/lib/common.sh` | 版本探测、leapp 判定、目标版本解析、IP 基线、重启 | 判定逻辑如果散落在每个脚本里，必然出现「04 检查 Errors、07 检查别的」这种不一致；上一轮的门禁空转就是这么来的 |

### 2. leapp 的门禁依据是标准输出，不是报告文件

leapp 只把汇总行 `Errors:` / `Inhibitors:` 打印到标准输出（`leapp/utils/output.py` 的 `_print_reports_summary`），`/var/log/leapp/leapp-report.txt` 里没有这两行。

后果：任何 grep 报告文件里这两行的门禁都会永远判定为通过——这是最危险的一类缺陷，因为它不报错、只是不拦。

因此 `leapp_gate()` 的判定顺序是：

1. 主依据：leapp 命令的标准输出日志（`logs/0X-preupgrade-<跳>.out`，必须与预检脚本实际写入的 `OUT` 同名）里的汇总行；
2. 兜底：报告正文里逐条数 `^Risk Factor:.*(inhibitor)` 与 `(error)`（模板见 `leapp/utils/report.py`，flag 取值来自 `leapp.reporting.Groups`）；
3. 两者都拿不到 → 直接终止，不猜。

### 3. 目标小版本自动解析：先查官方路径表，再验镜像真存在

`resolve_target_release()` 的三条规则：

| 判定 | 依据 | 结果 |
|---|---|---|
| 官方支持路径 | `upgrade_paths.json` 里当前版本登记的目标列表 | 命中 → 不传任何 `LEAPP_DEVEL_*` 变量 |
| 镜像上真的存在 | curl 探测**本机当前生效的发行版源**上 `<ver>/BaseOS/x86_64/os/repodata/repomd.xml` 返回 200（官方源兜底） | 老小版本会被下架，表里有不代表现在还拉得到 |
| 都没命中 | — | 才带 `LEAPP_DEVEL_TARGET_RELEASE` + `LEAPP_UNSUPPORTED=1` |

探测源必须跟随本机生效源：06 已用 `scripts/lib/mirror.sh` 把 Rocky 源切到实测最快的镜像，升级事务也从这些源取包；**在另一个源上探测到 200，不代表事务取得到包**。

#### 实测结论（2026-12-04）

- 镜像上 Rocky 9 只剩 **9.9**：9.0~9.8 的 BaseOS repomd 在阿里云与官方源**全部返回 404**（目录还在，内容已下架）。
- `leapp-upgrade-el8toel9-1:0.22.0-3.el8.elevate.1` 的 `upgrade_paths.json` 只登记 `8.10 → [9.0 … 9.6]`，**不含 9.9**。
- 因此 8→9 必然走第三条：选中 9.9 并带 devel 变量。

为什么不能「不带变量让 leapp 自己选」：`leapp/cli/commands/command_utils.py` 的 `get_target_version()` 取 `target_versions[-1]`，8.10 下即 **9.6**；而 9.6 已下架，升级事务会抓不到任何包。带 `LEAPP_DEVEL_TARGET_RELEASE` 时 `vet_upgrade_path()` 直接按原值使用、不与路径表校验——这是 leapp 源码写明的行为，不是绕过。

每个候选的探测返回码都会写一条 `mirror_probe` 审计事件，候选清单写一条 `target_candidates`，选中结果写 `target_release`（含命中的探测源）。下次「探测全失败」时不用猜，直接看审计。

### 4. 三跳的工具链组合各不相同，不能互相套用

| 跳 | 组合 | 为什么 |
|---|---|---|
| 7→8 | ELevate el7 的 leapp + `leapp-data-rocky` | CentOS 7 已 EOL，只有 ELevate 源提供 el7 版 leapp |
| 8→9 | 固定 `leapp-0.20.0-2.el8_10` / `python3-leapp-0.20.0-2.el8_10` / `leapp-deps-0.20.0-2.el8_10` + `leapp-upgrade-el8toel9-1:0.22.0-3.el8.elevate.1` | repomap 有两个独立维度必须同时匹配：格式版本（loader 硬编码比较）与数据流主版本（checkconsumedassets 判 inhibitor）。实测只有 0.22.0-3 同时满足「格式 1.2.1 + 数据流 3.0 + upgrade_paths 含 rocky」 |
| 9→10 | Rocky 官方 `leapp-0.22.0-1.el9` + `leapp-upgrade-el9toel10-0.25.0-2.el9_9` | 官方包自带 repomap 2.0.0 / 数据流 5.0、`upgrade_paths.json`（rocky 9.9 → 10.3）、`prod-certs/10.x` 与 `RPM-GPG-KEY-Rocky-10` |

两个必须先做的前置动作（都在脚本里）：

- `/etc/dnf/dnf.conf` 的 `exclude` 里带 `leapp` 时，dnf 对 install / remove / download 一视同仁，leapp 系包会查不到、装不上、也卸不掉 → 06 与 10 先把该行改回 `exclude=snactor`；
- ELevate 的 el9toel10 带 `epoch:1`，会盖过官方的 `0.25.0-2.el9_9` → 10 直接把 `ELevate.repo` 置 `enabled=0`，从源头断掉。

### 5. 9→10 不需要自定义目标源

leapp 内部 `_DISTRO_REPOFILES_MAP` 里 rocky 的 `10` 与 `9` 用同名源文件，所以 Rocky 10 的目标仓库靠 dnf `--releasever 10.3` 切换即可，`leapp_upgrade_repositories.repo`（ELevate 那一套 `rocky9-*`）反而要清掉，否则会指错源。
`set_etc_releasever` 只在 releasever 文件已存在或用 RHUI 时才写，本机不写反而是正确行为。

### 6. ifcfg → keyfile 必须在升级前做完

Rocky 10 不再读 `/etc/sysconfig/network-scripts/ifcfg-*`。这是整条链路上唯一「升级会成功、但机器起来连不上」的风险点，所以 11b 在预检阶段就迁移：

- 用 `nmcli connection migrate` 转 keyfile（保留 UUID 与全部参数）；
- 不写死网卡名：遍历全部 `ifcfg-*`（跳过 `lo`），适配多网卡机器；
- 迁移前后比对完整 IP 集合，一旦变化立即终止并指向 `backup/network/` 下的备份。

### 7. 重启由驱动统一管，步骤脚本不自己重启

`leapp upgrade` 完成后只打印 `Reboot the system to continue`，不会替你重启。驱动传 `UPGRADE_DRIVER=1`，让 04 / 08 / 12 只准备事务，然后驱动确认 `/boot/initramfs-upgrade*.img` 存在（用 glob，不写死文件名）再统一重启——否则驱动进程会在自己发起的重启里被打断。

leapp 在升级成功后会清掉升级 initramfs 与对应引导项，所以「升级 initramfs 存在」就等价于「事务已就绪、等待重启」。驱动启动时先看这个，再看失败标记。

### 8. 只在最后一跳卸载 leapp

升级到 Rocky 10 后，el9 的 leapp 工具链已经不可用（实测 `leapp --version` 直接报 `importlib StopIteration`，python3.9 解释器也不在了）。但中间跳不能卸，否则下一跳没工具可用。所以清理只放在 13，且 13 的注释里明确写了「`--to 9` 的场景请用 09，不要执行本步的清理」。

### 9. CentOS 7 基础依赖预检：缺了就装，不等某一跳失败再回头查

最小化安装的 CentOS 7 常常缺 `python3` / `dnf` / `grubby`。缺了**不会报错，只会静默降级**——例如 `mirror_switch_rocky` 在没有 `python3` 时只打一条 `log_warn`「保持现有源」就继续往下走，升级事务随后可能在目标用户空间构建阶段抓不到包。所以依赖必须在第一跳开始前补齐，而不是等某一跳失败再回头查。

预检分两档，边界不同：

| 档位 | 调用点 | 检查范围 | 缺失处置 |
|---|---|---|---|
| `pre` | 01 的 `1.0`（**换源之前**） | 6 项硬依赖：`bash yum rpm systemctl ip curl` | 先用现有源尝试安装；仍缺即终止，**绝不盲换源** |
| `post` | 01 的 `1.6`（**换源并升到 7.9 之后**） | 必需 25 项 + 可选 4 项 | 用已就绪的 vault 源补齐；必需缺失 → 终止，可选缺失 → 仅告警 |

`post` 档里有两个先后依赖。第一，`dnf` 本身就是后面装依赖的工具，所以它缺失时**先用 `yum` 引导安装**（`dnf` 在 CentOS 7 上由 `extras` 仓库提供，1.3 写入的源已包含该仓库）。第二，**本档必须放在 `1.5 yum update` 把系统升到 7.9 之后**：7.9 vault 的 dnf 栈装到还没升级的 7.5 用户空间上必然跑不起来——真机实测 `dnf --version` 直接崩 `ImportError: /lib64/libmodulemd.so.1: undefined symbol: g_log_structured_standard`，当时本机 glib2 是 2.54.2（`nm -D --defined-only` 查该符号结果为 0），而 vault 的 updates 提供 2.56.1-9.el7_9。所以依赖补齐在 `1.6`，不在 `1.4`。

包名映射不靠猜，按 RPM 实际提供者写死：`systemctl`→`systemd`、`ip`→`iproute`、`awk`→`gawk`、`nmcli`→`NetworkManager`、`lsblk`→`util-linux`、`ping`→`iputils`，而 `sort/uniq/cut/tr/wc/date/uname/df/du/tee/sha256sum/readlink` 全部来自 `coreutils`。

安装结果**以命令是否真的存在为准**，不信任包管理器退出码：装完再复核一遍，仍缺必需项就 `die`。全程输出留档 `logs/prereq-install.log`，审计写 `prereq` 事件。

选包管理器一律看**能不能执行**，不看命令在不在：`dnf_usable()` 会真跑一次 `dnf --version`。dnf 装完若仍不可用，先 `yum reinstall dnf python2-libdnf libdnf` 修一次；仍不行就改用 `yum` 装其余依赖，并在审计里写 `dnf_state=broken`。这不阻断：CentOS 7 跳只有 `01` 与 `lib/mirror.sh` 用到 dnf，而 `mirror.sh` 自带 `yum` 回退。

---

## 🚧 阻断项与处置

下表每一行都是实测遇到并验证处置有效的；对应处置已固化在 `03b` / `07b` / `11b` 里，驱动会做「预检 → 处置 → 复检」最多 3 轮。

### 7→8

| 阻断项 | 成因 | 处置（03b） |
|---|---|---|
| 已移除的内核驱动仍在加载 | RHEL8 移除了 `pata_acpi` / `ata_piix`，仍加载就阻断 | `modprobe -r` 卸载 |
| answerfile 确认项未答 | `remove_pam_pkcs11_module_check` | `leapp answer --section ...confirm=True` |
| EL7 版第三方包 | `docker-ce` / `containerd.io` / `kubectl` 等在目标版本无对应包 | 升级前 `yum remove` |

### 8→9

| 阻断项 | 成因 | 处置（07b） |
|---|---|---|
| Cannot perform the VDO check | 缺 `vdo` 包，检查无法执行 | 装 `vdo`（本机无 VDO 设备，检查自然通过） |
| Cannot find the product certificate file | 缺 `prod-certs/9.9` | 从 Rocky 官方 `leapp-upgrade-el8toel9` 包里解出补齐（该证书只服务 RHSM，Rocky 不用订阅管理，属形式校验） |
| Possible problems with remote login using root | `sshd_config` 未被本地修改，rpm 会替换该文件 | 在 `PermitRootLogin yes` 行尾加注释 → rpm 不再替换，root 密码登录保留 |
| `rocky-logos` 文件冲突 | el9 的 `rocky-logos` 把目录变软链，与 el8 的文件冲突 | 升级前移除 `rocky-logos` / `rocky-backgrounds` |

### 9→10

| 阻断项 | 成因 | 处置（11b） |
|---|---|---|
| Upgrade inhibited due to usage of development variables | 预检时带了 `LEAPP_DEVEL_TARGET_RELEASE` | 目标在官方路径表内时去掉变量重跑即可，不需要 `LEAPP_UNSUPPORTED` |
| Deprecated DHCP plugin configured | `/usr/lib/NetworkManager/conf.d/10-dhcp-dhclient.conf` 写着 `dhcp=dhclient`。该文件是 7→8 那一跳 leapp 自己生成的，不属于任何 RPM（`rpm -qf` 返回 not owned），所以报告里说的 `/etc/NetworkManager` 找不到它 | 备份后移出该目录（静态 IP 机器本来就没用 DHCP 客户端） |
| Legacy network configuration found | `ifcfg-*` 还在 | `nmcli connection migrate` + IP 比对（见决策 6） |
| Packages not signed by the distribution vendor | `elevate-release` / `kernel-workaround` 等非官方签名包 | 升级前卸载，升完需要再从官方源装回 |
| 断链的 systemd 单元 | `vdo.service` 指向已不存在的文件 | 备份后移出 `multi-user.target.wants/` 下的断链 |
| libdb 依赖（MEDIUM，非阻断） | Rocky 10 不再包含 libdb | 11b 扫 `/opt` 与 `/usr/local` 下业务进程是否链接 libdb；命中则需先迁移数据（`db_converter`） |

---

## ⚠️ 回滚要点

> **leapp 不提供自动回滚。** 升级前必须有快照或全量备份，这是唯一可靠退路。

| 场景 | 判据 | 处置 |
|---|---|---|
| 升级事务失败 | `/var/lib/leapp/.leapp_upgrade_failed` 存在 | 驱动会硬停。不要重试升级，按备份恢复；leapp 日志在 `/var/log/leapp/` |
| 驱动某步失败 | `/root/upgrade/FAILED` 存在（含时间与 rc） | 排查后删除该文件再重跑 `run-upgrade.sh`；`--auto-resume` 单元也会被自动停用，避免无限重启循环 |
| 升级成功但网络不通 | 验证步骤 `compare_ip_baseline` 报不一致 | `backup/network/` 下有迁移前的 `ifcfg-*.orig`，用它还原；Rocky 10 只认 `/etc/NetworkManager/system-connections/` 下的 keyfile |
| 升级后业务异常需退回旧系统 | — | el8 / el9 旧内核在回滚窗口内会被保留（13.12 会列出），可从 GRUB 选旧内核启动；但文件系统层的变更不可逆，仍需靠快照 |
| 预检始终不收敛 | 连续 3 轮仍有阻断 | 驱动终止，需人工看 `/var/log/leapp/leapp-report.txt` |

---
## 🔍 验收清单

每一跳结束后，驱动会自动跑对应的验证脚本（`05` / `09` / `13`）。最后一跳的实测验收结果（测试机）：

| 项目 | 期望 | 实测值 |
|---|---|---|
| 发行版 | Rocky Linux 10.x | Rocky Linux release 10.3 (Red Quartz) |
| 内核 | el10_3 | `6.12.0-264.21.1.el10_3.x86_64` |
| glibc / systemd | el10 | `2.39-147.el10_3` / `257-33.el10.rocky.0.1` |
| dnf / rpm | el10 | `4.20.0-28.el10.rocky.0.1` / `4.19.1.1-29.el10_3` |
| openssh-server | el10 | `9.9p1-34.el10_3` |
| podman | el10 | `6.1.4-1.el10_3` |
| 服务 | sshd / NetworkManager / chronyd 全 active | 全 active，`systemctl --failed` = 0 |
| 网络 | IP / 网关 / DNS 与升级前一致 | 全部保留（与升级前 IP 基线逐项一致） |
| 网络配置形态 | 只剩 keyfile | `ens192.nmconnection` 生效，残留 ifcfg = 0 |
| 仓库 | 全部指向 Rocky 10 | baseos / appstream / extras 均为 Rocky Linux 10 |
| 签名 | Rocky 10 GPG key 已入库 | `RPM-GPG-KEY-Rocky-10` ✅ |
| 依赖完整性 | `dnf check` 干净 | 干净，dnf 无 failed loading 警告 |
| 业务数据 | 完好 | `/opt` 下的业务数据目录与归档文件均完好，未受升级影响 |
| 旧内核 | 保留 | el8 / el9 旧内核均在 |
| leapp 工具链 | 最后一跳后已清除 | `leapp` 命令消失 |

---

## 🐛 本轮修掉的脚本缺陷

审计与真机验证中发现并修掉的 24 处问题。第 1 项最危险——它不报错，只是永远不拦；第 9~24 项是三跳真机跑出来或收尾时暴露的。

| # | 缺陷 | 后果 | 修法 |
|---|---|---|---|
| 1 | 03 / 07 / 08 / 11 / 12 的门禁 grep 的是 `leapp-report.txt` 里的 `Errors:` / `Inhibitors:` 行 | 报告文件里没有这两行，门禁空转，预检从不真正把关 | 统一改用 `scripts/lib/common.sh` 的 `leapp_gate()`：主读标准输出日志，报告正文兜底 |
| 2 | 04 只检查 Errors 不检查 Inhibitors | 有 inhibitor 也能进升级事务 | 改用统一 `leapp_gate` |
| 3 | 11b 写死 `ifcfg-ens192` | 多网卡机器漏迁，升级后丢 IP | 遍历全部 `ifcfg-*`（跳过 lo）+ 比对完整 IP 集合 |
| 4 | 13 写死 `ip -4 addr show ens192` | 漏检其他接口 | 列出全部接口 + 与升级前 IP 基线比对 |
| 5 | 07 / 08 写死目标 9.9 且永远带 `LEAPP_UNSUPPORTED=1` | 目标版本变化即失败；带变量还会触发 devel inhibitor | 新增 `resolve_target_release()`（官方路径表 + 镜像探测）自动判定是否需要 devel 变量 |
| 6 | 06 写死断言 `8.10` 在路径表里；`dnf install` 无失败检查 | 换小版本就误判；装失败后继续往下跑 | 按当前小版本查表；固定版本取不到时先补 ELevate el8 源，仍取不到明确终止 |
| 7 | 02 / 10 的 install 无失败检查 | 包装不上也继续 | 逐个 `rpm -q` 校验 |
| 8 | 13 未检查 el9 leapp 工具链残留 | 升级后留着不可用的 leapp（`importlib StopIteration`） | 13 增加卸载并确认 `leapp` 命令消失 |
| 9 | `mirror_has_release` 写死探测 `dl.rockylinux.org` | 与已切换的生效源不一致，「探测到 200」不等于事务取得到包 | 优先探测本机生效源（从 `/etc/yum.repos.d` 的 baseos 段解析前缀），官方源兜底；每个候选的返回码写进 `mirror_probe` 事件 |
| 10 | 兜底候选只到 `<next>.3` | 镜像上 9.0~9.8 全部下架、只剩 9.9，候选里根本没有 9.9 → 直接报「探测全失败」 | 兜底扩展到 `<next>.9` 降序并去重；候选清单写 `target_candidates` 事件 |
| 11 | `audit_event` 的控制台提示走 stdout | `$(resolve_target_release 9)` 的返回值被日志污染，`TARGET_RELEASE` 会变成 `[2026-12-04` | 控制台提示改走 stderr；落盘到 `audit.log` 的记录不变 |
| 12 | 07 / 11 在 if-else 之后**又无条件跑一次** `leapp preupgrade` | 第二次不带 devel 变量并覆盖 `$OUT`，门禁读到的是错的那份日志；预检耗时翻倍 | 删除重复行；11 的 official 分支显式 `env -u` 清掉 devel 变量 |
| 13 | 06 用 `dnf list --available` 判断固定版本是否可取 | 该命令只列**未安装**的包，幂等重跑时已装好的版本必被判成「取不到」 | 改为「已安装 或 源内可安装」；6.3 只装缺失项并逐个 `rpm -q` 校验 |
| 14 | 13.9 卸载 leapp 前没摘 `dnf.conf` 的 exclude，且包名列表漏了 el10 依赖包 | 第三跳的 leapp 在升级事务里把 `exclude=leapp-upgrade-el9toel10,leapp,python3-leapp,...` 写了回去，`dnf remove` 被整体过滤 → `All matches were filtered out by exclude filtering` → `Nothing to do`；leapp 命令留在系统上不可用，而 13 只 `log_warn` 仍返回 rc=0 | 卸载前先把 exclude 行改回 `exclude=snactor`（与 06 / 10 一致）；包名补 `leapp-deps-el10` / `leapp-repository-deps-el10`；卸载后打印 `rpm -qa | grep leapp` 便于核对 |
| 15 | `--auto-resume` 续跑单元只 `enable`、没有任何 `disable` 逻辑 | 日志声称「驱动失败时会停用该单元」，实际不会；成功跑完 05/09/13 后单元仍 enabled，之后每次重启都重复执行 | 单元加 `ExecStopPost=/usr/bin/systemctl disable rocky-upgrade-resume.service`：续跑结束（成功或失败）即失效；而 04/08/12 触发升级事务重启时服务被系统杀掉、`ExecStopPost` 不执行，单元保持 enabled 正好让重启后续跑继续。**该修法已被 #18 推翻并取代** |
| 16 | 01 的 `yum update -y 2>&1 \| tail -8` | 管道把 yum 的退出码换成 `tail` 的，事务失败不会让本步失败；唯一兜底是「版本是否 7.9」断言，而幂等重跑时版本本来就是 7.9，源坏了也会静默通过 | 改为退出码 + 输出里的 `Error`/`Failed` 行 + 版本断言三重判定，全量输出留档 `logs/01-yum-update.log`，并写 `yum_update` 审计事件 |
| 17 | 05 / 09 / 13 的服务检查只打印 `systemctl is-active` 与 failed units 计数 | 验证步骤不参与放行判定，等于没把关；且 `chronyd` 在 Rocky 9/10 上显示 inactive 的真因是 **chrony 包未安装**，会被误读成服务故障 | 新增 `scripts/lib/common.sh` 的 `service_gate()`：必查服务（sshd / NetworkManager）必须 active；单元不存在（包未安装）跳过并提示；可选服务非 active 只告警；`systemctl --failed` 必须为 0；结果写 `service_gate` 审计事件。05/09/13 改为 `service_gate ... \|\| die` |
| 18 | 沿用 #15 的 `ExecStopPost` 自我禁用 | systemd 停掉一个**仍在 activating** 的 oneshot 时照样执行 `ExecStopPost`（真机探针实测 + systemd v257 `service_enter_signal()` 源码：STOP_SIGTERM / STOP_SIGKILL 分支直接 `service_enter_stop_post()`，`service.c` 里没有任何关机豁免）。于是 04/08/12 触发升级事务重启时单元被 disable，**下一次启动不再续跑**，多跳链在第一跳之后就断了 | 单元去掉 `ExecStopPost`；禁用改由驱动显式完成：到达目标大版本并跑完 05/09/13 后 `systemctl disable` 并写 `resume_unit_disabled` 审计事件；失败仍由 `on_exit` 停用；重启路径（`REBOOTING=1`）保持 enabled |
| 19 | 依赖预检的 `post` 档放在 01 的 `1.4`（`yum update` **之前**），且只用 `command -v dnf` 判断包管理器 | 从 7.9 vault 装上 dnf 后 `command -v dnf` 成功，但 `dnf --version` 直接崩：`ImportError: /lib64/libmodulemd.so.1: undefined symbol: g_log_structured_standard`（本机 glib2 2.54.2，`nm -D --defined-only` 查该符号结果为 0；vault 的 updates 提供 2.56.1-9.el7_9）。预检于是选了一个不可用的包管理器，`01` 整步失败并写下失败标记 | `post` 档挪到 `1.5` 升到 7.9 之后的 `1.6`；新增 `dnf_usable()`（真跑一次 `dnf --version`）作为选包管理器的唯一依据，不可用先 `yum reinstall dnf python2-libdnf libdnf` 修一次，仍不可用则改用 `yum` 并写 `dnf_state=broken` |
| 20 | 01 的 `1.5` 错误行门禁 `^(Error\|Failed\|错误\|失败)` 会命中良性 locale 警告 | 非交互 SSH 会话里 yum 第一行就是 `Failed to set locale, defaulting to C`，以 `Failed` 开头。真机实测事务退出码 0、日志末行是 `Complete!`、系统已到 7.9.2009、新内核 3.10.0-1160.119.1.el7_9 已装好，却因为这一行整步判失败并写下失败标记 | 先滤掉已知良性行（`grep -v 'Failed to set locale'`），剩下还有命中才 `die`；命中行照旧打印留证 |
| 21 | `next_action()` 里 `rpm -q --qf` 的格式串漏了 `\n` | 装了多内核时 rpm 把所有内核版本连成一行，`sort -V \| tail -1` 只看到一行，`--status` 的「已安装」显示成 `3.10.0-862.el7.x86_643.10.0-1160.119.1.el7.x86_64`，并原样写进审计的 `decision` 事件 | 格式串补 `\n`（与 `kernel_reboot_pending()` 保持一致） |
| 22 | `dnf_usable()` 直接跑 `dnf --version`，没有固定 locale | 中文 locale 下 `dnf --version` 会崩：`dnf/cli/cli.py:137 print_versions` 调 `sm_ui_time(pkg.installtime)`，在 zh_CN 下把日期格式化成「2026年12月13日」，第 4 个字节是「年」（0xe5），Python 2 用 ascii 解码就抛 `UnicodeDecodeError`。本机 `/etc/locale.conf` 就是 `LANG="zh_CN.UTF-8"`，systemd 会把它传给续跑单元里的驱动进程，于是 dnf 被误判不可用，还多跑一次无谓的 `yum reinstall` | 所有 dnf 版本探测一律带 `LC_ALL=C LANG=C`（实测能覆盖 `LANG=zh_CN.UTF-8` 并返回 0）。边界已实测：`repolist` / `list` / `check-update` / `makecache` 在中文 locale 下本来就正常，只有 `--version` 会崩 |
| 23 | `03b` 的 3b.1 写死只查 `pata_acpi` / `ata_piix` | 真机上 leapp 报的已移除驱动是 `floppy`（已加载、0 占用），脚本却打印「驱动状态 OK」，预检仍被 `Leapp detected loaded kernel drivers which have been removed in RHEL 8` 这个 inhibitor 挡住，3 轮复检后整条链停下 | 改为从 `/var/log/leapp/leapp-report.txt` 解析被移除的驱动清单（写死的两个只作兜底）；对每个仍加载的驱动先写 `/etc/modprobe.d/leapp-removed-<驱动>.conf` 拉黑（`floppy` 是 udev 探测到虚拟软驱后自动加载的，只卸载会被重新拉起来），再 `modprobe -r`，失败则 `dracut -f` 后重试 |
| 26 | 链条被阻断时 `leapp_resume.service` 残留为 enabled + failed，`systemctl --failed` 恒不为 0 | leapp 要等升级完成后的首次启动（`FirstBootPhaseTag.After`）才由 `remove_systemd_resume_service` actor 移除该单元。真机 10.20.1.239 上 8→9 跳成功了，但 `leapp_resume.service` 在 21:12:20 跑 `leapp3 upgrade --resume` 时以 exit 1 结束（`ModelViolationError: The value of "distro" field is None`），FirstBoot 阶段没跑完，单元就残留下来。于是 `09` 的 `service_gate` 永远被 `failed units: 2` 挡住 —— 即使系统本身完全健康（真机 sshd / NetworkManager / chronyd 全部 active） | 新增 `cleanup_upgrade_leftovers()`：对 `leapp_resume.service` 按 leapp `removeresumeservice` library 的动作 1:1 清理（`systemctl disable` + 删 unit 文件 + 删 `multi-user.target.wants` / `default.target.wants` 链接），再补 leapp 自己不做的 `daemon-reload` 与 `reset-failed`（含驱动自己的续跑单元）。驱动在每跳验收之前调用。**不放宽门禁**：`service_gate` 仍然要求 failed units 为 0，其他 failed 单元照样阻断 |
| 25 | 链条起点没有「目标版本 CPU 微架构」预检 | Rocky 10 要求 x86-64-v3，而 leapp 的 `check_microarchitecture` actor 只在 9→10 那一跳的预检里才判定。真机 10.20.1.239 是 `QEMU Virtual CPU version 2.5+`，缺 avx2 / bmi1 / bmi2 / f16c / fma / abm / movbe / xsave，于是 7→8、8→9 两跳（真机约 2 小时）全部白跑，最后停在 `11` 的第 3 轮预检（`errors=0 inhibitors=1`）。该 actor 源码只有 `missing_flags -> _inhibit_upgrade`，没有环境变量 / answerfile / 配置分支，**没有跳过开关**；强行绕过只会得到一个缺指令集就跑不起来的系统 | 新增 `common.sh` 的 `check_target_cpu()`：判据与 leapp 的 `X86_64_BASELINE_FLAGS` / `X86_64_V2_FLAGS` / `X86_64_V3_FLAGS` 常量 1:1 对齐（绝不自行加严），驱动在装续跑单元之前就判定；不满足即 `die` 并写 `cpu_gate` 审计事件，给出「在虚拟化平台把 vCPU 型号改为 host-passthrough 或 Haswell 及以上」的处置。`--dry-run` 只告警不终止；非 x86_64、读不到 `/proc/cpuinfo`、目标大版本不是 9/10 时，与 leapp 一致地跳过 |
| 24 | `05` / `09` 只在「到达目标大版本」分支里跑（`OS_MAJOR >= TARGET_MAJOR`） | `--to 10` 的多跳链里，7→8 和 8→9 之后完全不验收：真机 20:13 升到 Rocky 8.10 后，日志里没有「步骤 05」/ `service_gate` / `ip_compare`，审计里只有 `pre-el7` 快照、没有 `post-el8`，驱动直接进了 `06`。某一跳把系统搞坏（IP 变了、sshd 没起来）不会被当场发现，而且下一跳的 `record_ip_baseline` 会覆盖掉原始 CentOS 7 基线 | 改为「只要当前是 Rocky 就先跑对应大版本的验收脚本」，只有到达目标大版本才停用续跑单元 |

---

## 📝 审计日志

每一步的关键动作都会写一条结构化审计事件。出问题时用一条命令回溯，不需要去翻十几个文本日志。

### 落盘位置

| 路径 | 内容 |
|---|---|
| `/root/upgrade/audit/audit.log` | 事件流：单行、管道分隔、`key=value`，追加不覆盖 |
| `/root/upgrade/audit/snapshots/` | rpm 集合快照（带 sha256），用于比对升级前后包差异 |
| `/root/upgrade/audit/evidence/` | 失败现场副本：leapp 报告尾部、驱动日志尾部 |

`/root/upgrade` 不在升级事务的清理范围内，所以审计链能活过每一跳重启。

### 记录了哪些事件

| 事件 | 含义 |
|---|---|
| `session_start` | 每个进程启动：主机、OS、内核、pid、目标大版本 |
| `step_begin` / `step_end` | 步骤边界、耗时、`rc`（EXIT 钩子，`die` 也能留下 rc） |
| `driver_step_begin` / `driver_step_end` | 驱动调用子脚本的边界、rc 与耗时 |
| `decision` | 驱动判定的下一步（os / major / target / next） |
| `preupgrade_round` | 每一轮预检的 Errors 与 Inhibitors |
| `gate` / `gate_fail` | leapp 门禁判定与依据文件；失败时自动留存 leapp 报告尾部 |
| `target_release` | 解析出的目标小版本，以及是 official 还是 unsupported |
| `mirror` / `mirror_fail` / `mirror_skip` | 选中镜像、实测 KB/s、makecache 校验结果；全部失败时记录还原路径 |
| `mirror_reject` | 候选镜像缺少下一跳目标版本被淘汰：含 `label` / `prefix` / `ver` / `reason` / `code` |
| `state` | `state.env` 的每一次变更 |
| `ip_baseline` / `ip_compare` | 升级前 IP 基线与比对结果 |
| `boot_entry` / `reboot` / `upgrade_staged` | 引导项、重启点、升级事务就绪 |
| `prereq` | 基础依赖预检：档位（`pre` / `post`）、实际用的包管理器、dnf 状态（`installed` / `present` / `repaired` / `broken`）、缺失项、已装包、仍缺的必需项与可选项 |
| `clear_failed` | 用 `--clear-failed` 清掉驱动失败标记（原内容另存为 `FAILED.bak-*`） |
| `preflight` / `snapshot` | 前置校验结果与 rpm 快照 |
| `failure` / `evidence` / `evidence_missing` | 失败与证据留存 |

快照点：`01` 之前 `pre-el7`，`05` / `09` / `13` 各一次 `post-el8` / `post-el9` / `post-el10`。

### 怎么用

```bash
bash run-upgrade.sh --audit                       # 时间线 + 关键决策 + 异常 + 非零退出
grep 'event=mirror' /root/upgrade/audit/audit.log # 只看选源决策与实测速度
grep 'event=step_end' /root/upgrade/audit/audit.log | grep -v 'rc=0'
```

单条事件形如：

```
2026-12-04T11:35:07+0800|sid=20261204-113504-84442|step=scripts/10-prepare-el9toel10.sh|event=mirror|kind=rocky|ver=9.9|label=aliyun|prefix=https://mirrors.aliyun.com/rockylinux|kbps=5120|verify=makecache_ok
```

---

## ⚡ 最快源切换

`scripts/lib/mirror.sh` 负责「按本机实测速度选源」，被 `scripts/lib/common.sh` 末尾 source，所有步骤脚本自动可用。

### 候选清单（每个都实测过 repomd.xml 返回 200）

| 系统 | 候选前缀 | 备注 |
|---|---|---|
| CentOS 7（已 EOL，内容在 vault） | `mirrors.aliyun.com/centos-vault`、`mirrors.tuna.tsinghua.edu.cn/centos-vault`、`mirrors.ustc.edu.cn/centos-vault`、`mirrors.nju.edu.cn/centos-vault`、`mirrors.tencent.com/centos-vault`、`mirrors.huaweicloud.com/centos-vault` | 统一拼 `/7.9.2009/{os,updates,extras}/x86_64/` |
| Rocky 8 / 9 / 10 | `mirrors.aliyun.com/rockylinux`、`mirrors.ustc.edu.cn/rocky`、`mirrors.nju.edu.cn/rocky`、`mirrors.tencent.com/rocky`、`mirrors.huaweicloud.com/rocky`、`dl.rockylinux.org/pub/rocky` | 统一拼 `/<版本>/<Repo>/x86_64/os/`；各镜像路径形态不同，不能混用 |

已排除：`vault.centos.org`（实测 403）；清华的 Rocky 镜像（`/rocky/` 与 `/rockylinux/` 均 404，它只镜像 CentOS vault）；ELevate（只核实了 `repo.almalinux.org` 一个源，没有可切换候选，所以 02/06 的 ELevate 源保持原样）。

### 怎么判「最快」

1. 先探 `repomd.xml` 是否 200，不可达直接淘汰；
2. 从 repomd 里取出 `primary.xml.gz` 的路径，只拉前 2MB，用 `curl` 的 `speed_download` 算 KB/s —— repomd.xml 本身只有几 KB，用它测出来的基本是延迟不是吞吐；
3. 按速度降序排，低于 `MIRROR_MIN_KBPS`（默认 200）的候选不用；
4. CentOS 7 额外要求 `os` / `updates` / `extras` 三个仓库都返回 200 才算可用；
5. **06 / 10 额外要求「下一跳目标版本」在该镜像上也返回 200** —— 见下方专节。

### 下一跳目标版本校验（06 / 10 传入下一跳大版本）

选源时只探测**当前版本**是不够的。升级事务不会去别的源取包：leapp 用 `--releasever <target>` 复用 `/etc/yum.repos.d` 里同一份源文件（`libraries/dnfplugin.py`），而 `scripts/lib/mirror.sh` 写进去的 `baseurl` 保留 `$releasever`，所以事务取目标包走的就是 `mirror_switch_rocky` 选中的那个镜像。

后果（实测，不是理论风险）：2026-12-04 在测试机上探测，Rocky 9 的 9.0~9.8 在阿里云与 `dl.rockylinux.org` 的 BaseOS repomd **全部返回 404**，只剩 9.9；同期 8.10 与 8 两个路径都返回 200。只要被选中的镜像只保留当前版本、没有目标版本，升级事务就会在**目标用户空间构建阶段**抓不到包，而 `resolve_target_release` 的官方源兜底救不了 —— 事务不会去官方源取包。

判定口径与 `resolve_target_release`（`scripts/lib/common.sh`）保持一致：

| 步骤 | 规则 |
|---|---|
| 候选版本顺序 | `LEAPP_TARGET_RELEASE`（若设）→ `upgrade_paths.json` 官方列表（`-V` 降序）→ `<next>.9 … <next>.0`，去重保序 |
| 目标版本怎么定 | 取「第一个在**候选镜像或官方源**上存在的版本」—— 这正是 `resolve_target_release` 会选中的那个 |
| 通过条件 | 该版本在**候选镜像**上的 `BaseOS/x86_64/os/repodata/repomd.xml` 必须返回 200 |
| 不通过 | 候选淘汰，试下一个；写一条 `mirror_reject` 审计事件 |

`mirror_reject` 事件字段：`label` / `prefix` / `ver`（被判定的那一版）/ `reason` / `code`（候选镜像上的真实 HTTP 返回码）。

| `reason` | 含义 |
|---|---|
| `next_hop_missing_on_mirror` | 官方源有该版本、候选镜像没有 → 选中它事务必然抓不到包 |
| `no_next_hop_release` | 候选镜像与官方源都没有任何可用的下一跳版本 |

调用点：`scripts/06-prepare-el8toel9.sh` 传 `9`、`scripts/10-prepare-el9toel10.sh` 传 `10`（`mirror_switch_rocky "$OS_VERSION_ID" <下一跳大版本>`）。

边界：

- **不传**下一跳大版本时行为与改动前完全一致，因此 `scripts/01-prepare-centos7.sh` 的 CentOS 7 vault 选源不受任何影响；
- `MIRROR_OVERRIDE` 是人工显式指定镜像的通道，**不参与**该校验（要自行确认该镜像上有目标版本）；
- 既有安全边界不变：整目录备份 `/etc/yum.repos.d`、切换后 `makecache` 校验、失败还原并试下一个、全部失败还原并告警、`baseurl` 保留 `$releasever` 与 `$basearch`、只改可识别 id 的发行版仓库段且不动 `gpgkey` 与第三方源。

### 安全边界（这部分比测速更重要）

| 约束 | 为什么 |
|---|---|
| 切换前整目录备份 `/etc/yum.repos.d` 到 `backup/repos.<时间戳>/` | 出问题能原样还原 |
| 切换后必须 `dnf makecache`（或 `yum makecache`）通过 | 不通过就还原并试下一个候选；全部失败则还原原始配置并告警 |
| 只改发行版仓库段的 `baseurl`，`mirrorlist` / `metalink` 注释掉 | 不改 repo id、不改 `gpgkey`、不动第三方源 |
| `baseurl` 里保留 `$releasever` 与 `$basearch` | **leapp 靠 `--releasever` 把 Rocky 9 的源文件当 Rocky 10 的目标源用**；把版本号写死会让升级事务抓错包 |
| 只改「已启用 + id 可识别 + 镜像上该子路径真的 200」的段 | 认不出的段一律不动，机器最多是慢，不会坏 |
| 无 `curl` 或无 `python3` 时直接跳过 | 不做半吊子改写 |

### 可覆盖项

| 变量 | 作用 |
|---|---|
| `MIRROR_OVERRIDE` | 强制使用某个前缀，跳过测速 |
| `CENTOS7_MIRROR` | 01 专用的完整 vault 根（含版本号），优先级最高 |
| `MIRROR_MIN_KBPS` | 速度低于该值的候选不用，默认 `200` |
| `MIRROR_SKIP=1` | 完全跳过镜像切换 |

选中的镜像会写进 `state.env` 的 `MIRROR` 字段，日志里也有每个候选的实测 KB/s。

---

## 🧩 尚未自动化的两处

| 项 | 严重度 | 现状 | 建议 |
|---|---|---|---|
| XFS `bigtime` 特性 | LOW | 未自动化。需离线执行 `xfs_admin -O bigtime=1` | 单独排维护窗口处理，不要塞进升级链路 |
| `/etc/dnf/vars/contentdir=altarch` | 潜在风险 | CentOS 7 遗留。实测没有任何启用中的源使用 `$contentdir`，当前无影响 | 保持观察；若将来新增源用到 `$contentdir` 再处置 |

---

## 🧪 验证状态（重要）

| 层面 | 状态 |
|---|---|
| 单条命令 / 处置手法 | ✅ 已在测试机实测有效（Rocky 10.3 全链跑通） |
| 全部脚本语法 | ✅ `bash -n` 全部通过 |
| 驱动 `run-upgrade.sh` + 重写后的步骤脚本 | ✅ **2026-12-04 在测试机上端到端跑通三跳**：CentOS 7.5.1804 → Rocky 8.10 → Rocky 9.9 → Rocky 10.3，全程逐跳核对 |
| `--auto-resume` systemd 单元 | ⚠️ 端到端未在真机验证（需 CentOS 7 起点重跑全链）。但它的自我禁用机制已在真机证伪并修正：探针实测 + systemd v257 源码证明「升级重启时 ExecStopPost 不执行」的假设不成立，现改为驱动显式 disable（见缺陷 #18） |
| `scripts/lib/mirror.sh` 测速与切换 | ✅ 真机生效多次：CentOS 7 选中 tencent（1692 KB/s）、Rocky 8.10 选中 aliyun（13562 KB/s）与 tencent（7366 / 11976 KB/s）、Rocky 9.9 选中 tencent（3020 KB/s）、Rocky 10.3 选中 tencent（4820 KB/s），均通过 `makecache` 校验 |
| `scripts/lib/mirror.sh` 下一跳目标版本校验（`mirror_reject`） | ✅ **第三跳真机生效**：日志「下一跳校验已启用：候选必须在 Rocky 10 目标版本的 BaseOS repomd 上返回 200」+「tencent 下一跳 Rocky 10 目标版本 10.3 可取（BaseOS repomd 200）」。本轮所有候选都通过，未产生 `mirror_reject` 事件 |
| `scripts/lib/audit.sh` 审计层 | ✅ 已在全链真机跑通：386 条事件、7 份快照（`pre-el7`×3 / `post-el8` / `post-el9` / `post-el10`×2）、11 份证据；步骤边界、门禁、选源、目标版本解析、IP 基线比对全部留痕 |

复现前建议先 `bash run-upgrade.sh --status` 和 `--dry-run` 各看一遍，再正式执行。

---

## 📎 参考

| 内容 | 来源 |
|---|---|
| leapp 汇总行只进标准输出 | `leapp/utils/output.py` 的 `_print_reports_summary` |
| 报告条目模板 `Risk Factor: <severity> (<flag>)` | `leapp/utils/report.py`；flag 取值来自 `leapp.reporting.Groups`（`INHIBITOR` / `_ERROR`） |
| 官方升级路径表 | `/usr/share/leapp-repository/repositories/system_upgrade/common/files/upgrade_paths.json` |
| repomap 格式与数据流版本 | `/etc/leapp/files/repomap.json`（`version_format` / `provided_data_streams`）；loader 侧见 `repomap_loader.py` / `repomaputils.py` 的 `VERSION_FORMAT`，消费侧见 `libraries/config/__init__.py` 的 `CONSUMED_DATA_STREAM_ID` |
| Rocky 8/9/10 源文件布局差异 | leapp 内部 `_DISTRO_REPOFILES_MAP` |
| Rocky 官方 9→10 数据包 | `leapp-upgrade-el9toel10-0.25.0-2.el9_9`（含 `prod-certs/10.x`、`RPM-GPG-KEY-Rocky-10`） |
| 目标镜像可用性 | 本机生效源 `<prefix>/<ver>/BaseOS/x86_64/os/repodata/repomd.xml`；官方兜底 `https://dl.rockylinux.org/pub/rocky/<ver>/...` |
| 不带 devel 变量时 leapp 选哪个目标 | `leapp/cli/commands/command_utils.py` 的 `get_target_version()`：取 `target_versions[-1]` |
| 带 devel 变量时是否校验路径表 | 同文件 `vet_upgrade_path()`：设了 `LEAPP_DEVEL_TARGET_RELEASE` 即按原值使用，不与 `upgrade_paths_map` 校验 |
| leapp 目标用户空间取包的 releasever | `libraries/dnfplugin.py`：`--releasever api.current_actor().configuration.version.target` |
| ELevate el8 源当前提供的版本 | `https://repo.almalinux.org/elevate/el8/x86_64/`（2026-12-04 实测：`leapp 0.21.0-3.el8`、`leapp-upgrade-el8toel9 1:0.25.0-2.el8.elevate.2`；06 固定的旧版本已下架，新机器需按决策 2 重新确认组合） |

---

## 🤝 贡献

欢迎 issue 与 PR。提交前请先读 [CONTRIBUTING.md](CONTRIBUTING.md)；行为准则见 [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)。

## 🔐 安全上报

发现漏洞请勿公开开 issue，按 [SECURITY.md](SECURITY.md) 私下上报。

## 📄 许可

本项目以 **MIT 许可**发布，全文见 [LICENSE](LICENSE)：`Copyright (c) 2026 Wang Jinyang (richie696)`。

MIT 只授予著作权及相关权利，**不授予商标权**：「Atlas Richie」与「RockyLift」等名称与标识的使用不在许可范围内。
