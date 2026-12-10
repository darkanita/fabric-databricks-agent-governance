"""Databricks App entry point: a tiny chat page plus a JSON API.

POST /api/chat   {"question": "...", "history": [...]}  ->  {"answer": "...", "trace_id": "...", "version": "..."}
GET  /api/health                                         ->  version and prompt hash (used by the pre-flight check)
"""
from __future__ import annotations

import os

import mlflow
import uvicorn
from fastapi import FastAPI
from fastapi.responses import HTMLResponse
from pydantic import BaseModel

import agent

agent.enable_tracing()
app = FastAPI(title="Sales-ops agent")


class ChatRequest(BaseModel):
    question: str
    history: list[dict] | None = None


@app.get("/api/health")
def health() -> dict:
    s = agent.Settings()
    return {"status": "ok", "version": s.version, "target": s.target, "prompt_sha": agent.prompt_sha()}


@app.post("/api/chat")
def chat(req: ChatRequest) -> dict:
    text = agent.answer(req.question, req.history)
    return {"answer": text, "trace_id": mlflow.get_last_active_trace_id(), "version": agent.Settings().version}


PAGE = """<!doctype html><html><head><meta charset="utf-8"><title>Sales-ops agent</title>
<style>
 body{font-family:Inter,system-ui,sans-serif;max-width:760px;margin:40px auto;padding:0 16px;color:#1b1f24}
 header{display:flex;justify-content:space-between;align-items:baseline}
 #v{font:12px ui-monospace,monospace;background:#eef2f6;padding:4px 8px;border-radius:6px}
 #log{border:1px solid #d6dbe1;border-radius:10px;padding:16px;min-height:320px;margin:16px 0}
 .u{margin:10px 0;font-weight:600}.a{margin:10px 0 18px;white-space:pre-wrap}
 .t{font:11px ui-monospace,monospace;color:#6b7280}
 form{display:flex;gap:8px} input{flex:1;padding:10px;border:1px solid #c4cbd3;border-radius:8px;font-size:15px}
 button{padding:10px 16px;border:0;border-radius:8px;background:#0f6cbd;color:#fff;font-size:15px}
</style></head><body>
<header><h2>Sales-ops agent</h2><span id="v">...</span></header>
<div id="log"></div>
<form id="f"><input id="q" placeholder="Ask about a customer, an order or a discount" autofocus><button>Ask</button></form>
<script>
const log=document.getElementById('log'),hist=[];
fetch('api/health').then(r=>r.json()).then(h=>{document.getElementById('v').textContent=h.version+' | prompt '+h.prompt_sha});
document.getElementById('f').onsubmit=async e=>{e.preventDefault();const q=document.getElementById('q');const text=q.value.trim();if(!text)return;q.value='';
 log.insertAdjacentHTML('beforeend','<div class=u></div>');log.lastChild.textContent=text;
 const r=await fetch('api/chat',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({question:text,history:hist})});
 const d=await r.json();hist.push({role:'user',content:text},{role:'assistant',content:d.answer});
 log.insertAdjacentHTML('beforeend','<div class=a></div><div class=t></div>');
 log.children[log.children.length-2].textContent=d.answer;log.lastChild.textContent='trace '+(d.trace_id||'-');};
</script></body></html>"""


@app.get("/", response_class=HTMLResponse)
def index() -> str:
    return PAGE


if __name__ == "__main__":
    uvicorn.run(app, host="0.0.0.0", port=int(os.environ.get("DATABRICKS_APP_PORT", "8000")))
