# GitFlow: ветки, PR, ревью, релизы

Правила ниже действуют для репозитория `burmistery/stead`. Они не «рекомендация»:
`main` и `develop` закрыты ruleset'ом GitHub (`gitflow`, id 29410435) — прямой push
в них отклоняется сервером, а merge проходит только через PR с зелёными проверками.

## Ветки

| Ветка | Что это | Откуда | Куда мержится |
|---|---|---|---|
| `main` | только релизы; каждый коммит — выпущенная версия с тегом | `release/*` или `hotfix/*` через PR | никуда, только принимает |
| `develop` | интеграция: всё, что готово и прошло ревью | создана от `main` 13.12.2026 | → `release/*` |
| `feature/<task-id>-<slug>` | одна доработка (карточка kanban) | от `develop` | PR в `develop` после `APPROVE` |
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
               └──────────────────────┘        │
                                               │ merge-commit (обратно)
release/x.y.z ─────────────────────────────────┼──► main
        ▲                                      ▼
        │                                   develop
        └───────────── develop ◄───────────┬─── PR (после APPROVE)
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
   это явно написано в шаблоне PR.
1. Карточка `architect-plan`: архитектор пишет техплан комментарием.
2. `dev` создаёт `feature/<task-id>-<slug>` **от `develop`**, работает в ней.
3. `dev` открывает PR в `develop` (`gh pr create --base develop`) и кладёт ссылку в
   карточку. Прямые коммиты в `develop` запрещены ruleset'ом.
4. CI на PR: `Ядро и тесты (Linux)` + `Приложение (iOS, без подписи)` +
   `OpenSpec (спеки)` + `architect-review`. Без четырёх зелёных проверок merge
   невозможен — это и есть гейт.
5. Карточка `architect-review`: архитектор читает дифф и публикует вердикт **в PR**
   (`gh pr review`), а не только в карточке.
6. `APPROVE` → мержит тот, кто дал вердикт: `gh pr merge <n> --squash --delete-branch`.
   `REQUEST CHANGES` → `dev` дописывает в той же ветке; PR не переоткрывается, а
   вердикт публикуется заново.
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

Проверка `OpenSpec (спеки)` в `.github/workflows/ci.yml` — обязательная, без неё PR
не мержится. Ветки, созданные до появления этой проверки, получают её после
merge `develop` в ветку (или нового push).

### Как архивировать после merge

```sh
openspec archive <change-id> --yes
git switch -c chore/archive-<change-id> && git commit -am "archive: <change-id>"
```

`openspec archive` переносит change-папку в `openspec/changes/archive/<YYYY-MM-DD>-<id>/`
и вливает дельту в `openspec/specs/`. Архив не удаляется: он объясняет, почему
требование появилось.

### Что ревьюер проверяет в спеке

- есть `openspec/changes/<id>/` с `proposal.md`, `specs/`, `tasks.md` — или в PR
  явно написано, почему не требуется;
- требования в дельте не переписывают смысл существующих, а дополняют их;
- каждое требование имеет сценарий, который можно проверить;
- `tasks.md` обновлён: галочки соответствуют сделанному, а не желаемому;
- новое решение «почему так» положено в `docs/decisions/`, а не в спеку.

## Ревью — в PR, а не в карточке

Вердикт живёт в GitHub: он привязан к коммиту, виден в истории PR и переживает
карточку. Карточка `architect-review` хранит только ссылки на PR и на вердикт.

```sh
# вердикт (комментарий к ревью) — единственная форма, доступная при одном аккаунте
gh pr review <n> --repo burmistery/stead --comment --body-file /tmp/verdict.md
# проверка, что вердикт видно в GitHub (это же — доказательство в отчёте карточки)
gh pr view <n> --repo burmistery/stead --json reviews
```

### Тело вердикта — обязательная структура

```
ARCHITECT-VERDICT: REQUEST-CHANGES        (или APPROVE — первая строка, маркер)

## Вердикт: <одна строка, что решено>

### Замечания
- `файл:строка` → что сделать (одно действие на строку)

### Что проверено
- слои: импорты ядра, отсутствие UI-зависимостей в SteadCore
- тесты: какие именно прогнаны и с каким результатом
- обработка ошибок: что происходит при отказе, что видит пользователь
- секреты в логах: нет токенов, ключей, путей к авторизациям

### Что будет считаться исправленным
1. <проверяемый пункт>
```

Маркер `ARCHITECT-VERDICT:` в первой строке — не украшение: по нему проверка CI
`architect-review` отличает вердикт от обычного комментария.

### Повторное ревью — новый вердикт, а не правка старого

После правок архитектор публикует **новый** `gh pr review` с новым маркером. Старый
не редактируется и не удаляется: история должна показывать, что замечания закрыты.
`REQUEST CHANGES` → `APPROVE` по одному PR — нормальный путь, а не признак сбоя.

### Обязательные поля карточки `architect-review`

- `PR: <ссылка>` — pull request, по которому вынесен вердикт;
- `Review: <ссылка на вердикт>` — постоянная ссылка на комментарий ревью
  (`gh api repos/burmistery/stead/pulls/<n>/reviews --jq '.[-1].html_url'`);
- `Verdict: APPROVE | REQUEST CHANGES` — маркер и дата.

Вердикт без ссылок недействителен: карточка не считается закрытой, merge не делается.
Вердикт по summary без диффа недействителен тоже: зелёный CI доказывает сборку и тесты,
а не то, что слои не нарушены.

## Одобрение при одном GitHub-аккаунте: три варианта

Факт, проверенный на PR #3 (13.12.2026):

```
$ gh pr review 3 --request-changes --body "..."
failed to create review: GraphQL: Review Can not request changes on your own pull request
$ gh pr review 3 --approve --body "..."
failed to create review: GraphQL: Review Can not approve your own pull request
$ gh pr review 3 --comment --body "..."
(успешно — COMMENT по своему PR разрешён)
```

GitHub не даёт ни одобрить, ни запросить изменения по своему PR. У флота сейчас один
аккаунт (`burmistery`), поэтому «Require approvals» в защите ветки был бы невыполним.
Варианты по порядку применения:

| # | Вариант | Как работает | Честная оценка |
|---|---|---|---|
| 1 | **Один аккаунт + маркер вердикта + проверка CI** (действует сейчас) | архитектор публикует `gh pr review --comment` с первой строкой `ARCHITECT-VERDICT: APPROVE\|REQUEST-CHANGES`; проверка `architect-review` падает, если маркера `APPROVE` нет после последнего коммита PR | автономно, вердикт виден в GitHub, bypass нет; **но это не независимое одобрение GitHub** — аккаунт один, автор и ревьюер технически одно лицо |
| 2 | **Второй аккаунт** (`stead-architect`, токен коллаборатором с правом review) | настоящий `gh pr review --approve` и настоящее «Require approvals» в ruleset | единственный вариант с формально независимым одобрением; требует от владельца почту и 2FA для бота |
| 3 | **Merge руками владельца** | владелец мержит через UI после чтения вердикта | честный человеческий контроль, но ночные прогоны встают до его появления за компьютером |

Переключение 1 → 2 без переделки процесса: когда появится токен бота в переменной
`STEAD_ARCHITECT_TOKEN`, архитектор публикует вердикт через него
(`GH_TOKEN="$STEAD_ARCHITECT_TOKEN" gh pr review <n> --approve ...`), а в ruleset
поднимается `required_approving_review_count: 1`. Проверка `architect-review` остаётся
страховкой: она дополнительно требует свежий маркер после последнего коммита.
Подделывать `--approve` от имени владельца, отключать защиту ветки и мержить в обход
проверок нельзя ни в одном варианте.

## Что делает проверка `architect-review`

`.github/workflows/architect-review.yml` + `.github/scripts/architect_verdict.py`:

1. берёт head-коммит PR и время этого коммита;
2. собирает все вердикты-маркеры из ревью и комментариев PR;
3. **зелёная**, только если самый свежий маркер — `APPROVE` **и** он опубликован после
   последнего коммита; `REQUEST-CHANGES` после коммита, `APPROVE` до правок и
   отсутствие маркера — красная с текстом причины;
4. после публикации вердикта проверку надо перезапустить, иначе она останется в
   состоянии до комментария: `gh run rerun <run-id> --failed` или новый push.
   Когда файл workflow есть в `main`, добавочный триггер `issue_comment` пересчитывает
   вердикт сам, без ручного перезапуска.

Проверка не читает код и не заменяет ревью — она лишь не даёт смержить PR, на который
архитектор не вынес свежего вердикта.

## Merge — только после вердикта

| Что мержим | Команда | Кто |
|---|---|---|
| `feature/*` → `develop` | `gh pr merge <n> --squash --delete-branch` | автор вердикта (`architect`) |
| `release/*` → `main` | `gh pr merge <n> --merge` (тег `vX.Y.Z` ставит job `tag`) | `chief` или `release` |
| `release/*` → `develop` | `gh pr merge <n> --merge` | `release` |
| `hotfix/*` → `main` | `gh pr merge <n> --merge` (тег — CI) | `chief` или `release` |
| `hotfix/*` → `develop` | `gh pr merge <n> --merge` (merge-коммит, не cherry-pick) | `release` |

Ни автор кода, ни `chief` не мержат свою же работу «потому что зелёное»: зелёный CI
доказывает, что код собирается и тесты проходят, а не что слои не нарушены.
Для фичи в `develop` — squash: история `develop` читается как список доработок.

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
2. Сразу после: `gh pr create --base develop --head hotfix/0.2.1` (или
   `git merge --no-ff hotfix/0.2.1` в `develop` через PR) — **merge-коммитом**, чтобы
   `develop` не потерял фикс. Прямой cherry-pick без слияния запрещён: история
   разъедется и следующий релиз вернёт баг.

## Кто и когда мержит

| Что | Кто мержит | Когда |
|---|---|---|
| `feature/*` → `develop` | `architect` (автор вердикта) | проверки зелёные + свежий `APPROVE` |
| `release/*` → `main` | `chief` или `release` (решение о выпуске) | пройдены проверки, версия поднята |
| `release/*` → `develop` | `release` | сразу после релиза |
| `hotfix/*` → `main` | `chief` или `release` | инцидент подтверждён, проверки зелёные |
| `hotfix/*` → `develop` | `release` | сразу после hotfix-релиза |

## Что технически закрыто и чем

Ruleset `gitflow` (Settings → Rules → Rulesets), ветки `main` и `develop`:

| Правило | Что запрещает |
|---|---|
| `deletion` | удалить ветку нельзя |
| `non_fast_forward` | `git push --force` отклоняется |
| `pull_request` | любой коммит — только через PR; `required_approving_review_count: 0`, потому что при одном аккаунте GitHub не даёт одобрить свой PR (см. «три варианта») |
| `required_status_checks` | merge без зелёных `Ядро и тесты (Linux)`, `Приложение (iOS, без подписи)`, `OpenSpec (спеки)` и `architect-review` невозможен |

Проверка на живом факте: попытка `git push origin main` отклоняется, PR с падающими
тестами не мержится, PR без свежего вердикта не мержится (`gh pr merge` отвечает
`base branch policy prohibits the merge`).

Ограничение: bypass у ruleset'а — `never`, то есть обойти правило не может даже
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
## Как формулировать карточку, чтобы она укладывалась в один заход

Заход воркера ограничен **числом вызовов модели** (`agent.max_turns`: `dev`/`dev2`/`dev3`/`qa`
— 150, `architect` — 120, `analyst` — 100), а не минутами. 13.12 заходы упирались в 60
вызовов за 6–23 минуты: время оставалось, действия кончились. Поэтому карточка меряется
не «сложностью», а числом действий, которые воркер обязан сделать руками.

Правило: **одна проверяемая вещь на карточку.** Проверка формулировки — ответ на вопрос
«что я покажу в конце». Ответ должен быть одним артефактом: зелёный `./scripts/test.sh`,
PR с диффом в 1–3 файла, снимок экрана, строка отчёта. Если ответ звучит как «экран
целиком», «оба этапа», «и заодно» — это 2–3 карточки.

Признаки слишком большой карточки (каждый — повод резать):

- в критериях приёмки больше трёх пунктов;
- в одном заходе нужны и сборка `App/` (`xtool`), и правка кода, и прогон на устройстве;
- правка трогает больше ~5 файлов одной темы: терминология «сервис» → «контейнер» в
  20 файлах — это карточка на механическую замену **плюс** карточка на тексты
  интерфейса, а не одна «и там, и там»;
- «попутно починить» чужую тему.

Что не должно быть работой карточки (это съедает заход до первой правки):

- подготовка дерева: карточку ставят сразу в её собственный worktree
  (`kanban.worktree_root`, ветка от `kanban.worktree_base`), а `vmlinuz`,
  `initramfs-virt`, `*.zlib`, `*.map.json`, `App/Frameworks`, `App/Resources/bios`
  досыпаются при создании карточки из `kanban.worktree_artifacts` — воркер только
  проверяет, что дерево и артефакты на месте;
- сборка `App/` — 10–20 вызовов; если она нужна лишь для проверки, это отдельная
  карточка, а не начало каждой.

Долгая карточка (сборка, прогон, больше одной правки) несёт в теле буквально: «каждые
2–3 правки — коммит; 35 минут в заходе — стоп: закоммить сделанное, обнови комментарий,
teardown, `kanban_complete` с честным остатком». Требование про коммиты проверяется
`git log` в конце: 13.12 заход сделал 184 правки файлов и не оставил ни одного коммита,
и следующему воркеру пришлось заново выяснять, что уже сделано.

Убитый заход — не потерянная работа: дерево и незакоммиченные правки остаются на месте,
повторный заход продолжает с них. Но незакоммиченное стоит следующему воркеру десятки
вызовов на выяснение диффа, поэтому коммит после каждого зелёного шага — не гигиена,
а экономия бюджета.

## Мелкие правила, которые экономят время

- Никогда не работаем в `develop` и `main` локально: рабочее дерево — feature-ветка.
- `git pull --ff-only` — расхождение с origin решается новой веткой, а не merge'ом
  из чужой незавершённой работы.
- Ветка живёт до merge, потом удаляется (`--delete-branch`); «пусть полежит» —
  источник конфликтов и старых правок.
- Один PR = одна карточка. Две задачи в одной ветке нельзя ревьюить раздельно.
- Вердикт публикуется через `--body-file`, а не `--body "…"`: многострочный текст в
  кавычках теряет форматирование, а обратные кавычки в шелле исполняются.
