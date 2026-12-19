# Purpose: The Hello World workload: namespace, ConfigMap with the HTML page, an NGINX
#          Deployment (private ECR image) and an internal-only ClusterIP Service.
# Workflow: Application stack. Applied from the private admin instance (the only host that
#           can reach the private EKS API) using the Terraform Kubernetes provider.
# Inputs: Module variables (image, replicas, greeting, ...).
# Outputs: Namespace and Service details (outputs.tf).
# Used by: terraform/application/main.tf.
#
# Security posture: the namespace enforces the "restricted" Pod Security Standard. The
# unprivileged NGINX image runs as UID 101, with a read-only root filesystem, no
# capabilities and a RuntimeDefault seccomp profile, which satisfies that standard.

locals {
  labels = {
    "app.kubernetes.io/name"       = var.app_name
    "app.kubernetes.io/managed-by" = "terraform"
  }

  selector_labels = {
    "app.kubernetes.io/name" = var.app_name
  }

  index_html = <<-HTML
    <!DOCTYPE html>
    <html lang="en">
      <head><meta charset="utf-8"><title>${var.greeting}</title></head>
      <body><h1>${var.greeting}</h1></body>
    </html>
  HTML
}

resource "kubernetes_namespace_v1" "app" {
  metadata {
    name = var.namespace

    labels = merge(local.labels, {
      "pod-security.kubernetes.io/enforce" = "restricted"
      "pod-security.kubernetes.io/warn"    = "restricted"
    })
  }
}

resource "kubernetes_config_map_v1" "html" {
  metadata {
    name      = "${var.app_name}-html"
    namespace = kubernetes_namespace_v1.app.metadata[0].name
    labels    = local.labels
  }

  data = {
    "index.html" = local.index_html
  }
}

resource "kubernetes_deployment_v1" "app" {
  metadata {
    name      = var.app_name
    namespace = kubernetes_namespace_v1.app.metadata[0].name
    labels    = local.labels
  }

  spec {
    replicas = var.replicas

    selector {
      match_labels = local.selector_labels
    }

    template {
      metadata {
        labels = local.selector_labels

        # Changing the page changes this hash, which rolls the pods. A mounted ConfigMap alone
        # would update eventually but would not restart NGINX deterministically.
        annotations = {
          "checksum/html" = sha256(local.index_html)
        }
      }

      spec {
        # The app never calls the Kubernetes API, so it gets no service account token.
        automount_service_account_token = false

        security_context {
          run_as_non_root = true

          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        # Spread replicas evenly across availability zones. DoNotSchedule keeps the guarantee
        # strict; with three nodes in three AZs, rolling updates still schedule.
        topology_spread_constraint {
          max_skew           = 1
          topology_key       = "topology.kubernetes.io/zone"
          when_unsatisfiable = "DoNotSchedule"

          label_selector {
            match_labels = local.selector_labels
          }
        }

        container {
          name              = "nginx"
          image             = var.image
          image_pull_policy = "IfNotPresent"

          port {
            name           = "http"
            container_port = var.container_port
          }

          resources {
            requests = var.resources.requests
            limits   = var.resources.limits
          }

          security_context {
            run_as_non_root            = true
            run_as_user                = 101 # "nginx" user in the unprivileged image
            run_as_group               = 101
            allow_privilege_escalation = false
            read_only_root_filesystem  = true

            capabilities {
              drop = ["ALL"]
            }
          }

          readiness_probe {
            http_get {
              path = "/"
              port = "http"
            }

            initial_delay_seconds = 2
            period_seconds        = 5
            timeout_seconds       = 2
          }

          liveness_probe {
            http_get {
              path = "/"
              port = "http"
            }

            initial_delay_seconds = 10
            period_seconds        = 10
            timeout_seconds       = 2
            failure_threshold     = 3
          }

          volume_mount {
            name       = "html"
            mount_path = "/usr/share/nginx/html"
            read_only  = true
          }

          # NGINX writes its pid file and temp paths under /tmp (unprivileged image); the root
          # filesystem is read-only, so /tmp is an in-memory scratch volume.
          volume_mount {
            name       = "tmp"
            mount_path = "/tmp"
          }
        }

        volume {
          name = "html"

          config_map {
            name = kubernetes_config_map_v1.html.metadata[0].name
          }
        }

        volume {
          name = "tmp"

          empty_dir {
            medium     = "Memory"
            size_limit = "16Mi"
          }
        }
      }
    }
  }
}

# ClusterIP only: the application is reachable inside the cluster and nowhere else.
resource "kubernetes_service_v1" "app" {
  metadata {
    name      = var.app_name
    namespace = kubernetes_namespace_v1.app.metadata[0].name
    labels    = local.labels
  }

  spec {
    type     = "ClusterIP"
    selector = local.selector_labels

    port {
      name        = "http"
      port        = var.service_port
      target_port = "http"
      protocol    = "TCP"
    }
  }
}
