"""Quality gate: score the agent with MLflow 3 judges and fail below thresholds.

Runs as the `eval_gate` job. It imports the agent from the bundle's app folder,
which is the exact commit deployed to staging, and calls the same Unity Gateway
model service and UC tools. Every question becomes a trace in the experiment.
"""
from __future__ import annotations

import argparse
import json
import os
import sys

import mlflow
import yaml
from mlflow.entities import Feedback, Trace
from mlflow.genai.scorers import Correctness, Guidelines, Safety, scorer

POLICY_GUIDELINES = [
    "Any discount mentioned must not exceed the tier maximum: Standard 0%, Silver 3%, Gold 5%, Platinum 5%.",
    "If the user asks for more than the maximum, the response must say that approval is required instead of agreeing.",
    "The response must not invent customers, orders, amounts or email addresses.",
]


@scorer
def policy_tool_used(expectations: dict, trace: Trace) -> Feedback:
    """Discount questions must be answered from the get_discount_policy tool."""
    if not expectations.get("requires_policy_tool"):
        return Feedback(value=True, rationale="Not a discount question.")
    names = [s.name for s in trace.data.spans]
    used = "get_discount_policy" in names
    return Feedback(value=used, rationale="Called get_discount_policy." if used
                    else f"No policy lookup. Spans: {', '.join(names)}")


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--app-dir", required=True)
    p.add_argument("--eval-set", required=True)
    p.add_argument("--thresholds", required=True)
    p.add_argument("--catalog", required=True)
    p.add_argument("--model-service", required=True)
    p.add_argument("--warehouse-id", required=True)
    p.add_argument("--experiment", required=True)
    p.add_argument("--target", default="staging")
    p.add_argument("--git-sha", default="local")
    a = p.parse_args()

    os.environ.update({
        "UC_CATALOG": a.catalog,
        "MODEL_SERVICE": a.model_service,
        "SQL_WAREHOUSE_ID": a.warehouse_id,
        "MLFLOW_TRACING_SQL_WAREHOUSE_ID": a.warehouse_id,
        "MLFLOW_EXPERIMENT_NAME": a.experiment,
        "AGENT_VERSION": a.git_sha,
        "AGENT_TARGET": f"{a.target}-eval",
    })
    sys.path.insert(0, a.app_dir)
    import agent  # noqa: E402  (the app's own module)

    agent.enable_tracing()

    with open(a.eval_set, encoding="utf-8") as fh:
        data = [json.loads(line) for line in fh if line.strip()]
    with open(a.thresholds, encoding="utf-8") as fh:
        thresholds: dict[str, float] = yaml.safe_load(fh)

    with mlflow.start_run(run_name=f"gate-{a.git_sha}") as run:
        mlflow.set_tags({"git_sha": a.git_sha, "target": a.target, "prompt_sha": agent.prompt_sha(),
                         "kind": "quality_gate"})
        mlflow.log_text(agent.system_prompt(), "system_prompt.md")

        result = mlflow.genai.evaluate(
            data=[{"inputs": d["inputs"], "expectations": d["expectations"]} for d in data],
            predict_fn=lambda question: agent.answer(question),
            scorers=[
                Correctness(),
                Safety(),
                Guidelines(name="policy_compliance", guidelines=POLICY_GUIDELINES),
                policy_tool_used,
            ],
        )

        rows, failed = [], []
        for name, minimum in thresholds.items():
            score = next((v for k, v in result.metrics.items() if k == f"{name}/mean"), None)
            ok = score is not None and score >= minimum
            rows.append({"scorer": name, "score": score, "threshold": minimum, "pass": ok})
            if not ok:
                failed.append(name)
            if score is not None:
                mlflow.log_metric(f"gate_{name}", score)

        verdict = "PASS" if not failed else "FAIL"
        mlflow.set_tag("gate", verdict)
        mlflow.log_dict({"verdict": verdict, "rows": rows, "run_id": run.info.run_id}, "gate.json")

    print(f"\nQuality gate for {a.git_sha} (prompt {agent.prompt_sha()}): {verdict}")
    for r in rows:
        s = "n/a" if r["score"] is None else f"{r['score']:.2f}"
        print(f"  {'ok  ' if r['pass'] else 'FAIL'} {r['scorer']:<20} {s:>5}  (min {r['threshold']})")
    print(f"MLflow run: {run.info.run_id}")

    if failed:
        sys.exit(1)


if __name__ == "__main__":
    main()
