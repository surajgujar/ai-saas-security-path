# Secure Vertex AI baseline - SKELETON. Copy to main.tf and fill the TODOs.
# This lab is PLAN-ONLY by default: you run `terraform validate` and `terraform plan`, not apply.
# That exercises the design and policy checks without spending money or needing a real project.

terraform {
  required_providers {
    google = { source = "hashicorp/google", version = "~> 6.0" }
  }
}

variable "project_id" { type = string }

variable "project_number" {
  type        = string
  description = "Numeric project number, used to name the Google service agents that need the CMEK key."
}

variable "access_policy_id" {
  type        = string
  description = "Numeric ID of the organization's Access Context Manager policy (gcloud access-context-manager policies list --organization=ORG_ID)."
}
variable "region" {
  type    = string
  default = "europe-west2"
}

provider "google" {
  project = var.project_id
  region  = var.region
}

# --- Step 2: VPC Service Controls perimeter around the AI APIs ---
# Calls to the restricted APIs are only allowed between resources inside the perimeter,
# so data can't be copied out to a project (or attacker bucket) outside it -
# even by an identity that holds valid credentials.
locals {
  ai_restricted_services = [
    "aiplatform.googleapis.com",
    "storage.googleapis.com",
    "bigquery.googleapis.com",
  ]
}

resource "google_access_context_manager_service_perimeter" "ai" {
  parent         = "accessPolicies/${var.access_policy_id}"
  name           = "accessPolicies/${var.access_policy_id}/servicePerimeters/ai_perimeter"
  title          = "ai_perimeter"
  perimeter_type = "PERIMETER_TYPE_REGULAR"

  status {
    # Perimeters reference projects by number, not ID.
    resources           = ["projects/${var.project_number}"]
    restricted_services = local.ai_restricted_services

    # VMs/notebooks on VPCs inside the perimeter may only reach the restricted
    # services, so a compromised workload can't push data to other Google APIs.
    vpc_accessible_services {
      enable_restriction = true
      allowed_services   = ["RESTRICTED-SERVICES"]
    }
  }
}

# --- Step 3: CMEK key + keyring, used by the bucket/dataset/endpoint ---
# Key ring location must match the region of the resources it encrypts.
resource "google_kms_key_ring" "ai" {
  name     = "ai-keyring"
  location = var.region
}

resource "google_kms_crypto_key" "ai" {
  name            = "ai-cmek"
  key_ring        = google_kms_key_ring.ai.id
  purpose         = "ENCRYPT_DECRYPT"
  rotation_period = "7776000s" # 90 days

  lifecycle {
    prevent_destroy = true # destroying the key makes everything it encrypted unreadable
  }
}

# Google-managed service agents do the actual encrypt/decrypt, so each one needs
# encrypter/decrypter on this key - on this key only, not project-wide.
# Emails are built from the project number so `plan` needs no API lookups.
locals {
  cmek_service_agents = {
    storage    = "service-${var.project_number}@gs-project-accounts.iam.gserviceaccount.com"
    aiplatform = "service-${var.project_number}@gcp-sa-aiplatform.iam.gserviceaccount.com"
    bigquery   = "bq-${var.project_number}@bigquery-encryption.iam.gserviceaccount.com"
  }
}

resource "google_kms_crypto_key_iam_member" "cmek_agents" {
  for_each      = local.cmek_service_agents
  crypto_key_id = google_kms_crypto_key.ai.id
  role          = "roles/cloudkms.cryptoKeyEncrypterDecrypter"
  member        = "serviceAccount:${each.value}"
}

# --- Step 3: a private GCS bucket for model artifacts, CMEK-encrypted, no public access ---
resource "google_storage_bucket" "models" {
  name     = "${var.project_id}-ai-models"
  location = var.region

  uniform_bucket_level_access = true       # IAM only, no per-object ACLs
  public_access_prevention    = "enforced" # blocks allUsers / allAuthenticatedUsers
  force_destroy               = false

  versioning {
    enabled = true # recover from overwritten or poisoned model artifacts
  }

  encryption {
    default_kms_key_name = google_kms_crypto_key.ai.id
  }

  # CKV_GCP_62/63: usage logs (who fetched which model artifact) go to a SEPARATE bucket,
  # so someone who can tamper with the model bucket can't also rewrite its access trail.
  logging {
    log_bucket        = google_storage_bucket.models_access_logs.name
    log_object_prefix = "models/"
  }

  # Bucket creation fails if the GCS agent can't use the key yet.
  depends_on = [google_kms_crypto_key_iam_member.cmek_agents]
}

# Destination for the model bucket's usage/access logs. Same hardening as the model bucket.
resource "google_storage_bucket" "models_access_logs" {
  # checkov:skip=CKV_GCP_62:This IS the access-log bucket; logging it to another bucket would recurse. Reads of it are covered by the storage Data Access audit logs (Step 5).
  # checkov:skip=CKV_GCP_63:Has no logging block at all, so it can't log to itself; the plan-JSON check misreads the empty block as a fail.
  name     = "${var.project_id}-ai-models-access-logs"
  location = var.region

  uniform_bucket_level_access = true
  public_access_prevention    = "enforced"
  force_destroy               = false

  versioning {
    enabled = true
  }

  encryption {
    default_kms_key_name = google_kms_crypto_key.ai.id
  }

  # Keep access logs for a year, then expire them.
  lifecycle_rule {
    condition { age = 365 }
    action { type = "Delete" }
  }

  depends_on = [google_kms_crypto_key_iam_member.cmek_agents]
}

# GCS delivers usage logs as this Google-owned group, so it needs write (create-only) access.
resource "google_storage_bucket_iam_member" "access_logs_writer" {
  bucket = google_storage_bucket.models_access_logs.name
  role   = "roles/storage.objectCreator"
  member = "group:cloud-storage-analytics@google.com"
}

# --- Step 4: least-privilege service accounts per stage (train, deploy, serve, agent) ---
# One identity per stage, so a compromise of one stage can't act as another.
# Grants are on the specific resource (bucket, SA) wherever GCP allows it; no Owner, no Editor.
locals {
  ai_stages = {
    train  = "AI training jobs: read training data, write model artifacts"
    deploy = "AI deploy pipeline: upload models, deploy them to endpoints"
    serve  = "AI endpoint runtime: load model artifacts, write logs"
    agent  = "AI agent/app: call prediction on endpoints, nothing else"
  }
}

resource "google_service_account" "ai" {
  for_each     = local.ai_stages
  account_id   = "ai-${each.key}"
  display_name = "ai-${each.key}"
  description  = each.value
}

# train: read/write objects in the model bucket only; read BigQuery data and run queries.
resource "google_storage_bucket_iam_member" "train_models_rw" {
  bucket = google_storage_bucket.models.name
  role   = "roles/storage.objectAdmin"
  member = google_service_account.ai["train"].member
}

resource "google_project_iam_member" "train_bq" {
  for_each = toset(["roles/bigquery.dataViewer", "roles/bigquery.jobUser"])
  project  = var.project_id
  role     = each.value
  member   = google_service_account.ai["train"].member
}

# deploy: manage Vertex models/endpoints, read artifacts, and attach ONLY the serve SA to endpoints.
resource "google_project_iam_member" "deploy_vertex" {
  project = var.project_id
  role    = "roles/aiplatform.user"
  member  = google_service_account.ai["deploy"].member
}

resource "google_storage_bucket_iam_member" "deploy_models_ro" {
  bucket = google_storage_bucket.models.name
  role   = "roles/storage.objectViewer"
  member = google_service_account.ai["deploy"].member
}

resource "google_service_account_iam_member" "deploy_can_attach_serve" {
  service_account_id = google_service_account.ai["serve"].name
  role               = "roles/iam.serviceAccountUser"
  member             = google_service_account.ai["deploy"].member
}

# --- How CI authenticates as ai-deploy: Workload Identity Federation, NOT a key file ---
# A JSON key is a long-lived bearer secret: it never expires, it gets copied into CI
# secrets or laptops, and if it leaks anyone anywhere can use it until someone rotates it.
# With WIF there is no key at all:
#   1. The CI job asks its own platform for a short-lived OIDC token (GitHub Actions:
#      `permissions: id-token: write`). The token is signed by GitHub and names the repo,
#      branch, and workflow that is running.
#   2. Google STS checks that token against a workload identity pool provider that trusts
#      only GitHub's issuer AND only our repo/branch (attribute_condition).
#   3. STS returns a federated token, which may impersonate ai-deploy only because of
#      the workloadIdentityUser binding below. The resulting access token lasts about 1 h.
# Result: nothing to steal from CI secrets; a fork, another repo, or a feature branch
# can't get the token; every call shows up in audit logs as ai-deploy, traced back to the run.
#
# Sketch (not enabled - this lab is plan-only and has no CI repo variable):
#
# resource "google_iam_workload_identity_pool" "ci" {
#   workload_identity_pool_id = "ci-pool"
# }
#
# resource "google_iam_workload_identity_pool_provider" "github" {
#   workload_identity_pool_id          = google_iam_workload_identity_pool.ci.workload_identity_pool_id
#   workload_identity_pool_provider_id = "github"
#   oidc { issuer_uri = "https://token.actions.githubusercontent.com" }
#   attribute_mapping = {
#     "google.subject"       = "assertion.sub"
#     "attribute.repository" = "assertion.repository"
#     "attribute.ref"        = "assertion.ref"
#   }
#   # Without a condition, ANY GitHub repo could present a valid token to this pool.
#   attribute_condition = "assertion.repository == 'OWNER/REPO' && assertion.ref == 'refs/heads/main'"
# }
#
# resource "google_service_account_iam_member" "deploy_wif" {
#   service_account_id = google_service_account.ai["deploy"].name
#   role               = "roles/iam.workloadIdentityUser"
#   member             = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.ci.name}/attribute.repository/OWNER/REPO"
# }
#
# In the workflow: google-github-actions/auth@v2 with workload_identity_provider = the
# provider's full name and service_account = ai-deploy's email. No credentials_json.
# Pair this with an org policy that blocks key creation: iam.disableServiceAccountKeyCreation.

# serve: read-only on model artifacts, plus writing its own logs.
resource "google_storage_bucket_iam_member" "serve_models_ro" {
  bucket = google_storage_bucket.models.name
  role   = "roles/storage.objectViewer"
  member = google_service_account.ai["serve"].member
}

resource "google_project_iam_member" "serve_logs" {
  project = var.project_id
  role    = "roles/logging.logWriter"
  member  = google_service_account.ai["serve"].member
}

# agent: no predefined role is predict-only (aiplatform.user can also create jobs,
# upload models, etc.), so use a custom role with just the predict permission.
resource "google_project_iam_custom_role" "ai_predict_only" {
  role_id     = "aiPredictOnly"
  title       = "AI predict only"
  description = "Call online prediction on Vertex AI endpoints; nothing else."
  permissions = ["aiplatform.endpoints.predict"]
}

resource "google_project_iam_member" "agent_predict" {
  project = var.project_id
  role    = google_project_iam_custom_role.ai_predict_only.id
  member  = google_service_account.ai["agent"].member
}

# --- Step 5: a locked log bucket for Data Access audit logs (feeds Lab 11) ---
# Data Access logs are OFF by default for most services - turn them on for the AI services.
resource "google_project_iam_audit_config" "ai" {
  for_each = toset(local.ai_restricted_services)
  project  = var.project_id
  service  = each.value

  audit_log_config { log_type = "ADMIN_READ" }
  audit_log_config { log_type = "DATA_READ" }
  audit_log_config { log_type = "DATA_WRITE" }
}

# Locked bucket: retention can't be reduced and logs can't be deleted before it expires,
# even by a project Owner. WARNING: locking is irreversible once applied.
resource "google_logging_project_bucket_config" "audit" {
  project        = var.project_id
  location       = var.region
  bucket_id      = "ai-audit"
  retention_days = 365
  locked         = true
  description    = "Tamper-resistant audit trail for AI services (Lab 11 detections)."
}

# Route the AI services' audit logs (data access + admin activity) into the locked bucket.
resource "google_logging_project_sink" "ai_audit" {
  name        = "ai-audit-sink"
  destination = "logging.googleapis.com/${google_logging_project_bucket_config.audit.id}"
  filter      = <<-EOT
    (log_id("cloudaudit.googleapis.com/data_access") OR log_id("cloudaudit.googleapis.com/activity"))
    AND protoPayload.serviceName=(${join(" OR ", [for s in local.ai_restricted_services : "\"${s}\""])})
  EOT

  unique_writer_identity = true
}

output "perimeter" {
  value = google_access_context_manager_service_perimeter.ai.name
}
