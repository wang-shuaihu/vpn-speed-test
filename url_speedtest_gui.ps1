# url_speedtest_gui.ps1
# ---------------------------------------------------------------------------
# URL 一键测速 —— 只凭 Clash 订阅链接，批量测试代理节点的真实下载速度
#
# 特点：
#   * 完全独立：自带/自动下载 Mihomo 内核，使用随机端口，不依赖也不修改任何代理客户端配置
#   * 真实测速：逐节点切换后用 curl 实际下载文件测带宽（不是测延迟）
#   * 不漏节点：节点列表由内核解析订阅后从 API 读取，兼容 Hysteria2 等所有协议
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
# 不内置任何订阅链接：请使用者在界面中自行粘贴。订阅信息只在本地使用。
$script:DefaultUrl = ""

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

function Get-NodeRegion([string]$name) {
    foreach ($rule in $script:RegionRules) {
        foreach ($k in $rule.Keys) { if ($name -like "*$k*") { return $rule.Region } }
    }
    return "其他"
}

function Log([string]$msg) {
    $ts = Get-Date -Format "HH:mm:ss"
    $script:rtbLog.AppendText("[$ts] $msg`r`n")
    $script:rtbLog.ScrollToCaret()
    [System.Windows.Forms.Application]::DoEvents()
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

# 单个节点时延（Mihomo 官方 delay 接口）
function Get-NodeDelay([string]$node) {
    try {
        $enc = [uri]::EscapeDataString($node)
        $u = "$script:Controller/proxies/$enc/delay?url=https%3A%2F%2Fwww.gstatic.com%2Fgenerate_204&timeout=5000"
        $r = Invoke-RestMethod -Uri $u -TimeoutSec 8
        if ($null -ne $r.delay) { return [int]$r.delay }
    } catch { }
    return -1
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
        Log "已加载 $cnt 个节点：$((@($script:Nodes.Name) | Select-Object -First 4) -join '、') ..."
        return $true
    } catch {
        Log "加载失败：$($_.Exception.Message)"
        Stop-TempCore
        return $false
    }
}

# 单个节点真实下载测速，返回字节/秒
function Test-NodeSpeed([string]$node, [int]$bytes) {
    $body = @{ name = $node } | ConvertTo-Json -Compress
    Invoke-RestMethod -Uri "$script:Controller/proxies/GLOBAL" -Method Put -ContentType "application/json" `
        -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 10 | Out-Null
    Start-Sleep -Milliseconds 600
    $url = "https://speed.cloudflare.com/__down?bytes=$bytes"
    $out = & curl.exe -sS -x "http://127.0.0.1:$script:ProxyPort" -L --max-time 70 -o NUL -w "%{speed_download}" $url 2>$null
    $bps = 0.0
    if ($out -match "^[0-9]+(\.[0-9]+)?$") { $bps = [double]$out }
    return $bps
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

function Start-Test {
    if ($script:Running) { return }
    if (-not (Ensure-NodesLoaded)) { return }
    $script:Running = $true
    $script:btnStart.Enabled = $false
    $script:btnStop.Enabled = $true
    $script:btnSelect.Enabled = $false
    $script:dgv.Rows.Clear()

    try {
        if (-not (Get-Command curl.exe -ErrorAction SilentlyContinue)) {
            throw "系统找不到 curl.exe（Win10 1803+ 自带），请确认 C:\Windows\System32\curl.exe 存在。"
        }
        if (-not (Test-CoreReady)) { Start-TempCore $script:ProxyBlock }

        $nodes = @()
        foreach ($n in $script:Nodes) {
            if ($script:SelectedNodes -and $n.Name -notin $script:SelectedNodes) { continue }
            $nodes += $n
        }
        if ($nodes.Count -eq 0) { throw "没有可测节点。" }

        $downloadBytes = [int]$script:numDownload.Value * 1MB
        Log "开始测速：$($nodes.Count) 个节点，每个下载 $($script:numDownload.Value) MB"
        $results = @()
        $i = 0
        foreach ($node in $nodes) {
            if (-not $script:Running) { throw "已手动停止" }
            $i++
            $row = $script:dgv.Rows.Add($node.Name, $node.Type, "", "", "测试中")
            $script:dgv.FirstDisplayedScrollingRowIndex = $row
            $script:pb.Value = [int](100 * $i / $nodes.Count)

            $delay = Get-NodeDelay $node.Name
            $delayText = $(if ($delay -ge 0) { $delay } else { "超时" })
            $script:dgv.Rows[$row].Cells[2].Value = $delayText
            [System.Windows.Forms.Application]::DoEvents()

            $bps = Test-NodeSpeed $node.Name $downloadBytes
            $mbps = [math]::Round($bps / 1MB, 2)
            $script:dgv.Rows[$row].Cells[3].Value = $mbps
            $script:dgv.Rows[$row].Cells[4].Value = "完成"
            $results += [pscustomobject]@{ Name = $node.Name; Type = $node.Type; Row = $row; Bps = $bps; Delay = $delay }
            Log ("[{0}/{1}] {2} : 时延 {3} ms, {4} MB/s" -f $i, $nodes.Count, $node.Name, $delayText, $mbps)
            [System.Windows.Forms.Application]::DoEvents()
        }

        $winner = $results | Sort-Object Bps -Descending | Select-Object -First 1
        $script:dgv.Rows[$winner.Row].DefaultCellStyle.BackColor = [System.Drawing.Color]::LightGreen
        $script:pb.Value = 100
        Log "完成！最快节点：$($winner.Name)  $([math]::Round($winner.Bps / 1MB, 2)) MB/s"

        $csvPath = Join-Path $PSScriptRoot "url_speedtest_results.csv"
        $export = foreach ($r in $results) {
            [pscustomobject]@{
                Node = $r.Name
                Type = $r.Type
                DelayMs = $(if ($r.Delay -ge 0) { $r.Delay } else { "" })
                SpeedMBps = [math]::Round($r.Bps / 1MB, 2)
                Mbps = [math]::Round(($r.Bps * 8) / 1MB, 1)
            }
        }
        $export | Export-Csv -Path $csvPath -NoTypeInformation -Encoding UTF8
        Log "结果已保存：$csvPath"
    } catch {
        if ($_.Exception.Message -ne "已手动停止") { Log "错误：$($_.Exception.Message)" }
    } finally {
        Stop-TempCore
        Log "临时内核已关闭，临时文件已清理（FlClash 全程未受影响）。"
        $script:Running = $false
        $script:btnStart.Enabled = $true
        $script:btnStop.Enabled = $false
        $script:btnSelect.Enabled = $true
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
$lblHint.Size = New-Object System.Drawing.Size(880, 22)
$lblHint.Text = "先粘贴 Clash 订阅 URL，点「开始测速」即可；独立内核真实下载测速，不碰本机代理。"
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

$btnStart = New-Object System.Windows.Forms.Button
$btnStart.Location = New-Object System.Drawing.Point(160, 68)
$btnStart.Size = New-Object System.Drawing.Size(110, 32)
$btnStart.Text = "开始测速"
$form.Controls.Add($btnStart)

$btnStop = New-Object System.Windows.Forms.Button
$btnStop.Location = New-Object System.Drawing.Point(280, 68)
$btnStop.Size = New-Object System.Drawing.Size(80, 32)
$btnStop.Text = "停止"
$btnStop.Enabled = $false
$form.Controls.Add($btnStop)

$btnSelect = New-Object System.Windows.Forms.Button
$btnSelect.Location = New-Object System.Drawing.Point(370, 68)
$btnSelect.Size = New-Object System.Drawing.Size(115, 32)
$btnSelect.Text = "选择节点"
$form.Controls.Add($btnSelect)

$pb = New-Object System.Windows.Forms.ProgressBar
$pb.Location = New-Object System.Drawing.Point(500, 73)
$pb.Size = New-Object System.Drawing.Size(390, 22)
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
$dgv.Columns[0].Width = 380
$dgv.Columns[1].Width = 100
$dgv.Columns[2].Width = 100
$dgv.Columns[3].Width = 140
$dgv.Columns[4].Width = 120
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

$btnStart.Add_Click({ Start-Test })
$btnStop.Add_Click({ $script:Running = $false; Log "正在停止..." })
$btnSelect.Add_Click({ Show-NodePicker })
$txtUrl.Add_TextChanged({ $script:ProxyBlock = $null; $script:Nodes = @() })
$form.Add_FormClosing({ $script:Running = $false; Stop-TempCore })
$form.Add_Shown({ Ensure-NodesLoaded | Out-Null })

[System.Windows.Forms.Application]::Run($form)
