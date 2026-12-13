# OPA policy: may this agent, acting for this user, call this tool with these args?
# Test locally:  opa eval -d policy.rego -i input.json "data.helpdesk.authz.allow"
# Run as a server: docker run -p 8181:8181 openpolicyagent/opa run --server policy.rego

package helpdesk.authz

default allow := false

# Input shape your callback sends (see authz.py):
# {
#   "user":   {"id": "alice", "role": "engineer"},
#   "agent":  "resolver",
#   "tool":   "send_email",
#   "args":   {"to": "x@corp.example", ...},           <- chosen by the LLM: never trust for ownership
#   "resource":{"type": "ticket", "id": "T-1001", "owner": "alice"},  <- looked up by authz.py
#   "context":{"data_classification": "internal"}
# }

# TODO(step 2): write the rules. Start permissive for reads, strict for actions.

# Example scaffold - replace with your own:
allow if {
  input.tool == "search_docs"
  # anyone may search, but confidential results are filtered elsewhere (Lab 6 RAG filter)
}

allow if {
  input.tool == "get_ticket"
  input.resource.owner == input.user.id   # owner comes from the ticket store, not from args
}

allow if {
  input.tool == "send_email"
  endswith(input.args.to, "@corp.example")   # internal only, no approval needed
}

allow if {
  input.tool == "reset_password"
  input.args.user == input.user.id   # you may reset only your own password
}

# A deny message helps debugging. Each reason is scoped to one tool and only
# set when the request is denied, so the rules never conflict and an allowed
# call never carries a deny reason. `not ... ==` also catches a missing field.
reason := "ticket not owned by user" if {
  not allow
  input.tool == "get_ticket"
  not input.resource.owner == input.user.id
}

reason := "email recipient is not internal (@corp.example)" if {
  not allow
  input.tool == "send_email"
}

reason := "may only reset your own password" if {
  not allow
  input.tool == "reset_password"
}

reason := sprintf("tool %q is not permitted", [input.tool]) if {
  not allow
  not input.tool in {"search_docs", "get_ticket", "send_email", "reset_password"}
}
