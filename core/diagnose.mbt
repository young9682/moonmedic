///|
/// Pure diagnostic result: the rendered diagnosis plus the fact set the LLM
/// narrator may use. Keeping facts here lets the narrator stay optional while
/// the deterministic path remains the source of truth.
pub(all) struct SnapshotDiagnosis {
  diagnosis : @rules.Diagnosis
  pod_facts : @rules.PodFacts?
  workload_facts : @rules.WorkloadFacts?
}

///|
/// Diagnose one snapshot. This is the whole offline core: no kubemoon, no
/// LLM, no network. The caller decides how the snapshot was obtained.
pub fn diagnose(snapshot : @snapshot.ClusterSnapshot) -> SnapshotDiagnosis {
  if snapshot.target_kind == "Deployment" {
    diagnose_workload(snapshot, parse_quotas(snapshot.quotas))
  } else if snapshot.target_kind == "Pod" {
    diagnose_pod(snapshot)
  } else {
    let notes = clone_notes(snapshot.notes)
    notes.push(
      "不支持的目标类型: \{snapshot.target_kind}(当前支持 Pod / Deployment)",
    )
    {
      diagnosis: {
        ns: snapshot.ns,
        target: snapshot.target_name,
        target_kind: snapshot.target_kind,
        phase: "Unknown",
        findings: [],
        notes,
        summary: None,
      },
      pod_facts: None,
      workload_facts: None,
    }
  }
}

///|
/// A GET and subsequent LISTs are separate reads. Do not bind one
/// incarnation's conditions, quota or events to a different target.
fn identity_conflict(
  snapshot : @snapshot.ClusterSnapshot,
  deployment : Json,
) -> (String, String)? {
  let meta = field(deployment, "metadata")
  let name = field(meta, "name")
  if name != Json::string(snapshot.target_name) {
    return Some(("metadata.name", name.stringify()))
  }
  // Legacy snapshots may omit the namespace on individual objects.
  let ns = field(meta, "namespace")
  if snapshot.ns.trim().is_empty() ||
    namespace_conflict(deployment, snapshot.ns) {
    return Some(("metadata.namespace", ns.stringify()))
  }
  guard @rules.object_uid(deployment) is Some(uid) else { return None }
  let owned : Map[String, Bool] = Map([])
  for rs in snapshot.replicasets {
    let rs_meta = field(rs, "metadata")
    // Preserve identity-conflict reporting even when the selected
    // controller lost its kind. Such a reference never proves membership.
    let reference = match @rules.controller_owner(rs) {
      Managed(ref_) | MissingControllerKind(ref_) => ref_
      _ => continue
    }
    guard field(reference, "uid") is String(owner) && @rules.valid_uid(owner) else {
      continue
    }
    let owner_name = field(reference, "name")
    let kind = field(reference, "kind")
    let same_name = owner_name == Json::string(snapshot.target_name)
    let same_uid = owner == uid
    if same_uid {
      let rs_ns = field(rs_meta, "namespace")
      if namespace_conflict(rs, snapshot.ns) {
        return Some(("ReplicaSet.metadata.namespace", rs_ns.stringify()))
      }
      if @rules.object_uid(rs) is Some(id) {
        owned[id] = true
      }
    }
    let deployment_ref = match kind {
      String(value) => value.trim().is_empty() || value == "Deployment"
      _ => true
    }
    // A different UID could be a new incarnation of this target.
    // Only a known, different name rules that out. A matching UID
    // remains usable in legacy snapshots that omit the owner name.
    let known_name = owner_name is String(value) && !value.trim().is_empty()
    if deployment_ref && !same_uid && !known_name {
      let rs_name = field(rs_meta, "name").stringify()
      return Some(
        (
          "ReplicaSet.metadata.ownerReferences.name",
          "RS \{rs_name} 归属名称缺失或无效，UID=\{owner}，无法排除同名 Deployment 重建（目标 UID=\{uid}）",
        ),
      )
    }
    if (deployment_ref && same_name && !same_uid) ||
      (
        same_uid &&
        (!deployment_ref || (owner_name != Json::null() && !same_name))
      ) {
      let rs_name = field(rs_meta, "name").stringify()
      return Some(
        (
          "ReplicaSet.metadata.ownerReferences",
          "RS \{rs_name} → \{owner_name.stringify()} UID=\{owner}，Deployment UID=\{uid}",
        ),
      )
    }
  }
  for pod in snapshot.pods {
    if namespace_membership(pod, snapshot.ns) is Elsewhere &&
      @rules.controller_uid(pod, "ReplicaSet") is Some(id) &&
      owned.contains(id) {
      return Some(
        (
          "Pod.metadata.namespace",
          field(field(pod, "metadata"), "namespace").stringify(),
        ),
      )
    }
  }
  None
}

///|
/// Workload path: walk Deployment -> ReplicaSet -> Pod count, then run the
/// admission/runtime workload rules over the facts.
fn diagnose_workload(
  snapshot : @snapshot.ClusterSnapshot,
  quotas : Array[@rules.QuotaFact],
) -> SnapshotDiagnosis {
  if snapshot.deployment is Some(dep) &&
    identity_conflict(snapshot, dep) is Some((path, observed)) {
    let reason = "目标身份冲突：请求 \{snapshot.ns}/\{snapshot.target_name}，\{path} = \{observed}"
    return {
      diagnosis: {
        ns: snapshot.ns,
        target: snapshot.target_name,
        target_kind: "Deployment",
        phase: "Unknown",
        findings: [
          {
            rule_id: "insufficient_evidence",
            title: "目标身份冲突，无法确认 Deployment",
            detail: "请核对目标名称、命名空间和 UID，在控制器稳定后重新采集。",
            confidence: 0.2,
            evidence: [reason],
            evidence_refs: [
              {
                source: "snapshot",
                resource_kind: "Deployment",
                object_name: snapshot.target_name,
                field_path: path,
                observed_value: observed,
                observed_at: None,
                resource_version: None,
              },
            ],
          },
        ],
        notes: clone_notes(snapshot.notes),
        summary: None,
      },
      pod_facts: None,
      workload_facts: None,
    }
  }
  let deployment_uid = match snapshot.deployment {
    Some(raw) => @rules.object_uid(raw)
    None => None
  }
  // Scope the ReplicaSet list to the target Deployment before counting Pods:
  // namespace-wide lists would let a foreign workload's Pods pad the target's
  // count and mask the "Pod was never created" symptom.
  let (scoped_replicasets, scoped_by_uid) = owned_replicasets(
    snapshot.replicasets,
    deployment_uid,
  )
  let event_gaps : Array[@rules.Evidence] = []
  let scoped_events = events_for_workload(
    snapshot,
    event_gaps,
    deployment_uid,
    if scoped_by_uid {
      scoped_replicasets
    } else {
      []
    },
  )
  let confirmed : Map[String, @rules.ReplicaObservation] = Map([])
  let terminating_by_rs : Map[String, Int32] = Map([])
  let namespace_gaps : Array[@rules.Evidence] = []
  let (
    pod_count,
    non_terminal_pod_count,
    namespace_minimum,
    observations_by_rs,
    ownership_gaps,
  ) = count_owned_pods(
    scoped_replicasets,
    snapshot.pods,
    snapshot.ns,
    namespace_gaps,
    terminating_by_rs,
    confirmed,
  )
  check_owner_chains(snapshot.replicasets, snapshot.pods, ownership_gaps)
  // Missing namespace evidence on a target RS remains a gap even if
  // the Deployment namespace was omitted in the same legacy snapshot.
  if scoped_replicasets
    .iter()
    .any(fn(rs) { namespace_membership(rs, snapshot.ns) is Unspecified }) {
    ownership_gaps.push(
      "归属 ReplicaSet metadata.namespace 缺失，无法佐证副本数",
    )
  }
  let deployment_status_known = snapshot.deployment is Some(raw) &&
    has_replica_counts(raw, "updatedReplicas")
  let rs_status_known = !scoped_replicasets.is_empty() &&
    scoped_replicasets
    .iter()
    .all(fn(rs) { has_replica_counts(rs, "fullyLabeledReplicas") })
  for
    (label, objects, status_known) in [
      ("ReplicaSet", snapshot.replicasets, deployment_status_known),
      ("Pod", snapshot.pods, deployment_status_known || rs_status_known),
    ] {
    let mut ambiguous = false
    let mut invalid_uid = false
    let mut unowned = false
    for obj in objects {
      match @rules.controller_owner(obj) {
        UncertainController | MissingControllerKind(_) => ambiguous = true
        InvalidOwnerUid => invalid_uid = true
        NoReferences => unowned = true
        Managed(_) => ()
      }
    }
    if ambiguous {
      ownership_gaps.push(
        "\{label} 列表存在无法确认唯一管理控制器的 ownerReferences，需恰好一个有效的 controller=true",
      )
    }
    if invalid_uid {
      ownership_gaps.push(
        "\{label} 列表有对象的归属 UID 缺失或无效",
      )
    }
    // A zero controller count cannot rule out a broken ownership chain.
    if (!status_known || pod_count == 0) && unowned {
      let reason = if status_known {
        "未匹配到归属 Pod，无法排除归属信息缺失"
      } else {
        "控制器副本计数不可用"
      }
      ownership_gaps.push(
        "\{label} 列表有对象缺少 ownerReferences，且\{reason}（归属字段省略或为空数组）",
      )
    }
  }
  let facts = match snapshot.deployment {
    Some(raw) =>
      @rules.WorkloadFacts::from_deployment(
        raw,
        scoped_replicasets,
        events=scoped_events,
        quotas~,
        pod_count~,
        non_terminal_pod_count~,
        observations_by_rs~,
        terminating_by_rs~,
        ownership_gaps~,
        replicasets_status=snapshot.replicasets_status,
        pods_status=snapshot.pods_status,
        quotas_status=snapshot.quotas_status,
        events_status=snapshot.events_status,
      )
    None => {
      let unavailable = @rules.WorkloadFacts::empty(
        ns=snapshot.ns,
        kind="Deployment",
        name=snapshot.target_name,
        events=scoped_events,
        quotas~,
        replicasets_status=snapshot.replicasets_status,
        pods_status=snapshot.pods_status,
        quotas_status=snapshot.quotas_status,
        events_status=snapshot.events_status,
      )
      for reason in ownership_gaps {
        unavailable.pod_count_gaps.push(reason)
      }
      unavailable
    }
  }
  let (facts, rejection) = scope_rejections(
    snapshot, facts, scoped_replicasets, observations_by_rs, confirmed,
  )
  let findings = @rules.run_snapshot_workload(
    // The request namespace also covers legacy Deployment metadata omissions.
    { ..facts, ns: snapshot.ns, },
    snapshot.quotas,
    namespace_minimum~,
    namespace_gaps~,
    event_gaps~,
  )
  if rejection is Some(record) {
    // Preserve the collection gaps and the event evidence under one rule ID.
    if findings.search_by(fn(f) { f.rule_id == record.rule_id }) is Some(i) {
      let prior = findings[i]
      findings[i] = {
        ..prior,
        evidence: prior.evidence + record.evidence,
        evidence_refs: prior.evidence_refs + record.evidence_refs,
      }
    } else {
      findings.push(record)
    }
  }
  let notes = clone_notes(snapshot.notes)
  if scoped_by_uid &&
    scoped_replicasets.length() >= 2 &&
    snapshot.deployment is Some(dep) {
    if !(facts.pod_observation() is Unknown(_)) {
      match rollout_finding(snapshot, dep, scoped_replicasets) {
        Ok(finding) => findings.push(finding)
        Err(reason) => notes.push("滚动发布路径未判定：" + reason)
      }
    } else {
      notes.push(
        "滚动发布路径未判定：归属 Pod 计数证据不完整",
      )
    }
  }
  if snapshot.deployment is None {
    notes.push(
      "未读取到 Deployment 对象,结论仅基于事件与配额证据",
    )
  }
  if scoped_by_uid is false && snapshot.deployment is Some(_) {
    notes.push("Deployment 缺少 UID，无法按归属过滤 ReplicaSet")
  }
  if facts.replicasets.length() == 0 &&
    scoped_by_uid &&
    snapshot.replicasets_status.is_usable() {
    notes.push(
      "未发现归属该 Deployment 的 ReplicaSet,无法确认控制器是否尝试创建 Pod",
    )
  }
  {
    diagnosis: {
      ns: snapshot.ns,
      target: snapshot.target_name,
      target_kind: "Deployment",
      phase: "Deployment",
      findings,
      notes,
      summary: None,
    },
    pod_facts: None,
    workload_facts: Some(facts),
  }
}

///|
/// Pod path: runtime facts from the Pod object + events + logs.
fn diagnose_pod(snapshot : @snapshot.ClusterSnapshot) -> SnapshotDiagnosis {
  let uid = match snapshot.pod {
    Some(raw) => @rules.object_uid(raw)
    None => None
  }
  let scoped_events = @rules.events_from_items(
    snapshot.events.filter(fn(raw) {
      @rules.event_matches_object(
        raw,
        ns=snapshot.ns,
        kind="Pod",
        name=snapshot.target_name,
        uid?,
      )
    }),
  )
  let facts = match snapshot.pod {
    Some(raw) =>
      @rules.PodFacts::from_pod(raw, events=scoped_events, logs?=snapshot.logs)
    None => @rules.PodFacts::empty(events=scoped_events, logs?=snapshot.logs)
  }
  let findings = @rules.run_all(facts)
  let notes = clone_notes(snapshot.notes)
  if snapshot.pod is None {
    notes.push(
      "Pod 对象不可用(不存在或读取失败),运行时状态与日志证据缺失;若目标是工作负载请使用 --deployment",
    )
  }
  {
    diagnosis: {
      ns: snapshot.ns,
      target: snapshot.target_name,
      target_kind: "Pod",
      phase: facts.phase,
      findings,
      notes,
      summary: None,
    },
    pod_facts: Some(facts),
    workload_facts: None,
  }
}

///|
/// Parse ResourceQuota objects, skipping malformed entries.
fn parse_quotas(items : Array[Json]) -> Array[@rules.QuotaFact] {
  let out : Array[@rules.QuotaFact] = []
  for item in items {
    match @rules.QuotaFact::from_json(item) {
      Some(quota) => out.push(quota)
      None => ()
    }
  }
  out
}

///|
/// Keep only ReplicaSets owned by the target Deployment (ownerReference UID
/// match). When the Deployment UID is unavailable, scoping is impossible:
/// no ReplicaSet can be attributed to the target.
fn owned_replicasets(
  replicasets : Array[Json],
  deployment_uid : String?,
) -> (Array[Json], Bool) {
  match deployment_uid {
    Some(uid) => {
      let owned = []
      for rs in replicasets {
        if @rules.controller_uid(rs, "Deployment") == Some(uid) {
          owned.push(rs)
        }
      }
      (owned, true)
    }
    None => ([], false)
  }
}

///|
fn has_replica_counts(raw : Json, extra : String) -> Bool {
  let status = field(raw, "status")
  for key in ["replicas", "readyReplicas", "availableReplicas", extra] {
    if field(status, key) is Number(value, ..) &&
      value >= 0.0 &&
      value <= 2147483647.0 &&
      value.to_int().to_double() == value {
      return true
    }
  }
  false
}

///|
/// A namespace-wide Pod list may include other controllers. A known foreign
/// RS is harmless. A missing RS breaks the chain, even when every UID exists
/// on the Pod. Labels alone must never establish ownership.
fn check_owner_chains(
  sets : Array[Json],
  pods : Array[Json],
  gaps : Array[String],
) -> Unit {
  let seen : Map[String, Json] = Map([])
  for rs in sets {
    guard @rules.object_uid(rs) is Some(uid) else { continue }
    if seen.contains(uid) {
      gaps.push("ReplicaSet 列表存在重复 UID \{uid}")
      return
    }
    seen[uid] = field(field(rs, "metadata"), "name")
  }
  for pod in pods {
    guard @rules.controller_owner(pod) is Managed(owner) &&
      field(owner, "uid") is String(uid) else {
      continue
    }
    let is_rs = field(owner, "kind") == Json::string("ReplicaSet")
    if seen.get(uid) is Some(name) {
      let owner_name = field(owner, "name")
      if !is_rs ||
        (
          owner_name != Json::null() &&
          name != Json::null() &&
          owner_name != name
        ) {
        gaps.push(
          "Pod 管理控制器的 kind 或 name 与 ReplicaSet UID \{uid} 冲突",
        )
        return
      }
    } else if is_rs {
      gaps.push(
        "Pod 归属断链：列表中找不到 ownerReferences 指向的 ReplicaSet UID \{uid}",
      )
      return
    }
  }
}

///|
/// A missing Ready condition in a legacy snapshot does not imply False.
fn observe_replica(
  previous : @rules.ReplicaObservation,
  status : Json,
) -> @rules.ReplicaObservation {
  let active = previous.active + 1
  let ready = previous.ready
  let unknown = previous.unknown
  if field(status, "conditions") is Array(conditions) {
    for condition in conditions {
      if field(condition, "type") == Json::string("Ready") {
        match field(condition, "status") {
          String("True") => return { active, ready: ready + 1, unknown, }
          String("False") | String("Unknown") =>
            return { active, ready, unknown, }
          _ => break
        }
      }
    }
  }
  { active, ready, unknown: unknown + 1, }
}

///|
/// Count all owned Pod objects for the zero-Pod rule and non-terminal Pods
/// for estimates based on the Kubernetes `pods` quota. Only records with a
/// unique UID establish an observed minimum. Other records degrade the count.
fn count_owned_pods(
  replicasets : Array[Json],
  pods : Array[Json],
  ns : String,
  namespace_gaps : Array[@rules.Evidence],
  terminating_by_rs : Map[String, Int32],
  confirmed : Map[String, @rules.ReplicaObservation],
) -> (
  Int32,
  Int32,
  Int32,
  Map[String, @rules.ReplicaObservation],
  Array[String],
) {
  let observations : Map[String, @rules.ReplicaObservation] = Map([])
  for raw in replicasets {
    match @rules.object_uid(raw) {
      Some(uid) => {
        observations[uid] = { active: 0, ready: 0, unknown: 0, }
        confirmed[uid] = observations[uid]
      }
      _ => ()
    }
  }
  let occurrences : Map[String, Int32] = Map([])
  let gaps : Array[String] = []
  let mut missing_uid_count = 0
  for pod in pods {
    guard @rules.object_uid(pod) is Some(uid) else {
      missing_uid_count = missing_uid_count + 1
      continue
    }
    let count = occurrences.get(uid).unwrap_or(0) + 1
    occurrences[uid] = count
    if count == 2 {
      gaps.push("Pod 列表存在重复 UID \{uid}")
    }
  }
  if missing_uid_count > 0 {
    gaps.push(
      "Pod 列表有 \{missing_uid_count} 条记录的 metadata.uid 缺失或无效，无法可靠去重",
    )
  }
  let mut count = 0
  let mut non_terminal_count = 0
  let mut namespace_minimum = 0
  let mut unknown_phase = 0
  for pod in pods {
    guard @rules.object_uid(pod) is Some(uid) &&
      occurrences.get(uid).unwrap_or(0) == 1 else {
      continue
    }
    // Quota covers other controllers too. Keep this lower bound separate
    // from the target count used to compute the replica deficit.
    let status = field(pod, "status")
    match pod_occupancy(pod, ns) {
      Occupied => namespace_minimum += 1
      Excluded => ()
      Uncertain(path, value) => {
        let name = match field(field(pod, "metadata"), "name") {
          String(name) => name
          _ => uid
        }
        namespace_gaps.push({
          source: "snapshot",
          resource_kind: "Pod",
          object_name: name,
          field_path: path,
          observed_value: value.stringify(),
          observed_at: None,
          resource_version: None,
        })
      }
    }
    guard @rules.controller_uid(pod, "ReplicaSet") is Some(uid) &&
      observations.contains(uid) else {
      continue
    }
    count += 1
    match field(status, "phase") {
      String("Failed") | String("Succeeded") => continue
      String("Running") | String("Pending") => non_terminal_count += 1
      _ =>
        // Still an owned object. Allow it in the activity ceiling below,
        // but never rely on it for an exact quota or rollout calculation.
        unknown_phase += 1
    }
    match field(field(pod, "metadata"), "deletionTimestamp") {
      Null => {
        observations[uid] = observe_replica(observations[uid], status)
        // The readiness ceiling includes unknown phases. Only confirmed
        // non-terminal Pods can contradict an explicit controller count.
        match field(status, "phase") {
          String("Pending") | String("Running") =>
            confirmed[uid] = observe_replica(confirmed[uid], status)
          _ => ()
        }
      }
      String(ts) if !ts.is_empty() =>
        // Terminal Pods were excluded above. Unknown phases cannot
        // corroborate a terminating count, even with a timestamp.
        match field(status, "phase") {
          String("Pending") | String("Running") =>
            terminating_by_rs[uid] = terminating_by_rs.get(uid).unwrap_or(0) + 1
          _ => ()
        }
      _ => gaps.push("归属 Pod 的 metadata.deletionTimestamp 无效")
    }
  }
  if unknown_phase > 0 {
    gaps.push(
      "\{unknown_phase} 个归属 Pod 的 status.phase 缺失、未知或无效，无法确认非终态 Pod 数",
    )
  }
  (count, non_terminal_count, namespace_minimum, observations, gaps)
}

///|
/// Qualify the Deployment and owned ReplicaSet names with their current
/// identity so retained events for a deleted namesake cannot drive diagnosis.
fn events_for_workload(
  snapshot : @snapshot.ClusterSnapshot,
  gaps : Array[@rules.Evidence],
  deployment_uid : String?,
  owned : Array[Json],
) -> Array[@rules.EventFact] {
  let targets : Map[(String, String), String?] = Map([])
  targets[("Deployment", snapshot.target_name)] = deployment_uid
  for raw in owned {
    if raw is Object(fields) &&
      fields.get("metadata") is Some(Object(meta)) &&
      meta.get("name") is Some(String(name)) {
      let key = ("ReplicaSet", name)
      targets[key] = if targets.contains(key) {
        None
      } else {
        @rules.object_uid(raw)
      }
    }
  }
  let out : Array[@rules.EventFact] = []
  for raw in snapshot.events {
    guard @rules.EventFact::from_json(raw) is Some(event) &&
      targets.get((event.kind, event.name)) is Some(uid) else {
      continue
    }
    match
      @rules.event_identity(
        raw,
        ns=snapshot.ns,
        kind=event.kind,
        name=event.name,
        uid?,
      ) {
      CurrentObject => out.push(event)
      OtherObject => ()
      UnverifiedUid =>
        if event.is_failed_create() {
          gaps.push({
            source: "events",
            resource_kind: event.kind,
            object_name: event.name,
            field_path: "involvedObject.uid",
            observed_value: field(field(raw, "involvedObject"), "uid").stringify(),
            observed_at: event.last_seen,
            resource_version: None,
          })
        }
    }
  }
  out
}

///|
/// Copy notes so the caller's snapshot is not mutated by diagnosis.
fn clone_notes(notes : Array[String]) -> Array[String] {
  let out : Array[String] = []
  for note in notes {
    out.push(note)
  }
  out
}
