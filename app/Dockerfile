# dk-studyroom API 이미지
# 베이스 이미지는 패치 버전 태그 + 다이제스트로 고정한다(10주차: 버전 고정, 가능하면 digest).
# 갱신 절차: docker pull python:3.12.x-slim → docker image inspect로 RepoDigests 확인 → 아래 두 값을 함께 바꾼다.
ARG PYTHON_IMAGE=python:3.12.16-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016

FROM ${PYTHON_IMAGE} AS dependencies
WORKDIR /build
# 전이 의존성까지 해시로 고정한 목록(pip-compile).
COPY requirements.txt .
RUN python -m pip --disable-pip-version-check install --no-cache-dir --no-compile \
    --require-hashes --no-deps --prefix=/install -r requirements.txt

FROM ${PYTHON_IMAGE} AS runtime

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

# OS 보안 패치: 베이스 이미지 배포 이후 나온 수정판(libc, openssl, zstd 등)을 반영한다(S5, trivy image 2026-12-11).
# 재현성과의 트레이드오프: 빌드 시점에 따라 패치 수준이 달라질 수 있으므로 이미지는 다이제스트로 배포·기록한다.
RUN apt-get update \
 && apt-get -y upgrade --no-install-recommends \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY --from=dependencies /install/lib/python3.12/site-packages/ /usr/local/lib/python3.12/site-packages/
COPY main.py .

# non-root 실행 (k8s securityContext runAsNonRoot와 맞춘다)
RUN useradd --uid 10001 --no-create-home --shell /usr/sbin/nologin app
USER 10001

EXPOSE 8000
# docker 단독 실행용 헬스체크(k8s에서는 probe가 대신한다). curl이 없는 slim 이미지라 python으로 확인
HEALTHCHECK --interval=30s --timeout=3s --retries=3 \
  CMD python -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8000/healthz',timeout=2).status==200 else 1)"
ARG APP_VERSION=1.1.0
ENV APP_VERSION=${APP_VERSION}

CMD ["python", "-m", "uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000", "--no-access-log"]
