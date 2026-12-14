# ============================================================
#  F32 随身WiFi 改 IMEI 工具
#  原理: 改写 /mnt/nvrofs/nvroall.bin 偏移 0 的 8 字节
#        格式为 15 位数字补 F 后做 BCD 半字节交换
#  无设备时只生成号码，不写入
# ============================================================

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [Text.Encoding]::UTF8 } catch {}

$script:ADB = ''
$cands = @(
    (Join-Path $PSScriptRoot 'adb.exe'),
    (Join-Path $PSScriptRoot 'adb\adb.exe'),
    (Join-Path $PSScriptRoot '..\3、一键开ADB\F32_ADB_ON\adb\adb.exe'),
    (Join-Path $PSScriptRoot '..\3、一键开ADB\ADB一键工具\platform-tools打开随身WiFi中兴abd\adb.exe')
)
foreach ($c in $cands) {
    if (Test-Path -LiteralPath $c) { $script:ADB = (Resolve-Path -LiteralPath $c).Path; break }
}
if ($script:ADB -eq '') {
    $g = Get-Command adb -ErrorAction SilentlyContinue
    if ($g) { $script:ADB = $g.Source }
}
$NVF    = '/mnt/nvrofs/nvroall.bin'
$BAK    = '/mnt/userdata/nvroall.bak.bin'
$NEWDEV = '/mnt/userdata/nvroall.new.bin'
$TMPD   = Join-Path $PSScriptRoot '_tmp'
$script:serial = ''

function Say($s) { Write-Host $s }
function AdbShell($s) { (& $script:ADB -s $script:serial shell $s 2>$null | Out-String).Trim() }

function New-Imei {
    $digits = (Get-Random -Minimum 1 -Maximum 10).ToString()
    for ($i = 1; $i -lt 14; $i++) { $digits += (Get-Random -Minimum 0 -Maximum 10) }
    $sum = 0
    $alt = $true
    for ($i = 13; $i -ge 0; $i--) {
        $v = [int][char]$digits[$i] - 48
        if ($alt) { $v = $v * 2; if ($v -gt 9) { $v = $v - 9 } }
        $sum += $v
        $alt = -not $alt
    }
    $check = ((10 - ($sum % 10)) % 10)
    return ($digits + $check)
}

function New-ImeiFromTac($tac) {
    $digits = $tac
    while ($digits.Length -lt 14) { $digits += (Get-Random -Minimum 0 -Maximum 10) }
    $sum = 0
    $alt = $true
    for ($i = 13; $i -ge 0; $i--) {
        $vv = [int][char]$digits[$i] - 48
        if ($alt) { $vv = $vv * 2; if ($vv -gt 9) { $vv = $vv - 9 } }
        $sum += $vv
        $alt = -not $alt
    }
    return ($digits + ((10 - ($sum % 10)) % 10))
}

function Test-Luhn([string]$imei) {
    $sum = 0
    $alt = $false
    for ($i = $imei.Length - 1; $i -ge 0; $i--) {
        $d = [int][char]$imei[$i] - 48
        if ($alt) { $d = $d * 2; if ($d -gt 9) { $d = $d - 9 } }
        $sum += $d
        $alt = -not $alt
    }
    return (($sum % 10) -eq 0)
}

function Get-ImeiBytes([string]$imei) {
    $hex = $imei + 'F'
    $nb = New-Object byte[] 8
    for ($i = 0; $i -lt 8; $i++) {
        $h = [Convert]::ToByte($hex.Substring($i * 2, 1), 16)
        $l = [Convert]::ToByte($hex.Substring($i * 2 + 1, 1), 16)
        $nb[$i] = [byte](($l * 16) + $h)
    }
    return $nb
}

function Show-ImeiInfo([string]$imei) {
    $bytes = Get-ImeiBytes $imei
    $hexStr = ($bytes | ForEach-Object { $_.ToString('X2') }) -join ' '
    Say ''
    Say "  IMEI      : $imei"
    Say "  前 8 字节 : $hexStr"
    Say "  Luhn 校验 : $(if (Test-Luhn $imei) { '通过' } else { '不通过（运营商可能拒网）' })"
}

function Pick-Imei($label, $tac) {
    while ($true) {
        if ($tac -eq '') { $cand = New-Imei } else { $cand = New-ImeiFromTac $tac }
        Say ''
        Say "候选 IMEI: $cand   [$label]"
        $k = (Read-Host '回车使用 / 输入 g 重新生成').Trim()
        if ($k -ne 'g' -and $k -ne 'G') { return $cand }
    }
}

function Find-Device {
    if ($script:ADB -eq '' -or -not (Test-Path -LiteralPath $script:ADB)) { return $null }
    $devOut = & $script:ADB devices 2>$null
    $allDevs = @($devOut | Select-Object -Skip 1 | Where-Object { $_ -match '\sdevice\s*$' } | ForEach-Object { ($_ -split '\s+')[0] })
    if ($allDevs.Count -eq 0) { return $null }
    foreach ($d in $allDevs) {
        $probe = (& $script:ADB -s $d shell 'nv get imei' 2>$null | Out-String).Trim()
        if ($probe -match '^\d{15}$') { $script:serial = $d; return $probe }
    }
    return $null
}

Say ''
Say '=========================================='
Say '   F32 随身WiFi   改 IMEI 工具'
Say '=========================================='
Say ''

Say '请选择 IMEI 来源:'
Say '  1. 手动输入 15 位 IMEI'
Say '  2. 随机（任意号段）'
Say '  3. 中兴同款 TAC 86668406（与本机原号段一致）'
Say '  4. 苹果'
Say '  5. 三星'
Say '  6. 谷歌'
Say '  7. 华为'
Say '  8. 小米'
Say '  9. 批量生成 10 个（任意号段，只看不写）'
$sel = (Read-Host '选择 [1-9]').Trim()

$newImei = ''
switch ($sel) {
    '1' { $newImei = (Read-Host '输入 15 位 IMEI').Trim() }
    '2' { $newImei = Pick-Imei '随机' '' }
    '3' { $newImei = Pick-Imei '中兴同款' '86668406' }
    '4' { $newImei = Pick-Imei '苹果' (Get-Random -InputObject @('35332709','35439107','35670406')) }
    '5' { $newImei = Pick-Imei '三星' (Get-Random -InputObject @('35722209','35298807','35463907')) }
    '6' { $newImei = Pick-Imei '谷歌' (Get-Random -InputObject @('35727108','35271609')) }
    '7' { $newImei = Pick-Imei '华为' (Get-Random -InputObject @('86123403','86628703')) }
    '8' { $newImei = Pick-Imei '小米' (Get-Random -InputObject @('86124503','86669003')) }
    '9' {
        Say ''
        Say '随机生成 10 个（任意号段）:'
        for ($i = 1; $i -le 10; $i++) { Say ('  ' + $i.ToString().PadLeft(2) + '. ' + (New-Imei)) }
        Say ''
        Say '仅预览，未写入设备。'
        exit 0
    }
    default { Say '无效选择'; exit 1 }
}

if ($newImei -notmatch '^\d{15}$') {
    Say '错误: IMEI 必须是 15 位纯数字'
    exit 1
}

Say ''
Say '正在检查设备...'
$curImei = Find-Device

if ($null -eq $curImei) {
    # 没有设备：只输出生成结果
    Say ''
    Say '=========================================='
    Say '  生成结果（未连接设备，只生成不写入）'
    Say '=========================================='
    Show-ImeiInfo $newImei
    Say ''
    Say '要写入设备，请先插好 F32、确认 ADB 已开，再跑一次。'
    Say ''
    exit 0
}

Say "已连接设备: $script:serial"
Say "当前 IMEI : $curImei"

if ($newImei -eq $curImei) {
    Say ''
    Say '新 IMEI 与当前相同，无需修改'
    Show-ImeiInfo $newImei
    exit 0
}

if (-not (Test-Luhn $newImei)) {
    Say ''
    Say '警告: 这个 IMEI 的 Luhn 校验位不成立，运营商可能拒绝入网'
    $c = Read-Host '仍然继续? 输入 y 继续'
    if ($c -ne 'y') { Say '已取消'; exit 0 }
}

$nb = Get-ImeiBytes $newImei
$hexStr = ($nb | ForEach-Object { $_.ToString('X2') }) -join ' '
Say ''
Say "新 IMEI 前 8 字节: $hexStr"

if (-not (Test-Path -LiteralPath $TMPD)) { New-Item -ItemType Directory -Path $TMPD -Force | Out-Null }
$localCur = Join-Path $TMPD 'nvroall.bin'
$localNew = Join-Path $TMPD 'nvroall.new.bin'
Remove-Item -LiteralPath $localCur -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $localNew -Force -ErrorAction SilentlyContinue

Say '正在从设备读取 NV 镜像...'

& $script:ADB -s $script:serial pull $NVF $localCur 2>&1 | Out-Null
if (-not (Test-Path -LiteralPath $localCur)) {
    Say '直接读取失败，改从设备备份读取...'
    & $script:ADB -s $script:serial pull $BAK $localCur 2>&1 | Out-Null
    if (-not (Test-Path -LiteralPath $localCur)) {
        Say '错误: 设备上的 NV 镜像不可用，脚本终止'
        exit 1
    }
}
$curSize = (Get-Item -LiteralPath $localCur).Length
Say "读取成功: $curSize 字节"
if ($curSize -ne 1572864) {
    Say '错误: NV 镜像大小不对，应为 1572864 字节，已停止'
    exit 1
}

$data = [IO.File]::ReadAllBytes($localCur)
[Array]::Copy($nb, 0, $data, 0, 8)
[IO.File]::WriteAllBytes($localNew, $data)

$newMd5 = (Get-FileHash -LiteralPath $localNew -Algorithm MD5).Hash.ToLower()
Say "新镜像 MD5: $newMd5"
Say ''
Say "即将修改:  $curImei  ->  $newImei"
$c = Read-Host '确认写入设备? 输入 y 确认'
if ($c -ne 'y') { Say '已取消'; exit 0 }

Say ''
Say '[1/4] 上传新镜像...'
& $script:ADB -s $script:serial push $localNew $NEWDEV 2>&1 | Out-Null
$devMd5 = ((AdbShell "md5sum $NEWDEV") -split '\s+') | Select-Object -First 1
if ($devMd5 -ne $newMd5) {
    Say "错误: 上传校验失败，设备值 $devMd5"
    exit 1
}
Say '      校验通过'

Say '[2/4] 备份原镜像...'
$bakSize = (AdbShell "wc -c < $NVF").Trim()
$bakMd5 = ''
if ($bakSize -eq '1572864') {
    AdbShell "cp $NVF $BAK" | Out-Null
    $bakMd5 = ((AdbShell "md5sum $BAK") -split '\s+') | Select-Object -First 1
    Say "      备份完成: $BAK"
    Say "      备份 MD5: $bakMd5"
} else {
    Say "      原文件大小异常 $bakSize，跳过备份"
}

Say '[3/4] 写入 NV 分区...'
AdbShell 'mount -o remount,rw /mnt/nvrofs' | Out-Null
$ok = $false
for ($attempt = 1; $attempt -le 6; $attempt++) {
    AdbShell "rm -f $NVF; sync" | Out-Null
    $wait = 2 + $attempt * 2
    Start-Sleep -Seconds $wait
    AdbShell "cp $NEWDEV $NVF; chmod 700 $NVF" | Out-Null
    $chk = ((AdbShell "md5sum $NVF") -split '\s+') | Select-Object -First 1
    if ($chk -eq $newMd5) { $ok = $true; Say "      第 $attempt 次写入成功"; break }
    Say "      第 $attempt 次未完成，等 $wait 秒后重试..."
}

if (-not $ok) {
    Say ''
    Say '写入失败，正在回滚...'
    if ($bakMd5 -ne '') {
        AdbShell "rm -f $NVF; sync" | Out-Null
        Start-Sleep -Seconds 6
        AdbShell "cp $BAK $NVF; chmod 700 $NVF" | Out-Null
        $rb = ((AdbShell "md5sum $NVF") -split '\s+') | Select-Object -First 1
        if ($rb -eq $bakMd5) { Say "回滚成功，设备恢复原样 $rb" }
        else { Say "回滚仍未通过校验，请用设备上的 $BAK 手动恢复" }
    } else {
        Say '没有可用备份，请手动处理'
    }
    exit 1
}

Say '[4/4] 收尾...'
AdbShell "sync; mount -o remount,ro /mnt/nvrofs 2>/dev/null; rm -f $NEWDEV" | Out-Null
$final = ((AdbShell "head -c 8 $NVF | md5sum") -split '\s+') | Select-Object -First 1
Say "      IMEI 字段 MD5: $final"
Say ''
Say '=========================================='
Say '  修改完成，请断电重启设备'
Say "  重启后 IMEI: $newImei"
Say '=========================================='
Say ''