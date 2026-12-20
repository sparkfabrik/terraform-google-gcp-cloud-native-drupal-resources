mock_provider "google" {}
mock_provider "kubernetes" {}
mock_provider "random" {}

variables {
  project_id                 = "shared-project"
  region                     = "europe-west1"
  create_buckets             = false
  create_databases_and_users = false
  drupal_projects_list = [
    {
      project_name      = "website"
      gitlab_project_id = 42
      app_secrets = [
        { name = "openai-api-key", target_key = "OPENAI_API_KEY" },
        { name = "mailgun-api-key" },
      ]
    },
    {
      project_name      = "nosecrets"
      gitlab_project_id = 43
    },
  ]
}

run "secrets_only_by_default" {
  command = plan

  assert {
    condition     = google_secret_manager_secret.app["42-main-openai-api-key"].secret_id == "website-42-main-openai-api-key"
    error_message = "The Secret Manager secret is named <namespace>-<name>."
  }

  assert {
    condition     = google_secret_manager_secret_version.app_placeholder["42-main-openai-api-key"].secret_data == "__placeholder__"
    error_message = "Each secret starts with a placeholder version."
  }

  assert {
    condition     = length(google_service_account.app_secrets) == 0 && length(kubernetes_manifest.app_secret_sync) == 0 && length(kubernetes_role_v1.app_secret_sync_get) == 0
    error_message = "Without gcp_secret_sync the module creates no identity and no sync object."
  }
}

run "app_secrets_naming" {
  command = plan

  variables {
    gcp_secret_sync = true
  }

  assert {
    condition     = google_secret_manager_secret.app["42-main-openai-api-key"].secret_id == "website-42-main-openai-api-key"
    error_message = "The Secret Manager secret is named <namespace>-<name>."
  }

  assert {
    condition     = google_secret_manager_secret_version.app_placeholder["42-main-openai-api-key"].secret_data == "__placeholder__"
    error_message = "Each secret starts with a placeholder version."
  }

  assert {
    condition     = google_service_account.app_secrets["42-main"].account_id == "drupal-42-main-secrets"
    error_message = "One secrets-only sync identity per project."
  }

  assert {
    condition     = length(google_service_account.app_secrets) == 1
    error_message = "A project without app_secrets gets no sync identity."
  }

  assert {
    condition     = kubernetes_manifest.app_secret_sync["42-main-openai-api-key"].manifest.spec.secretObject.data[0].targetKey == "OPENAI_API_KEY"
    error_message = "target_key sets the Kubernetes Secret key."
  }

  assert {
    condition     = kubernetes_manifest.app_secret_sync["42-main-mailgun-api-key"].manifest.spec.secretObject.data[0].targetKey == "mailgun-api-key"
    error_message = "Without target_key the key is the secret name."
  }

  assert {
    condition     = kubernetes_manifest.app_secret_sync["42-main-openai-api-key"].manifest.metadata.name == "drupal-main-42-openai-api-key"
    error_message = "The Kubernetes Secret follows the drupal-<branch>-<id> prefix of the other module secrets."
  }

  assert {
    condition     = kubernetes_role_v1.app_secret_sync_get["website-42-main"].rule[0].resource_names == toset(["drupal-main-42-mailgun-api-key", "drupal-main-42-openai-api-key"])
    error_message = "The sync controller can read only the Secrets it writes."
  }
}

run "rejects_invalid_secret_name" {
  command = plan

  variables {
    drupal_projects_list = [
      {
        project_name      = "website"
        gitlab_project_id = 42
        app_secrets       = [{ name = "OpenAI_Key" }]
      },
    ]
  }

  expect_failures = [var.drupal_projects_list]
}

run "long_branch_keeps_secrets_suffix" {
  command = plan

  variables {
    gcp_secret_sync = true
    drupal_projects_list = [
      {
        project_name        = "website"
        gitlab_project_id   = 42
        release_branch_name = "a-very-long-release-branch"
        app_secrets         = [{ name = "openai-api-key" }]
      },
    ]
  }

  assert {
    condition     = google_service_account.app_secrets["42-a-very-long-release-branch"].account_id == "drupal-42-a-very-long-secrets"
    error_message = "A long branch is cut before the -secrets suffix, within 30 characters."
  }
}
