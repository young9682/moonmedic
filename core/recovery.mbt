///|
priv enum RejectionState {
  Current
  Recovered
  Indeterminate
}

///|
/// UID matching proves identity, not that the event still applies. A failure
/// condition only corroborates failures on its own controller.
fn rejection_state(
  event : @rules.EventFact,
  facts : @rules.WorkloadFacts,
  recovered : String?,
) -> RejectionState {
  if recovered is Some(_) {
    return Recovered
  }
  let deficit = match facts.pod_observation() {
    Zero => facts.desired > 0
    Positive(_) => facts.non_terminal_pod_count < facts.desired
    Unknown(_) => false
  }
  let mut conditions = facts.conditions
  if event.kind == "ReplicaSet" {
    guard facts.replicasets.search_by(fn(rs) { rs.name == event.name })
      is Some(i) else {
      return Indeterminate
    }
    let rs = facts.replicasets[i]
    conditions = rs.conditions
    if rs.desired <= 0 {
      return Indeterminate
    }
  }
  for c in conditions {
    if c.type_ == "ReplicaFailure" &&
      c.status == "True" &&
      c.reason == "FailedCreate" {
      // A controller may now be reporting a different admission error.
      // Without a verified deficit only the matching message is current.
      if deficit ||
        (!c.message.is_empty() && event.message.has_suffix(c.message)) {
        return Current
      }
      return Indeterminate
    }
  }
  if deficit {
    Current
  } else {
    Indeterminate
  }
}

///|
/// A future path (or enough available old Pods) does not establish recovery.
/// Prove the current revision is serving the entire target independently of
/// quota visibility, which is only needed for predicting the next admission.
fn recovered_revision(
  snapshot : @snapshot.ClusterSnapshot,
  facts : @rules.WorkloadFacts,
  sets : Array[Json],
  observed : Map[String, @rules.ReplicaObservation],
) -> String? {
  let n = facts.desired
  guard n > 0 &&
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
  current
}

///|
/// Keep non-current evidence out of both the rules and the narrator.
fn scope_rejections(
  snapshot : @snapshot.ClusterSnapshot,
  facts : @rules.WorkloadFacts,
  sets : Array[Json],
  observed : Map[String, @rules.ReplicaObservation],
) -> (@rules.WorkloadFacts, @rules.Finding?) {
  guard facts.events.iter().any(fn(e) { e.is_failed_create() }) else {
    return (facts, None)
  }
  let revision = recovered_revision(snapshot, facts, sets, observed)
  let failures : Array[@rules.EventFact] = []
  let events = facts.events.filter(fn(event) {
    if !event.is_failed_create() {
      return true
    }
    match rejection_state(event, facts, revision) {
      Current => true
      Recovered | Indeterminate => {
        failures.push(event)
        false
      }
    }
  })
  guard !failures.is_empty() else { return (facts, None) }
  let scoped = { ..facts, events, }
  // Unknown observations already contribute all counters to the collection
  // warning that will be merged with this record.
  let refs = if facts.pod_observation() is Unknown(_) {
    []
  } else {
    facts.replica_evidence.copy()
  }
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
  guard revision is Some(name) else {
    return (
      scoped,
      Some({
        rule_id: "insufficient_evidence",
        title: "证据不足，无法确认创建拒绝是否仍然有效",
        detail: "请核对当前控制器条件和新版副本状态后重新采集。",
        confidence: 0.2,
        evidence: failures.map(fn(e) {
          "时效未判定，保留拒绝记录 " + e.text()
        }),
        evidence_refs: refs,
      }),
    )
  }
  let n = facts.desired
  (
    scoped,
    Some({
      rule_id: "historical_failed_create",
      title: "历史创建失败，当前副本已恢复",
      detail: "新版 ReplicaSet/\{name} 已有 \{n}/\{n} 个可用副本，旧版已清空。保留 \{failures.length()} 条 FailedCreate 记录，不作为当前故障根因。",
      confidence: 1.0,
      evidence: failures.map(fn(e) { "历史事件 " + e.text() }),
      evidence_refs: refs,
    }),
  )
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
