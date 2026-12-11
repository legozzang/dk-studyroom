# ---------------------------------------------------------------
# DB VM (MariaDB) — 상태를 가진 유일한 계층을 클러스터 밖에 둔다.
# 이유: CKS에 영속 스토리지(CSI) 구성이 보장되지 않고, VM 백업·복구 절차가 단순하다(14주차와 같은 패턴).
# ---------------------------------------------------------------
locals {
  # 3306·9100을 열 대역: 노드 IP 목록이 있으면 그것만, 없으면 Shared Network 대역
  db_client_cidrs = length(var.db_client_cidrs) > 0 ? var.db_client_cidrs : [var.db_allowed_cidr]
}

data "cloudstack_template" "ubuntu" {
  template_filter = "featured"

  filter {
    name  = "name"
    value = var.db_template_regex
  }
}

data "cloudstack_service_offering" "db" {
  filter {
    name  = "name"
    value = var.db_offering
  }
}

resource "cloudstack_instance" "db" {
  name             = "db-${var.name_prefix}"
  display_name     = "db-${var.name_prefix}"
  service_offering = data.cloudstack_service_offering.db.id
  network_id       = var.shared_network_id
  template         = data.cloudstack_template.ubuntu.id
  zone             = data.cloudstack_zone.this.name
  root_disk_size   = var.db_root_disk_gb
  ip_address       = var.db_ip_address # null이면 자동 할당
  expunge          = true
  tags             = local.common_tags

  user_data = templatefile("${path.module}/templates/db-cloud-init.yaml.tftpl", {
    ssh_public_key      = local.ssh_public_key
    db_name             = var.db_name
    db_user             = var.db_user
    db_password         = var.db_password
    db_host_pattern     = "${cidrhost(var.db_allowed_cidr, 0)}/${cidrnetmask(var.db_allowed_cidr)}"
    db_client_cidrs     = local.db_client_cidrs
    admin_cidr          = var.admin_cidr
    backup_interval_min = var.backup_interval_min
  })
}
