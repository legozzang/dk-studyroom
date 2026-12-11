# ---------------------------------------------------------------
# 시간대별 용량 조절 (비용 효율 1순위 + 가용성 2순위)
#
# 파드만 줄이면 VM 수는 그대로라 비용이 줄지 않는다(12주차: HPA는 파드 층, 노드 수는 Cluster Autoscaler).
# infra의 node_autoscaling=true(CKS 노드 오토스케일링, 워커 1~2)와 함께 아래 순서로 노드 수까지 조절한다.
#
#   06:30  reserve-day   노드 예약 파드 2개(서로 다른 노드 강제) → 1개 Pending → 오토스케일러가 워커 2대로 확장
#   07:00  hpa-day       HPA 최소 2 → 새 앱 파드는 분산 규칙에 따라 새 노드에 뜬다(노드 1대 장애 허용 = S1)
#   01:00  hpa-night     HPA 최소 1 (야간 트래픽 최소)
#   01:00  reserve-night 노드 예약 파드 0 → 워커 1대가 비면 오토스케일러가 축소(야간 VM 1대분 절감 = S6)
#
# 노드 예약 파드(node-reserve): Cluster Autoscaler 공식 "overprovisioning" 패턴.
#   pause 컨테이너(자원 거의 0)에 우선순위 -1을 줘서, 다른 파드가 자리가 필요하면 먼저 밀려난다(선점).
#   서로 다른 노드에만 뜨는 규칙(required anti-affinity) 때문에 주간에는 노드 2대가 유지되고, 노드 장애 시 앱 파드는 막힘 없이 남은 노드로 간다.
#   우선순위는 오토스케일러의 "무시 기준"(기본 -10)보다 높아야 확장을 일으킨다.
#
# 최소 권한: scaler ServiceAccount는 studyroom 네임스페이스의 HPA 하나와 node-reserve Deployment 하나를 get/patch만 할 수 있다.
# ---------------------------------------------------------------
locals {
  reserve_labels = { "app.kubernetes.io/name" = "node-reserve", "app.kubernetes.io/part-of" = "dk-studyroom" }
  reserve_nodes  = try(local.infra.node_max_size, 2)
  use_reserve    = var.enable_night_scaledown && local.node_autoscaling

  scale_jobs = var.enable_night_scaledown ? merge(
    {
      hpa-night = { schedule = var.night_schedule, kind = "hpa", value = var.night_min_replicas }
      hpa-day   = { schedule = var.day_schedule, kind = "hpa", value = var.app_min_replicas }
    },
    local.use_reserve ? {
      reserve-night = { schedule = var.night_schedule, kind = "deployment", value = 0 }
      reserve-day   = { schedule = var.reserve_schedule, kind = "deployment", value = local.reserve_nodes }
    } : {}
  ) : {}
}

resource "kubernetes_service_account_v1" "scaler" {
  count = var.enable_night_scaledown ? 1 : 0

  metadata {
    name      = "scaler"
    namespace = local.ns
  }
  automount_service_account_token = false
}

resource "kubernetes_role_v1" "scaler" {
  count = var.enable_night_scaledown ? 1 : 0

  metadata {
    name      = "capacity-scheduler"
    namespace = local.ns
  }
  rule {
    api_groups     = ["autoscaling"]
    resources      = ["horizontalpodautoscalers"]
    resource_names = [kubernetes_horizontal_pod_autoscaler_v2.app.metadata[0].name]
    verbs          = ["get", "patch"]
  }
  rule {
    api_groups     = ["apps"]
    resources      = ["deployments"]
    resource_names = ["node-reserve"]
    verbs          = ["get", "patch"]
  }
}

resource "kubernetes_role_binding_v1" "scaler" {
  count = var.enable_night_scaledown ? 1 : 0

  metadata {
    name      = "capacity-scheduler"
    namespace = local.ns
  }
  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "Role"
    name      = kubernetes_role_v1.scaler[0].metadata[0].name
  }
  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.scaler[0].metadata[0].name
    namespace = local.ns
  }
}

resource "kubernetes_cron_job_v1" "scale" {
  for_each = local.scale_jobs

  metadata {
    name      = each.key
    namespace = local.ns
  }

  spec {
    schedule                      = each.value.schedule
    timezone                      = "Asia/Seoul"
    concurrency_policy            = "Forbid"
    successful_jobs_history_limit = 2
    failed_jobs_history_limit     = 2
    starting_deadline_seconds     = 600 # 컨트롤 플레인이 잠시 바빠도 10분 안이면 놓친 실행을 한다

    job_template {
      metadata {}
      spec {
        backoff_limit              = 2
        ttl_seconds_after_finished = 86400

        template {
          metadata {
            labels = { "app.kubernetes.io/name" = "scaler" }
          }
          spec {
            service_account_name            = kubernetes_service_account_v1.scaler[0].metadata[0].name
            automount_service_account_token = true
            restart_policy                  = "OnFailure"

            security_context {
              run_as_non_root = true
              run_as_user     = 65534
              seccomp_profile {
                type = "RuntimeDefault"
              }
            }

            container {
              name  = "kubectl"
              image = var.kubectl_image
              args = each.value.kind == "hpa" ? [
                "-n", local.ns, "patch", "hpa", kubernetes_horizontal_pod_autoscaler_v2.app.metadata[0].name,
                "--type", "merge", "-p", jsonencode({ spec = { minReplicas = each.value.value } }),
                ] : [
                "-n", local.ns, "patch", "deployment", "node-reserve",
                "--type", "merge", "-p", jsonencode({ spec = { replicas = each.value.value } }),
              ]

              resources {
                requests = {
                  cpu    = "10m"
                  memory = "32Mi"
                }
                limits = {
                  cpu    = "100m"
                  memory = "64Mi"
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
    }
  }
}

# ---------------------------------------------------------------
# 노드 예약 파드 (오토스케일링 모드에서만)
# ---------------------------------------------------------------
resource "kubernetes_priority_class_v1" "reserve" {
  count = local.use_reserve ? 1 : 0

  metadata {
    name = "node-reserve"
  }
  value             = -1      # 일반 파드(0)보다 낮아 언제든 밀려나고, 오토스케일러 무시 기준(-10)보다는 높아 확장을 일으킨다
  preemption_policy = "Never" # 예약 파드가 다른 파드를 밀어내지는 않는다
  global_default    = false
  description       = "dk-studyroom: 주간 노드 수 유지용 placeholder(Cluster Autoscaler overprovisioning)"
}

resource "kubernetes_deployment_v1" "node_reserve" {
  # checkov:skip=CKV_K8S_8:pause 컨테이너는 아무 일도 하지 않는 자리 표시용이라 liveness 대상이 없다
  # checkov:skip=CKV_K8S_9:서비스 트래픽을 받지 않으므로 readiness가 의미 없다
  # checkov:skip=CKV_K8S_15:다이제스트로 고정했으므로 IfNotPresent가 같은 이미지를 보장한다(노드 추가 직후 레지스트리 의존 최소화)
  count = local.use_reserve ? 1 : 0

  metadata {
    name      = "node-reserve"
    namespace = local.ns
    labels    = local.reserve_labels
  }

  spec {
    replicas = local.reserve_nodes
    selector {
      match_labels = local.reserve_labels
    }

    template {
      metadata {
        labels = local.reserve_labels
      }
      spec {
        priority_class_name              = kubernetes_priority_class_v1.reserve[0].metadata[0].name
        automount_service_account_token  = false
        termination_grace_period_seconds = 0

        security_context {
          run_as_non_root = true
          run_as_user     = 65535 # pause 이미지 기본 사용자
          run_as_group    = 65535
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        # 예약 파드끼리는 반드시 다른 노드에 → 2개면 노드 2대가 필요하다
        affinity {
          pod_anti_affinity {
            required_during_scheduling_ignored_during_execution {
              topology_key = "kubernetes.io/hostname"
              label_selector {
                match_labels = local.reserve_labels
              }
            }
          }
        }

        container {
          name              = "pause"
          image             = "registry.k8s.io/pause:3.10@sha256:ee6521f290b2168b6e0935a181d4cff9be1ac3f505666ef0e3c98fae8199917a"
          image_pull_policy = "IfNotPresent"

          resources {
            requests = {
              cpu    = "10m"
              memory = "16Mi"
            }
            limits = {
              cpu    = "10m"
              memory = "16Mi"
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

  # 시간대별 개수는 CronJob(reserve-day/night)이 바꾼다
  lifecycle {
    ignore_changes = [spec[0].replicas]
  }
}
