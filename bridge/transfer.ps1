#Requires -Version 5.1
<#
    transfer.ps1 — доставка файла на ПК по URL с проверкой целостности.

    Откуда берутся байты: агент кладёт файл из workspace в Google Drive через
    upload_file(file_path=...), открывает доступ по ссылке и передаёт в шаг
    только URL, размер и SHA-256. Содержимое не проходит через контекст агента
    и не набирается вручную.

    Гарантии шага download:
      * скачивание идёт во временный файл с уникальным именем в том же каталоге,
        а не прямо в цель: обрыв или 403 не оставляют битый файл;
      * размер и SHA-256 проверяются до переноса в цель, при расхождении
        временный файл удаляется, а существующая цель не трогается;
      * повторная доставка того же файла с совпавшим хешем ничего не перезаписывает;
      * чужой существующий файл не перезаписывается без явного overwrite=true;
      * убираются только собственные временные .part-файлы.
#>
function Invoke-RelayDownload {
    param($Step)
    $url = [string]$Step.url
    $target = [string]$Step.path
    if (-not $url -or -not $target) { return (Reply 'error' 'download: нужны url и path') }
    if ($url -notmatch '^https://') { return (Reply 'error' 'download: разрешён только https://') }

    $wantHash = $null
    if ($null -ne $Step.sha256) {
        $wantHash = ([string]$Step.sha256).Trim().ToLowerInvariant()
        if ($wantHash -notmatch '^[0-9a-f]{64}$') {
            return (Reply 'error' 'download: sha256 должен состоять из 64 hex-символов')
        }
    }
    $wantSize = $null
    if ($null -ne $Step.size) {
        try { $wantSize = [long]$Step.size } catch { return (Reply 'error' 'download: size должен быть целым числом') }
        if ($wantSize -lt 0) { return (Reply 'error' 'download: size отрицателен') }
    }
    $allowOverwrite = [bool]$Step.overwrite

    $dir = Split-Path $target -Parent
    $temp = $null
    $exists = [IO.File]::Exists($target)

    if ($exists -and $null -ne $wantHash) {
        $oldSize = (New-Object IO.FileInfo($target)).Length
        $oldHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $target).Hash.ToLowerInvariant()
        if ($oldHash -eq $wantHash -and ($null -eq $wantSize -or $oldSize -eq $wantSize)) {
            return (Reply 'ok' ('уже на месте: ' + $target + ' (' + $oldSize + ' байт, sha256 ' + $oldHash + ')') `
                @{ size = $oldSize; sha256 = $oldHash; unchanged = $true })
        }
    }
    if ($exists -and -not $allowOverwrite) {
        return (Reply 'error' ('download: файл уже существует, перезапись запрещена: ' + $target))
    }

    try {
        if ($dir -and -not [IO.Directory]::Exists($dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        # Уникальное имя: параллельные доставки в один каталог не мешают друг другу.
        $temp = Join-Path $dir ('.' + [IO.Path]::GetFileName($target) + '.' + [guid]::NewGuid().ToString('N') + '.part')
        Invoke-WebRequest -Uri $url -OutFile $temp -UseBasicParsing -TimeoutSec 300
        $actualSize = (New-Object IO.FileInfo($temp)).Length
        $actualHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $temp).Hash.ToLowerInvariant()
        if ($null -ne $wantSize -and $actualSize -ne $wantSize) {
            return (Reply 'error' ('download: размер не совпал, ожидалось ' + $wantSize + ', получено ' + $actualSize))
        }
        if ($null -ne $wantHash -and $actualHash -ne $wantHash) {
            return (Reply 'error' ('download: sha256 не совпал, ожидался ' + $wantHash + ', получен ' + $actualHash))
        }
        Move-Item -LiteralPath $temp -Destination $target -Force -ErrorAction Stop
        $temp = $null
        return (Reply 'ok' ('скачано: ' + $target + ' (' + $actualSize + ' байт, sha256 ' + $actualHash + ')') `
            @{ size = $actualSize; sha256 = $actualHash })
    } catch {
        return (Reply 'error' ('download: ' + $_.Exception.Message))
    } finally {
        # Удаляем только собственный временный файл, никогда — цель или чужие .part.
        if ($temp -and [IO.File]::Exists($temp)) {
            try { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue } catch { }
        }
    }
}
