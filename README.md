# Clarity SRE Take-Home Assignment

This repository contains my submission for the Clarity SRE take-home assignment. It covers three areas: an observability strategy with its Datadog Terraform implementation, two incident and query investigations, and Terraform for a private, isolated EKS environment.

## Where to start

- [Observability approach](observability/approach.md): how I would monitor the platform and design the alerting strategy.
- [Datadog Terraform implementation](observability/README.md): the alerting policies as code, with setup and design notes.
- [Elevated error rates investigation](issue-investigation/elevated-error-rates.md): how I would investigate and respond to the incident.
- [PostgreSQL query analysis](issue-investigation/slow-postgresql-query.md): analysis of the slow query and its execution plan.
- [Infrastructure implementation](terraform/README.md): the EKS, ECR and application Terraform, deployment and destroy instructions, and the follow-up answer on exposing the application.

## Validation

The Terraform has been validated locally only (formatting, `terraform validate`, script checks and other offline tests). Nothing has been applied, so behavior on AWS and in Datadog has not been verified. Each Terraform README lists what was checked locally and what still needs a real deployment.
