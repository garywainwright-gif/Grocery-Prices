param([switch]$NoOpen)
$ErrorActionPreference = "Stop"
$root = $PSScriptRoot
if (-not $root) { $root = (Get-Location).Path }
$rootFull = [System.IO.Path]::GetFullPath($root)
if (-not $rootFull.EndsWith("\")) { $rootFull += "\" }

$port = 8788

# Stop any previous grocery helper so we always reuse the same URL/port.
Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
  Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -like "*grocery-serve.ps1*" } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

# Also free the port if something else is still holding it.
for ($wait = 0; $wait -lt 20; $wait++) {
  $holders = Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction SilentlyContinue
  if (-not $holders) { break }
  foreach ($h in $holders) {
    if ($h.OwningProcess -and $h.OwningProcess -ne $PID) {
      Stop-Process -Id $h.OwningProcess -Force -ErrorAction SilentlyContinue
    }
  }
  Start-Sleep -Milliseconds 250
}

$listener = $null
for ($try = 0; $try -le 10; $try++) {
  $candidatePort = $port + $try
  $candidate = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $candidatePort)
  try {
    $candidate.Start()
    $listener = $candidate
    $port = $candidatePort
    break
  } catch {
    try { $candidate.Stop() } catch { }
  }
}
if (-not $listener) { throw "Could not open a local port for Grocery Price Finder." }

# Cache-bust so the browser does not keep an old copy of the app.
$bust = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$url = "http://127.0.0.1:$port/grocery-prices.html?v=$bust"
Write-Host ""
Write-Host "Grocery Price Finder (MyGroceryPal)"
Write-Host "Open this exact address: $url"
Write-Host "Do NOT open the Desktop .html file directly."
Write-Host "Leave this window open while you use the app."
Write-Host ""
if (-not $NoOpen) { Start-Process $url }

$types = @{
  ".html" = "text/html; charset=utf-8"
  ".css"  = "text/css; charset=utf-8"
  ".js"   = "text/javascript; charset=utf-8"
  ".json" = "application/json; charset=utf-8"
  ".png"  = "image/png"
  ".jpg"  = "image/jpeg"
  ".svg"  = "image/svg+xml"
  ".txt"  = "text/plain; charset=utf-8"
  ".bat"  = "text/plain; charset=utf-8"
  ".ps1"  = "text/plain; charset=utf-8"
}

function Send-Response($stream, $status, $type, $bytes) {
  $header = "HTTP/1.1 $status`r`nContent-Type: $type`r`nContent-Length: $($bytes.Length)`r`nCache-Control: no-cache`r`nAccess-Control-Allow-Origin: *`r`nConnection: close`r`n`r`n"
  $head = [System.Text.Encoding]::ASCII.GetBytes($header)
  $stream.Write($head, 0, $head.Length)
  if ($bytes.Length -gt 0) { $stream.Write($bytes, 0, $bytes.Length) }
  $stream.Flush()
}

function Read-HttpRequest($stream) {
  $stream.ReadTimeout = 90000
  $buffer = New-Object byte[] 8192
  $raw = New-Object System.IO.MemoryStream
  $headerEnd = -1
  while ($headerEnd -lt 0) {
    $read = $stream.Read($buffer, 0, $buffer.Length)
    if ($read -le 0) { return $null }
    $raw.Write($buffer, 0, $read)
    $bytes = $raw.ToArray()
    $limit = $bytes.Length - 4
    for ($i = 0; $i -le $limit; $i++) {
      if ($bytes[$i] -eq 13 -and $bytes[$i + 1] -eq 10 -and $bytes[$i + 2] -eq 13 -and $bytes[$i + 3] -eq 10) {
        $headerEnd = $i
        break
      }
    }
    if ($headerEnd -lt 0 -and $raw.Length -gt 65536) { throw "Request headers too large." }
  }
  $headerText = [System.Text.Encoding]::ASCII.GetString($bytes, 0, $headerEnd)
  $body = New-Object System.IO.MemoryStream
  $already = $bytes.Length - ($headerEnd + 4)
  if ($already -gt 0) { $body.Write($bytes, $headerEnd + 4, $already) }
  $length = 0
  foreach ($line in ($headerText -split "`r`n")) {
    if ($line -like "Content-Length:*") {
      $length = [int]($line.Substring($line.IndexOf(":") + 1).Trim())
    }
  }
  if ($length -gt 2MB) { throw "Request body too large." }
  while ($body.Length -lt $length) {
    $need = [Math]::Min($buffer.Length, $length - $body.Length)
    $read = $stream.Read($buffer, 0, $need)
    if ($read -le 0) { break }
    $body.Write($buffer, 0, $read)
  }
  return @{ Header = $headerText; Body = $body.ToArray() }
}

function Invoke-McpPost([string]$body, [string]$sessionId) {
  $mcpUrl = "https://mygrocerypal.co.uk/api/mcp"
  $req = [System.Net.HttpWebRequest]::Create($mcpUrl)
  $req.Method = "POST"
  $req.ContentType = "application/json"
  $req.Accept = "application/json, text/event-stream"
  $req.UserAgent = "GroceryPriceFinder/3.0"
  $req.Timeout = 60000
  if ($sessionId) { $req.Headers.Add("mcp-session-id", $sessionId) }
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
  $req.ContentLength = $bytes.Length
  $s = $req.GetRequestStream()
  $s.Write($bytes, 0, $bytes.Length)
  $s.Close()
  $resp = $req.GetResponse()
  $reader = New-Object IO.StreamReader($resp.GetResponseStream())
  $text = $reader.ReadToEnd()
  $reader.Close()
  $newSession = $resp.Headers["mcp-session-id"]
  if (-not $newSession) { $newSession = $resp.Headers["Mcp-Session-Id"] }
  $resp.Close()
  return @{ Text = $text; Session = $newSession }
}

function Invoke-MyGroceryPalTool([string]$toolName, [string]$argumentsJson) {
  if ([string]::IsNullOrWhiteSpace($argumentsJson) -or $argumentsJson -eq "null") {
    $argumentsJson = "{}"
  }
  $toolJson = ($toolName | ConvertTo-Json -Compress)
  $initBody = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"GroceryPriceFinder","version":"3.0"}}}'
  $init = Invoke-McpPost $initBody $null
  $session = $init.Session
  if (-not $session) { throw "MyGroceryPal did not return an MCP session." }

  try {
    [void](Invoke-McpPost '{"jsonrpc":"2.0","method":"notifications/initialized"}' $session)
  } catch {
    # notifications may return empty
  }

  $callBody = "{`"jsonrpc`":`"2.0`",`"id`":2,`"method`":`"tools/call`",`"params`":{`"name`":$toolJson,`"arguments`":$argumentsJson}}"
  $call = Invoke-McpPost $callBody $session
  return $call.Text
}

try {
  while ($true) {
    $client = $listener.AcceptTcpClient()
    try {
      $stream = $client.GetStream()
      $request = Read-HttpRequest $stream
      if (-not $request) { continue }
      $first = ($request.Header -split "`r`n")[0]
      $parts = $first.Split(" ")
      $method = if ($parts.Length -ge 1) { $parts[0] } else { "GET" }
      $target = if ($parts.Length -ge 2) { $parts[1] } else { "/" }
      $splitAt = $target.IndexOf("?")
      if ($splitAt -ge 0) { $target = $target.Substring(0, $splitAt) }
      $rawPath = [System.Uri]::UnescapeDataString($target)

      if ($method -eq "OPTIONS") {
        $opt = "HTTP/1.1 204 No Content`r`nAccess-Control-Allow-Origin: *`r`nAccess-Control-Allow-Methods: GET, POST, OPTIONS`r`nAccess-Control-Allow-Headers: Content-Type`r`nContent-Length: 0`r`nConnection: close`r`n`r`n"
        $bytes = [System.Text.Encoding]::ASCII.GetBytes($opt)
        $stream.Write($bytes, 0, $bytes.Length)
        continue
      }

      if ($method -eq "GET" -and $rawPath -eq "/api/health") {
        $ok = '{"ok":true,"service":"grocery-serve","mgp":true}'
        Send-Response $stream "200 OK" "application/json; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes($ok))
        continue
      }

      if ($method -eq "POST" -and $rawPath -eq "/api/mgp") {
        try {
          $payloadText = [System.Text.Encoding]::UTF8.GetString($request.Body)
          $payload = $payloadText | ConvertFrom-Json
          $toolName = [string]$payload.tool
          if (-not $toolName) { throw "Missing tool name." }
          $argJson = "{}"
          if ($null -ne $payload.arguments) {
            $argJson = ($payload.arguments | ConvertTo-Json -Compress -Depth 10)
            if ([string]::IsNullOrWhiteSpace($argJson) -or $argJson -eq "null") { $argJson = "{}" }
          }
          $raw = Invoke-MyGroceryPalTool $toolName $argJson
          Send-Response $stream "200 OK" "application/json; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes($raw))
        } catch {
          $msg = $_.Exception.Message
          if ($_.Exception.InnerException) { $msg = $_.Exception.InnerException.Message }
          $err = @{ ok = $false; error = $msg } | ConvertTo-Json -Compress
          Send-Response $stream "502 Bad Gateway" "application/json; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes($err))
        }
        continue
      }

      if ($rawPath -eq "/") { $rawPath = "/grocery-prices.html" }
      $relative = $rawPath.TrimStart("/").Replace("/", "\")
      $file = [System.IO.Path]::GetFullPath((Join-Path $rootFull $relative))
      if (-not $file.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        Send-Response $stream "403 Forbidden" "text/plain; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes("Forbidden"))
      } elseif (Test-Path -LiteralPath $file -PathType Leaf) {
        $ext = [System.IO.Path]::GetExtension($file).ToLowerInvariant()
        $type = $types[$ext]
        if (-not $type) { $type = "application/octet-stream" }
        Send-Response $stream "200 OK" $type ([System.IO.File]::ReadAllBytes($file))
      } else {
        Send-Response $stream "404 Not Found" "text/plain; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes("Not found"))
      }
    } catch {
      Write-Host $_
    } finally {
      $client.Close()
    }
  }
} finally {
  $listener.Stop()
}
