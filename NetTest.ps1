param(
    [switch]$SmokeTest
)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms.DataVisualization

$ErrorActionPreference = "Stop"

$Theme = @{
    Bg = [System.Drawing.Color]::FromArgb(18, 24, 32)
    Panel = [System.Drawing.Color]::FromArgb(28, 36, 48)
    Panel2 = [System.Drawing.Color]::FromArgb(35, 45, 59)
    Text = [System.Drawing.Color]::FromArgb(235, 241, 248)
    Muted = [System.Drawing.Color]::FromArgb(151, 164, 181)
    Accent = [System.Drawing.Color]::FromArgb(45, 212, 191)
    Accent2 = [System.Drawing.Color]::FromArgb(96, 165, 250)
    Danger = [System.Drawing.Color]::FromArgb(248, 113, 113)
    Border = [System.Drawing.Color]::FromArgb(54, 67, 84)
}

function New-Result {
    param(
        [bool]$Ok,
        [hashtable]$Metrics = @{},
        [string]$ErrorMessage = ""
    )

    [pscustomobject]@{
        ok = $Ok
        metrics = $Metrics
        error = $ErrorMessage
    }
}

function Invoke-SafeTest {
    param([scriptblock]$Body)

    try {
        New-Result -Ok $true -Metrics (& $Body)
    }
    catch {
        New-Result -Ok $false -ErrorMessage $_.Exception.Message
    }
}

function Test-PingQuality {
    param([string]$HostName, [int]$Count)

    $replies = Test-Connection -ComputerName $HostName -Count $Count -ErrorAction SilentlyContinue
    $times = @($replies | ForEach-Object { [double]$_.ResponseTime })
    if ($times.Count -eq 0) {
        throw "No ping replies received."
    }

    $avg = ($times | Measure-Object -Average).Average
    $min = ($times | Measure-Object -Minimum).Minimum
    $max = ($times | Measure-Object -Maximum).Maximum
    $variance = 0.0
    foreach ($time in $times) {
        $variance += [math]::Pow($time - $avg, 2)
    }
    $jitter = [math]::Sqrt($variance / [math]::Max($times.Count, 1))

    @{
        sent = $Count
        received = $times.Count
        loss_percent = [math]::Round((1 - ($times.Count / $Count)) * 100, 1)
        min_ms = [math]::Round($min, 2)
        avg_ms = [math]::Round($avg, 2)
        max_ms = [math]::Round($max, 2)
        jitter_ms = [math]::Round($jitter, 2)
    }
}

function Test-DnsQuality {
    param([string]$HostName)

    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $addresses = [System.Net.Dns]::GetHostAddresses($HostName)
    $watch.Stop()
    $unique = @($addresses | ForEach-Object { $_.IPAddressToString } | Sort-Object -Unique)

    @{
        resolve_ms = [math]::Round($watch.Elapsed.TotalMilliseconds, 2)
        address_count = $unique.Count
        addresses = ($unique | Select-Object -First 8) -join ", "
    }
}

function Test-TcpQuality {
    param([string]$HostName, [int]$Port, [int]$TimeoutMs)

    $client = [System.Net.Sockets.TcpClient]::new()
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $async = $client.BeginConnect($HostName, $Port, $null, $null)
    if (-not $async.AsyncWaitHandle.WaitOne($TimeoutMs)) {
        $client.Close()
        throw "TCP connect timed out."
    }
    $client.EndConnect($async)
    $watch.Stop()
    $client.Close()

    @{
        connect_ms = [math]::Round($watch.Elapsed.TotalMilliseconds, 2)
        endpoint = "$HostName`:$Port"
    }
}

function New-WebRequest {
    param([string]$Url, [string]$ProxyUrl, [int]$TimeoutMs)

    if ($ProxyUrl -match "^socks") {
        throw "SOCKS proxy is not supported by this no-dependency WinForms build. Use HTTP/HTTPS proxy or a system VPN."
    }

    $request = [System.Net.HttpWebRequest]::Create($Url)
    $request.UserAgent = "NetTest/1.0"
    $request.Timeout = $TimeoutMs
    $request.ReadWriteTimeout = $TimeoutMs
    if ([string]::IsNullOrWhiteSpace($ProxyUrl)) {
        $request.Proxy = $null
    }
    else {
        $request.Proxy = [System.Net.WebProxy]::new($ProxyUrl)
    }
    $request
}

function Test-HttpQuality {
    param([string]$Url, [string]$ProxyUrl, [int]$TimeoutMs)

    $request = New-WebRequest -Url $Url -ProxyUrl $ProxyUrl -TimeoutMs $TimeoutMs
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $response = $request.GetResponse()
    try {
        $stream = $response.GetResponseStream()
        $buffer = New-Object byte[] 2048
        $bytes = $stream.Read($buffer, 0, $buffer.Length)
        $watch.Stop()
        @{
            latency_ms = [math]::Round($watch.Elapsed.TotalMilliseconds, 2)
            status = [int]$response.StatusCode
            bytes_sampled = $bytes
            final_url = $response.ResponseUri.AbsoluteUri
        }
    }
    finally {
        $response.Close()
    }
}

function Test-DownloadQuality {
    param([string]$Url, [string]$ProxyUrl, [int]$TimeoutMs, [double]$LimitMb)

    $request = New-WebRequest -Url $Url -ProxyUrl $ProxyUrl -TimeoutMs $TimeoutMs
    $limitBytes = [int64]($LimitMb * 1024 * 1024)
    $downloaded = [int64]0
    $buffer = New-Object byte[] 65536
    $samples = New-Object System.Collections.Generic.List[object]
    $lastSampleBytes = [int64]0
    $lastSampleTime = 0.0
    $sampleEverySec = 0.20
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $response = $request.GetResponse()

    try {
        $stream = $response.GetResponseStream()
        while ($downloaded -lt $limitBytes) {
            $wanted = [math]::Min($buffer.Length, $limitBytes - $downloaded)
            $read = $stream.Read($buffer, 0, $wanted)
            if ($read -le 0) {
                break
            }
            $downloaded += $read

            $elapsedNow = [math]::Max($watch.Elapsed.TotalSeconds, 0.001)
            if (($elapsedNow - $lastSampleTime) -ge $sampleEverySec -or $downloaded -ge $limitBytes) {
                $deltaBytes = $downloaded - $lastSampleBytes
                $deltaSec = [math]::Max($elapsedNow - $lastSampleTime, 0.001)
                $samples.Add([pscustomobject]@{
                    second = [math]::Round($elapsedNow, 3)
                    speed_mbps = [math]::Round(($deltaBytes * 8) / $deltaSec / 1000000, 3)
                    downloaded_mb = [math]::Round($downloaded / 1MB, 3)
                })
                $lastSampleBytes = $downloaded
                $lastSampleTime = $elapsedNow
            }
        }
    }
    finally {
        $response.Close()
        $watch.Stop()
    }

    $seconds = [math]::Max($watch.Elapsed.TotalSeconds, 0.001)
    @{
        downloaded_mb = [math]::Round($downloaded / 1MB, 3)
        elapsed_sec = [math]::Round($seconds, 3)
        speed_mbps = [math]::Round(($downloaded * 8) / $seconds / 1000000, 3)
        sample_count = $samples.Count
        samples = @($samples)
    }
}

function Invoke-NetProfile {
    param([string]$ProfileName, [hashtable]$Config, [string]$ProxyUrl)

    $timeoutMs = [int]($Config.timeout_sec * 1000)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $tests = [ordered]@{
        ping = Invoke-SafeTest { Test-PingQuality -HostName $Config.ping_host -Count $Config.ping_count }
        dns = Invoke-SafeTest { Test-DnsQuality -HostName $Config.dns_host }
        tcp = Invoke-SafeTest { Test-TcpQuality -HostName $Config.tcp_host -Port $Config.tcp_port -TimeoutMs $timeoutMs }
        http = Invoke-SafeTest { Test-HttpQuality -Url $Config.http_url -ProxyUrl $ProxyUrl -TimeoutMs $timeoutMs }
        download = Invoke-SafeTest { Test-DownloadQuality -Url $Config.download_url -ProxyUrl $ProxyUrl -TimeoutMs $timeoutMs -LimitMb $Config.download_limit_mb }
    }
    $watch.Stop()

    [pscustomobject]@{
        elapsed_ms = [math]::Round($watch.Elapsed.TotalMilliseconds, 1)
        proxy_url = $ProxyUrl
        tests = $tests
    }
}

function Invoke-NetSuite {
    param([hashtable]$Config)

    $profiles = [ordered]@{}
    $profiles.direct = Invoke-NetProfile -ProfileName "direct" -Config $Config -ProxyUrl ""
    if (-not [string]::IsNullOrWhiteSpace($Config.proxy_url)) {
        $profiles.proxy = Invoke-NetProfile -ProfileName "proxy" -Config $Config -ProxyUrl $Config.proxy_url
    }

    [pscustomobject]@{
        started_at = (Get-Date).ToUniversalTime().ToString("o")
        system = [pscustomobject]@{
            platform = [System.Environment]::OSVersion.VersionString
            powershell = $PSVersionTable.PSVersion.ToString()
        }
        config = $Config
        profiles = $profiles
        finished_at = (Get-Date).ToUniversalTime().ToString("o")
    }
}

function New-Label {
    param(
        [string]$Text,
        [int]$Size = 9,
        [string]$Weight = "Regular",
        [System.Drawing.Color]$Color = $Theme.Text
    )
    $label = New-Object System.Windows.Forms.Label
    $label.Text = $Text
    $label.ForeColor = $Color
    $label.Font = New-Object System.Drawing.Font("Segoe UI", $Size, [System.Drawing.FontStyle]::$Weight)
    $label.Dock = "Fill"
    $label.TextAlign = "MiddleLeft"
    $label
}

function Style-TextBox {
    param($Box)
    $Box.BackColor = $Theme.Panel2
    $Box.ForeColor = $Theme.Text
    $Box.BorderStyle = "FixedSingle"
    $Box.Font = New-Object System.Drawing.Font("Segoe UI", 9)
}

function Style-Button {
    param($Button, [bool]$Primary = $false)
    $Button.FlatStyle = "Flat"
    $Button.FlatAppearance.BorderSize = 0
    $Button.BackColor = if ($Primary) { $Theme.Accent } else { $Theme.Panel2 }
    $Button.ForeColor = if ($Primary) { [System.Drawing.Color]::FromArgb(4, 24, 28) } else { $Theme.Text }
    $Button.Font = New-Object System.Drawing.Font("Segoe UI", 9, [System.Drawing.FontStyle]::Bold)
    $Button.Height = 34
}

function New-MetricCard {
    param([string]$Title)

    $panel = New-Object System.Windows.Forms.Panel
    $panel.Width = 150
    $panel.Height = 76
    $panel.Margin = New-Object System.Windows.Forms.Padding(0, 0, 10, 10)
    $panel.BackColor = $Theme.Panel

    $caption = New-Label $Title 8 "Regular" $Theme.Muted
    $caption.Location = New-Object System.Drawing.Point(12, 8)
    $caption.Size = New-Object System.Drawing.Size(126, 20)
    $caption.Dock = "None"
    $value = New-Label "--" 16 "Bold" $Theme.Text
    $value.Location = New-Object System.Drawing.Point(12, 30)
    $value.Size = New-Object System.Drawing.Size(126, 32)
    $value.Dock = "None"

    $panel.Controls.Add($caption)
    $panel.Controls.Add($value)
    [pscustomobject]@{ Panel = $panel; Value = $value }
}

function Set-CardValue {
    param($Card, [string]$Value, [System.Drawing.Color]$Color = $Theme.Text)
    $Card.Value.Text = $Value
    $Card.Value.ForeColor = $Color
}

function Get-MapValue {
    param($Map, [string]$Key)

    if ($null -eq $Map) {
        return $null
    }
    if ($Map -is [System.Collections.IDictionary]) {
        if ($Map.Contains($Key)) {
            return $Map[$Key]
        }
        return $null
    }

    $property = $Map.PSObject.Properties[$Key]
    if ($null -ne $property) {
        return $property.Value
    }
    return $null
}

function Get-MapKeys {
    param($Map)

    if ($null -eq $Map) {
        return @()
    }
    if ($Map -is [System.Collections.IDictionary]) {
        return @($Map.Keys)
    }
    return @($Map.PSObject.Properties | ForEach-Object { $_.Name })
}

function Test-MapHasKey {
    param($Map, [string]$Key)
    return ($null -ne (Get-MapValue -Map $Map -Key $Key))
}

function Add-ResultRows {
    param($Grid, $Results)

    $Grid.Rows.Clear()
    foreach ($profileName in (Get-MapKeys $Results.profiles)) {
        $profile = Get-MapValue $Results.profiles $profileName
        if ($null -eq $profile) {
            continue
        }
        foreach ($testName in (Get-MapKeys $profile.tests)) {
            $test = Get-MapValue $profile.tests $testName
            if ($null -eq $test) {
                continue
            }
            $status = if ($test.ok) { "OK" } else { "ERROR" }
            $metricKeys = Get-MapKeys $test.metrics
            if ($metricKeys.Count -gt 0) {
                foreach ($key in $metricKeys) {
                    if ($key -eq "samples") {
                        continue
                    }
                    [void]$Grid.Rows.Add($profileName, $testName, $key, [string](Get-MapValue $test.metrics $key), $status)
                }
            }
            if ($test.error) {
                [void]$Grid.Rows.Add($profileName, $testName, "error", $test.error, $status)
            }
        }
    }
}

function Get-MetricValue {
    param($Results, [string]$Profile, [string]$Test, [string]$Metric)

    $profileObject = Get-MapValue $Results.profiles $Profile
    if ($null -eq $profileObject) {
        return $null
    }
    $testObject = Get-MapValue $profileObject.tests $Test
    if ($null -eq $testObject) {
        return $null
    }
    $metricObject = Get-MapValue $testObject.metrics $Metric
    if ($null -eq $metricObject) {
        return $null
    }
    return $metricObject
}

function Render-MetricCards {
    param($Results)

    $download = Get-MetricValue $Results "direct" "download" "speed_mbps"
    $ping = Get-MetricValue $Results "direct" "ping" "avg_ms"
    $loss = Get-MetricValue $Results "direct" "ping" "loss_percent"
    $http = Get-MetricValue $Results "direct" "http" "latency_ms"
    $errors = 0
    foreach ($profileName in (Get-MapKeys $Results.profiles)) {
        $profileObject = Get-MapValue $Results.profiles $profileName
        if ($null -eq $profileObject) {
            continue
        }
        foreach ($testName in (Get-MapKeys $profileObject.tests)) {
            $testObject = Get-MapValue $profileObject.tests $testName
            if ($null -ne $testObject -and -not $testObject.ok) {
                $errors += 1
            }
        }
    }

    Set-CardValue $script:downloadCard ($(if ($null -ne $download) { "$download Mbps" } else { "--" })) $Theme.Accent
    Set-CardValue $script:pingCard ($(if ($null -ne $ping) { "$ping ms" } else { "--" })) $Theme.Accent2
    Set-CardValue $script:lossCard ($(if ($null -ne $loss) { "$loss%" } else { "--" })) ($(if ($loss -gt 0) { $Theme.Danger } else { $Theme.Text }))
    Set-CardValue $script:httpCard ($(if ($null -ne $http) { "$http ms" } else { "--" })) $Theme.Text
    Set-CardValue $script:errorCard "$errors" ($(if ($errors -gt 0) { $Theme.Danger } else { $Theme.Accent }))
}

function Render-DownloadChart {
    param($Chart, $Results)

    $Chart.Series.Clear()
    foreach ($profileName in (Get-MapKeys $Results.profiles)) {
        $profileObject = Get-MapValue $Results.profiles $profileName
        if ($null -eq $profileObject) {
            continue
        }
        $download = Get-MapValue $profileObject.tests "download"
        if ($null -eq $download -or -not $download.ok -or -not (Test-MapHasKey $download.metrics "samples")) {
            continue
        }

        $series = New-Object System.Windows.Forms.DataVisualization.Charting.Series
        $series.Name = $profileName
        $series.ChartType = [System.Windows.Forms.DataVisualization.Charting.SeriesChartType]::Spline
        $series.BorderWidth = 3
        $series.Color = if ($profileName -eq "direct") { $Theme.Accent } else { $Theme.Accent2 }
        $series.MarkerStyle = [System.Windows.Forms.DataVisualization.Charting.MarkerStyle]::Circle
        $series.MarkerSize = 6

        foreach ($sample in (Get-MapValue $download.metrics "samples")) {
            [void]$series.Points.AddXY([double]$sample.second, [double]$sample.speed_mbps)
        }
        $Chart.Series.Add($series)
    }
}

function Get-SummaryText {
    param($Results)

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("NetTest comparison")
    $lines.Add("")
    $lines.Add("Started: $($Results.started_at)")
    $lines.Add("Finished: $($Results.finished_at)")
    $lines.Add("")

    foreach ($profileName in (Get-MapKeys $Results.profiles)) {
        $profile = Get-MapValue $Results.profiles $profileName
        if ($null -eq $profile) {
            continue
        }
        $lines.Add("[$profileName]")
        foreach ($testName in (Get-MapKeys $profile.tests)) {
            $test = Get-MapValue $profile.tests $testName
            if ($null -eq $test) {
                continue
            }
            $status = if ($test.ok) { "OK" } else { "ERROR" }
            $short = ""
            foreach ($metric in @("avg_ms", "resolve_ms", "connect_ms", "latency_ms", "speed_mbps")) {
                if (Test-MapHasKey $test.metrics $metric) {
                    $short = "$metric=$(Get-MapValue $test.metrics $metric)"
                    break
                }
            }
            $lines.Add(("  {0,-9} {1,-5} {2} {3}" -f $testName, $status, $short, $test.error))
        }
        $lines.Add("")
    }
    $lines.Add("Latency: lower is better. Download speed: higher is better.")
    $lines -join [Environment]::NewLine
}

if ($SmokeTest) {
    $fakeResults = [pscustomobject]@{
        started_at = "smoke"
        finished_at = "smoke"
        profiles = [ordered]@{
            direct = [pscustomobject]@{
                tests = [ordered]@{
                    ping = New-Result -Ok $true -Metrics @{ avg_ms = 12.3; loss_percent = 0 }
                    download = New-Result -Ok $true -Metrics @{
                        speed_mbps = 42.5
                        samples = @([pscustomobject]@{ second = 0.2; speed_mbps = 42.5; downloaded_mb = 1.0 })
                    }
                }
            }
        }
    }
    [void](Get-MetricValue $fakeResults "direct" "download" "speed_mbps")
    [void](Get-SummaryText $fakeResults)
    Write-Output "NetTest PowerShell GUI loaded"
    exit 0
}

[void][System.Windows.Forms.Application]::EnableVisualStyles()

$form = New-Object System.Windows.Forms.Form
$form.Text = "NetTest - Internet Quality Checker"
$form.Size = New-Object System.Drawing.Size(1180, 760)
$form.MinimumSize = New-Object System.Drawing.Size(980, 650)
$form.StartPosition = "CenterScreen"
$form.BackColor = $Theme.Bg
$form.ForeColor = $Theme.Text

$main = New-Object System.Windows.Forms.TableLayoutPanel
$main.Dock = "Fill"
$main.ColumnCount = 2
$main.RowCount = 3
$main.Padding = New-Object System.Windows.Forms.Padding(16)
$main.BackColor = $Theme.Bg
$main.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 350)))
$main.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
$main.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 64)))
$main.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
$main.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 46)))
$form.Controls.Add($main)

$titlePanel = New-Object System.Windows.Forms.Panel
$titlePanel.Dock = "Fill"
$titlePanel.BackColor = $Theme.Bg
$title = New-Label "NetTest" 22 "Bold" $Theme.Text
$title.Location = New-Object System.Drawing.Point(0, 0)
$title.Size = New-Object System.Drawing.Size(340, 34)
$title.Dock = "None"
$subtitle = New-Label "VPN, proxy and route quality diagnostics" 9 "Regular" $Theme.Muted
$subtitle.Location = New-Object System.Drawing.Point(2, 35)
$subtitle.Size = New-Object System.Drawing.Size(340, 22)
$subtitle.Dock = "None"
$titlePanel.Controls.AddRange(@($title, $subtitle))
$main.Controls.Add($titlePanel, 0, 0)

$status = New-Label "Ready" 10 "Bold" $Theme.Accent
$status.TextAlign = "MiddleRight"
$main.Controls.Add($status, 1, 0)

$configPanel = New-Object System.Windows.Forms.TableLayoutPanel
$configPanel.Dock = "Fill"
$configPanel.ColumnCount = 2
$configPanel.RowCount = 18
$configPanel.Padding = New-Object System.Windows.Forms.Padding(14)
$configPanel.Margin = New-Object System.Windows.Forms.Padding(0, 0, 14, 0)
$configPanel.BackColor = $Theme.Panel
$configPanel.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 112)))
$configPanel.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
$main.Controls.Add($configPanel, 0, 1)

function Add-Input {
    param([string]$Label, [string]$Value, [int]$Row)
    $labelControl = New-Label $Label 9 "Regular" $Theme.Muted
    $box = New-Object System.Windows.Forms.TextBox
    $box.Text = $Value
    $box.Dock = "Fill"
    Style-TextBox $box
    $configPanel.Controls.Add($labelControl, 0, $Row)
    $configPanel.Controls.Add($box, 1, $Row)
    $box
}

$section1 = New-Label "Targets" 11 "Bold" $Theme.Text
$configPanel.Controls.Add($section1, 0, 0)
$configPanel.SetColumnSpan($section1, 2)
$pingHost = Add-Input "Ping host" "1.1.1.1" 1
$dnsHost = Add-Input "DNS host" "cloudflare.com" 2
$tcpHost = Add-Input "TCP host" "cloudflare.com" 3
$tcpPort = Add-Input "TCP port" "443" 4
$httpUrl = Add-Input "HTTP URL" "https://www.cloudflare.com/cdn-cgi/trace" 5
$downloadUrl = Add-Input "Download URL" "https://speed.cloudflare.com/__down?bytes=10000000" 6

$section2 = New-Label "Limits" 11 "Bold" $Theme.Text
$configPanel.Controls.Add($section2, 0, 8)
$configPanel.SetColumnSpan($section2, 2)
$timeoutSec = Add-Input "Timeout, sec" "5" 9
$pingCount = Add-Input "Ping count" "6" 10
$downloadCap = Add-Input "Cap, MB" "8" 11

$proxyCheck = New-Object System.Windows.Forms.CheckBox
$proxyCheck.Text = "Enable proxy comparison"
$proxyCheck.Dock = "Fill"
$proxyCheck.ForeColor = $Theme.Text
$proxyCheck.BackColor = $Theme.Panel
$configPanel.Controls.Add($proxyCheck, 0, 13)
$configPanel.SetColumnSpan($proxyCheck, 2)
$proxyUrl = Add-Input "Proxy URL" "" 14

$hint = New-Label "For a system VPN, run once connected and once disconnected. HTTP proxy affects HTTP/download checks only." 8 "Regular" $Theme.Muted
$hint.AutoSize = $false
$configPanel.Controls.Add($hint, 0, 16)
$configPanel.SetColumnSpan($hint, 2)

$rightPanel = New-Object System.Windows.Forms.TableLayoutPanel
$rightPanel.Dock = "Fill"
$rightPanel.RowCount = 2
$rightPanel.ColumnCount = 1
$rightPanel.BackColor = $Theme.Bg
$rightPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Absolute, 90)))
$rightPanel.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
$main.Controls.Add($rightPanel, 1, 1)

$cardsPanel = New-Object System.Windows.Forms.FlowLayoutPanel
$cardsPanel.Dock = "Fill"
$cardsPanel.BackColor = $Theme.Bg
$cardsPanel.WrapContents = $true
$script:downloadCard = New-MetricCard "Download"
$script:pingCard = New-MetricCard "Ping avg"
$script:lossCard = New-MetricCard "Loss"
$script:httpCard = New-MetricCard "HTTP"
$script:errorCard = New-MetricCard "Errors"
$cardsPanel.Controls.AddRange(@($script:downloadCard.Panel, $script:pingCard.Panel, $script:lossCard.Panel, $script:httpCard.Panel, $script:errorCard.Panel))
$rightPanel.Controls.Add($cardsPanel, 0, 0)

$tabs = New-Object System.Windows.Forms.TabControl
$tabs.Dock = "Fill"
$tabs.BackColor = $Theme.Bg
$rightPanel.Controls.Add($tabs, 0, 1)

$graphTab = New-Object System.Windows.Forms.TabPage
$graphTab.Text = "Download Graph"
$graphTab.BackColor = $Theme.Panel
$resultsTab = New-Object System.Windows.Forms.TabPage
$resultsTab.Text = "Results"
$resultsTab.BackColor = $Theme.Panel
$summaryTab = New-Object System.Windows.Forms.TabPage
$summaryTab.Text = "Comparison"
$summaryTab.BackColor = $Theme.Panel
$logTab = New-Object System.Windows.Forms.TabPage
$logTab.Text = "Log"
$logTab.BackColor = $Theme.Panel
$tabs.TabPages.AddRange(@($graphTab, $resultsTab, $summaryTab, $logTab))

$chart = New-Object System.Windows.Forms.DataVisualization.Charting.Chart
$chart.Dock = "Fill"
$chart.BackColor = $Theme.Panel
$chart.ForeColor = $Theme.Text
$chartArea = New-Object System.Windows.Forms.DataVisualization.Charting.ChartArea
$chartArea.Name = "DownloadArea"
$chartArea.BackColor = $Theme.Panel
$chartArea.AxisX.Title = "Seconds"
$chartArea.AxisX.TitleForeColor = $Theme.Muted
$chartArea.AxisX.LabelStyle.ForeColor = $Theme.Muted
$chartArea.AxisX.MajorGrid.LineColor = $Theme.Border
$chartArea.AxisY.Title = "Mbps"
$chartArea.AxisY.TitleForeColor = $Theme.Muted
$chartArea.AxisY.LabelStyle.ForeColor = $Theme.Muted
$chartArea.AxisY.MajorGrid.LineColor = $Theme.Border
$chart.ChartAreas.Add($chartArea)
$legend = New-Object System.Windows.Forms.DataVisualization.Charting.Legend
$legend.BackColor = $Theme.Panel
$legend.ForeColor = $Theme.Text
$chart.Legends.Add($legend)
$graphTab.Controls.Add($chart)

$grid = New-Object System.Windows.Forms.DataGridView
$grid.Dock = "Fill"
$grid.ReadOnly = $true
$grid.AllowUserToAddRows = $false
$grid.AllowUserToDeleteRows = $false
$grid.AutoSizeColumnsMode = "Fill"
$grid.BackgroundColor = $Theme.Panel
$grid.GridColor = $Theme.Border
$grid.BorderStyle = "None"
$grid.EnableHeadersVisualStyles = $false
$grid.ColumnHeadersDefaultCellStyle.BackColor = $Theme.Panel2
$grid.ColumnHeadersDefaultCellStyle.ForeColor = $Theme.Text
$grid.DefaultCellStyle.BackColor = $Theme.Panel
$grid.DefaultCellStyle.ForeColor = $Theme.Text
$grid.DefaultCellStyle.SelectionBackColor = $Theme.Accent2
$grid.DefaultCellStyle.SelectionForeColor = [System.Drawing.Color]::White
[void]$grid.Columns.Add("profile", "Profile")
[void]$grid.Columns.Add("test", "Test")
[void]$grid.Columns.Add("metric", "Metric")
[void]$grid.Columns.Add("value", "Value")
[void]$grid.Columns.Add("status", "Status")
$resultsTab.Controls.Add($grid)

$summaryBox = New-Object System.Windows.Forms.TextBox
$summaryBox.Dock = "Fill"
$summaryBox.Multiline = $true
$summaryBox.ScrollBars = "Vertical"
$summaryBox.Font = New-Object System.Drawing.Font("Consolas", 10)
$summaryBox.ReadOnly = $true
$summaryBox.BackColor = $Theme.Panel
$summaryBox.ForeColor = $Theme.Text
$summaryBox.BorderStyle = "None"
$summaryTab.Controls.Add($summaryBox)

$logBox = New-Object System.Windows.Forms.TextBox
$logBox.Dock = "Fill"
$logBox.Multiline = $true
$logBox.ScrollBars = "Vertical"
$logBox.Font = New-Object System.Drawing.Font("Consolas", 10)
$logBox.ReadOnly = $true
$logBox.BackColor = $Theme.Panel
$logBox.ForeColor = $Theme.Text
$logBox.BorderStyle = "None"
$logTab.Controls.Add($logBox)

$footer = New-Object System.Windows.Forms.FlowLayoutPanel
$footer.Dock = "Fill"
$footer.FlowDirection = "LeftToRight"
$footer.BackColor = $Theme.Bg
$footer.Padding = New-Object System.Windows.Forms.Padding(0, 6, 0, 0)
$main.Controls.Add($footer, 0, 2)
$main.SetColumnSpan($footer, 2)

$runButton = New-Object System.Windows.Forms.Button
$runButton.Text = "Run Comparison"
$runButton.Width = 150
Style-Button $runButton $true
$saveButton = New-Object System.Windows.Forms.Button
$saveButton.Text = "Save Report"
$saveButton.Width = 120
Style-Button $saveButton
$clearButton = New-Object System.Windows.Forms.Button
$clearButton.Text = "Clear"
$clearButton.Width = 90
Style-Button $clearButton
$footer.Controls.AddRange(@($runButton, $saveButton, $clearButton))

$script:lastResults = $null

$clearButton.Add_Click({
    $grid.Rows.Clear()
    $summaryBox.Clear()
    $logBox.Clear()
    $chart.Series.Clear()
    Set-CardValue $script:downloadCard "--"
    Set-CardValue $script:pingCard "--"
    Set-CardValue $script:lossCard "--"
    Set-CardValue $script:httpCard "--"
    Set-CardValue $script:errorCard "--"
    $script:lastResults = $null
    $status.Text = "Ready"
    $status.ForeColor = $Theme.Accent
})

$runButton.Add_Click({
    try {
        $proxy = ""
        if ($proxyCheck.Checked) {
            $proxy = $proxyUrl.Text.Trim()
            if ([string]::IsNullOrWhiteSpace($proxy)) {
                throw "Proxy is enabled, but Proxy URL is empty."
            }
        }

        $config = @{
            ping_host = $pingHost.Text.Trim()
            dns_host = $dnsHost.Text.Trim()
            tcp_host = $tcpHost.Text.Trim()
            tcp_port = [int]$tcpPort.Text
            http_url = $httpUrl.Text.Trim()
            download_url = $downloadUrl.Text.Trim()
            timeout_sec = [double]$timeoutSec.Text
            ping_count = [int]$pingCount.Text
            download_limit_mb = [double]$downloadCap.Text
            proxy_url = $proxy
        }

        $runButton.Enabled = $false
        $status.Text = "Running tests..."
        $status.ForeColor = $Theme.Accent2
        $logBox.AppendText("Starting tests..." + [Environment]::NewLine)
        [System.Windows.Forms.Application]::DoEvents()

        $script:lastResults = Invoke-NetSuite -Config $config
        Add-ResultRows -Grid $grid -Results $script:lastResults
        Render-MetricCards -Results $script:lastResults
        Render-DownloadChart -Chart $chart -Results $script:lastResults
        $summaryBox.Text = Get-SummaryText -Results $script:lastResults
        $logBox.AppendText("Finished." + [Environment]::NewLine)
        $status.Text = "Completed"
        $status.ForeColor = $Theme.Accent
        $tabs.SelectedTab = $graphTab
    }
    catch {
        $status.Text = "Failed"
        $status.ForeColor = $Theme.Danger
        $details = $_.Exception.Message
        if ($_.InvocationInfo) {
            $details += [Environment]::NewLine + "Line: $($_.InvocationInfo.ScriptLineNumber)"
            $details += [Environment]::NewLine + "$($_.InvocationInfo.Line.Trim())"
        }
        $logBox.AppendText("ERROR: $details" + [Environment]::NewLine)
        [System.Windows.Forms.MessageBox]::Show($details, "NetTest error", "OK", "Error") | Out-Null
    }
    finally {
        $runButton.Enabled = $true
    }
})

$saveButton.Add_Click({
    if ($null -eq $script:lastResults) {
        [System.Windows.Forms.MessageBox]::Show("There is no report to save yet.", "NetTest", "OK", "Information") | Out-Null
        return
    }

    $dialog = New-Object System.Windows.Forms.SaveFileDialog
    $dialog.Filter = "JSON files (*.json)|*.json|All files (*.*)|*.*"
    $dialog.FileName = "nettest-report.json"
    if ($dialog.ShowDialog() -eq "OK") {
        $script:lastResults | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $dialog.FileName -Encoding UTF8
        [System.Windows.Forms.MessageBox]::Show("Report saved:`n$($dialog.FileName)", "NetTest", "OK", "Information") | Out-Null
    }
})

[void][System.Windows.Forms.Application]::Run($form)
