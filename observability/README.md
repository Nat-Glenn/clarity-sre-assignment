# Observability: Datadog alerting policies (Terraform)

Terraform for the five most important alerts of a production platform (EKS, Elixir backend,
GraphQL API, RDS PostgreSQL) using the official [Datadog provider](https://registry.terraform.io/providers/DataDog/datadog/latest).
Only alerting resources are included: no agent, instrumentation, dashboards or infrastructure.

> All thresholds are illustrative starting points. Adjust them using historical metrics,
> business requirements and agreed SLOs.

## Alerting policies

| # | Alert | Condition (5-minute window) | Severity | Routed to |
|---|-------|-----------------------------|----------|-----------|
| 1 | GraphQL API availability (Synthetics API test) | HTTP 200, no GraphQL `errors` array in the body, expected `data` field present; fails in >= 2 locations for >= 120s after 2 retries | Critical | Critical targets (paging) |
| 2 | Business-critical transaction failures | >= 1 failure | Critical | Critical targets (paging) |
| 3 | Application error rate (composite) | error rate > 5% **and** >= 5 unexpected failed requests | Critical | Critical targets (paging) |
| 4 | Application latency (composite) | P95 > 3000 ms **and** >= 20 requests | Critical | Critical targets (paging) |
| 5 | DB connection pool contention | P95 checkout wait > 100 ms | Warning | Warning targets (non-paging) |

Names follow `[env][service][CRITICAL|WARNING|SUPPORTING] description`. Tags: `service`, `env`,
`severity`, `paging`, `alert`, `managed-by:terraform`. Critical alerts are priority 1, the warning is priority 3.
Critical monitors use `critical_notification_targets` and the warning monitor uses `warning_notification_targets`.
Whether a handle actually pages depends on its Datadog integration, so keep the warning targets on a non-paging channel.

### What alert 1 does and does not prove

The synthetic test shows that the GraphQL endpoint, as reachable from Datadog's test locations, answers a probe query with
HTTP 200, no GraphQL errors and the expected response shape. It is an API availability signal, not end-to-end availability.
With the default `{ __typename }` probe it does not exercise PostgreSQL, authentication, or business transactions, and it does
not reflect real user traffic. Database health and transaction success are covered by alerts 2-5, not by alert 1.

## Custom metrics the application must emit

Metric names are placeholders (variable `metric_names`); they are not existing company metrics.
Every metric must carry the `service` and `env` tags used in `terraform.tfvars`.

| Variable | Default name | Type | Unit | Tags | Semantics |
|----------|--------------|------|------|------|-----------|
| `business_transaction_failures` | `app.business_transaction.failures` | Count | failures | `transaction_type` (low cardinality) | Emitted **once per transaction** that ends in an unexpected failure needing intervention. Do not emit per retry attempt, and exclude expected business rejections, validation errors and failures that were recovered. Never tag with transaction IDs. |
| `requests` | `app.requests` | Count | requests | `outcome`: `success`, `expected_rejection` or `unexpected_failure` | Emitted once per GraphQL/HTTP request. `unexpected_failure` covers 5xx **and** unexpected GraphQL execution errors returned with HTTP 200. Expected client errors (validation, auth, business rejections) are counted in the total but are not failures. |
| `request_duration_ms` | `app.request.duration_ms` | **Distribution** | milliseconds | none required | End-to-end request duration, one value per request. |
| `db_pool_checkout_wait_ms` | `app.db.pool.checkout_wait_ms` | **Distribution** | milliseconds | none required | Time a query waited for a pooled connection, from Ecto/DBConnection telemetry (`queue_time`, converted from native time units to ms). |

For both distributions, enable **percentile aggregations** (Metrics Catalog > metric > Advanced), otherwise
`p95:` queries return no data. Distributions are aggregated server-side, so P95 is computed over
raw values from all pods; per-pod percentiles are never averaged.

## Supporting composite monitors

Alerts 3 and 4 each need two conditions at once, which a single Datadog metric monitor cannot express.

- `error_rate`: `error_rate_component` (rate > 5%) `&&` `error_count_component` (>= 5 failures).
  The count guard stops a few failures in a quiet period from paging.
- `latency`: `latency_component` (P95 > 3000 ms) `&&` `latency_volume_component` (>= 20 requests).
  The volume guard stops a P95 over a handful of requests from paging.

`[SUPPORTING]` monitors are configured with no notification handles; only the composite uses the critical targets.
A composite can recover because either condition stops being true (for example traffic drops below the volume guard),
so its recovery message does not claim that the error rate or latency itself improved.

## Missing data and zero traffic

Uses `on_missing_data` as described in Datadog's [missing-data guide](https://docs.datadoghq.com/monitors/guide/on_missing_data/).

- Count queries (`business_transaction_failures`, failure count, request count) use `on_missing_data = "default"`:
  with `sum` aggregation, no data is evaluated as 0, so alerts recover and volume guards are not met.
- Ratio and percentile queries use `on_missing_data = "resolve"`: no traffic shows OK, not a stale "last known" alert.
- No monitor is configured to notify on missing data. A total outage is detected by the synthetic probe (alert 1),
  which only covers the API endpoint; silent loss of metrics is not detected (see limitations).

## Configuration and usage

Requires Terraform >= 1.5 and a Datadog API key plus an application key with permission to manage monitors and synthetic tests.

```bash
export DD_API_KEY="..."            # never commit credentials
export DD_APP_KEY="..."
export DD_HOST="https://api.datadoghq.com"   # use your site's API URL if not US1

cd observability
cp terraform.tfvars.example terraform.tfvars  # git-ignored; edit values
terraform init
terraform plan
# terraform apply   (only after reviewing the plan)
```

`.terraform.lock.hcl` is committed (hashes for macOS and Linux, amd64 and arm64).

### What has and has not been validated

- **Local, no credentials** (`terraform fmt -recursive -check`, `terraform init -backend=false`, `terraform validate`):
  checks formatting, HCL syntax, provider schema (attribute names, types, required fields) and variable validation rules.
  It does **not** check that Datadog query strings are valid, that the metrics exist, that assertion values are accepted,
  that notification handles resolve, or how the monitors behave at runtime.
- **Manual review**: query forms, `on_missing_data` values and assertion operators were compared with Datadog documentation
  and the provider schema (v4.34.0). This is a reading of the docs, not an automated check.
- **Authenticated Datadog API (not yet done)**: `terraform plan` with credentials makes the provider ask Datadog to validate
  monitors, which catches rejected query syntax. Even then, metric existence, alert behaviour and the synthetic test's
  real results are only proven after applying in a non-production environment and exercising the alerts.

## Assumptions and limitations

- Nothing has been planned or applied against a Datadog account. At first authenticated `terraform plan`, confirm the monitor
  queries are accepted; after apply, confirm the synthetic test passes against the real endpoint.
- The `errors` check is a regex on the response body (`"errors": [ {`). It matches the GraphQL error shape but could
  false-positive if the probe query returns a data field named `errors`.
- The default probe query (`{ __typename }`) assumes no schema knowledge, but it is answered by the GraphQL layer and may not touch
  PostgreSQL. Replace `graphql_request_body` with a safe read-only query that does, once one is agreed.
- The probe needs a publicly reachable endpoint. For authenticated or private endpoints, use a Datadog global variable
  in `graphql_request_headers` or a Synthetics private location.
- Alert 2 cannot distinguish "no failures" from "broken instrumentation". A heartbeat or a canary transaction is a follow-up.
- Alert 5's threshold is a Datadog monitor threshold; "warning" is expressed by name, tags and the warning notification targets.
  It has no volume guard, so very quiet periods could produce a noisy P95.
- Composite and supporting monitors are independent objects: a downtime must be set on the composite to mute its notifications.
- Metric tags (`transaction_type`, `outcome`) must stay low cardinality to control custom-metric cost.
