#!/usr/bin/env bash
# 컨트롤 노드의 admin.conf를 본인 PC ~/.kube/studyroom.config 로 가져온다(VPN 필요).
# 내용은 화면에 출력하지 않는다. 저장소 밖에 두며 권한 600.
# 사용: scripts/get-kubeconfig.sh <컨트롤 노드 IP>
#       SSH_KEY=<다른 키> 로 바꿀 수 있다(기본: 과제 전용 키 ~/.ssh/id_ed25519_final)
set -euo pipefail
IP="${1:?사용: $0 <컨트롤 노드 IP>}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519_final}"
OUT="$HOME/.kube/studyroom.config"
mkdir -p "$HOME/.kube"
umask 077
ssh -i "$SSH_KEY" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new "cloud@$IP" 'sudo cat /etc/kubernetes/admin.conf' > "$OUT"
chmod 600 "$OUT"
SERVER=$(KUBECONFIG="$OUT" kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
echo "저장: $OUT (권한 600), API 서버: $SERVER"
KUBECONFIG="$OUT" kubectl get nodes -o wide
