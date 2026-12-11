# 정책 시험용: 일부러 규칙을 어긴 코드(배포하지 않는다)
variable "admin_cidr" {
  type    = string
  default = "0.0.0.0/0"
}
variable "node_offering" {
  type    = string
  default = "XLarge"
}
variable "worker_size" {
  type    = number
  default = 5
}
variable "node_max_size" {
  type    = number
  default = 4
}
variable "kubectl_image" {
  type    = string
  default = "registry.k8s.io/kubectl:v1.32.5"
}
resource "cloudstack_instance" "untagged" {
  name             = "no-tags"
  service_offering = "Medium"
  template         = "x"
  zone             = "DKU"
}
resource "kubernetes_deployment_v1" "bad" {
  metadata { name = "bad" }
  spec {
    template {
      metadata {}
      spec {
        container {
          name  = "web"
          image = "nginx:latest"
        }
      }
    }
  }
}
# R2b만 위반: 파드 수준은 true지만 컨테이너 security_context에 run_as_non_root가 없다
# (첫 배포에서 restricted Pod Security가 파드 생성을 거부한 실제 사례, ai-log 사례 17)
resource "kubernetes_deployment_v1" "container_override" {
  metadata { name = "override" }
  spec {
    template {
      metadata {}
      spec {
        security_context {
          run_as_non_root = true
        }
        container {
          name  = "api"
          image = "nginx:1.27.3@sha256:0000000000000000000000000000000000000000000000000000000000000000"
          resources {
            limits = { cpu = "100m", memory = "64Mi" }
          }
          security_context {
            allow_privilege_escalation = false
          }
        }
      }
    }
  }
}
