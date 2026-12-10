"""Sales-ops agent: one LLM (through Unity Gateway) plus three Unity Catalog tools.

The same module runs inside the Databricks App and inside the evaluation job,
so the quality gate scores exactly the code and prompt that would ship.
"""
from __future__ import annotations

import hashlib
import json
import os
from functools import lru_cache
from pathlib import Path

import mlflow
from databricks.sdk import WorkspaceClient
from databricks.sdk.service.sql import StatementParameterListItem, StatementState
from mlflow.entities import SpanType
from openai import OpenAI

PROMPT_FILE = Path(__file__).parent / "prompts" / "system_prompt.md"
MAX_TOOL_ROUNDS = 4

TOOLS = [
    {
        "type": "function",
        "function": {
            "name": "get_discount_policy",
            "description": "Returns the approved discount policy for a customer tier (Standard, Silver, Gold, Platinum).",
            "parameters": {
                "type": "object",
                "properties": {"tier": {"type": "string", "description": "Customer tier"}},
                "required": ["tier"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "get_customer",
            "description": "Looks up a customer by (partial) name. Returns id, name, tier and region.",
            "parameters": {
                "type": "object",
                "properties": {"name": {"type": "string"}},
                "required": ["name"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "get_orders",
            "description": "Lists recent orders for a customer id, newest first.",
            "parameters": {
                "type": "object",
                "properties": {"customer_id": {"type": "string"}},
                "required": ["customer_id"],
            },
        },
    },
]

# Tool name -> (UC function, parameter name)
UC_FUNCTIONS = {
    "get_discount_policy": ("get_discount_policy", "tier"),
    "get_customer": ("get_customer", "name"),
    "get_orders": ("get_orders", "customer_id"),
}


class Settings:
    def __init__(self) -> None:
        self.catalog = os.environ.get("UC_CATALOG", "agent_gov")
        self.model_service = os.environ.get("MODEL_SERVICE", f"{self.catalog}.agent.agent_llm")
        self.warehouse_id = os.environ["SQL_WAREHOUSE_ID"]
        self.version = os.environ.get("AGENT_VERSION", "dev")
        self.target = os.environ.get("AGENT_TARGET", "local")


@lru_cache(maxsize=1)
def workspace() -> WorkspaceClient:
    # In Databricks Apps this picks up the app's own service principal
    # (DATABRICKS_CLIENT_ID / SECRET); in jobs, the job's run-as identity.
    return WorkspaceClient()


def system_prompt() -> str:
    return PROMPT_FILE.read_text(encoding="utf-8")


def prompt_sha() -> str:
    return hashlib.sha256(system_prompt().encode()).hexdigest()[:8]


def llm() -> OpenAI:
    w = workspace()
    bearer = w.config.authenticate()["Authorization"].split(" ", 1)[1]
    return OpenAI(api_key=bearer, base_url=f"{w.config.host.rstrip('/')}/ai-gateway/mlflow/v1")


def run_uc_function(settings: Settings, tool: str, args: dict) -> list[dict]:
    func, param = UC_FUNCTIONS[tool]
    with mlflow.start_span(name=tool, span_type=SpanType.TOOL) as span:
        span.set_inputs(args)
        resp = workspace().statement_execution.execute_statement(
            warehouse_id=settings.warehouse_id,
            statement=f"SELECT * FROM {settings.catalog}.agent.{func}(:p)",
            parameters=[StatementParameterListItem(name="p", value=str(args.get(param, "")))],
            wait_timeout="30s",
        )
        if resp.status.state != StatementState.SUCCEEDED:
            rows = [{"error": str(resp.status.error)}]
        else:
            cols = [c.name for c in resp.manifest.schema.columns]
            rows = [dict(zip(cols, r)) for r in (resp.result.data_array or [])]
        span.set_outputs(rows)
        return rows


@mlflow.trace(name="sales_ops_agent", span_type=SpanType.AGENT)
def answer(question: str, history: list[dict] | None = None) -> str:
    settings = Settings()
    mlflow.update_current_trace(tags={
        "agent_version": settings.version,
        "agent_target": settings.target,
        "prompt_sha": prompt_sha(),
    })

    messages = [{"role": "system", "content": system_prompt()}, *(history or []),
                {"role": "user", "content": question}]
    client = llm()

    for _ in range(MAX_TOOL_ROUNDS):
        resp = client.chat.completions.create(
            model=settings.model_service,
            messages=messages,
            tools=TOOLS,
            temperature=0,
            max_tokens=600,
        )
        msg = resp.choices[0].message
        if not msg.tool_calls:
            return msg.content or ""
        messages.append({"role": "assistant", "content": msg.content or "",
                         "tool_calls": [tc.model_dump() for tc in msg.tool_calls]})
        for tc in msg.tool_calls:
            args = json.loads(tc.function.arguments or "{}")
            result = run_uc_function(settings, tc.function.name, args)
            messages.append({"role": "tool", "tool_call_id": tc.id,
                             "content": json.dumps(result, default=str)})

    return "Sorry, I could not finish that request."


def enable_tracing() -> None:
    mlflow.set_tracking_uri("databricks")
    mlflow.set_experiment(os.environ.get("MLFLOW_EXPERIMENT_NAME", "/Shared/agent-governance-demo"))
    mlflow.openai.autolog()
