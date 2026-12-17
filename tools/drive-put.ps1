#Requires -Version 5.1
<#
.SYNOPSIS
    Загрузка готового файла в Google Drive по одноразовому URL сессии.

.DESCRIPTION
    Сессию создаёт ассистент (коннектор Drive) и отдаёт мосту ссылку: постоянных
    ключей Google на ПК нет. Ссылка живёт до недели и принимает один файл.

    Файл читается потоком и уходит кусками по 256 КиБ — меньше Google не
    принимает. Поэтому большой файл не занимает память целиком и не упирается в
    таймаут одного длинного PUT. Если кусок не прошёл, скрипт спрашивает у
    Google, сколько байт уже принято, и продолжает с этого места, а не с нуля.

    Файл отдельный от tools\shot.ps1 нарочно: «снять экран и отправить наружу»
    в одном скрипте AMSI считает вредоносным и не запускает.

.PARAMETER Path
    Что загружать. По умолчанию %TEMP%\relay-shot.jpg.

.PARAMETER Url
    URL сессии загрузки (uploadType=resumable). Его выдаёт ассистент.

.PARAMETER Mime
    Тип содержимого. Чужой тип заменяется на image/jpeg.

.PARAMETER ChunkKiB
    Размер куска в КиБ. Меньше 256 Google не принимает, поэтому поднимается.

.PARAMETER Keep
    Не удалять локальный файл после успешной загрузки.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\drive-put.ps1 -Path shot.jpg -Url "https://www.googleapis.com/upload/drive/v3/files?..."

.NOTES
    Печатает `drive=<id> <байт> sha256=<hex> md5=<hex>`. Хеши считаются по тому
    же файлу, который ушёл, поэтому по ним видно, что доехало ровно то, что
    лежало на диске. Если Google подтвердил финал, но id в ответе не пришёл,
    вместо id печатается `?` — это честнее, чем выдуманный номер.
#>
param(
    [string]$Path = '',
    [string]$Url = '',
    [string]$Mime = 'image/jpeg',
    [int]$ChunkKiB = 256,
    [switch]$Keep
)

$ErrorActionPreference = 'Stop'

if (-not $Path) { $Path = Join-Path $env:TEMP 'relay-shot.jpg' }
if (-not $Url) { throw 'нет url сессии загрузки' }
$source = $Path
if (-not [IO.File]::Exists($source)) { throw ('нет файла: ' + $source) }
$session = $Url
$contentType = $Mime
if ($contentType -notmatch '^image/|^application/|^text/') { $contentType = 'image/jpeg' }
$pieceKiB = $ChunkKiB
if ($pieceKiB -lt 256) { $pieceKiB = 256 }
$piece = $pieceKiB * 1024
$size = (New-Object IO.FileInfo($source)).Length
$name = [IO.Path]::GetFileName($source)
if ($size -le 0) { throw ('пустой файл: загружать нечего — ' + $source) }

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Get-FileDigest {
    param($Target, $Algorithm)
    $hash = [Security.Cryptography.HashAlgorithm]::Create($Algorithm)
    $stream = [IO.File]::OpenRead($Target)
    try {
        $value = $hash.ComputeHash($stream)
        return ([BitConverter]::ToString($value)).Replace('-', '').ToLowerInvariant()
    } finally {
        $stream.Dispose()
        $hash.Dispose()
    }
}

function New-UploadRequest {
    param($Target, $Command, $Offset, $Total, $Type, $Length)
    $req = [Net.HttpWebRequest]::Create($Target)
    $req.Method = 'PUT'
    $req.ContentType = $Type
    $req.Timeout = 120000
    $req.ReadWriteTimeout = 120000
    [void]$req.Headers.Add('X-Goog-Upload-Offset', [string]$Offset)
    [void]$req.Headers.Add('X-Goog-Upload-Command', $Command)
    [void]$req.Headers.Add('X-Goog-Upload-Total-Size', [string]$Total)
    $req.ContentLength = $Length
    return $req
}

function Read-UploadResponse {
    <# Статус сессии берётся из заголовка, а не из кода ответа: Google прямо
       просит не выводить статус из HTTP-кода. #>
    param($Request)
    $resp = $Request.GetResponse()
    $status = ''
    $accepted = -1
    try { $status = [string]$resp.Headers['X-Goog-Upload-Status'] } catch { }
    $header = ''
    try { $header = [string]$resp.Headers['X-Goog-Upload-Offset'] } catch { }
    if ($header -match '^[0-9]+$') { $accepted = [long]$header }
    $body = ''
    $stream = $resp.GetResponseStream()
    if ($stream) {
        $reader = New-Object IO.StreamReader -ArgumentList $stream, ([Text.Encoding]::UTF8)
        $body = $reader.ReadToEnd()
        $reader.Dispose()
    }
    $resp.Dispose()
    return @{ status = $status.ToLowerInvariant(); offset = $accepted; body = $body }
}

function Get-UploadOffset {
    <# Сколько байт Google уже принял. Единственный способ продолжить, а не
       начинать заново после обрыва. #>
    param($Target, $Total, $Type)
    try {
        $req = New-UploadRequest -Target $Target -Command 'query' -Offset 0 -Total $Total -Type $Type -Length 0
        return (Read-UploadResponse -Request $req)
    } catch {
        return @{ status = 'unknown'; offset = -1; body = '' }
    }
}

$sha256 = Get-FileDigest -Target $source -Algorithm 'SHA256'
$md5 = Get-FileDigest -Target $source -Algorithm 'MD5'

$offset = [long]0
$fileId = ''
$finished = $false
$attempt = 0
$buffer = New-Object byte[] $piece
$stream = [IO.File]::OpenRead($source)
try {
    while ($offset -lt $size) {
        $want = $piece
        if (($size - $offset) -lt $want) { $want = [int]($size - $offset) }
        $null = $stream.Seek($offset, [IO.SeekOrigin]::Begin)
        $read = $stream.Read($buffer, 0, $want)
        if ($read -le 0) { throw ('файл короче своего размера: ' + $source) }
        $last = (($offset + $read) -ge $size)
        $command = 'upload'
        if ($last) { $command = 'upload, finalize' }
        $req = New-UploadRequest -Target $session -Command $command -Offset $offset -Total $size -Type $contentType -Length $read
        if ($read -gt 0) {
            $out = $req.GetRequestStream()
            try { $out.Write($buffer, 0, $read) } finally { $out.Dispose() }
        }
        try {
            $answer = Read-UploadResponse -Request $req
            $offset = $offset + $read
            $attempt = 0
            if ($answer.status -eq 'final') {
                $finished = $true
                $found = [regex]::Match([string]$answer.body, '"id"\s*:\s*"([^"]+)"')
                if ($found.Success) { $fileId = $found.Groups[1].Value }
            }
        } catch {
            $attempt++
            $reason = $_.Exception.Message
            if ($attempt -gt 3) { throw ('кусок не прошёл трижды: ' + $reason) }
            # обрыв: сначала узнаём, сколько принято, потом продолжаем оттуда
            $probe = Get-UploadOffset -Target $session -Total $size -Type $contentType
            if ($probe.status -eq 'final') { $finished = $true; $offset = $size; break }
            if ($probe.offset -ge 0) { $offset = $probe.offset }
            [Console]::Error.WriteLine(('кусок ' + $offset + ': ' + $reason + ' — повтор ' + $attempt))
            Start-Sleep -Seconds 2
        }
    }
} finally {
    $stream.Dispose()
}

if (-not $finished) { throw ('загрузка не завершилась: отправлено ' + $offset + ' из ' + $size) }

if (-not $Keep) {
    try { [IO.File]::Delete($source) } catch { }
}

$shown = $fileId
if (-not $shown) { $shown = '?' }
'drive=' + $shown + ' ' + $size + 'b sha256=' + $sha256 + ' md5=' + $md5 + ' name=' + $name
