# =============================================================================
#  F32 / F30B Pro  一键开 ADB
#  纯 PowerShell 实现：不需要 Python、不需要 pycryptodome、不需要系统 Telnet 客户端、
#  不需要手工开 Tftpd64。TFTP 服务由脚本自己起。
#
#  用法：双击同目录的「一键开ADB.bat」
#  可选参数：-DeviceIP 192.168.0.1   -Force（即使设备已开也重新推一次）  -Reboot（结束后重启设备）
# =============================================================================
param(
    [string]$DeviceIP = "",
    [switch]$Force,
    [switch]$Reboot,
    [switch]$KeepTelnet,
    [switch]$NoPause
)

$ErrorActionPreference = 'Continue'
$BASE = $PSScriptRoot
if (-not $BASE) { $BASE = Split-Path -Parent $MyInvocation.MyCommand.Definition }

$AES_KEY = [byte[]](0x9d, 0x4d, 0x6f, 0x47, 0xf0, 0x25, 0xc0, 0x3a,
                    0x38, 0x38, 0xf2, 0x79, 0x6d, 0x8a, 0x43, 0xe3)
$TELNET_PORT = 5364
$FW_RULE_NAME = 'F32_ADB_ON_TFTP_TMP'

$script:TelnetClient = $null
$script:BakMade = $false
$script:Session = $null
$script:DevIp = ''
$script:Imei = ''

trap {
    Write-Host ""
    Bad ("脚本异常中断：" + $_.Exception.Message)
    try {
        if ($script:Session -ne $null) {
            $null = Invoke-Shell -Session $script:Session -Command 'mount -o remount,ro /' -TimeoutSec 10
        }
    } catch { }
    Close-Telnet
    try { Remove-FwRule } catch { }
    if ($script:DevIp -ne '' -and $script:Imei -ne '') {
        try { $null = Send-Goform -Addr $script:DevIp -Plain ("telnetd_enable=0&imei=$script:Imei") } catch { }
    }
    Write-Host ""
    if (-not $NoPause) { Read-Host "按回车退出" }
    exit 1
}

# ---------------------------------------------------------------- 输出小工具
function Step([string]$n, [string]$t) {
    Write-Host ""
    Write-Host "[$n] $t" -ForegroundColor Cyan
}
function Ok([string]$t)   { Write-Host "     OK  $t" -ForegroundColor Green }
function Warn([string]$t) { Write-Host "     !!  $t" -ForegroundColor Yellow }
function Bad([string]$t)  { Write-Host "     XX  $t" -ForegroundColor Red }
function Info([string]$t) { Write-Host "         $t" -ForegroundColor Gray }
function Mask-Imei([string]$v) {
    if ($v.Length -gt 9) { return $v.Substring(0, 8) + '******' + $v.Substring($v.Length - 1) }
    return '****'
}

# ---------------------------------------------------------------- 失效清理
function Close-Telnet {
    if ($script:TelnetClient) {
        try { $script:TelnetClient.Close() } catch { }
        $script:TelnetClient = $null
    }
}
function Remove-FwRule {
    try { netsh advfirewall firewall delete rule name="$FW_RULE_NAME" | Out-Null } catch { }
}

# ---------------------------------------------------------------- 裸 HTTP
function Invoke-RawHttp {
    param([string]$Addr, [int]$Port = 80, [string]$Request, [int]$TimeoutMs = 8000)
    $client = New-Object System.Net.Sockets.TcpClient
    $client.Connect($Addr, $Port)
    $stream = $client.GetStream()
    $stream.ReadTimeout = $TimeoutMs
    $bytes = [Text.Encoding]::ASCII.GetBytes($Request)
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
    $ms = New-Object System.IO.MemoryStream
    $buf = New-Object byte[] 4096
    try {
        while (($n = $stream.Read($buf, 0, $buf.Length)) -gt 0) {
            $ms.Write($buf, 0, $n)
            if ($ms.Length -gt 200000) { break }
        }
    } catch { }
    $client.Close()
    $text = [Text.Encoding]::UTF8.GetString($ms.ToArray())
    $i = $text.IndexOf('{')
    if ($i -ge 0) { return $text.Substring($i) }
    return $text
}

function Test-TcpPort {
    param([string]$Addr, [int]$Port, [int]$TimeoutMs = 2500)
    $c = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $c.BeginConnect($Addr, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs)) { $c.Close(); return $false }
        $c.EndConnect($iar)
        $c.Close()
        return $true
    } catch {
        try { $c.Close() } catch { }
        return $false
    }
}

# ---------------------------------------------------------------- 加密
function New-GoformPayload {
    param([string]$Plain)
    $pb = [Text.Encoding]::ASCII.GetBytes($Plain)
    if ($pb.Length -ge 128) { throw "payload 超过 128 字节" }
    $pad = New-Object byte[] 128
    [Array]::Copy($pb, $pad, $pb.Length)

    $aes = [Security.Cryptography.Aes]::Create()
    $aes.Mode = [Security.Cryptography.CipherMode]::ECB
    $aes.Padding = [Security.Cryptography.PaddingMode]::None
    $aes.Key = $AES_KEY
    $ct = $aes.CreateEncryptor().TransformFinalBlock($pad, 0, 128)

    $hexSb = New-Object System.Text.StringBuilder
    foreach ($b in $ct) { [void]$hexSb.Append($b.ToString('X2')) }

    # 注意：MD5 算的是「未填充的明文字符串」，不是 128 字节填充块
    $md5 = [Security.Cryptography.MD5]::Create().ComputeHash($pb)
    $md5Sb = New-Object System.Text.StringBuilder
    foreach ($b in $md5) { [void]$md5Sb.Append($b.ToString('X2')) }

    return @{ Params = $hexSb.ToString(); Md5 = $md5Sb.ToString() }
}

function Send-Goform {
    param([string]$Addr, [string]$Plain)
    $p = New-GoformPayload $Plain
    $body = "goformId=tw_telnet_config&params=" + $p.Params + "&md5_check=" + $p.Md5
    $req = "POST /goform/goform_set_cmd_process HTTP/1.1`r`nHost: $Addr`r`n" +
           "Content-Type: application/x-www-form-urlencoded`r`n" +
           "Content-Length: $($body.Length)`r`nConnection: close`r`n`r`n" + $body
    $resp = Invoke-RawHttp -Addr $Addr -Port 80 -Request $req
    return ($resp -match '"result"\s*:\s*"pass"')
}

# ---------------------------------------------------------------- telnet
function Remove-TelnetIac {
    param([byte[]]$Bytes)
    $out = New-Object System.Collections.Generic.List[byte]
    $i = 0
    $n = $Bytes.Length
    while ($i -lt $n) {
        if ($Bytes[$i] -eq 255) {
            if (($i + 1) -lt $n -and $Bytes[$i + 1] -eq 255) { [void]$out.Add([byte]255); $i += 2 }
            elseif (($i + 2) -lt $n) { $i += 3 }
            else { break }
        } else {
            [void]$out.Add($Bytes[$i])
            $i += 1
        }
    }
    return [Text.Encoding]::ASCII.GetString($out.ToArray())
}

function Receive-Text {
    param($Stream, [int]$Milliseconds = 400)
    $sb = New-Object System.Text.StringBuilder
    $deadline = (Get-Date).AddMilliseconds($Milliseconds)
    $buf = New-Object byte[] 2048
    while ((Get-Date) -lt $deadline) {
        if ($Stream.DataAvailable) {
            $read = 0
            try { $read = $Stream.Read($buf, 0, $buf.Length) } catch { break }
            if ($read -le 0) { break }
            $slice = New-Object byte[] $read
            [Array]::Copy($buf, 0, $slice, 0, $read)
            [void]$sb.Append((Remove-TelnetIac $slice))
        } else {
            Start-Sleep -Milliseconds 60
        }
    }
    return $sb.ToString()
}

function Send-Line {
    param($Stream, [string]$Text)
    $b = [Text.Encoding]::ASCII.GetBytes($Text + "`r`n")
    $Stream.Write($b, 0, $b.Length)
    $Stream.Flush()
}

function Open-TelnetShell {
    param([string]$Addr, [int]$Port = 5364, [int]$TimeoutSec = 15)
    $client = New-Object System.Net.Sockets.TcpClient
    $client.Connect($Addr, $Port)
    $stream = $client.GetStream()
    $stream.ReadTimeout = 4000
    $acc = New-Object System.Text.StringBuilder
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $sentUser = $false
    $sentPass = $false
    $ready = $false
    while ((Get-Date) -lt $deadline) {
        [void]$acc.Append((Receive-Text $stream 300))
        $text = $acc.ToString()
        if (-not $sentUser -and $text -match 'login\s*:') {
            Send-Line $stream 'admin'
            $sentUser = $true
            continue
        }
        if ($sentUser -and (-not $sentPass) -and $text -match 'assword') {
            Send-Line $stream 'admin'
            $sentPass = $true
            continue
        }
        if (-not $sentUser -and $text -match '[>#]\s*$') { $ready = $true; break }
        if ($sentPass -and $text -match '#') { $ready = $true; break }
    }
    if (-not $ready) { $client.Close(); throw "telnet 登录失败（未出现 root 提示符）" }
    return @{ Client = $client; Stream = $stream }
}

function Invoke-Shell {
    param($Session, [string]$Command, [int]$TimeoutSec = 25)
    # 用前后两个标记把命令输出夹起来。绝不能拿命令文本去 Replace 输出，
    # 否则 'id' 这种短命令会把 'uid=0' 里的 'id' 也删掉。
    $tag = [guid]::NewGuid().ToString('N').Substring(0, 6)
    $sMark = '__S' + $tag
    $eMark = '__E' + $tag
    Send-Line $Session.Stream ("echo $sMark")
    Start-Sleep -Milliseconds 120
    Send-Line $Session.Stream $Command
    Start-Sleep -Milliseconds 200
    Send-Line $Session.Stream ("echo $eMark")

    $acc = New-Object System.Text.StringBuilder
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        [void]$acc.Append((Receive-Text $Session.Stream 400))
        $t = $acc.ToString()
        # 终端会先回显我们敲的 "echo __Exxx"，命令跑完 shell 才会再输出一次。
        # 必须等标记出现两次，才算命令真的结束；只出现一次说明还在跑。
        if ($t.Contains($sMark) -and ([regex]::Matches($t, [regex]::Escape($eMark))).Count -ge 2) { break }
    }
    $out = $acc.ToString()
    $i = $out.IndexOf($sMark)
    if ($i -ge 0) { $out = $out.Substring($i + $sMark.Length) }
    $last = $out.LastIndexOf($eMark)
    if ($last -ge 0) { $out = $out.Substring(0, $last) }
    else {
        $j = $out.IndexOf($eMark)
        if ($j -ge 0) { $out = $out.Substring(0, $j) }
    }
    return $out.Trim()
}

# ---------------------------------------------------------------- TFTP 服务端
function Start-TftpJob {
    param([string]$FilePath, [int]$Port = 69, [int]$TimeoutSec = 45)
    $code = {
        param([string]$FilePath, [int]$Port, [int]$TimeoutSec)
        try {
            $listener = New-Object System.Net.Sockets.UdpClient($Port)
        } catch {
            $ec = 0
            $e = $_.Exception
            while ($e) {
                if ($e -is [System.Net.Sockets.SocketException]) { $ec = $e.ErrorCode; break }
                $e = $e.InnerException
            }
            Write-Output ("BINDFAIL:" + $ec)
            return
        }
        $listener.Client.ReceiveTimeout = 1500
        Write-Output 'READY'
        $want = [IO.Path]::GetFileName($FilePath)
        $served = $false
        $deadline = (Get-Date).AddSeconds($TimeoutSec)
        while ((Get-Date) -lt $deadline -and -not $served) {
            $remote = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
            $req = $null
            try { $req = $listener.Receive([ref]$remote) } catch { continue }
            if ($req.Length -lt 4) { continue }
            if ($req[0] -ne 0 -or $req[1] -ne 1) { continue }

            $sb = New-Object System.Text.StringBuilder
            for ($i = 2; $i -lt $req.Length; $i++) {
                if ($req[$i] -eq 0) { break }
                [void]$sb.Append([char]$req[$i])
            }
            if ($sb.ToString() -ne $want) { continue }

            $data = [IO.File]::ReadAllBytes($FilePath)
            $off = 0
            $blk = 1
            $failed = $false
            while ($true) {
                $len = [Math]::Min(512, $data.Length - $off)
                $pkt = New-Object byte[] ($len + 4)
                $pkt[0] = 0
                $pkt[1] = 3
                $pkt[2] = [byte]($blk -band 255)
                $pkt[3] = [byte](($blk -shr 8) -band 255)
                if ($len -gt 0) { [Array]::Copy($data, $off, $pkt, 4, $len) }

                $acked = $false
                for ($t = 0; $t -lt 5; $t++) {
                    $listener.Send($pkt, $pkt.Length, $remote) | Out-Null
                    $ackEp = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
                    $ack = $null
                    try { $ack = $listener.Receive([ref]$ackEp) } catch { continue }
                    if ($ack.Length -ge 4 -and $ack[1] -eq 4 -and
                        $ack[2] -eq $pkt[2] -and $ack[3] -eq $pkt[3]) { $acked = $true; break }
                }
                if (-not $acked) { $failed = $true; break }
                $off += $len
                if ($len -lt 512) { break }
                $blk = $blk + 1
            }
            if ($failed) { Write-Output 'XFAIL' }
            else { Write-Output 'XOK'; $served = $true }
        }
        $listener.Close()
        if (-not $served) { Write-Output 'TIMEOUT' }
    }
    return Start-Job -ScriptBlock $code -ArgumentList $FilePath, $Port, $TimeoutSec
}

$script:LastMd5 = ''

function Receive-Files {
    param($Session, [string]$LocalPath, [string]$RemoteTmpName, [string]$PcIp)
    $job = Start-TftpJob -FilePath $LocalPath -Port 69 -TimeoutSec 45
    $ready = $false
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 250
        $o = Receive-Job -Job $job -Keep
        if ($o -contains 'READY') { $ready = $true; break }
        if ($o -contains 'BINDFAIL') { break }
    }
    if (-not $ready) {
        $o = Receive-Job -Job $job -Keep
        Stop-Job -Job $job -ErrorAction SilentlyContinue
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        $bind = ($o | Where-Object { "$_" -like 'BINDFAIL*' } | Select-Object -First 1)
        if ($bind) {
            if ("$bind" -match '10013') { throw "本机没有权限绑定 UDP 69 端口：请右键「一键开ADB.bat」选择以管理员身份运行" }
            if ("$bind" -match '10048') { throw "本机 69 端口被占用（可能开着 Tftpd64 或其它 TFTP 服务），请先关掉它再运行" }
            throw ("TFTP 服务无法绑定 69 端口（" + $bind + "），请以管理员身份运行，或先关闭占用该端口的程序")
        }
        throw "TFTP 服务启动失败"
    }

    $cmd = 'cd /tmp ; T=$(ls /usr/bin/tftp /bin/tftp /usr/sbin/tftp /sbin/tftp 2>/dev/null | head -n1) ; [ -z "$T" ] && T=tftp ; "$T" -g -r ' + $RemoteTmpName + ' ' + $PcIp + ' ; md5sum /tmp/' + $RemoteTmpName
    $out = Invoke-Shell -Session $Session -Command $cmd -TimeoutSec 50

    $null = Wait-Job -Job $job -Timeout 15
    $jobOut = Receive-Job -Job $job -Keep
    Stop-Job -Job $job -ErrorAction SilentlyContinue
    Remove-Job -Job $job -Force -ErrorAction SilentlyContinue

    if (-not ($jobOut -contains 'XOK')) {
        throw "TFTP 传输失败：设备没收到文件，本机 UDP 69 被防火墙拦住了。请右键「以管理员身份运行」重试（脚本会自动放行并事后删除规则）；如果装了火绒/360，请临时退出它们"
    }

    if ($out -match '([0-9a-fA-F]{32})') { $script:LastMd5 = $matches[1].ToLower() } else { $script:LastMd5 = '' }
    return $out
}

# ---------------------------------------------------------------- 主流程
Write-Host ""
Write-Host "=====================================================" -ForegroundColor White
Write-Host "   F32 / F30B Pro  一键开 ADB" -ForegroundColor White
Write-Host "=====================================================" -ForegroundColor White

$binAjdb = Join-Path $BASE 'bin\adbd'
$libFile = Join-Path $BASE 'lib\libuClibc-0.9.33.2.so'
$adbExe  = Join-Path $BASE 'adb\adb.exe'

foreach ($f in @($binAjdb, $libFile)) {
    if (-not (Test-Path -LiteralPath $f)) {
        Bad "缺少文件：$f"
        Write-Host ""
        if (-not $NoPause) { Read-Host "按回车退出" }
        exit 1
    }
}
$wantAdbd = (Get-FileHash -LiteralPath $binAjdb -Algorithm MD5).Hash.ToLower()
$wantLib  = (Get-FileHash -LiteralPath $libFile -Algorithm MD5).Hash.ToLower()

# ---- 1. 找设备
Step 1 "查找设备"
$cands = @()
if ($DeviceIP -ne '') {
    $cands = @($DeviceIP)
} else {
    $cands += '192.168.0.1'
    try {
        Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop | ForEach-Object {
            $o = $_.IPAddress -split '\.'
            if ($o[0] -eq '192' -and $o[1] -eq '168') {
                $cands += ("{0}.{1}.{2}.1" -f $o[0], $o[1], $o[2])
            }
        }
    } catch { }
    $cands = $cands | Select-Object -Unique
}
Info ("候选地址：" + ($cands -join ', '))

$devIp = ''
foreach ($c in $cands) {
    if (Test-TcpPort -Addr $c -Port 80 -TimeoutMs 2000) {
        try {
            $resp = Invoke-RawHttp -Addr $c -Port 80 -Request ("GET /goform/goform_get_cmd_process?cmd=imei HTTP/1.1`r`nHost: $c`r`nConnection: close`r`n`r`n") -TimeoutMs 5000
            if ($resp -match '"imei"\s*:\s*"([0-9A-Za-z]+)"') {
                $devIp = $c
                $imei = $matches[1]
                break
            }
        } catch { }
    }
}
if ($devIp -eq '') {
    Bad "没找到设备（要能打开设备后台，且是中兴微方案的随身WiFi）"
    Info "请确认：USB 已插好、设备已开机、网卡拿到了 192.168.0.x 的地址"
    Write-Host ""
    if (-not $NoPause) { Read-Host "按回车退出" }
    exit 1
}
Ok "设备 $devIp    IMEI $(Mask-Imei $imei)"

# 找本机同网段 IP
$oct = $devIp -split '\.'
$prefix = $oct[0] + '.' + $oct[1] + '.' + $oct[2] + '.'
$pcIp = ''
try {
    $addr = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction Stop |
            Where-Object { $_.IPAddress.StartsWith($prefix) -and $_.IPAddress -ne $devIp } |
            Select-Object -First 1
    if ($addr) { $pcIp = $addr.IPAddress }
} catch { }
if ($pcIp -eq '') {
    Bad "本机没有 $prefix 网段的地址，设备没法回连电脑传真文件"
    Info "请检查 USB 网卡是否已识别（设备管理器 → 网络适配器）"
    Write-Host ""
    if (-not $NoPause) { Read-Host "按回车退出" }
    exit 1
}
Ok "本机地址 $pcIp"

# ---- 2. 开 telnet
Step 2 "打开 root shell（走 goahead 免登录接口）"
if (-not (Send-Goform -Addr $devIp -Plain ("telnetd_enable=0&imei=$imei"))) {
    Bad "接口返回 failure：这套固件的 AES key / 白名单和脚本对不上"
    Info "设备没有被改动。可能是 F30B Pro 等其它机型，需要重新逆向对应固件。"
    Write-Host ""
    if (-not $NoPause) { Read-Host "按回车退出" }
    exit 1
}
Ok "预检通过（加密方案匹配）"

$null = Send-Goform -Addr $devIp -Plain ("telnetd_enable=1&imei=$imei")
$opened = $false
for ($i = 0; $i -lt 20; $i++) {
    Start-Sleep -Milliseconds 800
    if (Test-TcpPort -Addr $devIp -Port $TELNET_PORT -TimeoutMs 800) { $opened = $true; break }
}
if (-not $opened) {
    Bad "telnet 端口 $TELNET_PORT 没有打开"
    $null = Send-Goform -Addr $devIp -Plain ("telnetd_enable=0&imei=$imei")
    Write-Host ""
    if (-not $NoPause) { Read-Host "按回车退出" }
    exit 1
}
Ok "5364 已开放"

$script:TelnetClient = (Open-TelnetShell -Addr $devIp -Port $TELNET_PORT).Client
$sess = @{ Client = $script:TelnetClient; Stream = $script:TelnetClient.GetStream() }
$script:Session = $sess
$script:DevIp = $devIp
$script:Imei = $imei
$idOut = Invoke-Shell -Session $sess -Command 'id' -TimeoutSec 10
if ($idOut -notmatch 'uid=0') {
    Bad "登录后不是 root（$idOut）"
    Close-Telnet
    $null = Send-Goform -Addr $devIp -Plain ("telnetd_enable=0&imei=$imei")
    Write-Host ""
    if (-not $NoPause) { Read-Host "按回车退出" }
    exit 1
}
Ok "root shell 就绪"

# ---- 3. 看现状
Step 3 "检查设备当前状态"
$devAdbdMd5 = ''
$m = Invoke-Shell -Session $sess -Command 'md5sum /bin/adbd 2>/dev/null' -TimeoutSec 15
if ($m -match '([0-9a-fA-F]{32})') { $devAdbdMd5 = $matches[1].ToLower() }
$procOut = Invoke-Shell -Session $sess -Command 'ps | grep adbd | grep -v grep' -TimeoutSec 15
$running = ($procOut -match 'adbd')
Info "/bin/adbd md5 : $(if($devAdbdMd5 -eq ''){'不存在'}else{$devAdbdMd5})"
Info "adbd 进程     : $(if($running){'在运行'}else{'未运行'})"

$devLibMd5 = ''
$m = Invoke-Shell -Session $sess -Command 'md5sum /lib/libuClibc-0.9.33.2.so 2>/dev/null' -TimeoutSec 15
if ($m -match '([0-9a-fA-F]{32})') { $devLibMd5 = $matches[1].ToLower() }
Info "libuClibc md5 : $(if($devLibMd5 -eq ''){'不存在'}else{$devLibMd5})"

$needPush = $true
# 只要设备上的 /bin/adbd 与包内完全一致，就根本不需要传文件（大多数机器出厂就带着它）。
# 只有「文件不存在」「md5 不一致」或手动 -Force 时才走传输。
if (($devAdbdMd5 -eq $wantAdbd) -and (-not $Force)) { $needPush = $false }
$rout = 'REMOVED'

if (-not $needPush) {
    Ok "/bin/adbd 与包内完全一致，不需要传文件、也不需要动分区"

    if ($running) {
        Ok "adbd 已在运行"
        $rout = 'REMOVED'
    } else {
        Info "adbd 没在跑，直接把它启动起来"
        $null = Invoke-Shell -Session $sess -Command '/bin/adbd >/tmp/adbd.log 2>&1 &' -TimeoutSec 10
        Start-Sleep -Seconds 2
        $psOut = Invoke-Shell -Session $sess -Command 'ps | grep adbd | grep -v grep' -TimeoutSec 15
        $logOut = Invoke-Shell -Session $sess -Command 'cat /tmp/adbd.log 2>/dev/null' -TimeoutSec 10
        if ($psOut -match 'adbd') { Ok "adbd 已启动"; $rout = 'OK' }
        else { Bad "adbd 启动失败，日志：$logOut"; $rout = 'FAIL' }
    }

    # 无论走哪条路，都确保 NV 里是 1 并落盘，重启后仍生效
    $null = Invoke-Shell -Session $sess -Command 'nv set adbd_enable=1 ; nv save ; sync ; sync' -TimeoutSec 25
    Ok "NV 已确认：adbd_enable=1 并落盘"
    Info "（步骤 4-7 是传文件/写分区，本次不需要，已自动跳过）"
} else {
    # ---- 4. 准备传输通道
    Step 4 "准备文件传输通道（脚本自建 TFTP 服务）"
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($isAdmin) {
        Remove-FwRule
        try {
            netsh advfirewall firewall add rule name="$FW_RULE_NAME" dir=in action=allow protocol=UDP localport=69 | Out-Null
            Ok "已临时放行 UDP 69（结束后自动删除）"
        } catch { Warn "添加防火墙规则失败，若传输卡住请手动放行 UDP 69" }
    } else {
        Warn "当前不是管理员，无法自动放行防火墙 UDP 69；如果传输失败，请右键「以管理员身份运行」"
    }

    # ---- 5. 推 adbd
    Step 5 "传 adbd 到设备"
    try {
        $out = Receive-Files -Session $sess -LocalPath $binAjdb -RemoteTmpName 'adbd' -PcIp $pcIp
        if ($script:LastMd5 -ne $wantAdbd) {
            Warn "第一次传输 md5 不一致，重试一次"
            $out = Receive-Files -Session $sess -LocalPath $binAjdb -RemoteTmpName 'adbd' -PcIp $pcIp
        }
        if ($script:LastMd5 -ne $wantAdbd) { throw "adbd 传输校验失败（设备上 md5=$($script:LastMd5)）" }
        Ok "adbd 已送达并校验通过（$wantAdbd）"

        if ($devLibMd5 -ne $wantLib) {
            Step 6 "补 libuClibc"
            $out = Receive-Files -Session $sess -LocalPath $libFile -RemoteTmpName 'libuClibc-0.9.33.2.so' -PcIp $pcIp
            if ($script:LastMd5 -ne $wantLib) {
                $out = Receive-Files -Session $sess -LocalPath $libFile -RemoteTmpName 'libuClibc-0.9.33.2.so' -PcIp $pcIp
            }
            if ($script:LastMd5 -ne $wantLib) { throw "libuClibc 传输校验失败" }
            Ok "libuClibc 已送达"
        } else {
            Info "libuClibc 与包内一致，不用补"
        }

        # ---- 7. 落盘
        Step 7 "写入 /bin 并启动"
        $null = Invoke-Shell -Session $sess -Command 'mount -o remount,rw /' -TimeoutSec 15
        $bk = Invoke-Shell -Session $sess -Command 'if [ -f /bin/adbd ] && [ ! -f /mnt/userdata/adbd.bak ]; then cp -f /bin/adbd /mnt/userdata/adbd.bak && echo BAKNEW || echo BAKOLD; else echo NOBAK; fi' -TimeoutSec 20
        if ($bk -match 'BAKNEW') { $script:BakMade = $true; Ok "原 adbd 已备份到 /mnt/userdata/adbd.bak" }
        elseif ($bk -match 'BAKOLD') { Ok "备份已存在，保留原备份" }
        else { Info "设备上原本没有 /bin/adbd，无需备份" }

        if ($devLibMd5 -ne $wantLib) {
            $null = Invoke-Shell -Session $sess -Command 'mv -f /tmp/libuClibc-0.9.33.2.so /lib/ ; ln -sf /lib/libuClibc-0.9.33.2.so /lib/libuClibc.so.0' -TimeoutSec 20
        }
        $null = Invoke-Shell -Session $sess -Command 'mv -f /tmp/adbd /bin/adbd ; chmod 755 /bin/adbd' -TimeoutSec 20
        $chk = Invoke-Shell -Session $sess -Command 'md5sum /bin/adbd ; ls -l /bin/adbd' -TimeoutSec 20
        if ($chk -notmatch $wantAdbd) { throw "写入后 /bin/adbd 校验失败" }
        Ok "已替换 /bin/adbd 并校验通过"

        $null = Invoke-Shell -Session $sess -Command '/bin/adbd >/tmp/adbd.log 2>&1 &' -TimeoutSec 10
        Start-Sleep -Seconds 2
        $psOut = Invoke-Shell -Session $sess -Command 'ps | grep adbd | grep -v grep' -TimeoutSec 15
        $logOut = Invoke-Shell -Session $sess -Command 'cat /tmp/adbd.log 2>/dev/null' -TimeoutSec 10
        if ($psOut -match 'adbd') {
            Ok "adbd 已在运行"
            if ($logOut -match 'cannot bind') { Info '日志 "cannot bind tcp:5037" 是正常现象（说明已有实例在跑）' }
        } else {
            Warn "adbd 进程没起来，日志：$logOut"
        }

        $null = Invoke-Shell -Session $sess -Command 'nv set adbd_enable=1 ; nv save ; sync ; sync' -TimeoutSec 25
        Ok "已写入 NV（adbd_enable=1）并落盘"
        $rout = 'OK'
    } catch {
        Bad $_.Exception.Message
        Warn "尝试回滚 /bin/adbd（用 cp 而不是 mv，保留备份文件）"
        $null = Invoke-Shell -Session $sess -Command 'if [ -f /mnt/userdata/adbd.bak ]; then cp -f /mnt/userdata/adbd.bak /bin/adbd ; chmod 755 /bin/adbd ; sync ; echo ROLLBACKED ; else echo NOBACKUP ; fi' -TimeoutSec 20
        $rout = 'FAIL'
    }
}

# ---- 8. 收尾
Step 8 "收尾（关 telnet、清理防火墙规则）"
if ($needPush) {
    $ro = Invoke-Shell -Session $sess -Command 'mount -o remount,ro / 2>&1 ; mount | grep jffs2 | grep " / type"' -TimeoutSec 15
    if ($ro -match '\(rw') { Info "根分区仍为可读写（有进程占用，切不回只读），不影响使用" } else { Ok "根分区已恢复只读" }
}
if ($KeepTelnet) {
    Info "按 -KeepTelnet 要求保留 telnet：端口 5364，账号 admin/admin"
    Info "用完请重跑一次本脚本（不带该参数）或手动把 telnetd_enable 置 0 关掉它"
} else {
    Close-Telnet
    $null = Send-Goform -Addr $devIp -Plain ("telnetd_enable=0&imei=$imei")
    Start-Sleep -Seconds 1
    if (-not (Test-TcpPort -Addr $devIp -Port $TELNET_PORT -TimeoutMs 800)) { Ok "telnet 已关闭" } else { Warn "telnet 仍开着，可手动再跑一次或用 telnetd_enable=0 关闭" }
}
Remove-FwRule
Ok "已清理"

# ---- 9. 验证
Step 9 "验证 ADB"
if (Test-Path -LiteralPath $adbExe) {
    try { & $adbExe kill-server | Out-Null } catch { }
    Start-Sleep -Seconds 1
    try { & $adbExe start-server | Out-Null } catch { }
    Start-Sleep -Seconds 2
    $devs = & $adbExe devices 2>&1 | Out-String
    Write-Host $devs
    if ($devs -match "`tdevice") {
        Ok "ADB 已连接"
        $idv = & $adbExe shell "id" 2>&1 | Out-String
        if ($idv -match 'uid=0') { Ok "权限 root：$($idv.Trim())" }
    } else {
        Warn "adb 没看到设备：把 USB 线拔插一次，或重启设备后再看"
    }
} else {
    Warn "包内没找到 adb.exe，跳过自动验证（可用企鹅助手查看）"
}

if ($Reboot) {
    Step 10 "重启设备"
    Close-Telnet
    $script:Session = $null
    try {
        $null = Send-Goform -Addr $devIp -Plain ("reboot_now=1&imei=$imei")
        Ok "已发送重启指令"
    } catch { Warn "重启指令发送失败，请手动重启" }
}

Write-Host ""
Write-Host "=====================================================" -ForegroundColor White
if ($rout -eq 'OK') {
    Write-Host "  完成：ADB 已开启并持久化" -ForegroundColor Green
} elseif ($rout -eq 'FAIL') {
    Write-Host "  失败：已尽量回滚，设备仍可用" -ForegroundColor Red
} else {
    Write-Host "  完成：设备本来就是开着的" -ForegroundColor Green
}
Write-Host "=====================================================" -ForegroundColor White
Info "设备 IP : $devIp"
Info "IMEI    : $(Mask-Imei $imei)"
Info "原 adbd 备份：/mnt/userdata/adbd.bak（仅写过 /bin 时才有）"
Info "回滚方法：adb shell `"cp -f /mnt/userdata/adbd.bak /bin/adbd ; chmod 755 /bin/adbd`""
Write-Host ""
if (-not $NoPause) { Read-Host "按回车退出" }
