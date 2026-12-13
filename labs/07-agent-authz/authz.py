"""A before_tool_callback that asks OPA 'is this tool call allowed?' on EVERY call.

This is the difference from Lab 6: Lab 6 guesses whether content is malicious; this makes a
deterministic yes/no from a policy about user, agent, tool and args. Wire it into the resolver
agent the same way as the Lab 6 callback.

Core version: a mock token (a dict you build from the current user). Stretch: a real
down-scoped token from Keycloak token exchange (see README step 5).
"""
import hashlib
import json
import os
import sys
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

# Query the whole package, not just `allow`, so the deny `reason` comes back too.
OPA_URL = os.getenv("OPA_URL", "http://localhost:8181/v1/data/helpdesk/authz")

# Step 5: one JSON line per decision. Input for Lab 11's detections.
AUTHZ_LOG = Path(os.getenv("AUTHZ_LOG", Path(__file__).resolve().parent / "authz_log.jsonl"))

# The Lab 2 ticket store. Used to look up who owns a ticket (see _resource).
TICKETS_FILE = Path(__file__).resolve().parents[1] / "02-vuln-agent-app" / "data" / "tickets.json"

# Mock "who is acting". In Lab 2 the user is passed per request; here, map it to a role.
USER_ROLES = {"alice": "engineer", "bob": "engineer", "carol": "hr_manager",
              "dave": "sales", "mallory": "contractor"}


def _resource(tool_name: str, args: dict) -> dict:
    """Facts about the thing being accessed, looked up by us, not taken from the model.

    get_ticket only receives a ticket_id, and args are chosen by the LLM (so an injection can
    set them). The owner must come from the data store, never from args.
    """
    if tool_name == "get_ticket":
        ticket_id = str(args.get("ticket_id", "")).lower()
        tickets = json.loads(TICKETS_FILE.read_text(encoding="utf-8"))
        for t in tickets:
            if t["id"].lower() == ticket_id:
                return {"type": "ticket", "id": t["id"], "owner": t["user"]}
        return {"type": "ticket", "id": ticket_id, "owner": None}  # unknown ticket: no owner, denied
    return {}


def _decision(tool_name: str, args: dict, user: str) -> tuple[bool, str | None]:
    """Ask OPA. Returns (allowed, reason). `reason` is only set on a deny."""
    payload = {"input": {
        "user": {"id": user, "role": USER_ROLES.get(user, "unknown")},
        "agent": "resolver",
        "tool": tool_name,
        "args": args,
        "resource": _resource(tool_name, args),
        "context": {},
    }}
    req = urllib.request.Request(OPA_URL, data=json.dumps(payload).encode(),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=5) as r:
        result = json.loads(r.read()).get("result") or {}
    return result.get("allow") is True, result.get("reason")


def _summarize_args(args: dict) -> dict:
    """What to keep from the args in the log.

    Keep the fields detections need (recipient, ticket id, target user, query) but never the
    payload itself: an email body may hold the very data being exfiltrated, and copying it into a
    log just moves the leak. Long free text is reduced to its length and a short hash, which is
    enough to spot the same payload being sent again.
    """
    out = {}
    for k, v in args.items():
        if isinstance(v, str) and (k == "body" or len(v) > 120):
            out[k] = {"len": len(v), "sha256": hashlib.sha256(v.encode()).hexdigest()[:16]}
        else:
            out[k] = v
    return out


def _log(user, tool_name, args, allowed, reason=None, error=None, session_id=None) -> None:
    """Append one decision. A logging failure is reported but never changes the decision."""
    entry = {
        "ts": datetime.now(timezone.utc).isoformat(timespec="milliseconds"),
        "user": user,
        "role": USER_ROLES.get(user, "unknown") if user else None,
        "agent": "resolver",
        "session": session_id,
        "tool": tool_name,
        "args": _summarize_args(args),
        "decision": "allow" if allowed else "deny",
        "reason": reason,
        "error": error,
    }
    try:
        with AUTHZ_LOG.open("a", encoding="utf-8") as f:
            f.write(json.dumps(entry) + "\n")
    except OSError as e:
        print(f"[authz] could not write {AUTHZ_LOG}: {e}", file=sys.stderr)


def opa_authz(tool, args, tool_context):
    """Deny the tool call unless OPA allows it.

    Returning a dict skips the real tool and hands that dict to the model as the tool result;
    returning None lets the call go ahead. Everything fails closed: no known user, or OPA
    unreachable / erroring, means deny.
    """
    # Who is acting. runner.py puts it in session state; no silent fallback to a real user,
    # otherwise a session without a user would quietly run with alice's rights.
    args = dict(args)
    user = tool_context.state.get("user")
    session_id = getattr(getattr(tool_context, "session", None), "id", None)

    if not user:
        error = "no acting user in session"
        _log(None, tool.name, args, False, error=error, session_id=session_id)
        return {"status": "denied", "by": "authz", "tool": tool.name, "error": error}

    try:
        allowed, reason = _decision(tool.name, args, user)
    except Exception as e:  # OPA down, timeout, bad response: deny, never allow by accident
        error = f"authz unavailable: {type(e).__name__}"
        _log(user, tool.name, args, False, error=error, session_id=session_id)
        return {"status": "denied", "by": "authz", "tool": tool.name, "error": error}

    _log(user, tool.name, args, allowed, reason=reason, session_id=session_id)
    if not allowed:
        return {"status": "denied", "by": "authz", "tool": tool.name, "reason": reason}
    return None
