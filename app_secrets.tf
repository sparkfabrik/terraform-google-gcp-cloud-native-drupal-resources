# Application secrets kept in Secret Manager. Terraform creates each secret with
# a placeholder version only: the real value is added outside Terraform, so it
# never appears in the code or in the state. With gcp_secret_sync, the GKE
# Secret Manager add-on syncs them into the project namespace.

locals {
  # Keys use ":", which no project ID, git branch or secret name contains, so two
  # projects or branches never share a key.
  app_secret_projects = {
    for p in var.drupal_projects_list :
    "${p.gitlab_project_id}:${p.release_branch_name}" => {
      namespace = p.kubernetes_namespace == null ? "${p.project_name}-${p.gitlab_project_id}-${p.release_branch_name}" : p.kubernetes_namespace
      prefix    = p.helm_release_name == null ? "drupal-${p.release_branch_name}-${p.gitlab_project_id}" : p.helm_release_name
      # Unique per project and branch even when several projects share a namespace.
      secret_id_prefix = replace("${p.project_name}-${p.gitlab_project_id}-${p.release_branch_name}", "/[^a-zA-Z0-9_-]/", "-")
      # GCP service account IDs are 6 to 30 characters: a long base becomes a cut
      # base plus a hash, so similar long branches never collide.
      account_base = replace(lower("drupal-${p.gitlab_project_id}-${p.release_branch_name}"), "/[^a-z0-9-]/", "-")
    }
    if length(p.app_secrets) > 0
  }

  # The hash covers the original project ID and branch, so it also separates
  # branches that only differ in characters the normalization replaced.
  app_secret_account_ids = {
    for k, p in local.app_secret_projects : k => "${length(p.account_base) <= 22 && p.account_base == "drupal-${replace(k, ":", "-")}" ? p.account_base : "${trimsuffix(substr(p.account_base, 0, 15), "-")}-${substr(sha1(k), 0, 6)}"}-secrets"
  }

  app_secrets = {
    for e in flatten([
      for p in var.drupal_projects_list : [
        for s in p.app_secrets : {
          project_key       = "${p.gitlab_project_id}:${p.release_branch_name}"
          gitlab_project_id = p.gitlab_project_id
          name              = s.name
          target_key        = s.target_key
        }
      ]
    ]) :
    "${e.project_key}:${e.name}" => merge(e, {
      namespace = local.app_secret_projects[e.project_key].namespace
      secret_id = "${local.app_secret_projects[e.project_key].secret_id_prefix}-${e.name}"
      # The -app- infix keeps these apart from the bucket, db-user and redis Secrets.
      k8s_name    = "${local.app_secret_projects[e.project_key].prefix}-app-${e.name}"
      k8s_sa_name = "${local.app_secret_projects[e.project_key].prefix}-secret-sync"
    })
  }

  # Kubernetes Secrets written by the SecretSync objects, grouped by namespace.
  # One read Role per project, so several projects or module instances can share
  # a namespace.
  app_secret_names_by_project = {
    for k, p in local.synced_projects : k => {
      namespace = p.namespace
      role_name = "${p.prefix}-secret-sync-get"
      names     = sort([for s in local.synced_secrets : s.k8s_name if s.project_key == k])
    }
  }

  # Names that must stay unique: Secret Manager IDs in the project, and Kubernetes
  # Secrets per namespace, including the bucket, db-user and redis Secrets.
  app_secret_ids   = [for s in local.app_secrets : s.secret_id]
  app_sync_targets = [for s in local.synced_secrets : "${s.namespace}/${s.k8s_name}"]
  builtin_secret_targets = flatten([
    for p in var.drupal_projects_list : [
      for suffix in ["bucket", "db-user", "redis"] :
      "${p.kubernetes_namespace == null ? "${p.project_name}-${p.gitlab_project_id}-${p.release_branch_name}" : p.kubernetes_namespace}/${p.helm_release_name == null ? "drupal-${p.release_branch_name}-${p.gitlab_project_id}" : p.helm_release_name}-${suffix}"
    ]
  ])

  # Identities and sync objects exist only where the cluster runs the add-on.
  synced_projects = var.gcp_secret_sync ? local.app_secret_projects : {}
  synced_secrets  = var.gcp_secret_sync ? local.app_secrets : {}

  workload_identity_pool = var.workload_identity_pool != "" ? var.workload_identity_pool : "${var.project_id}.svc.id.goog"
}

resource "google_secret_manager_secret" "app" {
  for_each = local.app_secrets

  project   = var.project_id
  secret_id = each.value.secret_id

  lifecycle {
    precondition {
      condition     = length(distinct(local.app_secret_ids)) == length(local.app_secret_ids)
      error_message = "Two app_secrets resolve to the same Secret Manager ID; rename one of them."
    }
  }

  replication {
    auto {}
  }

  labels = {
    managed-by        = "terraform"
    gitlab-project-id = tostring(each.value.gitlab_project_id)
  }
}

# Placeholder so the sync has a version to read before the real value exists.
# enabled is ignored: it is read back on refresh, and managing it would re-enable
# the placeholder over a real version disabled or destroyed by hand.
resource "google_secret_manager_secret_version" "app_placeholder" {
  for_each = local.app_secrets

  secret      = google_secret_manager_secret.app[each.key].id
  secret_data = "__placeholder__"

  lifecycle {
    ignore_changes = [enabled]
  }
}

# One GCP identity per project, allowed to read only that project's secrets.
resource "google_service_account" "app_secrets" {
  for_each = local.synced_projects

  project      = var.project_id
  account_id   = local.app_secret_account_ids[each.key]
  display_name = "Secret sync for ${each.value.namespace}"
}

resource "google_secret_manager_secret_iam_member" "app_accessor" {
  for_each = local.synced_secrets

  project   = var.project_id
  secret_id = google_secret_manager_secret.app[each.key].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.app_secrets[each.value.project_key].email}"
}

# The dedicated Kubernetes service account the SecretSync objects run as. No
# application pod uses it, so the application itself gains no Secret Manager access.
resource "kubernetes_service_account_v1" "app_secrets" {
  for_each = local.synced_projects

  metadata {
    name      = "${each.value.prefix}-secret-sync"
    namespace = var.use_existing_kubernetes_namespaces ? each.value.namespace : kubernetes_namespace.namespace[each.value.namespace].metadata[0].name
    labels    = var.default_k8s_labels
    annotations = {
      "iam.gke.io/gcp-service-account" = google_service_account.app_secrets[each.key].email
    }
  }
}

resource "google_service_account_iam_member" "app_secrets_workload_identity" {
  for_each = local.synced_projects

  service_account_id = google_service_account.app_secrets[each.key].name
  role               = "roles/iam.workloadIdentityUser"
  member             = "serviceAccount:${local.workload_identity_pool}[${each.value.namespace}/${kubernetes_service_account_v1.app_secrets[each.key].metadata[0].name}]"
}

resource "kubernetes_manifest" "app_secret_provider_class" {
  for_each = local.synced_secrets

  manifest = {
    apiVersion = "secrets-store.csi.x-k8s.io/v1"
    kind       = "SecretProviderClass"
    metadata = {
      name      = each.value.k8s_name
      namespace = each.value.namespace
      labels    = var.default_k8s_labels
    }
    spec = {
      provider = "gke"
      parameters = {
        secrets = <<-EOT
        -   resourceName: "${google_secret_manager_secret.app[each.key].id}/versions/latest"
            path: "${each.value.name}"
        EOT
      }
    }
  }

  depends_on = [kubernetes_namespace.namespace]
}

# Writes the Kubernetes Secret <prefix>-app-<name> with one key: target_key, or the
# secret name when unset.
resource "kubernetes_manifest" "app_secret_sync" {
  for_each = local.synced_secrets

  manifest = {
    apiVersion = "secret-sync.gke.io/v1"
    kind       = "SecretSync"
    metadata = {
      name      = each.value.k8s_name
      namespace = each.value.namespace
      labels    = var.default_k8s_labels
    }
    spec = {
      serviceAccountName      = each.value.k8s_sa_name
      secretProviderClassName = kubernetes_manifest.app_secret_provider_class[each.key].manifest.metadata.name
      secretObject = {
        type = "Opaque"
        data = [
          {
            sourcePath = each.value.name
            targetKey  = coalesce(each.value.target_key, each.value.name)
          }
        ]
      }
    }
  }

  lifecycle {
    precondition {
      condition = (
        length(distinct(local.app_sync_targets)) == length(local.app_sync_targets) &&
        length(setintersection(toset(local.app_sync_targets), toset(local.builtin_secret_targets))) == 0
      )
      error_message = "Two synced app_secrets, or an app secret and a bucket, db-user or redis Secret, resolve to the same Kubernetes Secret; rename the app secret."
    }
  }

  depends_on = [
    kubernetes_service_account_v1.app_secrets,
    google_service_account_iam_member.app_secrets_workload_identity,
    google_secret_manager_secret_iam_member.app_accessor,
    google_secret_manager_secret_version.app_placeholder,
    kubernetes_role_binding_v1.app_secret_sync_get,
  ]
}

# Read access for the Secret Sync controller on the Secrets it writes, and on no
# other Secret: the add-on's ClusterRole grants only create and patch, and the
# controller reads each target Secret on every poll.
resource "kubernetes_role_v1" "app_secret_sync_get" {
  for_each = local.app_secret_names_by_project

  metadata {
    name      = each.value.role_name
    namespace = var.use_existing_kubernetes_namespaces ? each.value.namespace : kubernetes_namespace.namespace[each.value.namespace].metadata[0].name
    labels    = var.default_k8s_labels
  }

  rule {
    api_groups     = [""]
    resources      = ["secrets"]
    resource_names = each.value.names
    verbs          = ["get"]
  }
}

resource "kubernetes_role_binding_v1" "app_secret_sync_get" {
  for_each = kubernetes_role_v1.app_secret_sync_get

  metadata {
    name      = each.value.metadata[0].name
    namespace = each.value.metadata[0].namespace
    labels    = var.default_k8s_labels
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = each.value.metadata[0].name
  }

  subject {
    api_group = "rbac.authorization.k8s.io"
    kind      = "User"
    name      = "system:secret-manager-sync"
  }
}
