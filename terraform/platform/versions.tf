# platform: 클러스터 안의 자원(앱, 캐시, 네트워크 정책, 모니터링, 야간 축소)
# infra 단계가 만든 클러스터에 kubeconfig로 접속한다. kubeconfig는 저장소 밖(~/.kube)에 둔다.
terraform {
  required_version = ">= 1.5"

  required_providers {
    kubernetes = {
      source  = "hashicorp/kubernetes"
      version = "~> 2.35"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 2.17"
    }
  }
}

provider "kubernetes" {
  config_path = pathexpand(var.kubeconfig_path)
}

provider "helm" {
  kubernetes {
    config_path = pathexpand(var.kubeconfig_path)
  }
}

# infra 단계의 출력(DB IP, 계정)을 읽는다. 두 단계 모두 로컬 state이며 저장소에 올리지 않는다.
data "terraform_remote_state" "infra" {
  backend = "local"
  config = {
    path = "${path.module}/../infra/terraform.tfstate"
  }
}
