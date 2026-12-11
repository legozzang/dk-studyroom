# ---------------------------------------------------------------
# Redis: 순수 캐시(영속화 없음). 죽어도 앱은 DB로 우회하므로 1개만 둔다(비용 효율 트레이드오프).
# ---------------------------------------------------------------
resource "kubernetes_deployment_v1" "redis" {
  # checkov:skip=CKV_K8S_15:다이제스트로 고정했으므로 IfNotPresent가 같은 이미지를 보장한다
  count = var.enable_redis ? 1 : 0

  metadata {
    name      = "studyroom-redis"
    namespace = kubernetes_namespace_v1.app.metadata[0].name
    labels    = local.redis_labels
  }

  spec {
    replicas = 1
    selector {
      match_labels = local.redis_labels
    }

    template {
      metadata {
        labels = local.redis_labels
        # emptyDir를 쓰지만 순수 캐시라 잃어도 된다 → 노드 축소 시 축출 허용
        annotations = local.ca_evictable
      }
      spec {
        automount_service_account_token = false

        security_context {
          run_as_non_root = true
          run_as_user     = 999 # 공식 이미지의 redis 사용자
          run_as_group    = 999
          seccomp_profile {
            type = "RuntimeDefault"
          }
        }

        container {
          name = "redis"
          # 태그 + 다이제스트 고정(CKV_K8S_43): 같은 태그로 다른 이미지가 올라와도 바뀌지 않는다
          image             = "redis:7.4.12-alpine@sha256:7f7d30b7fdd09467bac58198a1f166dd69789d348d4fe859cccb20e0cf287fbe"
          image_pull_policy = "IfNotPresent" # 다이제스트 고정이라 Always가 필요 없다(재시작 시 레지스트리 의존 제거)
          args              = ["redis-server", "--maxmemory", "64mb", "--maxmemory-policy", "allkeys-lru", "--save", "", "--appendonly", "no"]

          port {
            name           = "redis"
            container_port = 6379
          }

          resources {
            requests = {
              cpu    = "50m"
              memory = "64Mi"
            }
            limits = {
              cpu    = "250m"
              memory = "128Mi"
            }
          }

          readiness_probe {
            tcp_socket {
              port = "redis"
            }
            period_seconds = 5
          }
          liveness_probe {
            exec {
              command = ["redis-cli", "ping"]
            }
            period_seconds    = 10
            timeout_seconds   = 2
            failure_threshold = 3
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

          volume_mount {
            name       = "data"
            mount_path = "/data"
          }
        }

        volume {
          name = "data"
          empty_dir {
            size_limit = "64Mi"
          }
        }
      }
    }
  }
}

resource "kubernetes_service_v1" "redis" {
  count = var.enable_redis ? 1 : 0

  metadata {
    name      = "studyroom-redis"
    namespace = kubernetes_namespace_v1.app.metadata[0].name
  }
  spec {
    type     = "ClusterIP"
    selector = local.redis_labels
    port {
      name        = "redis"
      port        = 6379
      target_port = "redis"
    }
  }
}
