///|
/// Quota inconsistencies affect estimates, not ownership or the Pod count.
priv struct PodsQuotaReview {
  blocked : Map[String, Bool]
  reasons : Array[String]
  refs : Array[Evidence]
}

///|
fn review_pods_quotas(
  facts : WorkloadFacts,
  raw : Array[Json]?,
) -> PodsQuotaReview {
  let review : PodsQuotaReview = { blocked: {}, reasons: [], refs: [], }
  let specs : Map[String, Json] = Map([])
  if raw is Some(items) {
    for item in items {
      if item is Object(obj) &&
        obj.get("metadata") is Some(Object(meta)) &&
        meta.get("name") is Some(String(name)) {
        specs[name] = obj.get("spec").unwrap_or(Json::null())
      }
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
