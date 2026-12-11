# infra: Solid Cloud(Apache CloudStack) 위의 VM 계층 — CKS 클러스터 + DB VM
terraform {
  required_version = ">= 1.5"

  required_providers {
    cloudstack = {
      source  = "cloudstack/cloudstack"
      version = "~> 0.5.0" # 수업 실습과 같은 버전으로 고정(재현성)
    }
  }
}

provider "cloudstack" {
  api_url    = var.api_url
  api_key    = var.api_key
  secret_key = var.secret_key
}
