# ---- 자격증명 (terraform.tfvars 또는 TF_VAR_* 로만 전달) ----
variable "api_url" {
  description = "CloudStack API 엔드포인트"
  type        = string
  default     = "https://dku.kloud.zone/client/api"
}

variable "api_key" {
  description = "CloudStack API Key"
  type        = string
  sensitive   = true
}

variable "secret_key" {
  description = "CloudStack Secret Key"
  type        = string
  sensitive   = true
}

# ---- 공통 ----
variable "name_prefix" {
  description = "자원 이름 접미사(학번). 클러스터 k8s-<prefix>, DB VM db-<prefix>"
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9-]{3,20}$", var.name_prefix))
    error_message = "name_prefix는 소문자·숫자·하이픈 3~20자다."
  }
}

variable "zone_name" {
  description = "존 이름"
  type        = string
  default     = "DKU"
}

variable "shared_network_id" {
  description = "Shared Network ID. 콘솔 Networks 상세에서 복사. 비우면 격리망이 생겨 CKS가 Starting에서 멈춘다"
  type        = string

  validation {
    condition     = length(trimspace(var.shared_network_id)) > 0
    error_message = "shared_network_id는 비울 수 없다."
  }
}

variable "ssh_public_key_path" {
  description = "노드·DB VM 접속용 SSH 공개키 경로"
  type        = string
  default     = "~/.ssh/id_ed25519_final.pub" # 과제 전용 키(실습 키와 분리: CloudStack은 같은 공개키 중복 등록을 거부)

  validation {
    condition     = fileexists(pathexpand(var.ssh_public_key_path))
    error_message = "공개키 파일이 없다. ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519_final 로 만든다."
  }
}

# ---- 쿠버네티스 클러스터 ----
variable "kubernetes_version_name" {
  description = "Solid Cloud에 등록된 Kubernetes 버전 이름"
  type        = string
  default     = "Kubernetes_1.32.5_with_Calico"
}

variable "node_offering" {
  description = "노드 컴퓨트 오퍼링(Medium = 2 vCPU / 4 GiB)"
  type        = string
  default     = "Medium"
}

variable "worker_size" {
  description = "고정 모드(node_autoscaling=false)의 워커 노드 수. 1=비용 최소(SPOF), 2=가용성(노드 1대 장애 허용). 학생 한도 Medium 3대 + 증설분을 넘지 않게 한다"
  type        = number
  default     = 1

  validation {
    condition     = var.worker_size >= 1 && var.worker_size <= 2
    error_message = "worker_size는 1~2다(비용 상한·자원 한도)."
  }
}

# ---- 노드 수 자동 조절 (비용 효율 1순위) ----
# CKS 노드 오토스케일링: CloudStack이 클러스터 안에 Cluster Autoscaler를 배포해
#  - Pending 파드가 생기면 워커를 늘리고(주간: 파드 2개를 노드 2대에 나눠야 하므로 2대)
#  - 빈(저활용) 워커는 줄인다(야간: HPA 최소 파드 1개 → 워커 1대)
# 12주차 "확장 층위 ② 노드 수(Cluster Autoscaler)"를 CKS 기능으로 적용한 것이다.
variable "node_autoscaling" {
  description = "true면 워커 수를 node_min_size~node_max_size 사이에서 자동 조절한다. false면 worker_size로 고정"
  type        = bool
  default     = false
}

variable "node_min_size" {
  description = "오토스케일링 최소 워커 수(야간)"
  type        = number
  default     = 1

  validation {
    condition     = var.node_min_size >= 1 && var.node_min_size <= 2
    error_message = "node_min_size는 1~2다."
  }
}

variable "node_max_size" {
  description = "오토스케일링 최대 워커 수(주간). 2면 컨트롤 1 + 워커 2 + DB 1 = Medium 4대(8 vCPU)로 자원 한도(10 vCPU) 안이다. 3 이상은 비용 상한(정책 R5·P1)"
  type        = number
  default     = 2

  validation {
    condition     = var.node_max_size >= 1 && var.node_max_size <= 2
    error_message = "node_max_size는 1~2다(비용 상한·자원 한도)."
  }
}

variable "node_root_disk_gb" {
  description = "노드 루트 디스크(GB)"
  type        = number
  default     = 20
}

# ---- DB VM ----
variable "db_offering" {
  description = "DB VM 컴퓨트 오퍼링"
  type        = string
  default     = "Medium"
}

variable "db_template_regex" {
  description = "DB VM OS 템플릿 이름(정규식)"
  type        = string
  default     = "^Ubuntu_24.04$"
}

variable "db_root_disk_gb" {
  description = "DB VM 루트 디스크(GB)"
  type        = number
  default     = 20
}

variable "db_name" {
  description = "애플리케이션 DB 이름"
  type        = string
  default     = "studyroom"
}

variable "db_user" {
  description = "애플리케이션 DB 계정(최소 권한: studyroom.* 에 DML+DDL만)"
  type        = string
  default     = "studyroom"
}

variable "db_password" {
  description = "애플리케이션 DB 계정 비밀번호. tfvars에만 둔다"
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.db_password) >= 16
    error_message = "db_password는 16자 이상이다."
  }
}

variable "db_allowed_cidr" {
  description = "DB(3306)에 접속을 허용할 대역 = 클러스터 노드가 있는 Shared Network 대역. 0.0.0.0/0 금지"
  type        = string

  validation {
    condition     = can(cidrhost(var.db_allowed_cidr, 0)) && var.db_allowed_cidr != "0.0.0.0/0"
    error_message = "올바른 CIDR이어야 하며 0.0.0.0/0은 허용하지 않는다."
  }
}

variable "db_client_cidrs" {
  description = <<-EOT
    DB VM의 3306(MariaDB)·9100(node_exporter)에 접근을 허용할 대역 목록. 비우면 db_allowed_cidr 전체를 허용한다.
    Shared Network는 다른 수강생 VM·VPN 클라이언트와 인프라 수준에서 격리되지 않으므로(6주차) 클러스터 노드 IP(/32)로 좁히는 것을 권장한다.
    파드의 DB 트래픽은 Calico가 노드 IP로 SNAT하므로 노드 IP만 허용하면 된다. 워커를 늘리면(오토스케일링 포함) 새 노드 IP도 넣어야 한다.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for c in var.db_client_cidrs : can(cidrhost(c, 0)) && c != "0.0.0.0/0"])
    error_message = "db_client_cidrs의 각 항목은 올바른 CIDR이어야 하며 0.0.0.0/0은 허용하지 않는다."
  }
}

variable "db_ip_address" {
  description = "DB VM 사설 IP 고정(선택). 지정하면 DB VM을 다시 만들어도 IP가 같아 platform의 DB_HOST·NetworkPolicy를 고칠 필요가 없다(RTO 단축). 비우면 자동 할당"
  type        = string
  default     = null

  validation {
    condition     = var.db_ip_address == null || can(regex("^(\\d{1,3}\\.){3}\\d{1,3}$", var.db_ip_address))
    error_message = "db_ip_address는 IPv4 주소여야 한다."
  }
}

variable "admin_cidr" {
  description = "DB VM SSH(22)를 허용할 관리자 대역(VPN 대역). 0.0.0.0/0 금지"
  type        = string

  validation {
    condition     = can(cidrhost(var.admin_cidr, 0)) && var.admin_cidr != "0.0.0.0/0"
    error_message = "올바른 CIDR이어야 하며 0.0.0.0/0은 허용하지 않는다."
  }
}

variable "backup_interval_min" {
  description = "DB VM 로컬 백업 주기(분). RPO 목표 15분과 맞춘다"
  type        = number
  default     = 15
}

variable "tags" {
  description = "모든 자원에 붙일 태그(정책상 필수: project, owner, env)"
  type        = map(string)
  default = {
    project = "dk-studyroom"
    env     = "final"
  }
}
