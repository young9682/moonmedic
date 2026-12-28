///|
/// Fixture: pod in CrashLoopBackOff, previous termination was OOMKilled.
const OOMKILL_POD = "{\"metadata\":{\"name\":\"payments-api-7d9f6b-x2k9l\",\"namespace\":\"prod\"},\"spec\":{\"containers\":[{\"resources\":{\"limits\":{\"memory\":\"256Mi\"}}}]},\"status\":{\"phase\":\"Running\",\"containerStatuses\":[{\"restartCount\":12,\"state\":{\"waiting\":{\"reason\":\"CrashLoopBackOff\"}},\"lastState\":{\"terminated\":{\"reason\":\"OOMKilled\",\"exitCode\":137}}}]}}"

///|
/// Fixture: pod pending, scheduler reports insufficient memory.
const PENDING_POD = "{\"metadata\":{\"name\":\"worker-5f8a\",\"namespace\":\"batch\"},\"spec\":{\"containers\":[{\"resources\":{}}]},\"status\":{\"phase\":\"Pending\",\"containerStatuses\":[]}}"

///|
/// Small Array[String] membership helper (test-only).
fn list_contains(values : Array[String], target : String) -> Bool {
  for value in values {
    if value == target {
      return true
    }
  }
  false
}

///|
/// Build a structured event for fixtures.
fn event(
  reason : String,
  message : String,
  kind~ : String = "Pod",
  name~ : String = "",
  count~ : Int32 = 1,
) -> @rules.EventFact {
  {
    reason,
    message,
    event_type: "Warning",
    kind,
    name,
    count,
    last_seen: Some("2026-11-16T10:00:00Z"),
  }
}

///|
test "oomkilled_limit fires on OOMKilled pod" {
  let raw = @json.parse(OOMKILL_POD)
  let facts = @rules.PodFacts::from_pod(raw, events=[])
  let findings = @rules.run_all(facts)
  inspect(findings.length(), content="1")
  inspect(findings[0].rule_id, content="oomkilled_limit")
  inspect(facts.restarts, content="12")
  inspect(facts.mem_limit is Some("256Mi"), content="true")
  inspect(findings[0].evidence.length(), content="4")
}

///|
test "sched_insufficient fires with typed FailedScheduling event" {
  let raw = @json.parse(PENDING_POD)
  let events = [
    event("FailedScheduling", "0/6 nodes are available: insufficient memory."),
  ]
  let facts = @rules.PodFacts::from_pod(raw, events~)
  let findings = @rules.run_all(facts)
  inspect(findings.length(), content="1")
  inspect(findings[0].rule_id, content="sched_insufficient")
  inspect(findings[0].confidence == 0.85, content="true")
  inspect(findings[0].evidence[0].contains("Event/Pod"), content="true")
}

///|
test "healthy pod produces no findings" {
  let raw = @json.parse(
    "{\"metadata\":{\"name\":\"ok\",\"namespace\":\"x\"},\"status\":{\"phase\":\"Running\",\"containerStatuses\":[{\"restartCount\":0,\"state\":{\"running\":{}}}]}}",
  )
  let facts = @rules.PodFacts::from_pod(raw, events=[])
  inspect(@rules.run_all(facts).length(), content="0")
  inspect(facts.phase, content="Running")
}

///|
test "crash loop with non-oom exit 137 does not fire oom or crash_exit_1" {
  let raw = @json.parse(
    "{\"metadata\":{\"name\":\"a\",\"namespace\":\"x\"},\"status\":{\"phase\":\"Running\",\"containerStatuses\":[{\"restartCount\":3,\"state\":{\"waiting\":{\"reason\":\"CrashLoopBackOff\"}},\"lastState\":{\"terminated\":{\"reason\":\"Error\",\"exitCode\":137}}}]}}",
  )
  let facts = @rules.PodFacts::from_pod(raw, events=[])
  inspect(@rules.run_all(facts).length(), content="0")
}

///|
/// Fixture: pod stuck pulling a non-existent image tag.
const IMG_TAG_POD = "{\"metadata\":{\"name\":\"web-5d\",\"namespace\":\"prod\"},\"spec\":{\"containers\":[{\"image\":\"registry.example.com/app:v9.9.9\",\"resources\":{}}]},\"status\":{\"phase\":\"Pending\",\"containerStatuses\":[{\"restartCount\":0,\"state\":{\"waiting\":{\"reason\":\"ImagePullBackOff\"}}}]}}"

///|
/// Fixture: pod denied by a private registry.
const IMG_SECRET_POD = "{\"metadata\":{\"name\":\"pay-7f\",\"namespace\":\"prod\"},\"spec\":{\"containers\":[{\"image\":\"private.registry.corp/pay:2.1\",\"resources\":{}}]},\"status\":{\"phase\":\"Pending\",\"containerStatuses\":[{\"restartCount\":0,\"state\":{\"waiting\":{\"reason\":\"ImagePullBackOff\"}}}]}}"

///|
/// Fixture: running pod whose readiness probe keeps failing.
const PROBE_POD = "{\"metadata\":{\"name\":\"api-0\",\"namespace\":\"prod\"},\"spec\":{\"containers\":[{\"image\":\"app:1.0\",\"resources\":{}}]},\"status\":{\"phase\":\"Running\",\"containerStatuses\":[{\"restartCount\":0,\"state\":{\"running\":{}}}]}}"

///|
test "image_pull_tag fires on manifest unknown" {
  let raw = @json.parse(IMG_TAG_POD)
  let events = [
    event(
      "Failed", "Failed to pull image \"registry.example.com/app:v9.9.9\": manifest unknown",
    ),
  ]
  let facts = @rules.PodFacts::from_pod(raw, events~)
  let findings = @rules.run_all(facts)
  inspect(findings.length(), content="1")
  inspect(findings[0].rule_id, content="image_pull_tag")
  inspect(
    facts.image is Some("registry.example.com/app:v9.9.9"),
    content="true",
  )
  inspect(findings[0].evidence.length(), content="2")
}

///|
test "image_pull_secret fires on access denied" {
  let raw = @json.parse(IMG_SECRET_POD)
  let events = [
    event(
      "ErrImagePull", "pull access denied for pay, repository does not exist or may require authorization",
    ),
  ]
  let facts = @rules.PodFacts::from_pod(raw, events~)
  let findings = @rules.run_all(facts)
  inspect(findings.length(), content="1")
  inspect(findings[0].rule_id, content="image_pull_secret")
}

///|
test "probe_fail fires on typed Unhealthy event" {
  let raw = @json.parse(PROBE_POD)
  let events = [
    event(
      "Unhealthy", "Readiness probe failed: HTTP probe failed with statuscode: 404",
    ),
  ]
  let facts = @rules.PodFacts::from_pod(raw, events~)
  let findings = @rules.run_all(facts)
  inspect(findings.length(), content="1")
  inspect(findings[0].rule_id, content="probe_fail")
}

///|
test "quantity parser handles milli, binary and decimal suffixes" {
  inspect(@rules.parse_quantity("10") == Some(10.0), content="true")
  inspect(@rules.parse_quantity("500m") == Some(0.5), content="true")
  inspect(@rules.parse_quantity("64Mi") == Some(67108864.0), content="true")
  inspect(@rules.parse_quantity("4Gi") == Some(4294967296.0), content="true")
  inspect(@rules.parse_quantity("2G") == Some(2000000000.0), content="true")
  inspect(@rules.parse_quantity("abc") is None, content="true")
  inspect(@rules.quantity_compare("10", "10") == Some(0), content="true")
  inspect(@rules.quantity_compare("11", "10") == Some(1), content="true")
  inspect(@rules.quantity_saturated("10", "10"), content="true")
  inspect(@rules.quota_usage_percent("5", "10") == Some(50), content="true")
  inspect(@rules.quantity_headroom("7", "10") == Some(3.0), content="true")
}

///|
/// Fixture: Deployment whose ReplicaSet cannot create Pods because the
/// namespace quota for `pods` is exhausted. No Pod object exists at all.
const DEPLOYMENT_QUOTA = "{\"metadata\":{\"generation\":1,\"name\":\"payments-api\",\"namespace\":\"prod\",\"uid\":\"dep-1\"},\"spec\":{\"replicas\":2},\"status\":{\"observedGeneration\":1,\"replicas\":0,\"readyReplicas\":0,\"availableReplicas\":0,\"conditions\":[{\"type\":\"Progressing\",\"status\":\"False\",\"reason\":\"ProgressDeadlineExceeded\",\"message\":\"ReplicaSet has timed out progressing\"}]}}"

///|
const REPLICASET_QUOTA = "{\"metadata\":{\"generation\":1,\"name\":\"payments-api-7d9f6b\",\"namespace\":\"prod\",\"uid\":\"rs-1\",\"ownerReferences\":[{\"controller\":true,\"uid\":\"dep-1\",\"kind\":\"Deployment\",\"name\":\"payments-api\"}]},\"spec\":{\"replicas\":2},\"status\":{\"observedGeneration\":1,\"readyReplicas\":0,\"conditions\":[{\"type\":\"ReplicaFailure\",\"status\":\"True\",\"reason\":\"FailedCreate\",\"message\":\"pods \\\"payments-api-7d9f6b-x2k9l\\\" is forbidden: exceeded quota: compute, requested: pods=1, used: pods=10, limited: pods=10\"}]}}"

///|
/// Same ownership, but no ReplicaFailure condition: used to test the
/// quota-at-capacity warning without a corroborated creation failure.
const REPLICASET_HEALTHY = "{\"metadata\":{\"generation\":1,\"name\":\"payments-api-7d9f6b\",\"namespace\":\"prod\",\"uid\":\"rs-1\",\"ownerReferences\":[{\"controller\":true,\"uid\":\"dep-1\",\"kind\":\"Deployment\",\"name\":\"payments-api\"}]},\"spec\":{\"replicas\":2},\"status\":{\"observedGeneration\":1,\"readyReplicas\":0}}"

///|
const QUOTA_COMPUTE = "{\"metadata\":{\"name\":\"compute\"},\"status\":{\"hard\":{\"pods\":\"10\",\"requests.cpu\":\"4\"},\"used\":{\"pods\":\"10\",\"requests.cpu\":\"4\"}}}"

///|
fn workload_fixture_facts(
  replicaset_raw : Json,
  quota_raw : Json,
  events : Array[@rules.EventFact],
  pod_count~ : Int32 = 0,
  pods_status~ : @rules.ListStatus = @snapshot.Available,
  events_status~ : @rules.ListStatus = @snapshot.Available,
) -> @rules.WorkloadFacts raise {
  let quotas = match @rules.QuotaFact::from_json(quota_raw) {
    Some(quota) => [quota]
    None => []
  }
  let dep = @json.parse(DEPLOYMENT_QUOTA)
  let rs = @json.parse(replicaset_raw.stringify())
  if pod_count == 1 {
    for raw in [dep, rs] {
      if raw is Object(fields) && fields.get("status") is Some(Object(status)) {
        status["replicas"] = Json::number(1.0)
      }
    }
  }
  @rules.WorkloadFacts::from_deployment(
    dep,
    [rs],
    events~,
    quotas~,
    pod_count~,
    pods_status~,
    events_status~,
  )
}

///|
fn quota_fixture_facts(
  events : Array[@rules.EventFact],
) -> @rules.WorkloadFacts raise {
  workload_fixture_facts(
    @json.parse(REPLICASET_QUOTA),
    @json.parse(QUOTA_COMPUTE),
    events,
  )
}

///|
test "Pod observations distinguish exact totals from lower bounds" {
  let rs = @json.parse(REPLICASET_HEALTHY)
  let quota = @json.parse(QUOTA_COMPUTE)
  let zero = workload_fixture_facts(rs, quota, [])
  let one = workload_fixture_facts(rs, quota, [], pod_count=1)
  let partial = workload_fixture_facts(
    rs,
    quota,
    [],
    pod_count=1,
    pods_status=@snapshot.Truncated(1),
  )
  inspect(zero.pod_observation() is Zero, content="true")
  inspect(one.pod_observation() is Positive(1), content="true")
  inspect(partial.pod_observation() is Unknown(1), content="true")
}

///|
test "empty lists require controller evidence before reporting zero" {
  for
    state in [
      "{}", "{\"observedGeneration\":1}", "{\"replicas\":0}", "{\"replicas\":0,\"observedGeneration\":1}",
    ] {
    let dep = @json.parse(
      (
        $|{"metadata":{"uid":"dep","generation":1},"spec":{"replicas":2},"status":\{state}}
      ),
    )
    let facts = @rules.WorkloadFacts::from_deployment(
      dep,
      [],
      events=[],
      quotas=[],
      pod_count=0,
      pods_status=@snapshot.Empty,
      events_status=@snapshot.Empty,
    )
    inspect(
      facts.pod_missing ==
      (state == "{\"replicas\":0,\"observedGeneration\":1}"),
      content="true",
    )
  }
}

///|
test "subset zeros, conditions and failed creates cannot certify zero" {
  for field in ["readyReplicas", "availableReplicas", "updatedReplicas"] {
    let dep = @json.parse(
      (
        $|{"metadata":{"uid":"dep"},"spec":{"replicas":2},"status":{"\{field}":0}}
      ),
    )
    let rs = @json.parse(
      (
        #|{"metadata":{"uid":"rs","ownerReferences":[{"controller":true,"kind":"Deployment","uid":"dep"}]},
        #| "status":{"fullyLabeledReplicas":0,"conditions":[{"type":"ReplicaFailure","status":"True","reason":"FailedCreate"}]}}
      ),
    )
    let facts = @rules.WorkloadFacts::from_deployment(
      dep,
      [rs],
      events=[event("FailedCreate", "rejected")],
      quotas=[],
      pod_count=0,
      pods_status=@snapshot.Empty,
      events_status=@snapshot.Available,
    )
    inspect(facts.pod_observation() is Unknown(0), content="true")
  }
}

///|
test "only matching per-object generations can corroborate explicit zero totals" {
  for (dep_seen, rs_seen) in [(3, 2), (2, 2), (3, 1), (2, 1), (4, 2), (3, 3)] {
    let dep = @json.parse(
      (
        $|{"metadata":{"uid":"dep","generation":3},"spec":{"replicas":3},"status":{"observedGeneration":\{dep_seen},"replicas":0}}
      ),
    )
    let rs = @json.parse(
      (
        $|{"metadata":{"uid":"new","ownerReferences":[{"controller":true,"kind":"Deployment","uid":"dep"}],"generation":2},"spec":{"replicas":3},"status":{"observedGeneration":\{rs_seen},"replicas":0}}
      ),
    )
    let facts = @rules.WorkloadFacts::from_deployment(
      dep,
      [rs],
      events=[],
      quotas=[],
      pod_count=0,
      pods_status=@snapshot.Empty,
      events_status=@snapshot.Empty,
    )
    let current = dep_seen == 3 && rs_seen == 2
    inspect(facts.pod_missing == current, content="true")
    inspect((facts.pod_observation() is Unknown(0)) == !current, content="true")
  }
}

///|
test "deleting either or both generation fields cannot restore a zero verdict" {
  for meta in ["", ",\"generation\":3"] {
    for seen in ["", ",\"observedGeneration\":2"] {
      let dep = @json.parse(
        (
          $|{"metadata":{"uid":"dep"\{meta}},"spec":{"replicas":3},"status":{"replicas":0\{seen}}}
        ),
      )
      let facts = @rules.WorkloadFacts::from_deployment(
        dep,
        [],
        events=[],
        quotas=[],
        pod_count=0,
        pods_status=@snapshot.Empty,
        events_status=@snapshot.Empty,
      )
      inspect(facts.pod_observation() is Unknown(0), content="true")
      inspect(facts.pod_missing, content="false")
    }
  }
}

///|
test "multiple RS totals cannot replace the Deployment total during a rollout" {
  let dep = @json.parse(
    (
      #|{"metadata":{"uid":"dep"},"spec":{"replicas":2}}
    ),
  )
  let rs = @json.parse(
    (
      #|{"metadata":{"uid":"a","ownerReferences":[{"controller":true,"kind":"Deployment","uid":"dep"}]},"spec":{"replicas":1},"status":{"replicas":0}}
    ),
  )
  for status in ["{}", "{\"replicas\":1}", "{\"replicas\":0}"] {
    let other = @json.parse(
      (
        $|{"metadata":{"uid":"b","ownerReferences":[{"controller":true,"kind":"Deployment","uid":"dep"}]},"spec":{"replicas":1},"status":\{status}}
      ),
    )
    let facts = @rules.WorkloadFacts::from_deployment(
      dep,
      [rs, other],
      events=[],
      quotas=[],
      pod_count=0,
      pods_status=@snapshot.Empty,
      events_status=@snapshot.Empty,
    )
    inspect(facts.pod_observation() is Unknown(0), content="true")
  }
}

///|
test "desired coverage alone never excludes a missing older RS" {
  let dep = @json.parse(
    (
      #|{"metadata":{"uid":"dep"},"spec":{"replicas":3}}
    ),
  )
  for desired in [0, 1, 2, 3, 4] {
    let rs = @json.parse(
      (
        $|{"metadata":{"uid":"new","ownerReferences":[{"controller":true,"kind":"Deployment","uid":"dep"}]},"spec":{"replicas":\{desired}},"status":{"replicas":0}}
      ),
    )
    let facts = @rules.WorkloadFacts::from_deployment(
      dep,
      [rs],
      events=[],
      quotas=[],
      pod_count=0,
      pods_status=@snapshot.Empty,
      events_status=@snapshot.Empty,
    )
    inspect(facts.pod_observation() is Unknown(0), content="true")
  }
}

///|
test "terminating counts need matching evidence per RS and never increase active counts" {
  let dep = @json.parse(
    (
      #|{"metadata":{"uid":"dep"},"spec":{"replicas":1},"status":{"replicas":0,"terminatingReplicas":1}}
    ),
  )
  let rs = @json.parse(
    (
      #|{"metadata":{"uid":"rs","ownerReferences":[{"controller":true,"kind":"Deployment","uid":"dep"}]},"spec":{"replicas":1},"status":{"replicas":0,"terminatingReplicas":1}}
    ),
  )
  for id in ["rs", "foreign"] {
    let deleting : Map[String, Int32] = Map([])
    deleting[id] = 1
    let facts = @rules.WorkloadFacts::from_deployment(
      dep,
      [rs],
      events=[],
      quotas=[],
      pod_count=1,
      observations_by_rs={ "rs": { active: 0, ready: 0, unknown: 0, } },
      terminating_by_rs=deleting,
      pods_status=@snapshot.Available,
      events_status=@snapshot.Empty,
    )
    inspect(
      (facts.pod_observation() is Positive(1)) == (id == "rs"),
      content="true",
    )
  }
}

///|
test "terminal-only observations need independent proof of zero non-terminal Pods" {
  for
    status in [
      "{\"observedGeneration\":1,\"replicas\":0}", "{\"observedGeneration\":1}",
      "{\"replicas\":0}", "{}",
    ] {
    let dep = @json.parse(
      "{\"metadata\":{\"uid\":\"dep\",\"generation\":1},\"spec\":{\"replicas\":2},\"status\":" +
      status +
      "}",
    )
    let facts = @rules.WorkloadFacts::from_deployment(
      dep,
      [],
      events=[],
      quotas=[],
      pod_count=1,
      non_terminal_pod_count=0,
      pods_status=@snapshot.Available,
      events_status=@snapshot.Empty,
    )
    inspect(facts.pod_missing, content="false")
    assert_eq(
      facts.pod_observation() is Positive(1),
      status.contains("observedGeneration") && status.contains("replicas"),
    )
  }
}

///|
test "a retained terminal Pod cannot satisfy the Deployment replica count" {
  let dep = @json.parse(
    (
      #|{"metadata":{"uid":"dep"},"spec":{"replicas":2},"status":{"replicas":1}}
    ),
  )
  let facts = @rules.WorkloadFacts::from_deployment(
    dep,
    [],
    events=[],
    quotas=[],
    pod_count=1,
    non_terminal_pod_count=0,
    pods_status=@snapshot.Available,
    events_status=@snapshot.Empty,
  )
  inspect(facts.pod_observation() is Unknown(1), content="true")
  inspect(facts.pod_missing, content="false")
}

///|
test "a Ready deficit is distinct from a missing condition" {
  let dep = @json.parse(
    (
      #|{"metadata":{"uid":"dep"},"spec":{"replicas":2},"status":{"readyReplicas":2}}
    ),
  )
  let rs = @json.parse(
    (
      #|{"metadata":{"uid":"rs","ownerReferences":[{"controller":true,"kind":"Deployment","uid":"dep"}]}}
    ),
  )
  for unknown in [0, 1] {
    let facts = @rules.WorkloadFacts::from_deployment(
      dep,
      [rs],
      events=[],
      quotas=[],
      pod_count=2,
      non_terminal_pod_count=2,
      observations_by_rs={ "rs": { active: 2, ready: 1, unknown, } },
      pods_status=@snapshot.Available,
      events_status=@snapshot.Empty,
    )
    inspect(
      (facts.pod_observation() is Unknown(2)) == (unknown == 0),
      content="true",
    )
  }
}

///|
test "availability and rollout clamp and round the same budget" {
  let quarter = Json::string("25%")
  let zero = Json::number(0)
  inspect(
    @rules.resolve_rolling_budget(2, quarter, quarter) is Some((1, 0)),
    content="true",
  )
  inspect(
    @rules.resolve_rolling_budget(1, zero, quarter) is Some((0, 1)),
    content="true",
  )
  inspect(
    @rules.resolve_rolling_budget(2, quarter, Json::number(3)) is Some((1, 2)),
    content="true",
  )
  inspect(@rules.resolve_rolling_budget(2, zero, zero) is None, content="true")
}

///|
test "current creation denial corroborates only full payloads on retries" {
  let condition : @rules.ConditionFact = {
    type_: "ReplicaFailure",
    status: "True",
    reason: "FailedCreate",
    message: "pods \"web-new\" is forbidden: policy denied",
  }
  let retry = event(
    "FailedCreate",
    "Error creating: pods \"web-old\" is forbidden: policy denied",
    kind="ReplicaSet",
  )
  assert_true(condition.corroborates_creation(retry))
  assert_false(
    condition.corroborates_creation({
      ..retry,
      message: "unrelated policy denied",
    }),
  )
  assert_false(
    condition.corroborates_creation({
      ..retry,
      message: "prefix " + condition.message,
    }),
  )
  assert_false(
    condition.corroborates_creation({ ..retry, reason: "FailedScheduling", }),
  )
  let inactive = { ..condition, status: "False", }
  assert_false(inactive.corroborates_creation(retry))
  let empty = { ..condition, message: "", }
  assert_false(empty.corroborates_creation({ ..retry, message: "", }))
}

///|
test "quota scenario: missing Pod is explained by quota + FailedCreate" {
  let events = [
    event(
      "FailedCreate",
      "pods \"payments-api-7d9f6b-x2k9l\" is forbidden: exceeded quota: compute, requested: pods=1, used: pods=10, limited: pods=10",
      kind="ReplicaSet",
      name="payments-api-7d9f6b",
      count=3,
    ),
  ]
  let facts = quota_fixture_facts(events)
  inspect(facts.pod_missing, content="true")
  inspect(facts.replicasets.length(), content="1")
  let findings = @rules.run_all_workload(facts)
  let ids = []
  for finding in findings {
    ids.push(finding.rule_id)
  }
  inspect(list_contains(ids, "quota_exceeded"), content="true")
  inspect(list_contains(ids, "replicaset_create_failed"), content="true")
  inspect(list_contains(ids, "workload_no_pods"), content="true")
  inspect(list_contains(ids, "quota_at_capacity"), content="false")
  inspect(findings[0].rule_id, content="quota_exceeded")
  inspect(findings[0].confidence == 0.98, content="true")
  inspect(findings[0].detail.contains("≥12"), content="true")
  inspect(findings[0].detail.contains("还差 2"), content="true")
  let evidence = findings[0].evidence.join("\n")
  inspect(evidence.contains("used=\"10\""), content="true")
  inspect(evidence.contains("hard=\"10\""), content="true")
  inspect(evidence.contains("FailedCreate"), content="true")
}

///|
test "pods recommendation counts only missing replicas" {
  let events = [
    event(
      "FailedCreate",
      "pods is forbidden: exceeded quota: compute",
      kind="ReplicaSet",
      name="payments-api-7d9f6b",
    ),
  ]
  let facts = workload_fixture_facts(
    @json.parse(REPLICASET_QUOTA),
    @json.parse(QUOTA_COMPUTE),
    events,
    pod_count=1,
  )
  let findings = @rules.run_all_workload(facts)
  inspect(findings[0].rule_id, content="quota_exceeded")
  inspect(findings[0].detail.contains("还差 1"), content="true")
  inspect(findings[0].detail.contains("≥11"), content="true")
}

///|
test "saturation and zero Pods do not establish quota as a cause" {
  let facts = workload_fixture_facts(
    @json.parse(REPLICASET_HEALTHY),
    @json.parse(QUOTA_COMPUTE),
    [],
    pod_count=0,
  )
  let ids = finding_rule_ids(facts)
  inspect(list_contains(ids, "quota_exceeded"), content="false")
  inspect(list_contains(ids, "quota_at_capacity"), content="true")
  inspect(list_contains(ids, "workload_no_pods"), content="true")
}

///|
test "quota_at_capacity fires without a creation failure" {
  let facts = workload_fixture_facts(
    @json.parse(REPLICASET_HEALTHY),
    @json.parse(QUOTA_COMPUTE),
    [],
    pod_count=2,
  )
  let findings = @rules.run_all_workload(facts)
  let ids = []
  for finding in findings {
    ids.push(finding.rule_id)
  }
  inspect(list_contains(ids, "quota_at_capacity"), content="true")
  inspect(list_contains(ids, "quota_exceeded"), content="false")
}

///|
test "quota below hard limit does not fire" {
  let facts = workload_fixture_facts(
    @json.parse(REPLICASET_HEALTHY),
    @json.parse(
      "{\"metadata\":{\"name\":\"compute\"},\"status\":{\"hard\":{\"pods\":\"10\"},\"used\":{\"pods\":\"7\"}}}",
    ),
    [],
    pod_count=2,
  )
  let findings = @rules.run_all_workload(facts)
  let ids = []
  for finding in findings {
    ids.push(finding.rule_id)
  }
  inspect(list_contains(ids, "quota_at_capacity"), content="false")
  inspect(list_contains(ids, "quota_exceeded"), content="false")
}

///|
test "LimitRange rejection is distinguished from quota exhaustion" {
  let facts = workload_fixture_facts(
    @json.parse(REPLICASET_HEALTHY),
    @json.parse(
      "{\"metadata\":{\"name\":\"compute\"},\"status\":{\"hard\":{},\"used\":{}}}",
    ),
    [
      event(
        "FailedCreate",
        "pods \"x\" is forbidden: maximum cpu usage per Container is 1, but limit is 2",
        kind="ReplicaSet",
        name="payments-api-7d9f6b",
      ),
    ],
  )
  let findings = @rules.run_all_workload(facts)
  let ids = []
  for finding in findings {
    ids.push(finding.rule_id)
  }
  inspect(list_contains(ids, "limitrange_reject"), content="true")
}

///|
test "EventFact parses typed reason and involvedObject" {
  let raw = @json.parse(
    "{\"reason\":\"FailedCreate\",\"message\":\"exceeded quota\",\"type\":\"Warning\",\"count\":7,\"lastTimestamp\":\"2026-11-16T09:00:00Z\",\"involvedObject\":{\"kind\":\"ReplicaSet\",\"name\":\"app-6f7\"}}",
  )
  let parsed = @rules.EventFact::from_json(raw).unwrap()
  inspect(parsed.reason, content="FailedCreate")
  inspect(parsed.kind, content="ReplicaSet")
  inspect(parsed.name, content="app-6f7")
  inspect(parsed.count, content="7")
  inspect(parsed.text().contains("×7"), content="true")
}

///|
/// Fixture: unsaturated quota with 3 of 10 Pods in use.
const QUOTA_COMPUTE_UNSATURATED = "{\"metadata\":{\"name\":\"compute\"},\"status\":{\"hard\":{\"pods\":\"10\"},\"used\":{\"pods\":\"3\"}}}"

///|
/// Fixture: ReplicaFailure with a plain message that never mentions quota —
/// the cause could be LimitRange, a webhook or RBAC instead.
const REPLICASET_PLAIN_FAILURE = "{\"metadata\":{\"generation\":1,\"name\":\"payments-api-7d9f6b\",\"namespace\":\"prod\",\"uid\":\"rs-1\",\"ownerReferences\":[{\"controller\":true,\"uid\":\"dep-1\",\"kind\":\"Deployment\",\"name\":\"payments-api\"}]},\"spec\":{\"replicas\":2},\"status\":{\"observedGeneration\":1,\"readyReplicas\":0,\"conditions\":[{\"type\":\"ReplicaFailure\",\"status\":\"True\",\"reason\":\"FailedCreate\",\"message\":\"Error creating pod\"}]}}"

///|
fn finding_rule_ids(facts : @rules.WorkloadFacts) -> Array[String] {
  let ids = []
  for finding in @rules.run_all_workload(facts) {
    ids.push(finding.rule_id)
  }
  ids
}

///|
test "bare forbidden message does not corroborate quota_exceeded" {
  let events = [
    event(
      "FailedCreate",
      "pods \"payments-api-7d9f6b-x2k9l\" is forbidden: cannot create in namespace prod",
      kind="ReplicaSet",
      name="payments-api-7d9f6b",
      count=2,
    ),
  ]
  let facts = workload_fixture_facts(
    @json.parse(REPLICASET_PLAIN_FAILURE),
    @json.parse(QUOTA_COMPUTE_UNSATURATED),
    events,
  )
  let ids = finding_rule_ids(facts)
  inspect(list_contains(ids, "quota_exceeded"), content="false")
  // The creation failure itself is still reported as a mechanism finding.
  inspect(list_contains(ids, "replicaset_create_failed"), content="true")
}

///|
test "ReplicaFailure without quota wording does not corroborate quota_exceeded" {
  let facts = workload_fixture_facts(
    @json.parse(REPLICASET_PLAIN_FAILURE),
    @json.parse(QUOTA_COMPUTE_UNSATURATED),
    [],
  )
  let ids = finding_rule_ids(facts)
  inspect(list_contains(ids, "quota_exceeded"), content="false")
  inspect(list_contains(ids, "replicaset_create_failed"), content="true")
}

///|
test "plain FailedCreate event alone does not claim quota exhaustion" {
  let events = [
    event(
      "FailedCreate",
      "Error creating pod",
      kind="ReplicaSet",
      name="payments-api-7d9f6b",
      count=1,
    ),
  ]
  let facts = workload_fixture_facts(
    @json.parse(REPLICASET_PLAIN_FAILURE),
    @json.parse(QUOTA_COMPUTE_UNSATURATED),
    events,
  )
  let ids = finding_rule_ids(facts)
  inspect(list_contains(ids, "quota_exceeded"), content="false")
}

///|
test "explicit quota denial in a ReplicaFailure condition is enough to attribute" {
  let facts = quota_fixture_facts([])
  let ids = finding_rule_ids(facts)
  inspect(list_contains(ids, "quota_exceeded"), content="true")
}

///|
test "unavailable Pods list suppresses no-pods claim, yields insufficient_evidence" {
  let events = [
    event(
      "FailedCreate",
      "pods \"payments-api-7d9f6b-x2k9l\" is forbidden: exceeded quota: compute",
      kind="ReplicaSet",
      name="payments-api-7d9f6b",
      count=3,
    ),
  ]
  let facts = workload_fixture_facts(
    @json.parse(REPLICASET_QUOTA),
    @json.parse(QUOTA_COMPUTE),
    events,
    pods_status=@snapshot.Unavailable("RBAC: pods list forbidden"),
  )
  let ids = finding_rule_ids(facts)
  // The quota root cause still stands on its own (event + status.used).
  inspect(list_contains(ids, "quota_exceeded"), content="true")
  // But the pod-count claim is gone, replaced by an explicit downgrade.
  inspect(list_contains(ids, "workload_no_pods"), content="false")
  inspect(list_contains(ids, "insufficient_evidence"), content="true")
}

///|
test "truncated Pods list is not evidence of zero Pods" {
  let facts = workload_fixture_facts(
    @json.parse(REPLICASET_PLAIN_FAILURE),
    @json.parse(QUOTA_COMPUTE_UNSATURATED),
    [],
    pods_status=@snapshot.Truncated(37),
  )
  let ids = finding_rule_ids(facts)
  inspect(list_contains(ids, "workload_no_pods"), content="false")
  inspect(list_contains(ids, "insufficient_evidence"), content="true")
}

///|
test "empty-but-usable Pods list still supports the missing-pod claim" {
  let facts = quota_fixture_facts([])
  let ids = finding_rule_ids(facts)
  inspect(list_contains(ids, "workload_no_pods"), content="true")
  inspect(list_contains(ids, "insufficient_evidence"), content="false")
}

///|
test "partial totals need current counters from both controller levels" {
  let dep = @json.parse(
    (
      #|{"metadata":{"uid":"dep","generation":1},"spec":{"replicas":3},"status":{"observedGeneration":1,"replicas":1}}
    ),
  )
  let rs = @json.parse(
    (
      #|{"metadata":{"uid":"rs","generation":1,"ownerReferences":[{"controller":true,"kind":"Deployment","uid":"dep"}]},"status":{"observedGeneration":1,"replicas":1}}
    ),
  )
  for obj in [dep, rs] {
    guard obj is Object(o) && o.get("status") is Some(Object(status)) else {
      fail("fixture")
    }
    for key in ["replicas", "observedGeneration"] {
      for value in [None, Some(0), Some(2), Some(1)] {
        match value {
          None => status.remove(key)
          Some(n) => status[key] = Json::number(n.to_double())
        }
        let facts = @rules.WorkloadFacts::from_deployment(
          dep,
          [rs],
          events=[],
          quotas=[],
          pod_count=1,
          pods_status=@snapshot.Available,
          events_status=@snapshot.Empty,
        )
        assert_eq(facts.pod_observation() is Unknown(1), value != Some(1))
      }
    }
  }
}

///|
test "unknown desired replicas are distinct from explicit zero and positive targets" {
  for
    (spec, expected) in [
      ("", None),
      ("\"spec\":{},", None),
      ("\"spec\":{\"replicas\":null},", None),
      ("\"spec\":{\"replicas\":3},", Some(3)),
      ("\"spec\":{\"replicas\":0},", Some(0)),
    ] {
    let dep = @json.parse(
      (
        $|{"metadata":{"uid":"dep","generation":1},\{spec}"status":{"replicas":0,"observedGeneration":1}}
      ),
    )
    let facts = @rules.WorkloadFacts::from_deployment(
      dep,
      [],
      events=[],
      quotas=[],
      pod_count=0,
      pods_status=@snapshot.Empty,
      events_status=@snapshot.Empty,
    )
    assert_eq(facts.pod_observation() is Unknown(0), expected is None)
    assert_eq(facts.pod_missing, expected == Some(3))
  }
}

///|
test "quota disagreement suppresses estimates but preserves verified Pod counts and denials" {
  let facts = workload_fixture_facts(
    @json.parse(REPLICASET_QUOTA),
    @json.parse(QUOTA_COMPUTE),
    [],
    pod_count=1,
  )
  for (limit, valid) in [("10", true), ("11", false), ("invalid", false)] {
    let raw = @json.parse(
      (
        $|{"metadata":{"name":"compute","namespace":"prod"},"spec":{"hard":{"pods":"\{limit}"}}}
      ),
    )
    let results = @rules.run_snapshot_workload(facts, [raw])
    assert_eq(results[0].rule_id, "quota_exceeded")
    assert_eq(results[0].detail.contains("hard ≥11"), valid)
    assert_eq(
      results.iter().any(fn(f) { f.rule_id == "insufficient_evidence" }),
      !valid,
    )
    inspect(facts.pod_observation() is Positive(1), content="true")
  }
  let low = workload_fixture_facts(
    @json.parse(REPLICASET_QUOTA),
    @json.parse(
      (
        #|{"metadata":{"name":"compute"},"status":{"hard":{"pods":"0"},"used":{"pods":"0"}}}
      ),
    ),
    [],
    pod_count=1,
  )
  let results = @rules.run_all_workload(low)
  assert_eq(results[0].rule_id, "quota_exceeded")
  assert_eq(results[0].detail.contains("hard ≥"), false)
  assert_true(
    results.iter().any(fn(f) { f.rule_id == "insufficient_evidence" }),
  )
}

///|
test "namespace usage and quota identity gate only quota corroboration" {
  let facts = workload_fixture_facts(
    @json.parse(REPLICASET_QUOTA),
    @json.parse(QUOTA_COMPUTE),
    [],
    pod_count=1,
  )
  let valid = @json.parse(
    (
      #|{"metadata":{"name":"compute","namespace":"prod"},"spec":{"hard":{"pods":"10"}}}
    ),
  )
  let foreign = @json.parse(
    (
      #|{"metadata":{"name":"compute","namespace":"other"},"spec":{"hard":{"pods":"10"}}}
    ),
  )
  for
    (items, minimum, allowed) in [
      ([valid], 10, true),
      ([valid], 11, false),
      ([foreign], 1, false),
      ([valid, foreign], 1, false),
      ([foreign, valid], 1, false),
    ] {
    let results = @rules.run_snapshot_workload(
      facts,
      items,
      namespace_minimum=minimum,
    )
    assert_eq(results[0].rule_id, "quota_exceeded")
    assert_eq(results[0].detail.contains("hard ≥11"), allowed)
    assert_eq(
      results.iter().any(fn(f) { f.rule_id == "insufficient_evidence" }),
      !allowed,
    )
  }
}

///|
test "unknown namespace usage blocks estimates without changing target counts" {
  let facts = workload_fixture_facts(
    @json.parse(REPLICASET_QUOTA),
    @json.parse(QUOTA_COMPUTE),
    [],
    pod_count=1,
  )
  let quota = @json.parse(
    (
      #|{"metadata":{"name":"compute","namespace":"prod"},"spec":{"hard":{"pods":"10"}}}
    ),
  )
  for path in ["status.phase", "metadata.namespace"] {
    let gap : @rules.Evidence = {
      source: "snapshot",
      resource_kind: "Pod",
      object_name: "job",
      field_path: path,
      observed_value: "null",
      observed_at: None,
      resource_version: None,
    }
    let findings = @rules.run_snapshot_workload(facts, [quota], namespace_gaps=[
      gap,
    ])
    assert_eq(findings[0].rule_id, "quota_exceeded")
    assert_false(findings[0].detail.contains("hard ≥"))
    assert_true(
      findings
      .iter()
      .any(fn(f) {
        f.rule_id == "insufficient_evidence" &&
        f.evidence_refs
        .iter()
        .any(fn(r) { r.field_path == path && r.object_name == "job" })
      }),
    )
    assert_true(facts.pod_observation() is Positive(1))
  }
}

///|
test "controller selection ignores dependencies in either order" {
  let control =
    #|{"uid":"c","kind":"ReplicaSet","controller":true}
  let extra =
    #|{"uid":"x","kind":"ReplicaSet","controller":false}
  let implicit =
    #|{"uid":"x","kind":"ReplicaSet"}
  for
    refs in [
      control,
      "\{extra},\{control}",
      "\{control},\{extra}",
      "\{implicit},\{control}",
    ] {
    let obj = @json.parse(
      (
        $|{"metadata":{"ownerReferences":[\{refs}]}}
      ),
    )
    assert_eq(@rules.controller_uid(obj, "ReplicaSet"), Some("c"))
    assert_eq(@rules.controller_uid(obj, "Deployment"), None)
    assert_false(@rules.owned_by_uid(obj, "x"))
    assert_true(@rules.owned_by_uid(obj, "c"))
  }
}

///|
test "ordinary, omitted, malformed and competing flags never prove control" {
  for flags in ["false", "null", "1", "\"true\""] {
    let obj = @json.parse(
      (
        $|{"metadata":{"ownerReferences":[{"uid":"x","kind":"Deployment","controller":\{flags}}]}}
      ),
    )
    assert_false(@rules.owned_by_uid(obj, "x"))
    assert_true(@rules.controller_owner(obj) is UncertainController)
  }
  let legacy = @json.parse(
    (
      #|{"metadata":{"ownerReferences":[{"uid":"x","kind":"Deployment"}]}}
    ),
  )
  assert_false(@rules.owned_by_uid(legacy, "x"))
}

///|
test "even a duplicate controller UID cannot break a controller tie" {
  let raw = @json.parse(
    (
      #|{"metadata":{"ownerReferences":[
      #| {"controller":true,"uid":"r","kind":"ReplicaSet"},
      #| {"controller":true,"uid":"r","kind":"ReplicaSet"}]}}
    ),
  )
  assert_true(@rules.controller_owner(raw) is UncertainController)
  assert_eq(@rules.controller_uid(raw, "ReplicaSet"), None)
}

///|
test "event matching requires two valid UIDs and respects both namespaces" {
  let event = @json.parse(
    (
      #|{"metadata":{"namespace":"prod"},"involvedObject":{"kind":"ReplicaSet","name":"api","uid":"r"}}
    ),
  )
  let matches = fn(uid : String?) {
    @rules.event_matches_object(
      event,
      ns="prod",
      kind="ReplicaSet",
      name="api",
      uid?,
    )
  }
  for uid in [None, Some(""), Some(" "), Some("old")] {
    inspect(matches(uid), content="false")
  }
  inspect(matches(Some("r")), content="true")
  inspect(
    @rules.event_matches_object(
      event,
      ns="other",
      kind="ReplicaSet",
      name="api",
      uid="r",
    ),
    content="false",
  )
}

///|
test "Deployment event cannot name-match a missing or malformed UID" {
  for value in ["null", "1", "\"\"", "\" \"", "\"d \""] {
    let event = @json.parse(
      (
        $|{"involvedObject":{"kind":"Deployment","name":"web","uid":\{value}}}
      ),
    )
    inspect(
      @rules.event_matches_object(
        event,
        ns="prod",
        kind="Deployment",
        name="web",
        uid="d",
      ),
      content="false",
    )
  }
}
