///|
/// A future path (or enough available old Pods) does not establish recovery.
/// Prove the current revision is serving the entire target independently of
/// quota visibility, which is only needed for predicting the next admission.
fn recovered_rejection(
  snapshot : @snapshot.ClusterSnapshot,
  facts : @rules.WorkloadFacts,
  sets : Array[Json],
  observed : Map[String, @rules.ReplicaObservation],
) -> @rules.Finding? {
  let failures = facts.events.filter(fn(e) { e.is_failed_create() })
  let n = facts.desired
  guard !failures.is_empty() &&
    n > 0 &&
    facts.pod_observation() is Positive(_) &&
    facts.non_terminal_pod_count == n &&
    snapshot.deployment is Some(dep) &&
    template(dep) is Some(target) &&
    namespace_membership(dep, snapshot.ns) is Here &&
    settled_controller(dep) &&
    status_count(dep, "updatedReplicas") == n &&
    status_count(dep, "unavailableReplicas") == 0 &&
    fully_available(dep, n) else {
    return None
  }
  let mut current : String? = None
  for rs in sets {
    guard settled_controller(rs) &&
      template(rs) is Some(candidate) &&
      @rules.object_uid(rs) is Some(uid) &&
      observed.get(uid) is Some(pods) else {
      return None
    }
    if candidate == target {
      guard current is None &&
        pods.active == n &&
        pods.ready == n &&
        fully_available(rs, n) &&
        field(field(rs, "metadata"), "name") is String(name) else {
        return None
      }
      current = Some(name)
    } else if pods.active != 0 || !has_zero_replicas(rs) {
      return None
    }
  }
  guard current is Some(name) else { return None }
  let refs = facts.replica_evidence.copy()
  for event in failures {
    refs.push({
      source: "events",
      resource_kind: event.kind,
      object_name: event.name,
      field_path: "events[reason=FailedCreate].message",
      observed_value: event.message,
      observed_at: event.last_seen,
      resource_version: None,
    })
  }
  Some({
    rule_id: "historical_failed_create",
    title: "历史创建失败，当前副本已恢复",
    detail: "新版 ReplicaSet/\{name} 已有 \{n}/\{n} 个可用副本，旧版已清空。保留 \{failures.length()} 条 FailedCreate 记录，不作为当前故障根因。",
    confidence: 1.0,
    evidence: failures.map(fn(e) { "历史事件 " + e.text() }),
    evidence_refs: refs,
  })
}

///|
fn fully_available(obj : Json, n : Int32) -> Bool {
  count(field(field(obj, "spec"), "replicas")) == n &&
  status_count(obj, "replicas") == n &&
  status_count(obj, "readyReplicas") == n &&
  status_count(obj, "availableReplicas") == n
}

///|
/// Require explicit generation agreement even when the desired count is met.
/// A controller still reporting failure takes precedence over retained events.
fn settled_controller(obj : Json) -> Bool {
  let meta = field(obj, "metadata")
  let status = field(obj, "status")
  let generation = field(meta, "generation")
  guard generation is Number(g, ..) &&
    g > 0 &&
    generation == field(status, "observedGeneration") &&
    field(meta, "deletionTimestamp") == Json::null() &&
    status_count(obj, "terminatingReplicas") == 0 else {
    return false
  }
  match field(status, "conditions") {
    Null => true
    Array(items) =>
      items
      .iter()
      .all(fn(item) {
        match field(item, "type") {
          String("ReplicaFailure") =>
            field(item, "status") == Json::string("False")
          String("Available") | String("Progressing") =>
            field(item, "status") == Json::string("True")
          String(_) => true
          _ => false
        }
      })
    _ => false
  }
}
