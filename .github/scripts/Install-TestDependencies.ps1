#Requires -Version 7.6
$ErrorActionPreference = 'Stop'

Install-Module Pester -RequiredVersion 6.2.0 -Force -Scope CurrentUser
Install-Module Microsoft.Graph.Authentication -RequiredVersion 2.42.0 -Force -Scope CurrentUser
