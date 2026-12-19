# Purpose: Declare every configurable input: identity, notification routing, thresholds,
#          custom metric names and the synthetic GraphQL probe.
# Workflow: Observability-as-code (Datadog alerting policies).
# Inputs: Values supplied through terraform.tfvars (see terraform.tfvars.example).
# Outputs: None; variables are consumed by monitors.tf and synthetics.tf.
# Used by: monitors.tf, synthetics.tf.
#
# All thresholds are illustrative starting points. Tune them with historical data,
# business requirements and agreed SLOs. The evaluation window (5 minutes) is fixed
# in the monitor queries because it is part of the alerting policy, not a tuning knob.

# ---------------------------------------------------------------------------
# Identity (used in monitor names, tags and metric scoping)
# ---------------------------------------------------------------------------

variable "service_name" {
  description = "Value of the `service` tag that the application attaches to its metrics."
  type        = string
}

variable "environment" {
  description = "Value of the `env` tag that the application attaches to its metrics (e.g. production)."
  type        = string
}

variable "extra_tags" {
  description = "Additional `key:value` tags added to every monitor and synthetic test (e.g. team:payments)."
  type        = list(string)
  default     = []
}

# ---------------------------------------------------------------------------
# Notification routing
# ---------------------------------------------------------------------------

variable "critical_notification_targets" {
  description = "Datadog @-handles used by CRITICAL alerts. Point these at a paging integration (e.g. [\"@pagerduty-my-service\"])."
  type        = list(string)

  validation {
    condition     = length(var.critical_notification_targets) > 0 && alltrue([for t in var.critical_notification_targets : startswith(t, "@")])
    error_message = "critical_notification_targets must be a non-empty list of Datadog @-handles."
  }
}

variable "warning_notification_targets" {
  description = "Datadog @-handles used by WARNING alerts. They must not be routed to a paging integration (e.g. [\"@slack-engineering-alerts\"])."
  type        = list(string)

  validation {
    condition     = length(var.warning_notification_targets) > 0 && alltrue([for t in var.warning_notification_targets : startswith(t, "@")])
    error_message = "warning_notification_targets must be a non-empty list of Datadog @-handles."
  }
}

# ---------------------------------------------------------------------------
# Thresholds (all evaluated over a 5-minute window)
# ---------------------------------------------------------------------------

variable "business_failure_threshold" {
  description = "Alert when business-critical transaction failures in 5 minutes reach this count."
  type        = number
  default     = 1
}

variable "error_rate_threshold_percent" {
  description = "Alert when unexpected failed requests / total requests exceeds this percentage."
  type        = number
  default     = 5
}

variable "error_min_failed_requests" {
  description = "Minimum unexpected failed requests in 5 minutes before the error-rate alert may fire."
  type        = number
  default     = 5
}

variable "latency_p95_threshold_ms" {
  description = "Alert when P95 request latency (milliseconds) exceeds this value."
  type        = number
  default     = 3000
}

variable "latency_min_request_count" {
  description = "Minimum requests in 5 minutes before the latency alert may fire."
  type        = number
  default     = 20
}

variable "db_pool_checkout_p95_threshold_ms" {
  description = "Warn when P95 DB connection checkout wait (milliseconds) exceeds this value."
  type        = number
  default     = 100
}

# ---------------------------------------------------------------------------
# Custom metric names (instrumented by the application; see README for contracts)
# Defaults are neutral placeholders, not existing company metrics. Override them to
# match the names your instrumentation actually emits.
# ---------------------------------------------------------------------------

variable "metric_names" {
  description = "Names of the custom metrics the application must emit."
  type = object({
    business_transaction_failures = optional(string, "app.business_transaction.failures")
    requests                      = optional(string, "app.requests")
    request_duration_ms           = optional(string, "app.request.duration_ms")
    db_pool_checkout_wait_ms      = optional(string, "app.db.pool.checkout_wait_ms")
  })
  default = {}
}

# ---------------------------------------------------------------------------
# Synthetic availability probe (GraphQL)
# ---------------------------------------------------------------------------

variable "graphql_endpoint_url" {
  description = "Full URL of the GraphQL endpoint, reachable from Datadog's public test locations."
  type        = string
}

variable "graphql_request_body" {
  description = "JSON body of a safe, read-only GraphQL operation. The default `__typename` query is valid on every GraphQL schema."
  type        = string
  default     = "{\"query\":\"query AvailabilityProbe { __typename }\"}"
}

variable "graphql_request_headers" {
  description = "Extra request headers (e.g. authentication). Reference secrets via Datadog global variables such as {{ GRAPHQL_PROBE_TOKEN }}; never put secrets in tfvars."
  type        = map(string)
  default     = {}
}

variable "graphql_response_jsonpath" {
  description = "JSONPath that must exist in a healthy response. Must point at a field returned by graphql_request_body."
  type        = string
  default     = "$.data.__typename"
}

variable "graphql_response_expected_regex" {
  description = "Regular expression the value at graphql_response_jsonpath must match."
  type        = string
  default     = ".+"
}

variable "synthetic_locations" {
  description = "Datadog managed locations that run the probe."
  type        = list(string)
  default     = ["aws:us-east-1", "aws:us-west-2", "aws:eu-west-1"]
}

variable "synthetic_min_location_failed" {
  description = "Number of locations that must fail at the same time before alerting."
  type        = number
  default     = 2
}

variable "synthetic_min_failure_duration_seconds" {
  description = "Seconds the test must keep failing before alerting."
  type        = number
  default     = 120
}
