# 오픈소스 사용 목록

라이선스는 각 패키지 메타데이터(`importlib.metadata`, 빌드한 이미지 안에서 조회, 2026-12-11)와 공식 저장소 기준이다.
이 서비스는 아래 소프트웨어를 수정하거나 재배포하지 않고 **사용**만 한다(앱 이미지는 공개 레지스트리에 올리지만 각 라이선스 고지는 패키지 메타데이터로 이미지 안에 포함된다).

## 1. 앱 (app/requirements.txt, 해시 고정)
| 이름 | 버전 | 라이선스 | 용도 | 출처 |
|---|---|---|---|---|
| FastAPI | 0.167.0 | MIT | 웹 프레임워크 | https://github.com/fastapi/fastapi |
| Starlette | 1.10.0 | BSD-3-Clause | FastAPI 기반 ASGI 툴킷 (S5에서 0.41.3 → 1.10.0) | https://github.com/encode/starlette |
| Pydantic / pydantic-core | 2.14.4 / 2.50.5 | MIT | 요청 검증 | https://github.com/pydantic/pydantic |
| Uvicorn | 0.34.0 | BSD-3-Clause | ASGI 서버 | https://github.com/encode/uvicorn |
| SQLAlchemy | 2.0.36 | MIT | DB 접근 | https://github.com/sqlalchemy/sqlalchemy |
| PyMySQL | 1.1.1 | MIT | MariaDB 드라이버 | https://github.com/PyMySQL/PyMySQL |
| redis-py | 5.2.1 | MIT | Redis 클라이언트 | https://github.com/redis/redis-py |
| prometheus_client | 0.21.1 | Apache-2.0 | 지표 노출 | https://github.com/prometheus/client_python |
| 전이 의존성: anyio 4.16.0, h11 0.16.0, annotated-types 0.8.0, annotated-doc 0.0.7, typing-inspection 0.4.5 | | MIT | FastAPI·Pydantic 의존성 | PyPI |
| 전이 의존성: click 8.5.1, idna 3.22 | | BSD-3-Clause | Uvicorn·anyio 의존성 | PyPI |
| 전이 의존성: greenlet 3.5.6 | | MIT AND PSF-2.0 | SQLAlchemy 의존성 | PyPI |
| 전이 의존성: typing_extensions 4.16.0 | | PSF-2.0 | 타입 보조 | PyPI |
| 전이 의존성: opentelemetry-api 1.46.1 | | Apache-2.0 | FastAPI 의존성(사용하지 않음) | PyPI |

## 2. 컨테이너 이미지
| 이름 | 버전(다이제스트 고정) | 라이선스 | 용도 | 출처 |
|---|---|---|---|---|
| Python 공식 이미지 | 3.12.16-slim (Debian 13) | PSF-2.0(Python), 이미지 구성 MIT, 포함된 Debian 패키지는 각자 라이선스 | 앱 베이스 이미지 | https://hub.docker.com/_/python |
| Redis | 7.4.12-alpine | RSALv2 / SSPLv1 (7.4부터) | 캐시. 서비스 내부 캐시로만 쓰고 Redis 자체를 제3자에게 서비스로 제공하지 않으므로 조건 위반 없음 | https://hub.docker.com/_/redis |
| MariaDB 공식 이미지 | 10.11 (로컬 검증 전용) | GPL-2.0 | 로컬 docker compose DB. VM과 같은 메이저 버전. 수정·재배포 없음 | https://hub.docker.com/_/mariadb |
| kubectl | registry.k8s.io/kubectl:v1.32.5 | Apache-2.0 | 시간대별 용량 조절 CronJob | https://github.com/kubernetes/kubectl |
| pause | registry.k8s.io/pause:3.10 | Apache-2.0 | 노드 예약 파드(자리 표시) | https://github.com/kubernetes/kubernetes |

## 3. DB VM (Ubuntu 24.04 패키지, cloud-init으로 설치)
| 이름 | 버전 | 라이선스 | 용도 | 출처 |
|---|---|---|---|---|
| MariaDB Server | Ubuntu 24.04 저장소(10.11 계열) | GPL-2.0 | 예약 DB. 서버로만 사용 | https://mariadb.org |
| prometheus-node-exporter | Ubuntu 24.04 저장소 | Apache-2.0 | DB VM 디스크·가동 상태와 백업 지표(textfile) | https://github.com/prometheus/node_exporter |
| ufw | Ubuntu 24.04 저장소 | GPL-3.0 | 호스트 방화벽 | https://launchpad.net/ufw |

## 4. 클러스터 구성 요소 (Helm 차트, 버전 고정)
| 이름 | 버전 | 라이선스 | 용도 | 출처 |
|---|---|---|---|---|
| kube-prometheus-stack | 차트 65.1.1 | Apache-2.0 (Grafana 이미지는 AGPL-3.0, 수정·재배포 없이 내부 사용) | Prometheus·Grafana·Alertmanager | https://github.com/prometheus-community/helm-charts |
| metrics-server | 차트 3.12.2 | Apache-2.0 | HPA 지표 | https://github.com/kubernetes-sigs/metrics-server |
| Cluster Autoscaler | CKS가 배포(버전은 CloudStack이 결정) | Apache-2.0 | 노드 수 자동 조절(S6) | https://github.com/kubernetes/autoscaler |

## 5. IaC
| 이름 | 버전 | 라이선스 | 용도 | 출처 |
|---|---|---|---|---|
| Terraform | 1.9.8 (CI) | BUSL-1.1 (사용자로서 사용 — 경쟁 상용 서비스 제공이 아니므로 허용 범위) | IaC | https://github.com/hashicorp/terraform |
| provider cloudstack | 0.5.0 | MPL-2.0 | Solid Cloud 자원 | https://registry.terraform.io/providers/cloudstack/cloudstack |
| provider kubernetes | 2.38.0 | MPL-2.0 | 클러스터 자원 | https://registry.terraform.io/providers/hashicorp/kubernetes |
| provider helm | 2.17.0 | MPL-2.0 | 차트 배포 | https://registry.terraform.io/providers/hashicorp/helm |

## 6. 검증·측정 도구 (로컬·CI에서 실행만, 재배포 없음. 모두 태그+다이제스트 고정)
| 이름 | 버전 | 라이선스 | 용도 | 출처 |
|---|---|---|---|---|
| k6 | grafana/k6:2.4.0 | AGPL-3.0 | 부하 테스트 | https://github.com/grafana/k6 |
| Checkov | 3.2.334 | Apache-2.0 | Terraform 정적 분석 | https://github.com/bridgecrewio/checkov |
| Trivy | 0.58.1 | Apache-2.0 | 이미지·설정 취약점 검사 | https://github.com/aquasecurity/trivy |
| Conftest | 0.56.0 | Apache-2.0 | Policy as Code(OPA) | https://github.com/open-policy-agent/conftest |
| gitleaks | 8.21.2 | MIT | 시크릿 스캔 | https://github.com/gitleaks/gitleaks |
| ShellCheck | 0.10.0 | GPL-3.0 | 셸 스크립트 검사(도구로만 실행, 결과물에 포함 안 됨) | https://github.com/koalaman/shellcheck |
| Prometheus (promtool) | 2.54.1 | Apache-2.0 | 알림 규칙 단위 시험 | https://github.com/prometheus/prometheus |
| PyYAML | 6.0.2 | MIT | CI에서 규칙 추출(scripts/extract-rules.py) | https://github.com/yaml/pyyaml |
| pip-tools | 7.5.2 | BSD-3-Clause | 의존성 해시 고정(scripts/lock-deps.sh) | https://github.com/jazzband/pip-tools |
| Helm (alpine/helm) | 3.16.4 | Apache-2.0 | 차트 렌더링 확인(로컬) | https://github.com/helm/helm |
| actionlint | 1.7.7 | MIT | 워크플로 문법 확인(로컬) | https://github.com/rhysd/actionlint |
| GitHub Actions: actions/checkout | v4.4.0 (SHA 고정) | MIT | CI | https://github.com/actions/checkout |
| GitHub Actions: hashicorp/setup-terraform | v3.1.2 (SHA 고정) | MPL-2.0 | CI | https://github.com/hashicorp/setup-terraform |

GPL·AGPL 항목(MariaDB, Grafana, k6, ShellCheck, ufw)은 수정하거나 재배포하지 않고 서버·도구로만 사용하므로 소스 공개 의무가 생기지 않는다.

## 참고한 수업 자료
- `dku-infra-course/lab1`: 11주차 CKS Terraform 코드, 13주차 kps-values.yaml, 14주차 terraform-db·backup.sh 구조를 참고해 이 서비스에 맞게 다시 작성했다(파일 상단 주석에 표기).
