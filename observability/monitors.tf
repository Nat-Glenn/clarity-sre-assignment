# Purpose: Define alerts 2-5 as Datadog monitors, plus the shared naming/tagging locals
#          that synthetics.tf (alert 1) also uses.
#            2. Business-critical transaction failures  (CRITICAL, pages)
#            3. Application error rate                   (CRITICAL, pages, composite)
#            4. Application latency P95                  (CRITICAL, pages, composite)
#            5. DB connection pool contention            (WARNING, non-paging)
# Workflow: Observability-as-code (Datadog alerting policies).
# Inputs: var.* from variables.tf; custom metrics emitted by the application.
# Outputs: Datadog monitors. Only the monitors named "CRITICAL" or "WARNING" notify anyone;
#          "SUPPORTING" monitors are composite building blocks and are configured with no
#          notification handles; "CRITICAL" monitors use critical_notification_targets and
#          the "WARNING" monitor uses warning_notification_targets.
# Used by: `terraform plan/apply` from this directory.
#
# Query conventions (verified against Datadog docs):
#   * Counts:       sum(last_5m):sum:<metric>{...}.as_count()   -> true event totals, not rates
#   * Percentiles:  percentile(last_5m):p95:<distribution>{...} -> needs percentile
#                   aggregations enabled for the distribution metric in Datadog
#   * Composite:    type = "composite", query = "<monitor id> && <monitor id>"

locals {
  # Every metric is scoped to this service and environment.
  scope = "service:${var.service_name},env:${var.environment}"

  name_prefix = "[${var.environment}][${var.service_name}]"

  common_tags   = concat(["service:${var.service_name}", "env:${var.environment}", "managed-by:terraform"], var.extra_tags)
  critical_tags = concat(local.common_tags, ["severity:critical", "paging:true"])
  warning_tags  = concat(local.common_tags, ["severity:warning", "paging:false"])
  # Supporting monitors only feed composites and carry no notification handles.
  supporting_tags = concat(local.common_tags, ["severity:supporting", "paging:false"])

  critical_mentions = join(" ", var.critical_notification_targets)
  warning_mentions  = join(" ", var.warning_notification_targets)

  # Datadog priority: 1 = highest. Pages are P1, the non-paging warning is P3.
  critical_priority = 1
  warning_priority  = 3

  # Instrumentation contract: every request is counted once on the requests metric with
  # an `outcome` tag. Only `unexpected_failure` counts as an error (see README).
  failed_requests_scope = "${local.scope},outcome:unexpected_failure"

  supporting_message = "Supporting monitor for a composite alert. No notification handles are configured on it; see the composite monitor."
}

# ---------------------------------------------------------------------------
# Alert 2: Business-critical transaction failures (CRITICAL, pages)
# ---------------------------------------------------------------------------

resource "datadog_monitor" "business_transaction_failures" {
  name     = "${local.name_prefix}[CRITICAL] Business-critical transaction failed"
  type     = "query alert"
  priority = local.critical_priority
  tags     = concat(local.critical_tags, ["alert:business-transaction-failures"])

  # The metric is a count emitted once per transaction that ended in an unexpected failure
  # (after retries, excluding expected rejections), so a single point is enough to page.
  query = "sum(last_5m):sum:${var.metric_names.business_transaction_failures}{${local.scope}}.as_count() >= ${var.business_failure_threshold}"

  monitor_thresholds {
    critical = var.business_failure_threshold
  }

  # Count query: no data means zero failures, so the alert recovers cleanly.
  on_missing_data     = "default"
  require_full_window = false

  message = <<-EOT
    {{#is_alert}}
    **{{value}} business-critical transaction failure(s) in the last 5 minutes** on ${var.service_name} (${var.environment}). Each one needs manual intervention.

    1. Find the failed transaction(s) in application logs (service:${var.service_name} env:${var.environment}); use the `transaction_type` tag to narrow down.
    2. Confirm the transaction state and remediate using the approved runbook.
    3. Check recent deploys and downstream dependencies (payment/partner APIs, database).
    {{/is_alert}}
    {{#is_recovery}}
    No new failures for 5 minutes. Confirm every failed transaction was remediated before closing.
    {{/is_recovery}}
    ${local.critical_mentions}
  EOT
}

# ---------------------------------------------------------------------------
# Alert 3: Application error rate (CRITICAL, pages) = rate > X% AND failures >= N
# ---------------------------------------------------------------------------

resource "datadog_monitor" "error_rate_component" {
  name     = "${local.name_prefix}[SUPPORTING] Error rate above ${var.error_rate_threshold_percent}%"
  type     = "query alert"
  tags     = concat(local.supporting_tags, ["alert:error-rate"])
  message  = local.supporting_message
  priority = 5

  # Ratio of two counts over the same window, summed across all replicas.
  # Counts are used (not rates) so the ratio is not distorted by per-interval rollups.
  query = "sum(last_5m):sum:${var.metric_names.requests}{${local.failed_requests_scope}}.as_count() / sum:${var.metric_names.requests}{${local.scope}}.as_count() * 100 > ${var.error_rate_threshold_percent}"

  monitor_thresholds {
    critical = var.error_rate_threshold_percent
  }

  # With zero traffic the ratio is undefined; treat it as OK rather than "last known".
  on_missing_data     = "resolve"
  require_full_window = false
}

resource "datadog_monitor" "error_count_component" {
  name     = "${local.name_prefix}[SUPPORTING] At least ${var.error_min_failed_requests} unexpected request failures"
  type     = "query alert"
  tags     = concat(local.supporting_tags, ["alert:error-rate"])
  message  = local.supporting_message
  priority = 5

  # Volume guard: stops one or two failures in a quiet period from reaching 5%.
  query = "sum(last_5m):sum:${var.metric_names.requests}{${local.failed_requests_scope}}.as_count() >= ${var.error_min_failed_requests}"

  monitor_thresholds {
    critical = var.error_min_failed_requests
  }

  on_missing_data     = "default" # Count query: no data = 0 failures = OK.
  require_full_window = false
}

resource "datadog_monitor" "error_rate" {
  name     = "${local.name_prefix}[CRITICAL] Application error rate above ${var.error_rate_threshold_percent}%"
  type     = "composite"
  priority = local.critical_priority
  tags     = concat(local.critical_tags, ["alert:error-rate"])

  query = "${datadog_monitor.error_rate_component.id} && ${datadog_monitor.error_count_component.id}"

  message = <<-EOT
    {{#is_alert}}
    **Unexpected request failures exceed ${var.error_rate_threshold_percent}% of requests (and at least ${var.error_min_failed_requests} failed) in the last 5 minutes** on ${var.service_name} (${var.environment}). Includes unexpected GraphQL execution errors returned with HTTP 200.

    1. Check the error-rate and failing-request breakdown by endpoint/operation and error type.
    2. Look at recent deploys, then dependencies (database, downstream APIs).
    3. Roll back or mitigate if the change is recent.
    {{/is_alert}}
    {{#is_recovery}}
    The alert condition is no longer met: either the error rate is at or below ${var.error_rate_threshold_percent}%, or fewer than ${var.error_min_failed_requests} unexpected failures occurred in the last 5 minutes. Check the [SUPPORTING] error-rate monitors to see which cleared; a drop in traffic alone can cause this.
    {{/is_recovery}}
    ${local.critical_mentions}
  EOT
}

# ---------------------------------------------------------------------------
# Alert 4: Application latency (CRITICAL, pages) = P95 > X ms AND requests >= N
# ---------------------------------------------------------------------------

resource "datadog_monitor" "latency_component" {
  name     = "${local.name_prefix}[SUPPORTING] P95 request latency above ${var.latency_p95_threshold_ms} ms"
  type     = "query alert"
  tags     = concat(local.supporting_tags, ["alert:latency"])
  message  = local.supporting_message
  priority = 5

  # Distribution metric: Datadog computes P95 server-side over all raw values from every
  # replica. Per-pod percentiles are never averaged.
  query = "percentile(last_5m):p95:${var.metric_names.request_duration_ms}{${local.scope}} > ${var.latency_p95_threshold_ms}"

  monitor_thresholds {
    critical = var.latency_p95_threshold_ms
  }

  on_missing_data     = "resolve" # No requests = no latency problem.
  require_full_window = false
}

resource "datadog_monitor" "latency_volume_component" {
  name     = "${local.name_prefix}[SUPPORTING] At least ${var.latency_min_request_count} requests"
  type     = "query alert"
  tags     = concat(local.supporting_tags, ["alert:latency"])
  message  = local.supporting_message
  priority = 5

  # Volume guard: a P95 over a handful of requests is not statistically meaningful.
  query = "sum(last_5m):sum:${var.metric_names.requests}{${local.scope}}.as_count() >= ${var.latency_min_request_count}"

  monitor_thresholds {
    critical = var.latency_min_request_count
  }

  on_missing_data     = "default" # Count query: no data = 0 requests = OK (guard not met).
  require_full_window = false
}

resource "datadog_monitor" "latency" {
  name     = "${local.name_prefix}[CRITICAL] P95 request latency above ${var.latency_p95_threshold_ms} ms"
  type     = "composite"
  priority = local.critical_priority
  tags     = concat(local.critical_tags, ["alert:latency"])

  query = "${datadog_monitor.latency_component.id} && ${datadog_monitor.latency_volume_component.id}"

  message = <<-EOT
    {{#is_alert}}
    **P95 request latency is above ${var.latency_p95_threshold_ms} ms over the last 5 minutes** (at least ${var.latency_min_request_count} requests) on ${var.service_name} (${var.environment}).

    1. Compare latency by endpoint/GraphQL operation to find the slow path.
    2. Check the database (slow queries, connection pool wait) and downstream APIs.
    3. Check CPU/memory throttling and recent deploys or scaling events.
    {{/is_alert}}
    {{#is_recovery}}
    The alert condition is no longer met: either P95 latency is at or below ${var.latency_p95_threshold_ms} ms, or fewer than ${var.latency_min_request_count} requests were served in the last 5 minutes. Check the [SUPPORTING] latency monitors to see which cleared; a drop in traffic alone can cause this.
    {{/is_recovery}}
    ${local.critical_mentions}
  EOT
}

# ---------------------------------------------------------------------------
# Alert 5: Database connection pool contention (WARNING, non-paging)
# ---------------------------------------------------------------------------

resource "datadog_monitor" "db_pool_checkout_wait" {
  name     = "${local.name_prefix}[WARNING] DB connection pool checkout P95 above ${var.db_pool_checkout_p95_threshold_ms} ms"
  type     = "query alert"
  priority = local.warning_priority
  tags     = concat(local.warning_tags, ["alert:db-pool"])

  # Distribution derived from Elixir (Ecto/DBConnection) telemetry queue time, in milliseconds.
  # In Datadog terms this is the monitor's alert threshold; severity is expressed through
  # the name, tags and the non-paging notification target.
  query = "percentile(last_5m):p95:${var.metric_names.db_pool_checkout_wait_ms}{${local.scope}} > ${var.db_pool_checkout_p95_threshold_ms}"

  monitor_thresholds {
    critical = var.db_pool_checkout_p95_threshold_ms
  }

  on_missing_data     = "resolve" # No checkouts = no contention.
  require_full_window = false

  message = <<-EOT
    {{#is_alert}}
    **P95 DB connection checkout wait is above ${var.db_pool_checkout_p95_threshold_ms} ms over the last 5 minutes** on ${var.service_name} (${var.environment}). Routed to the engineering channel, not on-call. Requests are queueing for connections and this can precede latency or error alerts.

    1. Check pool size vs. concurrent load per pod and the replica count against RDS `max_connections`.
    2. Look for slow or long-running queries and idle-in-transaction sessions holding connections.
    3. Consider tuning pool size or fixing the offending query before it becomes user-visible.
    {{/is_alert}}
    {{#is_recovery}}
    Connection checkout wait is back below threshold.
    {{/is_recovery}}
    ${local.warning_mentions}
  EOT
}
