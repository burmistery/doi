#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only OR MIT
# Copyright (C) 2026 Stead contributors
"""Проверки валидатора журнала: принимает корректный JSON и падает на нарушениях."""

from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from importlib.machinery import SourceFileLoader
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LOADER = SourceFileLoader("check_changelog", str(ROOT / "scripts" / "check-changelog"))
SPEC = importlib.util.spec_from_loader("check_changelog", LOADER)
assert SPEC is not None
check = importlib.util.module_from_spec(SPEC)
sys.modules["check_changelog"] = check
LOADER.exec_module(check)

GOOD = {
    "schema": 1,
    "version": "0.5",
    "date": "2026-12-14",
    "entries": [
        {"id": "0.5.1", "type": "added", "text": "Версия и номер сборки в настройках"},
        {"id": "0.5.2", "type": "fixed", "text": "Движок перезапускается без перезапуска приложения"},
    ],
}
NEXT_GOOD = {"schema": 1, "entries": []}


class ChangelogValidatorTests(unittest.TestCase):
    def write_repo(self, tmp: str, doc: dict, next_doc: dict | None = None, name: str = "0.5.json") -> Path:
        root = Path(tmp)
        directory = root / "changelog"
        directory.mkdir()
        (directory / name).write_text(json.dumps(doc, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
        (directory / "next.json").write_text(
            json.dumps(next_doc if next_doc is not None else NEXT_GOOD, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        (root / "project.yml").write_text('        MARKETING_VERSION: "0.5"\n', encoding="utf-8")
        return root

    def validate(self, doc: dict, next_doc: dict | None = None, expected: str | None = "0.5") -> list:
        with tempfile.TemporaryDirectory() as tmp:
            root = self.write_repo(tmp, doc, next_doc)
            return check.validate_directory(root, expected)

    def assertInvalid(self, doc: dict, fragment: str) -> None:
        with self.assertRaises(check.ChangelogError) as context:
            self.validate(doc)
        self.assertIn(fragment, str(context.exception))

    def test_good_json_is_valid(self) -> None:
        files = self.validate(GOOD)
        self.assertEqual(files[0].version, "0.5")
        self.assertEqual(len(files[0].entries), 2)

    def test_unknown_type_fails(self) -> None:
        doc = json.loads(json.dumps(GOOD))
        doc["entries"][0]["type"] = "improved"
        self.assertInvalid(doc, "неизвестный type")

    def test_empty_entries_fails(self) -> None:
        doc = json.loads(json.dumps(GOOD))
        doc["entries"] = []
        self.assertInvalid(doc, "не может быть пустым")

    def test_duplicate_id_fails(self) -> None:
        doc = json.loads(json.dumps(GOOD))
        doc["entries"][1]["id"] = doc["entries"][0]["id"]
        self.assertInvalid(doc, "повторяется")

    def test_version_mismatch_expected_fails(self) -> None:
        with self.assertRaises(check.ChangelogError) as context:
            self.validate(GOOD, expected="0.6")
        self.assertIn("MARKETING_VERSION", str(context.exception))

    def test_version_name_mismatch_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = self.write_repo(tmp, GOOD, name="0.4.json")
            with self.assertRaises(check.ChangelogError) as context:
                check.validate_directory(root, "0.5")
            self.assertIn("имя файла", str(context.exception))

    def test_non_iso_date_fails(self) -> None:
        for date in ["14.12.2026", "2026-13-40", "2026-12-14T10:00:00Z"]:
            doc = json.loads(json.dumps(GOOD))
            doc["date"] = date
            self.assertInvalid(doc, "date")

    def test_version_format_fails(self) -> None:
        for version in ["0.5.1", "v0.5", "0"]:
            doc = json.loads(json.dumps(GOOD))
            doc["version"] = version
            self.assertInvalid(doc, "version")

    def test_extra_and_missing_fields_fail(self) -> None:
        doc = json.loads(json.dumps(GOOD))
        doc["extra"] = 1
        self.assertInvalid(doc, "лишние поля")
        doc = json.loads(json.dumps(GOOD))
        del doc["date"]
        self.assertInvalid(doc, "нет обязательных полей")
        doc = json.loads(json.dumps(GOOD))
        doc["schema"] = 2
        self.assertInvalid(doc, "schema")

    def test_text_rules(self) -> None:
        for bad, fragment in [
            ("Кончается точкой.", "точкой"),
            ("начинается с маленькой", "заглавной"),
            ("Две\nстроки", "одной строкой"),
            ("Д" * 161, "длиннее 160"),
            (" Пробел в начале", "пробелом"),
        ]:
            doc = json.loads(json.dumps(GOOD))
            doc["entries"][0]["text"] = bad
            self.assertInvalid(doc, fragment)

    def test_entry_id_must_belong_to_version(self) -> None:
        doc = json.loads(json.dumps(GOOD))
        doc["entries"][0]["id"] = "0.4.1"
        self.assertInvalid(doc, "0.5.<номер>")

    def test_next_schema_has_no_version_or_date(self) -> None:
        bad_next = {"schema": 1, "version": "0.5", "entries": []}
        with tempfile.TemporaryDirectory() as tmp:
            root = self.write_repo(tmp, GOOD, bad_next)
            with self.assertRaises(check.ChangelogError) as context:
                check.validate_directory(root, "0.5")
            self.assertIn("лишние поля", str(context.exception))
        bad_next = {"schema": 1, "entries": [{"id": "next.1", "type": "fixed", "text": "нижний регистр"}]}
        with tempfile.TemporaryDirectory() as tmp:
            root = self.write_repo(tmp, GOOD, bad_next)
            with self.assertRaises(check.ChangelogError) as context:
                check.validate_directory(root, "0.5")
            self.assertIn("заглавной", str(context.exception))

    def test_missing_next_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = self.write_repo(tmp, GOOD)
            (root / "changelog" / "next.json").unlink()
            with self.assertRaises(check.ChangelogError) as context:
                check.validate_directory(root, "0.5")
            self.assertIn("next.json", str(context.exception))

    def test_render_matches_manual_expectation(self) -> None:
        files = [
            check.validate_version_doc(GOOD, "0.5.json"),
            check.validate_version_doc(
                {
                    "schema": 1,
                    "version": "0.4",
                    "date": "2026-12-01",
                    "entries": [{"id": "0.4.1", "type": "changed", "text": "Старое изменение"}],
                },
                "0.4.json",
            ),
        ]
        expected = (
            "<!-- Сгенерировано из changelog/*.json скриптом scripts/changelog-render. Правьте JSON, не этот файл. -->\n"
            "\n"
            "# Журнал изменений\n"
            "\n"
            "## 0.5 — 2026-12-14\n"
            "\n"
            "### Добавлено\n"
            "- Версия и номер сборки в настройках\n"
            "\n"
            "### Исправлено\n"
            "- Движок перезапускается без перезапуска приложения\n"
            "\n"
            "## 0.4 — 2026-12-01\n"
            "\n"
            "### Изменено\n"
            "- Старое изменение\n"
        )
        self.assertEqual(check.render_markdown(files), expected)

    def test_repository_changelog_is_valid_and_rendered(self) -> None:
        files = check.validate_directory(ROOT, check.project_version(ROOT / "project.yml"))
        self.assertEqual(files[0].version, "0.5")
        check.check_render(ROOT, files)

    def test_commits_rule(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            (repo / "changelog").mkdir()
            (repo / "App" / "Sources").mkdir(parents=True)

            def git(*args: str) -> None:
                subprocess.run(["git", "-C", tmp, *args], check=True, capture_output=True)

            git("init", "-q")
            git("config", "user.email", "dev@stead.local")
            git("config", "user.name", "Stead")
            (repo / "changelog" / "next.json").write_text(
                json.dumps(NEXT_GOOD, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
            )
            git("add", ".")
            git("commit", "-q", "-m", "chore: начало")
            (repo / "App" / "Sources" / "A.swift").write_text("// a\n", encoding="utf-8")
            git("add", ".")
            git("commit", "-q", "-m", "feat(engine): новая возможность")
            warnings = check.check_commits(repo, "HEAD~1", "HEAD")
            self.assertEqual(len(warnings), 1)
            self.assertIn("::warning::", warnings[0])
            next_doc = {
                "schema": 1,
                "entries": [{"id": "next.1", "type": "added", "text": "Новая возможность"}],
            }
            (repo / "changelog" / "next.json").write_text(
                json.dumps(next_doc, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
            )
            git("add", ".")
            git("commit", "-q", "-m", "feat(engine): новая возможность")
            self.assertEqual(check.check_commits(repo, "HEAD~1", "HEAD"), [])
            (repo / "App" / "Sources" / "B.swift").write_text("// b\n", encoding="utf-8")
            git("add", ".")
            git("commit", "-q", "-m", "просто правка")
            with self.assertRaises(check.ChangelogError) as context:
                check.check_commits(repo, "HEAD~1", "HEAD")
            self.assertIn("Conventional Commits", str(context.exception))
            (repo / "App" / "Sources" / "C.swift").write_text("// c\n", encoding="utf-8")
            git("add", ".")
            git("commit", "-q", "-m", "docs: только документация")
            self.assertEqual(check.check_commits(repo, "HEAD~1", "HEAD"), [])


if __name__ == "__main__":
    unittest.main()
