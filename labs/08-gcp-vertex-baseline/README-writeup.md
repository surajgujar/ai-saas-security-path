# Lab 8 write-up: Vertex AI baseline, control → threat map

**Date:** 2026-12-20
**Config:** [main.tf](main.tf) (plan-only, not applied)
**Threat IDs:** from [Lab 3 threats.md](../03-threat-model/threats.md) (HelpDesk Copilot, T01–T18)
**Assumption:** the HelpDesk Copilot runs on Vertex AI in this project: model on a Vertex endpoint, docs and artifacts in GCS, data in BigQuery, deployed by CI.

## Summary

The infrastructure layer does **not** fix the app-layer threats (prompt injection, broken ticket authz, missing output DLP). Those stay with Labs 6 and 7. What it does is **limit the blast radius** when an app-layer control fails:
- a hijacked agent identity can only call predict;
- stolen credentials and data copied out stop at the perimeter;
- data at rest is under a key we control;
- every data access lands in logs that nobody, not even an Owner, can delete.

## Policy check

`checkov -f plan.json --repo-root-for-plan-enrichment .` → **44 passed, 0 failed, 2 skipped.** Both skips are on the access-log bucket, and the reasons are written inline in `main.tf`:
- **CKV_GCP_62:** the log bucket doesn't log its own access, because that would just need yet another bucket. Reads of it are already covered by the storage Data Access audit logs.
- **CKV_GCP_63:** a false positive on the plan JSON, since the bucket has no logging block at all.

## Control → threat table

| # | Control (resource in `main.tf`) | What it does | Threats mitigated | How (and the limit) |
|---|---|---|---|---|
| C1 | VPC-SC perimeter on `aiplatform`, `storage`, `bigquery` (`google_access_context_manager_service_perimeter.ai`) | API calls to these services only work from inside the perimeter. Data can't be copied to a project outside it. | **T01, T04** (exfil), **T16, T17** (stolen/valid credentials), **T14** | A credential that is stolen but valid fails when used from outside the perimeter. An agent that has been tricked can't copy a bucket or BigQuery table to an attacker's project. *Limit:* this does nothing against `send_email`, which is an app-level egress path that Lab 6/7 must close. |
| C2 | `vpc_accessible_services = RESTRICTED-SERVICES` | Workloads on the perimeter VPC can only reach the restricted APIs. | **T01, T04, T14** | A compromised workload can't push data out through some other Google API. |
| C3 | CMEK key + 90-day rotation; only the storage, Vertex and BigQuery service agents can use it (`google_kms_crypto_key.ai`, `cmek_agents`) | We hold the key for data at rest. Disabling the key makes the data unreadable. | **T14** (embeddings/PII at rest), **T09** (stored data) | Separates who manages the key from who manages the data, and the key can be revoked in an incident. *Limit:* anyone with read IAM on the data still sees plaintext, so CMEK doesn't replace access control. |
| C4 | Private model bucket: public access prevention enforced, uniform access, no ACLs (`google_storage_bucket.models`) | The bucket can't be made public, and access is IAM-only. | **T14, T02** (no accidental public exposure) | Removes the "bucket made public by mistake" failure mode. |
| C5 | Bucket versioning | Overwritten artifacts can be recovered. | **T12** (poisoned model or dependency artifact) | A swapped model artifact can be found and rolled back. |
| C6 | Access logs to a separate bucket (`models_access_logs` + `logging` block) | Records who read or wrote which model artifact. | **T15, T12** | Someone who can tamper with the artifacts can't rewrite the trail. |
| C7 | One service account per stage: train / deploy / serve / agent (`google_service_account.ai`) | A compromise of one stage can't act as another. | **T05, T12** | Excessive agency enforced at the IAM layer. For example, the serve SA is read-only on artifacts, so a compromised endpoint can't poison the model. |
| C8 | Custom role `aiPredictOnly` for the agent SA | The agent's identity can only call `endpoints.predict`. | **T05, T01, T07** | Even when injection succeeds (T01/T07), the agent's own GCP identity can't upload models, run jobs, or read buckets or BigQuery. |
| C9 | deploy SA may act as **only** the serve SA (`deploy_can_attach_serve`) | Deploy can't attach a more powerful identity to an endpoint. | **T05** | Blocks privilege escalation through acting as another SA (`iam.serviceAccounts.actAs`). |
| C10 | Workload Identity Federation for CI (commented sketch in `main.tf`) | No key files. CI gets short-lived tokens tied to one repo and branch. | **T12, T17** | Nothing long-lived to steal from CI. The identity comes from a signed token, not something the caller claims about itself. This is the infra version of the T17 fix. |
| C11 | Data Access audit logs on for AI services (`google_project_iam_audit_config.ai`) | Logs every read and write of model, data and storage. | **T15**; supports detection of **T01, T04, T16** | Gives Lab 11 the raw events. *Limit:* covers GCP API calls, not app tool calls such as `send_email`. Those still need the app audit log from T15. |
| C12 | Locked log bucket with 365-day retention, plus a sink (`google_logging_project_bucket_config.audit`, `ai_audit` sink) | Logs can't be deleted or shortened, even by an Owner. | **T15, T09** | Tamper-evident trail with controlled retention and access. This covers the repudiation (R) threat. |
| C13 | Checkov in CI against the plan | Misconfigurations are blocked before apply. | **T12** (IaC supply chain), keeps C1–C12 from drifting | Policy-as-code makes sure the controls above stay in the config. |

## Coverage by threat

| Threat | Covered by Lab 8? | Controls |
|---|---|---|
| T01 poisoned doc → exfil | Partial: blast radius only | C1, C2, C8, C11 |
| T02 HR doc to non-HR user | Minimal | C4 (the fix is the RAG filter, Lab 6/7) |
| T03 any user reads any ticket | **No**, app-layer authz | Lab 7 |
| T04 email as exfil channel | Partial: GCP egress only | C1, C2, C11 |
| T05 excessive agency | **Yes** at the IAM layer | C7, C8, C9 |
| T06 system-prompt leak | **No**, app-layer | Lab 6 |
| T07 injection via ticket text | Partial: blast radius only | C8 |
| T08 unbounded cost | **Gap** | Add a billing budget, alerts and Vertex quota overrides (not in `main.tf` yet) |
| T09 sensitive data in logs | Partial: retention and access | C3, C12 (redaction is Lab 11) |
| T10 unauthenticated MCP server | **Gap** | Would need a private network and an internal-only ingress for the MCP service (not modelled) |
| T11 agent-to-agent over-delegation | **No**, app-layer | Lab 7 |
| T12 supply chain | **Yes** | C5, C6, C7, C10, C13 |
| T13 no output DLP | **No**, app-layer | Lab 6 |
| T14 PII in embedding store | **Yes** for data at rest | C1, C2, C3, C4 |
| T15 no audit trail | **Yes** for GCP APIs | C6, C11, C12 |
| T16 account takeover via reset | Partial | C1 (stolen credentials), C11 (detection) |
| T17 identity spoofing | Partial | C10 (CI identity), C1 |
| T18 misinformation | **No**, model behaviour | Lab 6 |

## Notes

**What does VPC-SC stop that IAM doesn't?** IAM asks *who* is calling. VPC-SC asks *where* the call comes from and *where the data goes*. It stops a stolen-but-valid credential used from outside the perimeter, and it stops data being copied to a project outside it, even by an identity whose IAM allows the copy.

**Main gaps left for later labs:** T08 (cost controls) and T10 (network isolation for the MCP server). Both could be added to this baseline: a `google_billing_budget` and an internal-only ingress for the MCP service.
