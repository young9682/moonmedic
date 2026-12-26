# moonmedic 验收与复现

仓库提供 Pod 与 Deployment 的只读诊断。Deployment 路径覆盖零 Pod、部分副本、准入拒绝、证据不足和受配额限制的滚动发布。MoonBit 核心生成 Markdown 与 JSON 所需的诊断结果。[申报书](项目申报书.md) · [三分钟演示](DEMO.md)

## 0.1.12 重提验收说明

上次验收发现，采集缺失或截断时，仍有就绪副本的 Deployment 可能被误报为零实例。0.1.12 沿 Deployment → ReplicaSet（RS）→ Pod 核对 UID，区分确认零、确认非零和总数未知。总数未知时只保留可验证的观察下限，并在 `findings` 中给出 `insufficient_evidence`，暂停零 Pod 判断、精确配额缺口和依赖该计数的路径推演。

- **零实例的佐证**。目标大于零、RS 和 Pod 列表完整可用、归属链可信、没有匹配的 Pod 且无观测冲突时，先看 Deployment 是否明确报告 `status.replicas=0`。缺少这个总数时，必须观察到至少一个归属 RS，每个归属 RS 都报告 `status.replicas=0`，且它们的 `spec.replicas` 合计至少达到 Deployment 目标。零实例诊断在 `evidence_refs` 中列出所用字段。
- **正在终止的副本**。分别核对 Deployment 和每个归属 RS 的 `status.terminatingReplicas`，两级不相加。带有删除时间戳且阶段为 Running 或 Pending 的归属 Pod 计入正在终止的数量和配额占用，不计入活动副本。报告值超过观察值时，即使活动副本总数为零也提示证据不足。其他 RS 的 Pod、Failed 或 Succeeded 对象不能补足缺口。此字段缺省时不推断终止数量。
- **计数与拒绝分开判断**。就绪、可用、新版和标签匹配的副本数只能提供下限。即使这些数都是零，也无法确认总数。创建失败事件和 RS 的 `ReplicaFailure=True / FailedCreate` 条件可用于解释拒绝原因。R01–R04 仍保留相应的创建失败诊断，缺少总数时同时报告证据不足。
- **归属校验**。Pod 引用的 RS 不在列表中，不能证明该 Pod 的归属。即使标签相符，也不能把它计入目标副本。若能按 UID 追溯到其他 Deployment，则排除该 Pod。空白 UID、重复 RS 或 Pod UID、列表不可用或截断都会触发降级。
- **对象与配额**。归属对象总数用于判断零 Pod。估算 `pods` 配额缺口时只计入阶段明确为 `Running` 或 `Pending` 的 Pod。归属 Pod 的 `status.phase` 省略、无效或为 `Unknown` 时，保留已观察到的对象下限和可核实的拒绝，暂停精确估算与路径推演。已结束的 `Failed` 或 `Succeeded` 对象仍可见，但不能补足控制器报告的活动副本。正在删除的非终态 Pod 按仍占用配额处理，活动副本校验将其排除。
- **活动与就绪副本**。分别核对 Deployment 和每个 RS。同一控制器的副本计数可能重叠，取最大值作为下限。每个 RS 单独按 UID 核对，其他 RS 多出的 Pod 不能填补缺口。显式 `Ready=False` 或 `Ready=Unknown` 不计入就绪。旧快照缺少 Ready 条件时，只将这类活动 Pod 纳入可能就绪数的上限。
- **冲突降级**。控制器的就绪或可用副本数超过上述上限，或 `Available=True` 所需最低可用数超过该上限时，提示重新采集。允许全部副本不可用时，单凭该条件无法排除零 Pod。

全新 Linux 环境安装 Mooncakes 0.1.12 后，同一二进制通过 Kubernetes v1.33.1 kind 复验和 344 项离线及受控 API 检查。新增 27 组输入，各走快照和本地 HTTP 服务两个入口，共 54 项。Windows 独立安装同一版本，复跑 344 项检查和 15 项场景回放，再重放 Linux 归档中的 155 组快照和 130 组受控 API 响应。JSON 内容及统一换行后的 Markdown 均一致。

| 场景 | 安装包实测结果 |
|---|---|
| 真实零 Pod | Pod 列表为空，报告 `workload_no_pods` 和 `quota_exceeded`。 |
| ReplicaSet LIST 403 | 保留控制器报告的 2 个就绪副本，归属总数标为未知。 |
| Pod LIST 403 | 保留控制器报告的 2 个就绪副本，归属总数标为未知。 |
| Deployment GET 403 | 同一部署仍有 2 个 Ready Pod。CLI 输出 `phase=Unknown` 和唯一的 `insufficient_evidence` finding，退出码为 `1`。 |
| 快照与受控 API · 旧 RS 整条漏采 | 目标 3，未采到 Deployment 副本总数。移除旧 RS 后，只剩新版 RS 期望 1、实际 0，Pod 列表为空。因期望合计 1 小于 3，报告证据不足。将期望改为 3 且保留实际 0 后，可以判零。 |
| 快照与受控 API · 终止副本 | E02 派生输入中，目标 2、配额 1/1。控制器报告活动 0、终止中 1。删除中的 Pod 可见时建议 `hard ≥2`。漏采后保留 `quota_exceeded`，同时报 `insufficient_evidence`，不报零，也不再建议 `hard ≥3`。 |
| 快照与受控 API · 漏采 | 目标 2，1 个 Ready，配额 1/1，另一个副本创建失败。完整输入建议 `hard ≥2`。清空 Pod 列表，再逐级删除副本计数，即使保留失败条件，也只保留可核实的拒绝并提示证据不足，不报零或 `hard ≥3`。 |
| 快照与受控 API · 拒绝归因 | 在同一空列表上独立增删事件和 RS 失败条件。总数缺失的四组均为未知。归属 RS 明确报告总数为零的四组均判零。 |
| 快照与受控 API · 新旧 RS | 新版为零、旧版有 3 个可用副本时报告滚动发布受阻。只剩 `updatedReplicas=0`、多种局部零计数或仅新版 RS 提供总数时，空列表均降级。两个 RS 总数都明确为零且期望合计覆盖目标时，报告零并引用两条计数。 |
| 快照与受控 API · 两级状态缺失 | 模拟目标 2 的部署漏采全部 Pod。Deployment 和 RS 的状态分别省略或置为空对象，或 RS 列表也为空，均报 `insufficient_evidence`，不报零。任一级保留 2 个就绪副本则提示观测冲突。完整空列表与明确的 Deployment 零总数或覆盖目标的 RS 零总数一致时仍报零。 |
| 快照与受控 API · 阶段不明 | E01 目标 2、配额 0/0，加入一个旧 Failed Pod 时给出 `hard ≥2`。仅去掉该 Pod 的阶段或整个状态后保留 `quota_exceeded` 并报告证据不足，不再建议 `hard ≥1`。E02 的 1/1 对照也暂停估算。滚动发布 A 缺少一个归属 Pod 的阶段时暂停路径推演。 |
| 快照与受控 API · 终态掩盖漏采 | 控制器报告 2 个就绪副本。只看到 1 个 Ready Pod 和 1 个 Failed 或 Succeeded Pod，即使列表未标截断也报证据不足。两个 Ready Pod 都在时，保留旧终态对象不会触发误报。 |
| 快照与受控 API · E02 配额 | 目标 2、配额 1/1。当前 Pod 和旧终态 Pod 都在时，仍只差 1 个名额，建议 `hard ≥2`。漏采当前 Pod 或明确标记截断时，保留 `quota_exceeded` 和 `insufficient_evidence`，不报零，不给出 `hard ≥3` 或其他精确上限。 |
| 快照与受控 API · RS 断链 | 保留两个 Ready Pod，去除 Deployment 副本计数并清空 RS 列表。两种入口均报证据不足，未报零 Pod。 |
| 快照与受控 API · 可用性 | 目标 2 且 `Available=True`。当 `maxUnavailable=25%` 时，最低可用数为 2，观察到 0 或 1 个 Pod 均提示冲突。改为 `100%` 后，单凭可用条件和空列表仍不能报零。补上唯一归属 RS 的 `status.replicas=0` 后可以判零。 |
| 快照与受控 API · 身份 | Deployment、RS、Pod 自身及两级归属引用分别传入空白 UID，另测 RS 同名重建和重复 UID，均报证据不足。 |
| 受控 API · 分页 | RS 或 Pod 列表虽无续页令牌，但 `remainingItemCount=1`，两组均按截断处理。 |
| 离线计数组合 | 两类控制器各仅保留一项正计数，分别将对应 RS 或 Pod 列表设为空、截断、不可用。共 24 组均保留原字段并报告证据不足，未报零 Pod。 |
| 离线字段对照 | 同一份 E01 零 Pod 快照，省略 `readyReplicas` 或显式给 `0` 均能诊断零 Pod，仅后者引用该零值。`null`、负数、小数、字符串及超出 Int32 的计数均降级。 |
| 离线归属反例 | 保留 Ready Pod，将 Deployment 计数置零，分别省略或清空 ReplicaSet、Pod 的 `ownerReferences`。四组均提示证据不足，未报零 Pod。 |
| 受控 API | Deployment GET 返回 401、403、404、503 或连接中断时，显式诊断和同名回退均输出 `insufficient_evidence` 及 GET 错误，退出码为 `1`。 |
| 身份与配额 | Pod UID 缺失、无效或重复时提示无法可靠去重。配额估算只计非终态 Pod，加入 Failed 或 Succeeded Pod 的两个对照均给出 `hard ≥2`。 |

[Mooncakes 0.1.12](https://mooncakes.io/docs/young9682/moonmedic@0.1.12) · [发布提交 CI](https://github.com/young9682/moonmedic/actions/runs/51987434203) · [安装复验 CI](https://github.com/young9682/moonmedic/actions/runs/51987523706) · [原始证据 ZIP 下载（无需登录）](https://raw.githubusercontent.com/young9682/moonmedic/84950926774835109d81e5940e433e52335c802d/eval/results/mooncakes-0.1.12-pod-evidence.zip)

## 从全新检出验证

在仓库根目录运行，准备 MoonBit、Bash 和 Python 3。先刷新依赖索引。依赖准备完成后，单测和快照回放无需集群或模型端点。

```bash
moon update
moon fmt --check
moon check
moon build cmd/main
moon test                                       # 68/68
bash eval/scripts/run-all.sh                     # pass=15 fail=0
python -X utf8 eval/scripts/check-pod-evidence.py # 离线快照和本地 API 检查
python -X utf8 eval/scripts/check-rollout-inputs.py
```

**判断边界**。同一命名空间内无关对象的归属断链也可能导致保守降级。仅依赖 RS 总数时，期望规模不足会触发降级，正常滚动发布的过渡期也可能出现这种情况。规模达到目标仍无法证明所有 RS 都已采到。若采集端将漏采结果标为完整空列表，同时保留过期的零计数且没有任何相反证据，单次快照仍无法识别这种一致的错误输入。列表权限受限时 CLI 仍可正常输出报告，脚本应检查 `findings`。Deployment GET 失败时另返回退出码 `1`。

MoonBit 库调用方可通过 `WorkloadFacts::pod_observation()` 区分 `Zero`、`Positive(n)` 与 `Unknown(n)`。最后一种只说明观察到至少 n 个归属 Pod。

## 验收项目

| 项目 | 可检查的结果 |
|---|---|
| 准入诊断 | E01、E02 分别验证零 Pod 与部分副本。E03 与 R02 对照 LimitRange 拒绝和通用校验失败。 |
| 证据不足 | 缺失、畸形、权限拒绝、截断或控制器计数冲突时报告原因。保留 Deployment 报告的就绪数及可独立核对的拒绝记录。可确认部分归属时只给出观察下限。零 Pod、精确配额缺口和依赖该计数的路径推演需要完整且一致的证据。 |
| 路径分析 | A–E 共五份无拒绝消息的快照。回放校验当前约束下受阻、存在替换路径以及必须等待外部名额释放三种结论。 |
| 恢复方案 | 目标 3 副本、配额 4/4 时，保持最低可用数为 3 需要配额上限为 5。保持配额时可将 `maxUnavailable` 调到 1，最低可用数变为 2。CLI 附模型中的动作顺序和对象字段。 |
| 外部基线 | kubectl、K8sGPT、HolmesGPT 与 moonmedic 同输入运行。对照覆盖六份准入快照、五份滚动发布快照。模型比较限定于记录中的版本、输入与运行次数。 |

[场景与边界](../eval/README.md) · [外部工具对照及输出](../eval/BASELINES.md)

## 真实集群验证

手动触发 GitHub Actions 的 `ci` 工作流，在全新目录安装 `moon.mod` 指定的 Mooncakes 版本。`check-pod-evidence.py` 和 `pod-evidence-kind.sh` 使用安装出的 CLI。单测、15 项场景回放、滚动策略检查和下方滚动恢复实验使用同一提交的源码构建。

ZIP 内 `registry-install.txt` 记录安装版本、复验提交和二进制 SHA-256。`offline-checks.txt` 列出 344 项结果。根目录保留集群对象、原始 403 响应和 Deployment GET 403 的退出码。

先比较 `offline-subset-new-only` 和 `offline-coverage-lost-old`，检查删除旧 RS 后是否仍然降级。比较 `offline-deleting-present-both` 与 `offline-deleting-lost-both`，核对正在删除的 Pod 漏采前后的配额建议。

再对照 `offline-loss-ready` 与 `offline-loss-empty-00`，检查漏采后配额建议是否撤回。比较 `offline-reject-0-11` 与 `offline-reject-1-11`，核对拒绝相同但总数证据不同的结果。再比较 `offline-subset-new-only` 和 `offline-subset-all-totals`，核对两个 RS 的总数引用。

- `offline/` 保存 155 组快照及 JSON、Markdown 输出。对照 `offline-terminal-failed-e02-complete`、`offline-terminal-failed-e02-lost`、`offline-terminal-failed-e02-truncated`，分别检查完整、漏采和截断。将 `failed` 改为 `succeeded` 可查另一组终态对照。
- `controlled-api/` 保存 130 组本地 API 响应及双格式输出。将上述文件名前缀 `offline-` 换为 `api-` 即可对照。另看 `api-remaining-pods` 和 `api-remaining-replicasets`。

[0.1.12 发布源码与复验脚本](https://github.com/young9682/moonmedic/commit/c7d1e71c3ae6b9183f2327153464b050ac803147) · [组合回归](../eval/scripts/check-pod-evidence.py) · [集群复验](../eval/scripts/pod-evidence-kind.sh)

原始 ZIP 的 SHA-256 为 `958c0bb2d7662516595335167978870caceb5555a887a01bad419c0468d4b463`。

列表续页与 1,000 条上限由本地受控 API 响应验证。短页和空页只要有续页标记就属于截断，刚好 1,000 条且没有续页标记的完整响应可正常计数。部署与列表分次读取，计数矛盾时输出观测差异并提示重新采集。

GitHub Actions 在 Kubernetes v1.33.1 kind 集群中复现满额受阻。两个配额上限均为 4 时，只把第一份提高到 5，服务端仍拒绝创建。两份上限都为 5 后，观测到新版 3/3、旧版退出。另一项单副本试验把两个上限保持在 5，只将 `maxUnavailable` 调到 1，观测到新版 1/1、旧版退出。[kind 脚本](../eval/scripts/rollout-kind.sh) · [已通过的主分支运行](https://github.com/young9682/moonmedic/actions/runs/45188671161)

三副本、固定 4/4 的先退旧方案是演示中的模型回放。此前的三副本现场试验在 540 秒观察结束时为新版 2/3、旧版为 0。上面的 1/1 对应另一项单副本试验。[三副本观测记录](../eval/results/rollout-kind-v1.33.1.json)

路径分析要求唯一匹配当前模板的 ReplicaSet、最多一个尚未清空的旧 ReplicaSet、健康的旧版活动副本，以及可核对的无作用域 Pod 数量配额。证据不足或搜索超限时会报告未判定。CPU、内存和带作用域的配额仍在模型范围之外。[支持范围与回归](../eval/README.md#指标口径)

作者：young86
