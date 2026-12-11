# ---------------------------------------------------------------
# NetworkPolicy (Calico가 집행): 기본 전부 차단 후 필요한 경로만 연다.
#   외부 → api:8000 / api → redis:6379 / api → DB VM:3306 / 모든 파드 → DNS
#   scaler(CronJob) → kube-apiserver
# 효과: 앱 파드가 탈취돼도 임의의 외부로 나갈 수 없다(시크릿 유출 경로 차단).
# ---------------------------------------------------------------
locals {
  ns = kubernetes_namespace_v1.app.metadata[0].name
}

resource "kubernetes_network_policy_v1" "default_deny" {
  metadata {
    name      = "default-deny-all"
    namespace = local.ns
  }
  spec {
    pod_selector {}
    policy_types = ["Ingress", "Egress"]
  }
}

resource "kubernetes_network_policy_v1" "allow_dns" {
  metadata {
    name      = "allow-dns-egress"
    namespace = local.ns
  }
  spec {
    pod_selector {}
    policy_types = ["Egress"]
    egress {
      to {
        namespace_selector {
          match_labels = { "kubernetes.io/metadata.name" = "kube-system" }
        }
        pod_selector {
          match_labels = { "k8s-app" = "kube-dns" }
        }
      }
      ports {
        protocol = "UDP"
        port     = "53"
      }
      ports {
        protocol = "TCP"
        port     = "53"
      }
    }
  }
}

resource "kubernetes_network_policy_v1" "api" {
  metadata {
    name      = "studyroom-api"
    namespace = local.ns
  }
  spec {
    pod_selector {
      match_labels = local.app_labels
    }
    policy_types = ["Ingress", "Egress"]

    # NodePort로 들어오는 외부 요청과 Prometheus 수집: 8000 포트만 허용
    ingress {
      ports {
        protocol = "TCP"
        port     = "8000"
      }
    }

    egress {
      to {
        pod_selector {
          match_labels = local.redis_labels
        }
      }
      ports {
        protocol = "TCP"
        port     = "6379"
      }
    }

    egress {
      to {
        ip_block {
          cidr = "${local.infra.db_ip}/32"
        }
      }
      ports {
        protocol = "TCP"
        port     = "3306"
      }
    }
  }
}

resource "kubernetes_network_policy_v1" "redis" {
  metadata {
    name      = "studyroom-redis"
    namespace = local.ns
  }
  spec {
    pod_selector {
      match_labels = local.redis_labels
    }
    policy_types = ["Ingress"]
    ingress {
      from {
        pod_selector {
          match_labels = local.app_labels
        }
      }
      ports {
        protocol = "TCP"
        port     = "6379"
      }
    }
  }
}

resource "kubernetes_network_policy_v1" "scaler" {
  metadata {
    name      = "scaler-apiserver"
    namespace = local.ns
  }
  spec {
    pod_selector {
      match_labels = { "app.kubernetes.io/name" = "scaler" }
    }
    policy_types = ["Egress"]
    # API 서버(서비스 IP:443 → 컨트롤 노드:6443). 대상 IP를 고정할 수 없어 포트로만 제한한다
    egress {
      ports {
        protocol = "TCP"
        port     = "443"
      }
      ports {
        protocol = "TCP"
        port     = "6443"
      }
    }
  }
}
