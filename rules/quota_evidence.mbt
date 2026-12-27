///|
/// Quota inconsistencies affect estimates, not ownership or the Pod count.
priv struct PodsQuotaReview {
  invalid_identity : Map[String, Bool]
  blocked : Map[String, Bool]
  reasons : Array[String]
  refs : Array[Evidence]
}

///|
fn review_pods_quotas(
  facts : WorkloadFacts,
  raw : Array[Json]?,
  namespace_minimum~ : Int32 = 0,
  namespace_gaps~ : Array[Evidence] = [],
) -> PodsQuotaReview {
  let review : PodsQuotaReview = {
    invalid_identity: {},
    blocked: {},
    reasons: [],
    refs: [],
  }
  let specs : Map[String, Json] = Map([])
  if raw is Some(items) {
    for item in items {
      guard item is Object(obj) &&
        obj.get("metadata") is Some(Object(meta)) &&
        meta.get("name") is Some(String(name)) &&
        !name.trim().is_empty() else {
        review.invalid_identity[""] = true
        review.reasons.push("ResourceQuota 的 metadata.name 缺失或无效")
        continue
      }
      let ns = meta.get("namespace").unwrap_or(Json::null())
      if name.trim() != name ||
        facts.ns.trim().is_empty() ||
        ns != Json::string(facts.ns) ||
        specs.contains(name) {
        review.invalid_identity[name] = true
        review.reasons.push(
          "ResourceQuota/\{name} 身份不明确，要求 metadata.namespace = \{facts.ns} 且名称唯一",
        )
        review.refs.push(
          evidence_ref(
            source="resourcequota",
            resource_kind="ResourceQuota",
            object_name=name,
            field_path="metadata.namespace",
            observed_value=ns.stringify(),
          ),
        )
      }
      // Never pair status from one item with the spec of a namesake.
      specs[name] = obj.get("spec").unwrap_or(Json::null())
    }
  }
  let requested : Map[String, Bool] = Map([])
  for failure in creation_failures(facts) {
    if classify_admission(failure.reference.observed_value)
      is QuotaExceeded(rejection) &&
      rejection.requested.contains("pods") {
      requested[rejection.name] = true
    }
  }
  for quota in facts.quotas {
    let name = quota.name
    if raw is Some(_) &&
      (!specs.contains(name) || review.invalid_identity.contains(name)) {
      review.invalid_identity[name] = true
      continue
    }
    let relevant = requested.contains(name)
    guard quota.hard_quantity("pods") is Some(hard) &&
      quota.used_quantity("pods") is Some(used) else {
      if relevant {
        review.reasons.push(
          "ResourceQuota/\{name} 缺少 status.hard.pods 或 status.used.pods",
        )
        review.blocked[name] = true
      }
      continue
    }
    let before = review.reasons.length()
    let limit = admission_quantity(hard.trim())
    let usage = admission_quantity(used.trim())
    if relevant && (usage is None || limit is None) {
      review.reasons.push(
        "ResourceQuota/\{name} status.used.pods 或 status.hard.pods 无效",
      )
    }
    // Only an unscoped quota covers every observed workload Pod.
    let mut scoped = false
    if raw is Some(_) {
      let spec = specs.get(name)
      if spec is Some(Object(fields)) {
        scoped = fields.get("scopes").unwrap_or(Json::null()) != Json::null() ||
          fields.get("scopeSelector").unwrap_or(Json::null()) != Json::null()
      }
      if scoped && relevant {
        review.reasons.push(
          "ResourceQuota/\{name} 存在作用域，无法按全部归属 Pod 估算配额",
        )
      }
      if spec is Some(Object(fields)) &&
        fields.get("hard") is Some(Object(limits)) &&
        limits.get("pods") is Some(String(value)) {
        if limit is None || admission_quantity(value.trim()) != limit {
          review.reasons.push(
            "ResourceQuota/\{name} spec.hard.pods = \{value} 与 status.hard.pods = \{hard} 不一致",
          )
          review.refs.push(
            evidence_ref(
              source="resourcequota",
              resource_kind="ResourceQuota",
              object_name=name,
              field_path="spec.hard.pods",
              observed_value=value,
            ),
          )
        }
      } else if relevant {
        review.reasons.push(
          "ResourceQuota/\{name} spec.hard.pods 缺失或无效，无法核实配额上限",
        )
      }
    }
    if !scoped &&
      usage is Some(count) &&
      count < facts.non_terminal_pod_count.to_double() {
      review.reasons.push(
        "ResourceQuota/\{name} status.used.pods = \{used} 低于已观察到的 \{facts.non_terminal_pod_count} 个归属非终态 Pod",
      )
      review.refs.push(
        evidence_ref(
          source="snapshot",
          resource_kind="Deployment",
          object_name=facts.name,
          field_path="observed_non_terminal_pod_minimum",
          observed_value=facts.non_terminal_pod_count.to_string(),
        ),
      )
    }
    if !scoped &&
      namespace_minimum > facts.non_terminal_pod_count &&
      usage is Some(count) &&
      count < namespace_minimum.to_double() {
      review.reasons.push(
        "ResourceQuota/\{name} status.used.pods = \{used} 低于已观察到的同命名空间 \{namespace_minimum} 个非终态 Pod",
      )
      review.refs.push(
        evidence_ref(
          source="snapshot",
          resource_kind="Namespace",
          object_name=facts.ns,
          field_path="observed_namespace_non_terminal_pod_minimum",
          observed_value=namespace_minimum.to_string(),
        ),
      )
    }
    // Keep namespace uncertainty separate from target ownership. A
    // verified zero and the original rejection can both remain valid.
    if !scoped && relevant && !namespace_gaps.is_empty() {
      let first = namespace_gaps[0]
      review.reasons.push(
        "ResourceQuota/\{name} 命名空间占用不明：\{namespace_gaps.length()} 个 Pod 证据不全，首个为 Pod/\{first.object_name} 的 \{first.field_path}",
      )
      review.refs.push(first)
    }
    if review.reasons.length() > before {
      review.blocked[name] = true
      append_quota_status(
        review.reasons,
        review.refs,
        quota,
        "pods",
        used,
        hard,
      )
    }
  }
  review
}
