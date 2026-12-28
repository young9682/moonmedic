"""Replay review regressions through both CLI report formats."""

import copy
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import subprocess
import tempfile
import zipfile
from threading import Thread
from urllib.parse import parse_qs, urlsplit


ROOT = Path(__file__).resolve().parents[2]
FORBIDDEN = {"workload_no_pods", "rollout_blocked", "rollout_reachable", "rollout_release_required"}


def fixture(name):
    return json.loads((ROOT / "eval" / "fixtures" / f"{name}.snapshot.json").read_text(encoding="utf-8"))


def run_cli(args, *, markdown=False, env=None, exit_code=0):
    installed = os.environ.get("MOONMEDIC_BIN")
    cli = [str(Path(installed).resolve())] if installed else ["moon", "run", "cmd/main", "--"]
    command = [*cli, *args]
    result = subprocess.run(
        command if markdown else [*command, "--json"],
        cwd=ROOT, encoding="utf-8", env=env, capture_output=True,
    )
    assert result.returncode == exit_code, (result.returncode, result.stdout, result.stderr)
    return result.stdout if markdown else json.loads(result.stdout)


def save_evidence(name, snapshot, report, markdown, *, api=False):
    directory = os.environ.get("MOONMEDIC_API_EVIDENCE_DIR" if api else "MOONMEDIC_EVIDENCE_DIR")
    if not directory:
        return
    out = Path(directory)
    out.mkdir(parents=True, exist_ok=True)
    source = "responses" if api else "snapshot"
    for suffix, value in ((source, snapshot), ("diagnosis", report)):
        text = json.dumps(value, ensure_ascii=False, indent=2) + "\n"
        (out / f"{name}.{suffix}.json").write_text(text, encoding="utf-8")
    (out / f"{name}.report.md").write_text(markdown, encoding="utf-8")


def findings(report):
    return {item["rule_id"]: item for item in report["findings"]}


def check_degraded(report, reason, *, ready=1):
    result = findings(report)
    assert not FORBIDDEN.intersection(result), result
    warning = result["insufficient_evidence"]
    assert warning["layer"] == "insufficient", warning
    evidence = "\n".join(warning["evidence"])
    assert reason in evidence, evidence
    assert "归属 Pod 总数无法确定" in evidence, evidence
    if ready:
        assert any(
            ref["field_path"] == "status.readyReplicas"
            and ref["observed_value"] == str(ready)
            for ref in warning["evidence_refs"]
        ), warning
    for item in result.values():
        assert "hard ≥" not in item["detail"], item
        assert not any(ref["field_path"] in {"owned_pod_count", "owned_non_terminal_pod_count"}
                       for ref in item["evidence_refs"]), item
    assert not report.get("summary"), report
    return evidence


def known_ready_snapshot():
    snapshot = fixture("e02-quota-partial-pods")
    deployment = snapshot["deployment"]
    rs = snapshot["replicasets"][0]
    for obj in (deployment, rs):
        obj.setdefault("status", {}).update(replicas=1, readyReplicas=1, availableReplicas=1)
    snapshot["pods"][0]["status"].update(
        phase="Running", conditions=[{"type": "Ready", "status": "True"}],
    )
    return snapshot


def check_uncertain_event(result, label):
    assert "quota_exceeded" not in result and "replicaset_create_failed" not in result, label
    warning = result["insufficient_evidence"]
    assert any("时效未判定" in line for line in warning["evidence"]), label
    assert any(r["source"] == "events" and "exceeded quota" in r["observed_value"]
               for r in warning["evidence_refs"]), label


def offline():
    complete = known_ready_snapshot()
    cases = []
    for state in ("unavailable", "truncated"):
        case = copy.deepcopy(complete)
        case["replicasets"] = []
        case["data_status"]["replicasets"] = {"state": state, "seen": 0}
        cases.append((f"rs-{state}", case, state, 1, False))

    case = copy.deepcopy(complete)
    case["pods"] = []
    cases.append(("controller-conflict", case, "观测冲突", 1, False))

    case = copy.deepcopy(complete)
    case["data_status"]["pods"] = {"state": "truncated", "seen": 1}
    cases.append(("partial-with-quota-rejection", case, "至少观察到 1 个", 1, True))

    for key in ("pods", "replicasets"):
        for shape in ("omitted", "null", "object"):
            case = copy.deepcopy(complete)
            if shape == "omitted":
                del case[key]
            else:
                case[key] = None if shape == "null" else {}
            cases.append((f"{key}-{shape}", case, f"snapshot.{key} must be an array", 1, False))
    case = copy.deepcopy(complete)
    case["replicasets"] = [None]
    cases.append(("invalid-item", case, "contains a non-object item", 1, False))

    case = copy.deepcopy(complete)
    case["data_status"] = None
    cases.append(("invalid-status-map", case, "data_status must be an object", 1, True))

    case = copy.deepcopy(complete)
    case["data_status"]["pods"] = "empty"
    cases.append(("contradictory-status", case, "nonempty but data_status declares empty", 1, True))

    case = copy.deepcopy(complete)
    del case["replicasets"][0]["metadata"]["uid"]
    cases.append(("rs-uid-missing", case, "缺少 UID", 1, False))

    case = copy.deepcopy(complete)
    case["deployment"]["status"] = {}
    case["pods"] = []
    cases.append(("rs-status-conflict", case, "归属 ReplicaSet 合计报告至少 1 个", 0, False))

    for source, label in (("pods", "Pod"), ("replicasets", "ReplicaSet")):
        case = copy.deepcopy(complete)
        case["deployment"].pop("status")
        case["replicasets"][0].pop("status")
        del case[source][0]["metadata"]["ownerReferences"][0]["uid"]
        cases.append((f"{source}-owner-uid-and-status-missing", case,
                      f"{label} 列表有对象的归属 UID 缺失或无效", 0, source == "pods"))

    for source, label in (("pods", "Pod"), ("replicasets", "ReplicaSet")):
        for shape in ("omitted", "empty"):
            case = copy.deepcopy(complete)
            case["deployment"].pop("status")
            case["replicasets"][0].pop("status")
            metadata = case[source][0]["metadata"]
            if shape == "omitted":
                del metadata["ownerReferences"]
                name = f"{source}-owner-references-and-status-missing"
            else:
                metadata["ownerReferences"] = []
                name = f"{source}-empty-owner-references-and-status-missing"
            cases.append((name, case, f"{label} 列表有对象缺少 ownerReferences，且控制器副本计数不可用",
                          0, source == "pods"))

            # A zero counter can be stale even though the Pod is still Ready.
            case = copy.deepcopy(case)
            case["deployment"]["status"] = {"replicas": 0}
            if source == "replicasets":
                case["replicasets"][0]["status"] = complete["replicasets"][0]["status"]
            else:
                case["replicasets"][0]["status"] = {"replicas": 0}
            cases.append((f"{source}-{shape}-owner-zero-counter", case,
                          f"{label} 列表有对象缺少 ownerReferences", 0, source == "pods"))

    for conflicting in (False, True):
        case = copy.deepcopy(complete)
        repeated = copy.deepcopy(case["pods"][0])
        uid = repeated["metadata"]["uid"]
        if conflicting:
            distinct = copy.deepcopy(repeated)
            distinct["metadata"].update(name="distinct", uid="distinct")
            case["pods"].append(distinct)
            repeated["status"]["phase"] = "Failed"
        case["pods"].append(repeated)
        name = "duplicate-pod-uid-conflicting" if conflicting else "duplicate-pod-uid"
        cases.append((name, case, f"Pod 列表存在重复 UID {uid}", 1, True))

    for shape in ("omitted", "empty", "invalid"):
        case = copy.deepcopy(complete)
        unknown = copy.deepcopy(case["pods"][0])
        if shape == "omitted":
            del unknown["metadata"]["uid"]
            case["pods"] = [unknown, copy.deepcopy(unknown)]
        else:
            unknown["metadata"]["uid"] = "" if shape == "empty" else 7
            case["pods"].append(unknown)
        cases.append((f"pod-uid-{shape}", case, "无法可靠去重", 1, True))

    case = copy.deepcopy(complete)
    case["deployment"] = None
    del case["pods"][0]["metadata"]["uid"]
    cases.append(("pod-uid-without-deployment", case, "无法可靠去重", 0, False))

    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "review.snapshot.json"
        for name, case, reason, ready, quota in cases:
            path.write_text(json.dumps(case), encoding="utf-8")
            args = ["--snapshot", str(path)]
            result = run_cli(args)
            evidence = check_degraded(result, reason, ready=ready)
            if name in {"duplicate-pod-uid-conflicting", "pod-uid-empty", "pod-uid-invalid"}:
                assert "至少观察到 1 个归属 Pod" in evidence, evidence
            if name == "pod-uid-omitted":
                assert "至少观察到" not in evidence, evidence
            if quota and "-owner-" in name:
                check_uncertain_event(findings(result), name)
            elif quota:
                assert "quota_exceeded" in findings(result), name
            markdown = run_cli(args, markdown=True)
            assert "归属 Pod 总数无法确定" in markdown and reason in markdown, markdown
            assert "[workload_no_pods]" not in markdown and "hard ≥" not in markdown, markdown
            if name.startswith(("duplicate-pod-uid", "pod-uid-")) or name.endswith(
                ("-owner-uid-and-status-missing", "-owner-references-and-status-missing", "-owner-zero-counter"),
            ):
                save_evidence(name, case, result, markdown)
            print(f"PASS {name}")

        path.write_text(json.dumps(complete), encoding="utf-8")
        result = findings(run_cli(["--snapshot", str(path)]))
        assert not FORBIDDEN.intersection(result) and "insufficient_evidence" not in result, result
        assert "hard ≥2" in result["quota_exceeded"]["detail"], result
        print("PASS complete-ready")

        standalone = copy.deepcopy(complete["pods"][0])
        standalone["metadata"].update(name="standalone", uid="standalone")
        del standalone["metadata"]["ownerReferences"]
        standalone["status"]["phase"] = "Succeeded"
        case = copy.deepcopy(complete)
        case["pods"].append(standalone)
        for shape in ("omitted", "empty"):
            if shape == "empty":
                standalone["metadata"]["ownerReferences"] = []
            path.write_text(json.dumps(case), encoding="utf-8")
            result = findings(run_cli(["--snapshot", str(path)]))
            assert "insufficient_evidence" not in result and "workload_no_pods" not in result, result.keys()
            assert "hard ≥2" in result["quota_exceeded"]["detail"]
            print(f"PASS ownerless-pod-with-{shape}-references-and-complete-controller-status")

    for name in ("e01-quota-zero-pods", "e02-quota-partial-pods"):
        args = ["--snapshot", str(ROOT / "eval" / "fixtures" / f"{name}.snapshot.json")]
        ids = findings(run_cli(args))
        assert ("workload_no_pods" in ids) == name.startswith("e01"), ids
        assert "insufficient_evidence" not in ids, ids
        print(f"PASS {name}")

    scaled_to_zero = fixture("e01-quota-zero-pods")
    scaled_to_zero["deployment"]["spec"]["replicas"] = 0
    scaled_to_zero.pop("data_status")
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "scale-request.json"
        path.write_text(json.dumps(scaled_to_zero), encoding="utf-8")
        ids = findings(run_cli(["--snapshot", str(path)]))
        assert not FORBIDDEN.intersection(ids), ids
        assert "replicaset_create_failed" in ids and "quota_exceeded" in ids, ids
        assert "hard ≥" not in ids["quota_exceeded"]["detail"], ids
        print("PASS scaled-to-zero-with-outstanding-rejection")

    # A settled scale-down has no outstanding ReplicaFailure. Do not mix
    # the original two-replica request and rejection into this control.
    scaled_to_zero["replicasets"][0]["spec"]["replicas"] = 0
    for obj in (scaled_to_zero["deployment"], scaled_to_zero["replicasets"][0]):
        obj["status"] = {"replicas": 0, "observedGeneration": obj["metadata"]["generation"]}
    scaled_to_zero["events"] = []
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "scaled-to-zero.json"
        path.write_text(json.dumps(scaled_to_zero), encoding="utf-8")
        ids = findings(run_cli(["--snapshot", str(path)]))
        assert not FORBIDDEN.intersection(ids) and "insufficient_evidence" not in ids, ids
        print("PASS intentionally-scaled-to-zero")


def replica_counters():
    # Losing the RS list leaves a Ready Pod. Losing the Pod list leaves its RS.
    base = known_ready_snapshot()
    base["deployment"]["status"] = {}
    base["replicasets"][0]["status"] = {}
    common = ("replicas", "readyReplicas", "availableReplicas")
    controllers = (
        ("Deployment", "replicasets", "updatedReplicas"),
        ("ReplicaSet", "pods", "fullyLabeledReplicas"),
    )
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "counter.json"
        args = ["--snapshot", str(path)]
        for kind, source, extra in controllers:
            for key in (extra, *common):
                for state in ("empty", "truncated", "unavailable"):
                    case = copy.deepcopy(base)
                    obj = case["deployment"] if kind == "Deployment" else case["replicasets"][0]
                    obj["status"] = {key: 1}
                    case[source] = []
                    case["data_status"][source] = {"state": state, "seen": 0}
                    path.write_text(json.dumps(case), encoding="utf-8")
                    report = run_cli(args)
                    reason = "观测冲突" if state == "empty" else state
                    check_degraded(report, reason, ready=0)
                    refs = findings(report)["insufficient_evidence"]["evidence_refs"]
                    counters = [(r["resource_kind"], r["object_name"], r["field_path"], r["observed_value"])
                                for r in refs if r["field_path"].startswith("status.")]
                    assert counters == [(kind, obj["metadata"]["name"], f"status.{key}", "1")], counters
                    name = f"{source}-{state}-{key}"
                    if key == extra and state == "empty":
                        markdown = run_cli(args, markdown=True)
                        assert "[workload_no_pods]" not in markdown and key in markdown, markdown
                        save_evidence(name, case, report, markdown)
                    print(f"PASS {name}")


def counter_provenance():
    # E01 has a verified empty Pod list. Only an explicit zero is an observation.
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "counter.json"
        args = ["--snapshot", str(path)]
        for name, value in (("missing", None), ("zero", 0), ("null", None), ("negative", -1),
                            ("fraction", 0.5), ("string", "2"), ("overflow", 2147483648)):
            case = fixture("e01-quota-zero-pods")
            if name != "missing":
                case["deployment"]["status"]["readyReplicas"] = value
            path.write_text(json.dumps(case), encoding="utf-8")
            report = run_cli(args)
            markdown = run_cli(args, markdown=True)
            result = findings(report)
            refs = [ref for item in result.values() for ref in item["evidence_refs"]
                    if ref["field_path"] == "status.readyReplicas"]
            if name in ("missing", "zero"):
                assert "workload_no_pods" in result and "insufficient_evidence" not in result, result
            else:
                check_degraded(report, "status.readyReplicas", ready=0)
            assert [ref["observed_value"] for ref in refs] == (["0"] if name == "zero" else []), refs
            assert ("status.readyReplicas = 0" in markdown) == (name == "zero"), markdown
            assert "ready=0" not in markdown, markdown
            label = f"counter-{name}"
            save_evidence(label, case, report, markdown)
            print(f"PASS {label}")


def terminal_quota():
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "terminal-pod.snapshot.json"
        args = ["--snapshot", str(path)]
        for name, phase, existing in (
            ("e01-quota-zero-pods", "Failed", 0),
            ("e02-quota-partial-pods", "Succeeded", 1),
        ):
            case = fixture(name)
            rs = case["replicasets"][0]["metadata"]
            case["pods"].append({
                "metadata": {
                    "name": "terminal-pod",
                    "namespace": case["ns"],
                    "uid": "terminal-pod",
                    "ownerReferences": [{"controller": True, "kind": "ReplicaSet", "uid": rs["uid"], "name": rs["name"]}],
                },
                "status": {"phase": phase},
            })
            path.write_text(json.dumps(case), encoding="utf-8")
            report = run_cli(args)
            result = findings(report)
            assert "workload_no_pods" not in result and "insufficient_evidence" not in result, result.keys()
            quota = result["quota_exceeded"]
            assert f"还差 {2 - existing} 个" in quota["detail"] and "hard ≥2" in quota["detail"], quota["detail"]
            count_refs = {item["field_path"]: item["observed_value"] for item in quota["evidence_refs"]
                          if item["source"] == "snapshot"}
            assert count_refs["owned_pod_count"] == str(existing + 1), count_refs
            assert count_refs["owned_non_terminal_pod_count"] == str(existing), count_refs
            markdown = run_cli(args, markdown=True)
            assert "hard ≥2" in markdown
            label = f"quota-with-{phase.lower()}-pod"
            save_evidence(label, case, report, markdown)
            print(f"PASS {label}")


def terminal_combinations():
    # Keep the controller counters and quota unchanged when dropping a live Pod.
    for phase in ("Failed", "Succeeded"):
        prefix = "terminal-" + phase.lower()
        for scenario in ("e02", "healthy"):
            base = fixture("e02-quota-partial-pods") if scenario == "e02" else known_ready_snapshot()
            if scenario == "healthy":
                base.update(events=[], quotas=[])
                second = copy.deepcopy(base["pods"][0])
                second["metadata"].update(uid="second", name="second")
                base["pods"].append(second)
                for obj in (base["deployment"], base["replicasets"][0]):
                    obj["status"] = {"replicas": 2, "readyReplicas": 2, "availableReplicas": 2}
            old = copy.deepcopy(base["pods"][0])
            old["metadata"].update(name="old", uid="old")
            old["status"] = {"phase": phase}
            for mode in ("lost", "truncated", "complete"):
                case = copy.deepcopy(base)
                if mode != "complete":
                    case["pods"].pop()
                case["pods"].append(old)
                if mode == "truncated":
                    case["data_status"]["pods"] = {"state": "truncated", "seen": len(case["pods"])}
                expected = {"complete": "positive", "lost": "观测冲突", "truncated": "truncated"}[mode]
                yield f"{prefix}-{scenario}-{mode}", case, expected

        # The condition alone imposes a floor, even without any numeric status.
        case = known_ready_snapshot()
        case["deployment"]["status"] = {"conditions": [{"type": "Available", "status": "True"}]}
        case["replicasets"][0]["status"] = {}
        case["pods"].append(old)
        yield prefix + "-condition", case, "Available=True"

    # Cross-check readiness independently of phase and total Pod count.
    for status in ("False", "Unknown", "omitted"):
        case = known_ready_snapshot()
        if status == "omitted":
            case["pods"][0]["status"].pop("conditions")
        else:
            case["pods"][0]["status"]["conditions"][0]["status"] = status
        yield "readiness-" + status.lower(), case, "positive" if status == "omitted" else "观测冲突"

    case = known_ready_snapshot()
    case["pods"][0]["metadata"]["deletionTimestamp"] = "2026-11-17T16:10:00Z"
    yield "readiness-deleting", case, "观测冲突"

    # A surplus Ready Pod in another RS must not conceal the missing replica.
    case = known_ready_snapshot()
    other = copy.deepcopy(case["replicasets"][0])
    other["metadata"].update(name="other-rs", uid="other-rs")
    other["status"] = {}
    case["replicasets"].append(other)
    case["pods"][0]["metadata"]["ownerReferences"][0].update(name="other-rs", uid="other-rs")
    yield "readiness-wrong-rs", case, "观测冲突"


def missing_state_cases():
    # Lose both Ready Pods without a continuation marker. A missing status
    # envelope and an empty object must not turn into observed zero counts.
    base = known_ready_snapshot()
    base.update(events=[], quotas=[], pods=[])
    base.pop("data_status", None)
    for obj in (base["deployment"], base["replicasets"][0]):
        obj["status"] = {"replicas": 2, "readyReplicas": 2}
    for dep in ("missing", "empty", "intact"):
        for rs in ("missing", "empty", "intact", "absent"):
            case = copy.deepcopy(base)
            for shape, obj in ((dep, case["deployment"]), (rs, case["replicasets"][0])):
                if shape == "missing":
                    obj.pop("status")
                elif shape == "empty":
                    obj["status"] = {}
                elif shape == "absent":
                    case["replicasets"] = []
            reason = "观测冲突" if "intact" in (dep, rs) else "控制器状态"
            yield f"controller-{dep}-{rs}", case, reason

    for name in ("deployment", "rs"):
        case = copy.deepcopy(base)
        case["deployment"]["status"] = {"replicas": 0, "observedGeneration": 1} if name == "deployment" else {}
        case["replicasets"][0]["status"] = {"replicas": 0} if name == "rs" else {}
        yield "controller-zero-" + name, case, "代次不完整"

    for scenario in ("e01-quota-zero-pods", "e02-quota-partial-pods"):
        for name, status in (
            ("absent", None), ("missing", {}), ("null", {"phase": None}),
            ("unknown", {"phase": "Unknown"}), ("invalid", {"phase": "Fail"}),
            ("failed", {"phase": "Failed"}), ("succeeded", {"phase": "Succeeded"}),
        ):
            case = fixture(scenario)
            rs = case["replicasets"][0]["metadata"]
            pod = {"metadata": {
                "uid": "old", "name": "old", "namespace": case["ns"],
                "ownerReferences": [{"controller": True, "kind": "ReplicaSet", "uid": rs["uid"], "name": rs["name"]}],
            }}
            if status is not None:
                pod["status"] = status
            case["pods"].append(pod)
            expected = "positive" if name in ("failed", "succeeded") else "status.phase"
            yield f"phase-{scenario[:3]}-{name}", case, expected

    case = fixture("rollout-a-full")
    # The rollout fixture omits this optional collection. Serve a complete
    # empty list so phase loss is the only fault on the HTTP path.
    case.setdefault("limit_ranges", [])
    case["pods"][0]["status"].pop("phase")
    yield "missing-rollout-phase", case, "status.phase"


def zero_evidence_cases():
    # 1. Remove independent observations from the same partly Ready workload.
    # None of the subsets may turn silent loss into a stronger count claim.
    ready = known_ready_snapshot()
    ready["deployment"]["status"]["unavailableReplicas"] = 1
    yield "loss-ready", ready, "positive"
    for dep_total in (True, False):
        for rs_total in (True, False):
            case = copy.deepcopy(ready)
            case["pods"] = []
            for obj, keep in ((case["deployment"], dep_total), (case["replicasets"][0], rs_total)):
                if not keep:
                    obj["status"] = {"conditions": obj["status"]["conditions"]}
            reason = "观测冲突" if dep_total or rs_total else "status.replicas"
            yield f"loss-empty-{int(dep_total)}{int(rs_total)}", case, reason

    # 2. Failures explain rejection, independently of the workload count.
    # Vary the event and RS condition separately, with and without a true zero.
    source = fixture("e01-quota-zero-pods")
    for total in (False, True):
        for condition in (False, True):
            for event in (False, True):
                case = copy.deepcopy(source)
                case["deployment"]["status"] = {"observedGeneration": 1}
                status = case["replicasets"][0]["status"]
                if not total:
                    status.pop("replicas")
                if not condition:
                    status.pop("conditions")
                if not event:
                    case["events"] = []
                name = f"reject-{int(total)}-{int(condition)}{int(event)}"
                yield name, case, "zero" if total else "status.replicas"

    # 3. Even together, subset counters at zero cannot establish an empty
    # rollout. A single RS total does not cover the other RS either.
    rollout = fixture("rollout-a-full")
    rollout.setdefault("limit_ranges", [])
    rollout["deployment"]["status"]["updatedReplicas"] = 0
    yield "subset-live-old", rollout, "positive"
    base = copy.deepcopy(rollout)
    base["pods"] = []
    base["deployment"]["status"] = {}
    for rs in base["replicasets"]:
        rs["status"] = {}
    for owner, obj, extra in (("dep", base["deployment"], "updatedReplicas"),
                              ("rs", base["replicasets"][1], "fullyLabeledReplicas")):
        for key in ("readyReplicas", "availableReplicas", extra):
            obj["status"] = {key: 0}
            yield f"subset-{owner}-{key}", copy.deepcopy(base), "status.replicas"
            obj["status"] = {}
    base["deployment"]["status"] = {"updatedReplicas": 0, "readyReplicas": 0, "availableReplicas": 0}
    for rs in base["replicasets"]:
        rs["status"] = {"fullyLabeledReplicas": 0, "readyReplicas": 0, "availableReplicas": 0}
    yield "subset-combined", copy.deepcopy(base), "status.replicas"
    base["replicasets"][0]["status"]["replicas"] = 0
    yield "subset-new-only", copy.deepcopy(base), "status.replicas"
    # Deleting the entire old RS must not increase the certainty of zero.
    lost = copy.deepcopy(base)
    lost["replicasets"].pop()
    yield "coverage-lost-old", lost, "未覆盖"
    for n in (2, 3, 4):
        case = copy.deepcopy(lost)
        case["replicasets"][0]["spec"]["replicas"] = n
        yield f"coverage-desired-{n}", case, "未覆盖" if n < 3 else "旧 ReplicaSet 漏采"
    case = copy.deepcopy(lost)
    case["replicasets"][0]["spec"].pop("replicas")
    yield "coverage-no-rs-desired", case, "未覆盖"
    case = copy.deepcopy(lost)
    case["deployment"]["status"]["replicas"] = 0
    yield "coverage-deployment-total", case, "代次不完整"
    case = copy.deepcopy(base)
    case["replicasets"][1]["metadata"]["ownerReferences"][0].update(uid="foreign", name="foreign")
    yield "coverage-foreign", case, "未覆盖"
    for source in ("replicasets", "pods"):
        case = copy.deepcopy(lost)
        case["data_status"] = {source: {"state": "truncated", "seen": len(case[source])}}
        yield "coverage-truncated-" + source, case, "truncated"
    base["replicasets"][1]["status"]["replicas"] = 0
    yield "subset-all-totals", base, "旧 ReplicaSet 漏采"


def revision_cases():
    # Start with an actual positive control: three Ready old Pods alongside a
    # full-sized new RS. Remove old objects and counts, without a page marker.
    live = fixture("rollout-a-full")
    live.setdefault("limit_ranges", [])
    live["deployment"]["spec"]["strategy"]["rollingUpdate"]["maxSurge"] = 3
    live["replicasets"][0]["spec"]["replicas"] = 3
    revision = "deployment.kubernetes.io/revision"
    for obj in (live["deployment"], live["replicasets"][0]):
        obj["metadata"].update(annotations={revision: "2"}, generation=2)
        obj["status"]["observedGeneration"] = 2
    yield "revision-live-old", live, "positive"
    lost = copy.deepcopy(live)
    lost["replicasets"].pop()
    lost["pods"] = []
    lost["deployment"]["status"] = {"observedGeneration": 2}
    yield "revision-lost-old", lost, "旧 ReplicaSet 漏采"
    for total in (0, 3):
        case = copy.deepcopy(lost)
        case["deployment"]["status"]["replicas"] = total
        yield f"revision-total-{total}", case, "zero" if total == 0 else "观测冲突"

    # Real first rollout, one missing or inconsistent field at a time.
    first = fixture("e01-quota-zero-pods")
    for owner in ("deployment", "rs"):
        for key in ("revision", "generation", "observedGeneration"):
            for variant in ("missing", "changed"):
                case = copy.deepcopy(first)
                obj = case["deployment"] if owner == "deployment" else case["replicasets"][0]
                fields = obj["status"] if key == "observedGeneration" else obj["metadata"]
                field = key
                if key == "revision":
                    fields, field = fields["annotations"], revision
                if variant == "missing":
                    del fields[field]
                else:
                    fields[field] = "2" if key == "revision" else 2
                yield f"revision-{owner}-{key}-{variant}", case, "旧 ReplicaSet 漏采"
    for n in (1, 3):
        case = copy.deepcopy(first)
        case["replicasets"][0]["spec"]["replicas"] = n
        yield f"revision-size-{n}", case, "未覆盖" if n == 1 else "旧 ReplicaSet 漏采"


def zero_rollout():
    # Both controllers report zero. The old RS and its three Pods were lost
    # without a page marker. Change only the freshness of the retained counts.
    lost = fixture("rollout-a-full")
    lost.setdefault("limit_ranges", [])
    lost["pods"] = []
    lost["replicasets"].pop()
    dep, rs = lost["deployment"], lost["replicasets"][0]
    rs["spec"]["replicas"] = 3
    for obj, generation in ((dep, 3), (rs, 2)):
        obj["metadata"]["generation"] = generation
        obj["status"] = {"observedGeneration": generation, "replicas": 0}
    return lost


def generation_cases():
    lost = zero_rollout()
    yield "generation-current", lost, "zero"
    for stale in ("dep", "rs", "both"):
        case = copy.deepcopy(lost)
        if stale != "rs":
            case["deployment"]["status"]["observedGeneration"] = 2
        if stale != "dep":
            case["replicasets"][0]["status"]["observedGeneration"] = 1
        yield f"generation-stale-{stale}", case, "状态过期"
        for source in ("replicasets", "pods"):
            page = copy.deepcopy(case)
            page["data_status"] = {source: {"state": "truncated", "seen": len(page[source])}}
            yield f"generation-stale-{stale}-truncated-{source}", page, "状态过期"

    for owner in ("dep", "rs"):
        for variant, reason in (("ahead", "代次冲突"), ("missing-current", "代次不完整"),
                                ("missing-seen", "代次不完整"), ("null", "无效"),
                                ("fraction", "无效"), ("string", "无效"), ("unsafe", "无效")):
            case = copy.deepcopy(lost)
            obj = case["deployment"] if owner == "dep" else case["replicasets"][0]
            if variant == "missing-current":
                del obj["metadata"]["generation"]
            elif variant == "missing-seen":
                del obj["status"]["observedGeneration"]
            else:
                obj["status"]["observedGeneration"] = {
                    "ahead": 4, "null": None, "fraction": 1.5, "string": "2", "unsafe": 2**53,
                }[variant]
            yield f"generation-{owner}-{variant}", case, reason

        # A refusal can still be diagnosed; it cannot justify a precise quota
        # recommendation when either controller is stale.
        for scenario in ("e01-quota-zero-pods", "e02-quota-partial-pods"):
            case = fixture(scenario)
            if scenario.startswith("e01"):
                case["deployment"]["status"]["replicas"] = 0
            obj = case["deployment"] if owner == "dep" else case["replicasets"][0]
            obj["metadata"]["generation"] = 2
            yield f"generation-quota-{owner}-{scenario[:3]}", case, "状态过期"

    case = fixture("rollout-a-full")
    case.setdefault("limit_ranges", [])
    case["replicasets"][1]["metadata"]["generation"] = 2
    case["replicasets"][1]["status"]["observedGeneration"] = 1
    yield "generation-stale-live-old", case, "状态过期"

    case = fixture("e04-foreign-workload")
    foreign = next(rs for rs in case["replicasets"] if rs["status"]["replicas"] > 0)
    foreign["metadata"]["generation"] = 2
    yield "generation-foreign", case, "zero"


def terminating_cases():
    # Replay deletion both with and without a current controller denial.
    base = fixture("e02-quota-partial-pods")
    conditions = base["replicasets"][0]["status"]["conditions"]
    base["pods"][0]["metadata"]["deletionTimestamp"] = "2026-11-17T16:10:00Z"
    for obj in (base["deployment"], base["replicasets"][0]):
        obj["status"] = {"replicas": 0, "terminatingReplicas": 1,
                         "observedGeneration": obj["metadata"]["generation"]}
    for source in ("deployment", "rs", "both"):
        case = copy.deepcopy(base)
        if source == "deployment":
            case["replicasets"][0]["status"].pop("terminatingReplicas")
        if source == "rs":
            case["deployment"]["status"].pop("terminatingReplicas")
        yield "deleting-present-" + source, copy.deepcopy(case), "event-only"
        corroborated = copy.deepcopy(case)
        corroborated["replicasets"][0]["status"]["conditions"] = conditions
        yield "deleting-confirmed-" + source, corroborated, "positive"
        case["pods"] = []
        yield "deleting-lost-" + source, case, "status.terminatingReplicas"

    for mode in ("Failed", "Succeeded", "active", "running", "wrong-rs", "extra", "truncated"):
        case = copy.deepcopy(base)
        pod = case["pods"][0]
        expected = "status.terminatingReplicas"
        if mode in ("Failed", "Succeeded"):
            pod["status"]["phase"] = mode
        elif mode == "active":
            pod["metadata"].pop("deletionTimestamp")
        elif mode == "running":
            pod["status"]["phase"] = "Running"
            expected = "event-only"
        elif mode == "wrong-rs":
            # The Deployment total matches. The reporting RS is still short.
            other = copy.deepcopy(case["replicasets"][0])
            other["metadata"].update(uid="other", name="other")
            other["status"] = {"replicas": 0}
            case["replicasets"].append(other)
            pod["metadata"]["ownerReferences"][0].update(uid="other", name="other")
        elif mode == "extra":
            case["deployment"]["status"]["terminatingReplicas"] = 2
        else:
            case["pods"] = []
            case["data_status"]["pods"] = {"state": "truncated", "seen": 0}
            expected = "truncated"
        yield "deleting-" + mode.lower(), case, expected

    for name, value in (("negative", -1), ("fraction", 0.5), ("string", "1"), ("overflow", 2147483648)):
        case = copy.deepcopy(base)
        case["replicasets"][0]["status"]["terminatingReplicas"] = value
        yield "deleting-invalid-" + name, case, "status.terminatingReplicas"

    # A positive terminating count is independent of workload-wide replicas=0.
    case = fixture("e01-quota-zero-pods")
    case["deployment"]["status"].update(replicas=0, terminatingReplicas=1)
    yield "deleting-direct-zero", case, "status.terminatingReplicas"


def combination_cases():
    yield from generation_cases()
    yield from revision_cases()
    yield from terminating_cases()
    yield from zero_evidence_cases()
    yield from missing_state_cases()
    yield from terminal_combinations()
    # A healthy two-Pod workload with its last Available condition intact.
    base = known_ready_snapshot()
    dep = base["deployment"]
    dep["status"] = {"observedGeneration": dep["metadata"]["generation"], "conditions": [
        {"type": "Available", "status": "True", "reason": "MinimumReplicasAvailable"},
    ]}
    base["replicasets"][0]["status"] = {}
    other = copy.deepcopy(base["pods"][0])
    other["metadata"].update(uid="second", name="second")
    base["pods"].append(other)
    base.update(events=[], quotas=[], limit_ranges=[])
    base.pop("data_status", None)
    yield "healthy", base, "positive"

    for status in ("missing", "zero", "available"):
        for source in ("replicasets", "pods"):
            for state in ("empty", "truncated"):
                case = copy.deepcopy(base)
                case[source] = []
                case["data_status"] = {source: {"state": state, "seen": 0}}
                if status != "available":
                    case["deployment"]["status"] = {} if status == "missing" else {"replicas": 0, "observedGeneration": 1}
                if state == "truncated":
                    expected = "truncated"
                elif source == "replicasets":
                    expected = "断链"
                elif status == "available":
                    expected = "Available=True"
                elif status == "missing":
                    expected = "控制器状态"
                else:
                    expected = "代次不完整"
                yield f"{status}-{source}-{state}", case, expected

    partial = copy.deepcopy(base)
    partial["pods"].pop()
    for obj in (partial["deployment"], partial["replicasets"][0]):
        obj["status"].update(replicas=1, observedGeneration=obj["metadata"]["generation"])
    yield "availability-partial", partial, "Available=True"
    partial["deployment"]["spec"]["strategy"]["rollingUpdate"]["maxUnavailable"] = 1
    yield "availability-min-one", partial, "positive"
    for limit in (2, "100%"):
        case = copy.deepcopy(base)
        case["pods"] = []
        case["deployment"]["spec"]["strategy"]["rollingUpdate"]["maxUnavailable"] = limit
        label = str(limit).replace("%", "pct")
        yield "allow-zero-" + label, copy.deepcopy(case), "status.replicas"
        case["replicasets"][0]["status"] = {"replicas": 0, "observedGeneration": 1}
        yield "allow-zero-total-" + label, case, "zero"

    for target in ("deployment", "rs", "rs-owner", "pod", "pod-owner"):
        case = copy.deepcopy(base)
        case["deployment"]["status"] = {}
        rs = case["replicasets"][0]
        objs = [case["deployment"]] if target == "deployment" else (
            [rs] if target.startswith("rs") else case["pods"])
        for obj in objs:
            meta = obj["metadata"]
            if target.endswith("-owner"):
                meta = meta["ownerReferences"][0]
            meta["uid"] = " \t "
        yield f"blank-{target}", case, "metadata.uid" if target == "pod" else "UID"

    duplicate = copy.deepcopy(base)
    duplicate["replicasets"].append(copy.deepcopy(duplicate["replicasets"][0]))
    yield "duplicate-rs", duplicate, "重复 UID"

    for source in ("missing", "recreated", "other"):
        case = copy.deepcopy(base)
        case["deployment"]["status"] = {}
        if source == "missing":
            case["replicasets"] = []  # legacy snapshot with no data_status
        elif source == "recreated":
            case["replicasets"][0]["metadata"]["uid"] = "replacement"
        else:
            case["pods"][1]["metadata"]["ownerReferences"][0]["uid"] = "missing"
        yield f"dangling-{source}", case, "断链"

    yield "foreign-controller", fixture("e04-foreign-workload"), "zero"
    yield "quota-zero", fixture("e01-quota-zero-pods"), "zero"


def rejected_snapshots():
    # Paths are relative to the repository, so archived errors contain no local paths.
    cases = [
        ("argument", [], "snapshot_argument"),
        ("missing", ["eval/fixtures/no-such-snapshot.json"], "snapshot_read"),
        ("invalid-json", ["README.md"], "snapshot_json"),
        ("invalid-shape", [], "snapshot_schema"),
        ("unsupported", [], "snapshot_schema"),
    ]
    records = []
    with tempfile.TemporaryDirectory() as tmp:
        for label, paths, code in cases:
            raw = None
            if label in ("invalid-shape", "unsupported"):
                raw = {} if label == "invalid-shape" else {"target_kind": "Job", "target_name": "test"}
                path = Path(tmp) / "invalid.json"
                path.write_text(json.dumps(raw), encoding="utf-8")
                paths = [str(path)]
            args = ["--snapshot", *paths]
            report = run_cli(args, exit_code=1)
            message = run_cli(args, markdown=True, exit_code=1).strip()
            assert message and report == {"error": {"code": code, "message": message}}, label
            records.append({"case": label, "input": raw if raw is not None else paths,
                            "exit_code": 1, "json": report, "text": message})
            print("PASS snapshot-error-" + label)
    if os.environ.get("MOONMEDIC_EVIDENCE_DIR"):
        out = Path(os.environ["MOONMEDIC_EVIDENCE_DIR"]).parent / "snapshot-errors.json"
        out.write_text(json.dumps(records, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def identity_cases():
    # Retain the two foreign Pods and explicitly make both Ready.
    base = fixture("e04-foreign-workload")
    for pod in base["pods"]:
        pod["status"] = {"phase": "Running", "conditions": [{"type": "Ready", "status": "True"}]}
    foreign = next(rs for rs in base["replicasets"] if rs["status"]["replicas"] == 2)
    foreign["status"].update(readyReplicas=2, availableReplicas=2)
    yield "identity-foreign", copy.deepcopy(base), "zero"
    for kind, source in (("ReplicaSet", "zero"), ("ReplicaSet", "partial"), ("Pod", "partial")):
        case = copy.deepcopy(base) if source == "zero" else two_ready()
        objects = case["replicasets" if kind == "ReplicaSet" else "pods"]
        objects[0]["metadata"]["namespace"] = "other-ns"
        yield f"identity-{source}-{kind.lower()}-namespace", case, f"{kind}.metadata.namespace"
    case = copy.deepcopy(base)
    case["target_name"] = foreign["metadata"]["ownerReferences"][0]["name"]
    yield "identity-name", case, "metadata.name"
    case = copy.deepcopy(base)
    case["deployment"]["metadata"]["namespace"] = "other-ns"
    yield "identity-namespace", case, "metadata.namespace"
    foreign["metadata"]["ownerReferences"][0]["name"] = base["target_name"]
    yield "identity-recreated", copy.deepcopy(base), "ReplicaSet.metadata.ownerReferences"
    for shape in ("recreated", "replaced"):
        for variant, value in (("absent", None), ("blank", " "), ("null", None),
                               ("invalid", 42), ("uid-only", None)):
            case = copy.deepcopy(base)
            other = next(rs for rs in case["replicasets"] if rs["status"]["replicas"] == 2)
            owner = other["metadata"]["ownerReferences"][0]
            if variant in ("absent", "uid-only"):
                del owner["name"]
                if variant == "uid-only":
                    owner.pop("kind", None)
            else:
                owner["name"] = value
            label = f"identity-{shape}-{variant}"
            yield label, case, "ReplicaSet.metadata.ownerReferences.name"
            if variant == "absent":
                truncated = copy.deepcopy(case)
                truncated["data_status"]["pods"] = {"state": "truncated", "seen": 2}
                yield label + "-truncated", truncated, "ReplicaSet.metadata.ownerReferences.name"
        if shape == "recreated":
            base["replicasets"] = [foreign]
            base["deployment"]["status"]["replicas"] = 0
            yield "identity-replaced", copy.deepcopy(base), "ReplicaSet.metadata.ownerReferences"
    base["data_status"]["pods"] = {"state": "truncated", "seen": 2}
    yield "identity-replaced-truncated", base, "ReplicaSet.metadata.ownerReferences"


def terminal_deletions(replay):
    # Keep both generations and the rejection. Remove one positive counter per edge.
    edges = 0
    for label, base, _ in terminal_combinations():
        if not label.endswith("-e02-lost"):
            continue
        verdicts = {}
        for mask in range(16):
            case = copy.deepcopy(base)
            dep, rs = case["deployment"]["status"], case["replicasets"][0]["status"]
            parents = {}
            for bit, obj, key in ((1, dep, "replicas"), (2, dep, "updatedReplicas"),
                                  (4, rs, "replicas"), (8, rs, "fullyLabeledReplicas")):
                if mask & bit:
                    del obj[key]
                    parents[mask ^ bit] = verdicts[mask ^ bit]
            reason = "控制器状态" if mask == 15 else "观测冲突"
            verdicts[mask] = replay(f"{label}-counts-{mask:04b}", case, reason, parents)
            edges += len(parents)
        for obj in (case["deployment"], case["replicasets"][0]):
            del obj["status"]
        replay(label + "-no-status", copy.deepcopy(case), "代次不完整", {15: verdicts[15]})
        case["data_status"]["pods"] = {"state": "truncated", "seen": 1}
        replay(label + "-no-status-truncated", case, "truncated", ())
    assert edges == 64
    print(f"Checked {edges} single-counter deletions with terminal Pods")


def two_ready():
    # Two Ready Pods for a desired three, quota 2/2. Dropping one from
    # the list must never change the supported hard limit from 3 to 4.
    base = json.loads(json.dumps(known_ready_snapshot()).replace(
        "used: pods=1, limited: pods=1", "used: pods=2, limited: pods=2"))
    quota = base["quotas"][0]
    quota["status"]["hard"]["pods"] = quota["status"]["used"]["pods"] = quota["spec"]["hard"]["pods"] = "2"
    for obj in (base["deployment"], base["replicasets"][0]):
        obj["spec"]["replicas"] = 3
        obj["status"].update(replicas=2, readyReplicas=2, availableReplicas=2)
    base["deployment"]["status"].update(updatedReplicas=2, unavailableReplicas=1)
    base["replicasets"][0]["status"]["fullyLabeledReplicas"] = 2
    second = copy.deepcopy(base["pods"][0])
    second["metadata"].update(name="second", uid="second")
    base["pods"].append(second)
    return base


def target_deletions(replay):
    # Only spec.replicas changes along each edge. Never apply the creation
    # default of one to an incomplete capture to lower the availability floor.
    edges = 0
    for mode, seed in (("floor", zero_rollout()), ("zero", zero_rollout()),
                       ("quota", fixture("e01-quota-zero-pods")),
                       ("partial", two_ready()), ("rollout", fixture("rollout-a-full"))):
        seed.setdefault("limit_ranges", [])
        if mode == "floor":
            dep = seed["deployment"]
            dep["spec"]["strategy"]["rollingUpdate"]["maxUnavailable"] = 1
            dep["status"]["conditions"] = [{"type": "Available", "status": "True",
                                            "reason": "MinimumReplicasAvailable"}]
        initial = {"floor": "Available=True", "zero": "zero", "quota": "zero"}.get(mode, "positive")
        for variant in ("full", "truncated"):
            case = copy.deepcopy(seed)
            if variant == "truncated":
                case.setdefault("data_status", {})["pods"] = {"state": "truncated", "seen": len(case["pods"])}
            name = f"target-{mode}-{variant}"
            origin = replay(name, copy.deepcopy(case), initial if variant == "full" else "truncated", ())
            del case["deployment"]["spec"]["replicas"]
            replay(name + "-missing", case, "spec.replicas", {0: origin})
            edges += 1
    for value in ("omit-spec", None, -1, 1.5, "3", 0):
        case = zero_rollout()
        if value == "omit-spec":
            del case["deployment"]["spec"]
        else:
            case["deployment"]["spec"]["replicas"] = value
        replay(f"target-value-{value}", case, "positive" if value == 0 else "spec.replicas", ())
    assert edges == 10
    print(f"Checked {edges} single-field deletions of Deployment targets")


def namespace_cases(replay):
    # Namespace consumption changes the lower bound, never the target deficit.
    for mode, phase, used, expected in (
        ("job", "Running", 2, "低于已观察到"),
        ("pending", "Pending", 2, "低于已观察到"),
        ("current", "Running", 3, "hard ≥4"),
        ("finished", "Succeeded", 2, "hard ≥3"),
        ("failed", "Failed", 2, "hard ≥3"),
        ("outside", "Running", 2, "hard ≥3"),
        ("truncated", "Running", 2, "低于已观察到"),
        ("missing", "Running", 2, "低于已观察到"),
        ("combined", "Running", 2, "metadata.namespace"),
    ):
        case = two_ready()
        ns = "other" if mode == "outside" else case["ns"]
        case["pods"].append({
            "metadata": {"name": "job-pod", "uid": "job-pod", "namespace": ns,
                         "ownerReferences": [{"controller": True, "kind": "Job", "name": "job", "uid": "job"}]},
            "status": {"phase": phase},
        })
        q = case["quotas"][0]
        q["spec"]["hard"]["pods"] = q["status"]["hard"]["pods"] = q["status"]["used"]["pods"] = str(used)
        if mode == "truncated":
            case["data_status"]["pods"] = {"state": "truncated", "seen": 3}
        elif mode == "missing":
            del case["deployment"]["spec"]["replicas"]
        elif mode == "combined":
            q["metadata"]["namespace"] = "other"
        replay("nsquota-" + mode, case, expected, ())

    # The target still has zero Pods while two Pending Pods belong to good-api.
    for mode in ("valid", "low", "foreign", "absent", "null", "blank", "nameless",
                 "duplicate", "foreign-first", "foreign-last"):
        case = fixture("e04-foreign-workload")
        q = case["quotas"][0]
        expected = "metadata.namespace"
        if mode == "valid":
            expected = "hard ≥3"
        elif mode == "low":
            q["spec"]["hard"]["pods"] = q["status"]["hard"]["pods"] = q["status"]["used"]["pods"] = "1"
            expected = "低于已观察到"
        elif mode == "absent":
            del q["metadata"]["namespace"]
        elif mode == "nameless":
            del q["metadata"]["name"]
            expected = "metadata.name"
        elif mode in ("duplicate", "foreign-first", "foreign-last"):
            other = copy.deepcopy(q)
            if mode != "duplicate":
                other["metadata"]["namespace"] = "other"
            case["quotas"].insert(0 if mode == "foreign-first" else 1, other)
        else:
            q["metadata"]["namespace"] = {"foreign": "other", "null": None, "blank": ""}[mode]
        replay("nsquota-zero-" + mode, case, expected, ())


def management_cases(replay):
    # Ordinary dependencies cannot prove management or override a real
    # controller. Probe both levels of the chain and the rollout model.
    for role, seed, expected in (
        ("empty-rs", fixture("e04-foreign-workload"), "zero"),
        ("active-rs", two_ready(), "partial"),
        ("active-pod", two_ready(), "partial"),
        ("roll-rs", fixture("rollout-a-full"), "blocked"),
        ("roll-pod", fixture("rollout-a-full"), "blocked"),
    ):
        seed.setdefault("limit_ranges", [])
        source = "replicasets" if role.endswith("rs") else "pods"
        real = seed[source][0]["metadata"]["ownerReferences"][0]
        assert real["controller"] is True
        # A same-name dependency with a different UID must not trigger a
        # target identity conflict or a dangling controller-chain warning.
        extra = dict(real, uid="auxiliary", controller=False)
        omitted = {k: v for k, v in real.items() if k != "controller"}
        implicit = {k: v for k, v in extra.items() if k != "controller"}
        for variant, refs, valid in (
            ("base", [real], True),
            ("first", [extra, real], True),
            ("last", [real, extra], True),
            ("implicit", [implicit, real], True),
            ("ordinary", [dict(real, controller=False)], False),
            ("legacy", [omitted], False),
            ("lost-flag", [omitted, extra], False),
            ("malformed", [dict(real, controller="true")], False),
            ("null", [dict(real, controller=None)], False),
            ("no-kind", [{k: v for k, v in real.items() if k != "kind"}], False),
            ("double-first", [dict(extra, controller=True), real], False),
            ("double-last", [real, dict(extra, controller=True)], False),
        ):
            case = copy.deepcopy(seed)
            case[source][0]["metadata"]["ownerReferences"] = refs
            replay(f"manager-{role}-{variant}", case, expected if valid else "ambiguous", ())

    # Reproduce the two-Ready regression. Only the external RS survives a
    # silent partial capture. Its auxiliary link must never prove zero.
    healthy = two_ready()
    healthy.update(events=[], quotas=[], limit_ranges=[])
    dep = healthy["deployment"]
    actual = healthy["replicasets"][0]
    for obj in (dep, actual):
        obj["spec"]["replicas"] = 2
        obj["status"].pop("conditions", None)
    dep["status"]["unavailableReplicas"] = 0
    external = copy.deepcopy(actual)
    external["metadata"].update(name="batch-rs", uid="batch-rs")
    external["status"] = {"observedGeneration": 1, "replicas": 0}
    target = actual["metadata"]["ownerReferences"][0]
    aux = dict(target, controller=False)
    manager = dict(target, uid="batch-dep", name="batch-api")
    external["metadata"]["ownerReferences"] = [aux, manager]
    healthy["replicasets"].append(external)
    replay("manager-complete", copy.deepcopy(healthy), "healthy", ())
    healthy["pods"] = []
    healthy["replicasets"] = [external]
    replay("manager-lost-counts-present", copy.deepcopy(healthy), "gap", ())
    dep["status"] = {"observedGeneration": 1}
    for variant, refs in (
        ("control", [manager]), ("first", [aux, manager]), ("last", [manager, aux]),
        ("lost", [aux]), ("flag", [aux, {k: v for k, v in manager.items() if k != "controller"}]),
        ("implicit", [{k: v for k, v in aux.items() if k != "controller"}]),
        ("truncated", [aux, manager]),
    ):
        case = copy.deepcopy(healthy)
        case["replicasets"][0]["metadata"]["ownerReferences"] = refs
        if variant == "truncated":
            case["data_status"]["pods"] = {"state": "truncated", "seen": 0}
        replay("manager-lost-" + variant, case, "gap", ())

    for role in ("rs", "pod"):
        # The target UID is present, but it is not the controller.
        for order in ("first", "last"):
            case = two_ready()
            source = "replicasets" if role == "rs" else "pods"
            meta = case[source][0]["metadata"]
            auxiliary = dict(meta["ownerReferences"][0], controller=False)
            owner = dict(auxiliary, uid="external", name="batch", controller=True)
            if role == "pod":
                owner.update(kind="Job", apiVersion="batch/v1")
            meta["ownerReferences"] = [auxiliary, owner] if order == "first" else [owner, auxiliary]
            replay(f"manager-external-{role}-{order}", case, "gap", ())


def occupancy_cases(replay):
    # Delete namespace and phase independently and together. With a stale
    # quota, losing either observation must not restore a precise estimate.
    edges = 0
    zero_seed = fixture("e04-foreign-workload")
    q = zero_seed["quotas"][0]
    q["spec"]["hard"]["pods"] = q["status"]["hard"]["pods"] = q["status"]["used"]["pods"] = "1"
    for role in ("job", "owned", "zero"):
        if role == "zero":
            seed = zero_seed
        else:
            seed = two_ready()
            seed["pods"].append({
                "metadata": {"name": "job", "uid": "job", "namespace": seed["ns"],
                             "ownerReferences": [{"controller": True, "kind": "Job", "name": "job", "uid": "job"}]},
                "status": {"phase": "Running"},
            })
        index = 0 if role == "owned" else -1
        results = {}
        for mask in range(4):
            case = copy.deepcopy(seed)
            pod = case["pods"][index]
            parents = {mask ^ bit: results[mask ^ bit] for bit in (1, 2) if mask & bit}
            if mask & 1:
                del pod["metadata"]["namespace"]
            if mask & 2:
                del pod["status"]["phase"]
            expected = ("低于已观察到", "metadata.namespace", "status.phase", "metadata.namespace")[mask]
            results[mask] = replay(f"occupancy-{role}-{mask:02b}", case, expected, parents)
            edges += len(parents)
        if role == "owned":
            continue
        for mode, key, value in (("unknown", "phase", "Unknown"), ("phase-null", "phase", None),
                                 ("blank", "namespace", " "), ("ns-null", "namespace", None),
                                 ("invalid", "namespace", 7), ("no-status", "phase", None)):
            case = copy.deepcopy(seed)
            pod = case["pods"][index]
            section = "metadata" if key == "namespace" else "status"
            if mode == "no-status":
                del pod["status"]
            else:
                pod[section][key] = value
            replay(f"occupancy-{role}-{mode}", case, f"{section}.{key}", ())

    # Known exclusions remain exclusions even if the other field is absent.
    for mode in ("finished", "outside", "synced", "truncated"):
        case = copy.deepcopy(zero_seed)
        pod = case["pods"][-1]
        if mode == "finished":
            pod["status"]["phase"] = "Succeeded"
            del pod["metadata"]["namespace"]
        elif mode == "outside":
            pod["metadata"]["namespace"] = "other"
            del pod["status"]["phase"]
        elif mode == "synced":
            q = case["quotas"][0]
            q["spec"]["hard"]["pods"] = q["status"]["hard"]["pods"] = q["status"]["used"]["pods"] = "2"
            del pod["status"]["phase"]
        else:
            del pod["status"]["phase"]
            case["data_status"]["pods"] = {"state": "truncated", "seen": 2}
        expected = "hard ≥2" if mode in ("outside", "finished") else "status.phase"
        replay("occupancy-zero-" + mode, case, expected, ())

    for role in ("zero", "partial"):
        case = fixture("e04-foreign-workload") if role == "zero" else two_ready()
        del case["replicasets"][0]["metadata"]["namespace"]
        result = replay("occupancy-rs-" + role, copy.deepcopy(case), "ReplicaSet metadata.namespace", ())
        del case["deployment"]["metadata"]["namespace"]
        replay("occupancy-both-" + role, case, "ReplicaSet metadata.namespace", {0: result})
        edges += 1
    assert edges == 14
    print(f"Checked {edges} single-field deletions of namespace occupancy")



def usage_cases(replay):
    # Isolate stale usage, drift in either limit, missing facts and scopes.
    for mode, spec, hard, used, reason in (
        ("valid", "2", "2", "2", "positive"),
        ("external", "3", "3", "3", "positive"),
        ("low", "1", "1", "1", "低于已观察到"),
        ("low-only", "2", "2", "1", "低于已观察到"),
        ("drift", "3", "2", "2", "spec.hard.pods"),
        ("both", "2", "1", "1", "spec.hard.pods"),
        ("no-limit", None, "2", "2", "spec.hard.pods"),
        ("no-usage", "2", "2", None, "status.used.pods"),
        ("no-status-limit", "2", None, "2", "status.hard.pods"),
        ("scoped", "1", "1", "1", "存在作用域"),
    ):
        for variant in ("full", "missing", "truncated"):
            case = two_ready()
            quota = case["quotas"][0]
            for counts, value in ((quota["spec"]["hard"], spec), (quota["status"]["hard"], hard),
                                  (quota["status"]["used"], used)):
                if value is None:
                    del counts["pods"]
                else:
                    counts["pods"] = value
            if mode == "scoped":
                quota["spec"]["scopes"] = ["BestEffort"]
            if variant == "missing":
                del case["deployment"]["spec"]["replicas"]
            elif variant == "truncated":
                case["data_status"]["pods"] = {"state": "truncated", "seen": 2}
            expected = reason if variant == "full" else {"missing": "spec.replicas", "truncated": "truncated"}[variant]
            replay(f"usage-{mode}-{variant}", case, expected, ())


def partial_deletions(replay):
    base = two_ready()
    edges = 0
    for mode in ("complete", "lost"):
        seed = copy.deepcopy(base)
        if mode == "lost":
            seed["pods"].pop()
        initial = "positive" if mode == "complete" else "观测冲突"
        replay("deficit-" + mode, copy.deepcopy(seed), initial, ())
        for obj in (seed["deployment"], seed["replicasets"][0]):
            for key in list(obj["status"]):
                if key.endswith("Replicas"):
                    del obj["status"][key]
        verdicts = {}
        for mask in range(16):
            case = copy.deepcopy(seed)
            parents = {}
            for index, obj in enumerate((case["deployment"], case["replicasets"][0])):
                for offset, key in enumerate(("replicas", "observedGeneration")):
                    bit = 1 << (2 * index + offset)
                    if mask & bit:
                        del obj["status"][key]
                        parents[mask ^ bit] = verdicts[mask ^ bit]
            reason = "代次不完整" if mask & 10 else ("部分副本" if mask else initial)
            verdicts[mask] = replay(f"deficit-{mode}-{mask:04b}", case, reason, parents)
            edges += len(parents)
        case["data_status"]["pods"] = {"state": "truncated", "seen": len(case["pods"])}
        replay(f"deficit-{mode}-truncated", case, "truncated", ())
        for kind in ("deployment", "rs"):
            case = copy.deepcopy(seed)
            obj = case["deployment"] if kind == "deployment" else case["replicasets"][0]
            obj["metadata"]["generation"] += 1
            name = f"deficit-{mode}-{kind}-stale"
            stale = replay(name, copy.deepcopy(case), "状态过期", ())
            del obj["status"]["observedGeneration"]
            replay(name + "-erased", case, "代次不完整", {0: stale})
            edges += 1
    assert edges == 68
    print(f"Checked {edges} single-field deletions with partial replicas")


def event_cases(replay):
    # Keep the current validation error in R05. Only the old quota event varies.
    r05 = fixture("r05-recreated-replicaset")
    r05.update(limit_ranges=[], quotas=[{
        "metadata": {"name": "compute", "namespace": r05["ns"]},
        "spec": {"hard": {"pods": "10"}},
        "status": {"hard": {"pods": "10"}, "used": {"pods": "10"}},
    }])
    for obj in (r05["deployment"], r05["replicasets"][0]):
        obj["metadata"]["generation"] = 1
        obj["status"] = {"observedGeneration": 1, "replicas": 0}
    e03 = fixture("e03-limitrange-reject")
    e03["events"] = [e for e in e03["events"] if e["reason"] == "FailedCreate"
                     and e["involvedObject"]["kind"] == "ReplicaSet"][:1]
    for seed, base in (("r05", r05), ("e03", e03)):
        for obj in (base["deployment"], base["replicasets"][0]):
            obj["status"].pop("conditions", None)
        rs = base["replicasets"][0]["metadata"]
        for variant, uid in (("old", "rs-deleted"), ("missing", None), ("empty", ""),
                             ("blank", " "), ("number", 1), ("null", None),
                             ("current", rs["uid"]), ("foreign", rs["uid"]),
                             ("condition", None)):
            case = copy.deepcopy(base)
            event = case["events"][0]
            ref = event["involvedObject"]
            assert ref["name"] == rs["name"]
            if variant in ("missing", "condition"):
                del ref["uid"]
            else:
                ref["uid"] = uid
            if variant == "foreign":
                event.setdefault("metadata", {})["namespace"] = "other"
            if variant == "condition":
                case["replicasets"][0]["status"]["conditions"] = [{
                    "type": "ReplicaFailure", "status": "True", "reason": "FailedCreate",
                    "message": event["message"],
                }]
            replay(f"eventuid-{seed}-{variant}", case, variant, ())
    # A standalone object with no owner may be unrelated or have lost its
    # ownership fields. It does not consume quota after reaching Succeeded.
    case = fixture("e01-quota-zero-pods")
    case["pods"].append({"metadata": {"namespace": case["ns"], "uid": "debug", "name": "debug"},
                         "status": {"phase": "Succeeded"}})
    case["data_status"]["pods"] = "available"
    replay("standalone-terminal", case, "ownerReferences", ())


def ready_deletions(replay):
    # Reproduce the nine fields of the kind two-Ready control. Keep both
    # observedGeneration values and silently lose the entire Pod list.
    case = two_ready()
    case.update(events=[], quotas=[], limit_ranges=[])
    dep, rs = case["deployment"], case["replicasets"][0]
    for obj in (dep, rs):
        obj["spec"]["replicas"] = 2
        obj["status"] = {"observedGeneration": obj["metadata"]["generation"],
                         "availableReplicas": 2, "readyReplicas": 2, "replicas": 2}
    dep["status"].update(updatedReplicas=2, conditions=[
        {"type": "Available", "status": "True", "reason": "MinimumReplicasAvailable"},
        {"type": "Progressing", "status": "True", "reason": "NewReplicaSetAvailable"},
    ])
    rs["status"]["fullyLabeledReplicas"] = 2
    replay("two-ready-control", copy.deepcopy(case), "healthy", ())
    case["pods"] = []
    fields = [(level, key) for level, obj in enumerate((dep, rs))
              for key in sorted(obj["status"]) if key != "observedGeneration"]
    assert len(fields) == 9
    for mask in range(1 << len(fields)):
        sample = copy.deepcopy(case)
        objects = sample["deployment"], sample["replicasets"][0]
        for bit, (level, key) in enumerate(fields):
            if mask & (1 << bit):
                del objects[level]["status"][key]
        replay(f"readygrid-{mask:09b}", sample, "gap", ())


def check_discarded(result, markdown, label, source="replicaset"):
    record = result["insufficient_evidence"]
    assert "时效未判定" in markdown and "[insufficient_evidence]" in markdown, label
    assert any(r["source"] == source and r["field_path"] == "status.conditions[ReplicaFailure].message"
               and r["observed_value"] in markdown for r in record["evidence_refs"]), label
    for key in ("quota_exceeded", "limitrange_reject", "replicaset_create_failed"):
        assert key not in result and f"[{key}]" not in markdown, label
    assert "hard ≥" not in markdown, label


def check_generation_cause(case, result, markdown, label):
    # Single-RS controls: deleting the Deployment generation alone must
    # not erase an independently current RS rejection.
    rs = case["replicasets"][0]
    generation = rs["metadata"].get("generation")
    total = rs["status"].get("replicas")
    dep = case["deployment"]["status"]
    supported = total is not None and (dep.get("replicas") == total or
                ("replicas" not in dep and total == 0 and dep.get("unavailableReplicas", 0) > 0))
    if supported and generation and generation == rs["status"].get("observedGeneration"):
        assert "quota_exceeded" in result and "replicaset_create_failed" in result, label
        assert "[quota_exceeded]" in markdown, label
    else:
        check_discarded(result, markdown, label)


def cause_cases(replay):
    """Vary current conditions and event history independently on the same RS."""
    for live in (0, 1, 2):
        for cause in ("clear", "full", "webhook", "limit", "quota"):
            case = two_ready()
            dep, rs = case["deployment"], case["replicasets"][0]
            case["pods"] = case["pods"][:live]
            case["data_status"]["pods"] = "available" if live else "empty"
            for obj in (dep, rs):
                obj["spec"]["replicas"] = 2
                obj["status"].update(replicas=live, readyReplicas=live, availableReplicas=live, conditions=[])
            dep["status"].update(updatedReplicas=live, unavailableReplicas=2 - live)
            rs["status"]["fullyLabeledReplicas"] = live
            q = case["quotas"][0]
            saturated = cause in ("full", "quota")
            q["spec"]["hard"]["pods"] = q["status"]["hard"]["pods"] = "2" if saturated else "4"
            q["status"]["used"]["pods"] = "2" if saturated else str(live)

            # Same UID and different request attempts. A newer message can
            # corroborate the current condition despite a different Pod name.
            event = next(e for e in case["events"] if e["reason"] == "FailedCreate")
            def attempt(name, payload, minute):
                item = copy.deepcopy(event)
                stamp = f"2026-11-17T16:{minute}:00Z"
                item["metadata"].update(name=name, uid=name, creationTimestamp=stamp)
                item.update(firstTimestamp=stamp, lastTimestamp=stamp, count=1,
                            message=f'Error creating: pods "{name}" is forbidden: {payload}')
                return item

            old = attempt("old-quota", "exceeded quota: one-pod, requested: pods=1, used: pods=1, limited: pods=1", 10)
            old_limit = attempt("old-limit", "maximum memory usage per Container is 32Mi, but limit is 128Mi", 11)
            reason = {
                "webhook": 'admission webhook "pod-policy.example.com" denied the request: policy mismatch',
                "limit": "maximum memory usage per Container is 64Mi, but limit is 256Mi",
                "quota": "exceeded quota: one-pod, requested: pods=1, used: pods=2, limited: pods=2",
            }.get(cause)
            current = []
            if reason:
                current = [attempt("current-retry", reason, 12)]
                for obj in (dep, rs):
                    obj["status"]["conditions"] = [{
                        "type": "ReplicaFailure", "status": "True", "reason": "FailedCreate",
                        "lastTransitionTime": "2026-11-17T16:12:00Z",
                        "message": f'pods "latest" is forbidden: {reason}',
                    }]
            baseline = []
            for order, events in (("base", current), ("old", [old] + current),
                                  ("first", [old, old_limit] + current), ("last", current + [old_limit, old])):
                sample = copy.deepcopy(case)
                sample["events"] = events
                sample["data_status"]["events"] = "available" if events else "empty"
                replay(f"cause-{live}-{cause}-{order}", sample, (live, cause, order, baseline), ())


def check_cause(label, expected, result, markdown):
    live, cause, order, baseline = expected
    roots = {key: (f["detail"], f["confidence"]) for key, f in result.items()
             if f["layer"] == "root_cause"}
    wanted = {"quota": "quota_exceeded", "limit": "limitrange_reject"}.get(cause)
    if live == 2:
        wanted = None
        if cause in ("webhook", "quota", "limit"):
            check_discarded(result, markdown, label)
    assert set(roots) == ({wanted} if wanted else set()), (label, roots)
    assert ("workload_no_pods" in result) == (live == 0), label
    assert ("replicaset_create_failed" in result) == (live < 2 and cause in ("quota", "limit", "webhook")), label
    assert ("hard ≥" in markdown) == (cause == "quota" and live < 2), label
    if cause == "quota" and live < 2:
        assert f"hard ≥{4 - live}" in roots[wanted][0], label
    for key in ("quota_exceeded", "limitrange_reject", "replicaset_create_failed"):
        assert (key in result) == (f"[{key}]" in markdown), label
        if key in result:
            assert all('pods "old-' not in ref["observed_value"] for ref in result[key]["evidence_refs"]), label
    if wanted:
        assert any(ref["source"] == "events" and 'pods "current-retry"' in ref["observed_value"]
                   for ref in result[wanted]["evidence_refs"]), label
    if cause == "full":
        assert "quota_at_capacity" in result, label
    if order == "base":
        baseline.append(roots)
    else:
        assert roots == baseline[0], label
        recovered = live == 2 and cause in ("clear", "full")
        assert ("historical_failed_create" in result) == recovered, label
        record = result["historical_failed_create" if recovered else "insufficient_evidence"]
        assert any('pods "old-quota"' in r["observed_value"] for r in record["evidence_refs"]), label
        if not recovered:
            assert "时效未判定" in markdown, label


def condition_cases(replay):
    """Four invariants: currency, retirement, observation agreement and history independence."""
    def emit(key, case, expected, with_events):
        if not with_events:
            case["events"] = []
            case.setdefault("data_status", {})["events"] = "empty"
        replay(f"guard-{key}-{'events' if with_events else 'none'}", case, expected, ())

    # Keep real object UIDs. An entire old RS can have internally consistent
    # generations but disagree with the Pods from the recovered observation.
    with zipfile.ZipFile(ROOT / "eval/results/mooncakes-0.1.26-rollout-evidence.zip") as archive:
        for size, prefix in ((1, "fixed-quota-"), (3, "")):
            before = json.loads(archive.read(prefix + "blocked.json"))
            after = json.loads(archive.read(prefix + "recovered.json"))
            failed = next(r for r in before["replicasets"] if r["status"].get("conditions"))
            index = next(i for i, r in enumerate(after["replicasets"])
                         if r["metadata"]["uid"] == failed["metadata"]["uid"])
            assert after["deployment"]["status"]["availableReplicas"] == size
            for change in ("object", "status", "cleared"):
                for events in (False, True):
                    case = copy.deepcopy(after)
                    if change == "status":
                        case["replicasets"][index]["status"] = copy.deepcopy(failed["status"])
                    else:
                        case["replicasets"][index] = copy.deepcopy(failed)
                    if change == "cleared":
                        del case["replicasets"][index]["status"]["conditions"]
                    emit(f"mixed-{size}-{change}", case, change, events)

    for name in ("r01-quota-missing-resources", "r02-generic-validation",
                 "r03-webhook-with-saturation", "r04-unmatched-quota"):
        case = fixture(name)
        case.setdefault("limit_ranges", [])
        rs = case["replicasets"][0]
        del rs["metadata"]["generation"], rs["status"]["observedGeneration"]
        replay("guard-" + name[:3], case, "missing", ())

    # Reuse the same live counts and denial texts as the event-only matrix.
    seeds = {}
    def collect(name, case, expected, parents):
        live, cause, order, _ = expected
        if order == "base":
            seeds[live, cause] = case
    cause_cases(collect)
    for events in (False, True):
        for state in ("current", "stale", "missing"):
            case = copy.deepcopy(seeds[1, "quota"])
            case["replicasets"][0]["status"]["conditions"] = []
            dep = case["deployment"]
            case["events"][0]["involvedObject"].update(
                kind="Deployment", uid=dep["metadata"]["uid"], name=dep["metadata"]["name"])
            if state == "stale":
                dep["metadata"]["generation"] += 1
            if state == "missing":
                del dep["status"]["observedGeneration"]
            emit("dep-" + state, case, "dep-" + state, events)
        for live in (0, 1, 2):
            for state in ("current", "stale", "missing", "zero", "terminating", "unknown"):
                case = copy.deepcopy(seeds[live, "quota"])
                rs = case["replicasets"][0]
                if state == "stale":
                    rs["metadata"]["generation"] += 1
                elif state == "missing":
                    del rs["metadata"]["generation"], rs["status"]["observedGeneration"]
                elif state == "zero":
                    rs["spec"]["replicas"] = 0
                elif state == "terminating":
                    rs["metadata"]["deletionTimestamp"] = "2026-11-17T16:15:00Z"
                elif state == "unknown":
                    del rs["spec"]["replicas"]
                expected = "quota" if state == "current" and live < 2 else "discard"
                emit(f"rs-{live}-{state}", case, expected, events)

            for cause in ("webhook", "webfull", "quota"):
                baseline = []
                for order in ("base", "first", "last", "clean", "noevent"):
                    case = copy.deepcopy(seeds[live, "webhook" if cause == "webfull" else cause])
                    if cause == "webfull":
                        case["quotas"] = copy.deepcopy(seeds[live, "quota"]["quotas"])
                    # The stale cause differs from the active one in both directions.
                    other = seeds[live, "limit" if cause == "quota" else "quota"]
                    old = copy.deepcopy(other["replicasets"][0])
                    old["metadata"].update(name="retired", uid="retired")
                    old["spec"]["replicas"] = 0
                    old["spec"]["template"]["spec"]["containers"][0]["image"] = "old:v1"
                    old["status"].update(replicas=0, readyReplicas=0, availableReplicas=0,
                                         fullyLabeledReplicas=0)
                    event = copy.deepcopy(other["events"][0])
                    event["involvedObject"].update(name="retired", uid="retired")
                    event["metadata"].update(name="retired-event", uid="retired-event")
                    if order != "base":
                        if order == "clean":
                            old["status"]["conditions"] = []
                        case["replicasets"].insert(0 if order == "first" else 1, old)
                        if order != "noevent":
                            case["events"].insert(0 if order == "first" else 1, event)
                    emit(f"old-{live}-{cause}-{order}", case, (live, cause, order, baseline), events)


def check_condition(label, expected, result, markdown):
    roots = {k: (f["detail"], f["confidence"]) for k, f in result.items()
             if f["layer"] in ("root_cause", "mechanism")}
    if isinstance(expected, tuple):
        live, cause, order, baseline = expected
        if order == "base":
            baseline.append(roots)
        else:
            assert roots == baseline[0], (label, roots, baseline)
        assert ("quota_exceeded" in roots) == (cause == "quota" and live < 2), label
        assert ("replicaset_create_failed" in result) == (live < 2), label
        assert "limitrange_reject" not in result, label
        if cause == "webfull":
            assert "quota_at_capacity" in result and "[quota_exceeded]" not in markdown, label
        assert ("hard ≥" in markdown) == (cause == "quota" and live < 2), label
        if order in ("first", "last", "noevent"):
            refs = result["insufficient_evidence"]["evidence_refs"]
            assert any(r["source"] == "replicaset" and r["object_name"] == "retired" for r in refs), label
        return
    if expected == "quota":
        assert "quota_exceeded" in roots and "replicaset_create_failed" in roots, label
        assert ("hard ≥4" if "-rs-0-" in label else "hard ≥3") in markdown, label
        return
    if expected == "dep-current":
        assert "deployment_stalled" in result, label
        assert ("quota_exceeded" in roots) == label.endswith("-events"), label
        return
    assert not roots and "hard ≥" not in markdown, (label, roots)
    if "-mixed-" in label:
        assert "workload_no_pods" not in result and "historical_failed_create" not in result, label
    if expected != "cleared":
        check_discarded(result, markdown, label, "deployment" if expected.startswith("dep-") else "replicaset")


def revision_cases(replay):
    # Keep the entire blocked RS list, including the old RS that still serves
    # all replicas. Aggregate counts alone cannot distinguish these two reads.
    with zipfile.ZipFile(ROOT / "eval/results/mooncakes-0.1.28-rollout-evidence.zip") as archive:
        for size, prefix in ((1, "fixed-quota-"), (3, "")):
            blocked = json.loads(archive.read(prefix + "blocked.json"))
            done = json.loads(archive.read(prefix + "recovered.json"))
            assert done["deployment"]["status"]["updatedReplicas"] == size
            assert blocked["deployment"]["metadata"]["uid"] == done["deployment"]["metadata"]["uid"]
            for mode in ("mixed", "done", "blocked"):
                losses = ("base", "annotation") if mode == "blocked" else ("base", "annotation", "updated", "both")
                for events in ("events", "none"):
                    for pods in ("full", "denied", "page"):
                        for loss in losses:
                            case = copy.deepcopy(blocked if mode == "blocked" else done)
                            if mode == "mixed":
                                case["replicasets"] = copy.deepcopy(blocked["replicasets"])
                            dep = case["deployment"]
                            if loss in ("annotation", "both"):
                                del dep["spec"]["template"]["metadata"]["annotations"]["test-revision"]
                            if loss in ("updated", "both"):
                                del dep["status"]["updatedReplicas"]
                            status = case.setdefault("data_status", {})
                            if events == "none":
                                case["events"] = []
                                status["events"] = "empty"
                            if pods != "full":
                                case["pods"] = []
                                status["pods"] = ({"state": "unavailable", "reason": "HTTP 403 Forbidden"}
                                                  if pods == "denied" else {"state": "truncated", "seen": 0})
                            key = f"rollmix-{size}-{mode}-{events}-{pods}-{loss}"
                            replay(key, case, (mode, events, pods, loss), ())


def check_revision(label, expected, result, markdown):
    mode, events, pods, loss = expected
    assert "workload_no_pods" not in result, label
    if pods != "full":
        assert ("403" if pods == "denied" else "truncated") in markdown, label
        assert "insufficient_evidence" in result and "hard ≥" not in markdown, label
    history = mode == "done" and (events, pods, loss) == ("events", "full", "base")
    assert ("historical_failed_create" in result) == history, label
    assert ("[historical_failed_create]" in markdown) == history, label
    if mode == "blocked" and loss == "base":
        assert result["quota_exceeded"]["layer"] == "root_cause", label
        assert "replicaset_create_failed" in result and "[quota_exceeded]" in markdown, label
        if pods == "full":
            assert "rollout_blocked" in result, label
    else:
        assert not any(f["layer"] in ("root_cause", "mechanism") for f in result.values()), label
        assert "hard ≥" not in markdown and "[quota_exceeded]" not in markdown, label
        if mode != "done":
            check_discarded(result, markdown, label)


def monotone_cases(replay):
    """Compare evidence deletions with an intact parent, never just a case count."""
    def variants(name, seed, index, expected):
        uid = seed["deployment"]["metadata"]["uid"]
        owners = {rs["metadata"]["uid"] for rs in seed["replicasets"]
                  if any(ref["uid"] == uid for ref in rs["metadata"]["ownerReferences"])}
        for events in ("events", "none"):
            baseline = []
            for loss in ("base", "flag", "condition", "allready", "denied",
                         "page", "empty", "rstotal", "both"):
                case = copy.deepcopy(seed)
                status = case.setdefault("data_status", {})
                if events == "none":
                    case["events"] = []
                    status["events"] = "empty"
                if loss in ("flag", "condition", "allready"):
                    pods = [p for p in case["pods"] if any(ref["uid"] in owners
                            for ref in p["metadata"].get("ownerReferences", []))]
                    assert pods, name
                    if loss == "flag":
                        ready = next(c for c in pods[0]["status"]["conditions"] if c["type"] == "Ready")
                        del ready["status"]
                    else:
                        for pod in (pods if loss == "allready" else pods[:1]):
                            del pod["status"]["conditions"]
                if loss in ("denied", "page", "empty", "both"):
                    case["pods"] = []
                    status["pods"] = {
                        "denied": {"state": "unavailable", "reason": "HTTP 403 Forbidden"},
                        "page": {"state": "truncated", "seen": 0},
                    }.get(loss, "empty")
                if loss in ("rstotal", "both"):
                    del case["replicasets"][index]["status"]["replicas"]
                replay(f"mono-{name}-{events}-{loss}", case, (expected, loss, baseline), ())

    with zipfile.ZipFile(ROOT / "eval/results/mooncakes-0.1.27-rollout-evidence.zip") as archive:
        for n, prefix in ((1, "fixed-quota-"), (3, "")):
            blocked = json.loads(archive.read(prefix + "blocked.json"))
            done = json.loads(archive.read(prefix + "recovered.json"))
            before = next(i for i, r in enumerate(blocked["replicasets"])
                          if any(c["reason"] == "FailedCreate" for c in r["status"].get("conditions", [])))
            failed = blocked["replicasets"][before]
            index = next(i for i, r in enumerate(done["replicasets"])
                         if r["metadata"]["uid"] == failed["metadata"]["uid"])
            assert done["deployment"]["status"]["availableReplicas"] == n
            variants(f"{n}-blocked", blocked, before, "blocked")
            for mode in ("clean", "object", "status", "residual"):
                seed = copy.deepcopy(done)
                if mode == "object":
                    seed["replicasets"][index] = failed
                elif mode == "status":
                    seed["replicasets"][index]["status"] = failed["status"]
                elif mode == "residual":
                    seed["replicasets"][index]["status"]["conditions"] = failed["status"]["conditions"]
                variants(f"{n}-{mode}", seed, index, mode)

    # An active, non-ready Pod already occupies a replica. Compare an actual
    # shortage with the same two active Pods in three readiness states.
    for mode in ("short", "ready", "running", "pending"):
        seed = two_ready()
        if mode != "short":
            ready = 2 if mode == "ready" else 1
            for obj in (seed["deployment"], seed["replicasets"][0]):
                obj["spec"]["replicas"] = 2
                obj["status"].update(readyReplicas=ready, availableReplicas=ready)
            seed["deployment"]["status"]["unavailableReplicas"] = 2 - ready
            if ready == 1:
                seed["pods"][1]["status"] = {
                    "phase": mode.capitalize(), "conditions": [{"type": "Ready", "status": "False"}],
                }
        variants(f"2-{mode}", seed, 0, mode)

    for name in ("r01-quota-missing-resources", "r02-generic-validation",
                 "r03-webhook-with-saturation", "r04-unmatched-quota"):
        case = fixture(name)
        case.setdefault("limit_ranges", [])
        del case["replicasets"][0]["status"]["replicas"]
        del case["deployment"]["status"]
        replay("mono-" + name[:3], case, ("legacy", "base", []), ())


def check_monotone(label, expected, result, markdown):
    mode, loss, baseline = expected
    causes = {k for k, v in result.items() if v["layer"] in ("root_cause", "mechanism")}
    if loss == "base":
        baseline.append(causes)
    else:
        assert causes <= baseline[0], (label, causes, baseline)
    assert "workload_no_pods" not in result, label
    if loss in ("denied", "page"):
        marker = "403" if loss == "denied" else "truncated"
        assert marker in markdown and "insufficient_evidence" in result, label
    if mode in ("blocked", "short") and loss not in ("rstotal", "both"):
        assert {"quota_exceeded", "replicaset_create_failed"} <= causes, label
        assert "[quota_exceeded]" in markdown, label
        if mode == "blocked" and loss == "base":
            assert "rollout_blocked" in result, label
        if mode == "short" and loss == "base":
            assert "hard ≥3" in markdown, label
    else:
        assert not causes and "hard ≥" not in markdown, (label, causes)
        if mode != "clean":
            check_discarded(result, markdown, label)
        elif loss == "base" and "-events-" in label:
            assert "historical_failed_create" in result, label
    if loss in ("denied", "page", "empty", "rstotal", "both"):
        assert "hard ≥" not in markdown, label
    if "已达到替换目标" in markdown:
        assert not causes, label


def recovery_cases(replay):
    # The release archive is checked into Git. Replay unchanged kind objects
    # before deriving controls, including the second Deployment in the 1/1 run.
    archive = ROOT / "eval/results/mooncakes-0.1.24-rollout-evidence.zip"
    with zipfile.ZipFile(archive) as z:
        for size, prefix in ((3, ""), (1, "fixed-quota-")):
            label = f"recovery-{size}-"
            blocked = json.loads(z.read(prefix + "blocked.json"))
            done = json.loads(z.read(prefix + "recovered.json"))
            assert done["deployment"]["status"]["updatedReplicas"] == size
            assert done["deployment"]["status"]["availableReplicas"] == size
            assert blocked["deployment"]["status"]["availableReplicas"] == size
            replay(label + "blocked", blocked, "blocked", ())
            replay(label + "done", done, "done", ())

            clean = copy.deepcopy(done)
            clean["events"] = [e for e in clean["events"] if e["reason"] != "FailedCreate"]
            replay(label + "clean", clean, "clean", ())

            # A feasible future path is not proof of recovery.
            plan = copy.deepcopy(blocked)
            for q in plan["quotas"]:
                q["spec"]["hard"]["pods"] = q["status"]["hard"]["pods"] = "6"
            replay(label + "plan", plan, "plan", ())

            partial = copy.deepcopy(done)
            del partial["deployment"]["status"]["updatedReplicas"]
            replay(label + "unknown", partial, "unknown", ())

            # No loss of recovery evidence can turn a retained event into a cause.
            uid = done["deployment"]["metadata"]["uid"]
            index = next(i for i, rs in enumerate(done["replicasets"])
                         if rs["spec"]["replicas"] and any(ref["uid"] == uid
                         for ref in rs["metadata"]["ownerReferences"]))
            for level, fields in (("dep", ("replicas", "readyReplicas", "availableReplicas", "observedGeneration")),
                                  ("rs", ("replicas", "readyReplicas", "availableReplicas", "observedGeneration"))):
                for field in fields:
                    sample = copy.deepcopy(done)
                    obj = sample["deployment"] if level == "dep" else sample["replicasets"][index]
                    del obj["status"][field]
                    replay(label + level + "-" + field, sample, "unknown", ())

            sample = copy.deepcopy(done)
            for pod in sample["pods"]:
                pod["status"].pop("conditions", None)
            replay(label + "pod-ready", sample, "unknown", ())

            # The same loss is replayed as a snapshot status and real HTTP
            # response. Preserve the active RS on a partial page to keep UID evidence.
            for source in ("pods", "replicasets"):
                for state in ("unavailable", "truncated"):
                    for suffix, base in (("", done), ("-unknown", partial)):
                        sample = copy.deepcopy(base)
                        if state == "unavailable":
                            sample[source] = []
                            status = {"state": state, "reason": "HTTP 403 Forbidden"}
                        else:
                            sample[source] = [] if source == "pods" else [sample[source][index]]
                            status = {"state": state, "seen": len(sample[source])}
                        sample["data_status"][source] = status
                        expected = "unbound" if source == "replicasets" and state == "unavailable" else "unknown"
                        replay(label + source + "-" + state + suffix, sample, expected, ())

            conflict = copy.deepcopy(done)
            active = conflict["replicasets"][index]
            active["status"]["conditions"] = [{
                "type": "ReplicaFailure", "status": "True", "reason": "FailedCreate",
                "message": "exceeded quota: slots, requested: pods=1, used: pods=5, limited: pods=5",
            }]
            replay(label + "conflict", conflict, "conflict", ())
            other = copy.deepcopy(conflict)
            other["replicasets"][index]["status"]["conditions"][0]["message"] = "unsupported field value"
            replay(label + "changed-cause", other, "changed", ())


def check_recovery(label, expected, result, markdown):
    history = "historical_failed_create"
    assert (history in result) == (f"[{history}]" in markdown) == (expected == "done"), label
    if expected in ("done", "clean"):
        assert "已达到替换目标" in result["rollout_reachable"]["detail"], label
        assert ("quota_at_capacity" in result) == ("-recovery-1-" in label), label
        assert not any(f["layer"] in ("root_cause", "mechanism") for f in result.values()), label
        for rule in ("quota_exceeded", "limitrange_reject", "replicaset_create_failed"):
            assert rule not in result and f"[{rule}]" not in markdown, label
        if expected == "done":
            record = result[history]
            assert record["layer"] == "related" and "历史创建失败" in markdown, label
            refs = record["evidence_refs"]
            assert any(r["source"] == "events" and r.get("observed_at")
                       and "exceeded quota" in r["observed_value"] for r in refs), label
            assert any(r["field_path"] == "status.updatedReplicas" for r in refs), label
    elif expected in ("unknown", "unbound", "changed", "conflict"):
        # Preserve the loss and any attributable event. A projection alone
        # cannot certify either recovery or ongoing failure.
        warning = result["insufficient_evidence"]
        assert "[insufficient_evidence]" in markdown, label
        assert not any(f["layer"] == "root_cause" for f in result.values()), label
        for rule in ("quota_exceeded", "limitrange_reject", "workload_no_pods"):
            assert rule not in result and f"[{rule}]" not in markdown, label
        assert "replicaset_create_failed" not in result and "[replicaset_create_failed]" not in markdown, label
        assert not any(f["layer"] == "mechanism" for f in result.values()), label
        if expected in ("changed", "conflict"):
            check_discarded(result, markdown, label)
        refs = warning["evidence_refs"]
        events = [r for r in refs if r["source"] == "events"]
        if expected == "unbound":
            assert not events, label
        else:
            assert "时效未判定" in markdown and "exceeded quota" in markdown, label
            assert any(r.get("observed_at") and "exceeded quota" in r["observed_value"] for r in events), label
        if "-truncated" in label or "-unavailable" in label:
            key = "pods" if "-pods-" in label else "replicasets"
            marker = "truncated" if "-truncated" in label else "403"
            assert any(r["field_path"] == "data_status." + key and marker in r["observed_value"]
                       for r in refs), label
        elif label.endswith("-unknown"):
            assert "已达到替换目标" in result["rollout_reachable"]["detail"], label
            assert ("quota_at_capacity" in result) == ("-recovery-1-" in label), label
    elif expected in ("blocked", "plan"):
        assert result["quota_exceeded"]["layer"] == "root_cause", label
        assert "replicaset_create_failed" in result, label
        if expected == "blocked":
            assert "rollout_blocked" in result, label
        if expected == "plan":
            assert "存在完成替换的路径" in result["rollout_reachable"]["detail"], label


def run_combinations(replay):
    revision_cases(replay)
    monotone_cases(replay)
    condition_cases(replay)
    cause_cases(replay)
    recovery_cases(replay)
    event_cases(replay)
    ready_deletions(replay)
    target_deletions(replay)
    usage_cases(replay)
    namespace_cases(replay)
    occupancy_cases(replay)
    management_cases(replay)
    partial_deletions(replay)
    for name, case, expected in identity_cases():
        replay(name, case, expected, ())
    terminal_deletions(replay)
    for name, case, expected in combination_cases():
        replay(name, case, expected, ())

    # Each bit removes one generation field, in Deployment then RS order.
    # Compare every single-deletion edge, not just one ordering of the fields.
    seeds = []
    for stale in ("current", "dep", "rs", "both"):
        base = zero_rollout()
        if stale in ("dep", "both"):
            base["deployment"]["status"]["observedGeneration"] = 2
        if stale in ("rs", "both"):
            base["replicasets"][0]["status"]["observedGeneration"] = 1
        seeds.append((stale, base, "zero" if stale == "current" else "状态过期"))
    seeds.append(("first", fixture("e01-quota-zero-pods"), "zero"))
    quota = fixture("e01-quota-zero-pods")
    quota["deployment"]["status"]["replicas"] = 0
    seeds.append(("quota", quota, "zero"))
    truncated = zero_rollout()
    truncated["data_status"] = {"pods": {"state": "truncated", "seen": 0}}
    seeds.append(("truncated", truncated, "truncated"))

    edges = 0
    for name, base, initial in seeds:
        verdicts = {}
        for mask in range(16):
            case = copy.deepcopy(base)
            parents = {}
            for index, obj in enumerate((case["deployment"], case["replicasets"][0])):
                for offset, (section, key) in enumerate((("metadata", "generation"),
                                                         ("status", "observedGeneration"))):
                    bit = 1 << (2 * index + offset)
                    if mask & bit:
                        del obj[section][key]
                        parents[mask ^ bit] = verdicts[mask ^ bit]
            label = f"erase-{name}-{mask:04b}"
            expected = "代次不完整" if mask else initial
            verdicts[mask] = replay(label, case, expected, parents)
            edges += len(parents)
    assert edges == 32 * len(seeds)
    print(f"Checked {edges} single-field deletions across {len(seeds)} inputs")


def check_combination(label, case, expected, args, env=None, responses=None, parents=None):
    conflict = "-identity-" in label and expected != "zero"
    exit_code = 1 if conflict else 0
    report = run_cli(args, env=env, exit_code=exit_code)
    result = findings(report)
    markdown = run_cli(args, env=env, markdown=True, exit_code=exit_code)
    precise = any("hard ≥" in f["detail"] for f in result.values())
    assert precise == ("hard ≥" in markdown), label
    zero = "workload_no_pods" in result
    assert zero == ("[workload_no_pods]" in markdown), label
    if parents:
        for parent, (was_zero, was_precise) in parents.items():
            assert was_precise or not precise, f"{label}: deletion from {parent:04b} restored quota estimate"
            assert was_zero or not zero, f"{label}: deleting evidence from {parent:04b} created a zero verdict"
    if "-target-" in label:
        if "-truncated" in label:
            assert "truncated" in markdown, label
        if "-quota-" in label or "-partial-" in label:
            assert "quota_exceeded" in result and precise == label.endswith("-full"), label
        if "-rollout-" in label:
            assert ("rollout_blocked" in result) == label.endswith("-full"), label
        if expected == "spec.replicas":
            refs = result["insufficient_evidence"]["evidence_refs"]
            assert not any(r["resource_kind"] == "Deployment" and r["field_path"] == "spec.replicas"
                           for r in refs), label
            assert not zero and not precise, label
    if "-usage-" in label:
        assert "quota_exceeded" in result and "[quota_exceeded]" in markdown, label
        assert not zero and precise == (expected == "positive"), label
        if precise:
            limit = "hard ≥4" if "-external-" in label else "hard ≥3"
            assert limit in result["quota_exceeded"]["detail"] and limit in markdown, label
        else:
            warning = result["insufficient_evidence"]
            evidence = "\n".join(warning["evidence"])
            paths = {r["field_path"] for r in warning["evidence_refs"]}
            assert expected in evidence and expected in markdown, label
            if "-low" in label or "-both-" in label:
                assert "低于已观察到" in evidence and "低于已观察到" in markdown, label
                assert {"status.used.pods", "observed_non_terminal_pod_minimum"} <= paths, label
            if "-drift-" in label or "-both-" in label:
                assert {"spec.hard.pods", "status.hard.pods"} <= paths, label
            if "-scoped-" in label:
                assert "存在作用域" in evidence and "低于已观察到" not in evidence, label
            assert ("归属 Pod 总数无法确定" in evidence) == (not label.endswith("-full")), label
    if "-deficit-" in label:
        assert not zero, label
        check_generation_cause(case, result, markdown, label)
        assert precise == (expected == "positive"), label
        if precise:
            quota = result["quota_exceeded"]
            assert "hard ≥3" in quota["detail"] and "hard ≥3" in markdown, label
            for key in ("status.replicas", "metadata.generation", "status.observedGeneration"):
                assert {r["resource_kind"] for r in quota["evidence_refs"]
                        if r["field_path"] == key} == {"Deployment", "ReplicaSet"}, label
        else:
            assert "至少观察到" in markdown, label
    if "-erase-" in label:
        if "-first-" in label or "-quota-" in label:
            check_generation_cause(case, result, markdown, label)
        if "-truncated-" in label:
            assert "truncated" in markdown, label
        if not zero:
            assert "hard ≥" not in markdown, label
    if "-rollmix-" in label:
        check_revision(label, expected, result, markdown)
    elif "-mono-" in label:
        check_monotone(label, expected, result, markdown)
    elif "-guard-" in label:
        check_condition(label, expected, result, markdown)
    elif "-cause-" in label:
        check_cause(label, expected, result, markdown)
    elif "-recovery-" in label:
        check_recovery(label, expected, result, markdown)
    elif "-eventuid-" in label:
        quota = "-r05-" in label
        rule = "quota_exceeded" if quota else "limitrange_reject"
        verified = expected == "condition"
        uid_gap = expected not in ("current", "old", "foreign")
        assert zero and precise == (verified and quota), label
        assert (rule in result) == (f"[{rule}]" in markdown) == verified, label
        assert ("replicaset_create_failed" in result) == verified, label
        assert ("insufficient_evidence" in result) == (quota or uid_gap or expected == "current"), label
        if uid_gap:
            warning = result["insufficient_evidence"]
            assert any(ref["field_path"] == "involvedObject.uid" for ref in warning["evidence_refs"]), label
            assert "involvedObject.uid" in markdown, label
        if expected == "current":
            assert "时效未判定" in markdown, label
            refs = result["insufficient_evidence"]["evidence_refs"]
            assert any(r["source"] == "events" and r["observed_value"] == case["events"][0]["message"]
                       for r in refs), label
        if verified:
            sources = {ref["source"] for ref in result[rule]["evidence_refs"]}
            assert "replicaset" in sources and "events" not in sources, label
            if quota:
                assert "hard ≥11" in markdown, label
        elif quota:
            assert "quota_at_capacity" in result, label
    elif "-readygrid-" in label:
        assert set(result) == {"insufficient_evidence"}, (label, result.keys())
        assert not zero and not precise and "[insufficient_evidence]" in markdown, label
        check_degraded(report, "归属 Pod 总数无法确定", ready=0)
    elif label.endswith("-two-ready-control"):
        assert not result, (label, result.keys())
    elif "-manager-" in label:
        assert zero == (expected == "zero"), label
        assert precise == (expected in ("zero", "partial")), label
        assert ("insufficient_evidence" in result) == (expected in ("ambiguous", "gap")), label
        projected = {k for k in result if k.startswith("rollout_")}
        assert projected == ({"rollout_blocked"} if expected == "blocked" else set()), label
        if precise:
            assert "hard ≥3" in result["quota_exceeded"]["detail"] and "hard ≥3" in markdown, label
        if expected == "ambiguous":
            assert "controller=true" in markdown, label
        if expected in ("ambiguous", "gap"):
            assert "[insufficient_evidence]" in markdown and "[rollout_" not in markdown, label
            if "-rs-" in label:
                assert "replicaset_create_failed" not in result and "quota_exceeded" not in result, label
        if expected == "healthy":
            assert not result, label
    elif "-occupancy-" in label:
        assert zero == ("-occupancy-zero-" in label and not label.endswith("truncated")), label
        assert "quota_exceeded" in result and "[quota_exceeded]" in markdown, label
        assert precise == expected.startswith("hard ≥"), label
        assert ("insufficient_evidence" in result) == (not precise), label
        assert expected in markdown, label
        if precise:
            assert expected in result["quota_exceeded"]["detail"], label
        else:
            warning = result["insufficient_evidence"]
            assert expected in "\n".join(warning["evidence"]), label
            if expected in ("metadata.namespace", "status.phase"):
                assert "命名空间占用不明" in markdown, label
                pod = case["pods"][0 if "-owned-" in label else -1]
                assert any(r["resource_kind"] == "Pod" and r["field_path"] == expected
                           and r["object_name"] == pod["metadata"]["name"]
                           for r in warning["evidence_refs"]), label
            if label.endswith("truncated"):
                assert "truncated" in markdown, label
    elif "-nsquota-" in label:
        assert zero == ("-nsquota-zero-" in label), label
        assert "quota_exceeded" in result and "[quota_exceeded]" in markdown, label
        assert precise == expected.startswith("hard ≥"), label
        assert ("insufficient_evidence" in result) == (not precise), label
        assert expected in markdown, label
        if precise:
            assert expected in result["quota_exceeded"]["detail"], label
        else:
            warning = result["insufficient_evidence"]
            assert expected in "\n".join(warning["evidence"]), label
            if expected.startswith("metadata."):
                assert not any(r["resource_kind"] == "ResourceQuota"
                               for r in result["quota_exceeded"]["evidence_refs"]), label
            else:
                assert any(r["field_path"] == "observed_namespace_non_terminal_pod_minimum"
                           and r["observed_value"] == str(len(case["pods"]))
                           for r in warning["evidence_refs"]), label
            if label.endswith(("-truncated", "-missing")):
                assert ("truncated" if label.endswith("-truncated") else "spec.replicas") in markdown, label
    elif conflict:
        assert report["phase"] == "Unknown" and report["target"] == case["target_name"], label
        assert list(result) == ["insufficient_evidence"] and not report.get("summary"), label
        assert result["insufficient_evidence"]["evidence_refs"][0]["field_path"] == expected, label
        assert "目标身份冲突" in markdown and expected in markdown and not precise, label
    elif expected == "event-only" or label.endswith("-reject-1-01"):
        assert zero == (expected == "zero") and not precise, label
        check_uncertain_event(result, label)
        assert "时效未判定" in markdown, label
    elif expected in ("zero", "positive"):
        assert "insufficient_evidence" not in result, (label, result.keys())
        assert zero == (expected == "zero"), label
        if expected == "zero":
            totals = [r for r in result["workload_no_pods"]["evidence_refs"]
                      if r["field_path"] == "status.replicas" and r["observed_value"] == "0"]
            assert totals, label
            if "replicas" not in case["deployment"].get("status", {}):
                refs = result["workload_no_pods"]["evidence_refs"]
                for path in ("metadata.annotations[deployment.kubernetes.io/revision]",
                             "metadata.generation", "status.observedGeneration"):
                    assert {r["resource_kind"] for r in refs if r["field_path"] == path
                            and r["observed_value"] == "1"} == {"Deployment", "ReplicaSet"}, label
        if label.endswith("quota-zero"):
            assert "quota_exceeded" in result, label
    else:
        assert "insufficient_evidence" in result, (label, result.keys())
        if "-usage-" not in label:
            check_degraded(report, expected, ready=0)
        assert "[workload_no_pods]" not in markdown and expected in markdown, label
        if expected == "Available=True":
            assert any("conditions" in ref["field_path"] and ref["observed_value"] == "True"
                       for ref in result["insufficient_evidence"]["evidence_refs"]), label
    if "-generation-" in label:
        if expected in ("状态过期", "代次冲突"):
            refs = result["insufficient_evidence"]["evidence_refs"]
            for kind, objects in (("Deployment", [case["deployment"]]), ("ReplicaSet", case["replicasets"])):
                for obj in objects:
                    current = obj["metadata"].get("generation")
                    seen = obj["status"].get("observedGeneration")
                    if current == seen:
                        continue
                    pairs = {(r["field_path"], r["observed_value"]) for r in refs
                             if r["resource_kind"] == kind and r["object_name"] == obj["metadata"]["name"]}
                    assert {("metadata.generation", str(current)),
                            ("status.observedGeneration", str(seen))} <= pairs, label
            assert "hard ≥" not in markdown, label
        if "-truncated-" in label:
            assert "truncated" in markdown, label
        if "-generation-quota-" in label:
            check_generation_cause(case, result, markdown, label)
    if expected == "旧 ReplicaSet 漏采":
        assert "hard ≥" not in markdown, label
        refs = result["insufficient_evidence"]["evidence_refs"]
        assert any(r["resource_kind"] == "ReplicaSet" and r["field_path"] == "status.replicas"
                   and r["observed_value"] == "0" for r in refs), label
    if "-revision-" in label and "-revision-live-" not in label and case["events"]:
        check_generation_cause(case, result, markdown, label)
    if "-coverage-" in label and expected == "未覆盖":
        refs = result["insufficient_evidence"]["evidence_refs"]
        assert any(r["field_path"] == "spec.replicas" and r["resource_kind"] == "Deployment"
                   and r["observed_value"] == "3" for r in refs), label
    if "-deleting-" in label:
        assert "workload_no_pods" not in result, label
        if expected == "positive":
            assert "hard ≥2" in result["quota_exceeded"]["detail"] and "hard ≥2" in markdown, label
        elif label.endswith("-direct-zero"):
            assert "quota_exceeded" in result and "hard ≥" not in markdown, label
        else:
            check_uncertain_event(result, label)
            assert "hard ≥" not in markdown, label
        if expected == "status.terminatingReplicas" and "-invalid-" not in label:
            refs = result["insufficient_evidence"]["evidence_refs"]
            assert any(r["field_path"] == expected and r["observed_value"] in ("1", "2")
                       for r in refs), label
    if "-loss-" in label:
        check_generation_cause(case, result, markdown, label)
        if expected == "positive":
            assert "hard ≥2" in result["quota_exceeded"]["detail"], label
        else:
            assert "hard ≥" not in markdown, label
    if "-reject-" in label:
        event_only_gap = label.endswith(("-reject-0-01", "-reject-1-01"))
        if event_only_gap:
            check_uncertain_event(result, label)
        has_failure = label.endswith(("-reject-1-10", "-reject-1-11"))
        if label.endswith(("-reject-0-10", "-reject-0-11")):
            check_discarded(result, markdown, label)
        assert ("replicaset_create_failed" in result) == has_failure, label
        assert ("quota_exceeded" in result) == has_failure, label
        if expected == "zero":
            assert result["workload_no_pods"]["confidence"] == 0.9, label
        else:
            assert "hard ≥" not in markdown, label
    if label.endswith(("subset-live-old", "revision-live-old")):
        assert "rollout_blocked" in result, label
    if "-phase-e0" in label:
        quota = result["quota_exceeded"]
        assert "[quota_exceeded]" in markdown and "workload_no_pods" not in result, label
        if expected == "positive":
            assert "hard ≥2" in quota["detail"] and "hard ≥2" in markdown, label
        else:
            assert "hard ≥" not in markdown and "至少观察到" in markdown, label
    if "-terminal-" in label or "-readiness-" in label:
        assert "workload_no_pods" not in result and "[workload_no_pods]" not in markdown, label
        if "-e02-" in label and "-no-status" in label:
            check_uncertain_event(result, label)
        elif "-e02-lost-counts-" in label:
            check_generation_cause(case, result, markdown, label)
            assert "hard ≥" not in markdown, label
        elif "-e02-" in label:
            quota = result["quota_exceeded"]
            if expected == "positive":
                assert "hard ≥2" in quota["detail"] and "hard ≥2" in markdown, label
                refs = {r["field_path"]: r["observed_value"] for r in quota["evidence_refs"]}
                assert (refs["owned_pod_count"], refs["owned_non_terminal_pod_count"]) == ("2", "1")
            else:
                assert "hard ≥" not in markdown, label
    if responses is None:
        save_evidence(label, case, report, markdown)
    else:
        save_evidence(label, responses, report, markdown, api=True)
    print(f"PASS {label}")
    return zero, precise


def offline_combinations():
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "combo.json"

        def replay(name, case, expected, parents):
            path.write_text(json.dumps(case), encoding="utf-8")
            return check_combination("offline-" + name, case, expected,
                                     ["--snapshot", str(path)], parents=parents)

        run_combinations(replay)


def api_pages():
    snapshot = known_ready_snapshot()
    filler = {
        "metadata": {"name": "foreign", "uid": "foreign", "ownerReferences": [{"controller": True, "uid": "foreign-dep", "kind": "Deployment", "name": "foreign"}]}
    }

    # Exact page size must not introduce 999 duplicate identities.
    foreign = [copy.deepcopy(filler) for _ in range(1000)]
    for i, rs in enumerate(foreign):
        rs["metadata"].update(name=f"foreign-{i}", uid=f"foreign-{i}")

    class ApiHandler(BaseHTTPRequestHandler):
        def do_POST(self):
            self.server.summary_requests += 1
            self.send_error(500)

        def do_GET(self):
            url = urlsplit(self.path)
            key = url.path.rsplit("/", 1)[-1]
            if key == snapshot["target_name"]:
                if "/pods/" in url.path:
                    self.send_json({"kind": "Status", "reason": "NotFound", "code": 404}, status=404)
                elif self.server.deployment_status is None:
                    self.close_connection = True
                elif self.server.deployment_status != 200:
                    status = self.server.deployment_status
                    self.send_json({"kind": "Status", "code": status}, status=status)
                else:
                    self.send_json(snapshot["deployment"])
                return
            assert parse_qs(url.query) == {"limit": ["1000"]}, url
            if key in self.server.pages:
                page = self.server.pages[key]
                self.send_json(page, status=page.get("code", 200))
                return
            keys = {"resourcequotas": "quotas", "limitranges": "limit_ranges"}
            self.send_json({"metadata": {}, "items": snapshot[keys.get(key, key)]})

        def send_json(self, payload, *, status=200):
            if self.server.record is not None:
                self.server.record[self.path] = payload
            body = json.dumps(payload).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass

    class CheckedServer(ThreadingHTTPServer):
        daemon_threads = False
        handler_failed = False

        def handle_error(self, request, client_address):
            self.handler_failed = True
            super().handle_error(request, client_address)

    with CheckedServer(("127.0.0.1", 0), ApiHandler) as server:
        server.summary_requests = 0
        server.deployment_status = 200
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            env = {key: value for key, value in os.environ.items()
                   if not key.startswith(("MOONMEDIC_LLM_", "MOONMEDIC_TOKEN", "MOONMEDIC_CA_FILE"))}
            env["MOONMEDIC_SERVER"] = f"http://127.0.0.1:{server.server_port}"
            args = ["--deployment", snapshot["ns"], snapshot["target_name"]]
            original = snapshot

            def replay(name, case, expected, parents):
                nonlocal snapshot
                snapshot = case
                server.pages = {}
                for source in ("pods", "replicasets"):
                    status = snapshot.get("data_status", {}).get(source, {})
                    state = status.get("state") if isinstance(status, dict) else status
                    meta = {"continue": "next"} if state == "truncated" else {}
                    if state == "unavailable":
                        server.pages[source] = {"kind": "Status", "code": 403, "reason": "Forbidden"}
                    else:
                        server.pages[source] = {"metadata": meta, "items": snapshot[source]}
                cli = ["--deployment", snapshot["ns"], snapshot["target_name"]]
                server.record = {}
                return check_combination("api-" + name, snapshot, expected, cli, env,
                                         server.record, parents)

            run_combinations(replay)
            snapshot = fixture("e01-quota-zero-pods")
            for source in ("pods", "replicasets"):
                server.pages = {source: {"metadata": {"remainingItemCount": 1}, "items": []}}
                server.record = {}
                check_combination("api-remaining-" + source, snapshot, "truncated",
                                  ["--deployment", snapshot["ns"], snapshot["target_name"]], env, server.record)
            server.record = None
            snapshot = original
            server.pages = {}
            cases = [
                ("exact-cap", [*snapshot["replicasets"], *foreign[:999]], "", None),
                ("server-ignored-cap", foreign + snapshot["replicasets"], "", "truncated(seen=1000)"),
                ("short-page", [filler], "opaque-token", "truncated(seen=1)"),
                ("empty-page", [], "opaque-token", "truncated(seen=0)"),
                ("invalid-continuation", [], 42, "invalid list metadata.continue"),
            ]
            for name, items, continuation, reason in cases:
                server.pages["replicasets"] = {"metadata": {"continue": continuation}, "items": items}
                result = run_cli(args, env=env)
                if reason is None:
                    ids = findings(result)
                    assert "insufficient_evidence" not in ids and not FORBIDDEN.intersection(ids), ids
                else:
                    check_degraded(result, reason)
                print(f"PASS api-{name}")
            env["MOONMEDIC_LLM_BASE_URL"] = env["MOONMEDIC_SERVER"] + "/v1"
            env["MOONMEDIC_LLM_MODEL"] = "test-narrator"
            server.pages["replicasets"] = {"metadata": {"continue": "opaque-token"}, "items": []}
            check_degraded(run_cli(args, env=env), "truncated(seen=0)")
            assert server.summary_requests == 0
            print("PASS incomplete-evidence-skips-llm")

            for status in (401, 403, 404, 503, None):
                server.deployment_status = status
                reason = f"HTTP {status}" if status else "集群请求失败"
                for mode, cli_args in (("explicit", args), ("fallback", args[1:])):
                    report = run_cli(cli_args, env=env, exit_code=1)
                    assert report["target_kind"] == "Deployment" and report["phase"] == "Unknown", report
                    assert [f["rule_id"] for f in report["findings"]] == ["insufficient_evidence"], report
                    warning = report["findings"][0]
                    assert warning["layer"] == "insufficient", warning
                    assert any(ref["resource_kind"] == "Deployment" and ref["field_path"] == "GET"
                               and ref["object_name"] == snapshot["target_name"]
                               and reason in ref["observed_value"] for ref in warning["evidence_refs"]), warning
                    assert not report.get("summary")
                    markdown = run_cli(cli_args, env=env, exit_code=1, markdown=True)
                    assert "[insufficient_evidence]" in markdown and reason in markdown, markdown
                    assert server.summary_requests == 0
                    print(f"PASS deployment-get-{status or 'disconnect'}-{mode}")
        finally:
            server.shutdown()
            thread.join()
    # server_close has joined all request threads, including failed handlers.
    assert not server.handler_failed, "unexpected exception in controlled API"


if __name__ == "__main__":
    offline()
    replica_counters()
    counter_provenance()
    terminal_quota()
    rejected_snapshots()
    offline_combinations()
    api_pages()
