# ---------------------------------------------------------------
# 앱: 무상태 FastAPI. HPA로 수평 확장, 노드 간 분산, PDB로 자발적 중단(drain·노드 축소) 시 한 번에 1개만 중단
# 노드 오토스케일링(infra node_autoscaling=true)과의 연결은 scaling.tf(노드 예약 파드 + 시간대별 CronJob)에 있다.
# ---------------------------------------------------------------
resource "kubernetes_deployment_v1" "app" {
  # checkov:skip=CKV_K8S_14:오탐. 이미지는 변수이며 variables.tf validation이 태그+다이제스트 형식을 강제한다
  # checkov:skip=CKV_K8S_43:오탐. 이미지는 변수라 정적 분석이 값을 볼 수 없다. validation이 @sha256: 다이제스트를 강제한다
  # checkov:skip=CKV_K8S_15:다이제스트 고정이라 IfNotPresent가 같은 이미지를 보장한다. Always는 노드 장애 시 재스케줄된 파드가 레지스트리에 의존하게 만든다(S1 페일오버 지연)
  metadata {
    name      = "studyroom-api"
    namespace = kubernetes_namespace_v1.app.metadata[0].name
    labels    = local.app_labels
  }

  spec {
    replicas = var.app_min_replicas

    selector {
      match_labels = local.app_labels
    }

    strategy {
      type = "RollingUpdate"
      rolling_update {
        max_unavailable = "0" # 배포 중에도 용량을 줄이지 않는다
        max_surge       = "1"
      }
    }

    template {
      metadata {
        labels = local.app_labels
        annotations = {
          "prometheus.io/scrape" = "true"
          "prometheus.io/port"   = "8000"
          "prometheus.io/path"   = "/metrics"
          # ConfigMap이 바뀌면 파드를 다시 만든다(12주차: ConfigMap 변경은 파드에 자동 반영되지 않음)
          "checksum/config" = sha256(jsonencode(kubernetes_config_map_v1.app.data))
        }
      }

      spec {
        automount_service_account_token  = false
        termination_grace_period_seconds = 20

        security_context {
          run_as_non_root = true
          run_as_user     = local.restricted_uid
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        # 파드를 노드에 고르게 펼친다(노드 1대 장애 시 절반만 영향).
        # ScheduleAnyway: 노드가 죽었을 때 대체 파드가 남은 노드에 바로 뜰 수 있어야 한다.
        # (DoNotSchedule + min_domains=2는 주간 노드 2대를 강제할 수 있지만, 노드 장애 중에는 죽은 노드도 도메인으로 세어
        #  대체 파드가 Pending에 묶인다 → 용량 절반. 주간 노드 2대는 scaling.tf의 노드 예약 파드로 보장한다. ai-log 사례 8)
        topology_spread_constraint {
          max_skew           = 1
          topology_key       = "kubernetes.io/hostname"
          when_unsatisfiable = "ScheduleAnyway"
          label_selector {
            match_labels = local.app_labels
          }
        }

        # 노드 장애 시 재스케줄 대기 단축: 기본값은 노드가 NotReady/Unreachable이 된 뒤 300초 동안 파드를 그 노드에 묶어 둔다.
        # 30초로 줄여 남은 노드에 대체 파드를 빨리 띄운다(트래픽 전환은 엔드포인트 제거로 먼저 일어나고, 이 값은 "용량 복구" 시간을 줄인다)
        toleration {
          key                = "node.kubernetes.io/unreachable"
          operator           = "Exists"
          effect             = "NoExecute"
          toleration_seconds = 30
        }
        toleration {
          key                = "node.kubernetes.io/not-ready"
          operator           = "Exists"
          effect             = "NoExecute"
          toleration_seconds = 30
        }

        container {
          name  = "api"
          image = var.app_image # 태그@sha256:다이제스트 (variables.tf validation)
          # 다이제스트로 고정했으므로 노드에 있으면 다시 받지 않는다 → 레지스트리 장애·요청 제한이 페일오버를 막지 않는다
          image_pull_policy = "IfNotPresent"

          port {
            name           = "http"
            container_port = 8000
          }

          env_from {
            config_map_ref {
              name = kubernetes_config_map_v1.app.metadata[0].name
            }
          }
          env_from {
            secret_ref {
              name = kubernetes_secret_v1.db.metadata[0].name
            }
          }

          resources {
            requests = {
              cpu    = var.app_cpu_request
              memory = "128Mi"
            }
            limits = {
              cpu    = var.app_cpu_limit
              memory = "256Mi"
            }
          }

          startup_probe {
            http_get {
              path = "/healthz"
              port = "http"
            }
            period_seconds    = 2
            failure_threshold = 30
          }
          readiness_probe {
            http_get {
              path = "/readyz"
              port = "http"
            }
            period_seconds    = 5
            timeout_seconds   = 2
            failure_threshold = 2
          }
          liveness_probe {
            http_get {
              path = "/healthz"
              port = "http"
            }
            period_seconds    = 10
            timeout_seconds   = 2
            failure_threshold = 3
          }

          # 종료 직전 5초 대기: 엔드포인트 제거가 kube-proxy에 퍼지는 동안 들어오는 요청을 마저 처리한다
          # (롤링 업데이트·노드 축소 중 연결 오류 방지, 11주차 롤링 업데이트)
          lifecycle {
            pre_stop {
              exec {
                command = ["sleep", "5"]
              }
            }
          }

          security_context {
            # provider는 컨테이너 run_as_non_root를 생략하면 false로 명시해 보내 파드 값(true)을 덮어쓴다 → restricted가 파드 생성 거부(ai-log 사례 17)
            run_as_non_root            = true
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities {
              drop = ["ALL"]
            }
          }
        }
      }
    }
  }

  # 파드 수는 HPA가 관리한다
  lifecycle {
    ignore_changes = [spec[0].replicas]
  }
}

resource "kubernetes_service_v1" "app" {
  metadata {
    name      = "studyroom-api"
    namespace = kubernetes_namespace_v1.app.metadata[0].name
    labels    = local.app_labels
  }
  spec {
    type     = "NodePort"
    selector = local.app_labels
    port {
      name        = "http"
      port        = 80
      target_port = "http"
      node_port   = var.app_nodeport
    }
  }
}

resource "kubernetes_horizontal_pod_autoscaler_v2" "app" {
  metadata {
    name      = "studyroom-api"
    namespace = kubernetes_namespace_v1.app.metadata[0].name
  }
  spec {
    min_replicas = var.app_min_replicas
    max_replicas = var.app_max_replicas

    scale_target_ref {
      api_version = "apps/v1"
      kind        = "Deployment"
      name        = kubernetes_deployment_v1.app.metadata[0].name
    }

    metric {
      type = "Resource"
      resource {
        name = "cpu"
        target {
          type                = "Utilization"
          average_utilization = var.hpa_cpu_target
        }
      }
    }

    behavior {
      scale_down {
        stabilization_window_seconds = 120
        select_policy                = "Max"
        policy {
          type           = "Pods"
          value          = 1
          period_seconds = 60
        }
      }
      scale_up {
        stabilization_window_seconds = 0
        select_policy                = "Max"
        policy {
          type           = "Percent"
          value          = 100
          period_seconds = 15
        }
      }
    }
  }

  # 야간 CronJob이 min_replicas를 1로 바꾸므로 Terraform이 되돌리지 않게 한다(9주차 드리프트).
  # 주간 값은 CronJob(hpa-day)이 var.app_min_replicas로 복구한다.
  lifecycle {
    ignore_changes = [spec[0].min_replicas]
  }
}

# PDB: min_available=1은 파드가 1개(야간)일 때 허용 중단 수가 0이 되어 drain·노드 축소를 영원히 막는다.
# max_unavailable=1이면 주간(2개)에는 1개가 유지되고, 야간(1개)에는 노드 축소가 가능하다(짧은 재시작은 야간 오류 예산으로 수용).
resource "kubernetes_pod_disruption_budget_v1" "app" {
  metadata {
    name      = "studyroom-api"
    namespace = kubernetes_namespace_v1.app.metadata[0].name
  }
  spec {
    max_unavailable = "1"
    selector {
      match_labels = local.app_labels
    }
  }
}
