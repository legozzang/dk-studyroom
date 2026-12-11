variable "kubeconfig_path" {
  description = "클러스터 kubeconfig 경로(저장소 밖). scripts/get-kubeconfig.sh가 만든다"
  type        = string
  default     = "~/.kube/studyroom.config"
}

variable "namespace" {
  description = "앱 네임스페이스"
  type        = string
  default     = "studyroom"
}

# ---- 앱 ----
variable "app_image" {
  description = "앱 이미지(버전 태그 + 다이제스트 고정). 예: docker.io/<id>/dk-studyroom:1.1.0@sha256:<64자리>"
  type        = string

  validation {
    condition     = can(regex("^[^@]+:[A-Za-z0-9._-]+@sha256:[a-f0-9]{64}$", var.app_image)) && !strcontains(var.app_image, ":latest@")
    error_message = "app_image는 <저장소>:<버전 태그>@sha256:<다이제스트> 형식이어야 하며 latest 태그는 쓸 수 없다(docker buildx imagetools inspect 또는 docker push 출력에서 digest 확인)."
  }
}

variable "app_nodeport" {
  description = "앱 NodePort(외부 진입점)"
  type        = number
  default     = 30080
}

variable "app_min_replicas" {
  description = "주간 최소 파드 수(가용성: 2 이상이면 파드 1개 장애 허용)"
  type        = number
  default     = 2
}

variable "app_max_replicas" {
  description = "HPA 최대 파드 수(워커 한도 안에서)"
  type        = number
  default     = 6
}

variable "hpa_cpu_target" {
  description = "HPA 목표 CPU 사용률(%)"
  type        = number
  default     = 60
}

variable "app_cpu_request" {
  description = "앱 파드 CPU request"
  type        = string
  default     = "100m"
}

variable "app_cpu_limit" {
  description = "앱 파드 CPU limit"
  type        = string
  default     = "500m"
}

variable "db_pool_size" {
  description = "파드당 DB 커넥션 풀 크기"
  type        = number
  default     = 5
}

# ---- 캐시 ----
variable "enable_redis" {
  description = "Redis 캐시 사용 여부(false로 두고 부하 테스트하면 개선 전 기준선)"
  type        = bool
  default     = true
}

variable "cache_ttl_seconds" {
  description = "빈 방 조회 캐시 TTL(초)"
  type        = number
  default     = 30
}

# ---- 야간 축소(비용 효율) ----
variable "degraded_mode" {
  description = "DB 장애 시 부분 동작(stale 캐시 응답, readiness 유지). false는 S1-b 개선 전 비교 측정에만 쓴다"
  type        = bool
  default     = true
}

variable "enable_night_scaledown" {
  description = "야간에 HPA minReplicas를 줄이는 CronJob 사용"
  type        = bool
  default     = true
}

variable "night_min_replicas" {
  description = "야간 최소 파드 수"
  type        = number
  default     = 1
}

variable "night_schedule" {
  description = "야간 축소 시각(cron, Asia/Seoul)"
  type        = string
  default     = "0 1 * * *"
}

variable "day_schedule" {
  description = "주간 복귀 시각(cron, Asia/Seoul). 노드 오토스케일링 시 워커 추가에 수 분이 걸리므로 첫 수업(09시)보다 충분히 앞서 둔다"
  type        = string
  default     = "0 7 * * *"
}

variable "reserve_schedule" {
  description = "노드 예약 파드를 켜는 시각(cron, Asia/Seoul). 워커 추가(수 분)를 기다린 뒤 hpa-day가 실행되도록 day_schedule보다 앞선다"
  type        = string
  default     = "30 6 * * *"
}

variable "kubectl_image" {
  description = "야간 축소 CronJob에 쓰는 kubectl 이미지(버전 태그 + 다이제스트 고정, 클러스터 버전과 같은 마이너)"
  type        = string
  default     = "registry.k8s.io/kubectl:v1.32.5@sha256:d938412a99289267421117a8ac1f65b65063cf8039db9c5f5e26af1795d9f911"

  validation {
    condition     = can(regex("^[^@]+:[A-Za-z0-9._-]+@sha256:[a-f0-9]{64}$", var.kubectl_image))
    error_message = "kubectl_image는 <저장소>:<버전 태그>@sha256:<다이제스트> 형식이어야 한다."
  }
}

# ---- 모니터링 ----
variable "enable_monitoring" {
  description = "kube-prometheus-stack 설치 여부"
  type        = bool
  default     = true
}

variable "kps_chart_version" {
  description = "kube-prometheus-stack 차트 버전(고정)"
  type        = string
  default     = "65.1.1"
}

variable "metrics_server_chart_version" {
  description = "metrics-server 차트 버전(고정)"
  type        = string
  default     = "3.12.2"
}

variable "expose_prometheus_nodeport" {
  description = <<-EOT
    Prometheus(30090)·Alertmanager(30093)를 NodePort로 열지 여부. 두 UI는 인증이 없고 Shared Network는 VPN 사용자 전체와 격리되지 않으므로(6주차)
    기본은 닫고 kubectl port-forward로 접속한다. 실습처럼 브라우저로 바로 보려면 측정 기간에만 true로 둔다. Grafana(30030)는 로그인이 있어 NodePort로 둔다
  EOT
  type        = bool
  default     = false
}

variable "grafana_admin_password" {
  description = "Grafana admin 비밀번호. tfvars에만 둔다"
  type        = string
  sensitive   = true
}
