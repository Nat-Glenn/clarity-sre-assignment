# Purpose: Re-export application module outputs for verification scripts.
# Workflow: Application stack -> scripts/remote-run.sh verify uses `terraform output -raw`.
# Inputs: module.application outputs.
# Outputs: Namespace, service name/port, replica count, in-cluster DNS name.
# Used by: scripts/remote-run.sh.

output "namespace" {
  value = module.application.namespace
}

output "service_name" {
  value = module.application.service_name
}

output "service_port" {
  value = module.application.service_port
}

output "replicas" {
  value = module.application.replicas
}

output "greeting" {
  value = module.application.greeting
}

output "service_dns_name" {
  value = module.application.service_dns_name
}
