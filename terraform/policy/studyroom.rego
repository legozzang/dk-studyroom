# dk-studyroom 사용자 정의 정책 (Conftest / OPA, Rego v1)
# 실행: conftest test --parser hcl2 -p terraform/policy terraform/infra/*.tf terraform/platform/*.tf
# 자격증명 없이 HCL만 읽으므로 CI(GitHub Actions)에서도 그대로 돈다.
package main

import rego.v1

as_list(x) := x if is_array(x)

as_list(x) := [x] if not is_array(x)

# ---- 공통: 워크로드의 컨테이너 모으기 (Deployment, CronJob) ----
pod_specs contains {"res": sprintf("kubernetes_deployment_v1.%s", [name]), "spec": s} if {
	some name, d in input.resource.kubernetes_deployment_v1
	some dd in as_list(d)
	some sp in as_list(dd.spec)
	some t in as_list(sp.template)
	some s in as_list(t.spec)
}

pod_specs contains {"res": sprintf("kubernetes_cron_job_v1.%s", [name]), "spec": s} if {
	some name, c in input.resource.kubernetes_cron_job_v1
	some cc in as_list(c)
	some sp in as_list(cc.spec)
	some jt in as_list(sp.job_template)
	some js in as_list(jt.spec)
	some t in as_list(js.template)
	some s in as_list(t.spec)
}

containers contains {"res": p.res, "c": c} if {
	some p in pod_specs
	some c in as_list(p.spec.container)
}

# R1. 모든 컨테이너는 CPU·메모리 limits를 가져야 한다(비용 통제, 노이지 네이버 방지)
deny contains msg if {
	some x in containers
	some r in as_list(x.c.resources)
	not r.limits.cpu
	msg := sprintf("R1 %s/%s: resources.limits.cpu가 없다", [x.res, x.c.name])
}

deny contains msg if {
	some x in containers
	some r in as_list(x.c.resources)
	not r.limits.memory
	msg := sprintf("R1 %s/%s: resources.limits.memory가 없다", [x.res, x.c.name])
}

deny contains msg if {
	some x in containers
	not x.c.resources
	msg := sprintf("R1 %s/%s: resources 블록이 없다", [x.res, x.c.name])
}

# R2. 권한 상승 금지 + non-root
deny contains msg if {
	some x in containers
	not privilege_escalation_off(x.c)
	msg := sprintf("R2 %s/%s: allow_privilege_escalation = false가 아니다", [x.res, x.c.name])
}

privilege_escalation_off(c) if {
	some sc in as_list(c.security_context)
	sc.allow_privilege_escalation == false
}

deny contains msg if {
	some p in pod_specs
	not run_as_non_root(p.spec)
	msg := sprintf("R2 %s: pod security_context.run_as_non_root = true가 아니다", [p.res])
}

run_as_non_root(s) if {
	some sc in as_list(s.security_context)
	sc.run_as_non_root == true
}

# R2b. 컨테이너 security_context에도 run_as_non_root = true를 적어야 한다.
# hashicorp/kubernetes provider는 컨테이너 값을 생략하면 false로 명시해 보내 파드 수준 true를 덮어쓰고,
# restricted Pod Security가 파드 생성을 거부한다(첫 배포에서 발견, ai-log 사례 17). 파드 수준 검사(R2)만으로는 못 잡는다.
deny contains msg if {
	some x in containers
	some sc in as_list(x.c.security_context)
	not sc.run_as_non_root == true
	msg := sprintf("R2b %s/%s: 컨테이너 security_context.run_as_non_root = true가 없다(provider가 false로 보내 파드 값을 덮어쓴다)", [x.res, x.c.name])
}

# R3. 이미지 태그 고정: 리터럴 이미지에 :latest 또는 태그 없음 금지
deny contains msg if {
	some x in containers
	img := x.c.image
	not contains(img, "${")
	endswith(img, ":latest")
	msg := sprintf("R3 %s/%s: :latest 이미지 금지 (%s)", [x.res, x.c.name, img])
}

deny contains msg if {
	some x in containers
	img := x.c.image
	not contains(img, "${")
	not contains(img, ":")
	msg := sprintf("R3 %s/%s: 이미지 태그가 없다 (%s)", [x.res, x.c.name, img])
}

# R3. 다이제스트 고정: 리터럴 이미지와 *_image 변수 기본값은 @sha256: 다이제스트까지 고정(CLAUDE.md 7번, 10·12주차)
deny contains msg if {
	some x in containers
	img := x.c.image
	not contains(img, "${")
	not contains(img, "@sha256:")
	msg := sprintf("R3 %s/%s: 이미지 다이제스트(@sha256:)가 없다 (%s)", [x.res, x.c.name, img])
}

deny contains msg if {
	some name, v in input.variable
	endswith(name, "_image")
	some vv in as_list(v)
	d := vv["default"]
	is_string(d)
	not contains(d, "@sha256:")
	msg := sprintf("R3 variable.%s: 기본 이미지에 다이제스트(@sha256:)가 없다 (%s)", [name, d])
}

# R4. 0.0.0.0/0 개방 금지(변수 기본값, NetworkPolicy ipBlock)
deny contains msg if {
	some name, v in input.variable
	some vv in as_list(v)
	vv["default"] == "0.0.0.0/0"
	msg := sprintf("R4 variable.%s: 기본값으로 0.0.0.0/0 금지", [name])
}

deny contains msg if {
	some name, np in input.resource.kubernetes_network_policy_v1
	some n in as_list(np)
	some sp in as_list(n.spec)
	some rule in array.concat(as_list(object.get(sp, "ingress", [])), as_list(object.get(sp, "egress", [])))
	some peer in array.concat(as_list(object.get(rule, "from", [])), as_list(object.get(rule, "to", [])))
	some ib in as_list(object.get(peer, "ip_block", []))
	ib.cidr == "0.0.0.0/0"
	msg := sprintf("R4 kubernetes_network_policy_v1.%s: ip_block 0.0.0.0/0 금지", [name])
}

# R5. 인스턴스 크기 상한(학생 한도·비용): 노드/DB 오퍼링 기본값은 Small 또는 Medium만
allowed_offerings := {"Small", "Medium"}

deny contains msg if {
	some name in {"node_offering", "db_offering"}
	some v in as_list(input.variable[name])
	not allowed_offerings[v["default"]]
	msg := sprintf("R5 variable.%s: 오퍼링 %v는 허용 목록(Small, Medium) 밖이다", [name, v["default"]])
}

# R5. 워커 수 상한(고정 수, 오토스케일링 최대값 모두)
deny contains msg if {
	some name in {"worker_size", "node_max_size", "node_min_size"}
	some v in as_list(input.variable[name])
	v["default"] > 2
	msg := sprintf("R5 variable.%s: 기본값 %v가 상한 2를 넘는다", [name, v["default"]])
}

# R6. 필수 태그: VM(cloudstack_instance)은 tags를 가져야 한다(비용·소유자 추적). 키 검사는 plan 정책(P2)이 한다
deny contains msg if {
	some name, inst in input.resource.cloudstack_instance
	some i in as_list(inst)
	not i.tags
	msg := sprintf("R6 cloudstack_instance.%s: tags가 없다(project, owner, env 필수)", [name])
}
