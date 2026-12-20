# moonmedic 验收与复现

仓库提供 Pod 与 Deployment 的只读诊断。Deployment 路径覆盖零 Pod、部分副本、准入拒绝、证据不足和受配额限制的滚动发布。MoonBit 核心生成 Markdown 与 JSON 所需的诊断结果。[申报书](项目申报书.md) · [三分钟演示](DEMO.md)

## 0.1.8 重提验收说明

上次验收发现，采集缺失或截断时，仍有就绪副本的 Deployment 可能被误报为零实例。0.1.8 沿 Deployment → ReplicaSet（RS）→ Pod 核对 UID，区分确认零、确认非零和总数未知。总数未知时只保留可验证的观察下限，并在 `findings` 中给出 `insufficient_evidence`，暂停零 Pod 判断、精确配额缺口和依赖该计数的路径推演。

- **归属校验**。Pod 引用的 RS 不在列表中，不能证明该 Pod 的归属。即使标签相符，也不能把它计入目标副本。若能按 UID 追溯到其他 Deployment，则排除该 Pod。空白 UID、重复 RS 或 Pod UID、列表不可用或截断都会触发降级。
- **控制器计数**。同一控制器的 `replicas`、`readyReplicas`、`availableReplicas` 与 `updatedReplicas`（Deployment）或 `fullyLabeledReplicas`（RS）可能重叠，取最大值作为下限。Deployment 下限和各归属 RS 下限之和分别与匹配数比较。缺失字段不作为零值证据。
- **可用性冲突**。若 `Available=True`，按副本目标和发布策略计算最低可用数，与归属 Pod 数交叉核对。条件可能滞后，冲突只提示重新采集，不推断实际就绪数。允许全部副本不可用时，单凭该条件无法排除零 Pod。

全新 Linux 环境从 Mooncakes 安装 0.1.8 后，同一二进制通过 Kubernetes v1.33.1 kind 复验和 144 项离线及受控 API 检查。其中新增 28 组输入分别经快照和本地 HTTP 服务验证，另测 2 组 API 分页反例。Windows 全新目录安装同版本后，复跑 144 项检查和 15 项场景回放，并重放 Linux 归档中的 55 组快照和 30 组 API 响应。JSON 内容及统一换行后的 Markdown 均一致。

| 场景 | 安装包实测结果 |
|---|---|
| 真实零 Pod | Pod 列表为空，报告 `workload_no_pods` 和 `quota_exceeded`。 |
| ReplicaSet LIST 403 | 保留控制器报告的 2 个就绪副本，归属总数标为未知。 |
| Pod LIST 403 | 保留控制器报告的 2 个就绪副本，归属总数标为未知。 |
| Deployment GET 403 | 同一部署仍有 2 个 Ready Pod。CLI 输出 `phase=Unknown` 和唯一的 `insufficient_evidence` finding，退出码为 `1`。 |
| 快照与受控 API · RS 断链 | 保留两个 Ready Pod，去除 Deployment 副本计数并清空 RS 列表。两种入口均报证据不足，未报零 Pod。 |
| 快照与受控 API · 可用性 | 保留 RS 和 `Available=True`，删除两级控制器计数。目标 2，`maxUnavailable=25%` 时最少需要 2 个可用副本，观察到 0 或 1 个 Pod 均降级。改为 `100%` 时最低为 0，完整空列表仍可报零。 |
| 快照与受控 API · 身份 | Deployment、RS、Pod 自身及两级归属引用分别传入空白 UID，另测 RS 同名重建和重复 UID，均报证据不足。 |
| 受控 API · 分页 | RS 或 Pod 列表虽无续页令牌，但 `remainingItemCount=1`，两组均按截断处理。 |
| 离线计数组合 | 两类控制器各仅保留一项正计数，分别将对应 RS 或 Pod 列表设为空、截断、不可用。共 24 组均保留原字段并报告证据不足，未报零 Pod。 |
| 离线字段对照 | 同一份 E01 零 Pod 快照，省略 `readyReplicas` 或显式给 `0` 均能诊断零 Pod，仅后者引用该零值。`null`、负数、小数、字符串及超出 Int32 的计数均降级。 |
| 离线归属反例 | 保留 Ready Pod，将 Deployment 计数置零，分别省略或清空 ReplicaSet、Pod 的 `ownerReferences`。四组均提示证据不足，未报零 Pod。 |
| 受控 API | Deployment GET 返回 401、403、404、503 或连接中断时，显式诊断和同名回退均输出 `insufficient_evidence` 及 GET 错误，退出码为 `1`。 |
| 身份与配额 | Pod UID 缺失、无效或重复时提示无法可靠去重。配额估算只计非终态 Pod，加入 Failed 或 Succeeded Pod 的两个对照均给出 `hard ≥2`。 |

[Mooncakes 0.1.8](https://mooncakes.io/docs/young9682/moonmedic@0.1.8) · [安装复验 CI](https://github.com/young9682/moonmedic/actions/runs/50589651815) · [原始证据 ZIP 下载（无需登录）](https://raw.githubusercontent.com/young9682/moonmedic/573ea805486d370126e4d2ad0689089d211e00ac/eval/results/mooncakes-0.1.8-pod-evidence.zip)

## 从全新检出验证

在仓库根目录运行，准备 MoonBit、Bash 和 Python 3。先刷新依赖索引。依赖准备完成后，单测和快照回放无需集群或模型端点。

```bash
moon update
moon fmt --check
moon check
moon build cmd/main
moon test                                       # 60/60
bash eval/scripts/run-all.sh                     # pass=15 fail=0
python -X utf8 eval/scripts/check-pod-evidence.py # 离线快照和本地 API 检查
python -X utf8 eval/scripts/check-rollout-inputs.py
```

**判断边界**。同一命名空间内无关对象的归属断链也可能导致保守降级。若快照把丢失的 Pod 列表标成完整空数组，归属链无异常，且所有相反的计数与条件都被移除，仅凭该输入无法区分漏采和真实空列表。列表权限受限时 CLI 仍可正常输出报告，脚本应检查 `findings`。Deployment GET 失败时另返回退出码 `1`。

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

ZIP 内 `registry-install.txt` 记录安装版本、源码提交和二进制 SHA-256，`offline-checks.txt` 列出 144 项结果。根目录保留集群对象、原始 403 响应和 Deployment GET 403 的退出码。

- `offline/` 保存 55 组快照及 JSON、Markdown 输出。可从 `offline-missing-replicasets-empty` 和 `offline-available-pods-empty` 开始复查。
- `controlled-api/` 保存 30 组本地 API 响应及双格式输出。将上述文件名前缀 `offline-` 换为 `api-` 即可对照。另看 `api-remaining-pods` 和 `api-remaining-replicasets`。

[0.1.8 源码](https://github.com/young9682/moonmedic/commit/dd53dbfad62ecfdcea253db1a2ac736b160b293f) · [组合回归](../eval/scripts/check-pod-evidence.py) · [集群复验](../eval/scripts/pod-evidence-kind.sh)

原始 ZIP 的 SHA-256 为 `09555cf362a8183cc79903abce72998ee17333655189a2c4981637a81002f974`。

列表续页与 1,000 条上限由本地受控 API 响应验证。短页和空页只要有续页标记就属于截断，刚好 1,000 条且没有续页标记的完整响应可正常计数。部署与列表分次读取，计数矛盾时输出观测差异并提示重新采集。

GitHub Actions 在 Kubernetes v1.33.1 kind 集群中复现满额受阻。两个配额上限均为 4 时，只把第一份提高到 5，服务端仍拒绝创建。两份上限都为 5 后，观测到新版 3/3、旧版退出。另一项单副本试验把两个上限保持在 5，只将 `maxUnavailable` 调到 1，观测到新版 1/1、旧版退出。[kind 脚本](../eval/scripts/rollout-kind.sh) · [已通过的主分支运行](https://github.com/young9682/moonmedic/actions/runs/45188671161)

三副本、固定 4/4 的先退旧方案是演示中的模型回放。此前的三副本现场试验在 540 秒观察结束时为新版 2/3、旧版为 0。上面的 1/1 对应另一项单副本试验。[三副本观测记录](../eval/results/rollout-kind-v1.33.1.json)

路径分析要求唯一匹配当前模板的 ReplicaSet、最多一个尚未清空的旧 ReplicaSet、健康的旧版活动副本，以及可核对的无作用域 Pod 数量配额。证据不足或搜索超限时会报告未判定。CPU、内存和带作用域的配额仍在模型范围之外。[支持范围与回归](../eval/README.md#指标口径)

作者：young86
