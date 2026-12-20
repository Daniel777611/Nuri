"""Deterministic synthetic Brain V2 grounding sweep; no model or data access.

Run from the repository root: python -m backend.evals.brain_v2_p0
This checks routing decisions, not generated reply quality or deployment.
"""
from __future__ import annotations

import json

from backend.nuri_core.brain_v2 import ground_turn


CHILDREN = [
    {"id": "older", "nickname": "小满", "birth_date": "2022-01-01"},
    {"id": "younger", "nickname": "小乐", "birth_date": "2025-01-01"},
]

CASES = [
    ("named older", [], "小满今晚又醒了", "older", False, False),
    ("named younger", [], "小乐今晚又醒了", "younger", False, False),
    ("current correction", [], "不是小满，是小乐今晚又醒了", "younger", False, True),
    ("two names", [], "小满和小乐都醒了，他怎么了", None, True, False),
    ("recent pronoun", [{"role": "user", "text": "小满睡不好"}], "他今晚又醒了", "older", False, False),
    ("mixed history", [{"role": "user", "text": "小满和小乐都睡不好"}], "他今晚又醒了", None, True, False),
    ("no history", [], "他今晚又醒了", None, True, False),
    ("single child", [], "他今晚又醒了", "older", False, False),
    ("direct named task", [], "请给我小乐今晚的步骤", "younger", False, False),
    ("family question", [], "我自己最近也很累", None, False, False),
]


def run() -> dict:
    results = []
    for name, history, text, expected_id, ambiguous, corrected in CASES:
        children = CHILDREN[:1] if name == "single child" else CHILDREN
        result = ground_turn(history, text, children)
        actual_id = (result.child or {}).get("id")
        passed = (actual_id, result.ambiguous, result.corrected) == (
            expected_id, ambiguous, corrected,
        )
        results.append({"case": name, "pass": passed, "target": actual_id,
                        "ambiguous": result.ambiguous})
    return {"suite": "brain-v2-p0-grounding", "total": len(results),
            "passed": sum(r["pass"] for r in results), "results": results}


if __name__ == "__main__":
    report = run()
    print(json.dumps(report, ensure_ascii=False, sort_keys=True))
    raise SystemExit(0 if report["passed"] == report["total"] else 1)
