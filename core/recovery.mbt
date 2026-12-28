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
  // A replica deficit establishes a symptom, never the cause of a retry.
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
  if conditions.iter().any(fn(c) { c.corroborates_creation(event) }) {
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
/// Counts from the API and the Pod list can come from different reconciliations.
/// A missing list cannot by itself invalidate an independently current rejection.
fn condition_gap(
  raw : Json,
  active : Int32,
  ready : Int32,
  deployment : Bool,
) -> String? {
  let meta = field(raw, "metadata")
  let generation = field(meta, "generation")
  guard generation is Number(g, ..) &&
    g > 0 &&
    g <= 9007199254740991.0 &&
    g.to_int64().to_double() == g &&
    generation == field(field(raw, "status"), "observedGeneration") else {
    return Some("控制器代次缺失、无效或不一致")
  }
  let desired = count(field(field(raw, "spec"), "replicas"))
  if desired <= 0 || field(meta, "deletionTimestamp") != Json::null() {
    return Some("控制器目标副本数未知、为零或正在删除")
  }
  for (key, lower) in [("replicas", active), ("readyReplicas", ready)] {
    let value = field(field(raw, "status"), key)
    if value != Json::null() && count(value) < lower {
      return Some("status.\{key} 小于已核实的 Pod 数 \{lower} 或无效")
    }
  }
  // Healthy old Pods alone do not rule out a blocked surge.
  if ready >= desired &&
    (!deployment || status_count(raw, "updatedReplicas") >= desired) {
    return Some("已有足量就绪副本，无法确认仍需创建")
  }
  None
}

///|
/// Filter before both direct condition rules and event corroboration. Keep
/// discarded conditions as attributed evidence, even when there are no Events.
fn scope_conditions(
  snapshot : @snapshot.ClusterSnapshot,
  facts : @rules.WorkloadFacts,
  sets : Array[Json],
  observed : Map[String, @rules.ReplicaObservation],
  lines : Array[String],
  refs : Array[@rules.Evidence],
) -> @rules.WorkloadFacts {
  let mut active = 0
  let mut ready = 0
  for _, obs in observed {
    active += obs.active
    ready += obs.ready
  }
  let by_name : Map[String, Json] = Map([])
  for raw in sets {
    if field(field(raw, "metadata"), "name") is String(name) {
      // Do not choose between duplicate controller identities by list order.
      by_name[name] = if by_name.contains(name) { Json::null() } else { raw }
    }
  }
  let replicasets = facts.replicasets.map(fn(rs) {
    let raw = by_name.get(rs.name).unwrap_or(Json::null())
    let reason = if @rules.object_uid(raw) is Some(uid) &&
      observed.get(uid) is Some(obs) {
      condition_gap(raw, obs.active, obs.ready, false)
    } else {
      Some("无法确认控制器身份")
    }
    let conditions = rs.conditions.filter(fn(c) {
      keep_failure(c, reason, "ReplicaSet", rs.name, lines, refs)
    })
    { ..rs, conditions, }
  })
  let reason = match snapshot.deployment {
    Some(dep) => condition_gap(dep, active, ready, true)
    None => Some("缺少 Deployment")
  }
  let conditions = facts.conditions.filter(fn(c) {
    // Deployment can mirror a failing RS. A copied rejection cannot
    // independently revive a discarded record from that RS.
    let mirrored = refs
      .iter()
      .any(fn(r) {
        r.resource_kind == "ReplicaSet" && r.observed_value == c.message
      }) &&
      !replicasets
      .iter()
      .any(fn(rs) {
        rs.conditions
        .iter()
        .any(fn(other) {
          other.type_ == "ReplicaFailure" &&
          other.status == "True" &&
          other.message == c.message
        })
      })
    keep_failure(
      c,
      if mirrored {
        Some("对应 RS 拒绝未获佐证")
      } else {
        reason
      },
      "Deployment",
      facts.name,
      lines,
      refs,
    )
  })
  { ..facts, replicasets, conditions, }
}

///|
fn keep_failure(
  c : @rules.ConditionFact,
  gap : String?,
  kind : String,
  name : String,
  lines : Array[String],
  refs : Array[@rules.Evidence],
) -> Bool {
  guard c.type_ == "ReplicaFailure" && c.status == "True" && gap is Some(reason) else {
    return true
  }
  lines.push(
    "时效未判定，\{kind}/\{name} \{reason}，保留 \{c.reason} 条件：\{c.message}",
  )
  refs.push({
    source: if kind == "Deployment" {
      "deployment"
    } else {
      "replicaset"
    },
    resource_kind: kind,
    object_name: name,
    field_path: "status.conditions[ReplicaFailure].message",
    observed_value: c.message,
    observed_at: None,
    resource_version: None,
  })
  false
}

///|
/// Keep non-current evidence out of both the rules and the narrator.
fn scope_rejections(
  snapshot : @snapshot.ClusterSnapshot,
  facts : @rules.WorkloadFacts,
  sets : Array[Json],
  observed : Map[String, @rules.ReplicaObservation],
  confirmed : Map[String, @rules.ReplicaObservation],
) -> (@rules.WorkloadFacts, @rules.Finding?) {
  let lines = []
  let discarded = []
  let facts = scope_conditions(
    snapshot, facts, sets, confirmed, lines, discarded,
  )
  let revision = if discarded.is_empty() &&
    facts.events.iter().any(fn(e) { e.is_failed_create() }) {
    recovered_revision(snapshot, facts, sets, observed)
  } else {
    None
  }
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
  guard !failures.is_empty() || !discarded.is_empty() else {
    return (facts, None)
  }
  let scoped = { ..facts, events, }
  // Unknown observations already contribute all counters to the collection
  // warning that will be merged with this record.
  let refs = if facts.pod_observation() is Unknown(_) {
    []
  } else {
    facts.replica_evidence.copy()
  }
  for item in discarded {
    refs.push(item)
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
        evidence: lines +
        failures.map(fn(e) {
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
