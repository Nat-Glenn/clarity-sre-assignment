# Purpose: Inputs for the Hello World application module.
# Workflow: Application stack.
# Inputs: See each variable. `image` is the only required value.
# Outputs: None (see outputs.tf).
# Used by: main.tf in this module; set by terraform/application.

variable "image" {
  description = "Full image reference in private ECR, ideally digest-pinned: <registry>/<repo>@sha256:<digest>. Produced by scripts/mirror-image.sh."
  type        = string

  validation {
    condition     = !endswith(var.image, ":latest")
    error_message = "Do not deploy the 'latest' tag; use an explicit version or digest."
  }
}

variable "namespace" {
  description = "Dedicated Kubernetes namespace for the application."
  type        = string
  default     = "hello-world"
}

variable "app_name" {
  description = "Name used for the Deployment, Service, ConfigMap and the app label."
  type        = string
  default     = "hello-nginx"
}

variable "replicas" {
  description = "Number of NGINX replicas."
  type        = number
  default     = 3
}

variable "greeting" {
  description = "Text rendered on the HTML page."
  type        = string
  default     = "Hello World from Clarity EKS"
}

variable "container_port" {
  description = "Port NGINX listens on. The unprivileged NGINX image listens on 8080 (non-root cannot bind port 80)."
  type        = number
  default     = 8080
}

variable "service_port" {
  description = "Port exposed by the ClusterIP Service."
  type        = number
  default     = 80
}

variable "resources" {
  description = "CPU/memory requests and limits for the NGINX container."
  type = object({
    requests = object({ cpu = string, memory = string })
    limits   = object({ cpu = string, memory = string })
  })
  default = {
    requests = { cpu = "50m", memory = "64Mi" }
    limits   = { cpu = "250m", memory = "128Mi" }
  }
}
