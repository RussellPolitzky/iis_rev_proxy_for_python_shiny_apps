#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Configures IIS as a reverse proxy for the Python Shiny application with working WebSocket.

.DESCRIPTION
    This script sets up IIS to reverse-proxy to uvicorn on port 8000.
    
    The key insight: IIS/ARR strips the Sec-WebSocket-Extensions response header, breaking
    permessage-deflate negotiation. The fix is to start uvicorn with --ws-per-message-deflate false
    so compression is never negotiated in the first place.
    
    This script handles the IIS side:
    1. Enables ARR proxy at server level
    2. Removes conflicting rules from applicationHost.config
    3. Ensures the ShinyStockExplorer site is running on port 80
    4. The web.config in the site's physical path handles the rewrite rule
    
    After running this script, start uvicorn with:
      .venv\Scripts\python.exe -m uvicorn app:app --host 127.0.0.1 --port 8000 --ws-per-message-deflate false
#>

Import-Module WebAdministration -ErrorAction Stop

$siteName = "ShinyStockExplorer"

Write-Host "=== Configuring IIS Reverse Proxy for Shiny ===" -ForegroundColor Cyan
Write-Host ""

# Step 1: Configure ARR proxy
Write-Host "Step 1: Configuring ARR proxy settings..." -ForegroundColor Yellow
try {
    Set-WebConfigurationProperty -pspath 'MACHINE/WEBROOT/APPHOST' -filter "system.webServer/proxy" -name "enabled" -value "True"
    Set-WebConfigurationProperty -pspath 'MACHINE/WEBROOT/APPHOST' -filter "system.webServer/proxy" -name "preserveHostHeader" -value "True"
    Set-WebConfigurationProperty -pspath 'MACHINE/WEBROOT/APPHOST' -filter "system.webServer/proxy" -name "timeout" -value "00:02:00"
    Set-WebConfigurationProperty -pspath 'MACHINE/WEBROOT/APPHOST' -filter "system.webServer/proxy" -name "responseBufferLimit" -value 0
    Write-Host "  ARR proxy configured." -ForegroundColor Green
} catch {
    Write-Host "  Error: $_" -ForegroundColor Red
}

# Step 2: Clean up applicationHost.config
Write-Host ""
Write-Host "Step 2: Removing conflicting config from applicationHost.config..." -ForegroundColor Yellow

$appHostPath = "$env:SystemRoot\System32\inetsrv\config\applicationHost.config"
try {
    [xml]$appHost = Get-Content $appHostPath -ErrorAction Stop
    $modified = $false
    
    $locations = $appHost.configuration.location | Where-Object { $_.path -eq $siteName }
    if ($locations) {
        $rewrite = $locations.'system.webServer'.rewrite
        if ($rewrite) {
            # Remove allowedServerVariables (causes duplicates)
            $allowedVars = $rewrite.allowedServerVariables
            if ($allowedVars) {
                $rewrite.RemoveChild($allowedVars) | Out-Null
                $modified = $true
                Write-Host "  Removed location-level allowedServerVariables." -ForegroundColor Green
            }
            # Remove rules (we use web.config instead)
            $rules = $rewrite.rules
            if ($rules) {
                $rewrite.RemoveChild($rules) | Out-Null
                $modified = $true
                Write-Host "  Removed location-level rewrite rules." -ForegroundColor Green
            }
        }
    }
    
    if ($modified) {
        $appHost.Save($appHostPath)
        Write-Host "  applicationHost.config saved." -ForegroundColor Green
    } else {
        Write-Host "  No conflicting config found." -ForegroundColor Green
    }
} catch {
    Write-Host "  Error: $_" -ForegroundColor Red
}

# Step 3: Ensure site is running
Write-Host ""
Write-Host "Step 3: Ensuring site is running..." -ForegroundColor Yellow
Stop-Website -Name "Default Web Site" -ErrorAction SilentlyContinue
Start-Website -Name $siteName -ErrorAction SilentlyContinue
Write-Host "  $siteName started, Default Web Site stopped." -ForegroundColor Green

# Step 4: Recycle
Write-Host ""
Write-Host "Step 4: Recycling app pool..." -ForegroundColor Yellow
Restart-WebAppPool -Name $siteName -ErrorAction SilentlyContinue
Write-Host "  Done." -ForegroundColor Green

Write-Host ""
Write-Host "=== IIS Configuration Complete ===" -ForegroundColor Green
Write-Host ""
Write-Host "Now start uvicorn with WebSocket compression disabled:" -ForegroundColor Cyan
Write-Host '  .venv\Scripts\python.exe -m uvicorn app:app --host 127.0.0.1 --port 8000 --ws-per-message-deflate false --root-path /stock_explorer' -ForegroundColor White
Write-Host ""
Write-Host "Then open http://localhost/stock_explorer/ in your browser." -ForegroundColor Cyan
