///|
/// The fact set a rule sees for a Pod that exists. Pure data, no I/O: rules
/// stay deterministic and unit-testable without a cluster.
pub struct PodFacts {
  ns : String
  pod : String
  phase : String
  restarts : Int32
  waiting_reason : String?
  last_term_reason : String?
  last_term_exit : Int32?
  mem_limit : String?
  image : String?
  events : Array[EventFact]
  logs_tail : String?
}

///|
/// Facts with no pod data at all - used when the pod itself could not be
/// read but event/log evidence is still worth running rules over.
pub fn PodFacts::empty(events~ : Array[EventFact], logs? : String) -> PodFacts {
  {
    ns: "",
    pod: "",
    phase: "Unknown",
    restarts: 0,
    waiting_reason: None,
    last_term_reason: None,
    last_term_exit: None,
    mem_limit: None,
    image: None,
    events,
    logs_tail: logs,
  }
}

///|
/// Extract PodFacts from a raw pod JSON (status.phase, container state
/// machine, resource limits). Missing fields degrade to None/defaults so
/// that partially-populated fixtures still produce useful facts.
pub fn PodFacts::from_pod(
  pod_raw : Json,
  events~ : Array[EventFact],
  logs? : String,
) -> PodFacts {
  let mut ns = ""
  let mut pod = ""
  let mut phase = "Unknown"
  let mut restarts = 0
  let mut waiting : String? = None
  let mut term_reason : String? = None
  let mut term_exit : Int32? = None
  let mut mem_limit : String? = None
  let mut image : String? = None
  if pod_raw is Object(fields) {
    if fields.get("metadata") is Some(Object(meta)) {
      ns = json_sf(meta, "namespace").unwrap_or("")
      pod = json_sf(meta, "name").unwrap_or("")
    }
    if fields.get("status") is Some(Object(status)) {
      phase = json_sf(status, "phase").unwrap_or("Unknown")
      if status.get("containerStatuses") is Some(Array(statuses)) {
        for status in statuses {
          if status is Object(cs) {
            if cs.get("restartCount") is Some(Number(count, ..)) {
              restarts = restarts + count.to_int()
            }
            if waiting is None &&
              cs.get("state") is Some(Object(state_fields)) &&
              state_fields.get("waiting") is Some(Object(waiting_fields)) {
              waiting = json_sf(waiting_fields, "reason")
            }
            if term_reason is None &&
              cs.get("lastState") is Some(Object(last_fields)) &&
              last_fields.get("terminated") is Some(Object(term_fields)) {
              term_reason = json_sf(term_fields, "reason")
              if term_fields.get("exitCode") is Some(Number(exit, ..)) {
                term_exit = Some(exit.to_int())
              }
            }
          }
        }
      }
    }
    if fields.get("spec") is Some(Object(spec)) &&
      spec.get("containers") is Some(Array(containers)) &&
      containers.length() > 0 &&
      containers[0] is Object(container) {
      image = json_sf(container, "image")
      if container.get("resources") is Some(Object(res_fields)) &&
        res_fields.get("limits") is Some(Object(limits)) {
        mem_limit = json_sf(limits, "memory")
      }
    }
  }
  {
    ns,
    pod,
    phase,
    restarts,
    waiting_reason: waiting,
    last_term_reason: term_reason,
    last_term_exit: term_exit,
    mem_limit,
    image,
    events,
    logs_tail: logs,
  }
}

///|
/// Reduce one Kubernetes Event object to an EventFact. Unknown fields are
/// tolerated; a missing reason degrades to "Unknown" rather than dropping the
/// event, so evidence is never silently lost.
pub fn EventFact::from_json(raw : Json) -> EventFact? {
  guard raw is Object(fields) else { return None }
  let reason = json_sf(fields, "reason").unwrap_or("Unknown")
  let message = json_sf(fields, "message").unwrap_or("")
  let event_type = json_sf(fields, "type").unwrap_or("Normal")
  let mut kind = ""
  let mut name = ""
  if fields.get("involvedObject") is Some(Object(involved)) {
    kind = json_sf(involved, "kind").unwrap_or("")
    name = json_sf(involved, "name").unwrap_or("")
  }
  let count = match fields.get("count") {
    Some(Number(value, ..)) => value.to_int()
    _ => 1
  }
  let last_seen = match json_sf(fields, "lastTimestamp") {
    Some(value) => Some(value)
    None =>
      match json_sf(fields, "eventTime") {
        Some(value) => Some(value)
        None => json_sf(fields, "firstTimestamp")
      }
  }
  Some({ reason, message, event_type, kind, name, count, last_seen, })
}

///|
/// Match a core/v1 Event to its involved object. Older snapshots may omit UID
/// or namespace, but an explicit mismatch rules out that object.
pub fn event_matches_object(
  raw : Json,
  ns~ : String,
  kind~ : String,
  name~ : String,
  uid? : String,
) -> Bool {
  guard raw is Object(fields) else { return false }
  guard fields.get("involvedObject") is Some(Object(involved)) else {
    return false
  }
  guard json_sf(involved, "kind") == Some(kind) &&
    json_sf(involved, "name") == Some(name) else {
    return false
  }
  let event_ns = json_sf(involved, "namespace").unwrap_or("")
  guard event_ns.is_empty() || event_ns == ns else { return false }
  match (uid, json_sf(involved, "uid")) {
    (Some(current), Some(recorded)) =>
      current.is_empty() || recorded.is_empty() || current == recorded
    _ => true
  }
}

///|
/// Decode a Kubernetes EventList body into facts. Items that are not event
/// objects are skipped so one malformed entry cannot poison the batch.
pub fn events_from_json_array(raw : Json) -> Array[EventFact] {
  let out : Array[EventFact] = []
  if raw is Object(fields) && fields.get("items") is Some(Array(items)) {
    for item in items {
      match EventFact::from_json(item) {
        Some(event) => out.push(event)
        None => ()
      }
    }
  }
  out
}

///|
/// Decode an array of event objects (already unwrapped from `items`).
pub fn events_from_items(items : Array[Json]) -> Array[EventFact] {
  let out : Array[EventFact] = []
  for item in items {
    match EventFact::from_json(item) {
      Some(event) => out.push(event)
      None => ()
    }
  }
  out
}

///|
/// Extract status.conditions[] from any object status.
fn conditions_from_json(raw_status : Json) -> Array[ConditionFact] {
  let out : Array[ConditionFact] = []
  if raw_status is Object(status) &&
    status.get("conditions") is Some(Array(items)) {
    for item in items {
      if item is Object(fields) {
        out.push({
          type_: json_sf(fields, "type").unwrap_or(""),
          status: json_sf(fields, "status").unwrap_or(""),
          reason: json_sf(fields, "reason").unwrap_or(""),
          message: json_sf(fields, "message").unwrap_or(""),
        })
      }
    }
  }
  out
}

///|
/// Kubernetes UIDs are opaque. Reject whitespace rather than normalizing
/// two distinct identifiers into an apparent owner match.
pub fn valid_uid(uid : String) -> Bool {
  !uid.trim().is_empty() && uid.iter().all(fn(c) { c > ' ' && c != '\u007f' })
}

///|
/// metadata.uid of an object, used to follow ownerReferences.
pub fn object_uid(raw : Json) -> String? {
  if raw is Object(fields) && fields.get("metadata") is Some(Object(meta)) {
    json_sf(meta, "uid").filter(valid_uid)
  } else {
    None
  }
}

///|
/// True when any ownerReference.uid equals `uid`. This is how the workload
/// path proves that a ReplicaSet (and therefore its Pods) belongs to the
/// Deployment being diagnosed.
pub fn owned_by_uid(raw : Json, uid : String) -> Bool {
  guard valid_uid(uid) else { return false }
  guard raw is Object(fields) else { return false }
  guard fields.get("metadata") is Some(Object(meta)) else { return false }
  guard meta.get("ownerReferences") is Some(Array(refs)) else { return false }
  for reference in refs {
    if reference is Object(fields) && json_sf(fields, "uid") == Some(uid) {
      return true
    }
  }
  false
}

///|
/// Decode one ResourceQuota. Hard/used are kept as ordered key/value pairs so
/// the report and tests see a stable representation.
pub fn QuotaFact::from_json(raw : Json) -> QuotaFact? {
  guard raw is Object(fields) else { return None }
  let name = match fields.get("metadata") {
    Some(Object(meta)) => json_sf(meta, "name").unwrap_or("")
    _ => ""
  }
  let mut hard : Array[(String, String)] = []
  let mut used : Array[(String, String)] = []
  if fields.get("status") is Some(Object(status)) {
    if status.get("hard") is Some(raw_hard) {
      hard = quantity_pairs(raw_hard)
    }
    if status.get("used") is Some(raw_used) {
      used = quantity_pairs(raw_used)
    }
  }
  Some({ name, hard, used, })
}

///|
/// Flatten a JSON object of quantities into key/value pairs.
fn quantity_pairs(raw : Json) -> Array[(String, String)] {
  let out : Array[(String, String)] = []
  if raw is Object(fields) {
    for key, value in fields {
      if value is String(text) {
        out.push((key, text))
      }
    }
  }
  out
}

///|
/// Current usage for one resource key in a quota, if reported.
pub fn QuotaFact::used_quantity(self : QuotaFact, resource : String) -> String? {
  for pair in self.used {
    let (key, value) = pair
    if key == resource {
      return Some(value)
    }
  }
  None
}

///|
/// Hard limit for one resource key in a quota, if reported.
pub fn QuotaFact::hard_quantity(self : QuotaFact, resource : String) -> String? {
  for pair in self.hard {
    let (key, value) = pair
    if key == resource {
      return Some(value)
    }
  }
  None
}

///|
/// Shared by the availability cross-check and the rollout search. Integer
/// policy values and percentages are resolved against the same replica count.
pub fn resolve_rolling_budget(
  replicas : Int32,
  max_surge : Json,
  max_unavailable : Json,
) -> (Int32, Int32)? {
  guard replicas > 0 && replicas <= 100000000 else { return None }
  let max_budget = 10000000000L
  let surge_scaled = scaled_budget(max_surge, replicas, max_budget)
  let unavailable_scaled = scaled_budget(max_unavailable, replicas, 100L)
  guard surge_scaled >= 0 &&
    surge_scaled <= max_budget &&
    unavailable_scaled >= 0 &&
    (surge_scaled > 0 || unavailable_scaled > 0) else {
    return None
  }
  let surge = ((surge_scaled + 99L) / 100L).to_int()
  let unavailable = (unavailable_scaled / 100L).to_int()
  // ResolveFenceposts allows one unavailable replica when both round to zero.
  Some(
    (
      surge,
      if surge == 0 && unavailable == 0 {
        1
      } else {
        unavailable.min(replicas)
      },
    ),
  )
}

///|
fn scaled_budget(raw : Json, replicas : Int32, percent_limit : Int64) -> Int64 {
  if raw is Number(n, ..) &&
    n >= 0.0 &&
    n <= 100000000.0 &&
    n.to_int().to_double() == n {
    return n.to_int().to_int64() * 100L
  }
  guard raw is String(text) && text.has_suffix("%") && text.length() > 1 else {
    return -1L
  }
  let digits = text[:text.length() - 1]
  guard digits.iter().all(fn(c) { c >= '0' && c <= '9' }) else { return -1L }
  let percent = @string.parse_int64(digits, base=10) catch { _ => return -1L }
  guard percent <= percent_limit else { return -1L }
  percent * replicas.to_int64()
}

///|
fn availability_floor(fields : Map[String, Json], desired : Int32) -> Int32? {
  guard fields.get("spec") is Some(Object(spec)) else { return None }
  let strategy = match spec.get("strategy") {
    None => {}
    Some(Object(s)) => s
    _ => return None
  }
  if strategy.get("type") == Some(Json::string("Recreate")) {
    return Some(desired)
  }
  let policy = match strategy.get("rollingUpdate") {
    None => {}
    Some(Object(ru)) => ru
    _ => return None
  }
  let default_value = Json::string("25%")
  guard resolve_rolling_budget(
      desired,
      policy.get("maxSurge").unwrap_or(default_value),
      policy.get("maxUnavailable").unwrap_or(default_value),
    )
    is Some((_, unavailable)) else {
    return None
  }
  Some(desired - unavailable)
}

///|
/// Build workload facts by walking Deployment -> ReplicaSet -> Pod count.
/// `pod_count` is the number of Pods whose ownerReference points at any of
/// the owned ReplicaSets. The count is exact only when pod_count_gaps is empty.
/// Optional terminating counts use RS UIDs and exclude terminal Pods.
/// A positive controller count must be corroborated even if the caller
/// omitted the map. Never infer deletion from a total or readiness.
pub fn WorkloadFacts::from_deployment(
  deployment_raw : Json,
  replicasets : Array[Json],
  events~ : Array[EventFact],
  quotas~ : Array[QuotaFact],
  pod_count~ : Int32,
  non_terminal_pod_count? : Int32,
  observations_by_rs? : Map[String, ReplicaObservation],
  terminating_by_rs~ : Map[String, Int32] = Map([]),
  pods_status~ : ListStatus,
  events_status~ : ListStatus,
  replicasets_status~ : ListStatus = Available,
  quotas_status~ : ListStatus = Available,
  ownership_gaps~ : Array[String] = [],
) -> WorkloadFacts {
  let mut ns = ""
  let mut name = ""
  let mut desired = 0
  let mut ready = 0
  let mut available = 0
  let mut reported = 0
  let mut deployment_total_zero = false
  let mut deployment_terminating = 0
  // Without per-RS observations a caller can still supply the non-terminal
  // count. Do not infer readiness from a total.
  let non_terminal = non_terminal_pod_count.unwrap_or(pod_count)
  let mut active = non_terminal
  let mut observed_ready = 0
  let mut unknown_ready = non_terminal
  if observations_by_rs is Some(observations) {
    active = 0
    unknown_ready = 0
    for _, obs in observations {
      active += obs.active
      observed_ready += obs.ready
      unknown_ready += obs.unknown
    }
  }
  let ready_ceiling = observed_ready + unknown_ready
  let counters = []
  let gaps = ownership_gaps.copy()
  let mut conditions : Array[ConditionFact] = []
  if deployment_raw is Object(fields) {
    if fields.get("metadata") is Some(Object(meta)) {
      ns = json_sf(meta, "namespace").unwrap_or("")
      name = json_sf(meta, "name").unwrap_or("")
    }
    let counts = read_replica_counts(fields, "Deployment", name, counters, gaps)
    if fields.get("spec") is Some(Object(_)) {
      desired = counts.get("spec.replicas").unwrap_or(1)
    }
    ready = counts.get("status.readyReplicas").unwrap_or(0)
    available = counts.get("status.availableReplicas").unwrap_or(0)
    reported = replica_lower_bound(counts)
    deployment_terminating = counts
      .get("status.terminatingReplicas")
      .unwrap_or(0)
    deployment_total_zero = counts.get("status.replicas") is Some(0)
    if fields.get("status") is Some(Object(status)) {
      conditions = conditions_from_json(Json::object(status))
      // Available=True is not a ready count. It only rules out totals below
      // the policy minimum, which can legitimately be zero.
      if desired > 0 &&
        conditions
        .iter()
        .any(fn(c) { c.type_ == "Available" && c.status == "True" }) {
        match availability_floor(fields, desired) {
          Some(floor) if ready_ceiling < floor =>
            gaps.push(
              "观测冲突：Deployment Available=True，策略最低可用 \{floor}，仅观察到 \{observed_ready} 个就绪 Pod，另有 \{unknown_ready} 个就绪状态未知",
            )
          None if ready_ceiling == 0 =>
            gaps.push(
              "Deployment Available=True，无法核实最低可用数，不能确认零 Pod",
            )
          _ => ()
        }
      }
    }
  }
  let uid = object_uid(deployment_raw)
  if uid is None {
    gaps.push("Deployment 缺少 UID，无法按归属过滤 ReplicaSet")
  }
  if !replicasets_status.is_usable() {
    gaps.push("ReplicaSet 列表: \{replicasets_status.label()}")
  }
  if !pods_status.is_usable() {
    gaps.push("Pods 列表: \{pods_status.label()}")
  }
  let mut terminating = 0L
  let mut rs_reported = 0L
  let mut zero_rs_totals = 0
  let mut rs_desired = 0L
  let owned : Array[ReplicaSetFact] = []
  for raw in replicasets {
    let belongs = match uid {
      Some(value) => owned_by_uid(raw, value)
      None => false
    }
    if !belongs {
      continue
    }
    if raw is Object(fields) {
      let rs_name = match fields.get("metadata") {
        Some(Object(meta)) => json_sf(meta, "name").unwrap_or("")
        _ => ""
      }
      if object_uid(raw) is None {
        gaps.push("ReplicaSet/\{rs_name} 缺少 UID，无法关联 Pod")
      }
      let counts = read_replica_counts(
        fields, "ReplicaSet", rs_name, counters, gaps,
      )
      rs_desired += counts.get("spec.replicas").unwrap_or(0).to_int64()
      let deleting = match object_uid(raw) {
        Some(id) => terminating_by_rs.get(id).unwrap_or(0)
        None => 0
      }
      terminating += deleting.to_int64()
      if replicasets_status.is_usable() && pods_status.is_usable() {
        check_terminating(
          "ReplicaSet",
          rs_name,
          counts.get("status.terminatingReplicas").unwrap_or(0),
          deleting.to_int64(),
          gaps,
        )
      }
      let rs_min = replica_lower_bound(counts)
      rs_reported += rs_min.to_int64()
      if observations_by_rs is Some(observations) &&
        object_uid(raw) is Some(id) &&
        observations.get(id) is Some(obs) &&
        replicasets_status.is_usable() &&
        pods_status.is_usable() {
        let min_ready = counts
          .get("status.readyReplicas")
          .unwrap_or(0)
          .max(counts.get("status.availableReplicas").unwrap_or(0))
        if rs_min > obs.active || min_ready > obs.ready + obs.unknown {
          gaps.push(
            "观测冲突：ReplicaSet/\{rs_name} 报告至少 \{rs_min} 个活动副本、\{min_ready} 个就绪副本，观察到 \{obs.active} 个活动 Pod、\{obs.ready} 个就绪、\{obs.unknown} 个就绪状态未知",
          )
        }
      }
      let mut rs_conditions : Array[ConditionFact] = []
      if fields.get("status") is Some(Object(status)) {
        rs_conditions = conditions_from_json(Json::object(status))
      }
      if counts.get("status.replicas") is Some(0) {
        zero_rs_totals += 1
      }
      owned.push({
        name: rs_name,
        desired: counts.get("spec.replicas").unwrap_or(0),
        ready: counts.get("status.readyReplicas").unwrap_or(0),
        conditions: rs_conditions,
      })
    }
  }
  if replicasets_status.is_usable() && pods_status.is_usable() {
    check_terminating(
      "Deployment", name, deployment_terminating, terminating, gaps,
    )
    // Subset counts only establish lower bounds. Neither a condition nor a
    // rejection can certify an empty workload. A nonempty set of owned RS
    // must cover every total if the Deployment total is missing.
    let all_rs_zero = !owned.is_empty() && zero_rs_totals == owned.length()
    // Losing an entire old RS can leave only a new RS with zero Pods.
    // A shortfall is inconclusive even when it reflects a legitimate rollout.
    if pod_count == 0 &&
      !deployment_total_zero &&
      all_rs_zero &&
      rs_desired < desired.to_int64() {
      gaps.push(
        "归属 ReplicaSet 期望副本合计 \{rs_desired}，未覆盖 Deployment 目标 \{desired}，无法确认零 Pod",
      )
    }
    if pod_count == 0 &&
      !deployment_total_zero &&
      !all_rs_zero &&
      reported == 0 &&
      rs_reported == 0L {
      gaps.push(
        "控制器状态缺少总副本数佐证：需 Deployment 或全部归属 ReplicaSet 提供 status.replicas 总数，无法确认零 Pod",
      )
    }
    if reported > active {
      gaps.push(
        "观测冲突：Deployment 报告至少 \{reported} 个副本，归属列表仅匹配到 \{active} 个活动 Pod",
      )
    }
    if ready.max(available) > ready_ceiling {
      gaps.push(
        "观测冲突：Deployment 报告至少 \{ready.max(available)} 个就绪副本，观察到 \{observed_ready} 个就绪 Pod，另有 \{unknown_ready} 个就绪状态未知",
      )
    }
    if rs_reported > active.to_int64() {
      gaps.push(
        "观测冲突：归属 ReplicaSet 合计报告至少 \{rs_reported} 个副本，归属列表仅匹配到 \{active} 个活动 Pod",
      )
    }
  }
  {
    ns,
    kind: "Deployment",
    name,
    desired,
    ready,
    available,
    replica_evidence: counters,
    conditions,
    replicasets: owned,
    events,
    quotas,
    pod_count,
    non_terminal_pod_count: non_terminal,
    pod_count_gaps: gaps,
    pod_missing: desired > 0 && observe_pods(pod_count, gaps) is Zero,
    replicasets_status,
    pods_status,
    quotas_status,
    events_status,
  }
}

///|
/// Deleting Pods are still objects but do not satisfy active replica counts.
fn check_terminating(
  kind : String,
  name : String,
  reported : Int32,
  seen : Int64,
  gaps : Array[String],
) -> Unit {
  if reported.to_int64() > seen {
    gaps.push(
      "观测冲突：\{kind}/\{name} 报告 status.terminatingReplicas = \{reported}，仅观察到 \{seen} 个正在删除的非终态 Pod",
    )
  }
}

///|
/// Counts overlap within one controller. Sum lower bounds across owned RS.
fn replica_lower_bound(counts : Map[String, Int32]) -> Int32 {
  let mut bound = 0
  for key, value in counts {
    if key != "spec.replicas" && key != "status.terminatingReplicas" {
      bound = bound.max(value)
    }
  }
  bound
}

///|
fn read_replica_counts(
  fields : Map[String, Json],
  kind : String,
  name : String,
  counters : Array[Evidence],
  gaps : Array[String],
) -> Map[String, Int32] {
  let counts : Map[String, Int32] = {}
  let extra = if kind == "Deployment" {
    "updatedReplicas"
  } else {
    "fullyLabeledReplicas"
  }
  for
    (section, keys) in [
      ("spec", ["replicas"]),
      (
        "status",
        [
          "replicas", "readyReplicas", "availableReplicas", "terminatingReplicas",
          extra,
        ],
      ),
    ] {
    guard fields.get(section) is Some(container) else { continue }
    guard container is Object(values) else {
      gaps.push("\{kind}/\{name} \{section} 格式无效")
      continue
    }
    for key in keys {
      guard values.get(key) is Some(raw) else { continue }
      let path = section + "." + key
      guard raw is Number(value, ..) &&
        value >= 0.0 &&
        value <= 2147483647.0 &&
        value.to_int().to_double() == value else {
        gaps.push("\{kind}/\{name} \{path} 不是有效的非负整数")
        continue
      }
      let count = value.to_int()
      counts[path] = count
      counters.push(
        evidence_ref(
          source=if kind == "Deployment" { "deployment" } else { "replicaset" },
          resource_kind=kind,
          object_name=name,
          field_path=path,
          observed_value=count.to_string(),
        ),
      )
    }
  }
  counts
}

///|
/// Read a string field from a JSON object's field map.
fn json_sf(fields : Map[String, Json], key : String) -> String? {
  match fields.get(key) {
    Some(String(value)) => Some(value)
    _ => None
  }
}
