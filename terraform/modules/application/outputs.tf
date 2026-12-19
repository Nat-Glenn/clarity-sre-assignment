# Purpose: Expose identifiers that scripts use to verify the deployment.
# Workflow: Application stack -> remote-run.sh verify reads these on the admin instance.
# Inputs: Resources in main.tf.
# Outputs: Namespace, Service name/port, expected replica count, cluster-internal DNS name.
# Used by: terraform/application/outputs.tf.

output "namespace" {
  description = "Namespace the application runs in."
  value       = kubernetes_namespace_v1.app.metadata[0].name
}

output "service_name" {
  description = "Name of the ClusterIP Service (also the Deployment name)."
  value       = kubernetes_service_v1.app.metadata[0].name
}

output "service_port" {
  description = "Port exposed by the Service."
  value       = var.service_port
}

output "replicas" {
  description = "Configured replica count."
  value       = var.replicas
}

output "greeting" {
  description = "Text the HTML page is expected to contain."
  value       = var.greeting
}

output "service_dns_name" {
  description = "In-cluster DNS name of the Service."
  value       = "${kubernetes_service_v1.app.metadata[0].name}.${kubernetes_namespace_v1.app.metadata[0].name}.svc.cluster.local"
}
