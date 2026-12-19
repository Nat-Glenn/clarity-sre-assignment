# Purpose: Configure the official Datadog provider.
# Workflow: Observability-as-code (Datadog alerting policies).
# Inputs: Credentials and site are read from environment variables, never from files:
#           DD_API_KEY  Datadog API key
#           DD_APP_KEY  Datadog application key (needs monitor and synthetics write scopes)
#           DD_HOST     Datadog API URL for your site, e.g. https://api.datadoghq.eu
#                       (omit for the default US1 site)
# Outputs: None.
# Used by: All resources in monitors.tf and synthetics.tf.

provider "datadog" {
  # Intentionally empty so no secret can be committed. The provider reads the
  # DD_* variables above. `terraform validate` does not need them; plan/apply do.
}
