#Requires -Version 5.1
<#
.SYNOPSIS
  ssh-mcp-server one-click installer (single-file bundle).

.DESCRIPTION
  Installs the prebuilt single-file bundle: copies (or downloads) index.mjs,
  creates a .env, registers the server and enables it in settings.local.json.
  Idempotent and upgrade-aware — safe to re-run.

  Upgrade behavior:
    - An existing legacy .env (SSH_DEFAULT_* only) is migrated in place to the
      numbered multi-host format (SSH_HOST_1_*), with a .env.bak backup.
    - If "ssh-mcp-server" is already registered at the top level of
      ~/.claude.json, that entry is updated instead of adding a duplicate to
      ~/.mcp.json.

  Two modes:
    1. Run from a cloned repo — uses the local dist/bundle/index.mjs.
    2. Run standalone (e.g. via iex from GitHub) — downloads the latest
       Release bundle from GitHub.

.EXAMPLE
  # Standalone install (no repo clone, no build):
  powershell -NoProfile -ExecutionPolicy Bypass -Command "iex ((New-Object System.Net.WebClient).DownloadString('https://raw.githubusercontent.com/HW-public/ssh-mcp-server/main/install.ps1'))"

.EXAMPLE
  # From a cloned repo:
  powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
#>
param(
  [string]$InstallDir = $(if ($PSScriptRoot) { Join-Path $PSScriptRoot 'release' } else { Join-Path $env:USERPROFILE 'ssh-mcp-server' }),
  [string]$DownloadUrl = 'https://github.com/HW-public/ssh-mcp-server/releases/latest/download/index.mjs',
  [string]$EnvTemplateUrl = 'https://cdn.jsdelivr.net/gh/HW-public/ssh-mcp-server@main/.env.example',
  [string]$McpConfigPath = (Join-Path $env:USERPROFILE '.mcp.json'),
  [string]$SettingsPath = (Join-Path $env:USERPROFILE '.claude\settings.local.json'),
  [string]$ClaudeConfigPath = (Join-Path $env:USERPROFILE '.claude.json')
)

$ErrorActionPreference = 'Stop'

function Write-JsonNoBom($path, $obj) {
  $json = $obj | ConvertTo-Json -Depth 10
  [System.IO.File]::WriteAllText($path, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Read-JsonOrDefault($path, $defaultObj) {
  if (Test-Path $path) {
    $raw = Get-Content $path -Raw
    if ($raw -and $raw.Trim()) { return ($raw | ConvertFrom-Json) }
  }
  return $defaultObj
}

# --- 0. Preconditions ---------------------------------------------------------
if (-not (Get-Command node -ErrorAction SilentlyContinue)) {
  throw 'Node.js was not found on PATH. Install Node.js 20+ first: https://nodejs.org'
}

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
$target = Join-Path $InstallDir 'index.mjs'

# --- 1. Obtain the single-file bundle ------------------------------------------
$localBundle = $(if ($PSScriptRoot) { Join-Path $PSScriptRoot 'dist\bundle\index.mjs' } else { $null })
if ($localBundle -and (Test-Path $localBundle)) {
  Copy-Item $localBundle $target -Force
  Write-Host "[ok] Copied index.mjs -> $InstallDir" -ForegroundColor Green
} else {
  Write-Host "[..] Downloading bundle from $DownloadUrl"
  Invoke-WebRequest -Uri $DownloadUrl -OutFile $target -UseBasicParsing
  Write-Host "[ok] Downloaded index.mjs -> $InstallDir" -ForegroundColor Green
}

# --- 2. .env ------------------------------------------------------------------
$envFile = Join-Path $InstallDir '.env'
if (-not (Test-Path $envFile)) {
  # Repo mode: prefer the project's real .env (carries actual credentials).
  $realEnv = $(if ($PSScriptRoot) { Join-Path $PSScriptRoot '.env' } else { $null })
  $created = $false
  if ($realEnv -and (Test-Path $realEnv)) {
    Copy-Item $realEnv $envFile
    Write-Host "[ok] Copied SSH credentials from project .env -> $envFile" -ForegroundColor Green
    $created = $true
  } else {
    # Standalone mode: fetch the template from the repo.
    try {
      Invoke-WebRequest -Uri $EnvTemplateUrl -OutFile $envFile -UseBasicParsing
      Write-Host "[ok] Created $envFile from template" -ForegroundColor Yellow
      $created = $true
    } catch {
      New-Item -ItemType File -Path $envFile | Out-Null
    }
  }
  if ($created) {
    Write-Host "     --> fill in your SSH credentials before restarting Claude Code" -ForegroundColor Yellow
  } else {
    Write-Host "[ok] Created empty $envFile -- fill in your SSH credentials" -ForegroundColor Yellow
  }
} else {
  Write-Host "[ok] .env already exists, kept as-is" -ForegroundColor Green

  # --- 2b. Migrate legacy SSH_DEFAULT_* config to multi-host SSH_HOST_1_* ---
  $envLines = Get-Content $envFile
  $hasNumbered = $envLines | Where-Object { $_ -match '^\s*SSH_HOST_\d+_HOST\s*=' }
  $hasLegacy = $envLines | Where-Object { $_ -match '^\s*SSH_DEFAULT_HOST\s*=' }

  if ($hasLegacy -and -not $hasNumbered) {
    Copy-Item $envFile "$envFile.bak" -Force
    $migrated = @()
    $migrated += '# Migrated from legacy SSH_DEFAULT_* format by install.ps1'
    foreach ($line in $envLines) {
      if ($line -match '^\s*SSH_DEFAULT_(\w+)\s*=\s*(.*)$') {
        $key = $Matches[1]
        $value = $Matches[2]
        $migrated += "SSH_HOST_1_$key=$value"
      } elseif ($line.Trim()) {
        $migrated += $line
      }
    }
    [System.IO.File]::WriteAllLines($envFile, $migrated, (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "[ok] Migrated .env from SSH_DEFAULT_* to SSH_HOST_1_* (backup: $envFile.bak)" -ForegroundColor Green
  } elseif ($hasLegacy) {
    Write-Host "[!] .env has both SSH_HOST_N_* and legacy SSH_DEFAULT_*; left unchanged" -ForegroundColor Yellow
  }
}

# --- 3. Register the server (upgrade-aware) -------------------------------------
# If ~/.claude.json already has a top-level ssh-mcp-server entry (a manual or
# previous-version setup), update that one instead of adding a duplicate to
# ~/.mcp.json — two registrations of one server cause tool collisions.
$entry = [pscustomobject]@{
  type    = 'stdio'
  command = 'node'
  args    = @($target)
}

$registeredIn = $null
if (Test-Path $ClaudeConfigPath) {
  $raw = Get-Content $ClaudeConfigPath -Raw
  if ($raw -and $raw.Trim()) {
    $claudeCfg = $raw | ConvertFrom-Json
    $hasEntry = $claudeCfg.mcpServers -and $claudeCfg.mcpServers.PSObject.Properties['ssh-mcp-server']
    if ($hasEntry) {
      Copy-Item $ClaudeConfigPath "$ClaudeConfigPath.bak" -Force
      # Replace the whole entry object (assigning to .Value on an existing
      # NoteProperty is silently ignored in PowerShell 5.1).
      $claudeCfg.mcpServers.PSObject.Properties.Remove('ssh-mcp-server')
      $claudeCfg.mcpServers | Add-Member -NotePropertyName 'ssh-mcp-server' -NotePropertyValue $entry
      $json = $claudeCfg | ConvertTo-Json -Depth 100
      [System.IO.File]::WriteAllText($ClaudeConfigPath, $json, (New-Object System.Text.UTF8Encoding($false)))
      $registeredIn = $ClaudeConfigPath
      Write-Host "[ok] Updated existing ssh-mcp-server entry in $ClaudeConfigPath (backup: $ClaudeConfigPath.bak)" -ForegroundColor Green
    }
  }
}

if (-not $registeredIn) {
  $mcp = Read-JsonOrDefault $McpConfigPath ([pscustomobject]@{ mcpServers = [pscustomobject]@{} })
  if (-not $mcp.mcpServers) {
    $mcp | Add-Member -Force -NotePropertyName mcpServers -NotePropertyValue ([pscustomobject]@{})
  }

  if (Test-Path $McpConfigPath) {
    Copy-Item $McpConfigPath "$McpConfigPath.bak" -Force
  }

  $servers = $mcp.mcpServers
  if ($servers.PSObject.Properties['ssh-mcp-server']) {
    $servers.PSObject.Properties.Remove('ssh-mcp-server')
  }
  $servers | Add-Member -NotePropertyName 'ssh-mcp-server' -NotePropertyValue $entry

  Write-JsonNoBom $McpConfigPath $mcp
  $registeredIn = $McpConfigPath
  Write-Host "[ok] Registered ssh-mcp-server in $McpConfigPath (backup: $McpConfigPath.bak)" -ForegroundColor Green
}

# Drop a stale ssh-mcp-server entry from .mcp.json when .claude.json owns it.
if ($registeredIn -eq $ClaudeConfigPath -and (Test-Path $McpConfigPath)) {
  $rawMcp = Get-Content $McpConfigPath -Raw
  if ($rawMcp -and $rawMcp.Trim()) {
    $staleMcp = $rawMcp | ConvertFrom-Json
    if ($staleMcp.mcpServers -and $staleMcp.mcpServers.PSObject.Properties['ssh-mcp-server']) {
      Copy-Item $McpConfigPath "$McpConfigPath.bak" -Force
      $staleMcp.mcpServers.PSObject.Properties.Remove('ssh-mcp-server')
      Write-JsonNoBom $McpConfigPath $staleMcp
      Write-Host "[ok] Removed duplicate ssh-mcp-server from $McpConfigPath" -ForegroundColor Green
    }
  }

  # enabledMcpjsonServers only governs .mcp.json; drop the now-dangling name.
  if (Test-Path $SettingsPath) {
    $rawSettings = Get-Content $SettingsPath -Raw
    if ($rawSettings -and $rawSettings.Trim()) {
      $staleSettings = $rawSettings | ConvertFrom-Json
      $names = @()
      if ($staleSettings.enabledMcpjsonServers) { $names = @($staleSettings.enabledMcpjsonServers) }
      if ($names -contains 'ssh-mcp-server') {
        Copy-Item $SettingsPath "$SettingsPath.bak" -Force
        $staleSettings.enabledMcpjsonServers = @($names | Where-Object { $_ -ne 'ssh-mcp-server' })
        Write-JsonNoBom $SettingsPath $staleSettings
        Write-Host "[ok] Removed dangling ssh-mcp-server from enabledMcpjsonServers in $SettingsPath" -ForegroundColor Green
      }
    }
  }
}

# --- 4. Enable in settings.local.json (only for .mcp.json registration) ----------
# enabledMcpjsonServers governs .mcp.json servers only; a top-level entry in
# ~/.claude.json is enabled by virtue of being there.
if ($registeredIn -ne $McpConfigPath) {
  Write-Host "[ok] $registeredIn is a user-scope config, no settings enable needed" -ForegroundColor Green
} else {
  $settings = Read-JsonOrDefault $SettingsPath ([pscustomobject]@{})
  $enabled = @()
  if ($settings.enabledMcpjsonServers) {
    $enabled = @($settings.enabledMcpjsonServers)
  }

  if ($enabled -notcontains 'ssh-mcp-server') {
    if (Test-Path $SettingsPath) {
      Copy-Item $SettingsPath "$SettingsPath.bak" -Force
    }
    $enabled += 'ssh-mcp-server'
    if ($settings.PSObject.Properties['enabledMcpjsonServers']) {
      $settings.enabledMcpjsonServers = $enabled
    } else {
      $settings | Add-Member -NotePropertyName enabledMcpjsonServers -NotePropertyValue $enabled
    }
    Write-JsonNoBom $SettingsPath $settings
    Write-Host "[ok] Enabled ssh-mcp-server in $SettingsPath" -ForegroundColor Green
  } else {
    Write-Host "[ok] ssh-mcp-server already enabled in settings" -ForegroundColor Green
  }
}

Write-Host ""
Write-Host "Done. Fill in $envFile (if you haven't), then restart Claude Code." -ForegroundColor Cyan
