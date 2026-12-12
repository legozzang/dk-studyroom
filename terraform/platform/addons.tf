# ---------------------------------------------------------------
# 클러스터 애드온: metrics-server(HPA 지표), kube-prometheus-stack(관측·SLO)
# 차트 버전은 변수로 고정한다(재현성).
# ---------------------------------------------------------------
resource "helm_release" "metrics_server" {
  name       = "metrics-server"
  namespace  = "kube-system"
  repository = "https://kubernetes-sigs.github.io/metrics-server/"
  chart      = "metrics-server"
  version    = var.metrics_server_chart_version

  # 실습 클러스터의 kubelet 인증서가 자체 서명이라 필요(12주차와 동일). 운영에서는 인증서를 올바르게 구성한다.
  # 노드 축소: Cluster Autoscaler는 PDB도 safe-to-evict 주석도 없는 kube-system 파드가 있는 노드를 줄이지 않는다.
  # CKS가 설치한 오토스케일러(1.24.0-alpha.2)는 PDB를 policy/v1beta1로 읽어, 이 API가 없는 1.32 클러스터에서는
  # PDB를 하나도 보지 못한다(S6 1차 재현에서 확인). 그래서 파드 자체의 주석으로 "옮겨도 된다"를 표시한다.
  # PDB는 kubectl drain(policy/v1)용으로 유지한다.
  values = [yamlencode({
    args           = ["--kubelet-insecure-tls"]
    podAnnotations = local.ca_evictable
    podDisruptionBudget = {
      enabled        = true
      maxUnavailable = 1
    }
  })]
}

# ---------------------------------------------------------------
# 노드 축소를 막는 kube-system 파드에 PDB를 둔다(오토스케일링 모드에서만).
# CKS가 설치한 Deployment라 Terraform이 소유하지 않으므로 PDB만 추가한다. 레이블이 다르면 아무 파드도 고르지 않아 무해하다.
# 실제 축소가 안 되면 오토스케일러 로그의 "not removable" 사유로 남은 방해 요소를 찾는다(scenarios/S6-cost.md).
# 한계(S6 1차 재현): CKS 오토스케일러 1.24는 PDB를 읽지 못해 이 PDB가 축소에는 효과가 없고 kubectl drain에만 쓰인다.
# 두 파드는 평소 컨트롤 노드에 있어 워커 축소를 막지 않는다. CKS 소유 Deployment라 주석은 달지 않는다(남은 위험).
# ---------------------------------------------------------------
locals {
  kube_system_pdbs = local.node_autoscaling ? {
    coredns                 = { "k8s-app" = "kube-dns" }
    calico-kube-controllers = { "k8s-app" = "calico-kube-controllers" }
  } : {}
}

resource "kubernetes_pod_disruption_budget_v1" "kube_system" {
  for_each = local.kube_system_pdbs

  metadata {
    name      = "${each.key}-ca"
    namespace = "kube-system"
    labels    = { "app.kubernetes.io/managed-by" = "terraform", "app.kubernetes.io/part-of" = "dk-studyroom" }
  }
  spec {
    max_unavailable = "1"
    selector {
      match_labels = each.value
    }
  }
}

resource "kubernetes_namespace_v1" "monitoring" {
  count = var.enable_monitoring ? 1 : 0

  metadata {
    name = "monitoring"
    labels = {
      # node-exporter가 hostNetwork/hostPID를 쓰므로 privileged 허용(이 네임스페이스만)
      "pod-security.kubernetes.io/enforce" = "privileged"
    }
  }
}

locals {
  prom_service = var.expose_prometheus_nodeport ? { type = "NodePort", nodePort = 30090 } : { type = "ClusterIP" }
  am_service   = var.expose_prometheus_nodeport ? { type = "NodePort", nodePort = 30093 } : { type = "ClusterIP" }
}

resource "helm_release" "kps" {
  count = var.enable_monitoring ? 1 : 0

  name       = "kps"
  namespace  = kubernetes_namespace_v1.monitoring[0].metadata[0].name
  repository = "https://prometheus-community.github.io/helm-charts"
  chart      = "kube-prometheus-stack"
  version    = var.kps_chart_version
  timeout    = 900

  values = [
    file("${path.module}/values/kps-values.yaml"),
    yamlencode({
      prometheus = {
        service = local.prom_service
        prometheusSpec = {
          # 모니터링 데이터는 emptyDir(보존 3일)라 노드 축소 시 잃어도 된다 → 축출 허용
          podMetadata = { annotations = local.ca_evictable }
          additionalScrapeConfigs = [
            {
              # 앱 파드의 prometheus.io/* 어노테이션으로 수집한다(CRD 없이 plan 가능)
              job_name = "studyroom-pods"
              kubernetes_sd_configs = [{
                role       = "pod"
                namespaces = { names = [local.ns] }
              }]
              relabel_configs = [
                { source_labels = ["__meta_kubernetes_pod_annotation_prometheus_io_scrape"], action = "keep", regex = "true" },
                { source_labels = ["__meta_kubernetes_pod_ip", "__meta_kubernetes_pod_annotation_prometheus_io_port"], action = "replace", regex = "(.+);(.+)", replacement = "$1:$2", target_label = "__address__" },
                { source_labels = ["__meta_kubernetes_pod_annotation_prometheus_io_path"], action = "replace", target_label = "__metrics_path__", regex = "(.+)" },
                { source_labels = ["__meta_kubernetes_pod_name"], target_label = "pod" },
                { source_labels = ["__meta_kubernetes_pod_node_name"], target_label = "node" },
              ]
            },
            {
              # 클러스터 밖 DB VM의 node_exporter(CPU·메모리·디스크, 백업 최신성 textfile 지표)
              # 상태를 가진 유일한 계층이자 SPOF라 감시가 필요하다. DB VM ufw가 클러스터 노드 대역에만 9100을 연다.
              job_name        = "db-node"
              scrape_interval = "30s"
              static_configs = [{
                targets = ["${local.infra.db_ip}:9100"]
                labels  = { role = "db" }
              }]
            },
          ]
        }
      }
      alertmanager = {
        service          = local.am_service
        alertmanagerSpec = { podMetadata = { annotations = local.ca_evictable } }
      }
      grafana = {
        podAnnotations = local.ca_evictable
      }
    }),
  ]

  set_sensitive {
    name  = "grafana.adminPassword"
    value = var.grafana_admin_password
  }
}
