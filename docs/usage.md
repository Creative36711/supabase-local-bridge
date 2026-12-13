# Формат задач и шагов

Задача — строка в `relay_tasks`. Мост забирает её (`relay_claim`), выполняет
шаги по порядку, пишет журнал (`relay_steps`) и закрывает задачу
(`relay_report`).

```json
{
  "kind": "probe",
  "title": "что за машина",
  "target_host": null,
  "continue_on_error": false,
  "steps": [
    { "action": "ps", "code": "$env:COMPUTERNAME" },
    { "action": "exec", "file": "git", "args": ["--version"] }
  ]
}
```

| поле | смысл |
|---|---|
| `kind` | свободная метка, ни на что не влияет |
| `title` | что показать в окне моста |
| `steps` | массив шагов, выполняются по порядку |
| `target_host` | имя ПК; `null` — любой, кто открыл окно |
| `continue_on_error` | `true` — не останавливаться на первой ошибке |

По умолчанию мост **останавливается на первой ошибке**: следующий шаг почти
всегда зависит от предыдущего.

## Общее для всех шагов

* `action` — имя шага (обязательно).
* Любой шаг возвращает `status` (`ok` / `error` / `rejected`) и `output` (текст,
  до 12 000 символов в результате и до 20 000 в журнале).
* Внутри `ps` доступны переменные: `$RelayHome` (профиль моста), `$RelayRoot`
  (рабочая копия), `$RelayVersion`, `$RelayHost`, `$RelayTask` (id задачи), и
  любые имена из `vars` шага.

## Шаги

### `ps` — код PowerShell

Выполняется в отдельном процессе PowerShell, поэтому `exit`, аварийное
завершение шага или его таймаут не убивают сам мост. У шага есть таймаут
(по умолчанию 300 секунд; задаётся полем `timeout`). Контекст моста передаётся
в виде переменных, а `vars` — как и прежде — создаёт дополнительные переменные.
Это немного медленнее запуска в том же процессе, зато ошибка команды не может
оборвать канал и оставить пользователя без моста. Это изоляция процесса, а не
песочница безопасности: код всё ещё выполняется от имени текущего пользователя
и может читать/изменять доступные ему файлы.

```json
{ "action": "ps", "code": "$env:COMPUTERNAME; Get-Location" }
{ "action": "ps", "vars": { "path": "C:\\Temp" }, "code": "Get-ChildItem $path | Measure-Object | Select -Expand Count" }
```

`exit` завершает только дочерний PowerShell. Таймаут или авария шага вернут
ошибку, но сам мост продолжит работу. Шаг `error`, если: исключение в коде;
`ErrorRecord` от PowerShell-команды (`Write-Error`, отсутствующий cmdlet);
ненулевой код возврата последней нативной команды. `stderr` нативной команды
при `exit 0` — это вывод, а не ошибка: пропускаются записи с FQID
`NativeCommandError*` (в PS5.1 первая строка stderr получает `NativeCommandError`,
последующие — `NativeCommandErrorMessage`; обе — вывод; так `git push` отдаёт
прогресс, а `git add` — CRLF-предупреждения в stderr). Если в шаге несколько
нативных команд и важен промежуточный код — проверяй `$LASTEXITCODE` в самом
коде.

### `python` — код или файл

```json
{ "action": "python", "code": "import sys; print(sys.version)" }
{ "action": "python", "file": "tools/hello.py", "args": ["--fast"], "timeout": 300 }
```

`file` относительный — считается от корня рабочей копии. `python` — имя
интерпретатора, если нужен другой (`"python": "C:\\Python311\\python.exe"`).
По умолчанию таймаут 300 с.

### `exec` — любая программа

```json
{ "action": "exec", "file": "notepad.exe", "args": ["C:\\Temp\\a.txt"] }
{ "action": "exec", "file": "cmd.exe", "args": ["/c", "dir"], "timeout": 30 }
{ "action": "exec", "file": "build.exe", "dir": "C:\\src\\app", "timeout": 600 }
```

* `args` — массив, каждый элемент квотируется отдельно.
* `repo` — путь к git-репозиторию; подставляется как `-C <repo>` перед `args`.
  Без него любая команда git начиналась с `-C "C:/путь"`, и кавычки внутри
  JSON-шага приходилось экранировать руками — источник ошибок `22P02`.
* `dir` — каталог, в котором искать `file`, если он задан именем.
* `workdir` — рабочий каталог процесса.
* `env` — дополнительные переменные окружения.
* `timeout` — секунды, по умолчанию 120; по истечении процесс убивается.

Ненулевой код возврата делает шаг `error`.

Использовать `repo` вместо ручного `-C`:

```json
{ "action": "exec", "file": "git", "repo": "C:/projects/gothic-ai-sandbox",
  "args": ["status", "--short"] }
```

### Что происходит с процессами, которые остались от шагов

После последнего шага задачи мост гасит процессы, которые запустила **сама
задача** (например `play.bat` с игрой), и только потом отчитывается. Иначе
задача висит `claimed`, пока жив ребёнок, и очередь считает ПК занятым.

Свой собственный процесс и его предков мост не трогает никогда. Живой случай
2026-12-13: шаг теста вызывал `taskkill /IM cmd.exe` — под этот фильтр попал
агент моста, ПК ушёл в `offline`, и задачи перестали выдаваться
(`no available computer`). Если процесс должен пережить задачу (сервер,
игра, которую человек оставил открытой) — запускайте его отдельно, не
из шага, или выносите в плагин.

### `download` — скачать файл по URL

```json
{ "action": "download", "url": "https://example.com/big.zip", "path": "C:\\Temp\\big.zip" }
```

Для больших файлов это дешевле, чем гонять их через канал.

### `file` — записать файл на ПК

Из текста шага:

```json
{ "action": "file", "path": "C:\\Temp\\a.ps1", "content": "Write-Host 'hi'", "encoding": "utf8" }
```

Из канала (файл заранее положен в `relay_blobs`):

```json
{ "action": "file", "name": "hello.txt", "path": "C:\\Temp\\hello.txt" }
```

`encoding: "1251"` — записать в windows-1251 (нужно для старых игр и INI).

### `pull` — отдать файл с ПК в канал

```json
{ "action": "pull", "path": "C:\\Temp\\report.txt", "as": "report.txt" }
```

Файл попадает в `relay_uploads` (base64). Предел — 6 МБ.

### `update` — обновить код моста

```json
{ "action": "update" }
```

`git pull`, если есть `.git`, иначе архив ветки `main`. Текущая сессия
доигрывает на старом коде; новая версия — после перезапуска `start.bat`.

### Действия плагинов

Любое действие, которого нет в списке выше, ищется у плагинов:

```json
{ "action": "hello_ping" }
```

Если его не объявил ни один плагин — шаг вернёт `error` с перечнем.

## Как это делать из песочницы

```sql
-- 1. положить файл для шага file
insert into relay_blobs (name, body) values ('hello.txt', 'aGVsbG8=')
on conflict (name) do update set body = excluded.body, updated_at = now();

-- 2. поставить задачу
insert into relay_tasks (kind, title, steps) values
  ('hello', 'проверка канала',
   '[{"action":"hello_ping"},{"action":"hello_blob"}]'::jsonb)
returning id;

-- 3. следить за ходом, не дожидаясь конца
select action, status, ms, left(output, 300) from relay_steps
 where task_id = '<id>' order by id;

-- 4. итог
select status, error, result -> 'steps' from relay_tasks where id = '<id>';

-- 5. забрать файл, отданный шагом pull
select name, body from relay_uploads order by id desc limit 5;
```

Для обнаружения и выбора нескольких ПК см. [computers.md](computers.md).
Новая установка должна быть подтверждена агентом.

Проверить, открыто ли окно прямо сейчас:

```sql
select hostname, state, connected, available, last_seen from relay_computers;
```

`online = false` или `last_seen` старше 90 секунд — задачи этому ПК не выдаются,
даже если они в очереди.

## Что вернётся в `result`

```json
{
  "host": "DESKTOP-XXXX",
  "agent": "0.1.0",
  "started": "2026-12-01T12:00:00.0000000Z",
  "status": "ok",
  "steps": [
    { "action": "ps", "status": "ok", "output": "DESKTOP-XXXX", "ms": 12 }
  ],
  "finished": "2026-12-01T12:00:00.4000000Z"
}
```
