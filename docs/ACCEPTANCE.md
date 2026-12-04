# moonmedic 验收与复现

仓库提供 Pod 与 Deployment 的只读诊断。Deployment 路径覆盖零 Pod、部分副本、准入拒绝、证据不足和受配额限制的滚动发布。MoonBit 核心生成 Markdown 与 JSON 所需的诊断结果。[申报书](项目申报书.md) · [三分钟演示](DEMO.md)

## 0.1.1 重提验收说明

《moonmedic》上次未通过正式验收，是因为监测信息缺失或截断时，工具可能把仍有就绪副本的 Deployment 误报为零实例。0.1.1 更新了副本计数的判定条件，区分完整空列表、读取失败、分页截断和计数冲突。证据不足时，报告保留控制器记录的就绪数，将归属 Pod 总数标为未知，并省略零 Pod 和精确配额缺口结论。我们在全新的 Linux 环境从 Mooncakes 安装 0.1.1，并在 Kubernetes v1.33.1 kind 集群复跑三个场景。同一个 2/2 就绪的 Deployment 分别遇到 ReplicaSet LIST 和 Pod LIST 返回 HTTP 403 时，两次均报告证据不足并保留 2 个就绪副本，未出现零实例误报。配额拒绝导致实际 0 个 Pod 的对照中，CLI 仍正确报告零 Pod 和配额超限。三项对照均通过。[Mooncakes 0.1.1](https://mooncakes.io/docs/young9682/moonmedic@0.1.1) · [验收 CI](https://github.com/young9682/moonmedic/actions/runs/47320213621) · [原始证据 ZIP 下载（无需登录）](https://raw.githubusercontent.com/young9682/moonmedic/e51e1a590df830d52a7d83f853118f1e5b6b5195/eval/results/mooncakes-0.1.1-pod-evidence.zip)

## 从全新检出验证

在仓库根目录运行，准备 MoonBit、Bash 和 Python 3。先刷新依赖索引。依赖准备完成后，单测和快照回放无需集群或模型端点。

```bash
moon update
moon fmt --check
moon check
moon test                                       # 56/56
bash eval/scripts/run-all.sh                     # pass=15 fail=0
python -X utf8 eval/scripts/check-pod-evidence.py # 25 项离线快照和本地 API 检查
python -X utf8 eval/scripts/check-rollout-inputs.py
```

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

手动运行 GitHub Actions 的 `ci` 工作流可复验发布包。工作流从 `moon.mod` 读取版本，将 Mooncakes 安装出的二进制交给 kind 复验脚本。证据包中的 `registry-install.txt` 记录安装版本、源码提交与二进制 SHA-256。完整权限的前后对照核对 Deployment UID、RS 与 Pod 的归属，以及两个 Pod 的 Ready 状态。两份 403 报告保留 `insufficient_evidence` 和 `status.readyReplicas=2`，零 Pod 对照报告 `workload_no_pods` 和 `quota_exceeded`。[0.1.1 源码](https://github.com/young9682/moonmedic/commit/4cc23c9bcd91d204b7457b426264d238bcd4c8df) · [复验脚本](../eval/scripts/pod-evidence-kind.sh)

列表续页与 1,000 条上限由本地受控 API 响应验证。短页和空页只要有续页标记就属于截断，刚好 1,000 条且没有续页标记的完整响应可正常计数。部署与列表分次读取，计数矛盾时输出观测差异并提示重新采集。

GitHub Actions 在 Kubernetes v1.33.1 kind 集群中复现满额受阻。两个配额上限均为 4 时，只把第一份提高到 5，服务端仍拒绝创建。两份上限都为 5 后，观测到新版 3/3、旧版退出。另一项单副本试验把两个上限保持在 5，只将 `maxUnavailable` 调到 1，观测到新版 1/1、旧版退出。[kind 脚本](../eval/scripts/rollout-kind.sh) · [已通过的主分支运行](https://github.com/young9682/moonmedic/actions/runs/45188671161)

三副本、固定 4/4 的先退旧方案是演示中的模型回放。此前的三副本现场试验在 540 秒观察结束时为新版 2/3、旧版为 0。上面的 1/1 对应另一项单副本试验。[三副本观测记录](../eval/results/rollout-kind-v1.33.1.json)

路径分析要求唯一匹配当前模板的 ReplicaSet、最多一个尚未清空的旧 ReplicaSet、健康的旧版活动副本，以及可核对的无作用域 Pod 数量配额。证据不足或搜索超限时会报告未判定。CPU、内存和带作用域的配额仍在模型范围之外。[支持范围与回归](../eval/README.md#指标口径)

作者：young86
