///|
/// Live-cluster adapters that turn kubemoon GET responses into a
/// ClusterSnapshot. This is the only package that talks to a cluster; the
/// diagnostic core never imports it.

///|
/// Hard cap for LIST results. Keeps a pathological namespace from exhausting
/// memory; snapshot builders add a note when the cap is hit.
const LIST_LIMIT : Int32 = 1000

///|
/// GET one object and return its raw JSON body.
async fn get_object_json(
  target : K8sTarget,
  group~ : String,
  version~ : String,
  resource~ : String,
  name~ : String,
) -> Result[Json, String] {
  let config = build_config(target)
  let gvr = @resource.GroupVersionResource(group~, version~, resource~)
  let path = @resource.object_path(gvr, @resource.Namespace(target.ns), name)
  let body = match get_raw(config, path) {
    Ok(body) => body
    Err(message) => return Err(message)
  }
  let parsed = @json.parse(body) catch {
    _ => return Err("invalid JSON from \{path}")
  }
  Ok(parsed)
}

///|
/// LIST at most one page and retain the API server's completeness signal.
async fn list_objects_json(
  target : K8sTarget,
  group~ : String,
  version~ : String,
  resource~ : String,
) -> Result[(Array[Json], @snapshot.ListStatus), String] {
  let config = build_config(target)
  let gvr = @resource.GroupVersionResource(group~, version~, resource~)
  let collection = @resource.collection_path(
    gvr,
    @resource.Namespace(target.ns),
  )
  let path = "\{collection}?limit=\{LIST_LIMIT}"
  let body = match get_raw(config, path) {
    Ok(body) => body
    Err(message) => return Err(message)
  }
  let parsed = @json.parse(body) catch {
    _ => return Err("invalid JSON from \{path}")
  }
  decode_list_page(parsed).map_err(fn(reason) { "\{collection}: \{reason}" })
}

///|
fn decode_list_page(
  raw : Json,
) -> Result[(Array[Json], @snapshot.ListStatus), String] {
  guard raw is Object(fields) && fields.get("items") is Some(Array(items)) else {
    return Err("list response has no items array")
  }
  let has_more = match fields.get("metadata") {
    None => false
    Some(Object(meta)) => {
      let remaining = match meta.get("remainingItemCount") {
        None | Some(Null) => false
        Some(Number(n, ..)) if n >= 0.0 => n > 0.0
        _ => return Err("invalid list metadata.remainingItemCount")
      }
      match meta.get("continue") {
        None => remaining
        Some(String(token)) => remaining || !token.is_empty()
        _ => return Err("invalid list metadata.continue")
      }
    }
    _ => return Err("invalid list metadata")
  }
  let kept : Array[Json] = []
  for i in 0..<items.length().min(LIST_LIMIT) {
    guard items[i] is Object(_) else {
      return Err("list response contains a non-object item")
    }
    kept.push(items[i])
  }
  let status = if has_more || items.length() > LIST_LIMIT {
    @snapshot.Truncated(kept.length())
  } else if kept.is_empty() {
    @snapshot.Empty
  } else {
    @snapshot.Available
  }
  Ok((kept, status))
}

///|
pub async fn get_pod_json(
  target : K8sTarget,
  name~ : String,
) -> Result[Json, String] {
  get_object_json(target, group="", version="v1", resource="pods", name~)
}

///|
pub async fn get_deployment_json(
  target : K8sTarget,
  name~ : String,
) -> Result[Json, String] {
  get_object_json(
    target,
    group="apps",
    version="v1",
    resource="deployments",
    name~,
  )
}

///|
pub async fn list_pods_json(target : K8sTarget) -> Result[Array[Json], String] {
  list_objects_json(target, group="", version="v1", resource="pods").map(fn(
    page,
  ) {
    page.0
  })
}

///|
pub async fn list_replicasets_json(
  target : K8sTarget,
) -> Result[Array[Json], String] {
  list_objects_json(target, group="apps", version="v1", resource="replicasets").map(fn(
      page,
    ) {
      page.0
    },
  )
}

///|
pub async fn list_events_json(
  target : K8sTarget,
) -> Result[Array[Json], String] {
  list_objects_json(target, group="", version="v1", resource="events").map(fn(
    page,
  ) {
    page.0
  })
}

///|
pub async fn list_quotas_json(
  target : K8sTarget,
) -> Result[Array[Json], String] {
  list_objects_json(target, group="", version="v1", resource="resourcequotas").map(fn(
      page,
    ) {
      page.0
    },
  )
}

///|
pub async fn list_limit_ranges_json(
  target : K8sTarget,
) -> Result[Array[Json], String] {
  list_objects_json(target, group="", version="v1", resource="limitranges").map(fn(
      page,
    ) {
      page.0
    },
  )
}

///|
/// Build a Pod snapshot. A missing Pod is not an error: the snapshot carries
/// `pod=None` so the caller can fall back to workload diagnosis.
pub async fn pod_snapshot(
  target : K8sTarget,
  pod_name~ : String,
  logs_tail~ : Int32 = 100,
) -> @snapshot.ClusterSnapshot {
  let notes : Array[String] = []
  let pod = match get_pod_json(target, name=pod_name) {
    Ok(raw) => Some(raw)
    Err(message) => {
      notes.push("Pod 读取失败:\{message}")
      None
    }
  }
  let (events, events_status) = collect_list(
    list_objects_json(target, group="", version="v1", resource="events"),
    "事件",
    notes,
  )
  let logs = match pod {
    Some(raw) =>
      match first_container_name_from_json(raw) {
        Some(container) =>
          match get_logs(target, pod_name~, tail=logs_tail, container~) {
            Ok(text) => Some(text)
            Err(message) => {
              notes.push("日志读取失败:\{message}")
              None
            }
          }
        None => {
          notes.push("Pod 没有容器定义,无法读取日志")
          None
        }
      }
    None => None
  }
  let base = @snapshot.ClusterSnapshot::empty(
    ns=target.ns,
    target_kind="Pod",
    target_name=pod_name,
  )
  { ..base, pod, events, events_status, logs, notes, }
}

///|
/// Collect one List result into (items, status). Failures become
/// Unavailable(reason) — never an empty array — and truncation is recorded
/// on the status instead of being lost in notes.
fn collect_list(
  result : Result[(Array[Json], @snapshot.ListStatus), String],
  source_label : String,
  notes : Array[String],
) -> (Array[Json], @snapshot.ListStatus) {
  match result {
    Ok((items, status)) => {
      if status is Truncated(seen) {
        notes.push("\{source_label} 列表不完整，已保留 \{seen} 条")
      }
      (items, status)
    }
    Err(message) => {
      notes.push("\{source_label} 读取失败:\{message}")
      ([], Unavailable(message))
    }
  }
}

///|
/// Build a Deployment snapshot. The Deployment itself is required; all other
/// sources degrade to a note plus an empty collection.
pub async fn workload_snapshot(
  target : K8sTarget,
  name~ : String,
) -> Result[@snapshot.ClusterSnapshot, String] {
  let deployment = match get_deployment_json(target, name~) {
    Ok(raw) => raw
    Err(message) => return Err(message)
  }
  let notes : Array[String] = []
  let (replicasets, replicasets_status) = collect_list(
    list_objects_json(
      target,
      group="apps",
      version="v1",
      resource="replicasets",
    ),
    "ReplicaSet",
    notes,
  )
  let (pods, pods_status) = collect_list(
    list_objects_json(target, group="", version="v1", resource="pods"),
    "Pod",
    notes,
  )
  let (events, events_status) = collect_list(
    list_objects_json(target, group="", version="v1", resource="events"),
    "事件",
    notes,
  )
  let (quotas, quotas_status) = collect_list(
    list_objects_json(target, group="", version="v1", resource="resourcequotas"),
    "ResourceQuota",
    notes,
  )
  let (limit_ranges, limit_ranges_status) = collect_list(
    list_objects_json(target, group="", version="v1", resource="limitranges"),
    "LimitRange",
    notes,
  )
  let base = @snapshot.ClusterSnapshot::empty(
    ns=target.ns,
    target_kind="Deployment",
    target_name=name,
  )
  Ok({
    ..base,
    deployment: Some(deployment),
    replicasets,
    pods,
    events,
    quotas,
    limit_ranges,
    replicasets_status,
    pods_status,
    events_status,
    quotas_status,
    limit_ranges_status,
    notes,
  })
}

///|
/// spec.containers[0].name from raw Pod JSON.
fn first_container_name_from_json(pod_raw : Json) -> String? {
  guard pod_raw is Object(fields) else { return None }
  guard fields.get("spec") is Some(Object(spec)) else { return None }
  guard spec.get("containers") is Some(Array(containers)) else { return None }
  guard containers.length() > 0 && containers[0] is Object(container) else {
    return None
  }
  match container.get("name") {
    Some(String(name)) => Some(name)
    _ => None
  }
}
