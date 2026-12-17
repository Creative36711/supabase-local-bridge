# Проекты на ПК: git-инструмент

Плагин `plugins/projects` — это «git, упрощённый до одной задачи»: привести папку
на ПК к нужному коммиту из публичного репозитория, включая удаления, и не
потерять при этом чужие файлы.

## Зачем

Агент пишет код в песочнице, пушит, гоняет Actions — но **запустить** результат
там не может: Docker Desktop в песочнице не живёт. Значит код должен приехать на
ПК пользователя и приехать ровно тем коммитом, который смержен.

```
песочница: код, тесты, PR, merge      →     GitHub
GitHub (публичный)                    →     ПК: project_sync → docker compose up
```

Токенов на ПК нет и не будет. Репозиторий публичный — это и есть плата за
анонимность: анонимно скачивать можно только то, что видно всем.

## Что умеет

| действие | что делает |
|---|---|
| `project_register` | запомнить проект: репозиторий, папка, ветка |
| `project_sync` | клон при первом обращении, дальше `fetch` + `reset` + `clean` |
| `project_status` | где сейчас копия: HEAD, ветка, локальные правки |
| `project_list` | что заведено на этом ПК |
| `project_forget` | убрать из реестра (папку не удаляет) |

Действия видны агенту в `meta.actions` у ПК — то есть он заранее знает, что
машина умеет работать с проектами, а не угадывает по документации.

## Реестр

Живёт в `%USERPROFILE%\relay\projects.json`, вне рабочей копии моста:

```json
{
  "version": 1,
  "projects": {
    "digger-online": {
      "repo": "https://github.com/<owner>/digger-online.git",
      "dir": "C:\\work\\digger-online",
      "branch": "main",
      "runtime": "C:\\work\\digger-online-data",
      "keep": [".env"],
      "ref": "main",
      "head": "9f2c…",
      "synced_at": "2026-12-17T14:00:00Z"
    }
  }
}
```

Переменная `RELAY_PROJECTS_FILE` подменяет путь — нужна проверкам, чтобы не
трогать настоящий профиль.

## Раскладка: код отдельно, данные отдельно

```
C:\work\digger-online\            копия из git: одноразовая, её можно снести
C:\work\digger-online\.env        конфиг запуска — в .gitignore
C:\work\digger-online-data\       pgdata, загрузки, кэши — вне дерева
```

Почему так: `project_sync` удаляет всё, чего нет в репозитории, — это и есть
требование «удалённые файлы должны исчезать». Всё, что должно пережить
синхронизацию, либо в `.gitignore` (тогда его не тронет `clean -fd`), либо вне
дерева, либо в `keep`.

## Примеры

### Завести проект

```json
{"action":"project_register","name":"digger-online",
 "repo":"https://github.com/<owner>/digger-online.git",
 "dir":"C:\\work\\digger-online","branch":"main",
 "runtime":"C:\\work\\digger-online-data","keep":[".env","data"]}
```

Ответ: `проект digger-online: C:\work\digger-online <- https://… (main)`.

`repo` принимается только `https://` (и `file://` для локального зеркала):
`ssh` требует ключ на ПК, а ключ — это уже не анонимно.

### Привести к смерженному main

```json
{"action":"project_sync","name":"digger-online"}
```

Ответ — то, что нужно для приёмки:

```
ok  digger-online -> 9f2c8a1b3c4d (main)
    head=9f2c8a1b3c4d…, ref=main, branch=main, detached=false, dirty=false
```

`head` сравнивается с SHA своего merge-коммита. Совпало — на ПК ровно то, что
смержено, вместе с удалениями. Не совпало — обновление не применилось, и это
видно сразу.

### Привести к несмерженной ветке или PR

Незакоммиченное в `main` тоже публично видно, поэтому можно проверять до мержа:

```json
{"action":"project_sync","name":"digger-online","ref":"feature/login"}
{"action":"project_sync","name":"digger-online","ref":"pull/21/head"}
{"action":"project_sync","name":"digger-online","ref":"1a2b3c4d5e6f…"}
```

- ветка или тег — обычный ref;
- `pull/21/head` — голова PR №21 (GitHub отдаёт её анонимно);
- полный SHA (40 символов) — конкретный коммит. Короткий SHA не работает: git не
  умеет просить сервер «дай мне коммит, начинающийся на…».

Любой ref, кроме ветки проекта, даёт **detached HEAD**: локальная `main` не
начинает врать про то, чего в ней нет. `detached=true` в ответе — это норма, а не
ошибка.

Вернуться на ветку: `{"action":"project_sync","name":"digger-online"}` без `ref`
(по умолчанию берётся `branch` из реестра).

### Посмотреть состояние

```json
{"action":"project_status","name":"digger-online"}
→ ok  digger-online: 9f2c8a1b3c4d на main (C:\work\digger-online)
      exists=true, dirty=false, head=…, current=main, files=[]
```

`dirty=true` и `files` — список правок. Если копия ещё не выложена:
`exists=false` и `head=''`.

### Что делать с локальными правками

`project_sync` при непустом `git status` **ничего не делает** и возвращает
`dirty=true` со списком файлов. Это не сбой: на ПК проекта человек мог что-то
поправить руками. Порядок:

1. `project_status` — посмотреть `files`;
2. если правки нужны — забрать их (`pull` или `git diff` шагом `ps`), оформить в
   PR и уже потом синхронизировать;
3. если правки мусор — `{"action":"project_sync","name":"…","force":true}`.
   `force` перезаписывает и удаляет молча: он для «я знаю, что там ничего
   ценного».

## Цикл: собрать, запустить, показать

Долгая сборка — это **не** действие плагина, а обычный шаг `exec`: у него есть
таймаут, задания, логи и отмена.

```sql
-- 1) синхронизация
--    {"action":"project_sync","name":"digger-online"}

-- 2) Docker вообще запущен?
--    {"action":"exec","file":"docker","args":["info","--format","{{.ServerVersion}}"],"timeout":30}

-- 3) сборка и запуск: 60 секунд ждём, дальше это фоновое задание
--    {"action":"exec","file":"docker","workdir":"C:\\work\\digger-online",
--     "args":["compose","up","-d","--build","--remove-orphans"],
--     "timeout":60,"maxLifetime":2700}
--    → status=timeout, job=<id>: job logs, job wait, при нужде job cancel

-- 4) отвечает ли
--    {"action":"ps","code":"(Invoke-WebRequest 'http://localhost:3000' -UseBasicParsing -TimeoutSec 20).StatusCode"}

-- 5) показать человеку
--    {"action":"ps","code":"& (Join-Path $RelayRoot 'tools/shot.ps1')"}
--    затем drive-put.ps1 по одной сессии загрузки — см. docs/shots.md
```

`--remove-orphans` убирает контейнеры сервисов, которых больше нет в
compose-файле, — та же логика «удалённое должно исчезнуть», но для контейнеров.

Остановить: `{"action":"exec","file":"docker","workdir":"…","args":["compose","down"],"timeout":120}`.

## Что гарантирует и чего не гарантирует

**Гарантирует:**

- анонимность: `credential.helper=` и `GIT_TERMINAL_PROMPT=0` — git не возьмёт
  сохранённые креды и не отправит запрос от чужого имени;
- удаления: `reset --hard` + `clean -fd` дают дерево ровно как в коммите;
- предсказуемость концов строк: `core.autocrlf=false`, иначе `git status` врёт
  сразу после клона;
- отказ от работы с чужой папкой: каталог непустой и это не git-копия — ошибка, а
  не «сейчас перезапишу».

**Не гарантирует:**

- историю: `--depth 1`, у копии один коммит. Кому нужна история — полный клон
  отдельным `exec`-шагом;
- отмену по таймауту: внутри плагина таймаутов нет, поэтому git зовётся с
  `http.lowSpeedTime=30` (зависшая передача обрывается сама). Гигантский
  репозиторий лучше клонировать шагом `exec`, где есть `timeout` и задания;
- сборку: плагин не знает про Docker. `docker compose` — это шаг.

## Диагностика

| сообщение | что значит |
|---|---|
| `git не установлен на этом ПК` | поставить Git for Windows (или работать шагом `exec` вручную) |
| `clone: … could not read Username` | репозиторий приватный либо URL не тот: анонимно только публичное |
| `fetch <ref>: …` | ref не найден; для PR нужен `pull/<n>/head`, для коммита — полный SHA |
| `каталог уже занят и это не git-копия` | в папке лежит что-то чужое: выбрать другую или `force` |
| `в рабочей копии есть правки` | ожидаемо: см. «Что делать с локальными правками» |
| `run "git fetch" … ` в логе задания | проверь сеть и что URL открывается в браузере анонимно |
