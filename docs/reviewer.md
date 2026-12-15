# Универсальный проверяющий (профиль `reviewer`)

Одна учётная запись GitHub + переключаемые **роли ревью**. Роль выбирает репозиторий
файлом `.reviewer.yml`, а не бот: если это код — проверяет архитектор, если научный
текст — ВАК-рецензент, если интерфейс — дизайнер. Работает в любом репозитории, не
только в Stead.

Обвязка живёт вне репозитория: `~/.hermes/reviewers/` (роль-паки, шаблон гейта, команда
`reviewer`), агент — профиль Hermes `reviewer`. Канонический текст и таблица проверок —
`~/.hermes/reviewers/README.md`; здесь — то, что нужно знать из репозитория.

## Состояние в Stead

- В `develop` ревью не используется: с 15.12.2026 туда идут прямые коммиты и merge
  без PR (см. `docs/gitflow.md`). Проверка `architect-review` остаётся обязательной
  только в ruleset `gitflow-main` для PR в `main`.
- Проверяющий готов и проверен на песочнице `burmistery/reviewer-demo` (роль `code`,
  гейт `reviewer-gate`): без вердикта merge запрещён, при `REQUEST-CHANGES` — тоже,
  после `APPROVE` — проходит. Тесты гейта: PR #1–#3 этого репозитория.
- Переключение Stead на `reviewer-gate` — одна команда `reviewer init .` **плюс** правка
  ruleset (добавить `reviewer-gate` в обязательные, убрать `architect-review`) и
  переписанный контракт `architect` (он останется на планы). Делать это до появления
  бота-аккаунта смысла нет: вердикт и сейчас публикуется с одного аккаунта, разница
  только в имени проверки.

## Подключить новый репозиторий — 3 шага

```bash
# 1. поставить .reviewer.yml и workflow гейта
reviewer init /путь/к/репозиторию --role code    # code | academic | design | <своя>

# 2. бот-аккаунт: владелец добавляет его коллаборатором (Write) и кладёт токен
#    в ~/.hermes/secrets/github-reviewer.token (права 600). Нет токена — ревью
#    публикуется с текущего аккаунта и это помечено в теле вердикта.

# 3. закоммитить файлы и включить проверку в ruleset репозитория
git add .reviewer.yml .github/workflows/reviewer-gate.yml
git commit -m "reviewer: роль code и гейт reviewer-gate"
git push
# Settings → Rules → ruleset → Require status checks → `reviewer-gate`
```

Без третьего шага гейт виден, но merge не блокирует. На бесплатном аккаунте rulesets
работают только в публичных репозиториях; в приватном гейт останется информационным.

## `.reviewer.yml`

```yaml
role: code            # code | academic | design | любая из ~/.hermes/reviewers/<role>/
language: ru          # язык вердикта
required: true        # true — merge без свежего вердикта невозможен
extra_checks:         # дополнительные пункты именно для этого репо
  - "не трогать docker-data.img"
  - "тесты в ./scripts/test.sh зелёные"
```

Файла нет — роль `code`. Неизвестная роль — ошибка со списком существующих ролей
(`reviewer role <path>`), а не тихий пропуск.

## Добавить роль

```bash
mkdir -p ~/.hermes/reviewers/legal
$EDITOR ~/.hermes/reviewers/legal/role.md               # кто ты, чек-лист, границы
$EDITOR ~/.hermes/reviewers/legal/verdict-template.md   # формат вердикта (необязателен)
reviewer roles
```

Код править не нужно: роль — это каталог с `role.md`. Проверено пустой заглушкой.

## Вердикт и гейт

Первая строка тела ревью — маркер:

```
REVIEWER-VERDICT: APPROVE role:code
REVIEWER-VERDICT: REQUEST-CHANGES role:code
```

`reviewer-gate` красный, если маркера нет, последний вердикт старше последнего коммита,
действующий вердикт — `REQUEST-CHANGES`, роль в маркере не совпадает с `.reviewer.yml`
или вердикт оставлен issue-комментарием (нужен ревью-объект, `gh pr review`).

Публикация:

```bash
reviewer role /путь/к/репозиторию
reviewer publish --repo owner/name --pr 7 --file /tmp/verdict.md
reviewer check   --repo owner/name --pr 7 --role-file /путь/.reviewer.yml
```

Две грабли, на которых гейт встаёт намертво (проверено на песочнице):

1. вердикт нельзя передавать результатом job'а — красный check run с именем проверки
   держит merge в `BLOCKED` даже после свежего `APPROVE`; поэтому job всегда зелёный, а
   вердикт несёт коммит-статус `reviewer-gate` (у статусов побеждает последний);
2. не отменять прогоны (`cancel-in-progress: false`) — отменённый прогон не выставляет
   статус, и на коммите остаётся прошлое красное состояние.

## Где токен

`~/.hermes/secrets/github-reviewer.token`, права `600`. В репозиторий, карточки, коммиты
и логи не попадает. В workflow — только `secrets.GITHUB_TOKEN` на чтение и
`statuses: write`; ревью бот публикует со своей стороны. Список подключённых репозиториев —
`~/.hermes/reviewers/repos.yml`.

## Чего система не делает

- не запускает ревью сама: гейт только проверяет наличие вердикта, ревью инициируется
  карточкой или вручную (`hermes -p reviewer chat -q …`); вебхука на новый PR нет;
- не мержит PR: merge делает давший `APPROVE`, после зелёных проверок;
- не заменяет человека в спорных случаях: `REQUEST-CHANGES` — замечание, спор решает
  владелец/`chief`;
- не читает репозитории без коллабораторства и не правит код/текст вместо автора;
- не блокирует merge в приватном репозитории бесплатного аккаунта (нужен ruleset/Pro).
