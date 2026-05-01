# IIS Reverse Proxy for Python Shiny: Diagnostic Report & Setup Guide

## Executive Summary

IIS with Application Request Routing (ARR) can successfully reverse-proxy a Python Shiny application, including WebSocket traffic, but requires a specific configuration to work around a bug in IIS's WebSocket module.

**The problem:** IIS strips the `Sec-WebSocket-Extensions: permessage-deflate` response header during WebSocket proxying. The backend (uvicorn) still thinks compression was negotiated and sends compressed frames. The browser doesn't expect compression and closes the connection with code 1006.

**The fix:** Start uvicorn with `--ws-per-message-deflate false` to disable WebSocket compression on the backend. IIS then has nothing to strip, and both sides agree on uncompressed frames.

---

## Complete Setup Instructions (Windows Server 2022)

### Prerequisites

- Windows Server 2022 with IIS installed
- Python 3.12+ with a virtual environment containing the Shiny app
- Administrator access

### Step 1: Install IIS Role and Features

Open PowerShell as Administrator:

```powershell
# Install IIS with required features
Install-WindowsFeature -Name Web-Server -IncludeManagementTools
Install-WindowsFeature -Name Web-WebSockets
```

The **WebSocket Protocol** feature must be installed at the server level. This enables ARR to proxy WebSocket upgrade requests. (We do NOT disable it at the site level — see "Why Not" section below.)

### Step 2: Install URL Rewrite Module 2.1

Download and install from: https://www.iis.net/downloads/microsoft/url-rewrite

Or via Web Platform Installer:
```powershell
WebpiCmd.exe /Install /Products:UrlRewrite2
```

Or download the MSI directly:
- x64: https://download.microsoft.com/download/1/2/8/128E2E22-C1B9-44A4-BE2A-5859ED1D4592/rewrite_amd64_en-US.msi

Verify installation:
```powershell
Test-Path "$env:SystemRoot\System32\inetsrv\rewrite.dll"
# Should return True
```

### Step 3: Install Application Request Routing (ARR) 3.0

Download and install from: https://www.iis.net/downloads/microsoft/application-request-routing

Or via Web Platform Installer:
```powershell
WebpiCmd.exe /Install /Products:ARRv3_0
```

Verify installation:
```powershell
Test-Path "$env:ProgramFiles\IIS\Application Request Routing\requestRouter.dll"
# Should return True
```

### Step 4: Enable ARR Proxy at Server Level

Run in PowerShell as Administrator:

```powershell
Import-Module WebAdministration

# Enable the reverse proxy functionality
Set-WebConfigurationProperty -pspath 'MACHINE/WEBROOT/APPHOST' `
    -filter "system.webServer/proxy" -name "enabled" -value "True"

# Preserve the original Host header (important for Shiny URL generation)
Set-WebConfigurationProperty -pspath 'MACHINE/WEBROOT/APPHOST' `
    -filter "system.webServer/proxy" -name "preserveHostHeader" -value "True"

# Set timeout to 120 seconds (yfinance API calls can be slow)
Set-WebConfigurationProperty -pspath 'MACHINE/WEBROOT/APPHOST' `
    -filter "system.webServer/proxy" -name "timeout" -value "00:02:00"

# Disable response buffering (needed for streaming/WebSocket)
Set-WebConfigurationProperty -pspath 'MACHINE/WEBROOT/APPHOST' `
    -filter "system.webServer/proxy" -name "responseBufferLimit" -value 0
```

Alternatively, in IIS Manager:
1. Select the server node (top level)
2. Double-click "Application Request Routing Cache"
3. Click "Server Proxy Settings" in the Actions pane
4. Check "Enable proxy"
5. Set Time-out to 120 seconds
6. Set Response buffer threshold to 0
7. Check "Preserve host header"
8. Click Apply

### Step 5: Create the IIS Site

```powershell
Import-Module WebAdministration

$siteName = "ShinyStockExplorer"
$physicalPath = "C:\path\to\your\shiny\app"  # Directory containing web.config and app.py
$sitePort = 80

# Stop Default Web Site to free port 80
Stop-Website -Name "Default Web Site" -ErrorAction SilentlyContinue

# Create application pool (No Managed Code - we're only proxying)
New-Item "IIS:\AppPools\$siteName" -ErrorAction SilentlyContinue | Out-Null
Set-ItemProperty "IIS:\AppPools\$siteName" -Name "managedRuntimeVersion" -Value ""

# Create the website
New-Website -Name $siteName -PhysicalPath $physicalPath -Port $sitePort `
    -IPAddress "*" -ApplicationPool $siteName -ErrorAction SilentlyContinue | Out-Null

# Start the site
Start-Website -Name $siteName
```

### Step 6: Create the web.config

Place this file in the site's physical path (the same directory as `app.py`):

```xml
<?xml version="1.0" encoding="UTF-8"?>
<configuration>
    <system.webServer>
        <rewrite>
            <rules>
                <rule name="ReverseProxyInboundRule" stopProcessing="true">
                    <match url="^stock_explorer/(.*)" />
                    <action type="Rewrite" url="http://127.0.0.1:8000/{R:1}" appendQueryString="true" />
                </rule>
                <rule name="ReverseProxyInboundRuleNoTrailingSlash" stopProcessing="true">
                    <match url="^stock_explorer$" />
                    <action type="Redirect" url="/stock_explorer/" appendQueryString="true" />
                </rule>
            </rules>
        </rewrite>
        <urlCompression doStaticCompression="false" doDynamicCompression="false" />
        <httpErrors errorMode="Custom">
            <remove statusCode="502" />
            <error statusCode="502" path="errors\502.html" responseMode="File" />
            <remove statusCode="504" />
            <error statusCode="504" path="errors\504.html" responseMode="File" />
        </httpErrors>
    </system.webServer>
</configuration>
```

**How the rules work:**
- The first rule matches any request starting with `stock_explorer/` and forwards the remainder to uvicorn. For example, `http://localhost/stock_explorer/lib/shiny.js` becomes `http://127.0.0.1:8000/lib/shiny.js`.
- The second rule redirects `http://localhost/stock_explorer` (no trailing slash) to `http://localhost/stock_explorer/` so the browser resolves relative URLs correctly.

**Important notes:**
- **No `<webSocket enabled="false"/>`** — contrary to most IIS WebSocket proxy guides, this directive blocks ALL WebSocket upgrades when the rewrite rule is in web.config
- **No `serverVariables` section** — setting `HTTP_SEC_WEBSOCKET_EXTENSIONS` to empty causes uvicorn to reject the request with HTTP 400
- The fix for WebSocket is on the uvicorn side (Step 7), not in web.config
- Other paths on this IIS site (e.g., `/`, `/other-app/`) are NOT affected by these rules

### Step 7: Start uvicorn with WebSocket Compression Disabled

This is the critical step. Start uvicorn with `--ws-per-message-deflate false` and `--root-path /stock_explorer`:

```bash
.venv\Scripts\python.exe -m uvicorn app:app --host 127.0.0.1 --port 8000 --ws-per-message-deflate false --root-path /stock_explorer
```

The `--root-path /stock_explorer` flag tells uvicorn that the app is mounted at a subpath, so it generates correct URLs for static assets and WebSocket connections.

For production, you would run this as a Windows Service (e.g., using NSSM or a systemd-equivalent).

**Why `--ws-per-message-deflate false` is required:** See the "Root Cause" section below.

### Step 8: Verify

Open `http://localhost/stock_explorer/` in a browser. The Shiny application should load with full interactivity — stock data, charts, and reactive updates all working through the IIS reverse proxy.

---

## Root Cause: Why `--ws-per-message-deflate false` Is Required

### The Bug

IIS's WebSocket module (`iiswsock.dll`) does not support the `permessage-deflate` WebSocket extension. When ARR proxies a WebSocket upgrade response from the backend, the IIS WebSocket module strips the `Sec-WebSocket-Extensions` header from the response before it reaches the browser.

This creates a fatal mismatch:

```
1. Browser → IIS:     "Sec-WebSocket-Extensions: permessage-deflate; client_max_window_bits"
2. IIS/ARR → uvicorn: (forwards the header unchanged)
3. uvicorn → IIS/ARR: "Sec-WebSocket-Extensions: permessage-deflate"  (agrees to compress)
4. IIS/ARR → Browser: *** STRIPS the Sec-WebSocket-Extensions header ***
5. Browser thinks:    "No extensions negotiated — frames will be uncompressed"
6. uvicorn thinks:    "permessage-deflate was agreed — I'll send compressed frames"
7. uvicorn sends a compressed WebSocket frame
8. Browser receives compressed data, can't parse it as an uncompressed frame
9. Browser closes connection: code 1006 (abnormal closure)
```

### Why the Fix Works

With `--ws-per-message-deflate false`, uvicorn ignores the browser's compression offer and responds without `Sec-WebSocket-Extensions`. IIS has nothing to strip. Both sides agree: no compression. Frames are sent uncompressed and understood by both parties.

### Evidence

| Test | Result |
|------|--------|
| WebSocket through IIS, uvicorn with deflate **enabled** (default) | 1006 immediate close |
| WebSocket through IIS, uvicorn with deflate **disabled** | Works perfectly |
| WebSocket direct to uvicorn (port 8000), deflate enabled | Works perfectly |
| WebSocket direct to uvicorn (port 8000), deflate disabled | Works perfectly |

The problem is exclusively in IIS's handling of the `Sec-WebSocket-Extensions` response header during proxying.

---

## IIS-Side Approaches That Were Tried and Failed

During investigation, every IIS-native approach to fix this was attempted:

| Approach | Result |
|----------|--------|
| `<webSocket enabled="false"/>` in web.config | Blocks ALL WebSocket upgrades entirely (HTTP 400) |
| `<set name="HTTP_SEC_WEBSOCKET_EXTENSIONS" value="" />` in rewrite rule | Sends empty header to uvicorn → uvicorn rejects with 400: "invalid Sec-WebSocket-Extensions header: expected token at 0" |
| Disable IIS-WebSockets feature at OS level (`Disable-WindowsOptionalFeature`) | ARR cannot proxy WebSocket at all without the feature |
| Rule in applicationHost.config + `<webSocket enabled="false"/>` in web.config | web.config is never read because no w3wp worker process spawns for server-level rules |
| Toggle `preserveHostHeader` | Unrelated to the extension header issue |
| httpPlatformHandler + Node.js proxy | ASP.NET Core Hosting Bundle failed to install; even if it worked, the IIS WebSocket module still interferes |

**Conclusion:** There is no IIS-side configuration that fixes this. The fix must be on the backend (disable compression).

---

## Known Issue in the Community

This is a documented problem affecting any WebSocket backend that negotiates `permessage-deflate` behind IIS/ARR:

- [Python websockets module and IIS as reverse proxy (StackOverflow)](https://stackoverflow.com/questions/73008159/python-websockets-module-and-iis-as-reverse-proxy) — identical symptoms: 101 upgrade succeeds, then immediate 1006 close
- [Proxying Meteor WebSockets through IIS ARR (StackOverflow)](https://stackoverflow.com/questions/34389307/proxying-meteor-websockets-through-iis-arr) — confirms "IIS ARR is removing a header (sec-websocket-extensions)"
- [IIS 8 WebSockets with permessage-deflate (StackOverflow)](https://stackoverflow.com/questions/38933815/iis-8-websockets-with-permessage-deflate) — confirms "IIS does not support any extensions and does not respond with a Sec-WebSocket-Extensions header"
- [allow disabling per-message deflate (uvicorn GitHub #1298)](https://github.com/encode/uvicorn/issues/1298) — the uvicorn issue that led to the `--ws-per-message-deflate` flag

---

## Configuration Summary

### Required Software

| Component | Version | Purpose |
|-----------|---------|---------|
| Windows Server 2022 | — | Host OS |
| IIS 10 | Built-in | Web server / reverse proxy frontend |
| WebSocket Protocol feature | Built-in | Enables ARR to proxy WebSocket upgrades |
| URL Rewrite Module | 2.1+ | Defines inbound rewrite rules |
| Application Request Routing | 3.0+ | Enables IIS to act as a reverse proxy |
| Python | 3.12+ | Runtime for the Shiny app |
| uvicorn | 0.20+ | ASGI server with `--ws-per-message-deflate` flag |

### ARR Server-Level Settings

| Setting | Value | Reason |
|---------|-------|--------|
| proxy.enabled | True | Activates reverse proxy |
| proxy.preserveHostHeader | True | Backend receives original Host header |
| proxy.timeout | 00:02:00 | Accommodates slow API calls (yfinance) |
| proxy.responseBufferLimit | 0 | Disables buffering for streaming/WebSocket |

### web.config

Two inbound rewrite rules: one to proxy requests under `/stock_explorer/` to uvicorn, and one to redirect `/stock_explorer` (no trailing slash) to `/stock_explorer/`. No WebSocket-specific directives needed in web.config — the fix is on the uvicorn side.

### uvicorn Startup Command

```bash
.venv\Scripts\python.exe -m uvicorn app:app --host 127.0.0.1 --port 8000 --ws-per-message-deflate false --root-path /stock_explorer
```

The `--ws-per-message-deflate false` flag is **mandatory** when running behind IIS/ARR.
The `--root-path /stock_explorer` flag tells uvicorn the app is mounted at a subpath.

---

## Troubleshooting

### HTTP 502 Bad Gateway
uvicorn is not running on port 8000. Start it with the command above.

### HTTP 500 URL Rewrite Module Error
- Check that URL Rewrite Module is installed
- Check for duplicate `allowedServerVariables` entries in applicationHost.config (run `fix-websocket.ps1` to clean up)

### WebSocket closes immediately (code 1006)
uvicorn was started WITHOUT `--ws-per-message-deflate false`. Restart it with the flag.

### HTTP 403 Forbidden
The `web.config` references a server variable that isn't registered in `allowedServerVariables`. Remove any `<serverVariables>` section from the rewrite rule in web.config.

### Default Web Site responding instead of ShinyStockExplorer
Both sites are bound to port 80. Stop the Default Web Site:
```powershell
Stop-Website -Name "Default Web Site"
Start-Website -Name "ShinyStockExplorer"
```

### App loads but shows no data (empty value boxes)
WebSocket is failing. Check browser DevTools Network tab for WebSocket connections. If you see 1006 closes, uvicorn needs `--ws-per-message-deflate false`.

---

## Automated Setup Script

The `fix-websocket.ps1` script in this repository automates Steps 4-6 (ARR configuration, site creation, cleanup). Run it as Administrator, then start uvicorn manually with the `--ws-per-message-deflate false` flag.

---

## Architecture

```
Browser (http://localhost/stock_explorer/)
    │
    ▼
IIS + ARR (HTTP.sys → URL Rewrite → ARR proxy)
    │  match: ^stock_explorer/(.*)
    │  rewrite to: http://127.0.0.1:8000/{R:1}
    ▼
uvicorn (--ws-per-message-deflate false --root-path /stock_explorer)
    │
    ▼
Python Shiny App (app.py)
    │
    ▼
Yahoo Finance API (yfinance)
```

Both HTTP and WebSocket traffic flow through the same rewrite rule. ARR handles the WebSocket upgrade transparently — the only requirement is that the backend does not negotiate `permessage-deflate` compression.

---

## Changing the Backend Port

If port 8000 is already in use, you can run uvicorn on any available port. Two places need to be updated:

**1. uvicorn startup command** — change `--port 8000` to your chosen port:
```bash
.venv\Scripts\python.exe -m uvicorn app:app --host 127.0.0.1 --port 9000 --ws-per-message-deflate false --root-path /stock_explorer
```

**2. web.config** — update the rewrite action URL to match:
```xml
<action type="Rewrite" url="http://127.0.0.1:9000/{R:1}" appendQueryString="true" />
```

No other changes are needed. IIS picks up web.config changes automatically (no restart required).

---

## Firewall Considerations

**No firewall changes are needed.** Since uvicorn binds to `127.0.0.1` (loopback), the OS network stack guarantees that only processes on the local machine can connect to port 8000. External traffic cannot reach the loopback address regardless of firewall rules — this is enforced at the TCP/IP stack level, not by the firewall.

The only externally-accessible port is whatever IIS listens on (80 for HTTP, 443 for HTTPS). Windows Firewall already allows inbound traffic to IIS by default when the Web Server role is installed.

---

## Enabling HTTPS

To expose the application at `https://yourserver/stock_explorer/`:

### Option A: Add an HTTPS Binding to the Existing Site

```powershell
Import-Module WebAdministration

# Create a self-signed certificate (for testing) or use your real cert
$cert = New-SelfSignedCertificate -DnsName "yourserver.domain.com" `
    -CertStoreLocation "cert:\LocalMachine\My" -NotAfter (Get-Date).AddYears(5)

# Add HTTPS binding to the site
New-WebBinding -Name "ShinyStockExplorer" -Protocol "https" -Port 443 -IPAddress "*" -SslFlags 0

# Assign the certificate to the binding
$binding = Get-WebBinding -Name "ShinyStockExplorer" -Protocol "https"
$binding.AddSslCertificate($cert.Thumbprint, "My")
```

Or in IIS Manager:
1. Select the ShinyStockExplorer site
2. Click "Bindings..." in the Actions pane
3. Click "Add..."
4. Type: https, Port: 443, SSL certificate: select your certificate
5. Click OK

### Option B: Force HTTPS (Redirect HTTP to HTTPS)

Add a redirect rule to `web.config` BEFORE the proxy rule:

```xml
<rule name="HTTP to HTTPS Redirect" stopProcessing="true">
    <match url="^stock_explorer/(.*)" />
    <conditions>
        <add input="{HTTPS}" pattern="^OFF$" />
    </conditions>
    <action type="Redirect" url="https://{HTTP_HOST}/stock_explorer/{R:1}" redirectType="Permanent" />
</rule>
```

### No Changes Needed to uvicorn

The rewrite rule still forwards to `http://127.0.0.1:8000` — the IIS-to-uvicorn connection stays as plain HTTP on loopback. TLS termination happens at IIS. This is the standard pattern: HTTPS on the public side, HTTP on the internal loopback. There's no security concern because the loopback traffic never leaves the machine.

### Certificate Options

| Scenario | Certificate Source |
|----------|-------------------|
| Internal/dev | `New-SelfSignedCertificate` (browsers will show a warning) |
| Intranet with AD | Enterprise CA — issue a cert from your domain CA |
| Public-facing | Let's Encrypt (via win-acme) or a commercial CA |
