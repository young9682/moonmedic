# moonmedic 🥮🩺

> MoonBit 写的 Kubernetes 故障证据引擎 —— 给集群请一位会取证的医生。

**2026 MoonBit 黑客松参赛项目** · [三分钟演示](docs/DEMO.md)

最新验收材料以 GitHub `main` 分支的[项目申报书](https://github.com/young9682/moonmedic/blob/main/docs/项目申报书.md)和[验收与复现说明](https://github.com/young9682/moonmedic/blob/main/docs/ACCEPTANCE.md)为准。Mooncakes 发布包内的文档可能尚未包含该版本的安装复验结果。

[![ci](https://github.com/young9682/moonmedic/actions/workflows/ci.yml/badge.svg)](https://github.com/young9682/moonmedic/actions/workflows/ci.yml)

## 它做什么

面对故障,先判断 Pod 是否真的存在,再沿对象图取证:

```
你  : prod/payments-api 发布后一个 Pod 都没有
moonmedic:
  ├─ Pod 不存在,已切换为同名 Deployment 诊断
  ├─ Deployment 期望 2 个副本,归属 Pod 数 0
  ├─ ReplicaSet/payments-api-7d9f6b: FailedCreate · exceeded quota: compute, requested: pods=1
  ├─ ResourceQuota/compute: pods used=10, hard=10(100%)
  └─ 结论: 配额耗尽,Pod 根本没被创建
          按快照用量估算还差 2 个 pods 配额，需 hard ≥12
```

如果是已经在运行的 Pod,则走运行时路径:

```
你  : 这个 Pod 为什么一直重启?
moonmedic:
  ├─ Pod payments-api-7d9f6b-x2k9l 处于 CrashLoopBackOff
  ├─ 上次退出码 137(SIGKILL),重启 12 次
  ├─ 上次终止原因: OOMKilled(内存限制 256Mi)
  └─ 诊断: 内存限制过低或存在泄漏
```

### 工作方式

```
                 ┌─────────────────────────────┐
ClusterSnapshot →│ core(确定性证据引擎)       │→ Diagnosis
                 │ 对象图 / 拒绝证据 / 配额核验   │
                 └─────────────────────────────┘
                        ↑                  ↑
                 tools(kubemoon)      fixture(JSON)
```

1. **快照层** —— `ClusterSnapshot` 把 Pod、Deployment、ReplicaSet、Event、
   ResourceQuota、LimitRange 归一为声明式 JSON。实时集群、`kubectl` 导出、
   录制文件都只是它的来源。
2. **确定性引擎 `core`** —— 对象图遍历(ownerReferences)、准入拒绝证据关联、
   K8s Quantity 算术、因果链与规则仲裁。**不 import kubemoon,也不 import LLM**,
   无集群、无网络即可单测。
3. **运行时规则** —— 6 条 Pod 规则(OOMKilled / CrashLoop exit 1 /
   FailedScheduling / 镜像 tag / 镜像凭据 / 探针失败)。
4. **结构化证据引用** —— 每条 Finding 附 `evidence_refs`(source / 对象 /
   字段路径 / 观测值 / 可用时间戳),JSON 契约含诊断分层
   (`root_cause` / `mechanism` / `symptom` / `insufficient` / `related`),供 CI 断言与审计。
5. **LLM 叙述层(可选)** —— 兼容任意 OpenAI 接口端点,只负责把已有证据
   归纳成人话;LLM 不可用时自动降级为纯规则报告。

### 两条诊断路径

| 路径 | 触发条件 | 证据源 | 典型结论 |
|---|---|---|---|
| 运行时 | Pod 存在 | Pod status、containerStatuses、Events、日志 | OOM、CrashLoop、探针、镜像拉取、Pending |
| 工作负载 | 指定 Deployment，包括零 Pod 与部分副本 | Deployment/RS 条件、FailedCreate 事件、ResourceQuota、归属 Pod 列表 | 配额超限、LimitRange 拒绝、控制器创建失败 |

### 设计原则

- **只读护栏**:工具集只含 GET,不对集群做任何变更;修复建议只输出,不执行
- **证据优先**：报告绑定对象、字段与观测值。配额差额基于明确拒绝、同名同资源的状态及可信的归属 Pod 计数。
- **确定性内核**:LLM 不产生证据;没有 LLM 也能核对每项诊断使用的证据
- **优雅降级**:数据源不可读时在“数据完整性说明”中明确标注,不静默丢失
- **可回放**:快照 + 期望诊断可离线复现,便于回归与评测

### 覆盖场景

- [x] 配额超限导致 Pod 未创建 —— `quota_exceeded` / `replicaset_create_failed` /
  `workload_no_pods` 因果链(**真实 RKE2 集群注入采集验证**,见评测节)
- [x] `CrashLoopBackOff` / `OOMKilled` —— 退出码、终止原因、资源限制关联分析
- [x] `Pending` —— 事件与调度失败消息排查
- [x] 镜像拉取失败 —— 镜像名/tag 无法解析(`image_pull_tag`)与凭据/Secret 问题
  (`image_pull_secret`)
- [x] 探针失败 —— kubelet Unhealthy / probe failed 事件(`probe_fail`)
- [x] kind 滚动发布实测与外部工具同输入对照。[场景](eval/README.md) · [基线](eval/BASELINES.md)

## 路线图

| 阶段 | 内容 | 状态 |
|---|---|---|
| W1 | MoonBit 骨架、kubemoon 只读连通 PoC | ✅ |
| W2 | 只读工具集 + 表驱动规则引擎 + Markdown 报告 | ✅ |
| W3 | LLM 单轮归纳(OpenAI 兼容,可降级) | ✅ |
| W4 | Agent 工具循环 + CI + 文档打磨 | ✅ |
| Phase A | 快照 IR、对象图、配额数值重建 + LimitRange 识别、`--deployment`、`--json` | ✅ |
| Phase B | RKE2 采集 E01–E04、缺证据派生 E05、反例 R01–R05 离线回放 | ✅ |
| 滚动发布 | 可达性搜索、最低配额与最低 `maxUnavailable`、kind 实测 | ✅ |
| Phase C | StatefulSet/DaemonSet、节点容量、上一容器日志、日志签名 | 可选 |

## 安装与离线复现

安装 [MoonBit 工具链](https://www.moonbitlang.com/download/)，要求 **`moonc` ≥ `1.0.0-rc3`**。用 `moon version --all` 查看编译器和 CLI 各自的版本。在仓库根目录用 Bash 执行以下命令。首次安装需要联网下载发布包，快照回放无需集群和模型端点。

```bash
mkdir -p _build/consumer/bin
moon update
moon install young9682/moonmedic/cmd/main@0.1.29 --bin "$PWD/_build/consumer/bin"
_build/consumer/bin/main --snapshot eval/fixtures/e01-quota-zero-pods.snapshot.json --json
```

**快速验收**。上述示例使用安装版 CLI。如需复跑全部证据检查，在同一个 Bash 窗口指定刚安装的可执行文件，Windows 可用 Git Bash。

```bash
export MOONMEDIC_BIN="$PWD/_build/consumer/bin/main"
if [[ -f "$MOONMEDIC_BIN.exe" ]]; then
  export MOONMEDIC_BIN="$(cygpath -m "$MOONMEDIC_BIN.exe")"
fi
python -X utf8 eval/scripts/check-pod-evidence.py
```

E01 预期结果同时包含 `quota_exceeded` 和 `workload_no_pods`。换用 `e05-incomplete-evidence.snapshot.json` 时应看到 `insufficient_evidence`，不能据此认定零 Pod。Windows 安装后的可执行文件为 `main.exe`。

## 开发

依赖:MoonBit 工具链([moon](https://www.moonbitlang.com/download/))、
kubectl + 有效 kubeconfig;LLM 归纳需任一 OpenAI 兼容端点(可选)。

```bash
# 0) 离线回放(最快上手:无集群、无网络、无 LLM)
moon run cmd/main -- --snapshot eval/fixtures/e01-quota-zero-pods.snapshot.json

# 终端 1:启动本地代理(kubectl 负责认证;Rancher 类 server 路径必须加 --append-server-path)
kubectl proxy --port=8001 --append-server-path

# 终端 2a:列出 kube-system 的 Pod 名(不依赖 LLM)
moon run cmd/main

# 终端 2b:诊断 Pod;Pod 不存在时自动尝试同名 Deployment
moon run cmd/main -- kube-system csi-nfs-controller-86c986f847-b9spg

# 终端 2c:直接诊断工作负载
moon run cmd/main -- --deployment prod payments-api

# 终端 2d:机器可读输出(供评测脚本断言)
moon run cmd/main -- --deployment prod payments-api --json

# 启用 LLM 叙述层
MOONMEDIC_LLM_BASE_URL="https://api.deepseek.com/v1" \
MOONMEDIC_LLM_MODEL="deepseek-chat" \
MOONMEDIC_LLM_KEY="sk-..." \
moon run cmd/main -- prod payments-api
```

`--agent` 可显式启用 LLM 工具循环(Pod 路径);默认走确定性的
`诊断目标 → 快照 → core → 可选归纳` 路径。

目标 Deployment 的 GET 请求失败时（包括认证失败、权限拒绝、目标不存在、服务端错误和连接中断），CLI 会先输出包含
`insufficient_evidence` 的完整报告，再以退出码 `1` 结束。显式指定 Deployment
和从 Pod 回退到同名 Deployment 时均适用。

当请求名称或命名空间与返回的 Deployment 冲突，发现同名 Deployment 的不同 UID，或 RS 指向不同 Deployment UID 却缺少有效归属名称时，报告仅包含 `insufficient_evidence`，退出码为 `1`。请在对象稳定后重新采集。

副本计数、配额估算和滚动推演共用一条归属规则。沿 Deployment → ReplicaSet → Pod 核对每个子对象的 `ownerReferences`，只跟随唯一明确标记 `controller: true` 且类型和 UID 匹配的管理控制器。普通引用放在数组开头或结尾都不改变管理关系。旧快照若只有 UID、没有控制器标记，或同时标记多个管理控制器，工具报告 `insufficient_evidence`，暂停判零、精确估算和路径推演。建议重新采集，保留原始引用字段。

例如，另一个 Deployment 管理的 RS 普通引用了目标 Deployment。即使这个 RS 的实际副本为 0，漏采目标 RS、Pod 和 Deployment 副本计数时，也不能用它证明目标为零。[双入口回归](eval/README.md#控制器归属对照)

独立 Pod 可以合法地没有 `ownerReferences`。未找到目标 Pod 时，工具无法区分独立对象和归属字段漏采。即使这个无归属 Pod 已经终态，也会暂停判零和精确配额建议。终态 Pod 本身不占用名额。已核实的控制器拒绝记录仍然保留。

### 怎样核实拒绝事件

事件必须指向当前对象。工具核对类型、名称和双方的有效 UID，并排除命名空间冲突。旧快照若只有对象名，事件不能用于归因。针对 Pod 的事件过滤也遵循这一规则。

同名 RS 重建后，旧事件丢失 `involvedObject.uid` 时，即使配额为 10/10，也只保留容量提醒和缺证提示。新 RS 的普通校验事件若无失败条件佐证，保留原文，时效未判定。RS 的 `ReplicaFailure=True / FailedCreate` 条件通过代次和活动副本缺口核验后，即使没有事件也可以解释拒绝。已核实的零实例结论不依赖事件。[R05、E03 与状态删除对照](eval/README.md#事件身份与状态删除回归)

### 发布恢复后，怎样看待旧的拒绝记录

恢复后，旧的 `FailedCreate` 事件和 `ReplicaFailure` 条件可能同时存在。工具先检查条件，再用合格的条件核对事件。即使事件列表为空，也要先判断条件是否仍然有效。

- Deployment 和每个 RS 分别核对自身的 `metadata.generation` 和 `status.observedGeneration`。缺失、无效或不一致时，该控制器的失败条件只作记录。目标数未知、为零或正在删除的控制器同样处理。
- **先确认还需要创建 Pod。** RS 必须明确报告 `status.replicas < spec.replicas`。两个目标副本都已创建，即使其中一个 Pending 或缺少 Ready，也不能用残留的失败条件判定配额正在阻止创建。
- 核对归属 RS 的活动副本合计和 Deployment 总数，并用就绪、可用、新版计数检查冲突。Deployment 省略总数时，仅在 RS 合计为零且另有可靠的零实例证据或明确的不可用副本时继续。滚动发布中旧 Pod 仍可用，新版 RS 也可能确实缺副本。
- **核实新版身份**。归因、恢复与路径分析共用模板匹配，忽略 `pod-template-hash` 标签。必须唯一匹配带 UID 的归属 RS，双方的 revision 注解若冲突则不采信。无法分辨新旧 RS 时，拒绝记录保留为时效未判定。单个 RS 的活动总数低于部署目标，且模板匹配或两侧均未提供模板时，仍可独立核验该 RS 的创建缺口，不能据此认定恢复。
- **核对新版副本数**。例如 Deployment 已恢复到 3/3，混入整份旧 RS 列表后，活动总数也可能是 3，但旧版占了全部 3 个。显式 `updatedReplicas` 必须与新版 RS 的活动数相等。活动总数已覆盖目标且缺少新版计数时，还须有正的 `unavailableReplicas` 才继续核验创建失败。这样既能识别旧副本仍在服务的受阻发布，也避免在 Pod 列表 403 或截断时将旧拒绝当成当前根因。[整份 RS 列表对照](eval/README.md#新版身份与整份旧列表)
- **证据减少不能单独产生新根因。** 监测丢失、403 或列表截断时，保留来自一致控制器计数的独立证据。证据不足时保留拒绝原文，暂停当前归因。单次快照无法识别所有来源同时返回相互吻合的旧状态。[四条不变量与反例](eval/README.md#创建失败与证据缺失)
- 例如，当前 RS 在 1/2 时报告 Webhook 拒绝，已缩容到 0 的旧 RS 还留有配额失败。即使当前用量为 2/2，也只提示配额已满和已核实的创建失败，不据此建议提高上限。[控制器条件对照](eval/README.md#控制器失败条件的时效)

| 状态 | 判断依据与输出 |
|---|---|
| 当前拒绝 | 存在可验证的 RS 创建缺口，且控制器仍报告失败。事件须与该条件的拒绝正文完整一致才参与当前归因。比较时去掉标准创建前缀和 Pod 名称包装，保留配额名、数值等差异。 |
| 已恢复 | 两级控制器代次、模板、计数和 Pod 就绪状态共同证明新版全部可用，旧版清空，无当前失败条件。旧拒绝记为 `historical_failed_create`（`related`），满额时保留 `quota_at_capacity`。 |
| 时效未判定 | 条件本身不可靠，或事件身份可信但既无法确认恢复也无匹配的当前条件。将原文及可用时间戳放入 `insufficient_evidence`，不凭该事件报告当前根因或创建失败。 |

**副本数和拒绝原因分别判断。** 例如目标 2 个副本、实际 1 个，配额已从 1/1 放宽到 1/4，当前 RS 改报 Webhook 拒绝。旧配额事件仍可查，但无法解释当前失败。若当前条件明确报告配额不足，工具再核对配额用量和副本数，决定能否建议新的上限。[0/2、1/2、2/2 对照](eval/README.md#副本缺口与当前拒绝)

例如，3/3 和 1/1 已完成的发布仅丢失 `status.updatedReplicas` 时，路径模型仍能依据 RS 和 Pod 报告已到达目标。事件时效需要独立核实。Pod LIST 返回 403 或列表截断时，采集缺口与可核验的拒绝记录一起保留。只提高配额得到未来路径时，控制器正在报告的失败仍有效。[两组实测与缺证对照](eval/README.md#发布恢复与历史拒绝)

### 副本和配额的判定边界

归属链也要核对命名空间。指向目标 Deployment 的 ReplicaSet 或指向目标 RS 的 Pod 明确来自其他命名空间时，CLI 仅报 `insufficient_evidence`，退出码为 `1`。归属 RS 的命名空间缺失时暂停判零、配额估算和滚动路径推演，即使 Deployment 同时省略该字段。

部署目标数取自 `spec.replicas`。读取时缺失或无效会报告 `insufficient_evidence`，暂停判零、精确配额建议和发布路径推演。显式 `0` 表示主动缩容，不报零实例故障。

若观察到的非终态 Pod 数大于零但少于目标，Deployment 和各归属 RS 的代次须完整且各自一致，实际副本数须与观察到的活动 Pod 相符。否则仅报告观察下限，保留有依据的配额拒绝，暂停精确估算和路径推演。例如目标 3、配额 2/2、两副本就绪时建议 `hard ≥3`。漏采一个 Pod 且控制器计数缺失时，不会误报 `hard ≥4`。只有终态 Pod 时，精确估算仍需控制器佐证非终态 Pod 数为零。

估算上限时，ResourceQuota 必须与目标同命名空间，名称唯一且匹配当前拒绝记录。缺失身份、跨命名空间或同名重复时，报告保留拒绝事件，提示证据不足，不用该对象的状态佐证拒绝。带作用域的配额不按整个命名空间估算。

无作用域的 `pods` 配额要求 `spec.hard.pods` 与 `status.hard.pods` 一致。用量下限统计同命名空间内 UID 唯一、处于 Running 或 Pending 的 Pod，包含其他工作负载。已确认终态的 Pod 或明确位于其他命名空间且无归属冲突的 Pod 不计入。其余 Pod 的命名空间或阶段缺失、无效或未知时，报告会指出缺失的证据，暂停上限建议。其他工作负载的占用不明不推翻已核实的目标零实例。

副本差额只看目标。例如目标 2/3，另有一个 Job Pod 在运行，配额报告 2/2 时撤回上限建议，报告 3/3 时才建议 `hard ≥4`。删除 Job Pod 的 `status.phase` 或 `metadata.namespace` 后，两种用量都不给出精确上限。用量矛盾本身不改变已核实的零 Pod 结论。

`--snapshot` 缺路径、文件不可读、JSON 无效、结构错误或目标类型不受支持时退出 `1`。加 `--json` 可读取 `error.code` 和 `error.message`。目标可读但列表证据不完整时（如 Pod LIST 403），工具仍可生成部分诊断，调用方应检查 `findings`。

### 环境变量

| 变量 | 说明 | 默认 |
|---|---|---|
| `MOONMEDIC_SERVER` | 集群入口 | `http://127.0.0.1:8001`(kubectl proxy) |
| `MOONMEDIC_TOKEN` | Bearer Token(直连时) | 无 |
| `MOONMEDIC_CA_FILE` | API Server CA 的 PEM 文件(直连时) | 系统信任根 |
| `MOONMEDIC_NAMESPACE` | list 模式的默认 namespace | `kube-system` |
| `MOONMEDIC_LLM_BASE_URL` | OpenAI 兼容端点(如 `https://api.deepseek.com/v1`) | 未配置 = 关闭 LLM |
| `MOONMEDIC_LLM_MODEL` | 模型名(如 `deepseek-chat`) | 未配置 = 关闭 LLM |
| `MOONMEDIC_LLM_KEY` | API Key(本地端点可空) | 空 |

> 所有诊断工具只发 GET 请求;agent 的工具面由代码内白名单决定,
> namespace 由 CLI 参数固定,LLM 不可控。

## 测试与 CI

复现 CI 需 Python 3 和 Bash。Windows 可使用 Git Bash。

```bash
python eval/scripts/check-moonc.py  # 读取 moonc -v 并检查最低版本
moon fmt --check   # 格式
moon check --deny-warn  # 类型检查，警告视为错误
moon build cmd/main
moon test          # 91 个测试
bash eval/scripts/run-all.sh
python -X utf8 eval/scripts/check-pod-evidence.py
python -X utf8 eval/scripts/check-rollout-inputs.py
```

PR 和 `main` 推送在 Ubuntu、Windows 上执行同一套原生检查、构建、单测和 CLI 回归，并检查 `core`、`rules`、`snapshot` 的依赖边界。Linux 额外用 kind 验证真实权限拒绝与滚动发布。手动触发 CI 时，两个平台都在空目录从 Mooncakes 安装指定版本，再以安装版执行 CLI 验证。

## 评测

15 个离线案例包括 4 份 RKE2 采集、1 份缺证据派生、5 份误报回归和 5 份滚动发布对照。[场景和断言](eval/README.md)

| 场景 | 注入 | 验证点 | 结果 |
|---|---|---|---|
| e01 | ResourceQuota `pods=0` | quota_exceeded + workload_no_pods + deployment_stalled | PASS |
| e02 | 配额 1 / 期望副本 2 | 部分副本,workload_no_pods 正确缺席 | PASS |
| e03 | LimitRange 64Mi < 256Mi | limitrange_reject 命中,quota_exceeded 正确缺席 | PASS |
| e04 | 同 ns 存在健康外来工作负载 | 归属隔离:目标 Pod 计数仍为 0 | PASS |
| e05 | Pods 源标记 unavailable | insufficient_evidence 降级 | PASS |

R01–R05 覆盖缺资源声明、通用校验、Webhook 与配额饱和共存、配额名称或资源项不匹配，以及同名 ReplicaSet 重建后的旧事件误归因。

`--deployment` 和 `--snapshot` 会对符合模型条件的新旧 ReplicaSet 搜索替换路径。`projection` 层区分受阻、存在完成路径、必须等待外部 Pod 释放名额。可行路径附一组从当前状态到完成状态的动作。现场状态变化的速度取决于调度、就绪与删除进度。

路径分析支持整数和百分比发布参数，并显示生效值。例如目标为 3 个副本时，Kubernetes 默认的两个 `25%` 分别折算为 `maxSurge=1` 和 `maxUnavailable=0`。[模型范围与回归](eval/README.md#指标口径)

Deployment 可以保留已缩到 0 的历史 ReplicaSet。当它们的状态也显示为 0，且完整 Pod 列表中没有它们的非终态 Pod，路径分析仍可处理当前发布。[模型范围与回归](eval/README.md#指标口径)

同一命名空间有多份无作用域 `pods` 配额时，路径分析逐份核对用量，按其中最低的上限搜索，并列出所有上限等于该值的配额对象。

配额受阻时，报告可给出保持现行发布策略和外部 Pod 占用所需的最小配额。报告列出低于该值的配额对象和扩容后可执行的替换顺序。例如两份配额都是 4/4 时，结果可以要求两份都把上限提到 5。[模型与回归](eval/README.md#指标口径)

报告也会尝试在配额、`maxSurge` 和外部占用保持固定时，求出最小的 `maxUnavailable`。例如目标为 3 个副本时，从 0 调到 1 可允许先退一个旧副本，可用副本下限也会从 3 降到 2。

## 限制

- LimitRange 依据支持的上游拒绝句式归因。插件参数复算、跨版本验证和事件时间一致性校验为后续范围。
- CPU/内存配额差额需 PodTemplate requests 求和,暂未实现(pods 计数已实现)
- 快照为单 namespace 视角;调度器级节点资源分析未覆盖
- sched_insufficient / probe_fail 暂为文本证据(v1 限制,已标注)
- 只读边界:诊断永不写集群;修复建议只输出,不执行

## 许可证与依赖

[Apache-2.0](LICENSE) · 生态依赖:[cxh04/kubemoon](https://mooncakes.io/docs/cxh04/kubemoon)(快照适配器)、
moonbitlang/async、[mizchi/llm](https://github.com/mizchi/llm)(agent 循环线格式参考)。
AI 使用说明:开发过程使用 AI 辅助(官方允许),诊断内核为确定性 MoonBit 代码;
产品内 LLM 仅为可选叙述层,不产生根因或证据。
