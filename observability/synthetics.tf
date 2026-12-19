# Purpose: Alert 1 (CRITICAL, pages): GraphQL application availability via a Datadog
#          Synthetics HTTP API test.
# Workflow: Observability-as-code (Datadog alerting policies).
# Inputs: var.graphql_* and var.synthetic_* from variables.tf; locals from monitors.tf.
# Outputs: A synthetic test and the monitor Datadog creates for it automatically; that
#          monitor notifies critical_notification_targets.
# Used by: `terraform plan/apply` from this directory.
#
# Scope: this proves the GraphQL endpoint answers a probe query correctly from Datadog's
# locations. It does not prove database connectivity or business transactions work.
#
# GraphQL can return HTTP 200 with an `errors` array, so the test asserts on three things:
#   1. HTTP status is 200
#   2. the response body does not contain a GraphQL `errors` array
#   3. a configurable JSONPath in `data` exists and matches a regex
# Repeated-failure confirmation: fast retries per location, a minimum failing duration
# and a minimum number of failing locations must all be satisfied before paging.

resource "datadog_synthetics_test" "graphql_availability" {
  name      = "${local.name_prefix}[CRITICAL] GraphQL API availability"
  type      = "api"
  subtype   = "http"
  status    = "live"
  locations = var.synthetic_locations
  tags      = concat(local.critical_tags, ["alert:availability"])

  message = <<-EOT
    {{#is_alert}}
    **GraphQL API availability check is failing** for ${var.service_name} (${var.environment}) from at least ${var.synthetic_min_location_failed} locations for ${var.synthetic_min_failure_duration_seconds}s. The failure is an unexpected HTTP status, a GraphQL `errors` response, or an unexpected `data` shape.

    1. Open the failing test result to see status, body and which assertion failed.
    2. Check EKS pod health, ingress/load balancer and the latest deploy.
    3. Check the RDS database is reachable and healthy.
    {{/is_alert}}
    {{#is_recovery}}
    GraphQL API availability check has recovered.
    {{/is_recovery}}
    ${local.critical_mentions}
  EOT

  request_definition {
    method    = "POST"
    url       = var.graphql_endpoint_url
    body      = var.graphql_request_body
    body_type = "application/json"
    timeout   = 30
  }

  request_headers = merge({ "Content-Type" = "application/json" }, var.graphql_request_headers)

  assertion {
    type     = "statusCode"
    operator = "is"
    target   = "200"
  }

  # A GraphQL error response can still be HTTP 200, so fail if the body contains an
  # `errors` array of objects (the GraphQL spec's error shape). A regex body assertion is
  # used because `doesNotMatch` is a documented body operator, whereas Datadog does not
  # document `isUndefined` for JSONPath targets. Trade-off: it is a text match, so a
  # probe query that returns a data field literally named "errors" would trip it.
  assertion {
    type     = "body"
    operator = "doesNotMatch"
    target   = "\"errors\"\\s*:\\s*\\[\\s*\\{"
  }

  assertion {
    type     = "body"
    operator = "validatesJSONPath"

    targetjsonpath {
      jsonpath    = var.graphql_response_jsonpath
      operator    = "matches"
      targetvalue = var.graphql_response_expected_regex
    }
  }

  options_list {
    tick_every           = 60
    min_failure_duration = var.synthetic_min_failure_duration_seconds
    min_location_failed  = var.synthetic_min_location_failed
    monitor_priority     = local.critical_priority

    # Quick retries absorb isolated network blips before a location is counted as failed.
    retry {
      count    = 2
      interval = 10000 # milliseconds
    }
  }

  lifecycle {
    precondition {
      condition     = var.synthetic_min_location_failed <= length(var.synthetic_locations)
      error_message = "synthetic_min_location_failed cannot exceed the number of synthetic_locations."
    }
  }
}
