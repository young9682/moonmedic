# moonmedic 评测集

## 设计

- **集群采集**。E01–E04 从 RKE2 的隔离命名空间采集。注入脚本应用场景 manifest，采集脚本用 `kubectl get -o json` 组装 ClusterSnapshot。
- **离线派生**。E05 在 E01 的基础上把 Pods 源设为 unavailable。R01–R05 为复查反例构造的最小快照。
- **回放**:`moon run cmd/main -- --snapshot <fixture> --json` 离线诊断,
  不需要集群、网络或 API Key。
- **断言**。`assert.py` 校验必需及禁止的规则 ID，并可按规则检查层级、权重、差额文本和证据引用。CI 运行完整回放。缺失 fixture、CLI 失败或断言失败均返回非零退出码。

## 场景

| ID | 场景 | 验证点 |
|---|---|---|
| e01 | ResourceQuota hard pods=0 | quota_exceeded + workload_no_pods |
| e02 | 配额只允许 1 个 Pod(期望 2) | quota_exceeded(部分副本) |
| e03 | LimitRange max 64Mi < 容器 256Mi | limitrange_reject,禁 quota_exceeded |
| e04 | 同 ns 存在健康外来工作负载 | 归属隔离:broken-api 仍报 workload_no_pods |
| e05 | 真实快照 + Pods 源标记 unavailable | insufficient_evidence,禁 workload_no_pods |
| r01 | 配额要求声明 requests/limits | 保留机制，配额根因缺席 |
| r02 | 通用 Invalid value | 保留机制，LimitRange 根因缺席 |
| r03 | Webhook 拒绝与配额饱和 | 饱和只作为 related 提示 |
| r04 | 异名同资源与同名异资源 | 保留明确拒绝，禁止引用不匹配的配额状态或推算差额 |
| r05 | 同名 ReplicaSet 重建，快照保留旧对象的配额拒绝事件 | 拒绝 UID 不匹配的旧事件，保留新对象的通用校验失败原文，时效未判定。两级控制器均无状态，无法确认零 Pod |

R01–R04 合成输入提供 RS 活动数 0、目标 2 和 Deployment 不可用数 2。Deployment 没有显式总数和完整的首次发布证据。保留各自的创建失败、配额归因和排除项，同时要求 `insufficient_evidence` 并禁止 `workload_no_pods`。E01、E03 的唯一归属 RS 与目标同规模、实际副本为零，Deployment 和 RS 的 revision、generation、observedGeneration 均为 1，可在首次发布时佐证零实例。缺少 Deployment 总数时，滚动发布仅凭新版期望数达到或超过目标不能判零。

代次回归分别改变 Deployment 和归属 RS 的 `metadata.generation`、`status.observedGeneration`，覆盖旧 RS 漏采、列表截断、配额拒绝和外来 RS。代次只能在同一对象内比较。存在过期、倒置或无效值时保留可核实的拒绝，暂停判零、精确缺口和路径推演。

判零前，Deployment 和每个归属 RS 的两项代次必须齐全且各自相等。对当前状态、三种过期组合、首版、配额拒绝和截断七组输入，分别枚举四项代次字段的 16 种删除组合。文件名 `erase-<场景>-<掩码>` 的低位到高位依次代表 Deployment 的 generation、observedGeneration 和 RS 的 generation、observedGeneration，1 表示已删除。快照和受控 API 各比较 224 对只差一个字段的真实输出，删除字段后不能新增 `workload_no_pods`，也不能恢复精确配额建议。

快照和受控 API 分别检查 10 对只删除 Deployment `spec.replicas` 的输入。文件名 `target-<场景>-<full|truncated>` 为原输入，追加 `-missing` 为删除目标数后的结果。覆盖最低可用数冲突、真实零计数、配额拒绝、部分副本和滚动发布。另测整个 spec 缺失、null、负数、小数、字符串和显式 0。

`usage-<场景>-<full|missing|truncated>` 使用目标 3、两个 Ready Pod 的 E02 派生输入。10 种配额状态分别搭配完整输入、缺少目标数或 Pod 列表截断。有效的 2/2 与含额外占用的 3/3 分别支持 `hard ≥3` 和 `hard ≥4`。用量低于观察下限、配置与状态上限不符、两者同时冲突、字段缺失或存在作用域时，保留拒绝并暂停估算。单独的配额冲突不改变已核实的 Pod 计数。

`identity-recreated` 保留两组 RS，`identity-replaced` 只保留异 UID 的 RS 和两个 Ready Pod。分别删除归属名、同时删除名称和类型、替换为空白、null 或数字，或叠加截断。身份无法核实时，两种入口均应退出 1，且只报告证据不足。

`deficit-complete` 与 `deficit-lost` 从 E02 派生，目标 3、配额 2/2，分别可见两个和一个 Ready Pod。去掉辅助计数后，四位掩码从低位到高位为 Deployment 的 replicas、observedGeneration 和 RS 的 replicas、observedGeneration，均指 status 字段。每个入口比较 64 对单字段删除，再对两种输入分别删除两级控制器的过期 observedGeneration，共 68 对。只有证据齐全一致时才应建议 `hard ≥3`，漏采时保留拒绝依据，禁止给出精确值。

- `identity-*` 从 E04 派生两个 Ready Pod。外来 Deployment 的名字和 UID 均不同时仍可隔离。请求与返回对象名称或命名空间冲突、同名异 UID（含截断）时仅报告证据不足，退出码 1。
- `terminal-{failed,succeeded}-e02-lost-counts-<掩码>` 只留旧终态 Pod。由低到高四位分别删除 Deployment 的 replicas、updatedReplicas 和 RS 的 replicas、fullyLabeledReplicas。每个入口另比较 64 对输入，检查删除计数不能产生零实例或恢复精确配额建议。另测两级 status 消失及叠加截断。
- `snapshot-errors.json` 记录缺路径、文件不存在、非法 JSON、结构错误及不支持的目标类型。文本和 JSON 均须退出 1。手动触发 CI 时，所有 CLI 回放及 kind 验证均使用从 Mooncakes 新安装的可执行文件。

## 前置条件

- MoonBit 工具链、项目依赖、Bash 与 Python 3
- kubectl + 有效 kubeconfig(注入与采集);离线回放本身不需要

## 用法

```bash
eval/scripts/inject.sh e01-quota-zero-pods
eval/scripts/capture-snapshot.sh e01-quota-zero-pods payments-api eval/fixtures/e01-quota-zero-pods.snapshot.json
eval/scripts/cleanup.sh          # 删除全部 moonmedic-eval-* namespace
bash eval/scripts/run-all.sh     # 离线回放 + 断言(不需要集群)
```

## 指标口径

单测 91 项，离线 CLI 回放 15 项。除表中十项外，rollout A–E 使用无拒绝消息的配对快照，每次只变更一项。A 满额受阻，B 增加 surge 仍受阻，C 允许先退旧后可行，D 增加一个 Pod 名额后可行，E 依赖外部终止 Pod 释放名额。可行案例按顺序断言完整动作序列。另有 148 组健康起始状态的可达性校验。运行 `python eval/scripts/check-rollout-inputs.py` 可验证输入边界、百分比策略、历史 RS 和重叠配额。

滚动模型要求唯一匹配当前模板的 RS、最多一个尚未清空的旧 RS，以及健康的旧版活动副本。其他历史 RS 必须满足期望副本为 0、状态计数为 0、无归属的非终态 Pod，输出会列出这些 RS 的证据。仍在终止的旧 Pod 会占用名额，多个旧 RS 尚未清空或证据不足时报告未判定。模型假定其他常驻用量固定、新 Pod 可用、缩容后名额最终释放。搜索达到 10,000 个状态时报告未判定。

配额模型要求同一命名空间内至少有一份配额，且每份仅约束无作用域的 `pods`。逐份检查 `spec.hard`、`status.hard` 和 `status.used`，并与完整 Pod 列表核对用量。搜索使用最低上限，报告列出所有上限等于该值的对象。作用域、其他资源项或任何一份配额的状态不一致都会使路径未判定。离线检查覆盖两份 4/4 并列、只放宽一份、两份都放宽以及无效输入，共 10 例。[Kubernetes 配额准入实现](https://github.com/kubernetes/kubernetes/blob/v1.33.1/staging/src/k8s.io/apiserver/pkg/admission/plugin/resourcequota/controller.go#L408-L492)

当前无法完成替换时，引擎还可反推保持发布策略和外部 Pod 占用所需的最小配额。提高配额只会增加允许创建 Pod 的状态转移，因此可以用可达性搜索二分最小值。报告附该上限对应的路径和所有低于目标的配额对象。搜索或计数超限时，保留当前诊断，最小值报告为未判定。回归还验证了仅有 1 个新版和 1 个外部 Pod 时，有效上限 3 仍受阻、4 可达，当前上限为 2 和 3 的两份配额都需要提高。

配额、`maxSurge` 与外部 Pod 占用固定时，按升序尝试更大的整数 `maxUnavailable`，并输出第一个可达值、最低可用副本数的变化及完整路径。若完成态所需的 Pod 名额已经超过现有上限，报告会明确说明单靠调整发布策略无法完成。最多检查 16 个候选值，每次沿用 10,000 状态上限。任一上限阻止证明最小值时，报告标为未判定。

快照须包含两项发布参数。百分比按目标副本数折算，`maxSurge` 向上取整，`maxUnavailable` 向下取整。合法策略折算后若两项都为零，最低可用数按允许 1 个不可用副本计算。输出同时保留原策略字段和生效值。[Kubernetes v1.33.1 取整实现](https://github.com/kubernetes/kubernetes/blob/v1.33.1/pkg/controller/deployment/util/deployment_util.go#L814-L840)

CI 的 [控制器实测脚本](scripts/rollout-kind.sh) 使用一次性 Kubernetes v1.33.1 kind 集群，先完成一次发布以保留零副本历史 RS，再检查两个 `25%` 在三副本下的生效值。两个配额满额时先预测仅放宽一份的结果，再用服务端干跑确认另一份配额仍拒绝创建。放宽第二份后验证发布完成。脚本保存各阶段快照、实际准入结果和路径预测。

同一集群还会用单副本 Deployment 占满最后一个名额，验证仅将 `maxUnavailable` 设为 1 时能否完成更新。这个策略允许更新过程中可用副本降到 0，两个配额上限在试验中均保持为 5。

[外部工具实测](BASELINES.md)覆盖六份准入快照和五份滚动发布快照。后者逐例对照 kubectl 的字段输出、K8sGPT 的告警、HolmesGPT 的回答和 moonmedic 的路径判断。[五例对照及复现方法](BASELINES.md#滚动发布同场对照)

## 命名空间配额对照

运行 `python -X utf8 eval/scripts/check-pod-evidence.py`，检查 `offline-nsquota-*` 和 `api-nsquota-*`。每个入口各 19 例，同时断言 JSON 与 Markdown。

- 目标 2/3 加同命名空间的运行中 Job Pod，配额 2/2 低于可见下限 3，保留拒绝并撤回估算。用量和上限同步到 3/3 时只需补 1 个副本。终态和其他命名空间的 Job Pod 不抬高下限。另测列表截断、目标副本数缺失和配额身份冲突。
- E04 中目标为零，另有两个 Pending Pod。2/2 可推得 `hard ≥3`，改成 1/1 后仍确认目标为零，但不给上限。删除名称或命名空间、替换命名空间、重复同名对象并交换顺序时，均禁止用可疑对象佐证拒绝。

### 缺失占用证据与跨命名空间归属

同一脚本每个入口另测 32 个 `occupancy-*` 和 3 个跨命名空间 `identity-*` 输入，检查 JSON、Markdown、退出码和证据字段。每个入口比较 14 对单字段删除结果。

- `occupancy-{job,owned,zero}-{00,01,10,11}` 分别保留两字段、删除命名空间、删除阶段、同时删除。任何一次删除都不能恢复精确建议。另测空白、空值、未知阶段、整个状态缺失、截断、终态和明确外部占用。
- `occupancy-rs-*` 删除目标 RS 命名空间，`occupancy-both-*` 再删除 Deployment 命名空间。两组均不能判零或估算上限。
- `identity-zero-replicaset-namespace` 将 E04 的目标 RS 移到其他命名空间。另用两个 Ready Pod 的输入分别移动归属 RS 或 Pod。三例都只报证据不足并以 1 退出。

## 副本缺口与当前拒绝

`check-pod-evidence.py` 从 E02 派生 `cause-<副本数>-<条件>-<事件顺序>`。快照与受控 API 各 60 组，均检查 JSON 和 Markdown。目标为 2，实际 0、1、2。每种副本数分别检查五种输入。

| 条件 | 预期 |
|---|---|
| `clear`、`full` | 没有当前失败条件，配额分别为有余量和满额。副本少或满额都不能独立证明旧拒绝仍然有效。 |
| `webhook`、`limit` | 当前条件为 Webhook 或 LimitRange 拒绝。只保留有依据的失败，旧配额记录不触发配额根因和上限建议。 |
| `quota` | 当前请求仍被配额拒绝，命名空间已用 2/2。实际 0、1 时分别建议 `hard ≥4`、`hard ≥3`，实际 2 个都就绪时，残留条件与现状冲突，不归因也不建议扩容。 |

`base` 不加旧事件，`old` 加一条旧配额事件，`first` 与 `last` 以相反次序加入两条旧拒绝。每个入口比较 45 对结果，当前根因、置信度和包含配额建议的详情须与基准一致。确认恢复时保留历史事件，其余未匹配事件归入缺证记录。比较依据为同一控制器的失败条件及拒绝正文，不按事件时间排序。

## 新版身份与整份旧列表

`rollmix-*` 读取 0.1.28 的 kind 滚动发布归档。取同一 Deployment 的受阻和恢复快照，保留恢复后的 Deployment、配额与 Pod，再换入受阻时的整份 RS 列表。这时旧版仍承担全部副本，新版为零，合计与恢复后的 Deployment 相等。跨时点拼接、字段删除和 HTTP 故障均由脚本构造。

每个入口运行 120 组。规模为 1/1、3/3，事件保留或清空，Pod 列表完整、403 或截断。下列各行均覆盖这 12 种组合，同时检查 JSON 和 Markdown。

| 组别 | 保留或删除的字段 | 预期 |
|---|---|---|
| `mixed`，48 组 | 原样、删除模板注解 `test-revision`、删除 `status.updatedReplicas`、两者都删 | 不判零，不产生创建失败或配额根因，不建议增加配额，保留未核实的失败条件 |
| `done`，48 组 | 与 mixed 相同，使用恢复时的整份 RS 列表 | 不报当前拒绝。有事件且恢复证据完整时才标记为历史 |
| `blocked`，24 组 | 受阻快照原样或删除模板注解 | 原样时即使缺少 Pod 列表也保留有依据的创建失败。删除注解导致新版身份不明时降级 |

在安装复验归档中比较 `offline/offline-rollmix-3-mixed-events-denied-base` 和同前缀的 `-annotation`、`-updated`、`-both`。受控 HTTP 对照使用 `controlled-api/api-rollmix-` 前缀。CI 同时检查每个入口的总数与全部组合名称。

## 创建失败与证据缺失

`mono-*` 在离线和受控 HTTP 入口各执行 256 组。每组检查 JSON 和 Markdown，CI 同时检查名称与数量。1/1 和 3/3 受阻与恢复输入取自 [0.1.27 kind 归档](results/mooncakes-0.1.27-rollout-evidence.zip)，两副本目标及部分副本的对照从 E02 派生。

| 不变量 | 输入及检查 |
|---|---|
| 删除观测不能新增根因或失败机制 | 每个入口 28 组完整输入各有 8 个变体，逐对比较 224 次。删除单个 Ready 状态、单个 Pod 的条件或所有归属 Pod 的条件，再分别模拟 403、截断、空列表、RS 总数缺失、总数与列表一起漏采。 |
| 核对活动副本缺口 | `2-ready`、`2-running` 和 `2-pending` 都已有两个活动副本，后两组只有一个就绪。旧条件不应触发配额根因。对照 `2-short` 目标为 3，两个活动副本仍缺一个。 |
| 两级控制器分别核验 | `object`、`status` 分别换入受阻时同 UID 的完整 RS 或状态。已经恢复的 Deployment 与旧 RS 计数不符时，不能因 Pod 证据缺失而重新归因。另将 R01–R04 各还原成缺少活动计数的输入，检查拒绝原文仍可查。 |
| 发布完成与当前拒绝不得矛盾 | `clean` 保留正常恢复状态，`residual` 只恢复失败条件。对照 `blocked` 仍有旧副本可用但新版确实被拒绝。检查已达到替换目标的输出不含当前创建失败。 |

文件名示例 `offline-mono-1-object-none-denied` 表示单副本、替换整个 RS、清空事件、Pod 列表不可读。改用 `api-` 可核对真实 HTTP 403 响应，改用 `events` 可保留事件。每个入口共 14 类起点 × 2 种事件状态 × 9 种输入，加 4 个缺计数反例。控制器和 Pod 观测的跨时点组合均为派生用例。

## 控制器失败条件的时效

`guard-*` 在离线快照和受控 HTTP API 各运行 148 组，检查 JSON 和 Markdown。CI 逐个确认场景名。四条不变量分别约束条件时效、已退出控制器、观测冲突和历史记录的影响。

| 场景 | 每个入口 | 断言 |
|---|---:|---|
| `guard-rs-*`、`guard-dep-*`、`guard-r01` 至 `guard-r04` | 36 + 6 + 4 | 0/2、1/2、2/2 分别核对当前、过期、缺代次、缩零、删除中和未知目标 RS。单独测试 Deployment 条件和事件。R01–R04 正例显式提供 RS 代次，派生反例删除两项代次。 |
| `guard-mixed-*` | 12 | 从 [0.1.26 kind 归档](results/mooncakes-0.1.26-rollout-evidence.zip) 取 1/1 和 3/3 恢复输入，换入受阻时同 UID 的整个 RS、仅换状态或换后删除条件。分别保留和清空事件，均不能推断当前根因。 |
| `guard-old-*` | 90 | 三种副本数分别配合 Webhook、满配额下的 Webhook、当前配额拒绝。对比无旧 RS、旧 RS 排首或排末、删除旧条件、删除旧事件，再分别清空全部事件。72 对比较要求根因、机制、置信度和上限建议稳定。 |

混合时点和退出条件都是派生反例。真实 kind 仅采集受阻、恢复及权限对照。配额达到上限可以产生容量提示，不能替代当前失败证据。

## 发布恢复与历史拒绝

`check-pod-evidence.py` 直接读取[0.1.24 kind 原始归档](results/mooncakes-0.1.24-rollout-evidence.zip)。两组 `recovery-3` 和 `recovery-1` 分别来自提额后 3/3、保持配额后 1/1 的实测。离线和受控 API 入口都检查 JSON 和 Markdown，各有 48 个场景。

| 后缀 | 输入与检查 |
|---|---|
| `blocked` | 原始受阻输入。旧副本保持可用，但未完成替换，保留配额根因。 |
| `done` | 原始恢复输入。保留 `historical_failed_create` 及事件引用，排除当前配额根因和创建失败。配额 5/5 时保留容量提示。 |
| `clean` | 只删除历史 FailedCreate，恢复结论不变，不再显示历史记录。 |
| `plan` | 只提高受阻输入的配额上限，存在可行路径，尚无完成证据。 |
| `unknown`、`dep-*`、`rs-*`、`pod-ready` | 分别删除更新数、单项控制器计数或观测代次、Pod 就绪条件。保留带时间戳的拒绝记录，不能新增当前根因。 |
| `{pods,replicasets}-{truncated,unavailable}` 及其 `-unknown` 组合 | 截断、HTTP 403 以及叠加缺失更新数。保留采集缺口，RS 不可读时不绑定该 RS 的事件。 |
| `changed-cause` | 已就绪的 RS 上残留其他校验失败，不归因旧配额或当前创建失败。 |
| `conflict` | 新版 RS 足量就绪但保留失败条件，记录冲突并降级，不能归为当前拒绝。 |

CI 还会在新建的 kind 集群重复受阻和恢复，分别保存 `final-diagnosis.json` 与 `fixed-quota-final-diagnosis.json`。恢复时检查历史事件、容量提示与当前故障层级，不能只看 `rollout_reachable`。

## 事件身份与状态删除回归

用 `check-pod-evidence.py` 从 R05 和 E03 生成两组对照。离线前缀为 `offline-`，受控 API 前缀为 `api-`。每组的九个变体分别验证旧 UID、缺失、空串、空白、数字、null、当前 UID、事件命名空间冲突和独立的 RS 条件。

- `eventuid-r05-missing` 保留新 RS 的普通校验失败原文。旧事件丢失 UID 时，保留零实例、配额满载及缺证提示，不能用它推导 `hard ≥11`。
- `eventuid-e03-missing` 保留零实例，缺证事件不能证明 LimitRange 拒绝。两组的 `current` 只有 UID 匹配，无当前条件，不能归因。`condition` 使用当前 RS 条件独立证明拒绝。
- `deleting-present-*` 只保留事件，`deleting-confirmed-*` 再提供 RS 当前失败条件。后者在计数完整时可以建议 `hard ≥2`。
- `standalone-terminal` 给 E01 增加无归属的 Succeeded Pod。在未找到目标 Pod 时，无法区分独立对象与归属漏采。保留已核实的拒绝，暂停判零和精确建议。

`two-ready-control` 以 E02 派生两个就绪副本，使用 kind 双副本对照中的九项状态字段。移除整个 Pod 列表的内容，保留代次，逐一回放 `readygrid-000000000` 到 `readygrid-111111111`。由低位到高位，1 表示删除 Deployment 的 availableReplicas、conditions、readyReplicas、replicas、updatedReplicas，再删除 RS 的 availableReplicas、fullyLabeledReplicas、readyReplicas、replicas。每个入口的 512 组都应只报告 `insufficient_evidence`。

## 控制器归属对照

运行 `python -X utf8 eval/scripts/check-pod-evidence.py`。每个入口有 73 组 `manager-*` 反例和对照。离线文件前缀是 `offline-`，受控 API 文件前缀是 `api-`。检查退出码、JSON 和 Markdown。

1. 普通引用不能建立管理关系。对零实例、部分副本和滚动发布，分别测试 `ordinary`、`legacy`、标记缺失或无效、类型缺失及两个控制器的情况。证据不全时不得判零、给出精确上限或输出路径。
2. 增加或重排普通引用不能改变实际控制器。对比 `base`、`first`、`last`、`implicit`。另用 `external-rs-*` 和 `external-pod-*` 确认其他控制器管理的对象不能填补目标副本。
3. 真实控制器证据丢失后不能把外部 RS 提升为零实例佐证。对比 `complete`、`lost-counts-present`、`lost-first`、`lost-last` 和 `lost-control`。再删除管理引用或标记，并与显式截断对照。

R01–R05、smoke 和用于验证其他规则的合成输入显式提供 `controller: true`，R05 的新事件能核实身份，但缺少当前副本与失败条件，仅作为时效未判定的记录。无标记旧快照由 `legacy` 单独验证。E01–E04 集群快照保留原始引用。
