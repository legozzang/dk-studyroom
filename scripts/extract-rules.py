"""kps-values.yaml 안의 PrometheusRule 그룹을 promtool이 읽는 규칙 파일로 꺼낸다(규칙 시험용).

사용: python scripts/extract-rules.py [출력 경로, 기본 tests/prometheus/.generated-rules.yaml]
그 다음: promtool test rules tests/prometheus/rules_test.yaml  (CI가 실행)
"""
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
values = yaml.safe_load((ROOT / "terraform/platform/values/kps-values.yaml").read_text(encoding="utf-8"))
groups = values["additionalPrometheusRulesMap"]["studyroom-slo"]["groups"]
out = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "tests/prometheus/.generated-rules.yaml"
out.write_text(yaml.safe_dump({"groups": groups}, allow_unicode=True, sort_keys=False), encoding="utf-8")
print(f"{out}: {sum(len(g['rules']) for g in groups)} rules")
