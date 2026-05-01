#Requires -RunAsAdministrator
<#
.SYNOPSIS
    IIS Setup Script for Shiny Reverse Proxy

.DESCRIPTION
    This script checks for and configures the required IIS modules to run a reverse proxy
    for a Python Shiny application served by uvicorn. It handles:
    - WebSocket Protocol feature (server-level)
    - URL Rewrite Module 2.1
    - Application Request Routing (ARR) 3.0

    The script is idempotent and safe to run multiple times.

.NOTES
    Must be run as Administrator.
    URL Rewrite and ARR require manual MSI/WebPI installation if not present.
#>

# ============================================================================
# Section 1: Administrator Check
# ============================================================================
# IIS configuration requires elevated privileges. Exit early if not running
# as Administrator to avoid confusing partial-failure states.

$currentPrincipal = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent()
)

if (-not $currentPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host "ERROR: This script must be run as Administrator." -ForegroundColor Red
    Write-Host "Right-click PowerShell and select 'Run as Administrator', then try again." -ForegroundColor Yellow
    exit 1
}

Write-Host "Running as Administrator - OK" -ForegroundColor Green
Write-Host ""

# ============================================================================
# Section 2: Enable WebSocket Protocol Feature
# ============================================================================
# The WebSocket Protocol feature must be enabled at the IIS server level so that
# ARR can proxy WebSocket upgrade requests. Note: we disable the WebSocket module
# at the *site* level in web.config, but the server-level feature must be present.

Write-Host "--- Checking WebSocket Protocol Feature ---" -ForegroundColor Cyan

$wsInstalled = $false

# Detect whether we're on Windows Server or Windows Desktop (client).
# Windows Server uses Install-WindowsFeature; Desktop uses Enable-WindowsOptionalFeature.
$osInfo = Get-CimInstance -ClassName Win32_OperatingSystem
$isServer = $osInfo.ProductType -ne 1  # ProductType 1 = Workstation

if ($isServer) {
    # Windows Server: use Install-WindowsFeature
    $feature = Get-WindowsFeature -Name Web-WebSockets -ErrorAction SilentlyContinue
    if ($null -eq $feature) {
        Write-Host "WARNING: Could not query Web-WebSockets feature." -ForegroundColor Yellow
    } elseif ($feature.Installed) {
        Write-Host "WebSocket Protocol feature is already installed." -ForegroundColor Green
        $wsInstalled = $true
    } else {
        Write-Host "Installing WebSocket Protocol feature..." -ForegroundColor Yellow
        try {
            Install-WindowsFeature -Name Web-WebSockets -ErrorAction Stop | Out-Null
            Write-Host "WebSocket Protocol feature installed successfully." -ForegroundColor Green
            $wsInstalled = $true
        } catch {
            Write-Host "ERROR: Failed to install WebSocket Protocol feature: $_" -ForegroundColor Red
        }
    }
} else {
    # Windows Desktop (10/11): use Enable-WindowsOptionalFeature
    $feature = Get-WindowsOptionalFeature -Online -FeatureName IIS-WebSockets -ErrorAction SilentlyContinue
    if ($null -eq $feature) {
        Write-Host "WARNING: Could not query IIS-WebSockets feature. Is IIS installed?" -ForegroundColor Yellow
    } elseif ($feature.State -eq "Enabled") {
        Write-Host "WebSocket Protocol feature is already enabled." -ForegroundColor Green
        $wsInstalled = $true
    } else {
        Write-Host "Enabling WebSocket Protocol feature..." -ForegroundColor Yellow
        try {
            Enable-WindowsOptionalFeature -Online -FeatureName IIS-WebSockets -NoRestart -ErrorAction Stop | Out-Null
            Write-Host "WebSocket Protocol feature enabled successfully." -ForegroundColor Green
            $wsInstalled = $true
        } catch {
            Write-Host "ERROR: Failed to enable WebSocket Protocol feature: $_" -ForegroundColor Red
        }
    }
}

if (-not $wsInstalled) {
    Write-Host "WARNING: WebSocket Protocol feature could not be verified. Continuing..." -ForegroundColor Yellow
}

Write-Host ""

# ============================================================================
# Section 3: Check for URL Rewrite Module 2.1
# ============================================================================
# The URL Rewrite Module is required for defining inbound rewrite rules that
# forward traffic to the uvicorn backend. It is installed via MSI/WebPI and
# cannot be installed through PowerShell features alone.

Write-Host "--- Checking URL Rewrite Module 2.1 ---" -ForegroundColor Cyan

$urlRewriteInstalled = $false

# Check the registry for URL Rewrite Module installation
$urlRewritePaths = @(
    "HKLM:\SOFTWARE\Microsoft\IIS Extensions\URL Rewrite",
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{08F0318A-D113-4CF0-993E-50F191D397BE}",
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{624F7C09-CD49-4A50-9F4E-E0E2A17B1F64}"
)

foreach ($path in $urlRewritePaths) {
    if (Test-Path $path) {
        $urlRewriteInstalled = $true
        break
    }
}

# Also check if the URL Rewrite module is registered in IIS
if (-not $urlRewriteInstalled) {
    $rewriteDll = Join-Path $env:SystemRoot "System32\inetsrv\rewrite.dll"
    if (Test-Path $rewriteDll) {
        $urlRewriteInstalled = $true
    }
}

if ($urlRewriteInstalled) {
    Write-Host "URL Rewrite Module is installed." -ForegroundColor Green
} else {
    Write-Host "URL Rewrite Module 2.1 is NOT installed." -ForegroundColor Red
    Write-Host ""
    Write-Host "Please install it manually:" -ForegroundColor Yellow
    Write-Host "  Download: https://www.iis.net/downloads/microsoft/url-rewrite" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "  Installation options:" -ForegroundColor Yellow
    Write-Host "    1. Download and run the MSI installer from the link above" -ForegroundColor Yellow
    Write-Host "    2. Or use Web Platform Installer (WebPI):" -ForegroundColor Yellow
    Write-Host "       WebpiCmd.exe /Install /Products:UrlRewrite2" -ForegroundColor Yellow
    Write-Host ""
}

Write-Host ""

# ============================================================================
# Section 4: Check for Application Request Routing (ARR) 3.0
# ============================================================================
# ARR is the module that enables IIS to act as a reverse proxy. It depends on
# the URL Rewrite Module. Like URL Rewrite, it is installed via MSI/WebPI.

Write-Host "--- Checking Application Request Routing 3.0 ---" -ForegroundColor Cyan

$arrInstalled = $false

# Check the registry for ARR installation
$arrPaths = @(
    "HKLM:\SOFTWARE\Microsoft\IIS Extensions\Application Request Routing",
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\{49EB75D5-E58A-4B0A-A180-E138A7BE45C4}"
)

foreach ($path in $arrPaths) {
    if (Test-Path $path) {
        $arrInstalled = $true
        break
    }
}

# Also check if the ARR module DLL exists
if (-not $arrInstalled) {
    $arrDll = Join-Path $env:SystemRoot "System32\inetsrv\arr.dll"
    if (Test-Path $arrDll) {
        $arrInstalled = $true
    }
}

if ($arrInstalled) {
    Write-Host "Application Request Routing is installed." -ForegroundColor Green
} else {
    Write-Host "Application Request Routing 3.0 is NOT installed." -ForegroundColor Red
    Write-Host ""
    Write-Host "Please install it manually:" -ForegroundColor Yellow
    Write-Host "  Download: https://www.iis.net/downloads/microsoft/application-request-routing" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "  Installation options:" -ForegroundColor Yellow
    Write-Host "    1. Download and run the MSI installer from the link above" -ForegroundColor Yellow
    Write-Host "    2. Or use Web Platform Installer (WebPI):" -ForegroundColor Yellow
    Write-Host "       WebpiCmd.exe /Install /Products:ARRv3_0" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "  Note: ARR requires URL Rewrite Module to be installed first." -ForegroundColor Yellow
    Write-Host ""
}

Write-Host ""

# ============================================================================
# Section 5: Configure ARR Proxy Settings (Server-Level)
# ============================================================================
# ARR must be configured at the IIS server level to enable reverse proxy
# functionality. These settings apply globally and allow IIS to forward
# requests to backend servers (uvicorn on port 8000).
#
# Settings configured:
#   - proxy enabled = true (activates reverse proxy)
#   - preserveHostHeader = true (backend sees original Host header)
#   - timeout = 120 seconds (accommodates slow yfinance API calls)
#   - responseBufferLimit = 0 (disables buffering for streaming/WebSocket support)

Write-Host "--- Configuring ARR Proxy Settings (Server-Level) ---" -ForegroundColor Cyan

if ($arrInstalled) {
    try {
        Import-Module WebAdministration -ErrorAction Stop

        # Enable the proxy at the server level
        Set-WebConfigurationProperty -pspath 'MACHINE/WEBROOT/APPHOST' `
            -filter "system.webServer/proxy" `
            -name "enabled" `
            -value "True" -ErrorAction Stop
        Write-Host "  Proxy enabled: True" -ForegroundColor Green

        # Preserve the original Host header so the backend receives it correctly
        Set-WebConfigurationProperty -pspath 'MACHINE/WEBROOT/APPHOST' `
            -filter "system.webServer/proxy" `
            -name "preserveHostHeader" `
            -value "True" -ErrorAction Stop
        Write-Host "  preserveHostHeader: True" -ForegroundColor Green

        # Set timeout to 120 seconds to accommodate slow yfinance API calls
        Set-WebConfigurationProperty -pspath 'MACHINE/WEBROOT/APPHOST' `
            -filter "system.webServer/proxy" `
            -name "timeout" `
            -value "00:02:00" -ErrorAction Stop
        Write-Host "  timeout: 00:02:00 (120 seconds)" -ForegroundColor Green

        # Disable response buffering for streaming and WebSocket support
        Set-WebConfigurationProperty -pspath 'MACHINE/WEBROOT/APPHOST' `
            -filter "system.webServer/proxy" `
            -name "responseBufferLimit" `
            -value 0 -ErrorAction Stop
        Write-Host "  responseBufferLimit: 0 (disabled)" -ForegroundColor Green

        Write-Host ""
        Write-Host "ARR proxy settings configured successfully." -ForegroundColor Green
    } catch {
        Write-Host "ERROR: Failed to configure ARR proxy settings." -ForegroundColor Red
        Write-Host "  $_" -ForegroundColor Red
        Write-Host ""
        Write-Host "  You may need to configure these settings manually in IIS Manager:" -ForegroundColor Yellow
        Write-Host "    1. Open IIS Manager" -ForegroundColor Yellow
        Write-Host "    2. Select the server node (top level)" -ForegroundColor Yellow
        Write-Host "    3. Double-click 'Application Request Routing Cache'" -ForegroundColor Yellow
        Write-Host "    4. Click 'Server Proxy Settings' in the Actions pane" -ForegroundColor Yellow
        Write-Host "    5. Check 'Enable proxy'" -ForegroundColor Yellow
        Write-Host "    6. Set Time-out to 120 seconds" -ForegroundColor Yellow
        Write-Host "    7. Set Response buffer threshold to 0" -ForegroundColor Yellow
        Write-Host "    8. Check 'Preserve host header'" -ForegroundColor Yellow
    }
} else {
    Write-Host "  SKIPPED: ARR is not installed. Install ARR first, then re-run this script." -ForegroundColor Yellow
}

Write-Host ""

# ============================================================================
# Section 6: Create IIS Site and Binding Configuration
# ============================================================================
# Create the IIS site that will serve as the reverse proxy entry point.
# The site binds on port 80 and uses the web.config in the script directory
# to route traffic to the uvicorn backend on port 8000.
#
# The application pool is set to "No Managed Code" since we are only proxying
# requests and not running any .NET application code.

Write-Host "--- Configuring IIS Site ---" -ForegroundColor Cyan

# Configurable variables
$siteName = "ShinyStockExplorer"
$sitePort = 80
$physicalPath = $PSScriptRoot

$siteCreated = $false

try {
    Import-Module WebAdministration -ErrorAction Stop

    $existingSite = Get-Website -Name $siteName -ErrorAction SilentlyContinue

    if ($null -ne $existingSite) {
        Write-Host "Site '$siteName' already exists. No changes needed." -ForegroundColor Green
        $siteCreated = $true
    } else {
        # Stop Default Web Site if it's running on the same port to avoid binding conflicts
        $defaultSite = Get-Website -Name "Default Web Site" -ErrorAction SilentlyContinue
        if ($null -ne $defaultSite -and $defaultSite.State -eq "Started") {
            $defaultBindings = $defaultSite.Bindings.Collection | Where-Object { $_.bindingInformation -like "*:${sitePort}:*" -or $_.bindingInformation -eq "*:${sitePort}:" }
            if ($null -ne $defaultBindings) {
                Write-Host "  Stopping 'Default Web Site' to free port $sitePort..." -ForegroundColor Yellow
                Stop-Website -Name "Default Web Site" -ErrorAction SilentlyContinue
                Write-Host "  Default Web Site stopped." -ForegroundColor Green
            }
        }

        # Create a dedicated application pool with No Managed Code
        $appPoolName = $siteName
        $existingPool = Get-Item "IIS:\AppPools\$appPoolName" -ErrorAction SilentlyContinue
        if ($null -eq $existingPool) {
            Write-Host "  Creating application pool '$appPoolName'..." -ForegroundColor Yellow
            New-Item "IIS:\AppPools\$appPoolName" -ErrorAction Stop | Out-Null
            Set-ItemProperty "IIS:\AppPools\$appPoolName" -Name "managedRuntimeVersion" -Value "" -ErrorAction Stop
            Write-Host "  Application pool created (No Managed Code)." -ForegroundColor Green
        } else {
            # Ensure existing pool is set to No Managed Code
            Set-ItemProperty "IIS:\AppPools\$appPoolName" -Name "managedRuntimeVersion" -Value "" -ErrorAction Stop
            Write-Host "  Application pool '$appPoolName' already exists, verified No Managed Code." -ForegroundColor Green
        }

        # Create the IIS site
        Write-Host "  Creating site '$siteName' on port $sitePort..." -ForegroundColor Yellow
        New-Website -Name $siteName `
            -PhysicalPath $physicalPath `
            -Port $sitePort `
            -IPAddress "*" `
            -ApplicationPool $appPoolName `
            -ErrorAction Stop | Out-Null
        Write-Host "  Site '$siteName' created successfully." -ForegroundColor Green
        $siteCreated = $true
    }

    # Copy web.config to the physical path if not already present
    $webConfigSource = Join-Path $PSScriptRoot "web.config"
    $webConfigDest = Join-Path $physicalPath "web.config"

    if (Test-Path $webConfigSource) {
        if ($webConfigSource -ne $webConfigDest) {
            Copy-Item -Path $webConfigSource -Destination $webConfigDest -Force -ErrorAction Stop
            Write-Host "  web.config copied to site physical path." -ForegroundColor Green
        } else {
            Write-Host "  web.config is already in the site physical path." -ForegroundColor Green
        }
    } else {
        Write-Host "  WARNING: web.config not found in script directory ($PSScriptRoot)." -ForegroundColor Yellow
        Write-Host "  Ensure web.config is placed in: $physicalPath" -ForegroundColor Yellow
    }

    Write-Host ""
    Write-Host "IIS site configuration complete." -ForegroundColor Green
} catch {
    Write-Host "ERROR: Failed to configure IIS site." -ForegroundColor Red
    Write-Host "  $_" -ForegroundColor Red
    Write-Host ""
    Write-Host "  You may need to configure the site manually in IIS Manager:" -ForegroundColor Yellow
    Write-Host "    1. Open IIS Manager" -ForegroundColor Yellow
    Write-Host "    2. Right-click 'Sites' and select 'Add Website'" -ForegroundColor Yellow
    Write-Host "    3. Site name: $siteName" -ForegroundColor Yellow
    Write-Host "    4. Physical path: $physicalPath" -ForegroundColor Yellow
    Write-Host "    5. Binding: HTTP, port $sitePort, All Unassigned" -ForegroundColor Yellow
    Write-Host "    6. Application pool: Set to 'No Managed Code'" -ForegroundColor Yellow
}

Write-Host ""

# ============================================================================
# Section 7: Summary
# ============================================================================

Write-Host "--- Summary ---" -ForegroundColor Cyan

$allGood = $true

if ($wsInstalled) {
    Write-Host "  [OK] WebSocket Protocol feature" -ForegroundColor Green
} else {
    Write-Host "  [!!] WebSocket Protocol feature - needs attention" -ForegroundColor Yellow
    $allGood = $false
}

if ($urlRewriteInstalled) {
    Write-Host "  [OK] URL Rewrite Module 2.1" -ForegroundColor Green
} else {
    Write-Host "  [MISSING] URL Rewrite Module 2.1 - install manually (see above)" -ForegroundColor Red
    $allGood = $false
}

if ($arrInstalled) {
    Write-Host "  [OK] Application Request Routing 3.0" -ForegroundColor Green
} else {
    Write-Host "  [MISSING] Application Request Routing 3.0 - install manually (see above)" -ForegroundColor Red
    $allGood = $false
}

if ($siteCreated) {
    Write-Host "  [OK] IIS Site '$siteName' on port $sitePort" -ForegroundColor Green
} else {
    Write-Host "  [!!] IIS Site '$siteName' - needs attention (see above)" -ForegroundColor Yellow
    $allGood = $false
}

Write-Host ""

if ($allGood) {
    Write-Host "All prerequisites are installed and configured. The site is ready." -ForegroundColor Green
    Write-Host "Start uvicorn with: shiny run app.py" -ForegroundColor Cyan
    Write-Host "Then access the application at: http://localhost:$sitePort/" -ForegroundColor Cyan
} else {
    Write-Host "Some items need attention. Please resolve the issues above and re-run this script." -ForegroundColor Yellow
}
