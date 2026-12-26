#Requires -Version 7.6
$ErrorActionPreference = 'Stop'
Install-Module Pester -RequiredVersion 6.2.0 -Force -Scope CurrentUser
Import-Module Pester -RequiredVersion 6.2.0 -Force -ErrorAction Stop
Write-Information "PowerShell $($PSVersionTable.PSVersion); Pester $((Get-Module Pester).Version)" -InformationAction Continue
Install-Module Microsoft.Graph.Authentication -RequiredVersion 2.38.0 -Force -Scope CurrentUser
