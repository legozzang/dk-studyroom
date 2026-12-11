locals {
  ssh_public_key = trimspace(file(pathexpand(var.ssh_public_key_path)))
  common_tags    = merge(var.tags, { owner = var.name_prefix })

  # 노드 수 결정
  # - 고정 모드: size = worker_size
  # - 오토스케일링 모드: size = node_max_size
  #   provider(v0.5.0)는 Read에서 실제 노드 수를 size에 덮어쓰므로, 야간에 오토스케일러가 1대로 줄인 상태에서 plan하면
  #   "size 1 -> 2" diff가 보인다. size를 최대값으로 두면 이 드리프트는 항상 "늘리는" 방향(가용성에 안전)이고,
  #   apply 후에는 오토스케일러가 다시 줄인다. 반대로 최소값으로 두면 주간 apply가 노드를 줄여 가용성을 해친다.
  #   운영 규칙: 오토스케일링 모드에서는 주간(노드 2대)에 plan·apply한다(리포트 4장, ai-log 사례 7).
  cluster_size = var.node_autoscaling ? var.node_max_size : var.worker_size
}

data "cloudstack_zone" "this" {
  filter {
    name  = "name"
    value = var.zone_name
  }
}

# ---------------------------------------------------------------
# 쿠버네티스 클러스터 (Solid Cloud CKS)
# CKS가 VM 생성, kubeadm 초기화, Calico CNI 설치를 대신한다.
# 시나리오 S1 개선: worker 1 → 2 (고정) 또는 오토스케일링 1~2 (S6 비용 개선과 함께)
# ---------------------------------------------------------------
resource "cloudstack_ssh_keypair" "k8s" {
  name       = "k8s-${var.name_prefix}"
  public_key = local.ssh_public_key
}

resource "cloudstack_kubernetes_cluster" "k8s" {
  name               = "k8s-${var.name_prefix}"
  description        = "dk-studyroom final project"
  zone               = data.cloudstack_zone.this.name
  kubernetes_version = var.kubernetes_version_name
  service_offering   = var.node_offering
  size               = local.cluster_size
  control_nodes_size = 1 # 단일 컨트롤 플레인: 비용·한도 제약으로 수용한 SPOF(리포트 SPOF 표 참고)
  network_id         = var.shared_network_id
  noderootdisksize   = var.node_root_disk_gb
  keypair            = cloudstack_ssh_keypair.k8s.name

  # CKS 노드 오토스케일링(ScaleKubernetesCluster API: autoscalingenabled, minsize, maxsize)
  autoscaling_enabled = var.node_autoscaling
  min_size            = var.node_autoscaling ? var.node_min_size : null
  max_size            = var.node_autoscaling ? var.node_max_size : null

  lifecycle {
    precondition {
      condition     = !var.node_autoscaling || var.node_min_size <= var.node_max_size
      error_message = "node_min_size는 node_max_size보다 클 수 없다."
    }
  }
}
