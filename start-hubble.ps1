$ErrorActionPreference='Stop'
Set-Location $PSScriptRoot
if(-not(Get-Command node -ErrorAction SilentlyContinue)){Write-Host 'Node.js 20+ szükséges: https://nodejs.org/' -ForegroundColor Red;exit 1}
Start-Process 'http://localhost:8787'
node server.mjs
