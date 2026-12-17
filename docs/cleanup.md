# Что удалить на ПК от прошлого моста

Прошлый мост (`bfme-mod`) оставил на компьютере несколько каталогов и одну
задачу планировщика, которая поднимала его сама. Задача планировщика снимается
автоматически при первом `start.bat` нового моста (и ещё раз — `stop.bat`), а
каталоги надо удалить руками, они больше не нужны.

Ничего из этого не используется новым мостом: у него своя папка
`%USERPROFILE%\relay`.

## 1. Каталоги

| путь | что это | удалять |
|---|---|---|
| `%USERPROFILE%\desktop-bridge\` | профиль старого моста: `config.json` (в нём лежал токен GitHub), `channel.token`, `session.json`, `logs\` | да |
| `%USERPROFILE%\bfme-agent\` | профиль ещё более ранней версии | да, если есть |
| `%USERPROFILE%\bfme-mod\` | рабочая копия старого репозитория (если ставили через `install.bat`) | да |
| `C:\Projects\bfme-mod\` | то же, если клонировали туда | да |
| `<старый репозиторий>\_agent-backup\` | резервные копии прошлых запусков | да |

Удалять целиком, папками:

```powershell
Remove-Item "$env:USERPROFILE\desktop-bridge" -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item "$env:USERPROFILE\bfme-agent"    -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item "$env:USERPROFILE\bfme-mod"      -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item "C:\Projects\bfme-mod"           -Recurse -Force -ErrorAction SilentlyContinue
```

Если PowerShell ругается «отказано в доступе» — каталог когда-то создали от
администратора. Тогда из окна администратора:

```powershell
takeown /F "$env:USERPROFILE\desktop-bridge" /R /D Y
icacls  "$env:USERPROFILE\desktop-bridge" /grant "$($env:USERNAME):(OI)(CI)F" /T
Remove-Item "$env:USERPROFILE\desktop-bridge" -Recurse -Force
```

## 2. Задача планировщика

Снимается сама, но проверить стоит:

```powershell
schtasks /query /tn "desktop-bridge-watchdog"
schtasks /query /tn "BFME map bridge agent"
schtasks /query /tn "BFME map bridge agent watchdog"
```

Если что-то нашлось:

```powershell
schtasks /delete /tn "desktop-bridge-watchdog" /f
schtasks /delete /tn "BFME map bridge agent" /f
schtasks /delete /tn "BFME map bridge agent watchdog" /f
```

## 3. Серверная часть

Для нового проекта `personal` пользователь применяет `db/channel.sql`.
Старые таблицы и ключи из прежних установок не относятся к новой конфигурации.
У каждого пользователя свой проект и свой publishable key; ключ хранится только
в `%USERPROFILE%\\relay\\config.json` и не должен попадать в репозиторий.
Не удаляйте таблицы или ключи в Supabase без проверки, к какому именно проекту
и установке они относятся.

## 4. Канал в Supabase тоже копится

На ПК уборка заканчивается, но у задачи есть вторая половина — база и Drive:
`relay_uploads` хранит каждый отданный файл, `relay_steps` — строки прогресса,
`relay_tasks` — результаты. Политика и готовый файл: `db/cleanup.sql`, описание —
раздел «Уборка» в [`files.md`](files.md).

## 5. Что должно остаться

После уборки на ПК от моста есть только:

```
%USERPROFILE%\relay\            конфиг, токен канала, логи, session.json
<папка с этим репозиторием>     код моста
```

Удалить мост полностью — значит удалить эти две папки и снять задачу
планировщика (если она осталась от старой версии). Больше ничего не
прописывается: ни автозагрузка, ни службы, ни переменные среды.
