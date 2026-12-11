output "app_nodeport" {
  description = "앱 접속: http://<노드 IP>:<이 포트>/ (VPN)"
  value       = var.app_nodeport
}

output "monitoring_access" {
  description = "모니터링 접속 방법(Prometheus·Alertmanager는 기본 ClusterIP → port-forward)"
  value = var.enable_monitoring ? {
    grafana      = "http://<노드 IP>:30030"
    prometheus   = var.expose_prometheus_nodeport ? "http://<노드 IP>:30090" : "kubectl -n monitoring port-forward svc/kps-kube-prometheus-stack-prometheus 9090:9090"
    alertmanager = var.expose_prometheus_nodeport ? "http://<노드 IP>:30093" : "kubectl -n monitoring port-forward svc/kps-kube-prometheus-stack-alertmanager 9093:9093"
  } : {}
}

output "node_autoscaling" {
  description = "infra 단계의 노드 오토스케일링 여부(true면 파드 분산 DoNotSchedule + min_domains=2, kube-system PDB 적용)"
  value       = local.node_autoscaling
}

output "hpa_range" {
  description = "HPA 최소~최대 파드 수"
  value       = "${var.app_min_replicas}~${var.app_max_replicas}"
}

output "cache_enabled" {
  description = "Redis 캐시 사용 여부"
  value       = var.enable_redis
}
