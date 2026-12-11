# dk-studyroom plan 결과 검사 (Conftest / OPA, Rego v1)
#
# HCL 정책(../studyroom.rego)은 코드와 변수 "기본값"만 본다. 실제 tfvars 값(워커 수, 대역, 이미지)은 plan에만 나타나므로
# 과제 안내서 2장의 "plan 결과를 검사"를 이 정책이 맡는다.
#
# 실행(본인 PC, VPN): scripts/policy-plan.sh infra   /   scripts/policy-plan.sh platform
#   terraform plan -out → terraform show -json → conftest test --namespace plan
#   plan JSON에는 sensitive 값이 평문으로 들어 있으므로 저장소 밖 임시 파일에 쓰고 검사 후 지운다.
# CI: 실제 plan은 VPN이 필요해 돌릴 수 없으므로 testdata/plan-*.json 픽스처로 정책 자체를 시험한다.
package plan

import rego.v1

as_list(x) := x if is_array(x)

as_list(x) := [x] if not is_array(x)


# 생성·변경될 자원의 변경 후 값
changes contains {"addr": rc.address, "type": rc.type, "after": rc.change.after} if {
	some rc in input.resource_changes
	some a in rc.change.actions
	a in {"create", "update"}
	rc.change.after != null
}

allowed_offerings := {"Small", "Medium"}

max_workers := 2

# P1. 클러스터 크기·오퍼링 상한(학생 한도, 비용)
deny contains msg if {
	some c in changes
	c.type == "cloudstack_kubernetes_cluster"
	c.after.size > max_workers
	msg := sprintf("P1 %s: size %v가 상한 %v를 넘는다", [c.addr, c.after.size, max_workers])
}

deny contains msg if {
	some c in changes
	c.type == "cloudstack_kubernetes_cluster"
	c.after.autoscaling_enabled == true
	c.after.max_size > max_workers
	msg := sprintf("P1 %s: 오토스케일링 max_size %v가 상한 %v를 넘는다", [c.addr, c.after.max_size, max_workers])
}

deny contains msg if {
	some c in changes
	c.type == "cloudstack_kubernetes_cluster"
	not allowed_offerings[c.after.service_offering]
	msg := sprintf("P1 %s: 노드 오퍼링 %v는 허용 목록(Small, Medium) 밖이다", [c.addr, c.after.service_offering])
}

deny contains msg if {
	some c in changes
	c.type == "cloudstack_kubernetes_cluster"
	c.after.control_nodes_size > 1
	msg := sprintf("P1 %s: 컨트롤 노드 %v대는 한도를 넘는다", [c.addr, c.after.control_nodes_size])
}

# P2. 필수 태그: VM은 project, owner, env 태그를 가져야 한다(비용 배분·소유자 추적)
required_tags := {"project", "owner", "env"}

deny contains msg if {
	some c in changes
	c.type == "cloudstack_instance"
	tags := object.get(c.after, "tags", {})
	missing := {t | some t in required_tags; not tags[t]}
	count(missing) > 0
	msg := sprintf("P2 %s: 필수 태그 누락 %v", [c.addr, sort(missing)])
}

# P3. 컨테이너: 리소스 limits 필수, 이미지는 버전 태그 + 다이제스트(실제 tfvars 값 기준)
pod_specs contains {"addr": c.addr, "spec": s} if {
	some c in changes
	c.type == "kubernetes_deployment_v1"
	some sp in as_list(c.after.spec)
	some t in as_list(sp.template)
	some s in as_list(t.spec)
}

pod_specs contains {"addr": c.addr, "spec": s} if {
	some c in changes
	c.type == "kubernetes_cron_job_v1"
	some sp in as_list(c.after.spec)
	some jt in as_list(sp.job_template)
	some js in as_list(jt.spec)
	some t in as_list(js.template)
	some s in as_list(t.spec)
}

containers contains {"addr": p.addr, "c": ct} if {
	some p in pod_specs
	some ct in as_list(p.spec.container)
}

deny contains msg if {
	some x in containers
	not has_limits(x.c)
	msg := sprintf("P3 %s/%s: resources.limits(cpu, memory)가 없다", [x.addr, x.c.name])
}

has_limits(ct) if {
	some r in as_list(ct.resources)
	r.limits.cpu
	r.limits.memory
}

deny contains msg if {
	some x in containers
	not regex.match(`^[^@]+:[A-Za-z0-9._-]+@sha256:[a-f0-9]{64}$`, x.c.image)
	msg := sprintf("P3 %s/%s: 이미지가 태그+다이제스트 형식이 아니다 (%s)", [x.addr, x.c.name, x.c.image])
}

deny contains msg if {
	some x in containers
	contains(x.c.image, ":latest")
	msg := sprintf("P3 %s/%s: latest 태그 금지 (%s)", [x.addr, x.c.name, x.c.image])
}

# P4. NetworkPolicy에 0.0.0.0/0 금지
deny contains msg if {
	some c in changes
	c.type == "kubernetes_network_policy_v1"
	some sp in as_list(c.after.spec)
	some rule in array.concat(as_list(object.get(sp, "ingress", [])), as_list(object.get(sp, "egress", [])))
	some peer in array.concat(as_list(object.get(rule, "from", [])), as_list(object.get(rule, "to", [])))
	some ib in as_list(object.get(peer, "ip_block", []))
	ib.cidr == "0.0.0.0/0"
	msg := sprintf("P4 %s: ip_block 0.0.0.0/0 금지", [c.addr])
}

# P5. 외부 노출 최소화: NodePort Service는 허용 목록만(앱 진입점)
allowed_nodeport_services := {"studyroom-api"}

deny contains msg if {
	some c in changes
	c.type == "kubernetes_service_v1"
	some sp in as_list(c.after.spec)
	sp.type == "NodePort"
	some md in as_list(c.after.metadata)
	not allowed_nodeport_services[md.name]
	msg := sprintf("P5 %s: NodePort 노출은 %v만 허용한다 (%s)", [c.addr, allowed_nodeport_services, md.name])
}

# P6. Helm 차트 버전 고정(재현성)
deny contains msg if {
	some c in changes
	c.type == "helm_release"
	object.get(c.after, "version", "") == ""
	msg := sprintf("P6 %s: 차트 version이 고정되지 않았다", [c.addr])
}

# 경고: 노드 오토스케일링 모드에서 size가 바뀌는 plan(야간에 plan한 경우) — 주간에 다시 plan하라
warn contains msg if {
	some rc in input.resource_changes
	rc.type == "cloudstack_kubernetes_cluster"
	"update" in rc.change.actions
	rc.change.before.autoscaling_enabled == true
	rc.change.before.size != rc.change.after.size
	msg := sprintf("W1 %s: 오토스케일링 중인 클러스터의 size %v -> %v 변경. 오토스케일러가 줄인 상태(야간)일 수 있다. 의도한 변경인지 확인하라", [rc.address, rc.change.before.size, rc.change.after.size])
}
