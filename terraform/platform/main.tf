locals {
  infra = data.terraform_remote_state.infra.outputs

  # infra 단계에서 노드 오토스케일링을 켰는지(파드 분산 규칙·축소 방해 요소 제거를 이에 맞춘다)
  node_autoscaling = try(local.infra.node_autoscaling, false)

  # Cluster Autoscaler가 emptyDir(로컬 저장소)를 쓰는 파드가 있는 노드를 줄이지 못하는 기본 동작을 푼다.
  # 캐시(Redis)·모니터링 데이터는 잃어도 되는 값이라 축출을 허용한다.
  # metrics-server(kube-system)에도 붙인다: 이 클러스터의 오토스케일러는 PDB를 읽지 못한다(addons.tf).
  ca_evictable = { "cluster-autoscaler.kubernetes.io/safe-to-evict" = "true" }

  app_labels   = { "app.kubernetes.io/name" = "studyroom-api", "app.kubernetes.io/part-of" = "dk-studyroom" }
  redis_labels = { "app.kubernetes.io/name" = "studyroom-redis", "app.kubernetes.io/part-of" = "dk-studyroom" }

  # restricted Pod Security 표준을 만족하는 컨테이너 보안 설정(재사용)
  restricted_uid = 10001
}

resource "kubernetes_namespace_v1" "app" {
  metadata {
    name = var.namespace
    labels = {
      # 이 네임스페이스의 모든 파드는 restricted 표준(non-root, 권한상승 금지, capability drop)을 지켜야 한다
      "pod-security.kubernetes.io/enforce" = "restricted"
      "pod-security.kubernetes.io/audit"   = "restricted"
      "app.kubernetes.io/part-of"          = "dk-studyroom"
    }
  }
}

# DB 비밀번호: infra 단계 output(sensitive)에서 받아 Secret으로 만든다. 코드·저장소에는 값이 없다.
resource "kubernetes_secret_v1" "db" {
  metadata {
    name      = "studyroom-db"
    namespace = kubernetes_namespace_v1.app.metadata[0].name
  }
  data = {
    DB_PASSWORD = local.infra.db_password
  }
  type = "Opaque"
}

resource "kubernetes_config_map_v1" "app" {
  metadata {
    name      = "studyroom-config"
    namespace = kubernetes_namespace_v1.app.metadata[0].name
  }
  data = {
    DB_HOST      = local.infra.db_ip
    DB_PORT      = "3306"
    DB_NAME      = local.infra.db_name
    DB_USER      = local.infra.db_user
    DB_POOL_SIZE = tostring(var.db_pool_size)
    REDIS_HOST   = var.enable_redis ? "studyroom-redis" : ""
    CACHE_TTL    = tostring(var.cache_ttl_seconds)
    # DB 장애 시 동작(S1-b): true = 조회는 stale 사본으로 유지·Ready 유지, false = 개선 전 동작(비교 측정용)
    DEGRADED_MODE = var.degraded_mode ? "true" : "false"
  }
}
