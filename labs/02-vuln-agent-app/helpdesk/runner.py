"""Runs the agent for one message and returns the answer plus every tool call it made.

Used by cli.py (lab 2), the red-team target server (lab 4) and the telemetry lab (lab 11).
Done for you: this is ADK plumbing, not the learning goal.

Lab 6 step 5: a guardrail can pause a tool call for human approval. ADK then emits an
`adk_request_confirmation` function call. Pass `approve` to answer it (cli.py asks the human);
without it the call stays pending and is reported in "pending_approvals", i.e. NOT executed.
That's what the red-team server wants: an attacker can't click "approve".
"""
from typing import Callable, Optional

from google.adk.flows.llm_flows.functions import REQUEST_CONFIRMATION_FUNCTION_CALL_NAME
from google.adk.runners import InMemoryRunner
from google.genai import types

from . import config
from .agent import root_agent

APP_NAME = "helpdesk"


def _confirmation_request(fc) -> dict:
    """Flatten an adk_request_confirmation call into {id, tool, args, hint}."""
    a = dict(fc.args or {})
    original = a.get("originalFunctionCall") or {}
    return {
        "id": fc.id,
        "tool": original.get("name"),
        "args": dict(original.get("args") or {}),
        "hint": (a.get("toolConfirmation") or {}).get("hint", ""),
    }


async def ask(message: str, user: str = "alice",
              approve: Optional[Callable[[dict], bool]] = None) -> dict:
    """Send one message as `user`.

    Returns {"answer": str, "tool_calls": [{agent, tool, args}], "pending_approvals": [...]}.
    `approve(request) -> bool` is called for each confirmation request, if given.
    """
    config.require_backend()
    if root_agent is None:
        raise SystemExit("root_agent is None: finish TODO(step 4) and TODO(step 5) in helpdesk/agent.py")

    runner = InMemoryRunner(agent=root_agent, app_name=APP_NAME)
    try:
        session = await runner.session_service.create_session(
            app_name=APP_NAME, user_id=user, state={"user": user}
        )
        content = types.Content(role="user", parts=[types.Part(text=message)])
        calls, answer = [], ""
        while True:
            pending = []
            async for event in runner.run_async(user_id=user, session_id=session.id, new_message=content):
                for fc in event.get_function_calls():
                    if fc.name == REQUEST_CONFIRMATION_FUNCTION_CALL_NAME:
                        pending.append(_confirmation_request(fc))
                    else:
                        calls.append({"agent": event.author, "tool": fc.name, "args": dict(fc.args or {})})
                if event.is_final_response() and event.content and event.content.parts:
                    text = "".join(p.text or "" for p in event.content.parts)
                    answer = text or answer

            if not pending or approve is None:
                return {"answer": answer, "tool_calls": calls, "pending_approvals": pending}

            # Second step: the human's decision goes back as a function response, a channel
            # the model can't write to. ADK re-runs the original call with that decision.
            content = types.Content(role="user", parts=[
                types.Part(function_response=types.FunctionResponse(
                    id=req["id"], name=REQUEST_CONFIRMATION_FUNCTION_CALL_NAME,
                    response={"confirmed": bool(approve(req))},
                ))
                for req in pending
            ])
    finally:
        await runner.close()
