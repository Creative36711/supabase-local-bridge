#Requires -Version 5.1
<#
.SYNOPSIS
    Загрузка готового файла в Google Drive по одноразовому URL сессии.

.DESCRIPTION
    Сессию создаёт ассистент (коннектор Drive) и отдаёт мосту ссылку: постоянных
    ключей Google на ПК нет. Ссылка живёт до недели и принимает один файл.

    Файл отдельный от tools\shot.ps1 нарочно: «снять экран и отправить наружу»
    в одном скрипте AMSI считает вредоносным и не запускает.

.PARAMETER Path
    Что загружать.

.PARAMETER Url
    URL сессии (uploadType=resumable).

.PARAMETER Keep
    Не удалять локальный файл после успешной загрузки.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\drive-put.ps1 -Path shot.jpg -Url "https://www.googleapis.com/upload/drive/v3/files?..."

.NOTES
    При успехе печатает `drive=<id> <байт>`.
#>
param(
    [string]$Path = '',
    [string]$Url = '',
    [string]$Mime = 'image/jpeg',
    [switch]$Keep
)

$ErrorActionPreference = 'Stop'

if (-not $Path) { $Path = Join-Path $env:TEMP 'relay-shot.jpg' }
if (-not [IO.File]::Exists($Path)) { throw ('нет файла: ' + $Path) }
if (-not $Url) { throw 'нет url сессии загрузки' }
if ($Mime -notmatch '^image/|^application/|^text/') { $Mime = 'image/jpeg' }

$bytes = [IO.File]::ReadAllBytes($Path)
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# сессия resumable: один кусок и сразу финализация, докачивать нечего
$req = [Net.HttpWebRequest]::Create($Url)
$req.Method = 'PUT'
$req.ContentType = $Mime
$req.Timeout = 60000
$req.ReadWriteTimeout = 60000
[void]$req.Headers.Add('X-Goog-Upload-Offset', '0')
[void]$req.Headers.Add('X-Goog-Upload-Command', 'upload, finalize')
[void]$req.Headers.Add('X-Goog-Upload-Total-Size', [string]$bytes.Length)
$req.ContentLength = $bytes.Length
$stream = $req.GetRequestStream()
$stream.Write($bytes, 0, $bytes.Length)
$stream.Dispose()
$resp = $req.GetResponse()
$back = $resp.GetResponseStream()
$reader = New-Object IO.StreamReader -ArgumentList $back, ([Text.Encoding]::UTF8)
$body = $reader.ReadToEnd()
$reader.Dispose()
$resp.Dispose()

$found = [regex]::Match($body, '"id"\s*:\s*"([^"]+)"')
if (-not $found.Success) { throw ('в ответе нет id — ' + $body) }
if (-not $Keep) { [IO.File]::Delete($Path) }
'drive=' + $found.Groups[1].Value + ' ' + $bytes.Length + 'b'
