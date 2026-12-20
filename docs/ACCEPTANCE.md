# moonmedic 验收与复现

仓库提供 Pod 与 Deployment 的只读诊断。Deployment 路径覆盖零 Pod、部分副本、准入拒绝、证据不足和受配额限制的滚动发布。MoonBit 核心生成 Markdown 与 JSON 所需的诊断结果。[申报书](项目申报书.md) · [三分钟演示](DEMO.md)

## 0.1.7 重提验收说明

上次验收发现，采集信息缺失或截断时，仍有就绪副本的 Deployment 可能被误报为零实例。0.1.7 将归属 Pod 数与控制器状态交叉核对。同一控制器的副本计数可能重叠，所以只取最大值作为副本数下限。Deployment 和每个归属 ReplicaSet（RS）都检查 `status` 中的 `replicas`、`readyReplicas`、`availableReplicas`，Deployment 另查 `updatedReplicas`，RS 另查 `fullyLabeledReplicas`。将 Deployment 的下限和各归属 RS 的下限之和分别与匹配到的 Pod 数比较。两个下限都不能代替就绪数。

任一下限超过匹配数、计数格式无效、RS 或 Pod 列表不可用或截断时，报告 `insufficient_evidence`，暂停零 Pod 判断、精确配额缺口和依赖该计数的路径分析。匹配数为零时，若同一命名空间有 RS 或 Pod 缺少归属引用或引用为空，也会保守降级，独立对象可能因此影响判断。缺失的计数不写成零。若快照把丢失的列表标为完整空列表，同时抹去所有相反证据，仅凭这份快照无法识别丢失。

在全新 Linux 环境从 Mooncakes 安装 0.1.7 后，同一二进制通过 Kubernetes v1.33.1 kind 集群复验和 86 项离线及受控 API 检查。

| 场景 | 安装包实测结果 |
|---|---|
| 真实零 Pod | Pod 列表为空，报告 `workload_no_pods` 和 `quota_exceeded`。 |
| ReplicaSet LIST 403 | 保留控制器报告的 2 个就绪副本，归属总数标为未知。 |
| Pod LIST 403 | 保留控制器报告的 2 个就绪副本，归属总数标为未知。 |
| Deployment GET 403 | 同一部署仍有 2 个 Ready Pod。CLI 输出 `phase=Unknown` 和唯一的 `insufficient_evidence` finding，退出码为 `1`。 |
| 离线计数组合 | 两类控制器各仅保留一项正计数，分别将对应 RS 或 Pod 列表设为空、截断、不可用。共 24 组均保留原字段并报告证据不足，未报零 Pod。 |
| 离线字段对照 | 同一份 E01 零 Pod 快照，省略 `readyReplicas` 或显式给 `0` 均能诊断零 Pod，仅后者引用该零值。`null`、负数、小数、字符串及超出 Int32 的计数均降级。 |
| 离线归属反例 | 保留 Ready Pod，将 Deployment 计数置零，分别省略或清空 ReplicaSet、Pod 的 `ownerReferences`。四组均提示证据不足，未报零 Pod。 |
| 受控 API | Deployment GET 返回 401、403、404、503 或连接中断时，显式诊断和同名回退均输出 `insufficient_evidence` 及 GET 错误，退出码为 `1`。 |
| 身份与配额 | Pod UID 缺失、无效或重复时提示无法可靠去重。配额估算只计非终态 Pod，加入 Failed 或 Succeeded Pod 的两个对照均给出 `hard ≥2`。 |

[Mooncakes 0.1.7](https://mooncakes.io/docs/young9682/moonmedic@0.1.7) · [安装复验 CI](https://github.com/young9682/moonmedic/actions/runs/50586457203) · [原始证据 ZIP 下载（无需登录）](https://raw.githubusercontent.com/young9682/moonmedic/44ba0b1107b89bbc43b91db4b9444b17ef605c25/eval/results/mooncakes-0.1.7-pod-evidence.zip)

## 从全新检出验证

在仓库根目录运行，准备 MoonBit、Bash 和 Python 3。先刷新依赖索引。依赖准备完成后，单测和快照回放无需集群或模型端点。

```bash
moon update
moon fmt --check
moon check
moon test                                       # 56/56
bash eval/scripts/run-all.sh                     # pass=15 fail=0
python -X utf8 eval/scripts/check-pod-evidence.py # 离线快照和本地 API 检查
python -X utf8 eval/scripts/check-rollout-inputs.py
```

MoonBit 库调用方若直接用结构体字面量构造 `WorkloadFacts`，需补充 `replica_evidence` 字段。没有原始计数证据时传 `[]`。使用已有构造函数或 CLI 无需调整。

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

ZIP 内 `registry-install.txt` 记录安装版本、源码提交和二进制 SHA-256。`offline-checks.txt` 列出 86 项结果，`offline/` 保存 27 组快照、JSON 诊断和 Markdown 报告。可直接对照 `replicasets-empty-updatedReplicas`、`pods-empty-fullyLabeledReplicas` 及 `counter-missing`、`counter-zero`。根目录保存集群对象、原始 403 响应和 Deployment GET 403 的退出码。[0.1.7 源码](https://github.com/young9682/moonmedic/commit/fcc363ab7a137b8b7bfcdbbeb253e775e3168815) · [组合回归](../eval/scripts/check-pod-evidence.py) · [集群复验](../eval/scripts/pod-evidence-kind.sh)

原始 ZIP 的 SHA-256 为 `a733dc85d2ee964ff24123503454685a61afe181210530cae9f529b93d50baa2`。

列表续页与 1,000 条上限由本地受控 API 响应验证。短页和空页只要有续页标记就属于截断，刚好 1,000 条且没有续页标记的完整响应可正常计数。部署与列表分次读取，计数矛盾时输出观测差异并提示重新采集。

GitHub Actions 在 Kubernetes v1.33.1 kind 集群中复现满额受阻。两个配额上限均为 4 时，只把第一份提高到 5，服务端仍拒绝创建。两份上限都为 5 后，观测到新版 3/3、旧版退出。另一项单副本试验把两个上限保持在 5，只将 `maxUnavailable` 调到 1，观测到新版 1/1、旧版退出。[kind 脚本](../eval/scripts/rollout-kind.sh) · [已通过的主分支运行](https://github.com/young9682/moonmedic/actions/runs/45188671161)

三副本、固定 4/4 的先退旧方案是演示中的模型回放。此前的三副本现场试验在 540 秒观察结束时为新版 2/3、旧版为 0。上面的 1/1 对应另一项单副本试验。[三副本观测记录](../eval/results/rollout-kind-v1.33.1.json)

路径分析要求唯一匹配当前模板的 ReplicaSet、最多一个尚未清空的旧 ReplicaSet、健康的旧版活动副本，以及可核对的无作用域 Pod 数量配额。证据不足或搜索超限时会报告未判定。CPU、内存和带作用域的配额仍在模型范围之外。[支持范围与回归](../eval/README.md#指标口径)

作者：young86
