output "cluster_name" {
  description = "CKS 클러스터 이름"
  value       = cloudstack_kubernetes_cluster.k8s.name
}

output "cluster_state" {
  description = "클러스터 상태(Running이면 kubeconfig를 받는다)"
  value       = cloudstack_kubernetes_cluster.k8s.state
}

output "cluster_ip" {
  description = "클러스터 엔드포인트 IP(공유망에서는 컨트롤 노드 IP로 예상, 실측으로 확인)"
  value       = cloudstack_kubernetes_cluster.k8s.ip_address
}

output "db_ip" {
  description = "DB VM 사설 IP (platform 단계가 terraform_remote_state로 읽는다)"
  value       = cloudstack_instance.db.ip_address
}

output "db_name" {
  description = "애플리케이션 DB 이름"
  value       = var.db_name
}

output "db_user" {
  description = "애플리케이션 DB 계정"
  value       = var.db_user
}

output "db_password" {
  description = "애플리케이션 DB 비밀번호(platform 단계 Secret 생성용, 화면에 출력되지 않는다)"
  value       = var.db_password
  sensitive   = true
}

output "next_steps" {
  description = "kubeconfig 준비 안내"
  value       = <<-EOT
    1) 콘솔 > 인스턴스에서 ${cloudstack_kubernetes_cluster.k8s.name}-control-* IP 확인 (VPN 필요)
    2) scripts/get-kubeconfig.sh <컨트롤 노드 IP>   # ~/.kube/studyroom.config 생성(권한 600)
    2-1) (선택) db_client_cidrs를 노드 IP(/32)로 좁히려면: kubectl get nodes -o wide 의 INTERNAL-IP를 tfvars에 넣고
         terraform plan -replace=cloudstack_instance.db (방화벽은 cloud-init에서 한 번만 설정되므로 DB VM을 다시 만들어야 반영된다. 데이터가 생긴 뒤에는 백업 후 진행)
    3) cd ../platform && terraform init && terraform apply
  EOT
}

output "node_autoscaling" {
  description = "노드 오토스케일링 사용 여부(platform 단계가 파드 분산 규칙을 이에 맞춘다)"
  value       = var.node_autoscaling
}

output "node_size_range" {
  description = "워커 수: 고정이면 N, 오토스케일링이면 최소~최대"
  value       = var.node_autoscaling ? "${var.node_min_size}~${var.node_max_size} (autoscaling)" : "${var.worker_size} (fixed)"
}

output "node_max_size" {
  description = "주간 워커 수(platform의 노드 예약 파드 개수). 고정 모드면 worker_size"
  value       = var.node_autoscaling ? var.node_max_size : var.worker_size
}
