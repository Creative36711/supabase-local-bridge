# relay

Мост между песочницей (ассистентом) и локальным ПК через Supabase.

Ассистент кладёт в очередь задачу — список шагов. Мост на ПК забирает её,
выполняет в вашем PowerShell и возвращает результат. Всё, что мост умеет:
`ps`, `python`, `exec`, `download`, `file`, `pull`, `update`. Задач, игр и
браузеров ядро не знает: это либо данные (шаги), либо плагин из другого
репозитория.

## Запуск

```
start.bat
```

Один двойной щелчок. Скрипт сам скачает код, если его нет, зарегистрирует ПК,
проверит шаги и откроет сессию. Дальше просто оставьте окно открытым — пока оно
открыто, задачи выполняются. Закрыли окно или `stop.bat` — канал закрыт, задачи
не берутся.

| файл | что делает |
|---|---|
| `start.bat` | открыть мост (первый запуск — заодно настройка) |
| `stop.bat` | остановить сессию |
| `status.bat` | состояние: токен, сессия, плагины, хвост лога |
| `update.bat` | обновить код |

Ничего не прописывается в автозагрузку, служб и сторожевых задач нет. Мост —
это окно: открыто окно — есть канал, закрыто — нет.

## Как это выглядит у ассистента

```sql
-- поставить задачу (из песочницы, через коннектор Supabase)
insert into relay_tasks (kind, title, steps) values
  ('probe', 'что за машина', '[{"action":"ps","code":"$env:COMPUTERNAME; $PSVersionTable.PSVersion"}]');

-- забрать результат
select status, result, error from relay_tasks order by created_at desc limit 1;
select action, status, ms, left(output, 400) from relay_steps
 where task_id = '<id>' order by id;
```

Подробности формата шагов — [`docs/usage.md`](docs/usage.md).

## Что где лежит

```
start.bat stop.bat status.bat update.bat   точки входа
bridge/bridge.ps1                          сам мост (ядро, ~1000 строк)
config/channel.json                        публичная часть канала (можно коммитить)
db/channel.sql                             схема канала: таблицы, функции, права
db/board-drop.sql                          очистка устаревшего слоя board_* (применено 2026-12-03)
plugins/                                   примеры плагинов (hello, echo)
tests/                                     задачи для сквозного прогона шагов
tools/shot.ps1                           снимок экрана (без сети)
tools/drive-put.ps1                      загрузка файла в Drive по URL сессии
tools/browser/agent.mjs                    видимый браузер по заказу: профиль, снимок, текст
tools/browser/install.ps1                  разовая установка node-зависимости и chromium
tools/check.py                             проверки репозитория без Windows
tools/win_smoke.ps1                        проверка на настоящей Windows
docs/                                      архитектура, формат шагов, плагины, безопасность
```

Состояние на ПК живёт **вне** репозитория: `%USERPROFILE%\relay\` (конфиг, токен,
логи, сессия). Удалить мост = удалить эту папку.

## Браузер

Иногда нужен видимый браузер с моим профилем на моём ПК: страница после входа,
снимок, текст. `tools/browser/agent.mjs` делает это одним прогоном и уходит:
постоянный профиль (`launchPersistentContext`), видимое окно, пауза между
переходами, никакой подмены UA и stealth — проверки не провоцируются, а не
обходятся. В ответ приходит одна строка JSON с путём, размером и sha256;
содержимое страницы остаётся в файле.

Правила и заказ — [`docs/browser.md`](docs/browser.md).

## Скриншоты

Ассистент не видит экран ПК — только файлы, попавшие в его песочницу. Поэтому
снимок идёт через Google Drive, откуда коннектор кладёт файл прямо в песочницу:

```
ассистент: сессия загрузки (одноразовый URL)
ПК:        tools\shot.ps1        -> снимок
ПК:        tools\drive-put.ps1   -> PUT в Drive
ассистент: download_file -> смотрю глазами
```

Постоянных ключей Google на ПК нет: ссылка одноразовая и живёт до недели.
Подробности — [`docs/shots.md`](docs/shots.md).

## Проверки

```bash
python tools/check.py     # без Windows: .ps1, .bat, .mjs, границы ядра, бюджет
```

Настоящая Windows проверяется в GitHub Actions на `windows-latest`, одним и тем
же скриптом дважды: Windows PowerShell 5.1 и PowerShell 7. `tools/win_smoke.ps1`
разбирает файлы настоящим `[Parser]::ParseFile`, зовёт функции ядра напрямую и
прогоняет `tests/smoke.json` (все шаги: ps, python, exec, file в utf8 и 1251,
download, оба вида плагинов) и `tests/smoke-fail.json` (ошибка шага обязана
остановить задачу) отдельными процессами.

Логи job-а на GitHub иногда недоступны, поэтому результат живёт в аннотациях
check-run — одной строкой, без раскопок:

```bash
gh api repos/<owner>/<repo>/check-runs/<id>/annotations --jq '.[] | .message'
```

## Документация

| файл | о чём |
|---|---|
| [`docs/architecture.md`](docs/architecture.md) | почему ядро такое маленькое, слои, границы |
| [`docs/usage.md`](docs/usage.md) | формат задач и все шаги, с примерами |
| [`docs/plugins.md`](docs/plugins.md) | как добавить свою возможность, не трогая ядро |
| [`docs/security.md`](docs/security.md) | модель доверия, токены, коды регистрации |
| [`docs/cleanup.md`](docs/cleanup.md) | что удалить на ПК от прошлого моста |
| [`docs/shots.md`](docs/shots.md) | снимки экрана: ПК → Drive → ассистент |
