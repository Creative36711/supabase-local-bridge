#Requires -Version 5.1
<#
    Пример скриптового плагина. Показывает контракт v1 целиком: работают ровно
    две функции, всё остальное плагин получает от моста как свои собственные
    функции (Reply, Get-PluginDir, Get-Settings, Write-Log, Get-Blob, Put-Blob).

    Плагин ничего не знает про транспорт: ни про Supabase, ни про git. Если ему
    нужен файл, он зовёт Get-Blob, если нужно отдать — Put-Blob.

    Такой каталог и есть единица расширения: чтобы добавить новую возможность,
    кладут каталог либо в plugins/ рабочей копии, либо в
    %USERPROFILE%\relay\plugins\ — из другого репозитория, не трогая ядро.
#>

function Get-RelayManifest {
    return @{
        api     = 1
        name    = 'Hello'
        actions = @('hello_ping', 'hello_blob')
    }
}

function Invoke-RelayStep {
    param($Step)

    switch ($Step.action) {
        'hello_ping' {
            $text = 'pong|host=' + $env:COMPUTERNAME
            $text += '|dir=' + (Get-PluginDir)
            $text += '|ps=' + $PSVersionTable.PSVersion.ToString()
            $text += '|time=' + (Get-Date).ToString('s')
            return (Reply 'ok' $text)
        }

        'hello_blob' {
            # проверка канала в обе стороны: прочитать блоб, отданный песочницей,
            # и вернуть его обратно в канал под другим именем
            $body = Get-Blob 'hello.txt'
            if (-not $body) { return (Reply 'error' 'в канале нет hello.txt') }
            $text = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($body))
            $bytes = [Text.Encoding]::UTF8.GetBytes('плагин прочитал: ' + $text)
            $ok = Put-Blob 'hello-answer.txt' ([Convert]::ToBase64String($bytes))
            if (-not $ok) { return (Reply 'error' 'Put-Blob не сработал') }
            return (Reply 'ok' ('прочитано: ' + $text))
        }

        default {
            return (Reply 'error' ('hello: неизвестное действие ' + $Step.action))
        }
    }
}
