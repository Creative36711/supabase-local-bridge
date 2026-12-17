#Requires -Version 5.1
<#
    Плагин projects: git-инструмент для проектов, которые собираются и
    запускаются на этом ПК.

    Зачем он нужен. Агент пишет код в песочнице, пушит в GitHub, гоняет
    Actions — но запустить результат у себя не может: Docker Desktop в песочнице
    не живёт. Значит код должен приехать сюда, и приехать ровно тем коммитом,
    который смержен.

    Что делает плагин:
      project_register  запомнить проект (репозиторий, папка, ветка)
      project_sync      привести рабочую копию к нужному коммиту, включая удаления
      project_status    где сейчас копия: HEAD, ветка, есть ли локальные правки
      project_list      что вообще заведено на этом ПК
      project_forget    убрать из реестра (папку не удаляет — это отдельное решение)

    Чего он не делает нарочно: не собирает и не запускает. `docker compose up`
    — это обычный шаг exec, у которого уже есть таймаут, задания, логи и отмена.
    Долгая сборка не должна прятаться внутри плагина, где таймаутов нет.

    Анонимность. Репозиторий публичный, токенов нет: git зовётся с выключенным
    credential helper и без терминального запроса, поэтому «анонимно» — это
    свойство кода, а не пожелание. Если в системе сохранены чьи-то креды, git их
    не увидит и не отправит.

    Контракт v1: снаружи видны только Get-RelayManifest и Invoke-RelayStep,
    всё остальное — внутренние помощники.
#>

function Get-RelayManifest {
    return @{
        api     = 1
        name    = 'Projects'
        actions = @('project_register', 'project_sync', 'project_status', 'project_list', 'project_forget')
    }
}

# ------------------------------------------------------------------ реестр ---
function Get-ProjectsFile {
    <# Реестр живёт в профиле, вне рабочей копии моста: обновление моста его не
       касается, а удаление ~/.relay уносит и его — это ожидаемо. #>
    $custom = $env:RELAY_PROJECTS_FILE
    if ($custom) { return $custom }
    return (Join-Path (Join-Path $env:USERPROFILE 'relay') 'projects.json')
}

function ConvertTo-ProjectEntry {
    <# PSCustomObject из JSON нельзя дополнять новыми полями, поэтому наружу
       отдаём хэштейбл известной формы: список полей — часть формата реестра. #>
    param($Source)
    $entry = @{ repo = ''; dir = ''; branch = 'main'; runtime = ''; ref = ''; head = ''; synced_at = ''; keep = @() }
    if (-not $Source) { return $entry }
    foreach ($name in @('repo', 'dir', 'branch', 'runtime', 'ref', 'head', 'synced_at')) {
        $value = $Source.$name
        if ($null -ne $value) { $entry[$name] = [string]$value }
    }
    if (-not $entry.branch) { $entry.branch = 'main' }
    $keep = @()
    foreach ($item in @($Source.keep)) { if ($item) { $keep += [string]$item } }
    $entry['keep'] = $keep
    return $entry
}

function Read-Projects {
    $store = @{projects = @{} }
    $file = Get-ProjectsFile
    try {
        if (-not [IO.File]::Exists($file)) { return $store }
        $doc = ([IO.File]::ReadAllText($file, [Text.Encoding]::UTF8) | ConvertFrom-Json)
        if (-not $doc -or -not $doc.projects) { return $store }
        foreach ($prop in $doc.projects.PSObject.Properties) {
            $store.projects[$prop.Name] = ConvertTo-ProjectEntry $prop.Value
        }
    } catch { }
    return $store
}

function Save-Projects {
    param($Store)
    $file = Get-ProjectsFile
    $dir = Split-Path $file -Parent
    if ($dir -and -not [IO.Directory]::Exists($dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $ordered = [ordered]@{}
    foreach ($name in @($Store.projects.Keys | Sort-Object)) { $ordered[$name] = $Store.projects[$name] }
    $doc = [pscustomobject]@{ version = 1; projects = $ordered }
    $text = ($doc | ConvertTo-Json -Depth 8)
    [IO.File]::WriteAllText($file, $text, (New-Object Text.UTF8Encoding($false)))
}

function Test-InsideDir {
    <# Лежит ли каталог внутри другого: сравнение по границе '\' и без учёта
       регистра, иначе C:\work\app2 «внутри» C:\work\app. #>
    param([string]$Path, [string]$Parent)
    if (-not $Parent) { return $false }
    $p = ([IO.Path]::GetFullPath($Parent).TrimEnd('\') + '\').ToLowerInvariant()
    return ($Path.StartsWith($p))
}

function Test-ProjectName {
    param($Value)
    return ([string]$Value -match '^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$')
}

# --------------------------------------------------------------------- git ---
function Invoke-GitTool {
    <# Один вызов git. Три вещи, без которых «анонимно» и «предсказуемо» —
       только слова:

       * credential.helper= и GIT_TERMINAL_PROMPT=0 — git не берёт сохранённые
         креды и не ждёт ввода (иначе запрос уйдёт от чужого имени или зависнет);
       * core.autocrlf=false — Windows не переписывает концы строк, и git status
         не врёт про «изменённые» файлы сразу после клона;
       * http.lowSpeedTime=30 — зависшая передача обрывается сама, а не висит
         до закрытия окна.

       stderr читается как текст: под $ErrorActionPreference=Stop PowerShell 5.1
       превращает прогресс git в исключение. #>
    param([string[]]$GitArgs, [string]$WorkDir = '')
    $git = Get-Command git -ErrorAction SilentlyContinue
    if (-not $git) { return @{ ok = $false; code = -1; text = 'git не установлен на этом ПК' } }
    $savedPrompt = $env:GIT_TERMINAL_PROMPT
    $savedEap = $ErrorActionPreference
    $env:GIT_TERMINAL_PROMPT = '0'
    $ErrorActionPreference = 'Continue'
    $lines = @()
    $code = -1
    try {
        $common = @('-c', 'credential.helper=', '-c', 'core.autocrlf=false', '-c', 'core.longpaths=true',
                    '-c', 'http.lowSpeedLimit=1000', '-c', 'http.lowSpeedTime=30',
                    '-c', 'advice.detachedHead=false')
        if ($WorkDir) { $common += @('-C', $WorkDir) }
        $full = $common + @($GitArgs)
        $lines = @(& $git.Source @full 2>&1 | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
    } catch {
        $lines = @([string]$_.Exception.Message)
        $code = -1
    } finally {
        $ErrorActionPreference = $savedEap
        if ($null -eq $savedPrompt) { Remove-Item Env:GIT_TERMINAL_PROMPT -ErrorAction SilentlyContinue }
        else { $env:GIT_TERMINAL_PROMPT = $savedPrompt }
    }
    return @{ ok = ($code -eq 0); code = $code; text = (($lines -join "`n").Trim()) }
}

function Get-ProjectHead {
    param([string]$Dir)
    $result = Invoke-GitTool -WorkDir $Dir -GitArgs @('rev-parse', 'HEAD')
    if (-not $result.ok) { return '' }
    return ($result.text -split "`n")[0].Trim()
}

function Get-ProjectDirty {
    param([string]$Dir)
    $result = Invoke-GitTool -WorkDir $Dir -GitArgs @('status', '--porcelain')
    if (-not $result.ok) { return @{ failed = $true; text = $result.text; files = @() } }
    $files = @()
    if ($result.text) {
        foreach ($line in @($result.text -split "`n")) {
            $one = $line.Trim()
            if ($one) { $files += $one }
        }
    }
    return @{ failed = $false; text = $result.text; files = $files }
}

# --------------------------------------------------------------------- sync ---
function Sync-Project {
    <# Привести рабочую копию к ref: клон при первом обращении, дальше fetch +
       reset + clean. Именно clean делает то, ради чего всё затевалось: файл,
       удалённый в репозитории, исчезает и на ПК.

       Дефолт — ветка проекта. Любой другой ref (ветка, тег, pull/N/head, полный
       SHA) даёт detached HEAD: так локальная main не начинает врать про то, чего
       в ней нет. #>
    param($Entry, [string]$Ref = '', [switch]$Force)
    $dir = [string]$Entry.dir
    if (-not $dir) { return @{ ok = $false; text = 'у проекта не задан каталог' } }
    $repo = [string]$Entry.repo
    if (-not $repo) { return @{ ok = $false; text = 'у проекта не задан репозиторий' } }
    $branch = [string]$Entry.branch
    if (-not $branch) { $branch = 'main' }
    # дефолт — ветка проекта, а не последний ref: иначе однажды взятый
    # pull/19/head молча превращает следующий «синхронизируй main» в detached
    # HEAD на старом коммите. ref в реестре — запись о том, что применено.
    $want = $Ref
    if (-not $want) { $want = $branch }
    $note = ''

    if (-not [IO.Directory]::Exists((Join-Path $dir '.git'))) {
        if ([IO.Directory]::Exists($dir)) {
            $items = @(Get-ChildItem -Path $dir -Force -ErrorAction SilentlyContinue)
            if ($items.Count -gt 0 -and -not $Force) {
                return @{ ok = $false; text = ('каталог уже занят и это не git-копия: ' + $dir) }
            }
        }
        $parent = Split-Path $dir -Parent
        if ($parent -and -not [IO.Directory]::Exists($parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        $clone = Invoke-GitTool -GitArgs @('clone', '--depth', '1', '--branch', $branch, $repo, $dir)
        if (-not $clone.ok) { return @{ ok = $false; text = ('clone: ' + $clone.text) } }
        $note = 'клонировано'
    } else {
        $dirty = Get-ProjectDirty -Dir $dir
        if ($dirty.failed) { return @{ ok = $false; text = ('status: ' + $dirty.text) } }
        if (@($dirty.files).Count -gt 0 -and -not $Force) {
            $head = Get-ProjectHead -Dir $dir
            return @{ ok = $true; dirty = $true; head = $head; files = @($dirty.files);
                      ref = $want; branch = $branch; detached = ($want -ne $branch);
                      text = 'в рабочей копии есть правки: обновление не выполнено' }
        }
        $fetch = Invoke-GitTool -WorkDir $dir -GitArgs @('fetch', '--depth', '1', 'origin', $want)
        if (-not $fetch.ok) {
            return @{ ok = $false; text = ('fetch ' + $want + ': ' + $fetch.text +
                    ' | для несмерженного коммита укажи ref вида pull/19/head или имя ветки') }
        }
        if ($want -eq $branch) {
            $checkout = Invoke-GitTool -WorkDir $dir -GitArgs @('checkout', '-f', '-B', $branch, 'FETCH_HEAD')
        } else {
            $checkout = Invoke-GitTool -WorkDir $dir -GitArgs @('checkout', '-f', '--detach', 'FETCH_HEAD')
        }
        if (-not $checkout.ok) { return @{ ok = $false; text = ('checkout: ' + $checkout.text) } }
        $cleanArgs = @('clean', '-fd')
        foreach ($pattern in @($Entry.keep)) {
            if ($pattern) { $cleanArgs += @('-e', [string]$pattern) }
        }
        $clean = Invoke-GitTool -WorkDir $dir -GitArgs $cleanArgs
        if (-not $clean.ok) { return @{ ok = $false; text = ('clean: ' + $clean.text) } }
    }

    $head = Get-ProjectHead -Dir $dir
    if (-not $head) { return @{ ok = $false; text = ('не удалось прочитать HEAD в ' + $dir) } }
    $detached = ($want -ne $branch)
    return @{ ok = $true; dirty = $false; head = $head; ref = $want; branch = $branch;
              detached = $detached; files = @(); note = $note }
}

# ---------------------------------------------------------------- действия ---
function Invoke-RelayStep {
    param($Step)

    switch ($Step.action) {
        'project_register' {
            $name = [string]$Step.name
            if (-not (Test-ProjectName $name)) {
                return (Reply 'error' 'name: латиница, цифры, точка, дефис, подчёркивание (до 40 символов)')
            }
            $repo = ([string]$Step.repo).Trim()
            if ($repo -notmatch '^https://') {
                if ($repo -match '^file://') { }
                else {
                    return (Reply 'error' 'repo: нужен публичный https:// адрес — анонимное скачивание работает только так; ssh требует ключ на ПК')
                }
            }
            $dir = ([string]$Step.dir).Trim()
            if (-not $dir) { return (Reply 'error' 'dir: нужен полный путь к папке проекта') }
            if (-not [IO.Path]::IsPathRooted($dir)) { return (Reply 'error' 'dir: нужен полный путь, а не относительный') }
            # «C:\work\app2» не должен считаться лежащим внутри «C:\work\app», и
            # регистр букв диска на Windows не должен ломать проверку
            $dir = [IO.Path]::GetFullPath($dir)
            # проект не должен попасть ни в каталог плагина, ни в профиль моста:
            # первое обновляется, второе — конфиг, токен и логи, а не код
            $flat = ($dir.TrimEnd('\') + '\').ToLowerInvariant()
            if (Test-InsideDir $flat (Get-PluginDir)) {
                return (Reply 'error' 'dir: папка проекта не должна лежать внутри плагина')
            }
            if (Test-InsideDir $flat (Join-Path $env:USERPROFILE 'relay')) {
                return (Reply 'error' 'dir: папка проекта не должна лежать в профиле моста (~\relay)')
            }
            $branch = [string]$Step.branch
            if (-not $branch) { $branch = 'main' }
            $keep = @()
            foreach ($item in @($Step.keep)) { if ($item) { $keep += [string]$item } }

            $store = Read-Projects
            $entry = ConvertTo-ProjectEntry $null
            if ($store.projects.ContainsKey($name)) { $entry = $store.projects[$name] }
            $entry['repo'] = $repo
            $entry['dir'] = $dir
            $entry['branch'] = $branch
            if ($Step.runtime) { $entry['runtime'] = [string]$Step.runtime }
            if (@($keep).Count -gt 0) { $entry['keep'] = $keep }
            if ($Step.ref) { $entry['ref'] = [string]$Step.ref }
            $store.projects[$name] = $entry
            Save-Projects -Store $store
            return (Reply 'ok' ('проект ' + $name + ': ' + $dir + ' <- ' + $repo + ' (' + $branch + ')') @{
                name = $name; dir = $dir; repo = $repo; branch = $branch; keep = @($entry.keep)
            })
        }

        'project_sync' {
            $name = [string]$Step.name
            $store = Read-Projects
            if (-not $name) { return (Reply 'error' 'name: не указан проект (см. project_list)') }
            if (-not $store.projects.ContainsKey($name)) {
                return (Reply 'error' ('неизвестный проект: ' + $name + ' — сначала project_register'))
            }
            $entry = $store.projects[$name]
            $force = $false
            if ($Step.force) { $force = $true }
            $result = Sync-Project -Entry $entry -Ref ([string]$Step.ref) -Force:$force
            if (-not $result.ok) { return (Reply 'error' ('project_sync ' + $name + ': ' + $result.text)) }
            $entry['head'] = [string]$result.head
            $entry['ref'] = [string]$result.ref
            $entry['synced_at'] = [DateTime]::UtcNow.ToString('o')
            $store.projects[$name] = $entry
            Save-Projects -Store $store
            $extra = @{
                name = $name; dir = [string]$entry.dir; head = [string]$result.head
                ref = [string]$result.ref; branch = [string]$result.branch
                detached = [bool]$result.detached; dirty = [bool]$result.dirty
            }
            if ($result.dirty) {
                $extra['files'] = @($result.files)
                return (Reply 'ok' ('project_sync ' + $name + ': ' + $result.text) $extra)
            }
            $short = [string]$result.head
            if ($short.Length -gt 12) { $short = $short.Substring(0, 12) }
            $text = $name + ' -> ' + $short + ' (' + [string]$result.ref + ')'
            if ($result.note) { $text = $text + ', ' + $result.note }
            return (Reply 'ok' $text $extra)
        }

        'project_status' {
            $name = [string]$Step.name
            $store = Read-Projects
            if (-not $name) { return (Reply 'error' 'name: не указан проект (см. project_list)') }
            if (-not $store.projects.ContainsKey($name)) {
                return (Reply 'error' ('неизвестный проект: ' + $name))
            }
            $entry = $store.projects[$name]
            $dir = [string]$entry.dir
            $exists = ($dir -and [IO.Directory]::Exists((Join-Path $dir '.git')))
            $head = ''
            $dirty = @()
            $current = ''
            if ($exists) {
                $head = Get-ProjectHead -Dir $dir
                $state = Get-ProjectDirty -Dir $dir
                if (-not $state.failed) { $dirty = @($state.files) }
                $refResult = Invoke-GitTool -WorkDir $dir -GitArgs @('rev-parse', '--abbrev-ref', 'HEAD')
                if ($refResult.ok) { $current = ($refResult.text -split "`n")[0].Trim() }
            }
            $extra = @{
                name = $name; dir = $dir; repo = [string]$entry.repo; exists = [bool]$exists
                head = $head; current = $current; dirty = (@($dirty).Count -gt 0)
                files = @($dirty); expected_ref = [string]$entry.ref; synced_at = [string]$entry.synced_at
            }
            if (-not $exists) {
                return (Reply 'ok' ('проект ' + $name + ' ещё не выложен на этот ПК: ' + $dir) $extra)
            }
            $short = $head
            if ($short.Length -gt 12) { $short = $short.Substring(0, 12) }
            $text = $name + ': ' + $short + ' на ' + $current
            if (@($dirty).Count -gt 0) { $text = $text + ', правок ' + @($dirty).Count }
            $text = $text + ' (' + $dir + ')'
            return (Reply 'ok' $text $extra)
        }

        'project_list' {
            $store = Read-Projects
            $names = @($store.projects.Keys | Sort-Object)
            if ($names.Count -eq 0) { return (Reply 'ok' 'проектов нет: добавь project_register' @{ projects = @() }) }
            $items = @()
            $lines = @()
            foreach ($name in $names) {
                $entry = $store.projects[$name]
                $dir = [string]$entry.dir
                $exists = ($dir -and [IO.Directory]::Exists((Join-Path $dir '.git')))
                $head = ''
                $dirty = $false
                if ($exists) {
                    $head = Get-ProjectHead -Dir $dir
                    $state = Get-ProjectDirty -Dir $dir
                    if (-not $state.failed) { $dirty = (@($state.files).Count -gt 0) }
                }
                $short = $head
                if ($short.Length -gt 12) { $short = $short.Substring(0, 12) }
                $items += @{ name = $name; dir = $dir; head = $short; exists = [bool]$exists; dirty = $dirty }
                $mark = ' '
                if ($dirty) { $mark = '!' }
                $shown = 'нет копии'
                if ($exists) { $shown = $short }
                $lines += ($mark + ' ' + $name + ': ' + $shown + ' (' + $dir + ')')
            }
            return (Reply 'ok' (($lines -join "`n")) @{ projects = @($items); count = $names.Count })
        }

        'project_forget' {
            $name = [string]$Step.name
            $store = Read-Projects
            if (-not $name -or -not $store.projects.ContainsKey($name)) {
                return (Reply 'error' ('неизвестный проект: ' + $name))
            }
            $dir = [string]$store.projects[$name].dir
            $store.projects.Remove($name)
            Save-Projects -Store $store
            return (Reply 'ok' ('проект ' + $name + ' убран из реестра; папка не тронута: ' + $dir) @{ dir = $dir })
        }

        default {
            return (Reply 'error' ('projects: неизвестное действие ' + $Step.action))
        }
    }
}
