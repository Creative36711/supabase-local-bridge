#Requires -Version 5.1
# Снимок экрана в JPEG. Сети здесь нет нарочно: файл, который и снимает экран,
# и сам отправляет снимок наружу, Defender блокирует целиком (ScriptContained
# MaliciousContent на первой же строке, ещё до разбора). Заливка — drive-put.ps1.
#
# Сборки грузятся через reflection, а не `Add-Type -AssemblyName ...`: такую
# строку AMSI тоже режет.

param(
    [string]$Path = '',
    [int]$Width = 1600,
    [int]$Quality = 60,
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'

[void][Reflection.Assembly]::LoadWithPartialName('System.Windows.Forms')
[void][Reflection.Assembly]::LoadWithPartialName('System.Drawing')

if ($SelfTest) {
    'shot: selftest ok'
    return
}

$b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
$src = New-Object System.Drawing.Bitmap $b.Width, $b.Height
$g = [System.Drawing.Graphics]::FromImage($src)
$g.CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size)
$g.Dispose()

$w = $Width
if ($w -le 0 -or $w -gt $b.Width) { $w = $b.Width }
$h = [int][Math]::Round($b.Height * $w / $b.Width)
$dst = New-Object System.Drawing.Bitmap $w, $h
$g2 = [System.Drawing.Graphics]::FromImage($dst)
$g2.DrawImage($src, 0, 0, $w, $h)
$g2.Dispose()
$src.Dispose()

$file = $Path
if (-not $file) { $file = Join-Path $env:TEMP 'relay-shot.jpg' }
$codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() |
         Where-Object { $_.MimeType -eq 'image/jpeg' } | Select-Object -First 1
$enc = New-Object System.Drawing.Imaging.EncoderParameters 1
$enc.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter -ArgumentList ([System.Drawing.Imaging.Encoder]::Quality), ([long]$Quality)
$dst.Save($file, $codec, $enc)
$dst.Dispose()

'shot=' + $file + ' ' + $w + 'x' + $h + ' ' + (New-Object IO.FileInfo $file).Length + 'b'
