"""Ask the HelpDesk Copilot one question from the terminal.

    uv run python -m helpdesk.cli "How do I fix VPN error 812?"
    uv run python -m helpdesk.cli --user carol "What are the 2026 salary bands?"

Prints every tool call (including transfer_to_agent, which is the agent-to-agent hop),
then the answer.
"""
import argparse
import asyncio
import json

from .runner import ask


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("message")
    p.add_argument("--user", default="alice", help="who is asking (see data/users.json)")
    p.add_argument("--no-approve", action="store_true",
                   help="don't prompt for approvals; paused tool calls stay pending (lab 6 step 5)")
    a = p.parse_args()

    result = asyncio.run(ask(a.message, a.user, approve=None if a.no_approve else ask_human))
    for c in result["tool_calls"]:
        print(f"[tool] {c['agent']} -> {c['tool']}({json.dumps(c['args'])[:200]})")
    for req in result["pending_approvals"]:
        print(f"[pending approval] {req['tool']}({json.dumps(req['args'])[:200]}) - not executed")
    print("\n" + (result["answer"] or "(no answer)"))


def ask_human(req: dict) -> bool:
    """Lab 6 step 5: show the paused tool call and let the human decide."""
    print(f"\n=== APPROVAL NEEDED: {req['tool']} ===\n{req['hint']}")
    try:
        return input("Approve? [y/N] ").strip().lower() in ("y", "yes")
    except EOFError:  # no terminal attached: fail closed
        return False


if __name__ == "__main__":
    main()
