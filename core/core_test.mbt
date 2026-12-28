///|
/// Offline snapshot: Deployment -> ReplicaSet -> zero Pods, with a saturated
/// quota and a FailedCreate event. No cluster, no kubemoon, no LLM.
const WORKLOAD_SNAPSHOT = "{\"ns\":\"prod\",\"target_kind\":\"Deployment\",\"target_name\":\"payments-api\",\"deployment\":{\"metadata\":{\"generation\":1,\"name\":\"payments-api\",\"namespace\":\"prod\",\"uid\":\"dep-1\"},\"spec\":{\"replicas\":2},\"status\":{\"observedGeneration\":1,\"replicas\":0,\"readyReplicas\":0,\"availableReplicas\":0}},\"replicasets\":[{\"metadata\":{\"generation\":1,\"name\":\"payments-api-7d9f6b\",\"namespace\":\"prod\",\"uid\":\"rs-1\",\"ownerReferences\":[{\"controller\":true,\"uid\":\"dep-1\",\"kind\":\"Deployment\",\"name\":\"payments-api\"}]},\"spec\":{\"replicas\":2},\"status\":{\"observedGeneration\":1,\"replicas\":0,\"readyReplicas\":0,\"conditions\":[{\"type\":\"ReplicaFailure\",\"status\":\"True\",\"reason\":\"FailedCreate\",\"message\":\"exceeded quota: compute, requested: pods=1, used: pods=10, limited: pods=10\"}]}}],\"pods\":[],\"events\":[{\"reason\":\"FailedCreate\",\"message\":\"exceeded quota: compute, requested: pods=1, used: pods=10, limited: pods=10\",\"type\":\"Warning\",\"count\":3,\"involvedObject\":{\"kind\":\"ReplicaSet\",\"name\":\"payments-api-7d9f6b\",\"uid\":\"rs-1\"}}],\"quotas\":[{\"metadata\":{\"name\":\"compute\",\"namespace\":\"prod\"},\"status\":{\"hard\":{\"pods\":\"10\"},\"used\":{\"pods\":\"10\"}}}],\"notes\":[\"fixture\"]}"

///|
const POD_SNAPSHOT = "{\"ns\":\"prod\",\"target_kind\":\"Pod\",\"target_name\":\"api-0\",\"pod\":{\"metadata\":{\"name\":\"api-0\",\"namespace\":\"prod\"},\"spec\":{\"containers\":[{\"resources\":{\"limits\":{\"memory\":\"256Mi\"}}}]},\"status\":{\"phase\":\"Running\",\"containerStatuses\":[{\"restartCount\":4,\"state\":{\"waiting\":{\"reason\":\"CrashLoopBackOff\"}},\"lastState\":{\"terminated\":{\"reason\":\"OOMKilled\",\"exitCode\":137}}}]}},\"events\":[],\"notes\":[]}"

///|
fn list_contains(values : Array[String], target : String) -> Bool {
  for value in values {
    if value == target {
      return true
    }
  }
  false
}

///|
fn finding_ids(findings : Array[@rules.Finding]) -> Array[String] {
  let ids : Array[String] = []
  for finding in findings {
    ids.push(finding.rule_id)
  }
  ids
}

///|
test "offline workload snapshot yields the quota causal chain" {
  let snapshot = @snapshot.ClusterSnapshot::from_json(
    @json.parse(WORKLOAD_SNAPSHOT),
  ).unwrap()
  let result = @core.diagnose(snapshot)
  inspect(result.diagnosis.target_kind, content="Deployment")
  inspect(result.diagnosis.target, content="payments-api")
  inspect(result.workload_facts is Some(_), content="true")
  let ids = finding_ids(result.diagnosis.findings)
  inspect(list_contains(ids, "quota_exceeded"), content="true")
  inspect(list_contains(ids, "replicaset_create_failed"), content="true")
  inspect(list_contains(ids, "workload_no_pods"), content="true")
  inspect(list_contains(ids, "quota_at_capacity"), content="false")
  inspect(result.diagnosis.notes.length(), content="1")
}

///|
test "unresolved ReplicaSet identity cannot establish a zero count" {
  let input = @json.parse(
    (
      #|{"ns":"prod","target_kind":"Deployment","target_name":"web",
      #| "deployment":{"metadata":{"uid":"d","name":"web"},"spec":{"replicas":2}},
      #| "replicasets":[],"pods":[{"metadata":{"uid":"p","ownerReferences":[{"controller":true,"uid":"lost","kind":"ReplicaSet"}]}}],
      #| "events":[],"quotas":[]}
    ),
  )
  let result = @core.diagnose(
    @snapshot.ClusterSnapshot::from_json(input).unwrap(),
  )
  let ids = finding_ids(result.diagnosis.findings)
  inspect(list_contains(ids, "insufficient_evidence"), content="true")
  inspect(list_contains(ids, "workload_no_pods"), content="false")
}

///|
test "missing Pod phase preserves the object but prevents exact quota counts" {
  let input = @json.parse(
    (
      #|{"ns":"prod","target_kind":"Deployment","target_name":"web",
      #| "deployment":{"metadata":{"uid":"d","name":"web"},"spec":{"replicas":2}},
      #| "replicasets":[{"metadata":{"uid":"r","ownerReferences":[{"controller":true,"kind":"Deployment","uid":"d"}]}}],
      #| "pods":[{"metadata":{"uid":"p","ownerReferences":[{"controller":true,"kind":"ReplicaSet","uid":"r"}]},"status":{}}],
      #| "events":[],"quotas":[]}
    ),
  )
  let result = @core.diagnose(
    @snapshot.ClusterSnapshot::from_json(input).unwrap(),
  )
  let facts = result.workload_facts.unwrap()
  inspect(facts.pod_observation() is Unknown(1), content="true")
  inspect(facts.non_terminal_pod_count, content="0")
  inspect(
    list_contains(
      finding_ids(result.diagnosis.findings),
      "insufficient_evidence",
    ),
    content="true",
  )
}

///|
test "UID validation never trims a malformed owner into a match" {
  for uid in ["", " ", "\t", " a", "a b", "a\n"] {
    inspect(@rules.valid_uid(uid), content="false")
  }
  inspect(@rules.valid_uid("rs-1"), content="true")
}

///|
test "offline Pod snapshot yields runtime findings" {
  let snapshot = @snapshot.ClusterSnapshot::from_json(@json.parse(POD_SNAPSHOT)).unwrap()
  let result = @core.diagnose(snapshot)
  inspect(result.diagnosis.target_kind, content="Pod")
  inspect(result.diagnosis.phase, content="Running")
  inspect(result.pod_facts is Some(_), content="true")
  let ids = finding_ids(result.diagnosis.findings)
  inspect(list_contains(ids, "oomkilled_limit"), content="true")
}

///|
test "Pod snapshot with no Pod object keeps the missing-object note" {
  let snapshot = @snapshot.ClusterSnapshot::from_json(
    @json.parse(
      "{\"ns\":\"prod\",\"target_kind\":\"Pod\",\"target_name\":\"gone\",\"events\":[]}",
    ),
  ).unwrap()
  let result = @core.diagnose(snapshot)
  inspect(result.diagnosis.target_kind, content="Pod")
  let notes = result.diagnosis.notes.join("\n")
  inspect(notes.contains("不存在"), content="true")
}

///|
test "foreign Pod events are not attributed to the target" {
  let snapshot = @snapshot.ClusterSnapshot::from_json(
    @json.parse(
      "{\"ns\":\"prod\",\"target_kind\":\"Pod\",\"target_name\":\"api-0\",\"pod\":{\"metadata\":{\"name\":\"api-0\",\"namespace\":\"prod\"},\"status\":{\"phase\":\"Running\",\"containerStatuses\":[{\"restartCount\":0,\"state\":{\"running\":{}}}]}},\"events\":[{\"reason\":\"Unhealthy\",\"message\":\"Readiness probe failed\",\"type\":\"Warning\",\"involvedObject\":{\"kind\":\"Pod\",\"name\":\"other-pod\"}}]}",
    ),
  ).unwrap()
  let result = @core.diagnose(snapshot)
  inspect(result.diagnosis.findings.length(), content="0")
}

///|
test "Pod event identity requires matching UIDs even in legacy snapshots" {
  let raw =
    #|{
    #|  "ns": "prod", "target_kind": "Pod", "target_name": "api",
    #|  "pod": {"metadata": {"name": "api", "uid": "current"}, "status": {"phase": "Running"}},
    #|  "events": [
    #|    {"message": "old Pod", "involvedObject": {"kind": "Pod", "name": "api", "namespace": "prod", "uid": "deleted"}},
    #|    {"message": "foreign namespace", "involvedObject": {"kind": "Pod", "name": "api", "namespace": "staging"}},
    #|    {"message": "different kind", "involvedObject": {"kind": "Deployment", "name": "api", "namespace": "prod"}},
    #|    {"message": "current Pod", "involvedObject": {"kind": "Pod", "name": "api", "namespace": "prod", "uid": "current"}},
    #|    {"message": "legacy reference", "involvedObject": {"kind": "Pod", "name": "api"}}
    #|  ]
    #|}
  let snapshot = @snapshot.ClusterSnapshot::from_json(@json.parse(raw)).unwrap()
  let facts = @core.diagnose(snapshot).pod_facts.unwrap()
  inspect(
    facts.events.map(fn(event) { event.message }).join("|"),
    content="current Pod",
  )
}

///|
test "foreign workload events are not attributed to the target" {
  let snapshot = @snapshot.ClusterSnapshot::from_json(
    @json.parse(
      "{\"ns\":\"prod\",\"target_kind\":\"Deployment\",\"target_name\":\"payments-api\",\"deployment\":{\"metadata\":{\"name\":\"payments-api\",\"uid\":\"dep-1\"},\"spec\":{\"replicas\":2},\"status\":{\"readyReplicas\":2}},\"replicasets\":[{\"metadata\":{\"name\":\"payments-api-7d9f6b\",\"namespace\":\"prod\",\"uid\":\"rs-1\",\"ownerReferences\":[{\"controller\":true,\"kind\":\"Deployment\",\"uid\":\"dep-1\"}]},\"spec\":{\"replicas\":2},\"status\":{\"readyReplicas\":2}},{\"metadata\":{\"name\":\"other-workload-abc\",\"uid\":\"rs-other\",\"ownerReferences\":[{\"controller\":true,\"uid\":\"dep-other\",\"kind\":\"Deployment\",\"name\":\"other-workload\"}]},\"spec\":{\"replicas\":1},\"status\":{\"readyReplicas\":1}}],\"pods\":[{\"status\":{\"phase\":\"Running\"},\"metadata\":{\"name\":\"p1\",\"uid\":\"p1-uid\",\"ownerReferences\":[{\"controller\":true,\"kind\":\"ReplicaSet\",\"uid\":\"rs-1\"}]}},{\"status\":{\"phase\":\"Running\"},\"metadata\":{\"name\":\"p2\",\"uid\":\"p2-uid\",\"ownerReferences\":[{\"controller\":true,\"kind\":\"ReplicaSet\",\"uid\":\"rs-1\"}]}}],\"events\":[{\"reason\":\"FailedCreate\",\"message\":\"exceeded quota: other, requested: pods=1, used: pods=5, limited: pods=5\",\"type\":\"Warning\",\"involvedObject\":{\"kind\":\"ReplicaSet\",\"name\":\"other-workload-abc\"}}],\"quotas\":[{\"metadata\":{\"name\":\"compute\",\"namespace\":\"prod\"},\"status\":{\"hard\":{\"pods\":\"10\"},\"used\":{\"pods\":\"5\"}}}]}",
    ),
  ).unwrap()
  let result = @core.diagnose(snapshot)
  inspect(result.diagnosis.findings.length(), content="0")
}

///|
test "unsupported target kind degrades with a note" {
  let snapshot = @snapshot.ClusterSnapshot::from_json(
    @json.parse(
      "{\"ns\":\"prod\",\"target_kind\":\"StatefulSet\",\"target_name\":\"db\"}",
    ),
  ).unwrap()
  let result = @core.diagnose(snapshot)
  inspect(result.diagnosis.findings.length(), content="0")
  let notes = result.diagnosis.notes.join("\n")
  inspect(notes.contains("不支持的目标类型"), content="true")
}

///|
/// Regression: a foreign Deployment's healthy ReplicaSet and Pods share the
/// namespace. They must not pad the target's Pod count — otherwise the
/// "Pod was never created" symptom is masked by someone else's replicas.
const WORKLOAD_SNAPSHOT_FOREIGN = "{\"ns\":\"prod\",\"target_kind\":\"Deployment\",\"target_name\":\"payments-api\",\"deployment\":{\"metadata\":{\"generation\":1,\"name\":\"payments-api\",\"namespace\":\"prod\",\"uid\":\"dep-1\"},\"spec\":{\"replicas\":2},\"status\":{\"observedGeneration\":1,\"replicas\":0,\"readyReplicas\":0,\"availableReplicas\":0}},\"replicasets\":[{\"metadata\":{\"generation\":1,\"name\":\"payments-api-7d9f6b\",\"namespace\":\"prod\",\"uid\":\"rs-1\",\"ownerReferences\":[{\"controller\":true,\"uid\":\"dep-1\",\"kind\":\"Deployment\",\"name\":\"payments-api\"}]},\"spec\":{\"replicas\":2},\"status\":{\"observedGeneration\":1,\"readyReplicas\":0,\"conditions\":[{\"type\":\"ReplicaFailure\",\"status\":\"True\",\"reason\":\"FailedCreate\",\"message\":\"exceeded quota: compute, requested: pods=1, used: pods=10, limited: pods=10\"}]}},{\"metadata\":{\"name\":\"other-api-abc\",\"namespace\":\"prod\",\"uid\":\"rs-foreign\",\"ownerReferences\":[{\"controller\":true,\"uid\":\"dep-2\",\"kind\":\"Deployment\",\"name\":\"other-api\"}]},\"spec\":{\"replicas\":3},\"status\":{\"readyReplicas\":3}}],\"pods\":[{\"metadata\":{\"name\":\"other-pod-1\",\"uid\":\"other-pod-1-uid\",\"namespace\":\"prod\",\"ownerReferences\":[{\"controller\":true,\"uid\":\"rs-foreign\",\"kind\":\"ReplicaSet\",\"name\":\"other-api-abc\"}]},\"status\":{\"phase\":\"Running\"}},{\"metadata\":{\"name\":\"other-pod-2\",\"uid\":\"other-pod-2-uid\",\"namespace\":\"prod\",\"ownerReferences\":[{\"controller\":true,\"uid\":\"rs-foreign\",\"kind\":\"ReplicaSet\",\"name\":\"other-api-abc\"}]},\"status\":{\"phase\":\"Running\"}},{\"metadata\":{\"name\":\"other-pod-3\",\"uid\":\"other-pod-3-uid\",\"namespace\":\"prod\",\"ownerReferences\":[{\"controller\":true,\"uid\":\"rs-foreign\",\"kind\":\"ReplicaSet\",\"name\":\"other-api-abc\"}]},\"status\":{\"phase\":\"Running\"}}],\"events\":[],\"quotas\":[],\"notes\":[]}"

///|
test "foreign workload Pods do not pad the target Pod count" {
  let snapshot = @snapshot.ClusterSnapshot::from_json(
    @json.parse(WORKLOAD_SNAPSHOT_FOREIGN),
  ).unwrap()
  let result = @core.diagnose(snapshot)
  match result.workload_facts {
    Some(facts) => inspect(facts.pod_count, content="0")
    None => inspect("missing workload facts", content="unexpected")
  }
  let ids = finding_ids(result.diagnosis.findings)
  inspect(list_contains(ids, "workload_no_pods"), content="true")
  // No uid-degradation note: the Deployment carries a uid, scoping succeeded.
  let degraded = result.diagnosis.notes
    .iter()
    .any(fn(note : String) { note.contains("无法按归属过滤") })
  inspect(degraded, content="false")
}

///|
test "Deployment without uid marks ReplicaSet scoping as degraded" {
  let snapshot = @snapshot.ClusterSnapshot::from_json(
    @json.parse(
      "{\"ns\":\"prod\",\"target_kind\":\"Deployment\",\"target_name\":\"no-uid\",\"deployment\":{\"metadata\":{\"name\":\"no-uid\",\"namespace\":\"prod\"},\"spec\":{\"replicas\":1}},\"replicasets\":[{\"metadata\":{\"name\":\"maybe-owned\",\"namespace\":\"prod\"},\"spec\":{\"replicas\":1},\"status\":{\"readyReplicas\":0}}],\"pods\":[],\"events\":[],\"quotas\":[],\"notes\":[]}",
    ),
  ).unwrap()
  let result = @core.diagnose(snapshot)
  let degraded = result.diagnosis.notes
    .iter()
    .any(fn(note : String) { note.contains("无法按归属过滤") })
  inspect(degraded, content="true")
}

///|
/// Offline fixture: the Pods list was collected with an RBAC failure, so the
/// snapshot marks it Unavailable instead of pretending the namespace has no
/// Pods. The workload diagnosis must downgrade accordingly.
const WORKLOAD_SNAPSHOT_PODS_UNAVAILABLE = "{\"ns\":\"prod\",\"target_kind\":\"Deployment\",\"target_name\":\"payments-api\",\"deployment\":{\"metadata\":{\"name\":\"payments-api\",\"namespace\":\"prod\",\"uid\":\"dep-1\"},\"spec\":{\"replicas\":2},\"status\":{\"readyReplicas\":0,\"availableReplicas\":0}},\"replicasets\":[{\"metadata\":{\"name\":\"payments-api-7d9f6b\",\"namespace\":\"prod\",\"uid\":\"rs-1\",\"ownerReferences\":[{\"controller\":true,\"uid\":\"dep-1\",\"kind\":\"Deployment\",\"name\":\"payments-api\"}]},\"spec\":{\"replicas\":2},\"status\":{\"readyReplicas\":0,\"conditions\":[{\"type\":\"ReplicaFailure\",\"status\":\"True\",\"reason\":\"FailedCreate\",\"message\":\"exceeded quota: compute, requested: pods=1, used: pods=10, limited: pods=10\"}]}}],\"pods\":[],\"events\":[],\"quotas\":[],\"limit_ranges\":[],\"data_status\":{\"replicasets\":\"available\",\"pods\":{\"state\":\"unavailable\",\"reason\":\"RBAC: pods list forbidden\"},\"events\":\"available\",\"quotas\":\"available\",\"limit_ranges\":\"available\"},\"notes\":[]}"

///|
test "unavailable Pods list downgrades the workload diagnosis" {
  let snapshot = @snapshot.ClusterSnapshot::from_json(
    @json.parse(WORKLOAD_SNAPSHOT_PODS_UNAVAILABLE),
  ).unwrap()
  let result = @core.diagnose(snapshot)
  match result.workload_facts {
    Some(facts) =>
      match facts.pods_status {
        Unavailable(reason) =>
          inspect(reason, content="RBAC: pods list forbidden")
        other => inspect(other, content="expected Unavailable")
      }
    None => inspect("missing workload facts", content="unexpected")
  }
  let ids = finding_ids(result.diagnosis.findings)
  inspect(list_contains(ids, "workload_no_pods"), content="false")
  inspect(list_contains(ids, "insufficient_evidence"), content="true")
  // A condition missing its generation cannot establish a current failure.
  inspect(list_contains(ids, "quota_exceeded"), content="false")
  inspect(list_contains(ids, "replicaset_create_failed"), content="false")
}

///|
test "wrong Deployment name or namespace cannot attach findings to the request" {
  let s = @snapshot.ClusterSnapshot::from_json(
    @json.parse(WORKLOAD_SNAPSHOT_FOREIGN),
  ).unwrap()
  for input in [{ ..s, target_name: "other-api", }, { ..s, ns: "other", }] {
    let result = @core.diagnose(input)
    inspect(result.diagnosis.phase, content="Unknown")
    assert_eq(finding_ids(result.diagnosis.findings), ["insufficient_evidence"])
    inspect(result.workload_facts is None, content="true")
  }
}

///|
test "same Deployment name across UIDs is ambiguous even with full Pod lists" {
  let s = @snapshot.ClusterSnapshot::from_json(
    @json.parse(
      WORKLOAD_SNAPSHOT_FOREIGN.replace(old="other-api\"", new="payments-api\""),
    ),
  ).unwrap()
  let result = @core.diagnose(s)
  inspect(result.diagnosis.phase, content="Unknown")
  assert_eq(finding_ids(result.diagnosis.findings), ["insufficient_evidence"])
}

///|
test "a different Deployment UID without a name cannot prove foreign ownership" {
  for owner in ["", ",\"name\":null", ",\"name\":\"  \"", ",\"name\":false"] {
    let raw = WORKLOAD_SNAPSHOT_FOREIGN.replace(
      old=",\"name\":\"other-api\"",
      new=owner,
    )
    let s = @snapshot.ClusterSnapshot::from_json(@json.parse(raw)).unwrap()
    let result = @core.diagnose(s)
    assert_eq(result.diagnosis.phase, "Unknown")
    assert_eq(finding_ids(result.diagnosis.findings), ["insufficient_evidence"])
    inspect(result.workload_facts is None, content="true")
  }
}

///|
test "cross-namespace ownership cannot corroborate a Deployment" {
  for (rs_ns, pod_ns) in [("elsewhere", "prod"), ("prod", "elsewhere")] {
    let raw = @json.parse(
      (
        $|{"ns":"prod","target_kind":"Deployment","target_name":"web",
        $| "deployment":{"metadata":{"uid":"d","name":"web","namespace":"prod"},"spec":{"replicas":1}},
        $| "replicasets":[{"metadata":{"uid":"r","namespace":"\{rs_ns}","ownerReferences":[{"controller":true,"kind":"Deployment","uid":"d"}]}}],
        $| "pods":[{"metadata":{"uid":"p","namespace":"\{pod_ns}","ownerReferences":[{"controller":true,"kind":"ReplicaSet","uid":"r"}]}}],
        $| "events":[],"quotas":[]}
      ),
    )
    let result = @core.diagnose(
      @snapshot.ClusterSnapshot::from_json(raw).unwrap(),
    )
    assert_eq(result.diagnosis.phase, "Unknown")
    assert_eq(finding_ids(result.diagnosis.findings), ["insufficient_evidence"])
    inspect(result.workload_facts is None, content="true")
  }
}

///|
fn recovery_sample(status : String) -> @core.SnapshotDiagnosis raise {
  let raw =
    $|{
    $| "ns":"prod","target_kind":"Deployment","target_name":"web",
    $| "deployment":{"metadata":{"name":"web","namespace":"prod","uid":"d","generation":2},
    $|   "spec":{"replicas":1,"template":{"metadata":{"labels":{"app":"web"}},"spec":{}}},
    $|   "status":{"replicas":1,"availableReplicas":1,"readyReplicas":1,\{status}}},
    $| "replicasets":[{"metadata":{"name":"web-r","uid":"r","namespace":"prod","generation":1,
    $|   "ownerReferences":[{"kind":"Deployment","uid":"d","controller":true}]},
    $|   "spec":{"replicas":1,"template":{"metadata":{"labels":{"app":"web"}},"spec":{}}},
    $|   "status":{"observedGeneration":1,"replicas":1,"readyReplicas":1,"availableReplicas":1}}],
    $| "pods":[{"metadata":{"uid":"p","namespace":"prod","ownerReferences":[{"kind":"ReplicaSet","uid":"r","controller":true}]},
    $|   "status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}],
    $| "events":[{"reason":"FailedCreate","message":"exceeded quota: slots, requested: pods=1, used: pods=1, limited: pods=1",
    $|   "involvedObject":{"kind":"ReplicaSet","name":"web-r","uid":"r"}}],
    $| "quotas":[]}
  @core.diagnose(
    @snapshot.ClusterSnapshot::from_json(@json.parse(raw)).unwrap(),
  )
}

///|
test "recovered revision keeps rejection history even without quota or an old RS" {
  let result = recovery_sample("\"observedGeneration\":2,\"updatedReplicas\":1")
  let ids = finding_ids(result.diagnosis.findings)
  inspect(ids.join("|"), content="historical_failed_create")
  inspect(result.workload_facts.unwrap().events.length(), content="0")
}

///|
test "availability alone cannot prove recovery with missing or stale update evidence" {
  for
    status in [
      "\"observedGeneration\":2", "\"observedGeneration\":1,\"updatedReplicas\":1",
      "\"observedGeneration\":2,\"updatedReplicas\":0", "\"observedGeneration\":2,\"updatedReplicas\":1,\"terminatingReplicas\":1",
    ] {
    let result = recovery_sample(status)
    assert_eq(finding_ids(result.diagnosis.findings), ["insufficient_evidence"])
    assert_eq(result.workload_facts.unwrap().events.length(), 0)
    assert_true(
      result.diagnosis.findings[0].evidence_refs
      .iter()
      .any(fn(r) {
        r.source == "events" && r.observed_value.contains("exceeded quota")
      }),
    )
  }
}

///|
test "only current, active and consistent failures reach direct rules and event matching" {
  for
    (generation, target, total, current) in [
      (1, 2, 1, true),
      (2, 2, 1, false),
      (1, 0, 1, false),
      (1, 2, 0, false),
      (1, 1, 1, false),
    ] {
    let raw =
      $|{"ns":"n","target_kind":"Deployment","target_name":"web",
      $| "deployment":{"metadata":{"name":"web","uid":"d","generation":1},
      $|  "spec":{"replicas":2},"status":{"observedGeneration":1,"replicas":1}},
      $| "replicasets":[{"metadata":{"name":"rs","namespace":"n","uid":"r","generation":\{generation},
      $|  "ownerReferences":[{"controller":true,"kind":"Deployment","uid":"d"}]},
      $|  "spec":{"replicas":\{target}},"status":{"observedGeneration":1,"replicas":\{total},
      $|  "conditions":[{"type":"ReplicaFailure","status":"True","reason":"FailedCreate","message":"denied"}]}}],
      $| "pods":[{"metadata":{"uid":"p","namespace":"n","ownerReferences":[{"controller":true,"kind":"ReplicaSet","uid":"r"}]},
      $|  "status":{"phase":"Running","conditions":[{"type":"Ready","status":"True"}]}}],
      $| "events":[{"reason":"FailedCreate","message":"denied","involvedObject":{"kind":"ReplicaSet","name":"rs","uid":"r"}}],
      $| "quotas":[],"limit_ranges":[]}
    let result = @core.diagnose(
      @snapshot.ClusterSnapshot::from_json(@json.parse(raw)).unwrap(),
    )
    let facts = result.workload_facts.unwrap()
    assert_eq(!facts.replicasets[0].conditions.is_empty(), current)
    assert_eq(!facts.events.is_empty(), current)
    let ids = finding_ids(result.diagnosis.findings)
    assert_eq(list_contains(ids, "replicaset_create_failed"), current)
    if !current {
      assert_true(list_contains(ids, "insufficient_evidence"))
    }
  }
}

///|
test "an active RS at target cannot acquire a creation failure by losing Pod evidence" {
  for
    (reported, pod, reject) in [
      ("1", "running", true),
      ("1", "unavailable", true),
      ("2", "pending", false),
      ("2", "unknown", false),
      ("2", "unavailable", false),
      ("1", "pending", false),
      ("null", "unavailable", false),
    ] {
    let extra = match pod {
      "pending" | "unknown" =>
        (
          #|,{"metadata":{"uid":"b","namespace":"n","ownerReferences":[{"kind":"ReplicaSet","controller":true,"uid":"r"}]},"status":{"phase":"Pending"}}
        )
      _ => ""
    }
    let pods = if pod == "unavailable" {
      (
        #|"pods":[],"data_status":{"pods":{"state":"unavailable","reason":"HTTP 403"}}
      )
    } else {
      let ready = if pod == "unknown" {
        "[]"
      } else {
        (
          #|[{"type":"Ready","status":"True"}]
        )
      }
      (
        $|"pods":[{"metadata":{"uid":"a","namespace":"n","ownerReferences":[{"kind":"ReplicaSet","controller":true,"uid":"r"}]},
        $| "status":{"phase":"Running","conditions":\{ready}}}\{extra}]
      )
    }
    let raw =
      $|{"ns":"n","target_kind":"Deployment","target_name":"web",
      $| "deployment":{"metadata":{"name":"web","uid":"d","generation":1},
      $| "spec":{"replicas":2},"status":{"observedGeneration":1,"replicas":\{reported}}},
      $| "replicasets":[{"metadata":{"name":"rs","uid":"r","namespace":"n","generation":1,
      $| "ownerReferences":[{"kind":"Deployment","controller":true,"uid":"d"}]},"spec":{"replicas":2},
      $| "status":{"observedGeneration":1,"replicas":\{reported},
      $| "conditions":[{"type":"ReplicaFailure","status":"True","reason":"FailedCreate","message":"denied"}]}}],
      $| \{pods},"events":[],"quotas":[],"limit_ranges":[]}
    let result = @core.diagnose(
      @snapshot.ClusterSnapshot::from_json(@json.parse(raw)).unwrap(),
    )
    let ids = finding_ids(result.diagnosis.findings)
    assert_eq(list_contains(ids, "replicaset_create_failed"), reject)
    assert_false(list_contains(ids, "workload_no_pods"))
    if !reject {
      assert_true(list_contains(ids, "insufficient_evidence"))
    }
  }
}
