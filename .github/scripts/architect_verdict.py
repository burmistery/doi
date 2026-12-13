#!/usr/bin/env python3
"""Проверка вердикта архитектора в pull request.

Правило: merge разрешён, только если в PR есть маркер вердикта
`ARCHITECT-VERDICT: APPROVE`, опубликованный ПОСЛЕ последнего коммита PR.
Маркер `REQUEST-CHANGES` после коммита, отсутствие маркера или `APPROVE`,
опубликованный до последних правок — отказ с текстом причины.

Почему маркер, а не GitHub approval: у флота один аккаунт, а GitHub не даёт
одобрять собственный PR (проверено: `Can not approve your own pull request`).
Маркер дисциплинирует процесс и виден в истории PR, но независимым одобрением
не является — см. docs/gitflow.md, раздел «три варианта».

Запуск:
    python3 .github/scripts/architect_verdict.py --repo burmistery/stead --pr 3

Код возврата: 0 — свежий APPROVE; 1 — мержить нельзя; 2 — ошибка gh.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from datetime import datetime, timezone

MARKER = re.compile(r"ARCHITECT-VERDICT:\s*(APPROVE|REQUEST-?CHANGES)", re.IGNORECASE)


def gh_json(args: list[str]):
    """Вызвать gh и разобрать JSON. Списки запрашиваются через --jq '.[]' (NDJSON)."""
    result = subprocess.run(["gh", *args], capture_output=True, text=True)
    if result.returncode != 0:
        print(f"gh {' '.join(args)} упал: {result.stderr.strip()}", file=sys.stderr)
        sys.exit(2)
    return result.stdout


def gh_list(path: str) -> list[dict]:
    raw = gh_json(["api", "--paginate", path, "--jq", ".[]"])
    return [json.loads(line) for line in raw.splitlines() if line.strip()]


def gh_object(path: str) -> dict:
    return json.loads(gh_json(["api", path]))


def parse_time(value: str) -> datetime:
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def collect_verdicts(repo: str, pr: int) -> list[dict]:
    """Вердикты-маркеры из ревью и обычных комментариев PR, по возрастанию времени."""
    verdicts: list[dict] = []

    for review in gh_list(f"repos/{repo}/pulls/{pr}/reviews"):
        match = MARKER.search(review.get("body") or "")
        if not match:
            continue
        when = review.get("submitted_at") or review.get("created_at")
        if not when:
            continue
        verdicts.append(
            {
                "verdict": normalize(match.group(1)),
                "time": parse_time(when),
                "who": (review.get("user") or {}).get("login", "?"),
                "url": review.get("html_url", ""),
                "source": "review",
            }
        )

    for comment in gh_list(f"repos/{repo}/issues/{pr}/comments"):
        match = MARKER.search(comment.get("body") or "")
        if not match:
            continue
        verdicts.append(
            {
                "verdict": normalize(match.group(1)),
                "time": parse_time(comment["created_at"]),
                "who": (comment.get("user") or {}).get("login", "?"),
                "url": comment.get("html_url", ""),
                "source": "comment",
            }
        )

    verdicts.sort(key=lambda item: item["time"])
    return verdicts


def normalize(raw: str) -> str:
    return "REQUEST-CHANGES" if "REQUEST" in raw.upper() else "APPROVE"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", required=True, help="owner/repo")
    parser.add_argument("--pr", required=True, type=int, help="номер pull request")
    parser.add_argument("--quiet", action="store_true", help="печатать только итог")
    args = parser.parse_args()

    pull = gh_object(f"repos/{args.repo}/pulls/{args.pr}")
    head_sha = pull["head"]["sha"]
    commit = gh_object(f"repos/{args.repo}/commits/{head_sha}")
    commit_time = parse_time(commit["commit"]["committer"]["date"])

    verdicts = collect_verdicts(args.repo, args.pr)
    if not args.quiet:
        print(f"PR #{args.pr}: head {head_sha[:8]} от {commit_time.isoformat()}")
        print(f"Найдено вердиктов-маркеров: {len(verdicts)}")
        for item in verdicts:
            fresh = "после коммита" if item["time"] > commit_time else "до коммита"
            print(
                f"  {item['time'].isoformat()} {item['verdict']} "
                f"({item['who']}, {item['source']}, {fresh}) {item['url']}"
            )

    if not verdicts:
        print(
            "ОТКАЗ: в PR нет вердикта архитектора. Нужен комментарий ревью с первой "
            "строкой 'ARCHITECT-VERDICT: APPROVE' после проверки диффа."
        )
        return 1

    latest = verdicts[-1]
    if latest["time"] <= commit_time:
        print(
            f"ОТКАЗ: последний вердикт ({latest['verdict']} от {latest['time'].isoformat()}) "
            f"старше последнего коммита ({commit_time.isoformat()}). Нужен новый вердикт "
            "по текущему диффу."
        )
        return 1

    if latest["verdict"] != "APPROVE":
        print(
            f"ОТКАЗ: действующий вердикт — REQUEST-CHANGES "
            f"({latest['time'].isoformat()}, {latest['url']}). Правки, потом новый вердикт."
        )
        return 1

    print(f"OK: свежий APPROVE от {latest['who']} ({latest['time'].isoformat()}) — {latest['url']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
