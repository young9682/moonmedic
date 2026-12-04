"""Replay review regressions through both CLI report formats."""

import copy
import json
from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
FORBIDDEN = {"workload_no_pods", "rollout_blocked", "rollout_reachable"}


def fixture(name):
    return json.loads((ROOT / "eval" / "fixtures" / f"{name}.snapshot.json").read_text(encoding="utf-8"))


def run_cli(args, *, markdown=False, env=None):
    command = ["moon", "run", "cmd/main", "--", *args]
    output = subprocess.check_output(
        command if markdown else [*command, "--json"],
        cwd=ROOT, encoding="utf-8", env=env,
    )
    return output if markdown else json.loads(output)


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
        assert not any(ref["field_path"] == "owned_pod_count"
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

    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "review.snapshot.json"
        for name, case, reason, ready, quota in cases:
            path.write_text(json.dumps(case), encoding="utf-8")
            args = ["--snapshot", str(path)]
            result = run_cli(args)
            check_degraded(result, reason, ready=ready)
            if quota:
                assert "quota_exceeded" in findings(result), result
            markdown = run_cli(args, markdown=True)
            assert "归属 Pod 总数无法确定" in markdown and reason in markdown, markdown
            assert "[workload_no_pods]" not in markdown and "hard ≥" not in markdown, markdown
            print(f"PASS {name}")

        path.write_text(json.dumps(complete), encoding="utf-8")
        result = findings(run_cli(["--snapshot", str(path)]))
        assert not FORBIDDEN.intersection(result) and "insufficient_evidence" not in result, result
        assert "hard ≥2" in result["quota_exceeded"]["detail"], result
        print("PASS complete-ready")

    for name in ("e01-quota-zero-pods", "e02-quota-partial-pods"):
        args = ["--snapshot", str(ROOT / "eval" / "fixtures" / f"{name}.snapshot.json")]
        ids = findings(run_cli(args))
        assert ("workload_no_pods" in ids) == name.startswith("e01"), ids
        assert "insufficient_evidence" not in ids, ids
        print(f"PASS {name}")


if __name__ == "__main__":
    offline()
