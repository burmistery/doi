# GitFlow: ветки, коммиты в develop, релизы

Правила для репозитория `burmistery/stead`. С 15.12.2026 PR-процесс для `develop`
отключён: задачи попадают в `develop` прямыми коммитами/merge, без PR и без вердикта
архитектора. `main` по-прежнему защищён и принимает изменения только через PR из
`release/*` или `hotfix/*`.

Два ruleset'а: `main` — `gitflow-main` (id 29410435: PR и обязательные проверки),
`develop` — `gitflow-develop` (id 29428724: только запрет удаления ветки и
force-push). Прямой push в `develop` разрешён; CI на `develop` запускается событием
`push` (`push: branches: [develop]` в `ci.yml`).

## Прямые коммиты в `develop` (с 15.12.2026)

Решение владельца: «Давай пока вообще отключим PR. Пусть сразу в develop льют и
разрешают конфликты». Рабочая ветка — `develop`:

- `dev` ведёт задачу в `feature/<task-id>-<slug>` от свежего `origin/develop` (или
  коммитит прямо в `develop` в своём worktree) и **сам** вливает результат в
  `develop`: `git merge --squash` / merge своей ветки либо `git push origin
  HEAD:develop` (fast-forward). **PR не открывать.**
- Конфликты при rebase/merge разрешает исполнитель. Главный частый файл —
  `changelog/next.json`: при конфликте взять версию из `origin/develop` и заново
  дописать свою запись **в конец** списка, не теряя чужие записи.
- До push обязательны быстрые проверки: `sh -n` для изменённых shell-скриптов,
  swift-тесты по затронутому (`./scripts/test.sh --fast` для `SteadCore`),
  `./scripts/check-changelog`. Красный ломает `develop` — сначала починить.
- После push — `git push origin develop`, затем удалить ветку задачи
  (`git push origin --delete <ветка>`). `main` не трогать: он защищён ruleset'ом и
  принимает только PR `release/*`/`hotfix/*`.
- Ревью архитектора, вердикт `ARCHITECT-VERDICT` и карточки `architect-*`
  приостановлены: в `develop` они не нужны.

## Ветки

| Ветка | Что это | Откуда | Куда мержится |
|---|---|---|---|
| `main` | только релизы; каждый коммит — выпущенная версия с тегом | `release/*` или `hotfix/*` через PR | никуда, только принимает |
| `develop` | интеграция и рабочая ветка: всё готовое, коммиты и merge без PR | создана от `main` 13.12.2026 | → `release/*` |
| `feature/<task-id>-<slug>` | одна доработка (карточка kanban) | от `develop` | merge/squash или прямой push в `develop`, PR не открывать |
| `release/<x.y.z>` | стабилизация версии: только правки версии и мелкие фиксы | от `develop` | PR в `main` **и** обратно в `develop` |
| `hotfix/<x.y.z>` | срочный фикс поверх релиза | от `main` | PR в `main`, затем merge в `develop` |

Имя feature-ветки: `<task-id>` — идентификатор карточки kanban, `<slug>` — 2–4 слова
латиницей через дефис. Примеры: `feature/t_18cc3d13-clone-name`,
`feature/t_e13ff896-docker-run-params`. Больше ничего в имени не кодируется:
ветку находят по номеру карточки, а не по названию.

`main` — **не** ветка для работы. Коммит в `main` без тега означает, что в
репозитории есть версия, которую никто не выпускал.

## Схема

```
hotfix/x.y.z ──┐                      ┌──► main ──► тег vX.Y.Z
               └──── PR ─────────────┘         │
                                               │ merge-commit (обратно)
release/x.y.z ──────── PR ─────────────────────┼──► main
        ▲                                      ▼
        │                                   develop
        └───────────── develop ◄───────────┬─── merge / push (без PR)
                                     feature/<task-id>-<slug>
```

## Где работают боты: `Projects/Stead` — только владелец

`/home/burmistery/Projects/Stead` — рабочая копия владельца. В ней он сам
переключает ветки, собирает, держит незакоммиченное. Боту туда ходить за работой
нельзя: после бота владелец находит дерево на чужой ветке, с чужими правками и
мусором, и не понимает, что произошло.

| Что | Путь |
|---|---|
| Рабочее дерево владельца | `/home/burmistery/Projects/Stead` — read-only для ботов |
| Рабочее дерево бота (одна карточка = одно дерево) | `~/.hermes/worktrees/stead/<task-id>/Stead` |

Листовой каталог обязан называться `Stead` — `xtool` определяет SwiftPM-пакет
по имени каталога, и дерево вида `Stead-wt-<id>` падает с `unknown package
'Stead'`. Каталог с `task-id` уровнем выше, поэтому у каждой карточки свой путь
и своё имя пакета.

В основном дереве боту можно **только читать и регистрировать деревья**:

```sh
git -C /home/burmistery/Projects/Stead log --oneline -5      # читать — да
git -C /home/burmistery/Projects/Stead diff origin/develop   # читать — да
git -C /home/burmistery/Projects/Stead fetch origin          # да
git -C /home/burmistery/Projects/Stead worktree add …        # да, так и создаётся своё
```

Нельзя: `switch`, `checkout`, `reset`, `pull`, `merge`, `rebase`, `cherry-pick`,
`stash`, `clean`, `commit`, `add`, `restore`, `apply`, правку файлов. Это правило
про **место**, а не про аккуратность: даже безобидный `git switch develop`
оставляет владельца на чужой ветке.

Любая работа с фичей идёт в своём дереве:

```sh
./scripts/worktree-new.sh <task-id> <slug>       # ветка feature/<task-id>-<slug> от origin/develop
cd ~/.hermes/worktrees/stead/<task-id>/Stead
```

Сборка пишет артефакты только внутрь своего дерева — `<своё дерево>/App/xtool`,
`<своё дерево>/dist`. `Projects/Stead/dist` не трогать: это сборка владельца.

Проверка перед меняющей командой — страж:

```sh
./scripts/guard-main-repo.sh git switch develop    # в основном дереве → отказ, код 2
cd ~/.hermes/worktrees/stead/<task-id>/Stead
./scripts/guard-main-repo.sh git switch develop    # в своём дереве → проходит
```

Страж держится на двух слоях, потому что добровольной проверки мало — бот
пропустит её ровно тогда, когда спешит:

1. **Git-hook `reference-transaction`** в основном дереве
   (`scripts/git-hooks/reference-transaction`): отменяет `switch`/`checkout`
   (запись `HEAD`) и `commit`/`reset`/`merge`/`stash` (обновление
   `refs/heads/*`, `refs/stash`) в `Projects/Stead`, когда команду даёт бот.
   Ставится один раз:

   ```sh
   install -m 755 scripts/git-hooks/reference-transaction \
       /home/burmistery/Projects/Stead/.git/hooks/reference-transaction
   ```

   Бота отличает по маркерам kanban-воркера в окружении, владельца — нет:
   у него этих переменных не бывает, поэтому его собственные `switch` и
   `commit` в своём репозитории проходят. Разрешено боту из основного каталога
   ровно одно — `worktree-new.sh`, который сам ставит
   `HERMES_ALLOW_WORKTREE_ADD=1`. Ручной ремонт человеком —
   `HERMES_MAIN_REPO_GUARD=off`.
2. **`scripts/guard-main-repo.sh`** — предварительная проверка и понятное
   сообщение до того, как git начнёт что-то делать (hook говорит короче и
   срабатывает уже по факту).

Если в `Projects/Stead` видно `M`/`??` — это чужой промах, а не твоя работа:
не коммить и не выбрасывать, а сказать в карточке.

## Порядок одной доработки

0. **Спека раньше кода** (`openspec/changes/<change-id>/`): `proposal.md` — зачем,
   `specs/` — дельта требований, `tasks.md` — задачи; `design.md` — если решение
   неочевидно. Проверка: `openspec validate --all --strict --no-interactive`.
   Мелкая правка (опечатка, текст, версия, комментарий) change-папки не требует —
   это явно написано в описании карточки/правки.
1. Карточка `architect-plan` — **приостановлена** вместе с ревью: техплан пишет сам
   `dev` комментарием в карточку, если задача неочевидна.
2. `dev` создаёт `feature/<task-id>-<slug>` **от свежего `develop`** и работает в
   своём worktree (или коммитит прямо в `develop` в этом worktree).
3. `dev` вливает результат в `develop` сам: `git fetch origin`; если `origin/develop`
   ушёл вперёд — `git rebase origin/develop`, разрешить конфликты (в `changelog/next.json`
   дописать свою запись в конец, не теряя чужие); быстрые проверки: `sh -n`,
   swift-тесты по затронутому, `./scripts/check-changelog`; затем `git merge --squash`
   / merge либо `git push origin HEAD:develop`. PR не открывать.
4. CI проверяет `develop` после push (`Ядро и тесты (Linux)` + `Приложение (iOS, без
   подписи)` + `OpenSpec (спеки)` и остальные job'ы). Красный прогон на `develop` —
   чинить сразу, следующая правка не ждёт. Ветка `feature/*` при push получает
   быстрый `core`.
5. Карточки `architect-review` не создаются; вердикт архитектора в PR не требуется.
6. `dev` удаляет смерженную ветку (`git push origin --delete <ветка>`), чтобы не
   копились старые правки.
7. Фича попадает в ближайший QA-батч — тестирование **не** на каждую фичу.

## Спеки через OpenSpec

Спеки — обычные, инструментом OpenSpec. Кастомного формата в репозитории нет, и
создавать его заново нельзя (решение —
[`docs/decisions/0008-specs-via-openspec.md`](decisions/0008-specs-via-openspec.md)).

| Что | Где | Команда |
|---|---|---|
| спеки возможностей | `openspec/specs/<capability>/spec.md` | `openspec list --specs` |
| изменения (change-папки) | `openspec/changes/<change-id>/` | `openspec list` |
| архив завершённых | `openspec/changes/archive/<YYYY-MM-DD>-<id>/` | `openspec list --archived` |
| история решений (ADR) | `docs/decisions/` | — |

### Установка и обновление (на машине)

```sh
node -v                                  # нужен >= 22.20.0
npm install -g @fission-ai/openspec@latest
openspec --version
openspec update                          # обновить инструкции/навыки для агентов
```

В репозитории OpenSpec уже инициализирован (`openspec/config.yaml`, язык артефактов
— `ru`). Повторный `openspec init` не нужен; он перезаписывает конфигурацию.

### Как создать изменение (до кода)

```sh
git checkout -b feature/<task-id>-<slug> origin/develop
openspec new change <change-id>          # создаёт openspec/changes/<change-id>/
$EDITOR openspec/changes/<change-id>/proposal.md   # Why / What Changes / Capabilities / Impact
$EDITOR openspec/changes/<change-id>/specs/<capability>/spec.md  # ## ADDED Requirements
$EDITOR openspec/changes/<change-id>/design.md     # решения, риски — если неочевидно
$EDITOR openspec/changes/<change-id>/tasks.md      # задачи с проверкой в каждой
openspec validate <change-id> --strict --no-interactive
```

Правила содержания:

- `## ADDED Requirements` / `## MODIFIED Requirements` — требования формата
  `### Requirement: …` + текст с `MUST`/`SHALL` (≤ 500 символов) + хотя бы один
  `#### Scenario:` с `WHEN`/`THEN`.
- Новая возможность — новая папка в `openspec/specs/<capability>/`; существующая —
  дельта в change-папке, а не правка спеки напрямую.
- `tasks.md` — задача = одно проверяемое действие с командой или сценарием
  проверки. Пустые галочки `[ ]` значат «не сделано»; `openspec validate --archived`
  проверяет, что архивный change не имеет незакрытых задач.
- Идентификатор `<change-id>` — латиница через дефис, по смыслу доработки
  (`download-images-without-engine`), не по номеру карточки.

### Как проверить и как это ловит CI

```sh
openspec validate --all --strict --no-interactive    # ровно то, что делает CI
openspec status                                      # какие артефакты change заполнены
openspec doctor                                      # здоровье корня OpenSpec
openspec show <change-id> --json                     # посмотреть, что распознано
```

Проверка `OpenSpec (спеки)` в `.github/workflows/ci.yml` — обязательная для PR в
`main`; на `develop` она запускается после push (PR в `develop` не открывается).
Ветки, созданные до появления этой проверки, получают её после merge `develop` в ветку
(или нового push).

### Как архивировать после merge

```sh
openspec archive <change-id> --yes
git switch -c chore/archive-<change-id> && git commit -am "archive: <change-id>"
```

`openspec archive` переносит change-папку в `openspec/changes/archive/<YYYY-MM-DD>-<id>/`
и вливает дельту в `openspec/specs/`. Архив не удаляется: он объясняет, почему
требование появилось.

### Что исполнитель проверяет в спеке

- есть `openspec/changes/<id>/` с `proposal.md`, `specs/`, `tasks.md` — или в
  описании карточки/коммита явно написано, почему не требуется;
- требования в дельте не переписывают смысл существующих, а дополняют их;
- каждое требование имеет сценарий, который можно проверить;
- `tasks.md` обновлён: галочки соответствуют сделанному, а не желаемому;
- новое решение «почему так» положено в `docs/decisions/`, а не в спеку.

## Ревью и слияние

С 15.12.2026 ревью архитектора в `develop` отключено: вердикт `ARCHITECT-VERDICT`,
проверка `architect-review` и карточки `architect-review` в рабочем процессе не
используются. Для PR в `main` проверка `architect-review` остаётся обязательной по
ruleset `gitflow-main`; её workflow (`architect-review.yml` и `architect_verdict.py`)
и механику вердикта см. в `docs/decisions/0002-gitflow-and-review-verdict.md` и
`docs/reviewer.md`. Возврат ревью — отдельное решение владельца и отдельный ADR.

| Что сливаем | Команда | Кто |
|---|---|---|
| `feature/*` → `develop` | `git merge --squash` / merge или `git push origin HEAD:develop`; PR не открывать | `dev` (исполнитель) |
| `release/*` → `main` | `gh pr merge <n> --merge` (тег `vX.Y.Z` ставит job `tag`) | `chief` или `release` |
| `release/*` → `develop` | `gh pr merge <n> --merge` | `release` |
| `hotfix/*` → `main` | `gh pr merge <n> --merge` (тег — CI) | `chief` или `release` |
| `hotfix/*` → `develop` | merge-коммитом напрямую в `develop` (`git merge --no-ff hotfix/<x.y.z>` → `git push origin develop`) | `release` |

Для фичи в `develop` — squash или один коммит: история `develop` читается как список
доработок. Зелёный CI доказывает сборку и тесты, слои проверяет сам исполнитель до push.

## Релиз

```sh
git checkout develop && git pull
git checkout -b release/0.2.0
# правки только версии (project.yml: MARKETING_VERSION) и мелкие фиксы
git push -u origin release/0.2.0
gh pr create --base main --head release/0.2.0 --title "Релиз 0.2.0"
```

1. PR `release/*` → `main`: те же три проверки.
2. Merge в `main` → CI собирает артефакт и сам ставит тег `v<MARKETING_VERSION>`
   (job `tag`, версия — из `project.yml`). Артефакт `stead-ios-unsigned` лежит в
   прогоне; как его подписать и поставить — `docs/CI.md`.
3. `release/*` мержится обратно в `develop` (иначе следующая фича «потеряет» правки
   версии). Ветка релиза после этого удаляется.
4. Версию руками в двух местах не правим: `project.yml` — источник тега.

## Hotfix

```sh
git checkout main && git pull
git checkout -b hotfix/0.2.1
# фикс + тест
git push -u origin hotfix/0.2.1
gh pr create --base main --head hotfix/0.2.1 --title "Hotfix 0.2.1"
```

1. PR в `main` с теми же проверками; merge → тег ставится CI.
2. Сразу после: влить hotfix в `develop` **напрямую** (`git merge --no-ff
   hotfix/0.2.1` в своём worktree → `git push origin develop`, без PR) —
   **merge-коммитом**, чтобы `develop` не потерял фикс. Прямой cherry-pick без
   слияния запрещён: история разъедется и следующий релиз вернёт баг.

## Кто и когда мержит

| Что | Кто мержит | Когда |
|---|---|---|
| `feature/*` → `develop` | `dev` (сам, без PR) | локальные проверки зелёные до push, CI на `develop` зелёный после |
| `release/*` → `main` | `chief` или `release` (решение о выпуске) | пройдены проверки, версия поднята |
| `release/*` → `develop` | `release` | сразу после релиза |
| `hotfix/*` → `main` | `chief` или `release` | инцидент подтверждён, проверки зелёные |
| `hotfix/*` → `develop` | `release` | сразу после hotfix-релиза |

## Что технически закрыто и чем

Два ruleset'а (Settings → Rules → Rulesets):

| Ruleset | Ветки | Правила | Что запрещает |
|---|---|---|---|
| `gitflow-main` (29410435) | `main` | `deletion`, `non_fast_forward`, `pull_request`, `required_status_checks` | удалить ветку, force-push, коммит в `main` без PR; merge без зелёных `Ядро и тесты (Linux)`, `Приложение (iOS, без подписи)`, `OpenSpec (спеки)`, `architect-review`. `required_approving_review_count: 0`, потому что при одном аккаунте GitHub не даёт одобрить свой PR (см. «три варианта») |
| `gitflow-develop` (29428724) | `develop` | `deletion`, `non_fast_forward` | удалить `develop` и force-push в неё. Прямые коммиты и merge без PR разрешены (с 15.12.2026), `architect-review` не требуется |

Проверка на живом факте: попытка `git push origin main` отклоняется; прямой
`git push origin develop` проходит (13.12.2026, `docs/gitflow.md`), а CI на `develop`
запускается событием `push` и показывает результат после мержа.

Ограничение: bypass у обоих ruleset'ов — `never`, то есть обойти правило не может даже
владелец репозитория с admin-токеном. Аварийный путь один — снять ruleset руками
(Settings → Rules) и вернуть после: это осознанное действие человека, а не «тихий
force-push».

## Где работают боты

Ветка — не место работы, место работы — отдельное дерево. `~/Projects/Stead` —
рабочая копия владельца: боты в ней не работают и не сбрасывают её.

| Что | Где | Кто |
|---|---|---|
| дерево владельца | `~/Projects/Stead` (ветка `main`) | владелец |
| дерево карточки | `~/.hermes/worktrees/stead/<task-id>/Stead` | `dev`, `dev2`, `dev3`, `qa`, `architect`, `scrum` |
| ветка карточки | `feature/<task-id>-<slug>` от `origin/develop` | автор работы |

Хук `reference-transaction` в дереве владельца отменяет переключение ветки и
`git worktree add` без маркера: бот, оказавшийся в основном дереве, не должен менять
его состояние. Выход — одна команда, она печатается в самом отказе:

```sh
cd ~/Projects/Stead && HERMES_ALLOW_WORKTREE_ADD=1 \
  git worktree add -b feature/<task-id>-<slug> ~/.hermes/worktrees/stead/<task-id>/Stead origin/develop
```

Карточка, созданная с воркспейсом в дереве владельца, переводится в своё дерево
стражем `create_task` (`kanban.owner_trees` + `kanban.worktree_root`); хвост старых
карточек добивает крон `guard-owner-tree` каждые 15 минут. Решение и его границы —
`docs/decisions/0005-bot-workspaces-outside-projects.md`.

## Мелкие правила, которые экономят время

- Параллельные и последовательные задачи, worktree на карточку, мьютекс устройства —
  `docs/process.md`. Коротко: две фичи в разных файлах идут одновременно (каждая в своём
  worktree), всё с телефоном — только по одному, и это задаётся полями карточки
  `Требует устройство` и `Параллельно допустимо` плюс `parents`.
- Никогда не работаем в `develop` и `main` локально в дереве владельца: коммит/merge
  в `develop` делаем из своего worktree (`git push origin HEAD:develop`), `main` —
  только через PR.
- `git pull --ff-only` — расхождение с origin решается новой веткой, а не merge'ом
  из чужой незавершённой работы.
- Ветка живёт до вливания в `develop`, потом удаляется (`git push origin --delete`);
  «пусть полежит» — источник конфликтов и старых правок.
- Одна ветка = одна карточка; в `develop` она попадает одним merge/squash-коммитом.
- Конфликты в `changelog/next.json` решаем вручную: своя запись дописывается в конец
  списка, чужие записи сохраняются.

## Бюджет захода: где лимит и что делать, когда он кончился

Заход воркера kanban ограничен **числом вызовов модели**, а не минутами. Значение
берётся из `agent.max_turns` профиля — `~/.hermes/profiles/<профиль>/config.yaml`;
профиль без своего ключа наследует глобальный `agent.max_turns` из
`~/.hermes/config.yaml` (сейчас 200). Диспетчер kanban свой лимит не задаёт: воркер
берёт значение профиля, и это видно в `gateway.log` строкой
`Agent budget: max_iterations=… (agent.max_turns from config.yaml)`.

| Профили | `max_turns` | Почему столько |
|---|---|---|
| `dev`, `dev2`, `dev3`, `qa`, `qa2` | **150** | замер по успешным заходам 13.12: 98, 107, 117, 130, 133, 134, 218 вызовов — 120 рубит половину таких заходов на середине |
| `architect` | **120** | самый длинный заход 13.12 — 88 вызовов |
| `analyst` | **100** | самый длинный заход — 76 вызовов |
| `chief`, `scrum`, `reviewer`, `designer`, `default` | 200 (наследуют глобальный) | это не заходы по одной карточке, а длинные сессии (цикл scrum, чат владельца); обрыв на 120 ломает работу на середине |

13.12 в 18:40 лимит был опущен до 60 «для экономии» и за 40 минут убил шесть заходов
с `Iteration budget exhausted (60/60)` — при живом пульсе и нетронутом лимите времени
(3600–4500 с). Вывод: **лимит вызовов не экономит деньги, он теряет работу**; деньги
экономит размер карточки, а не потолок итераций.

Упёрся в бюджет — разбивать карточку, а не поднимать лимит:

1. посмотри, на что ушли вызовы (подготовка дерева, сборка `App/`, отладка чужой темы,
   «заодно»), — это и есть то, что выносится в отдельную карточку;
2. раздели на 2–3 карточки по одному артефакту («одна проверяемая вещь» — раздел выше);
3. поднимать `agent.max_turns` исполнителю выше 150 может только scrum-мастер и только
   по замеру (`session_model_usage.api_call_count`), потому что каждый лишний вызов —
   деньги владельца, а 150 уже компромисс между «успеть» и «не платить за пустое».
