# url_speedtest_gui.ps1
# ---------------------------------------------------------------------------
# URL 一键测速 —— 只凭 Clash 订阅链接，批量测试代理节点的真实下载速度
#
# 特点：
#   * 完全独立：自带/自动下载 Mihomo 内核，使用随机端口，不依赖也不修改任何代理客户端配置
#   * 真实测速：逐节点切换后用 curl 实际下载文件测带宽（不是测延迟）
#   * 不漏节点：节点列表由内核解析订阅后从 API 读取，兼容 Hysteria2 等所有协议
#   * 界面流畅：测速在后台线程执行，UI 线程只刷新结果，拖动/切换窗口不卡顿
#   * 超时淘汰：单节点超过设定时间或持续低速即判超时，不参与最快节点推荐
#   * 用完即走：测完自动关闭内核、删除临时目录，并把结果导出为 CSV
#
# 用法：双击 run_url_speedtest.bat，粘贴订阅 URL，点「开始测速」
# ---------------------------------------------------------------------------

$ProgressPreference = "SilentlyContinue"
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$script:Running = $false
$script:CorePath = Join-Path $PSScriptRoot "mihomo_core\mihomo.exe"
$script:CoreUrl = "https://github.com/MetaCubeX/mihomo/releases/download/v1.19.35/mihomo-windows-amd64-compatible-v1.19.35.zip"
$script:CoreProc = $null
$script:TempDir = $null
$script:Controller = ""
$script:ProxyPort = 0
$script:Nodes = @()
$script:SelectedNodes = $null
$script:ProxyBlock = $null
# 不内置订阅链接；仅在本机保存上次成功加载的地址，下次启动自动回填。
$script:SettingsPath = Join-Path $PSScriptRoot "url_speedtest_settings.json"

function Get-SavedSubscriptionUrl {
    if (-not (Test-Path -LiteralPath $script:SettingsPath)) { return "" }
    try {
        $settings = Get-Content -LiteralPath $script:SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $url = ([string]$settings.SubscriptionUrl).Trim()
        if ($url -match '^https?://') { return $url }
    } catch { }
    return ""
}

function Save-SubscriptionUrl([string]$Url) {
    $Url = $Url.Trim()
    if (-not $Url) { return }
    try {
        @{ SubscriptionUrl = $Url } | ConvertTo-Json | Set-Content -LiteralPath $script:SettingsPath -Encoding UTF8
    } catch {
        Log "订阅地址保存失败：$($_.Exception.Message)"
    }
}

$script:DefaultUrl = Get-SavedSubscriptionUrl

# 后台作业与 UI 线程之间的通信（独立子进程，UI 完全不阻塞）
$script:Job = $null
$script:CancelFile = $null
$script:CurlPidFile = $null
$script:Timer = $null

# 地区分类规则（顺序敏感，先匹配优先）
$script:RegionRules = @(
    @{ Region = "美国";     Keys = @("美国", "US", "洛杉矶", "硅谷", "西雅图", "圣何塞", "纽约", "ISP") },
    @{ Region = "香港";     Keys = @("香港", "HK") },
    @{ Region = "台湾";     Keys = @("台湾", "TW") },
    @{ Region = "日本";     Keys = @("日本", "东京", "JP") },
    @{ Region = "韩国";     Keys = @("韩国", "韩國", "首尔", "KR") },
    @{ Region = "新加坡";   Keys = @("新加坡", "SG") },
    @{ Region = "英国";     Keys = @("英国", "伦敦", "UK") },
    @{ Region = "德国";     Keys = @("德国", "法兰克福", "DE") },
    @{ Region = "法国";     Keys = @("法国", "巴黎", "FR") },
    @{ Region = "泰国";     Keys = @("泰国", "曼谷", "TH") },
    @{ Region = "印尼";     Keys = @("印尼", "印度尼西亚", "雅加达") },
    @{ Region = "马来西亚"; Keys = @("马来西亚", "吉隆坡") }
)
$script:RegionOrder = @("美国", "香港", "台湾", "日本", "韩国", "新加坡", "英国", "德国", "法国", "泰国", "印尼", "马来西亚", "其他")

# 后台测速脚本（在独立后台作业进程中执行，不接触任何 UI 控件，消息通过输出流回传）
$script:WorkerCode = @'
param($Controller, $ProxyPort, $Nodes, $DownloadBytes, $TimeoutSec, $CancelFile, $CurlPidFile, $CurlExe)

function Emit([hashtable]$msg) { Write-Output $msg }

$results = @()
$idx = 0
$total = @($Nodes).Count
$stopped = $false

try {
    foreach ($node in $Nodes) {
        if (Test-Path $CancelFile) { $stopped = $true; break }
        $idx++
        Emit @{ Type = "row"; Index = $idx; Node = [string]$node.Name; NodeType = [string]$node.Type; Total = $total }

        # 1) 时延（Mihomo 官方 delay 接口）
        $delay = -1
        try {
            $enc = [uri]::EscapeDataString([string]$node.Name)
            $u = "$Controller/proxies/$enc/delay?url=https%3A%2F%2Fwww.gstatic.com%2Fgenerate_204&timeout=5000"
            $r = Invoke-RestMethod -Uri $u -TimeoutSec 7
            if ($null -ne $r.delay) { $delay = [int]$r.delay }
        } catch { }
        Emit @{ Type = "cell"; Index = $idx; Col = 2; Value = $(if ($delay -ge 0) { $delay } else { "超时" }) }

        if (Test-Path $CancelFile) { $stopped = $true; break }

        # 2) 切换到该节点
        $switched = $true
        try {
            $body = @{ name = [string]$node.Name } | ConvertTo-Json -Compress
            Invoke-RestMethod -Uri "$Controller/proxies/GLOBAL" -Method Put -ContentType "application/json" `
                -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 6 | Out-Null
            Start-Sleep -Milliseconds 400
        } catch { $switched = $false }

        if (-not $switched) {
            Emit @{ Type = "cell"; Index = $idx; Col = 3; Value = "" }
            Emit @{ Type = "cell"; Index = $idx; Col = 4; Value = "切换失败" }
            Emit @{ Type = "log"; Text = ("[{0}/{1}] {2} : 节点切换失败，跳过" -f $idx, $total, $node.Name) }
            $results += [pscustomobject]@{ Name = $node.Name; Type = $node.Type; Row = $idx - 1; Bps = 0.0; Delay = $delay; Status = "切换失败" }
            continue
        }

        # 3) 真实下载测速：硬超时 + 持续低速熔断
        $outFile = Join-Path $env:TEMP ("mihomo-spd-" + [guid]::NewGuid().ToString("N") + ".txt")
        $errFile = "$outFile.err"
        $curlArgs = @(
            "-s", "-x", "http://127.0.0.1:$ProxyPort", "-L",
            "--max-time", "$TimeoutSec",
            "--speed-limit", "52428", "--speed-time", "5",
            "-o", "NUL", "-w", "%{speed_download}|%{size_download}",
            "https://speed.cloudflare.com/__down?bytes=$DownloadBytes"
        )
        $p = Start-Process -FilePath $CurlExe -ArgumentList $curlArgs -NoNewWindow -PassThru `
            -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        [IO.File]::WriteAllText($CurlPidFile, "$($p.Id)")
        $finished = $p.WaitForExit(($TimeoutSec + 3) * 1000)
        if (-not $finished) {
            try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch { }
        }
        Remove-Item $CurlPidFile -Force -ErrorAction SilentlyContinue

        $raw = ""
        if (Test-Path $outFile) { $raw = (Get-Content $outFile -Raw).Trim() }
        Remove-Item -Path $outFile, $errFile -Force -ErrorAction SilentlyContinue

        $bps = 0.0
        $downSize = 0.0
        if ($raw -match "^([0-9]+(\.[0-9]+)?)\|([0-9]+(\.[0-9]+)?)$") {
            $bps = [double]$Matches[1]
            $downSize = [double]$Matches[3]
        }
        # 未下完目标字节数即判超时/失败，不参与最快推荐
        $completed = $finished -and ($downSize -ge ($DownloadBytes * 0.95)) -and ($bps -gt 0)
        $status = if ($completed) { "完成" } elseif (Test-Path $CancelFile) { "已停止" } else { "超时" }
        $mbps = [math]::Round($bps / 1MB, 2)

        Emit @{ Type = "cell"; Index = $idx; Col = 3; Value = $(if ($completed) { $mbps } else { "" }) }
        Emit @{ Type = "cell"; Index = $idx; Col = 4; Value = $status }
        $results += [pscustomobject]@{ Name = $node.Name; Type = $node.Type; Row = $idx - 1; Bps = $(if ($completed) { $bps } else { 0.0 }); Delay = $delay; Status = $status }
        Emit @{ Type = "log"; Text = ("[{0}/{1}] {2} : 时延 {3} ms, {4}" -f $idx, $total, $node.Name, $(if ($delay -ge 0) { $delay } else { "超时" }), $(if ($completed) { "$mbps MB/s" } else { $status })) }
    }
} catch {
    Emit @{ Type = "error"; Text = $_.Exception.Message }
} finally {
    Remove-Item $CurlPidFile -Force -ErrorAction SilentlyContinue
    Emit @{ Type = "done"; Results = $results; Stopped = $stopped }
}
'@

function Log([string]$msg) {
    $ts = Get-Date -Format "HH:mm:ss"
    $script:rtbLog.AppendText("[$ts] $msg`r`n")
    $script:rtbLog.ScrollToCaret()
}

function Get-FreePort {
    $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    try { $l.Start(); return $l.LocalEndpoint.Port } finally { $l.Stop() }
}

# 拉取订阅，提取 proxies 块原样交给内核解析（节点名单由内核 API 读取，避免正则漏节点）
function Fetch-SubscriptionNodes([string]$url) {
    if (-not $url -or $url -notmatch '^https?://') { throw "请填写有效的订阅 URL（http/https 开头）。" }
    # 部分订阅服务按 User-Agent 返回不同格式；clash-verge UA 可稳定拿到明文 Clash YAML
    $resp = Invoke-WebRequest -Uri $url -UserAgent 'clash-verge/v1.0' -UseBasicParsing -TimeoutSec 30
    $text = $resp.Content
    if ($text -notmatch 'proxies:') {
        try {
            $pad = $text.Trim() + ('=' * ((4 - $text.Trim().Length % 4) % 4))
            $dec = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($pad))
            if ($dec -match 'proxies:') { $text = $dec }
        } catch { }
    }
    $lines = $text -split "`r?`n"
    $start = -1; $end = $lines.Count
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^proxies:\s*$' -and $start -lt 0) { $start = $i; continue }
        if ($start -ge 0 -and $i -gt $start -and $lines[$i] -match '^[a-z][a-z0-9-]*:') { $end = $i; break }
    }
    if ($start -lt 0) { throw "订阅不是 Clash YAML 格式（未找到 proxies:），请换成 Clash 订阅地址。" }
    return [pscustomobject]@{ ProxyBlock = ($lines[$start..($end - 1)] -join "`n") }
}

# 内核缺失时自动下载（GitHub Release），解压到脚本旁的 mihomo_core 目录
function Ensure-Core {
    if (Test-Path $script:CorePath) { return $true }

    $coreDir = Split-Path $script:CorePath -Parent
    if (-not (Test-Path $coreDir)) { New-Item -ItemType Directory -Path $coreDir -Force | Out-Null }
    $zipPath = Join-Path $env:TEMP ("mihomo-core-" + [guid]::NewGuid().ToString("N") + ".zip")

    Log "未找到测速内核，正在自动下载 Mihomo（约 22MB，仅首次）..."
    $downloaded = $false
    # 多种网络方式依次尝试：系统默认代理 / 本机 7890 / 直连
    $attempts = @(
        @{ Args = @("-fL", "--retry", "2", "--connect-timeout", "15", "--max-time", "180") },
        @{ Args = @("-fL", "-x", "http://127.0.0.1:7890", "--retry", "1", "--connect-timeout", "15", "--max-time", "180") },
        @{ Args = @("-fL", "--noproxy", "*", "--retry", "1", "--connect-timeout", "15", "--max-time", "180") }
    )
    foreach ($a in $attempts) {
        try {
            & curl.exe @($a.Args) -o $zipPath $script:CoreUrl 2>$null
            if ((Test-Path $zipPath) -and ((Get-Item $zipPath).Length -gt 5MB)) { $downloaded = $true; break }
        } catch { }
    }
    if (-not $downloaded) {
        throw "内核自动下载失败。请手动从 https://github.com/MetaCubeX/mihomo/releases 下载 windows-amd64-compatible 版，`n解压重命名为 mihomo.exe 放到：$coreDir"
    }
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $exDir = Join-Path $env:TEMP ("mihomo-ex-" + [guid]::NewGuid().ToString("N"))
        [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $exDir)
        $exe = Get-ChildItem -Path $exDir -Filter "*.exe" -Recurse | Select-Object -First 1
        if (-not $exe) { throw "压缩包内未找到 exe" }
        Copy-Item -Path $exe.FullName -Destination $script:CorePath -Force
        Remove-Item -Path $exDir -Recurse -Force -ErrorAction SilentlyContinue
        Remove-Item -Path $zipPath -Force -ErrorAction SilentlyContinue
        Log "内核已就绪：$script:CorePath"
        return $true
    } catch {
        throw "内核解压失败：$($_.Exception.Message)"
    }
}

function Start-TempCore([string]$proxyBlock) {
    if (-not (Ensure-Core)) { throw "测速内核不可用。" }
    $script:TempDir = Join-Path $env:TEMP ("mihomo-speed-" + [guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $script:TempDir | Out-Null
    $script:ProxyPort = Get-FreePort
    $ctrlPort = Get-FreePort
    $script:Controller = "http://127.0.0.1:$ctrlPort"

    $cfg = @"
mixed-port: $script:ProxyPort
external-controller: 127.0.0.1:$ctrlPort
mode: global
log-level: warning
$proxyBlock
rules:
  - MATCH,DIRECT
"@
    [IO.File]::WriteAllText((Join-Path $script:TempDir 'config.yaml'), $cfg, (New-Object Text.UTF8Encoding $false))
    $script:CoreProc = Start-Process -FilePath $script:CorePath -ArgumentList "-d `"$($script:TempDir)`"" -WindowStyle Hidden -PassThru
    for ($i = 0; $i -lt 60; $i++) {
        try {
            $v = Invoke-RestMethod -Uri "$script:Controller/version" -TimeoutSec 1
            Log "临时内核已启动（$($v.version)），代理端口 $script:ProxyPort，与 FlClash 完全隔离。"
            return
        } catch { Start-Sleep -Milliseconds 250 }
    }
    throw "临时内核启动失败。"
}

function Stop-TempCore {
    if ($script:CoreProc) {
        try { if (-not $script:CoreProc.HasExited) { Stop-Process -Id $script:CoreProc.Id -Force -ErrorAction SilentlyContinue } } catch { }
        $script:CoreProc = $null
    }
    if ($script:TempDir) {
        Start-Sleep -Milliseconds 300
        Remove-Item -Path $script:TempDir -Recurse -Force -ErrorAction SilentlyContinue
        $script:TempDir = $null
    }
}

function Test-CoreReady {
    if (-not $script:Controller) { return $false }
    if ($script:CoreProc -and $script:CoreProc.HasExited) { return $false }
    try { Invoke-RestMethod -Uri "$script:Controller/version" -TimeoutSec 1 | Out-Null; return $true } catch { return $false }
}

# 从内核 API 读取真实节点（内核解析 YAML，覆盖所有节点类型）
function Load-NodesFromCore {
    $resp = Invoke-WebRequest -Uri "$script:Controller/proxies" -UseBasicParsing -TimeoutSec 10
    $proxies = ([Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray()) | ConvertFrom-Json).proxies
    $groupTypes = @("Selector", "URLTest", "Fallback", "LoadBalance", "Direct", "Reject")
    $glob = $proxies.PSObject.Properties["GLOBAL"]
    if (-not $glob) { throw "内核未提供 GLOBAL 代理组。" }
    $nodes = @()
    foreach ($n in $glob.Value.all) {
        if ($n -in @("DIRECT", "REJECT")) { continue }
        $pv = $proxies.PSObject.Properties[$n]
        $type = if ($pv) { [string]$pv.Value.type } else { "" }
        if ($type -in $groupTypes) { continue }
        $nodes += [pscustomobject]@{ Name = [string]$n; Type = $type }
    }
    if ($nodes.Count -eq 0) { throw "内核未解析出任何节点。" }
    $script:Nodes = @($nodes)
    return $nodes.Count
}

# 自动加载：首次或换 URL 后拉取订阅并解析节点
function Ensure-NodesLoaded {
    if (-not $script:txtUrl.Text.Trim()) {
        Log "请先在上方粘贴订阅 URL。"
        return $false
    }
    if ($script:ProxyBlock -and $script:Nodes.Count -gt 0) { return $true }
    try {
        Log "正在加载订阅节点..."
        $data = Fetch-SubscriptionNodes $script:txtUrl.Text.Trim()
        $script:ProxyBlock = $data.ProxyBlock
        $script:SelectedNodes = $null
        $script:btnSelect.Text = "选择节点"
        Stop-TempCore
        Start-TempCore $script:ProxyBlock
        $cnt = Load-NodesFromCore
        Save-SubscriptionUrl $script:txtUrl.Text
        Log "已加载 $cnt 个节点：$((@($script:Nodes.Name) | Select-Object -First 4) -join '、') ..."
        return $true
    } catch {
        Log "加载失败：$($_.Exception.Message)"
        Stop-TempCore
        return $false
    }
}

function Get-NodeRegion([string]$Name) {
    if ([string]::IsNullOrWhiteSpace($Name)) { return "其他" }
    foreach ($rule in $script:RegionRules) {
        foreach ($key in $rule.Keys) {
            # 英文缩写按完整单词匹配，避免 US/HK 等误伤节点名称中的其他英文。
            if ($key -cmatch '^[A-Z]{2,3}$') {
                if ($Name -match "(?i)(?<![A-Z])$([regex]::Escape($key))(?![A-Z])") {
                    return [string]$rule.Region
                }
            } elseif ($Name.IndexOf([string]$key, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                return [string]$rule.Region
            }
        }
    }
    return "其他"
}

function Show-NodePicker {
    if (-not (Ensure-NodesLoaded)) { return }
    $items = @($script:Nodes.Name)
    $regionGroups = [ordered]@{}
    foreach ($item in $items) {
        $r = Get-NodeRegion $item
        if (-not $regionGroups.Contains($r)) { $regionGroups[$r] = [System.Collections.Generic.List[string]]::new() }
        $regionGroups[$r].Add($item)
    }
    $orderedRegions = @()
    foreach ($r in $script:RegionOrder) { if ($regionGroups.Contains($r)) { $orderedRegions += $r } }
    foreach ($r in $regionGroups.Keys) { if ($r -notin $orderedRegions) { $orderedRegions += $r } }

    $pick = New-Object System.Windows.Forms.Form
    $pick.Text = "按地区选择节点"
    $pick.Size = New-Object System.Drawing.Size(470, 620)
    $pick.StartPosition = "CenterParent"
    $pick.FormBorderStyle = "FixedDialog"
    $pick.MaximizeBox = $false
    $pick.MinimizeBox = $false

    $lbl = New-Object System.Windows.Forms.Label
    $lbl.Location = New-Object System.Drawing.Point(16, 12)
    $lbl.Size = New-Object System.Drawing.Size(430, 22)
    $lbl.Text = "勾选地区整组勾选/取消，也可单独勾选："
    $pick.Controls.Add($lbl)

    $tree = New-Object System.Windows.Forms.TreeView
    $tree.Location = New-Object System.Drawing.Point(16, 40)
    $tree.Size = New-Object System.Drawing.Size(426, 480)
    $tree.CheckBoxes = $true
    $tree.Font = New-Object System.Drawing.Font("Microsoft YaHei UI", 9)
    $pre = if ($script:SelectedNodes) { $script:SelectedNodes } else { $items }
    foreach ($r in $orderedRegions) {
        $parent = $tree.Nodes.Add("$r ($($regionGroups[$r].Count))")
        $parent.Tag = $r
        foreach ($item in $regionGroups[$r]) {
            $child = $parent.Nodes.Add($item)
            $child.Tag = $item
            $child.Checked = ($item -in $pre)
        }
    }
    $tree.ExpandAll()
    foreach ($pn in $tree.Nodes) {
        $allOn = $true
        foreach ($cn in $pn.Nodes) { if (-not $cn.Checked) { $allOn = $false; break } }
        $pn.Checked = $allOn
    }
    $script:tvSyncing = $false
    $tree.Add_AfterCheck({
        param($sender, $e)
        if ($script:tvSyncing) { return }
        $script:tvSyncing = $true
        try {
            $node = $e.Node
            if ($null -eq $node.Parent) {
                foreach ($cn in $node.Nodes) { $cn.Checked = $node.Checked }
            } else {
                $parentNode = $node.Parent
                $allOn = $true
                foreach ($cn in $parentNode.Nodes) { if (-not $cn.Checked) { $allOn = $false; break } }
                $parentNode.Checked = $allOn
            }
        } finally { $script:tvSyncing = $false }
    })
    $pick.Controls.Add($tree)

    $btnY = 530
    $btnAll = New-Object System.Windows.Forms.Button
    $btnAll.Location = New-Object System.Drawing.Point(16, $btnY)
    $btnAll.Size = New-Object System.Drawing.Size(90, 30)
    $btnAll.Text = "全选"
    $btnAll.Add_Click({ foreach ($pn in $tree.Nodes) { $pn.Checked = $true; foreach ($cn in $pn.Nodes) { $cn.Checked = $true } } })
    $pick.Controls.Add($btnAll)

    $btnNone = New-Object System.Windows.Forms.Button
    $btnNone.Location = New-Object System.Drawing.Point(112, $btnY)
    $btnNone.Size = New-Object System.Drawing.Size(90, 30)
    $btnNone.Text = "全不选"
    $btnNone.Add_Click({ foreach ($pn in $tree.Nodes) { $pn.Checked = $false; foreach ($cn in $pn.Nodes) { $cn.Checked = $false } } })
    $pick.Controls.Add($btnNone)

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Location = New-Object System.Drawing.Point(222, $btnY)
    $btnOk.Size = New-Object System.Drawing.Size(100, 30)
    $btnOk.Text = "确定"
    $btnOk.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $pick.Controls.Add($btnOk)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Location = New-Object System.Drawing.Point(330, $btnY)
    $btnCancel.Size = New-Object System.Drawing.Size(100, 30)
    $btnCancel.Text = "取消"
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $pick.Controls.Add($btnCancel)

    if ($pick.ShowDialog($script:form) -eq [System.Windows.Forms.DialogResult]::OK) {
        $chosen = @()
        foreach ($pn in $tree.Nodes) { foreach ($cn in $pn.Nodes) { if ($cn.Checked) { $chosen += [string]$cn.Tag } } }
        if ($chosen.Count -eq 0) {
            $script:SelectedNodes = $null
            $script:btnSelect.Text = "选择节点"
            Log "未勾选节点，将测试全部节点。"
        } else {
            $script:SelectedNodes = $chosen
            $script:btnSelect.Text = "已选 $($chosen.Count) 个"
            Log "已选择 $($chosen.Count) 个节点参与测速。"
        }
    }
    $pick.Dispose()
}

# 完成收尾（在 UI 线程执行）
function Finish-Test([hashtable]$msg) {
    $script:Timer.Stop()
    $results = @($msg.Results)
    $valid = @($results | Where-Object { $_.Bps -gt 0 } | Sort-Object Bps -Descending)
    $bad = $results.Count - $valid.Count

    if ($valid.Count -gt 0) {
        $w = $valid[0]
        $script:dgv.Rows[$w.Row].DefaultCellStyle.BackColor = [System.Drawing.Color]::LightGreen
        Log "完成！最快节点：$($w.Name)  $([math]::Round($w.Bps / 1MB, 2)) MB/s（有效 $($valid.Count) 个，超时/失败 $bad 个）"
    } else {
        Log "测速结束：没有节点在超时时间内完成。可增大「超时秒」或减小「下载MB」后重试。"
    }
    $script:pb.Value = 100

    $csvPath = Join-Path $PSScriptRoot "url_speedtest_results.csv"
    $export = foreach ($r in $results) {
        [pscustomobject]@{
            Node      = $r.Name
            Type      = $r.Type
            DelayMs   = $(if ($r.Delay -ge 0) { $r.Delay } else { "" })
            SpeedMBps = $(if ($r.Bps -gt 0) { [math]::Round($r.Bps / 1MB, 2) } else { "" })
            Mbps      = $(if ($r.Bps -gt 0) { [math]::Round(($r.Bps * 8) / 1MB, 1) } else { "" })
            Status    = $r.Status
        }
    }
    if ($export) { $export | Export-Csv -Path $csvPath -NoTypeInformation -Encoding UTF8; Log "结果已保存：$csvPath" }

    if ($script:Job) {
        try { Remove-Job -Job $script:Job -Force -ErrorAction SilentlyContinue } catch { }
        $script:Job = $null
    }
    Stop-TempCore
    Log "临时内核已关闭，临时文件已清理（FlClash 全程未受影响）。"
    $script:Running = $false
    $script:btnStart.Enabled = $true
    $script:btnStop.Enabled = $false
    $script:btnSelect.Enabled = $true
    $script:txtUrl.Enabled = $true
    $script:numDownload.Enabled = $true
    $script:numTimeout.Enabled = $true
}

# 定时收取后台作业的新消息并同步到 UI（Timer 在 UI 线程触发，控件访问安全）
function Drain-JobMessages {
    if (-not $script:Job) { return }
    $msgs = @(Receive-Job -Job $script:Job -ErrorAction SilentlyContinue)
    foreach ($msg in $msgs) {
        if ($null -eq $msg) { continue }
        switch ([string]$msg.Type) {
            "row" {
                $row = $script:dgv.Rows.Add($msg.Node, $msg.NodeType, "", "", "测试中")
                $script:dgv.FirstDisplayedScrollingRowIndex = $row
                $script:pb.Value = [int](100 * ($msg.Index - 1) / $msg.Total)
            }
            "cell" {
                if ($msg.Index - 1 -lt $script:dgv.Rows.Count) {
                    $script:dgv.Rows[$msg.Index - 1].Cells[$msg.Col].Value = $msg.Value
                }
            }
            "log"   { Log $msg.Text }
            "error" { Log "错误：$($msg.Text)" }
            "done"  { Finish-Test $msg; return }
        }
    }
    if ($script:Job.State -in @("Completed", "Failed", "Stopped")) {
        Log "后台测速进程已结束。"
        Finish-Test @{ Results = @(); Stopped = $false }
    }
}

function Start-Test {
    if ($script:Running) { return }
    if (-not (Ensure-NodesLoaded)) { return }
    if (-not (Get-Command curl.exe -ErrorAction SilentlyContinue)) {
        Log "错误：系统找不到 curl.exe（Win10 1803+ 自带）。"
        return
    }
    if (-not (Test-CoreReady)) {
        try { Start-TempCore $script:ProxyBlock } catch { Log "错误：$($_.Exception.Message)"; return }
    }

    $nodes = @()
    foreach ($n in $script:Nodes) {
        if ($script:SelectedNodes -and $n.Name -notin $script:SelectedNodes) { continue }
        $nodes += $n
    }
    if ($nodes.Count -eq 0) { Log "没有可测节点。"; return }

    $downloadBytes = [int]$script:numDownload.Value * 1MB
    $timeoutSec = [int]$script:numTimeout.Value
    $curlExe = (Get-Command curl.exe).Source

    $script:Running = $true
    $script:CancelFile = Join-Path $script:TempDir "cancel.flag"
    $script:CurlPidFile = Join-Path $script:TempDir "curl.pid"
    Remove-Item -Path $script:CancelFile, $script:CurlPidFile -Force -ErrorAction SilentlyContinue
    $script:dgv.Rows.Clear()
    $script:pb.Value = 0
    $script:btnStart.Enabled = $false
    $script:btnStop.Enabled = $true
    $script:btnSelect.Enabled = $false
    $script:txtUrl.Enabled = $false
    $script:numDownload.Enabled = $false
    $script:numTimeout.Enabled = $false
    Log "开始测速：$($nodes.Count) 个节点，每个下载 $($script:numDownload.Value) MB，单节点超时 $timeoutSec 秒"

    try {
        $worker = [scriptblock]::Create($script:WorkerCode)
        $script:Job = Start-Job -ScriptBlock $worker -ArgumentList @(
            $script:Controller, $script:ProxyPort, $nodes, $downloadBytes, $timeoutSec,
            $script:CancelFile, $script:CurlPidFile, $curlExe
        )
        $script:Timer.Start()
    } catch {
        $script:Timer.Stop()
        Log "启动测速失败：$($_.Exception.Message)"
        if ($script:Job) { try { Remove-Job -Job $script:Job -Force -ErrorAction SilentlyContinue } catch { }; $script:Job = $null }
        Stop-TempCore
        $script:Running = $false
        $script:btnStart.Enabled = $true
        $script:btnStop.Enabled = $false
        $script:btnSelect.Enabled = $true
        $script:txtUrl.Enabled = $true
        $script:numDownload.Enabled = $true
        $script:numTimeout.Enabled = $true
    }
}

# ---------- Build GUI ----------
$form = New-Object System.Windows.Forms.Form
$form.Text = "URL 一键测速"
$form.Size = New-Object System.Drawing.Size(930, 600)
$form.StartPosition = "CenterScreen"
$form.FormBorderStyle = "FixedDialog"
$form.MaximizeBox = $false

$lblHint = New-Object System.Windows.Forms.Label
$lblHint.Location = New-Object System.Drawing.Point(20, 10)
$lblHint.Size = New-Object System.Drawing.Size(890, 22)
$lblHint.Text = "粘贴 Clash 订阅 URL 后点「开始测速」；超时或持续低速的节点自动淘汰，不参与最快推荐。"
$form.Controls.Add($lblHint)

$lblUrl = New-Object System.Windows.Forms.Label
$lblUrl.Location = New-Object System.Drawing.Point(20, 38)
$lblUrl.Size = New-Object System.Drawing.Size(60, 22)
$lblUrl.Text = "订阅URL:"
$form.Controls.Add($lblUrl)

$txtUrl = New-Object System.Windows.Forms.TextBox
$txtUrl.Location = New-Object System.Drawing.Point(84, 35)
$txtUrl.Size = New-Object System.Drawing.Size(806, 23)
$txtUrl.Text = $script:DefaultUrl
$form.Controls.Add($txtUrl)

$lblDownload = New-Object System.Windows.Forms.Label
$lblDownload.Location = New-Object System.Drawing.Point(20, 74)
$lblDownload.Size = New-Object System.Drawing.Size(62, 22)
$lblDownload.Text = "下载MB:"
$form.Controls.Add($lblDownload)

$numDownload = New-Object System.Windows.Forms.NumericUpDown
$numDownload.Location = New-Object System.Drawing.Point(84, 71)
$numDownload.Size = New-Object System.Drawing.Size(58, 23)
$numDownload.Minimum = 1
$numDownload.Maximum = 1000
$numDownload.Value = 50
$form.Controls.Add($numDownload)

$lblTimeout = New-Object System.Windows.Forms.Label
$lblTimeout.Location = New-Object System.Drawing.Point(152, 74)
$lblTimeout.Size = New-Object System.Drawing.Size(62, 22)
$lblTimeout.Text = "超时秒:"
$form.Controls.Add($lblTimeout)

$numTimeout = New-Object System.Windows.Forms.NumericUpDown
$numTimeout.Location = New-Object System.Drawing.Point(216, 71)
$numTimeout.Size = New-Object System.Drawing.Size(58, 23)
$numTimeout.Minimum = 5
$numTimeout.Maximum = 120
$numTimeout.Value = 25
$form.Controls.Add($numTimeout)

$btnStart = New-Object System.Windows.Forms.Button
$btnStart.Location = New-Object System.Drawing.Point(292, 68)
$btnStart.Size = New-Object System.Drawing.Size(100, 32)
$btnStart.Text = "开始测速"
$form.Controls.Add($btnStart)

$btnStop = New-Object System.Windows.Forms.Button
$btnStop.Location = New-Object System.Drawing.Point(402, 68)
$btnStop.Size = New-Object System.Drawing.Size(72, 32)
$btnStop.Text = "停止"
$btnStop.Enabled = $false
$form.Controls.Add($btnStop)

$btnSelect = New-Object System.Windows.Forms.Button
$btnSelect.Location = New-Object System.Drawing.Point(484, 68)
$btnSelect.Size = New-Object System.Drawing.Size(105, 32)
$btnSelect.Text = "选择节点"
$form.Controls.Add($btnSelect)

$pb = New-Object System.Windows.Forms.ProgressBar
$pb.Location = New-Object System.Drawing.Point(604, 73)
$pb.Size = New-Object System.Drawing.Size(286, 22)
$pb.Minimum = 0
$pb.Maximum = 100
$form.Controls.Add($pb)

$dgv = New-Object System.Windows.Forms.DataGridView
$dgv.Location = New-Object System.Drawing.Point(20, 112)
$dgv.Size = New-Object System.Drawing.Size(870, 392)
$dgv.AllowUserToAddRows = $false
$dgv.AllowUserToDeleteRows = $false
$dgv.ReadOnly = $true
$dgv.SelectionMode = "FullRowSelect"
$dgv.Columns.Add("Node", "节点") | Out-Null
$dgv.Columns.Add("Type", "类型") | Out-Null
$dgv.Columns.Add("Delay", "时延ms") | Out-Null
$dgv.Columns.Add("Speed", "速度MB/s") | Out-Null
$dgv.Columns.Add("Status", "状态") | Out-Null
$dgv.Columns[0].Width = 360
$dgv.Columns[1].Width = 100
$dgv.Columns[2].Width = 100
$dgv.Columns[3].Width = 140
$dgv.Columns[4].Width = 130
$form.Controls.Add($dgv)

$rtbLog = New-Object System.Windows.Forms.RichTextBox
$rtbLog.Location = New-Object System.Drawing.Point(20, 516)
$rtbLog.Size = New-Object System.Drawing.Size(870, 44)
$rtbLog.ReadOnly = $true
$rtbLog.BackColor = [System.Drawing.Color]::FromArgb(245, 245, 245)
$form.Controls.Add($rtbLog)

$script:btnStart = $btnStart
$script:btnStop = $btnStop
$script:btnSelect = $btnSelect
$script:form = $form
$script:dgv = $dgv
$script:rtbLog = $rtbLog
$script:pb = $pb
$script:txtUrl = $txtUrl
$script:numDownload = $numDownload
$script:numTimeout = $numTimeout

$script:Timer = New-Object System.Windows.Forms.Timer
$script:Timer.Interval = 150
$script:Timer.Add_Tick({ Drain-JobMessages })

function Stop-CurrentCurl {
    if ($script:CurlPidFile -and (Test-Path $script:CurlPidFile)) {
        $cpid = 0
        $txt = (Get-Content $script:CurlPidFile -Raw -ErrorAction SilentlyContinue).Trim()
        if ([int]::TryParse($txt, [ref]$cpid) -and $cpid -gt 0) {
            Stop-Process -Id $cpid -Force -ErrorAction SilentlyContinue
        }
    }
}

$btnStart.Add_Click({ Start-Test })
$btnStop.Add_Click({
    if ($script:CancelFile) { [IO.File]::WriteAllText($script:CancelFile, "1") }
    Stop-CurrentCurl
    Log "正在停止..."
})
$btnSelect.Add_Click({ Show-NodePicker })
$txtUrl.Add_TextChanged({ $script:ProxyBlock = $null; $script:Nodes = @() })
$form.Add_FormClosing({
    if ($script:CancelFile) { [IO.File]::WriteAllText($script:CancelFile, "1") }
    Stop-CurrentCurl
    if ($script:Timer) { $script:Timer.Stop() }
    if ($script:Job) { try { Stop-Job -Job $script:Job -Force -ErrorAction SilentlyContinue; Remove-Job -Job $script:Job -Force -ErrorAction SilentlyContinue } catch { } }
    Stop-TempCore
})
$form.Add_Shown({ Ensure-NodesLoaded | Out-Null })

[System.Windows.Forms.Application]::Run($form)
