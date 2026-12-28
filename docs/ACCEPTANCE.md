# moonmedic 验收与复现

仓库提供 Pod 与 Deployment 的只读诊断。Deployment 路径覆盖零 Pod、部分副本、准入拒绝、证据不足和受配额限制的滚动发布。MoonBit 核心生成 Markdown 与 JSON 所需的诊断结果。[申报书](项目申报书.md) · [三分钟演示](DEMO.md)

## 0.1.29 重提验收说明

**快速核验**。按 [README 安装步骤](../README.md#安装与离线复现) 运行 E01，确认同时出现 `workload_no_pods` 和 `quota_exceeded`。再用同一版本核对下方[原始证据](#原始证据)中的配额对照。反例来自派生快照和受控 API，真实集群的零实例、403 和发布恢复另列。

上次验收发现，采集缺失或截断时，仍有就绪副本的 Deployment 可能被误报为零实例。0.1.29 沿 Deployment → ReplicaSet（RS）→ Pod 核对管理关系和 UID，区分确认零、确认非零和总数未知。总数未知时只保留可验证的观察下限，并在 `findings` 中给出 `insufficient_evidence`，暂停零 Pod 判断、精确配额缺口和依赖该计数的路径推演。

- **先识别新版 RS**。创建失败、恢复确认和路径分析共用模板匹配。去掉 `pod-template-hash` 标签后须唯一匹配带 UID 的归属 RS。两侧都有 revision 注解且取值冲突时，不确认新版身份。单个 RS 的活动数低于部署目标，且模板匹配或两侧均无模板时，仍可单独核验该 RS 的创建缺口，不能据此确认恢复。
- **先确认还需要创建 Pod**。对每个 RS 核实目标为正、未删除、代次一致且活动数低于目标。Deployment 的活动数应等于各归属 RS 合计，就绪、可用及新版数不能超过相应总数。Pod 观测可揭示冲突，少看见 Pod 本身不能证明创建缺口。即使没有 Event，也按相同标准核验控制器失败条件。
- **区分当前拒绝、已恢复与时效未判定**。UID 核实事件归属。副本缺口只能说明数量不足。只有同一控制器的当前失败条件与事件的拒绝正文一致，事件才参与当前归因。去掉标准创建前缀和 Pod 名称包装后，配额名、数值等仍须匹配。新版全部可用、旧版清空且恢复证据完整时，旧拒绝列入 `historical_failed_create`。其他未匹配事件保留在 `insufficient_evidence`，不据此计算配额建议。
- **事件身份与副本数分别核对**。同名对象重建后，先核对类型、名称和双方有效的 UID，排除命名空间冲突。事件指向旧 UID 时忽略。若同名 `FailedCreate` 缺少可信 UID，则在 `insufficient_evidence` 中列出 `involvedObject.uid`，不用它归因或估算上限。仍可用当前 RS 自身的 `ReplicaFailure=True / FailedCreate` 条件佐证拒绝。事件缺证不推翻已核实的零实例。
- **核对管理关系**。副本计数、事件归因、配额估算和路径推演共用三条规则。① 每一级只有唯一的 `controller: true` 引用，且类型和 UID 匹配，才能证明归属。② 增加普通引用或调整引用顺序，不改变已有的管理关系。③ 丢失控制器标记、标记无效或出现多个控制器时，不能用普通引用补齐证据。旧快照若只保留 UID，请重新采集。
- **核实诊断目标**。请求目标与 Deployment 名称或显式命名空间不符，或 RS 的管理控制器指向不同 UID 且归属名称与目标相同或缺失、无效时，无法确定目标身份。保留冲突字段，返回 `phase=Unknown` 和唯一的 `insufficient_evidence`，退出码为 `1`。不归因配额、事件或发布路径。名称和 UID 均不同的外来工作负载仍按归属排除。旧快照中 Deployment 可省略命名空间，配额对象必须显式提供。目标 RS 或归属 Pod 明确跨命名空间时，同样只报目标身份冲突并以 1 退出。目标 RS 的命名空间缺失时，归属证据不足，暂停判零、精确配额建议和路径推演。
- **先核对目标数**。快照和 API 都要求部署的 `spec.replicas` 为显式非负整数。漏采或无效时保留可核实的拒绝，报告证据不足，不套用创建时的默认值 1。显式 0 表示主动缩容。
- **核对状态代次**。观察到的归属非终态 Pod 数少于目标时，Deployment 和每个归属 ReplicaSet（RS）都必须提供有效的 `metadata.generation` 与 `status.observedGeneration`，并且同一对象的两个值相等。只缺一项、两项全缺或两者不一致，均报告 `insufficient_evidence`，即使控制器显式报告零副本。不同对象的代次可以不同。
- **零实例的佐证**。目标大于零、RS 和 Pod 列表完整可用、归属链可信、没有归属 Pod 且无观测冲突时，优先采用 Deployment 明确报告的 `status.replicas=0`。缺少该总数时，仅在首次发布且有充分佐证时判零。归属 RS 必须恰好一个，期望数与目标相等、`status.replicas=0`，Deployment 和 RS 的 `deployment.kubernetes.io/revision` 注解均为 `"1"`，两者的 `metadata.generation` 和 `status.observedGeneration` 均为 1。报告的 `evidence_refs` 列出这六个字段。
- **部分副本的佐证**。非终态 Pod 数大于零但少于目标时，要求 Deployment 和每个归属 RS 提供当前的 `status.replicas`。按 UID 核对各 RS 的活动副本，再核对合计和 Deployment 总数。缺失或不一致时，只给出观察下限，暂停精确配额建议和路径推演。
- **正在终止的副本**。分别核对 Deployment 和每个归属 RS 的 `status.terminatingReplicas`，两级不相加。带有删除时间戳且阶段为 Running 或 Pending 的归属 Pod 计入正在终止的数量和配额占用，不计入活动副本。报告值超过观察值时，即使活动副本总数为零也提示证据不足。其他 RS 的 Pod、Failed 或 Succeeded 对象不能补足缺口。此字段缺省时不推断终止数量。
- **核对配额身份和用量**。先按请求命名空间与拒绝原文中的名称定位唯一的 ResourceQuota。命名空间缺失或不符、名称缺失或同名重复时，不用该对象的状态佐证拒绝。无作用域配额还要求 `status.hard.pods` 与 `spec.hard.pods` 一致，`status.used.pods` 不低于同命名空间内可确认的非终态 Pod 数。这个下限包含其他控制器的 Pod。明确的终态或无归属冲突的外部命名空间 Pod 不占用本命名空间名额。其余 Pod 的命名空间或阶段无法确认时，保留可核实的拒绝记录，暂停上限建议。副本差额只计算目标自身。配额冲突时保留已核实的副本结论和拒绝记录，暂停该配额的精确建议。
- **计数与拒绝分开判断**。Deployment 省略活动总数时，仅当各 RS 显式报告零，且另有零实例佐证或正的不可用计数，才继续核验创建失败。R01–R04 中 RS 目标 2、活动 0，Deployment 不可用 2，可核实创建失败，仍不足以判零。再删除 RS 活动数和部署不可用数，拒绝仅作未核实记录。
- **归属校验**。Pod 引用的 RS 不在列表中，不能证明该 Pod 的归属。即使标签相符，也不能把它计入目标副本。若能按 UID 追溯到其他 Deployment，则排除该 Pod。空白 UID、重复 RS 或 Pod UID、列表不可用或截断都会触发降级。
- **对象与配额**。归属对象总数用于判断零 Pod。估算 `pods` 配额缺口时只计入阶段明确为 `Running` 或 `Pending` 的 Pod。归属 Pod 的 `status.phase` 省略、无效或为 `Unknown` 时，保留已观察到的对象下限和可核实的拒绝，暂停精确估算与路径推演。已结束的 `Failed` 或 `Succeeded` 对象能证明曾观察到 Pod，不能证明当前非终态数量为零。仅剩终态对象时，估算配额仍需前述两级代次与零计数佐证。正在删除的非终态 Pod 按仍占用配额处理，活动副本校验将其排除。
- **独立 Pod 的边界**。独立 Pod 可以没有归属引用。当没有匹配到目标 Pod 时，无法排除归属字段漏采。即使无归属的 Pod 已终态，仍暂停判零与精确建议。它不占用配额，已核实的拒绝仍保留。
- **活动与就绪副本**。分别核对 Deployment 和每个 RS。同一控制器的副本计数可能重叠，取最大值作为下限。每个 RS 单独按 UID 核对，其他 RS 多出的 Pod 不能填补缺口。显式 `Ready=False` 或 `Ready=Unknown` 不计入就绪。旧快照缺少 Ready 条件时，只将这类活动 Pod 纳入可能就绪数的上限。
- **冲突降级**。控制器的就绪或可用副本数超过上述上限，或 `Available=True` 所需最低可用数超过该上限时，提示重新采集。允许全部副本不可用时，单凭该条件无法排除零 Pod。

0.1.29 使用 `moonc v1.0.0-rc3+59b6157b9` 发布。Ubuntu 和 Windows 的 CI 分别运行 `moon version --all` 和 [编译器版本检查](../eval/scripts/check-moonc.py)，低于 `1.0.0-rc3` 或无法识别的版本会中止检查。两个平台均通过 `moon check --deny-warn`、原生构建和 91 项单测。

两台全新 runner 各自在空目录从 Mooncakes 安装 0.1.29。每个平台都用安装版通过 15 个场景、3,566 项证据检查及滚动发布输入测试。Linux 另用同一安装版在 Kubernetes v1.33.1 kind 集群验证真实零 Pod、权限拒绝和发布恢复。逐份比对两份公开安装归档，1,763 组离线快照和 1,738 组受控 API 响应各附 JSON 和 Markdown 诊断，加上 1 份 CLI 错误记录，共 10,504 份文件。JSON 内容和统一换行后的 Markdown 一致。

| 场景 | 安装包实测结果 |
|---|---|
| 快照和受控 API · 整份旧 RS 列表 | 每个入口 120 组。混合时点的 48 组中，配额误报由 24 组降为 0 组。12 组身份明确的受阻对照均保留配额根因。[核对输入和结果](#新版身份与整份旧列表) |
| 快照和受控 API · 删除证据 | 每个入口保留 256 组。1/1、3/3 恢复后混入同 UID 的旧 RS 或旧状态。Pod LIST 返回 403 或分页截断时，均未把旧配额拒绝当作当前根因。见[创建失败与证据缺失](#创建失败与证据缺失)。 |
| 快照和受控 API · 控制器条件 | 每个入口 148 组。将受阻时的同 UID RS 或状态放回 1/1、3/3 恢复输入，保留或删除事件均不再产生当前配额根因。另按 0/2、1/2、2/2 比较旧 RS 条件和事件的增删、顺序，见[版本对照](#控制器失败条件对照)。 |
| 快照和受控 API · 副本缺口与拒绝 | 两个入口各 60 组。0/2、1/2、2/2 分别搭配五种控制器及配额状态、四种事件组合。共 90 对历史事件变更对照，当前根因、置信度与配额建议均保持一致。 |
| 快照和受控 API · 拒绝时效 | 每个入口 48 组。受阻时保留当前根因，恢复到 3/3 或 1/1 后归入历史。删除更新数、模拟 403 或截断后，旧事件均未产生当前配额根因。1/1 满额时保留容量提示。 |
| 快照和受控 API · 旧事件缺少 UID | R05 派生输入的配额为 10/10，工具提示满载和身份缺证，不归因配额拒绝，不建议 `hard ≥11`。E03 派生输入不再归因 LimitRange。两例均保留有依据的零 Pod 结论。 |
| 快照和受控 API · 两个就绪副本漏采 | 完整时无告警。清空 Pod 列表，枚举九项控制器状态的 512 种保留或删除组合，两个入口各 512 组均只报 `insufficient_evidence`。 |
| 快照和受控 API · 控制器归属 | 目标原有 2 个就绪副本。漏采目标 RS、Pod 和部署计数，只剩外部 RS 通过普通引用指向目标。两种引用顺序都只报 `insufficient_evidence`。诊断成功，退出码为 0，脚本应检查 `findings`。 |
| 快照和受控 API · 占用证据缺失 | 目标 2/3，有一个 Job Pod，配额 2/2。删除 Job Pod 的命名空间、阶段或同时删除两项，均保留配额拒绝和证据不足，不恢复上限建议。E04 目标为零时删除其他工作负载 Pod 的相同字段，仍保留已核实的零实例。 |
| 快照和受控 API · 归属命名空间 | E04 只把目标 RS 改到其他命名空间，或在部分副本场景移动归属 RS 或 Pod，均只输出 `insufficient_evidence` 并以 1 退出。仅删除 RS 命名空间或再删 Deployment 命名空间，均不判零、不估算。 |
| 快照和受控 API · 其他工作负载占用 | 目标 2/3，另有一个运行中的 Job Pod。用量 2/2 小于可见下限 3，保留 `quota_exceeded` 并报 `insufficient_evidence`，不估算上限。同步到 3/3 时建议 `hard ≥4`。Job Pod 已终态或在别的命名空间时，2/2 对应 `hard ≥3`。 |
| 快照和受控 API · 配额身份与零实例 | E04 目标没有 Pod，另一个 Deployment 有两个 Pending Pod。2/2 对应 `hard ≥3`。改为 1/1、将同名配额移入其他命名空间或重复同名对象，均保留目标零 Pod 和拒绝记录，撤回精确建议。重复对象交换顺序结果一致。 |
| 快照和受控 API · 目标数漏采 | 目标 3、`maxUnavailable=1`、`Available=True`，控制器总数却为 0。最低应有 2 个可用副本，诊断提示冲突。仅删除目标数后仍为 `insufficient_evidence`，不判零。配额拒绝、部分副本、滚动发布和截断对照也未恢复精确结论。 |
| 快照和受控 API · 配额用量冲突 | 目标 3，有两个 Ready Pod。当前用量与上限为 2/2 时建议 `hard ≥3`。改成 1/1、仅修改配置上限或同时制造两种冲突时，保留 `quota_exceeded`，增加 `insufficient_evidence`，不再给出上限。10 种配额输入分别搭配目标完整、目标漏采和 Pod 列表截断。 |
| 快照和受控 API · 目标身份 | E04 派生输入保留两个模拟 Ready Pod。请求 good-api 却返回 broken-api、命名空间冲突、同名不同 UID（包括新旧 RS 共存、仅见新 RS 及截断）均拒绝归因。目标和归属一致时可区分外来 Pod，仍能确认 broken-api 零实例。 |
| 快照和受控 API · 归属名称缺失 | E04 的两个模拟 Ready Pod 保持不变，异 UID 的 RS 归属名缺失、空白、null、数字或同时缺少名称和类型时，均只返回 `insufficient_evidence`，退出 1。新旧 RS 共存、仅见异 UID 的 RS 和叠加列表截断都未报零。 |
| 快照和受控 API · 部分活动副本漏采 | E02 派生输入目标 3、配额 2/2。两级计数和两个 Ready Pod 一致时建议 `hard ≥3`。漏采一个 Pod 或再删除两级总数，保留独立核实的 `quota_exceeded` 并提示缺证。进一步删除 RS 的已观察代次后，该条件只保留原文。均不报零或 `hard ≥4`。 |
| 快照和受控 API · 只剩终态且计数漏采 | E02 完整输入有一个非终态和一个历史终态 Pod，配额 1/1，建议 `hard ≥2`。漏采当前 Pod 后逐项删去两级副本计数，或去掉两级状态并叠加截断，保留拒绝原文，失去失败条件和计数后提示时效未判定，无零实例结论及 `hard ≥3` 建议。 |
| CLI 输入错误 | 缺路径、文件不存在、非法 JSON、无效结构、目标类型不支持均以 `1` 退出。文本给出原因，JSON 返回 `error.code` 和 `error.message`。 |
| 真实零 Pod | Pod 列表为空，报告 `workload_no_pods` 和 `quota_exceeded`。 |
| ReplicaSet LIST 403 | 保留控制器报告的 2 个就绪副本，归属总数标为未知。 |
| Pod LIST 403 | 保留控制器报告的 2 个就绪副本，归属总数标为未知。 |
| Deployment GET 403 | 同一部署仍有 2 个 Ready Pod。CLI 输出 `phase=Unknown` 和唯一的 `insufficient_evidence` finding，退出码为 `1`。 |
| 快照与受控 API · 删除代次字段 | 固定其余输入，两级零计数及完整代次可判零。删除 Deployment 或 RS 的任一代次字段即降级，即使两项代次都被删除也保持证据不足。 |
| 快照与受控 API · 过期零计数 | 目标 3，仅采到新版 RS，Pod 列表为空。Deployment 和新版 RS 均报告实际 0，当前代次分别为 3 和 2。已观察代次为 (3, 2) 时判零。模拟旧 RS 和 Pod 漏采，将已观察代次分别改为 (2, 2)、(3, 1)、(2, 1)，均报 `insufficient_evidence`，不报零。再叠加 RS 或 Pod 列表截断，报告同时保留两种原因。 |
| 快照与受控 API · 配额与路径 | E01、E02 仅 Deployment 过期时，有独立证据的 RS 仍可报告 `quota_exceeded`。归属 RS 自身过期时，其拒绝降级为未核实记录。两种情况均暂停精确配额建议。滚动发布中旧 RS 状态过期时暂停路径推演。E04 中仅外来 RS 过期，目标仍可判零。 |
| 快照与受控 API · 旧 RS 整条漏采 | 目标 3，新版期望 3、实际 0，旧版有 3 个可用副本时报告发布受阻。移除旧 RS、清空 Pod 列表并去掉 Deployment 副本计数后，两种入口均报 `insufficient_evidence`。补回 Deployment 总数 3 则报告冲突，补回 0 时仍须两级代次完整、各自一致且无其他冲突才能判零。另测缺少版本信息的新版 RS，期望为 3 和 4 时均不判零。 |
| 快照与受控 API · 首版佐证 | E01 真实首版快照可判零。分别省略或改变两级 revision、generation、observedGeneration 中的一项，12 组均保留 `quota_exceeded`，同时报告证据不足，不给精确配额建议。 |
| 快照与受控 API · 终止副本 | E02 派生输入中，目标 2、配额 1/1。控制器报告活动 0、终止中 1。删除中的 Pod 可见时建议 `hard ≥2`。漏采后保留 `quota_exceeded`，同时报 `insufficient_evidence`，不报零，也不再建议 `hard ≥3`。 |
| 快照与受控 API · 漏采 | 目标 2，1 个 Ready，配额 1/1。完整输入建议 `hard ≥2`。清空 Pod 列表后暂停精确建议。若再删除 RS 活动数，则保留拒绝原文，提示证据不足，不判零、不认定当前配额根因。 |
| 快照与受控 API · 拒绝归因 | 在同一空列表上独立增删事件和 RS 失败条件。总数缺失的四组均为未知，含失败条件的 `reject-0-10`、`reject-0-11` 也不认定当前拒绝。仅有事件的 `reject-0-01` 与 `reject-1-01` 都保留原文，不认定当前根因。首版证据完整且唯一归属 RS 明确报告零的四组均判零。 |
| 快照与受控 API · 新旧 RS | Deployment 总数缺失时，即使两个 RS 实际数都为零、期望数合计覆盖目标，也无法排除其他历史 RS 漏采。空列表降级，保留两条 RS 计数供核对。 |
| 快照与受控 API · 两级状态缺失 | 模拟目标 2 的部署漏采全部 Pod。两级状态省略、置空或 RS 列表也为空时，均报证据不足。保留 2 个就绪副本会提示冲突。若 Deployment 的代次完整且总数为零，但归属 RS 代次不完整，仍然降级。 |
| 快照与受控 API · 阶段不明 | E01 目标 2、配额 0/0，加入一个旧 Failed Pod 时给出 `hard ≥2`。仅去掉该 Pod 的阶段或整个状态后保留 `quota_exceeded` 并报告证据不足，不再建议 `hard ≥1`。E02 的 1/1 对照也暂停估算。滚动发布 A 缺少一个归属 Pod 的阶段时暂停路径推演。 |
| 快照与受控 API · 终态掩盖漏采 | 控制器报告 2 个就绪副本。只看到 1 个 Ready Pod 和 1 个 Failed 或 Succeeded Pod，即使列表未标截断也报证据不足。两个 Ready Pod 都在时，保留旧终态对象不会触发误报。 |
| 快照与受控 API · E02 配额 | 目标 2、配额 1/1。当前 Pod 和旧终态 Pod 都在时，仍只差 1 个名额，建议 `hard ≥2`。漏采当前 Pod 或明确标记截断时，保留 `quota_exceeded` 和 `insufficient_evidence`，不报零，不给出 `hard ≥3` 或其他精确上限。 |
| 快照与受控 API · RS 断链 | 保留两个 Ready Pod，去除 Deployment 副本计数并清空 RS 列表。两种入口均报证据不足，未报零 Pod。 |
| 快照与受控 API · 可用性 | 目标 2 且 `Available=True`。当 `maxUnavailable=25%` 时，最低可用数为 2，观察到 0 或 1 个 Pod 均提示冲突。改为 `100%` 后，单凭可用条件和空列表仍不能报零。在首版佐证完整时，补上同规模唯一归属 RS 的 `status.replicas=0` 才可判零。 |
| 快照与受控 API · 身份 | Deployment、RS、Pod 自身及两级归属引用分别传入空白 UID，另测 RS 同名重建和重复 UID，均报证据不足。 |
| 受控 API · 分页 | RS 或 Pod 列表虽无续页令牌，但 `remainingItemCount=1`，两组均按截断处理。 |
| 离线计数组合 | 两类控制器各仅保留一项正计数，分别将对应 RS 或 Pod 列表设为空、截断、不可用。共 24 组均保留原字段并报告证据不足，未报零 Pod。 |
| 离线字段对照 | 同一份 E01 零 Pod 快照，省略 `readyReplicas` 或显式给 `0` 均能诊断零 Pod，仅后者引用该零值。`null`、负数、小数、字符串及超出 Int32 的计数均降级。 |
| 离线归属反例 | 保留 Ready Pod，将 Deployment 计数置零，分别省略或清空 ReplicaSet、Pod 的 `ownerReferences`。四组均提示证据不足，未报零 Pod。 |
| 受控 API | Deployment GET 返回 401、403、404、503 或连接中断时，显式诊断和同名回退均输出 `insufficient_evidence` 及 GET 错误，退出码为 `1`。 |
| 身份与配额 | Pod UID 缺失、无效或重复时提示无法可靠去重。配额估算只计非终态 Pod，加入 Failed 或 Succeeded Pod 的两个对照均给出 `hard ≥2`。 |

[Mooncakes 0.1.29](https://mooncakes.io/docs/young9682/moonmedic@0.1.29) · [发布提交 CI](https://github.com/young9682/moonmedic/actions/runs/52258926279) · [安装复验 CI](https://github.com/young9682/moonmedic/actions/runs/52259020447)

## 十二月相对十一月的新增工作

[十一月最后一次提交 0.1.0](https://github.com/young9682/moonmedic/tree/57a1a0cb195e5482b7b8c397f269e91b9249ba57) 已有按 UID 关联对象、拒绝分类和滚动路径搜索。以下按 [0.1.0 至 0.1.29 的源码差异](https://github.com/young9682/moonmedic/compare/57a1a0cb195e5482b7b8c397f269e91b9249ba57...e41d08f9251cce782ca14d1bf135cde5557ef377) 核对十二月增量。这个范围包含 163 次提交，22 个 `.mbt` 文件发生变化。排除测试文件后，16 个 MoonBit 实现文件合计增加 2,349 行、删除 389 行。

| 环节 | 十一月 0.1.0 | 十二月 0.1.29 |
|---|---|---|
| 判定归属 | 按 UID 关联 | 逐级确认唯一管理控制器。普通引用即使含有目标 UID，也不能把外部 RS 或 Pod 计入目标。 |
| 判断零实例 | 根据归属 Pod 数、目标数和列表可用性判断 | 区分确认零、确认非零和总数未知。核对分页、UID、代次和两级控制器计数。证据不齐时保留可见下限，Deployment GET 403 返回非零退出码。 |
| 估算配额 | 按目标数与归属 Pod 对象数之差估算 | 分开核对终态、正在删除的副本与其他工作负载占用。校验配额身份、配置和状态，独立决定是否给出上限建议。 |
| 判断拒绝时效 | 识别创建拒绝 | 先核对新版身份、控制器代次、目标与副本观测，再用有效条件佐证同一控制器的事件。缺少副本、满额或旧事件都不能单独证明当前拒绝。 |
| 验证 | 已有离线场景和集群发布实验 | 在离线快照与受控 API 上比较 760 对单字段删除结果，另比较 448 对创建失败相关变体，增加真实 RBAC 拒绝对照。Ubuntu 和 Windows 从注册表安装同一版本，逐份比对诊断结果。 |

## 原始证据

三份 ZIP 均可匿名下载，保留安装复验工作流的原始字节。

| 证据 | SHA-256 |
|---|---|
| [Linux 安装、诊断和真实 RBAC](https://raw.githubusercontent.com/young9682/moonmedic/50a27af7f11cd3abbeaf1426a7248e83d2bc238d/eval/results/mooncakes-0.1.29-pod-evidence.zip) | `e6ee65027886e10e6fd968a175f790fac85f5e2812f2ff99b47b2a4f86f9b23f` |
| [Windows 安装和诊断](https://raw.githubusercontent.com/young9682/moonmedic/50a27af7f11cd3abbeaf1426a7248e83d2bc238d/eval/results/mooncakes-0.1.29-windows-evidence.zip) | `1aea934a953340a35a071ee3caa947b76e93528b95314703f2f4da2242de8a6c` |
| [kind 滚动发布和恢复](https://raw.githubusercontent.com/young9682/moonmedic/50a27af7f11cd3abbeaf1426a7248e83d2bc238d/eval/results/mooncakes-0.1.29-rollout-evidence.zip) | `58facb6fb1ee36dce459f4914b35126e1ee6b9d7277b473a3fa20750edf10a7f` |

**删除证据的回归检查**。对代次一致、Deployment 过期、RS 过期、两级过期、首次发布、显式零计数下的配额拒绝及列表截断共 7 组输入，枚举四个代次字段的 16 种删除组合。每个入口运行 112 组，比较 224 对只差一个字段的实际输出。两种入口合计比较 448 对代次输入。另对只剩 Failed 或 Succeeded Pod 的 E02 输入分别枚举四项正计数的删除组合，两种入口合计比较 128 对。部分活动副本场景再比较 136 对，包含保留和漏采一个 Pod 时的计数、代次删除，以及删除已过期的 observedGeneration。再对 5 个场景分别保留完整列表或模拟截断，在两个入口比较 20 对目标数删除输入。命名空间占用与归属字段另有 28 对。共 760 次单字段比较均未出现新增零实例结论或恢复精确配额建议。[组合与文件名说明](../eval/README.md)

## 从全新检出验证

在仓库根目录运行，准备 MoonBit（`moonc` ≥ `1.0.0-rc3`）、Bash 和 Python 3。先刷新依赖索引。依赖准备完成后，单测和快照回放无需集群或模型端点。

```bash
moon version --all
python eval/scripts/check-moonc.py
moon update
moon fmt --check
moon check --deny-warn
moon build cmd/main
moon test                                       # 91/91
bash eval/scripts/run-all.sh                     # pass=15 fail=0
python -X utf8 eval/scripts/check-pod-evidence.py # 离线快照和本地 API 检查
python -X utf8 eval/scripts/check-rollout-inputs.py
```

**判断边界**。旧快照缺少代次时可能无法确认真实零实例。请在控制器状态稳定后重新采集。删除检查覆盖上述代次与副本计数组合。身份冲突和组合漏采使用派生快照及本地受控 API，真实 kind 集群验证零 Pod、权限拒绝和发布恢复。代次一致无法证明所有对象同一时刻采集，采集端若同时漏掉对象并提供彼此吻合的旧数据，单次快照仍可能无法发现。列表权限受限时请检查 `findings`，Deployment GET 失败还会返回退出码 `1`。

MoonBit 库调用方可通过 `WorkloadFacts::pod_observation()` 区分 `Zero`、`Positive(n)` 与 `Unknown(n)`。最后一种只说明观察到至少 n 个归属 Pod。CLI 和快照诊断使用 `run_snapshot_workload` 核对配额原始配置。只传规范化事实的 `run_all_workload` 假设配额无作用域，可核对用量下限，无法对照原始配置。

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

手动触发 GitHub Actions 的 `ci` 工作流，在全新目录安装 `moon.mod` 指定的 Mooncakes 版本。15 项场景回放、证据检查、滚动策略检查及 kind 集群实验均使用安装版 CLI。格式、零警告检查、原生构建和单测使用同一提交的源码。

Linux 和 Windows 诊断 ZIP 内的 `registry-install.txt` 记录工具链、安装版本、复验提交和二进制 SHA-256。`offline-checks.txt` 列出 3,566 项结果。Linux 诊断 ZIP 的根目录另保留集群对象、原始 403 响应和 Deployment GET 403 的退出码。

### 新版身份与整份旧列表

用 0.1.28 和 0.1.29 安装版重放相同输入。取 0.1.28 kind 集群的 1/1 和 3/3 恢复快照，换入受阻时的整份 RS 列表。以 3/3 为例，Deployment 报告新版 3，旧列表却显示新版 0、旧版 3。只核对总数无法发现这项冲突。混合时点、删除字段、分页和权限故障均为派生输入，真实集群结果另列。

下表每格统计报告 `quota_exceeded` 的组数。离线与受控 HTTP 分别运行，两个入口的结果相同。每种字段组合覆盖两种规模、两种事件状态（保留、清空）和三种 Pod 列表状态（完整、403、截断）。

| 输入 | 0.1.28 | 0.1.29 |
|---|---:|---:|
| 混入整份旧列表，保留字段 | 0/12 | 0/12 |
| 仅删 Deployment 模板注解 `test-revision` | 8/12 | 0/12 |
| 仅删 `status.updatedReplicas` | 8/12 | 0/12 |
| 同时删除两项 | 8/12 | 0/12 |
| 保留恢复时的 RS 列表，重复以上四种输入 | 0/48 | 0/48 |
| 受阻对照，模板完整 | 12/12 | 12/12 |
| 受阻对照，删去模板注解 | 12/12 | 0/12 |

最后一行显示了保守判定的代价。发布当时确实受阻，但旧副本仍满足目标，又无法唯一识别新版，工具只保留拒绝原文并提示证据不足。模板完整时，显式新版数须与匹配 RS 的活动数一致。若活动总数已覆盖目标但新版计数缺失，只有 `unavailableReplicas > 0` 时才继续核验创建失败。这能保留旧副本仍在提供服务、新版却无法创建的受阻诊断。

在 Linux 或 Windows 归档中对照 `offline/offline-rollmix-3-mixed-events-denied-base` 和同前缀的 `-annotation`、`-updated`、`-both`。对应 HTTP 输入和输出在 `controlled-api/api-rollmix-*`。旧版结果可用 0.1.28 安装版重放相同快照核对。[组合构造与断言](../eval/README.md#新版身份与整份旧列表)

### 创建失败与证据缺失

以下保留 0.1.27 与 0.1.28 的历史对照。两个安装版使用相同的受控 API 输入。取 0.1.27 kind 的 1/1、3/3 恢复快照，换入同 UID 的受阻 RS 或仅换入旧状态，分别保留和清空事件，共 8 组。另用恢复后仅残留失败条件、活动副本已足量和确有创建缺口的输入作对照。下表统计出现 `quota_exceeded` 的组数。403 和截断是本地模拟，不能当作新的集群故障样本。

| 输入 | 0.1.27 | 0.1.28 |
|---|---:|---:|
| 混合时点，Pod 列表完整 | 0/8 | 0/8 |
| 同一组，Pod LIST 403 | 6/8 | 0/8 |
| 同一组，Pod 列表截断 | 6/8 | 0/8 |
| 恢复后只放回失败条件，再删去首个归属 Pod 的 `Ready.status` | 4/4 | 0/4 |
| 活动数 2/2，仅 1 个就绪，另一个 Running 或 Pending | 4/4 | 0/4 |
| 控制器能证实创建缺口，完整、403、截断分别检查 | 各 6/6 | 各 6/6 |

每个入口用 28 组基准各比较 8 个变体，另测 4 组缺计数的 R01–R04。检查删减证据后是否新增根因或创建失败、活动副本是否已足量、两级控制器是否一致、完成发布是否仍被归为当前拒绝。可在 `controlled-api/` 对照 `api-mono-1-object-none-base`、`-denied` 与 `-page`。离线入口见 `offline/offline-mono-*`。[组合与断言](../eval/README.md#创建失败与证据缺失)

这些检查只能发现输入中可见的冲突。多个来源若同时过期且彼此一致，单次快照无法还原实时状态。

### 控制器失败条件对照

以下为此前 0.1.26 与 0.1.27 安装版的离线对照。0.1.29 在两个入口各保留 148 组回归，文件前缀为 `offline-guard-` 和 `api-guard-`。[四条不变量及输入构造](../eval/README.md#控制器失败条件的时效)

| 输入 | 0.1.26 | 0.1.27 |
|---|---|---|
| `offline-guard-mixed-1-object-none`，1/1 恢复后换入同 UID 旧 RS，清空事件 | 配额根因 0.98 | 已有就绪 Pod，旧 RS 却报 0，保留冲突证据和满额提示 |
| `offline-guard-mixed-3-status-none`，3/3 仅换入旧状态，代次 3 对 1 | 提示状态过期，仍给出配额根因 0.85 | 仅提示证据不足 |
| `offline-guard-old-1-webfull-first-none`，1/2、配额 2/2，当前 Webhook 拒绝，旧 RS 目标 0 | 配额根因 0.98，建议 `hard ≥3` | 保留有效创建失败、容量提醒与旧条件原文，无配额根因和扩容建议 |
| `offline-guard-old-1-quota-last-none`，当前 RS 确认配额拒绝 | 同时报告配额和旧 LimitRange 根因 | 当前配额根因和 `hard ≥3` 建议保留 |

混合时点输入来自 0.1.26 kind 归档，属于派生反例。替换整个 RS 或只替换状态，分别保留或移除事件，两种规模共 8 组，配额根因误报从 8 组降到 0 组。另有 4 组删除失败条件的对照。旧 RS 矩阵中，18 个基准各配 4 个变体，比较当前根因的规则、置信度和详情，受干扰的结果由 54/72 降到 0/72。0.1.29 在两个入口还检查创建失败机制和配额建议。

### 副本缺口与旧事件

从 E02 派生 60 个输入，在历次安装复验中逐份重放。每种副本数与当前条件下，以不含旧事件的结果为基准，分别加入一条旧事件、加入两条旧事件及反向排列。离线入口共 45 对比较，0.1.25 中有 28 对的当前根因或详情发生变化，0.1.26 至 0.1.29 均为 0 对。0.1.29 还会单独检查足量就绪与残留失败条件的冲突。受控 API 也通过 45 对检查。[组合说明](../eval/README.md#副本缺口与当前拒绝)

| 1/2 副本时的离线输入 | 0.1.25 安装版 | 0.1.29 安装版 |
|---|---|---|
| `offline-cause-1-webhook-old`，配额 1/4，当前 Webhook 拒绝 | 旧配额事件产生置信度 0.85 的配额根因 | 保留当前创建失败，旧拒绝时效未判定 |
| `offline-cause-1-limit-old`，当前 LimitRange 拒绝 | 同时报配额和 LimitRange 根因 | 仅保留 LimitRange 根因 |
| `offline-cause-1-full-old`，配额 2/2，无当前失败条件 | 建议 `hard ≥3` | 仅提示满额和缺证，不建议扩容 |
| `offline-cause-1-quota-old`，配额 2/2，当前条件明确拒绝 | 建议 `hard ≥3` | 仍建议 `hard ≥3` |

将文件名中的 `-1-` 换为 `-0-` 或 `-2-` 可查看其他副本数。换用 `api-` 前缀可核对受控 HTTP 响应。这些组合是派生输入，真实集群实验另列。

### 恢复与缺证

0.1.29 在两个入口各回放 48 组 0.1.24 kind 快照和派生输入，检查 JSON 与 Markdown。[回归说明](../eval/README.md#发布恢复与历史拒绝)

| 输入 | 0.1.24 安装版 | 0.1.29 安装版 |
|---|---|---|
| `offline-recovery-3-unknown`，3/3，删除更新数 | 提示替换完成，同时报配额根因 0.85 | 仍提示模型目标已达到。拒绝时效未判定，无当前根因 |
| `offline-recovery-1-unknown`，1/1，删除更新数 | 提示替换完成，同时报配额根因 0.98 | 记录证据不足和 5/5 满额，无当前根因 |
| `pods-unavailable` 或 `replicasets-truncated`，两种规模 | 报证据不足，仍报配额根因 | 同时列出采集缺口和可绑定的拒绝记录，无当前配额根因 |
| `changed-cause`，当前 RS 报其他校验失败 | 仍给出配额根因 | 足量就绪与失败条件冲突，保留原文，不归因当前创建失败或配额拒绝 |

将 `offline-` 换为 `api-` 可复查受控 API。三个检查分别要求删字段不能新增根因、已达替换目标时旧事件不能单独证明阻塞、恢复后列表拒绝或截断不能把旧事件提升为当前拒绝。RS LIST 403 时无法绑定事件。足量就绪时残留的失败条件（`conflict`）降级。只提高未来配额（`plan`）时，仍有独立证据的当前失败会保留。不同创建请求可有不同的证据强度，`blocked` 可同时包含已核实的当前根因和其他时效未判定的记录。

本次安装版还在新建的 kind 集群重做两次发布。滚动发布 ZIP 中的 `final-diagnosis.json` 与 `fixed-quota-final-diagnosis.json` 分别对应 3/3 和 1/1。两份报告均保留历史事件，均无 `root_cause` 或 `mechanism` 项。

### 事件身份和状态删除对照

每个入口有 18 个事件变体、512 组状态删除、一个两副本完整对照和一个独立 Pod 对照。以下使用离线文件名，将 `offline-` 换为 `api-` 可检查另一入口。[输入构造与字段顺序](../eval/README.md#事件身份与状态删除回归)

| 离线输入 | 0.1.22 已记录的行为 | 0.1.29 安装版 |
|---|---|---|
| `offline-eventuid-r05-missing` | 旧事件丢失 UID 后报告配额拒绝，建议 `hard ≥11` | 保留普通校验失败原文和缺证提示，不认定当前失败，不给出上限建议 |
| `offline-eventuid-e03-missing` | 旧事件丢失 UID 后报告 `limitrange_reject` | 报告身份缺证，不归因 LimitRange |

两组派生输入都移除了原有的控制器拒绝条件，以隔离事件影响。R05 补入可核实的零副本计数与同名满额配额。对比 `current` 与 `condition` 变体，前者只有 UID 匹配，不能据此归因，后者有当前 RS 条件独立佐证拒绝。ZIP 保存 0.1.29 的输入与输出，可用不同版本重放相同的 `.snapshot.json` 文件。

`offline-two-ready-control` 是由 E02 派生的完整对照。`offline-readygrid-000000000` 只漏采 Pod，`offline-readygrid-111111111` 还删除九项状态，两级代次保留。另查 `offline-standalone-terminal` 可复核独立 Pod 的保守降级。上述变体均由脚本构造，真实集群另测零实例、权限和发布恢复。

**控制器归属对照**。离线快照和受控 API 各 73 组。以下是构造的漏采与引用变体，真实集群的权限对照另列。将 `offline-` 换成 `api-` 可核对另一入口。

- `offline-manager-complete` 中，目标有 2 个就绪副本，外部 RS 另有一条指向目标的普通引用，诊断无异常。`offline-manager-lost-first` 和 `offline-manager-lost-last` 中，漏采目标 RS、Pod 和 Deployment 计数，外部 RS 报告 0。无论普通引用在前还是在后，均报告 `insufficient_evidence`，不报零实例。再删除外部管理引用（`offline-manager-lost-lost`），结论保持不变。
- `offline-manager-empty-rs-base` 有完整的零实例佐证。将管理标记改为 `false`（`ordinary`）、省略（`legacy`）或增加第二个管理控制器（`double-first`），均暂停判零和精确配额建议。
- `offline-manager-roll-pod-first` 仍能判定发布受阻。丢失管理标记（`offline-manager-roll-pod-lost-flag`）后，工具报告证据不足，停止路径推演。

**命名空间对照**。查看 `offline-occupancy-job-00`、`01`、`10`、`11`，后两位分别表示原始输入、删除命名空间、删除阶段和同时删除。将 `job` 换成 `zero` 可核对 E04。再看 `offline-identity-zero-replicaset-namespace`，确认跨命名空间的 RS 不能佐证零实例。受控 API 文件名前缀为 `api-`。

**配额用量对照**。先看 `offline-nsquota-job` 和 `offline-nsquota-current`，核对用量下限与副本差额。再对比 `offline-nsquota-zero-valid`、`offline-nsquota-zero-low`、`offline-nsquota-zero-foreign`，确认配额矛盾不改变目标零实例。将 `offline-` 换为 `api-` 查看受控 API 的原始响应与诊断。

在 `offline/` 中对比 `offline-target-floor-full` 和 `offline-target-floor-full-missing`，后者只少了目标数。对比 `offline-usage-valid-full`、`offline-usage-low-full`、`offline-usage-drift-full` 和 `offline-usage-both-full`，分别核对正常、用量过低、上限不同步、两者同时冲突。每组保留输入、JSON 和 Markdown。将前缀换成 `api-` 可查看 `controlled-api/` 中的对应结果。

先核对 `snapshot-errors.json` 中的五种错误及退出码。对比 `offline-identity-foreign`、`offline-identity-name`、`offline-identity-recreated`，再看 `offline-terminal-failed-e02-lost-counts-0000` 和 `1111`。后两组分别保留和删除四项正计数，均不应出现精确上限。将前缀换成 `api-` 可核对同输入的 HTTP 结果。

对比 `offline-identity-replaced` 与 `offline-identity-replaced-absent`，检查删掉异 UID 的归属名后是否仍拒绝归因。再看 `offline-deficit-complete-0000`、`offline-deficit-lost-0000`、`offline-deficit-lost-0101`、`offline-deficit-lost-1111`。这组输入已去掉辅助计数，依次为两个活动 Pod、漏采一个、再删除两级总数、再删除两级已观察代次。只有第一组支持精确上限。

比较 `offline-erase-current-0000`、`offline-erase-current-0010`、`offline-erase-current-0011`。依次为代次齐全、删除 Deployment 的 observedGeneration、再删除 generation。检查结果应为判零、证据不足、证据不足。换成 `1100`、`1111`，核对仅 RS 和两级代次全缺的情况。受控 API 用相同后缀。

比较 `offline-deleting-present-both`、`offline-deleting-confirmed-both` 与 `offline-deleting-lost-both`。只有计数完整且当前 RS 报告配额拒绝的第二组建议 `hard ≥2`。比较 `offline-reject-0-11` 与 `offline-reject-1-11`，核对首次发布中拒绝相同但总数证据不同的结果。

- `offline/` 保存 1,763 组快照及 JSON、Markdown 输出。对照 `offline-terminal-failed-e02-complete`、`offline-terminal-failed-e02-lost`、`offline-terminal-failed-e02-truncated`，分别检查完整、漏采和截断。将 `failed` 改为 `succeeded` 可查另一组终态对照。
- `controlled-api/` 保存 1,738 组本地 API 响应及双格式输出。将上述文件名前缀 `offline-` 换为 `api-` 即可对照。另看 `api-remaining-pods` 和 `api-remaining-replicasets`。

[0.1.29 发布源码与复验脚本](https://github.com/young9682/moonmedic/commit/e41d08f9251cce782ca14d1bf135cde5557ef377) · [组合回归](../eval/scripts/check-pod-evidence.py) · [集群复验](../eval/scripts/pod-evidence-kind.sh)

列表续页与 1,000 条上限由本地受控 API 响应验证。短页和空页只要有续页标记就属于截断，刚好 1,000 条且没有续页标记的完整响应可正常计数。部署与列表分次读取，计数矛盾时输出观测差异并提示重新采集。

GitHub Actions 在 Kubernetes v1.33.1 kind 集群中复现满额受阻。两个配额上限均为 4 时，只把第一份提高到 5，服务端仍拒绝创建。两份上限都为 5 后，观测到新版 3/3、旧版退出。另一项单副本试验把两个上限保持在 5，只将 `maxUnavailable` 调到 1，观测到新版 1/1、旧版退出。[kind 脚本](../eval/scripts/rollout-kind.sh) · [安装版实测](https://github.com/young9682/moonmedic/actions/runs/52259020447)。

三副本、固定 4/4 的先退旧方案是演示中的模型回放。此前的三副本现场试验在 540 秒观察结束时为新版 2/3、旧版为 0。上面的 1/1 对应另一项单副本试验。[三副本观测记录](../eval/results/rollout-kind-v1.33.1.json)

路径分析要求唯一匹配当前模板的 ReplicaSet、最多一个尚未清空的旧 ReplicaSet、健康的旧版活动副本，以及可核对的无作用域 Pod 数量配额。证据不足或搜索超限时会报告未判定。CPU、内存和带作用域的配额仍在模型范围之外。[支持范围与回归](../eval/README.md#指标口径)

作者：young86
