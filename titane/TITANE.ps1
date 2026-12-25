#requires -Version 5.1
<#
.SYNOPSIS
    TITANE - optimiseur Windows 10/11 réversible.
.DESCRIPTION
    Chaque réglage est décrit dans un catalogue (Get-Catalog). Pour chacun, le moteur :
    lit l'état actuel, l'écrit dans un journal, applique, relit pour vérifier.
    -Undo remet exactement les valeurs d'avant (y compris « la valeur n'existait pas »).
    Aucun téléchargement, aucune connexion en dehors du test réseau.
.EXAMPLE
    .\TITANE.ps1 -ProbeOnly        Diagnostic, ne modifie rien
.EXAMPLE
    .\TITANE.ps1 -Quick -DryRun    Montre ce que ferait l'optimisation rapide
.EXAMPLE
    .\TITANE.ps1 -Debloat -DryRun  Montre ce que retirerait le débloat maximum
.EXAMPLE
    .\TITANE.ps1 -Undo             Annule la dernière session
#>
[CmdletBinding()]
param(
    [switch]$Quick,
    [switch]$Debloat,
    [switch]$Advanced,
    [switch]$Toolbox,
    [switch]$ProbeOnly,
    [switch]$Undo,
    [switch]$List,
    [switch]$DryRun,
    [switch]$Yes,
    [switch]$NoRestorePoint,
    [string]$Session,
    [string[]]$Only,
    [string]$Tool
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$script:Version = '1.1.0'
$script:AssumeYes = [bool]$Yes
$script:LastUndone = $null
$script:StateRoot = if ($env:ProgramData) { Join-Path $env:ProgramData 'TITANE' } else { Join-Path ([IO.Path]::GetTempPath()) 'TITANE' }

# ============================================================ Affichage / saisie

function Say([string]$Text = '', [string]$Color = 'Gray') { Write-Host $Text -ForegroundColor $Color }
function Say-Title([string]$Text) { Say; Say "=== $Text ===" 'Cyan' }

function Read-Answer([string]$Prompt) {
    if ([Console]::IsInputRedirected) {
        Write-Host "$Prompt : " -NoNewline
        $line = [Console]::In.ReadLine()
        # Fin de l'entrée : on s'arrête au lieu de boucler dans un menu.
        if ($null -eq $line) { throw 'Entrée terminée, arrêt.' }
        Write-Host $line
        return $line.Trim()
    }
    return ([string](Read-Host $Prompt)).Trim()
}

function Confirm-Step([string]$Question) {
    if ($script:AssumeYes) { return $true }
    return (Read-Answer "$Question [o/N]") -match '^(o|oui|y|yes)$'
}

# ============================================================ Garde-fous

# Services qu'aucun réglage n'a le droit de modifier. Seule exception : la
# catégorie Réparation, qui peut réactiver un service désactivé par un autre outil.
$script:ProtectedServices = @(
    'wuauserv','UsoSvc','BITS','DoSvc','WaaSMedicSvc','TrustedInstaller','msiserver','CryptSvc',
    'AppXSvc','ClipSVC','InstallService','LicenseManager','StateRepository','TokenBroker','wlidsvc','camsvc',
    'Dhcp','Dnscache','nsi','NlaSvc','netprofm','WlanSvc','Wcmsvc','LanmanWorkstation','LanmanServer','iphlpsvc','WinHttpAutoProxySvc',
    'WinDefend','WdNisSvc','SecurityHealthService','wscsvc','mpssvc','BFE',
    'edgeupdate','edgeupdatem','MicrosoftEdgeElevationService','NVDisplay.ContainerLocalSystem','NvContainerLocalSystem',
    'AudioSrv','AudioEndpointBuilder','bthserv','Spooler','WSearch','SysMain','Themes','EventLog','RpcSs','Schedule',
    'XblAuthManager','XblGameSave','XboxNetApiSvc','GamingServices','WpnService','CDPSvc'
)
$script:ProtectedPackages = 'WindowsStore|StorePurchase|DesktopAppInstaller|ScreenSketch|MicrosoftEdge|WebExperience|Win32WebViewHost|NVIDIA|AdvancedMicroDevices|IntelGraphics|Realtek|VCLibs|NET\.Native|UI\.Xaml|WindowsAppRuntime|WinAppRuntime|SecHealthUI|Xbox|GamingApp|GamingServices|Calculator|Photos|Paint|Notepad|Terminal|GetHelp|LanguageExperience|Extension|ShellExperience|StartMenu|Client\.'
$script:ProtectedRegistry = '\\Tcpip|\\Dnscache|\\NlaSvc|\\WlanSvc|\\NetBT|\\Afd|\\Dhcp|Windows Defender|\\WinDefend|WindowsUpdate|EdgeUpdate|Microsoft\\Edge|EdgeWebView|nvlddmkm|NVIDIA|\\Appx|Image File Execution|DeviceGuard|Policies\\System|\\Lsa|SafeBoot|\\Services\\|\\Dsh$'
# Seuls dossiers du Planificateur où une tâche peut être coupée : télémétrie et enquêtes.
$script:AllowedTasks = '^\\Microsoft\\Windows\\(Application Experience|Customer Experience Improvement Program|Feedback\\Siuf)\\$'

function Assert-ChangeAllowed($Tweak, $Change) {
    $why = $null
    switch ($Change.Type) {
        'Svc'  {
            if ($Change.Value -eq 'disabled') { $why = 'désactiver un service est interdit' }
            elseif ($script:ProtectedServices -contains $Change.Name -and $Tweak.Cat -ne 'Reparation') { $why = "service protégé $($Change.Name)" }
        }
        'Appx' { if ($Change.Name -match $script:ProtectedPackages) { $why = "application protégée $($Change.Name)" } }
        'Task' { if ($Change.Path -notmatch $script:AllowedTasks -or $Change.Value -ne 'Disabled') { $why = "tâche protégée $($Change.Path)$($Change.Name)" } }
        'Reg'  { if ($Change.Path -match $script:ProtectedRegistry) { $why = "clé protégée $($Change.Path)" } }
    }
    if ($why) { throw "Garde-fou : $why (réglage $($Tweak.Id))" }
}

# ============================================================ Accès au système

function Invoke-Native([string]$File, [string[]]$Arguments) {
    # Windows PowerShell transforme stderr en erreur bloquante si la préférence est Stop.
    $ErrorActionPreference = 'Continue'
    $out = & $File @Arguments 2>&1 | ForEach-Object { "$_" }
    return [pscustomobject]@{ Code = $LASTEXITCODE; Out = (@($out) -join "`n") }
}

function Open-Hive([string]$Path) {
    $hive, $sub = $Path -split '\\', 2
    $h = switch ($hive) {
        'HKLM' { [Microsoft.Win32.RegistryHive]::LocalMachine }
        'HKCU' { [Microsoft.Win32.RegistryHive]::CurrentUser }
        default { throw "Ruche inconnue : $hive" }
    }
    [pscustomobject]@{ Base = [Microsoft.Win32.RegistryKey]::OpenBaseKey($h, [Microsoft.Win32.RegistryView]::Registry64); Sub = $sub }
}

function Get-RegState([string]$Path, [string]$Name) {
    $h = Open-Hive $Path
    $key = $null
    try {
        $key = $h.Base.OpenSubKey($h.Sub)
        if ($key -and ($key.GetValueNames() -contains $Name)) {
            return [pscustomobject]@{
                Exists = $true
                Kind   = [string]$key.GetValueKind($Name)
                Value  = $key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            }
        }
        return [pscustomobject]@{ Exists = $false; Kind = $null; Value = $null }
    } finally { if ($key) { $key.Dispose() }; $h.Base.Dispose() }
}

function Get-MissingKeys([string]$Path) {
    # Sous-clés à créer, de la plus haute à la plus profonde : -Undo les retirera si elles sont vides.
    $h = Open-Hive $Path
    try {
        $missing = @(); $current = ''
        foreach ($part in $h.Sub -split '\\') {
            $current = if ($current) { "$current\$part" } else { $part }
            $k = $h.Base.OpenSubKey($current)
            if ($k) { $k.Dispose() } else { $missing += (($Path -split '\\', 2)[0] + '\' + $current) }
        }
        return $missing
    } finally { $h.Base.Dispose() }
}

function Set-RegState([string]$Path, [string]$Name, $State) {
    $h = Open-Hive $Path
    $key = $null
    try {
        if ($State.Exists) {
            $key = $h.Base.CreateSubKey($h.Sub)
            $kind = [Microsoft.Win32.RegistryValueKind]$State.Kind
            $value = if ($kind -eq 'DWord') { [int]$State.Value } else { $State.Value }
            $key.SetValue($Name, $value, $kind)
        } else {
            $key = $h.Base.OpenSubKey($h.Sub, $true)
            if ($key) { $key.DeleteValue($Name, $false) }
        }
    } finally { if ($key) { $key.Dispose() }; $h.Base.Dispose() }
}

function Remove-EmptyKeys([string[]]$Paths) {
    if (-not $Paths) { return }
    for ($i = $Paths.Count - 1; $i -ge 0; $i--) {
        $h = Open-Hive $Paths[$i]
        try {
            $k = $h.Base.OpenSubKey($h.Sub)
            if (-not $k) { continue }
            $empty = ($k.ValueCount -eq 0 -and $k.SubKeyCount -eq 0)
            $k.Dispose()
            if ($empty) { $h.Base.DeleteSubKey($h.Sub, $false) }
        } finally { $h.Base.Dispose() }
    }
}

function Get-ServiceMode([string]$Name) {
    $path = "HKLM\SYSTEM\CurrentControlSet\Services\$Name"
    $start = Get-RegState $path 'Start'
    if (-not $start.Exists) { return $null }
    switch ([int]$start.Value) {
        2 { $d = Get-RegState $path 'DelayedAutostart'; if ($d.Exists -and $d.Value -eq 1) { 'delayed-auto' } else { 'auto' } }
        3 { 'demand' }
        4 { 'disabled' }
        default { "autre-$($start.Value)" }
    }
}

function Set-ServiceMode([string]$Name, [string]$Mode) {
    $r = Invoke-Native 'sc.exe' @('config', $Name, 'start=', $Mode)
    if ($r.Code -ne 0) { throw "sc.exe config $Name : code $($r.Code)" }
}

function Get-ActiveScheme {
    $r = Invoke-Native 'powercfg.exe' @('/getactivescheme')
    if ($r.Out -match '[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}') { return $Matches[0] }
    throw "Plan d'alimentation actif illisible"
}

function Test-Scheme([string]$Guid) { (Invoke-Native 'powercfg.exe' @('/list')).Out -match [regex]::Escape($Guid) }

function Get-PowerAc([string]$Scheme, [string]$Sub, [string]$Setting) {
    # Les libellés sont traduits : on lit les deux dernières valeurs hexa (secteur, batterie).
    $r = Invoke-Native 'powercfg.exe' @('/qh', $Scheme, $Sub, $Setting)
    if ($r.Code -ne 0) { return $null }
    $hex = [regex]::Matches($r.Out, '0x([0-9a-fA-F]{8})')
    if ($hex.Count -lt 2) { return $null }
    return [long][Convert]::ToUInt32($hex[$hex.Count - 2].Groups[1].Value, 16)
}

function Set-PowerAc([string]$Scheme, [string]$Sub, [string]$Setting, $Value) {
    $r = Invoke-Native 'powercfg.exe' @('/setacvalueindex', $Scheme, $Sub, $Setting, "$Value")
    if ($r.Code -ne 0) { throw "powercfg : $($r.Out)" }
    if ((Get-ActiveScheme) -eq $Scheme) { $null = Invoke-Native 'powercfg.exe' @('/setactive', $Scheme) }
}

function Get-AppxInfo([string]$Name) {
    $p = Get-AppxPackage -Name $Name -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($p) { [pscustomobject]@{ FullName = $p.PackageFullName; Family = $p.PackageFamilyName; Location = $p.InstallLocation } }
}

function Get-TaskMode([string]$Path, [string]$Name) {
    $t = Get-ScheduledTask -TaskPath $Path -TaskName $Name -ErrorAction SilentlyContinue
    if ($t) { if ($t.Settings.Enabled) { 'Enabled' } else { 'Disabled' } }
}

function Set-TaskMode([string]$Path, [string]$Name, [string]$Mode) {
    if ($Mode -eq 'Disabled') { $null = Disable-ScheduledTask -TaskPath $Path -TaskName $Name } else { $null = Enable-ScheduledTask -TaskPath $Path -TaskName $Name }
}

function Remove-AppxForUser([string]$FullName) {
    $ProgressPreference = 'SilentlyContinue'
    $p = Get-AppxPackage | Where-Object { $_.PackageFullName -eq $FullName }
    if ($p -and "$($p.SignatureKind)" -eq 'System') { throw 'composant système, suppression refusée' }
    Remove-AppxPackage -Package $FullName
}

function Test-AppxFiles($State) { [bool]$State.Location -and (Test-Path -LiteralPath ([IO.Path]::Combine($State.Location, 'AppxManifest.xml'))) }

function Restore-AppxForUser($State) {
    if (Test-AppxFiles $State) {
        $ProgressPreference = 'SilentlyContinue'
        Add-AppxPackage -DisableDevelopmentMode -Register ([IO.Path]::Combine($State.Location, 'AppxManifest.xml'))
    } else {
        throw "fichiers supprimés par Windows, à réinstaller : ms-windows-store://pdp/?PFN=$($State.Value)"
    }
}

# ============================================================ États : lire, viser, écrire

function New-State([bool]$Exists, $Value, $Kind = $null, $Scheme = $null, $Location = $null) {
    [pscustomobject]@{ Exists = $Exists; Value = $Value; Kind = $Kind; Scheme = $Scheme; Location = $Location }
}

# Renvoie $null quand le réglage n'existe pas sur cette machine.
function Get-ChangeState($Change, $Scheme = $null) {
    switch ($Change.Type) {
        'Reg'   { $s = Get-RegState $Change.Path $Change.Name; return New-State $s.Exists $s.Value $s.Kind }
        'Svc'   { $m = Get-ServiceMode $Change.Name; if ($m) { return New-State $true $m } }
        'Task'  { $m = Get-TaskMode $Change.Path $Change.Name; if ($m) { return New-State $true $m } }
        'Power' {
            if (-not $Scheme) { $Scheme = Get-ActiveScheme }
            $v = Get-PowerAc $Scheme $Change.Sub $Change.Setting
            if ($null -ne $v) { return New-State $true $v $null $Scheme }
        }
        'Plan'  { if (Test-Scheme $Change.Value) { return New-State $true (Get-ActiveScheme) } }
        'Appx'  {
            $p = Get-AppxInfo $Change.Name
            if ($p) { return New-State $true $p.Family $p.FullName $null $p.Location }
            return New-State $false $null
        }
        default { throw "Type inconnu : $($Change.Type)" }
    }
    return $null
}

function Merge-Token([string]$Current, [string]$Token) {
    # Chaîne « A=1;B=0; » partagée par plusieurs options : on ne remplace que la nôtre.
    $name = ($Token -split '=')[0]
    $kept = @($Current -split ';' | Where-Object { $_ -and ($_ -split '=')[0] -ne $name })
    return (($kept + $Token) -join ';') + ';'
}

function Get-DesiredState($Change, $Current) {
    switch ($Change.Type) {
        'Reg'   {
            if ($Change.Kind -eq 'Token') { return New-State $true (Merge-Token ([string]$Current.Value) $Change.Value) 'String' }
            return New-State $true $Change.Value $Change.Kind
        }
        'Power' { return New-State $true $Change.Value $null $Current.Scheme }
        'Appx'  { return New-State $false $null }
        default { return New-State $true $Change.Value }
    }
}

function Test-SameState($A, $B) {
    if ([bool]$A.Exists -ne [bool]$B.Exists) { return $false }
    if (-not $A.Exists) { return $true }
    return (@($A.Value) -join "`0") -ceq (@($B.Value) -join "`0")
}

function Test-Compliant($Change, $Current) {
    if ($Change.Type -eq 'Reg') {
        # Absent = comportement de Windows quand la valeur n'existe pas.
        if (-not $Current.Exists) { return ($Change.ContainsKey('Absent') -and $Change.Absent -eq $Change.Value) }
        if ($Change.Kind -eq 'Token') { return @([string]$Current.Value -split ';') -contains $Change.Value }
    }
    return Test-SameState $Current (Get-DesiredState $Change $Current)
}

function Set-ChangeState($Change, $State, $Before = $null) {
    switch ($Change.Type) {
        'Reg'   { Set-RegState $Change.Path $Change.Name $State }
        'Svc'   { Set-ServiceMode $Change.Name $State.Value }
        'Task'  { Set-TaskMode $Change.Path $Change.Name $State.Value }
        'Power' { Set-PowerAc $State.Scheme $Change.Sub $Change.Setting $State.Value }
        'Plan'  {
            $r = Invoke-Native 'powercfg.exe' @('/setactive', $State.Value)
            if ($r.Code -ne 0) { throw "powercfg : $($r.Out)" }
        }
        'Appx'  { if ($State.Exists) { Restore-AppxForUser $State } else { Remove-AppxForUser $Before.Kind } }
    }
}

function Format-State($Change, $State) {
    if (-not $State.Exists) { return '(absent)' }
    if ($Change.Type -eq 'Appx') { return 'installée' }
    return "$($State.Value)"
}

function Get-ChangeKey($Change) {
    switch ($Change.Type) {
        { $_ -in 'Reg', 'Task' } { "$($Change.Type)|$($Change.Path)|$($Change.Name)" }
        'Power' { "Power|$($Change.Sub)|$($Change.Setting)" }
        'Plan'  { 'Plan' }
        default { "$($Change.Type)|$($Change.Name)" }
    }
}

# ============================================================ Catalogue

$script:Steps = [ordered]@{
    Noyau = 'Noyau et latence (DPC)'; Energie = 'Alimentation'; Jeux = 'GPU et jeux'; Affichage = 'Affichage'
    Memoire = 'Mémoire et démarrage'; Stockage = 'SSD et stockage'; Entree = "Périphériques d'entrée"
    Services = 'Services et tâches en arrière-plan'; Confidentialite = 'Confidentialité et suggestions'; Applications = 'Applications préinstallées'
}

function New-Reg($Path, $Name, $Value, $Kind = 'DWord') { @{ Type = 'Reg'; Path = $Path; Name = $Name; Value = $Value; Kind = $Kind } }

function New-Tweak {
    param($Id, $Cat, $Name, $Why, $Changes, $Note = '', [switch]$Quick, [switch]$Reboot, [int]$MinBuild = 0, [switch]$NeedsExisting, [switch]$Personal)
    @{ Id = $Id; Cat = $Cat; Name = $Name; Why = $Why; Note = $Note; Quick = [bool]$Quick; Reboot = [bool]$Reboot
       MinBuild = $MinBuild; NeedsExisting = [bool]$NeedsExisting; Personal = [bool]$Personal; Changes = @($Changes) }
}

function Get-Catalog {
    $cv  = 'HKCU\Software\Microsoft\Windows\CurrentVersion'
    $cdm = "$cv\ContentDeliveryManager"
    $pol = 'HKLM\SOFTWARE\Policies\Microsoft'
    $ctl = 'HKLM\SYSTEM\CurrentControlSet\Control'

    # --- Noyau / DPC
    New-Tweak 'mmcss-10' Noyau 'Réserver 10 % de CPU au lieu de 20 % aux tâches de fond (MMCSS)' `
        'Laisse plus de CPU au son et aux jeux inscrits à MMCSS. 10 est le minimum : Windows ramène toute valeur inférieure à 20.' `
        (New-Reg 'HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile' 'SystemResponsiveness' 10) -Reboot
    New-Tweak 'timer-global' Noyau 'Résolution du minuteur globale (comportement Windows 10)' `
        "Un jeu qui demande un minuteur précis le garde même quand sa fenêtre passe à l'arrière-plan." `
        (New-Reg "$ctl\Session Manager\kernel" 'GlobalTimerResolutionRequests' 1) -Note 'Consomme un peu plus.' -Reboot -MinBuild 22000
    New-Tweak 'throttling-off' Noyau "Désactiver la bride d'énergie des processus" `
        "Les programmes d'arrière-plan ne sont plus ralentis pour économiser l'énergie." `
        (New-Reg "$ctl\Power\PowerThrottling" 'PowerThrottlingOff' 1) -Note 'Déconseillé sur portable : autonomie réduite.' -Reboot

    # --- Alimentation (secteur uniquement, la batterie n'est jamais modifiée)
    New-Tweak 'usb-suspend' Energie 'Pas de mise en veille des ports USB (sur secteur)' `
        'Évite les micro-coupures de souris, casque ou manette.' `
        @{ Type = 'Power'; Sub = '2a737441-1930-4402-8d77-b2bebba308a3'; Setting = '48e6b7a6-50f5-4782-a5d4-53bb8f07e226'; Value = 0 } -Quick
    New-Tweak 'pcie-aspm' Energie "Pas d'économie d'énergie PCI Express (sur secteur)" `
        'Évite la latence de réveil de la carte graphique et du SSD NVMe.' `
        @{ Type = 'Power'; Sub = '501a4d13-42af-4429-9fd1-a8218c268e20'; Setting = 'ee12f906-d277-404b-b6da-e5fa1a576df5'; Value = 0 } -Quick
    New-Tweak 'plan-perf' Energie 'Plan « Performances élevées »' `
        'Le processeur garde des fréquences hautes.' `
        @{ Type = 'Plan'; Value = '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c' } -Note 'Plus de chaleur et de bruit ; à éviter sur portable.'

    # --- GPU et jeux
    New-Tweak 'game-mode' Jeux 'Mode Jeu activé' 'Donne la priorité au jeu et suspend les installations de pilotes pendant la partie.' `
        @((New-Reg 'HKCU\Software\Microsoft\GameBar' 'AutoGameModeEnabled' 1) + @{ Absent = 1 }) -Quick
    New-Tweak 'dvr-off' Jeux "Couper l'enregistrement de jeu en arrière-plan" 'Libère du GPU et du disque. La Game Bar reste installée.' `
        @((New-Reg "$cv\GameDVR" 'AppCaptureEnabled' 0), (New-Reg 'HKCU\System\GameConfigStore' 'GameDVR_Enabled' 0)) `
        -Note 'Les captures via la Game Bar (Win+Alt+R) ne marchent plus tant que le réglage est actif.'
    New-Tweak 'windowed-opt' Jeux 'Optimisations pour les jeux en fenêtre' 'Réduit la latence des jeux DirectX 10/11 en fenêtre ou plein écran fenêtré.' `
        (New-Reg 'HKCU\Software\Microsoft\DirectX\UserGpuPreferences' 'DirectXUserGlobalSettings' 'SwapEffectUpgradeEnable=1' 'Token') -Quick -MinBuild 22000
    New-Tweak 'hags-on' Jeux 'Planification GPU matérielle (HAGS)' "Nécessaire à la génération d'images DLSS ; gain variable ailleurs." `
        (New-Reg "$ctl\GraphicsDrivers" 'HwSchMode' 2) -Note 'Proposé seulement si le pilote expose déjà ce réglage. À annuler en cas de saccades.' -Reboot -NeedsExisting

    # --- Affichage
    New-Tweak 'transparency-off' Affichage 'Couper les effets de transparence' 'Allège un peu le GPU, surtout intégré.' `
        (New-Reg "$cv\Themes\Personalize" 'EnableTransparency' 0)
    New-Tweak 'menu-delay' Affichage 'Menus plus rapides (400 ms -> 100 ms)' "Réduit le délai d'ouverture des sous-menus." `
        (New-Reg 'HKCU\Control Panel\Desktop' 'MenuShowDelay' '100' 'String') -Quick -Note 'Visible après reconnexion.'

    # --- Mémoire et démarrage
    New-Tweak 'faststart-off' Memoire 'Couper le démarrage rapide' 'Chaque arrêt repart sur un noyau propre ; corrige des bugs de pilotes persistants.' `
        (New-Reg "$ctl\Session Manager\Power" 'HiberbootEnabled' 0) -Note 'Le démarrage dure quelques secondes de plus.'
    New-Tweak 'restart-apps-off' Memoire 'Ne pas rouvrir les applications après un redémarrage' 'Moins de mémoire occupée à la connexion.' `
        @((New-Reg 'HKCU\Software\Microsoft\Windows NT\CurrentVersion\Winlogon' 'RestartApps' 0) + @{ Absent = 0 }) -Quick

    # --- SSD
    New-Tweak 'trim-on' Stockage 'TRIM actif' 'Maintient les performances du SSD. Répare le réglage si un autre outil l''a coupé.' `
        @((New-Reg "$ctl\FileSystem" 'DisableDeleteNotification' 0) + @{ Absent = 0 }) -Quick
    New-Tweak 'storage-sense' Stockage 'Assistant de stockage pour les fichiers temporaires' 'Nettoyage automatique par Windows. Corbeille et Téléchargements exclus.' `
        @((New-Reg "$cv\StorageSense\Parameters\StoragePolicy" '08' 0), (New-Reg "$cv\StorageSense\Parameters\StoragePolicy" '32' 0),
          (New-Reg "$cv\StorageSense\Parameters\StoragePolicy" '04' 1), (New-Reg "$cv\StorageSense\Parameters\StoragePolicy" '01' 1))

    # --- Entrée
    New-Tweak 'mouse-accel-off' Entree "Couper l'accélération de la souris" 'Même geste, même distance : utile en FPS.' `
        @((New-Reg 'HKCU\Control Panel\Mouse' 'MouseSpeed' '0' 'String'), (New-Reg 'HKCU\Control Panel\Mouse' 'MouseThreshold1' '0' 'String'),
          (New-Reg 'HKCU\Control Panel\Mouse' 'MouseThreshold2' '0' 'String')) -Note 'Change la sensation de la souris. Visible après reconnexion.'
    New-Tweak 'sticky-popup-off' Entree 'Pas de fenêtre « Touches rémanentes » (5x Maj)' 'Évite de sortir du jeu par accident.' `
        (New-Reg 'HKCU\Control Panel\Accessibility\StickyKeys' 'Flags' '506' 'String') -Note 'À laisser si tu utilises les touches rémanentes. Visible après reconnexion.'

    # --- Services : passés en « manuel », jamais désactivés
    New-Tweak 'svc-diagtrack' Services 'Télémétrie (DiagTrack) en démarrage manuel' 'Ne se lance plus à chaque démarrage.' @{ Type = 'Svc'; Name = 'DiagTrack'; Value = 'demand' }
    New-Tweak 'svc-maps' Services 'Cartes hors connexion en démarrage manuel' 'Inutile sans cartes téléchargées.' @{ Type = 'Svc'; Name = 'MapsBroker'; Value = 'demand' } -Quick
    New-Tweak 'svc-links' Services 'Suivi des liens distribués en démarrage manuel' "Ne sert qu'aux raccourcis vers des fichiers déplacés." @{ Type = 'Svc'; Name = 'TrkWks'; Value = 'demand' }

    # --- Tâches planifiées de télémétrie
    $xp = '\Microsoft\Windows\Application Experience\'
    $tasks = @(
        @('task-appraiser', $xp, 'Microsoft Compatibility Appraiser', 'Analyse de compatibilité (CompatTelRunner), connue pour charger le CPU et le disque.'),
        @('task-appraiser-exp', $xp, 'Microsoft Compatibility Appraiser Exp', 'Variante récente de la même analyse.'),
        @('task-ceip', '\Microsoft\Windows\Customer Experience Improvement Program\', 'Consolidator', 'Envoi des données du programme d''amélioration.'),
        @('task-ceip-usb', '\Microsoft\Windows\Customer Experience Improvement Program\', 'UsbCeip', 'Statistiques sur les périphériques USB.'),
        @('task-feedback', '\Microsoft\Windows\Feedback\Siuf\', 'DmClient', 'Demandes d''avis de Windows.'),
        @('task-feedback-dl', '\Microsoft\Windows\Feedback\Siuf\', 'DmClientOnScenarioDownload', 'Téléchargement des demandes d''avis.')
    )
    foreach ($t in $tasks) {
        New-Tweak $t[0] Services "Couper la tâche « $($t[2]) »" $t[3] @{ Type = 'Task'; Path = $t[1]; Name = $t[2]; Value = 'Disabled' } -Note 'Une grosse mise à jour de Windows peut la réactiver.'
    }

    # --- Confidentialité
    New-Tweak 'ads-id-off' Confidentialite 'Couper l''identifiant publicitaire' 'Les applications ne partagent plus d''identifiant de pub.' `
        (New-Reg "$cv\AdvertisingInfo" 'Enabled' 0) -Quick
    New-Tweak 'suggestions-off' Confidentialite 'Couper les applis installées en silence et les suggestions' 'Plus de jeux sponsorisés ni de conseils dans Démarrer et Paramètres.' `
        @('SilentInstalledAppsEnabled','SystemPaneSuggestionsEnabled','SubscribedContent-338388Enabled','SubscribedContent-338389Enabled','SubscribedContent-353694Enabled','SubscribedContent-353696Enabled',
            'SubscribedContent-310093Enabled','SubscribedContent-338387Enabled','RotatingLockScreenOverlayEnabled','PreInstalledAppsEnabled','OemPreInstalledAppsEnabled' |
            ForEach-Object { New-Reg $cdm $_ 0 }) -Quick
    New-Tweak 'tailored-off' Confidentialite 'Couper les expériences personnalisées' 'Tes données de diagnostic ne servent plus à cibler des conseils.' `
        (New-Reg "$cv\Privacy" 'TailoredExperiencesWithDiagnosticDataEnabled' 0) -Quick
    New-Tweak 'telemetry-min' Confidentialite 'Télémétrie au niveau obligatoire' "Stratégie officielle, niveau minimum autorisé sur Famille et Pro." `
        (New-Reg "$pol\Windows\DataCollection" 'AllowTelemetry' 1) -Note 'Paramètres affichera « géré par votre organisation » ; bloque le programme Insider.'
    New-Tweak 'web-search-off' Confidentialite 'Recherche du menu Démarrer sans résultats web' 'Recherche locale plus directe.' `
        (New-Reg 'HKCU\Software\Policies\Microsoft\Windows\Explorer' 'DisableSearchBoxSuggestions' 1) -Note 'Visible après reconnexion.'

    New-Tweak 'setup-nag-off' Confidentialite 'Couper « Terminons la configuration de votre appareil »' 'Plus d''écran publicitaire après les mises à jour.' `
        (New-Reg "$cv\UserProfileEngagement" 'ScoobeSystemSettingEnabled' 0)
    New-Tweak 'start-tips-off' Confidentialite 'Couper les recommandations de sites et conseils dans Démarrer' 'Tes fichiers récents restent affichés.' `
        (New-Reg "$cv\Explorer\Advanced" 'Start_IrisRecommendations' 0) -MinBuild 22000
    New-Tweak 'explorer-ads-off' Confidentialite 'Couper les publicités dans l''Explorateur' 'Messages OneDrive et Microsoft 365. OneDrive continue de fonctionner.' `
        (New-Reg "$cv\Explorer\Advanced" 'ShowSyncProviderNotifications' 0)
    New-Tweak 'search-highlights-off' Confidentialite 'Couper les « points forts » de la recherche' 'Plus d''images ni d''actualités dans la recherche.' `
        (New-Reg "$cv\SearchSettings" 'IsDynamicSearchBoxEnabled' 0)
    New-Tweak 'feedback-off' Confidentialite 'Couper les demandes d''avis' 'Windows ne te demande plus de noter ses fonctions.' `
        (New-Reg 'HKCU\Software\Microsoft\Siuf\Rules' 'NumberOfSIUFInPeriod' 0)
    New-Tweak 'typing-data-off' Confidentialite 'Couper la collecte de la frappe et de l''écriture' 'Le dictionnaire personnel n''est plus alimenté.' `
        @((New-Reg 'HKCU\Software\Microsoft\InputPersonalization' 'RestrictImplicitTextCollection' 1), (New-Reg 'HKCU\Software\Microsoft\InputPersonalization' 'RestrictImplicitInkCollection' 1),
          (New-Reg 'HKCU\Software\Microsoft\InputPersonalization\TrainedDataStore' 'HarvestContacts' 0)) -Note 'Les suggestions du clavier tactile apprennent moins bien.'
    New-Tweak 'activity-off' Confidentialite 'Couper l''historique d''activités' 'Stratégies officielles : rien n''est publié ni envoyé.' `
        @((New-Reg "$pol\Windows\System" 'PublishUserActivities' 0), (New-Reg "$pol\Windows\System" 'UploadUserActivities' 0))
    New-Tweak 'recall-off' Confidentialite 'Interdire les captures d''écran de Recall (IA)' 'Stratégie officielle.' `
        (New-Reg "$pol\Windows\WindowsAI" 'DisableAIDataAnalysis' 1) -MinBuild 26100 -Note 'Microsoft ne la garantit que sur Pro et supérieur, pas sur Famille.'
    New-Tweak 'update-sharing-off' Confidentialite 'Ne plus envoyer les mises à jour à d''autres PC' 'Stratégie officielle. Windows Update et le Store téléchargent directement chez Microsoft.' `
        (New-Reg "$pol\Windows\DeliveryOptimization" 'DODownloadMode' 0)

    # --- Applications : liste blanche. Les noms viennent d'un vrai Windows 11.
    $apps = [ordered]@{
        'Microsoft.BingNews' = 'Actualités'; 'Microsoft.BingWeather' = 'Météo'; 'Microsoft.MicrosoftSolitaireCollection' = 'Solitaire'
        'Microsoft.MicrosoftOfficeHub' = 'Hub Microsoft 365'; 'Microsoft.WindowsFeedbackHub' = 'Hub de commentaires'; 'Microsoft.People' = 'Contacts'
        'Microsoft.WindowsMaps' = 'Cartes'; 'Microsoft.ZuneVideo' = 'Films et TV'; 'Microsoft.MixedReality.Portal' = 'Portail réalité mixte'
        'Microsoft.Microsoft3DViewer' = 'Visionneuse 3D'; 'Microsoft.SkypeApp' = 'Skype'; 'Microsoft.Todos' = 'To Do'
        'Microsoft.PowerAutomateDesktop' = 'Power Automate'; 'Clipchamp.Clipchamp' = 'Clipchamp'; '7EE7776C.LinkedInforWindows' = 'LinkedIn'
        'king.com.CandyCrushSaga' = 'Candy Crush'; 'king.com.CandyCrushSodaSaga' = 'Candy Crush Soda'; 'Microsoft.Getstarted' = 'Astuces'
        'Microsoft.549981C3F5F10' = 'Cortana'; 'Microsoft.Copilot' = 'Copilot'; 'Microsoft.BingSearch' = 'Recherche web Bing'
        'Microsoft.StartExperiencesApp' = 'Flux MSN des Widgets'; 'Microsoft.Windows.DevHome' = 'Dev Home'; 'MicrosoftCorporationII.MicrosoftFamily' = 'Contrôle parental (appli Family)'
        'Microsoft.Print3D' = 'Print 3D'; 'Microsoft.OneConnect' = 'Forfaits mobiles'; 'Disney.37853FC22B2CE' = 'Disney+'; 'BytedancePte.Ltd.TikTok' = 'TikTok'
        'FACEBOOK.FACEBOOK' = 'Facebook'; 'Facebook.InstagramBeta' = 'Instagram'; 'AmazonVideo.PrimeVideo' = 'Prime Video'
    }
    # Souvent utilisées ou contenant des données : jamais présélectionnées par le débloat.
    $personal = [ordered]@{
        'Microsoft.OutlookForWindows' = 'Outlook (nouveau)'; 'microsoft.windowscommunicationsapps' = 'Courrier et Calendrier'; 'MSTeams' = 'Teams'
        'Microsoft.YourPhone' = 'Mobile connecté'; 'Microsoft.MicrosoftStickyNotes' = 'Pense-bêtes'; 'Microsoft.Office.OneNote' = 'OneNote'
        'Microsoft.ZuneMusic' = 'Lecteur multimédia'; 'Microsoft.WindowsAlarms' = 'Horloge'; 'Microsoft.WindowsSoundRecorder' = 'Magnétophone'
        'MicrosoftCorporationII.QuickAssist' = 'Assistance rapide'; 'SpotifyAB.SpotifyMusic' = 'Spotify'; '4DF9E0F8.Netflix' = 'Netflix'; '5319275A.WhatsAppDesktop' = 'WhatsApp'
    }
    foreach ($pkg in @($apps.Keys) + @($personal.Keys)) {
        $label = if ($personal.Contains($pkg)) { $personal[$pkg] } else { $apps[$pkg] }
        New-Tweak "app-$pkg" Applications "Désinstaller $label" 'Pour ton compte uniquement.' @{ Type = 'Appx'; Name = $pkg } -Personal:$personal.Contains($pkg) `
            -Note 'Annulation possible si Windows a gardé les fichiers, sinon réinstallation depuis le Store. Les données locales de l''appli sont perdues.'
    }

    # --- Boîte à outils
    New-Tweak 'mpo-off' Outils 'Couper les plans de superposition (MPO)' 'Contournement connu des écrans qui clignotent ou scintillent.' `
        (New-Reg 'HKLM\SOFTWARE\Microsoft\Windows\Dwm' 'OverlayTestMode' 5) -Reboot -Note 'Réglage non documenté : à utiliser seulement si tu as ce problème.'

    # --- Réparation : ne fait que réactiver ce qui a été désactivé
    $defaults = [ordered]@{
        wuauserv = 'demand'; UsoSvc = 'delayed-auto'; BITS = 'demand'; CryptSvc = 'auto'; AppXSvc = 'demand'; ClipSVC = 'demand'
        InstallService = 'demand'; LicenseManager = 'demand'; TokenBroker = 'demand'; wlidsvc = 'demand'; camsvc = 'demand'
        Dhcp = 'auto'; Dnscache = 'auto'; nsi = 'auto'; NlaSvc = 'demand'; netprofm = 'demand'; Wcmsvc = 'auto'; WlanSvc = 'auto'
        edgeupdate = 'delayed-auto'; edgeupdatem = 'demand'; 'NVDisplay.ContainerLocalSystem' = 'auto'; NvContainerLocalSystem = 'auto'
    }
    foreach ($svc in $defaults.Keys) {
        New-Tweak "fix-$svc" Reparation "Réactiver le service $svc" 'Service désactivé, sans doute par un autre optimiseur.' @{ Type = 'Svc'; Name = $svc; Value = $defaults[$svc] }
    }
}

function Get-Tweak([string[]]$Id) {
    $all = @(Get-Catalog)
    foreach ($i in $Id) {
        $t = @($all | Where-Object { $_.Id -eq $i })
        if ($t.Count -ne 1) { throw "Réglage inconnu : $i (voir -List)" }
        $t[0]
    }
}

# ============================================================ Plan : quoi faire sur cette machine

function Get-WindowsBuild { [Environment]::OSVersion.Version.Build }

function Get-TweakPlan($Tweak) {
    # Statut : A-faire, Deja, Indisponible
    $states = @()
    $status = 'Deja'
    if ((Get-WindowsBuild) -lt $Tweak.MinBuild) { $status = 'Indisponible' }
    else {
        foreach ($c in $Tweak.Changes) {
            Assert-ChangeAllowed $Tweak $c
            $s = Get-ChangeState $c
            if ($null -eq $s -or ($Tweak.NeedsExisting -and -not $s.Exists)) { $status = 'Indisponible'; break }
            if ($Tweak.Cat -eq 'Reparation') { $ok = $s.Value -ne 'disabled' } else { $ok = Test-Compliant $c $s }
            if (-not $ok) { $status = 'A-faire' }
            $states += , $s
        }
    }
    [pscustomobject]@{ Tweak = $Tweak; Status = $status; States = $states }
}

function Show-Plan($Plan) {
    $t = $Plan.Tweak
    switch ($Plan.Status) {
        'Deja'         { Say "  [=] $($t.Name) : déjà en place" 'DarkGray' }
        'Indisponible' { Say "  [-] $($t.Name) : non disponible sur ce PC" 'DarkGray' }
        'A-faire'      {
            Say "  [+] $($t.Name)" 'White'
            Say "      $($t.Why)"
            if ($t.Note) { Say "      Attention : $($t.Note)" 'Yellow' }
            for ($i = 0; $i -lt $t.Changes.Count; $i++) {
                $c = $t.Changes[$i]; $s = $Plan.States[$i]
                Say "      $(Get-ChangeKey $c) : $(Format-State $c $s) -> $(Format-State $c (Get-DesiredState $c $s))" 'DarkGray'
            }
        }
    }
}

# ============================================================ Journal

function Get-UserSid { [Security.Principal.WindowsIdentity]::GetCurrent().User.Value }

function Initialize-StateRoot {
    $dir = Join-Path $script:StateRoot 'sessions'
    if (-not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Path $dir -Force }
    # Le journal est relu en administrateur : seuls SYSTEM et Administrateurs peuvent l'écrire.
    if ($env:OS -eq 'Windows_NT') {
        $r = Invoke-Native 'icacls.exe' @($script:StateRoot, '/inheritance:r', '/grant:r', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F', '*S-1-5-32-545:(OI)(CI)RX')
        if ($r.Code -ne 0) { throw "Impossible de protéger $script:StateRoot : $($r.Out)" }
    }
    return $dir
}

function Save-Journal($Journal) {
    # Écriture dans un fichier voisin puis remplacement : une coupure ne laisse jamais un journal tronqué.
    $tmp = "$($Journal.File).tmp"
    $json = $Journal | Select-Object Id, Version, User, Label, Undone, Entries | ConvertTo-Json -Depth 8
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding $false))
    if (Test-Path -LiteralPath $Journal.File) { [IO.File]::Replace($tmp, $Journal.File, [NullString]::Value) } else { [IO.File]::Move($tmp, $Journal.File) }
}

function New-Journal([string]$Label) {
    $dir = Initialize-StateRoot
    $id = Get-Date -Format 'yyyyMMdd-HHmmss-fff'
    [pscustomobject]@{ Id = $id; Version = $script:Version; User = (Get-UserSid); Label = $Label; Undone = $false; Entries = @(); File = (Join-Path $dir "$id.json") }
}

function Get-Journals {
    $dir = Join-Path $script:StateRoot 'sessions'
    if (-not (Test-Path -LiteralPath $dir)) { return }
    foreach ($f in Get-ChildItem -LiteralPath $dir -Filter '*.json' | Sort-Object Name -Descending) {
        try {
            $j = [IO.File]::ReadAllText($f.FullName) | ConvertFrom-Json
            $j.Entries = @($j.Entries)
            $j | Add-Member File $f.FullName -PassThru
        } catch { Say "  Journal illisible ignoré : $($f.Name)" 'Yellow' }
    }
}

# ============================================================ Appliquer / annuler

function Invoke-Tweak($Plan, $Journal) {
    $t = $Plan.Tweak
    $first = $Journal.Entries.Count
    try {
        for ($i = 0; $i -lt $t.Changes.Count; $i++) {
            $c = $t.Changes[$i]
            Assert-ChangeAllowed $t $c
            $before = Get-ChangeState $c
            $isDone = if ($t.Cat -eq 'Reparation') { $before.Value -ne 'disabled' } else { Test-Compliant $c $before }
            if ($isDone) { continue }
            $after = Get-DesiredState $c $before
            $created = @(if ($c.Type -eq 'Reg') { Get-MissingKeys $c.Path })
            # D'abord le journal, ensuite la modification.
            $Journal.Entries += [pscustomobject]@{ Tweak = $t.Id; Key = (Get-ChangeKey $c); Before = $before; After = $after; CreatedKeys = $created; Restored = $false }
            Save-Journal $Journal
            Set-ChangeState $c $after $before
            if (-not (Test-SameState (Get-ChangeState $c $after.Scheme) $after)) { throw 'la valeur relue ne correspond pas' }
        }
        Say "  [OK] $($t.Name)" 'Green'
        return $true
    } catch {
        Say "  [ECHEC] $($t.Name) : $($_.Exception.Message)" 'Red'
        for ($n = $Journal.Entries.Count - 1; $n -ge $first; $n--) { $null = Restore-Entry $Journal.Entries[$n] }
        if ($Journal.Entries.Count -gt $first) { Save-Journal $Journal }
        return $false
    }
}

# Renvoie OK, Modifie (changé depuis par quelqu'un d'autre, on n'y touche pas),
# Manuel (application à reprendre dans le Store) ou Echec.
function Restore-Entry($Entry) {
    if ($Entry.Restored) { return 'OK' }
    try {
        # La cible vient du catalogue, pas du fichier : un journal falsifié ne peut pas viser autre chose.
        $t = Get-Tweak $Entry.Tweak
        $c = @($t.Changes | Where-Object { (Get-ChangeKey $_) -eq $Entry.Key })
        if ($c.Count -ne 1) { throw "entrée inconnue du catalogue : $($Entry.Key)" }
        $c = $c[0]
        $now = Get-ChangeState $c $Entry.After.Scheme
        if ($null -eq $now) { throw 'réglage introuvable' }
        if (-not (Test-SameState $now $Entry.Before)) {
            if (-not (Test-SameState $now $Entry.After)) {
                Say "  [!] $($t.Name) : modifié depuis, laissé tel quel ($(Format-State $c $now))" 'Yellow'
                return 'Modifie'
            }
            if ($c.Type -eq 'Appx' -and -not (Test-AppxFiles $Entry.Before)) {
                Say "  [A REINSTALLER] $($t.Name -replace '^Désinstaller ') : ms-windows-store://pdp/?PFN=$($Entry.Before.Value)" 'Yellow'
                return 'Manuel'
            }
            Set-ChangeState $c $Entry.Before $now
            if (-not (Test-SameState (Get-ChangeState $c $Entry.Before.Scheme) $Entry.Before)) { throw 'la valeur relue ne correspond pas' }
        }
        if ($c.Type -eq 'Reg') { Remove-EmptyKeys @($Entry.CreatedKeys) }
        $Entry.Restored = $true
        # Un réglage peut contenir plusieurs valeurs : une seule ligne à l'écran.
        if ($script:LastUndone -ne $t.Id) { Say "  [ANNULE] $($t.Name)" 'Green' }
        $script:LastUndone = $t.Id
        return 'OK'
    } catch {
        Say "  [ECHEC] $($Entry.Tweak) : $($_.Exception.Message)" 'Red'
        return 'Echec'
    }
}

function Undo-Journal($Journal) {
    if ($Journal.User -ne (Get-UserSid)) { throw "La session $($Journal.Id) appartient à un autre compte Windows : connecte-toi avec ce compte." }
    Say-Title "Annulation de la session $($Journal.Id)"
    $script:LastUndone = $null
    $results = @(for ($n = $Journal.Entries.Count - 1; $n -ge 0; $n--) { Restore-Entry $Journal.Entries[$n] })
    $Journal.Undone = ($results -notcontains 'Echec')
    Save-Journal $Journal
    return $Journal.Undone
}

# ============================================================ Santé : avant / après

function Test-Network {
    foreach ($try in 1..3) {
        foreach ($target in 'www.microsoft.com', 'www.cloudflare.com') {
            $tcp = New-Object Net.Sockets.TcpClient
            try { if ($tcp.ConnectAsync($target, 443).Wait(4000)) { return $true } } catch { $null = $_ } finally { $tcp.Dispose() }
        }
        if ($try -lt 3) { Start-Sleep -Seconds 2 }
    }
    return $false
}

function Get-Health {
    $h = [ordered]@{ 'Connexion Internet (DNS + HTTPS)' = (Test-Network) }
    foreach ($s in $script:ProtectedServices) {
        $m = Get-ServiceMode $s
        if ($m) { $h["Service $s"] = ($m -ne 'disabled') }
    }
    $apps = [ordered]@{ 'Microsoft Store' = 'Microsoft.WindowsStore'; 'Outil Capture' = 'Microsoft.ScreenSketch'; 'Winget' = 'Microsoft.DesktopAppInstaller'
                        'NVIDIA Control Panel' = 'NVIDIACorp.NVIDIAControlPanel'; 'Xbox Game Bar' = 'Microsoft.XboxGamingOverlay' }
    foreach ($a in $apps.Keys) { $h[$a] = [bool](Get-AppxInfo $apps[$a]) }
    $files = [ordered]@{ 'Microsoft Edge' = "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe"
                         'NVIDIA App' = "$env:ProgramFiles\NVIDIA Corporation\NVIDIA app\CEF\NVIDIA app.exe" }
    foreach ($f in $files.Keys) { $h[$f] = Test-Path -LiteralPath $files[$f] }
    return $h
}

function Compare-Health($Before, $After) { @($Before.Keys | Where-Object { $Before[$_] -and -not $After[$_] }) }

function Get-StackedTweaks {
    # Traces d'autres optimiseurs ou d'une ISO modifiée.
    $found = @()
    foreach ($s in $script:ProtectedServices) { if ((Get-ServiceMode $s) -eq 'disabled') { $found += "service $s désactivé" } }
    $checks = @(
        @('HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile', 'NetworkThrottlingIndex', { param($v) $v -ne 10 }),
        @('HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management', 'DisablePagingExecutive', { param($v) $v -eq 1 }),
        @('HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management', 'FeatureSettingsOverride', { param($v) $v -eq 3 }),
        @('HKLM\SOFTWARE\Policies\Microsoft\Windows Defender', 'DisableAntiSpyware', { param($v) $v -eq 1 }),
        @('HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU', 'NoAutoUpdate', { param($v) $v -eq 1 }),
        @('HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System', 'EnableLUA', { param($v) $v -eq 0 })
    )
    foreach ($c in $checks) {
        $s = Get-RegState $c[0] $c[1]
        if ($s.Exists -and (& $c[2] $s.Value)) { $found += "$($c[1]) = $($s.Value)" }
    }
    if (-not (Get-AppxInfo 'Microsoft.WindowsStore')) { $found += 'Microsoft Store absent' }
    return $found
}

function Show-Probe {
    Say-Title 'Diagnostic (lecture seule)'
    $os = Get-CimInstance Win32_OperatingSystem
    $cs = Get-CimInstance Win32_ComputerSystem
    Say "  Windows    : $($os.Caption) (build $($os.BuildNumber))"
    Say "  Processeur : $((@(Get-CimInstance Win32_Processor)[0]).Name.Trim())"
    Say "  Mémoire    : $([math]::Round($cs.TotalPhysicalMemory / 1GB, 1)) Go, dont $([math]::Round($os.FreePhysicalMemory / 1MB, 1)) Go libres"
    Say "  Processus  : $(@(Get-Process).Count) en cours"
    foreach ($g in @(Get-CimInstance Win32_VideoController)) { Say "  GPU        : $($g.Name) (pilote $($g.DriverVersion))" }
    foreach ($d in @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3')) {
        if ($d.Size) { Say "  Disque $($d.DeviceID)  : $([math]::Round($d.FreeSpace / 1GB)) Go libres sur $([math]::Round($d.Size / 1GB))" }
    }
    if (@(Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue).Count) { Say '  PC portable détecté : évite plan-perf et throttling-off.' 'Yellow' }

    Say-Title 'État des composants sensibles'
    $h = Get-Health
    foreach ($k in $h.Keys) {
        if ($h[$k]) { if ($k -notlike 'Service *') { Say "  [OK] $k" 'Green' } } else { Say "  [absent ou désactivé] $k" 'Yellow' }
    }
    $stack = @(Get-StackedTweaks)
    if ($stack.Count) {
        Say-Title "Traces d'autres optimiseurs ou d'un Windows modifié"
        $stack | ForEach-Object { Say "  - $_" 'Yellow' }
        Say '  Conseil : commence par Boîte à outils > Réparation.' 'Yellow'
    } else { Say; Say "  Aucune trace d'autre optimiseur." 'Green' }
}

# ============================================================ Point de restauration

function New-SafetyRestorePoint {
    if (-not (Get-Command Checkpoint-Computer -ErrorAction SilentlyContinue) -or (Get-CimInstance Win32_OperatingSystem).ProductType -ne 1) {
        Say '  Points de restauration non pris en charge par cette édition de Windows.' 'Yellow'; return $false
    }
    $path = 'HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore'
    # Windows limite à un point par 24 h : limite levée le temps de l'opération.
    $freq = Get-RegState $path 'SystemRestorePointCreationFrequency'
    try {
        Set-RegState $path 'SystemRestorePointCreationFrequency' (New-State $true 0 'DWord')
        $last = @(Get-ComputerRestorePoint -ErrorAction SilentlyContinue | ForEach-Object { $_.SequenceNumber } | Sort-Object)[-1]
        $make = { Checkpoint-Computer -Description "TITANE $(Get-Date -Format 'yyyy-MM-dd HH:mm')" -RestorePointType MODIFY_SETTINGS -WarningAction SilentlyContinue }
        try { & $make } catch {
            Say "  Protection du système indisponible : $($_.Exception.Message)" 'Yellow'
            if ($script:AssumeYes -or -not (Confirm-Step "  Activer la protection du système sur $env:SystemDrive ?")) { return $false }
            Enable-ComputerRestore -Drive "$env:SystemDrive\"
            & $make
        }
        $new = @(Get-ComputerRestorePoint -ErrorAction SilentlyContinue | ForEach-Object { $_.SequenceNumber } | Sort-Object)[-1]
        if ($new -and $new -ne $last) { Say "  Point de restauration n°$new créé." 'Green'; return $true }
        Say "  Windows n'a pas créé le point de restauration." 'Yellow'
        return $false
    } catch {
        Say "  Échec du point de restauration : $($_.Exception.Message)" 'Yellow'
        return $false
    } finally { Set-RegState $path 'SystemRestorePointCreationFrequency' $freq }
}

function Confirm-RestorePoint {
    if ($NoRestorePoint) { Say '  Point de restauration ignoré (-NoRestorePoint). Le journal reste actif.' 'Yellow'; return $true }
    if (New-SafetyRestorePoint) { return $true }
    if ($script:AssumeYes) { Say '  Arrêt : rien n''a été modifié. Ajoute -NoRestorePoint pour continuer avec le journal seul.' 'Red'; return $false }
    return Confirm-Step '  Continuer avec le journal d''annulation seul ?'
}

# ============================================================ Sessions d'optimisation

function Invoke-Session([object[]]$Plans, [string]$Label, $HealthBefore = $null) {
    # Renvoie 0 (tout est bon), 1 (au moins un échec) ou 2 (régression, session annulée).
    if (-not $HealthBefore) { $HealthBefore = Get-Health }
    $journal = New-Journal $Label
    Say-Title 'Application'
    $failed = 0; $reboot = $false
    foreach ($p in $Plans) {
        if (Invoke-Tweak $p $journal) { if ($p.Tweak.Reboot) { $reboot = $true } } else { $failed++ }
    }
    Say-Title 'Vérification finale'
    $lost = @(Compare-Health $HealthBefore (Get-Health))
    if ($lost.Count) {
        $lost | ForEach-Object { Say "  [REGRESSION] $_" 'Red' }
        if (Confirm-Step '  Tout annuler maintenant ?') { $null = Undo-Journal $journal }
        return 2
    }
    Say '  Réseau, services, Store, Capture, Edge et NVIDIA : aucun changement par rapport à avant.' 'Green'
    Say "  $($Plans.Count - $failed) réglage(s) appliqué(s), $failed échec(s). Session $($journal.Id)."
    if ($reboot) { Say '  Redémarre pour que tout prenne effet.' 'Yellow' }
    Say '  Pour revenir en arrière : TITANE.ps1 -Undo'
    if ($failed) { return 1 } else { return 0 }
}

function Start-Selection([object[]]$Tweaks, [string]$Label) {
    Say-Title $Label
    $plans = @($Tweaks | ForEach-Object { Get-TweakPlan $_ })
    $plans | ForEach-Object { Show-Plan $_ }
    $todo = @($plans | Where-Object { $_.Status -eq 'A-faire' })
    if (-not $todo.Count) { Say; Say '  Rien à faire.' 'Green'; return 0 }
    if ($DryRun) { Say; Say "  Simulation : $($todo.Count) réglage(s) seraient appliqués, rien n'a été modifié." 'Cyan'; return 0 }
    Say
    if (-not (Confirm-Step "Appliquer ces $($todo.Count) réglage(s) ?")) { return 0 }
    if (-not (Confirm-RestorePoint)) { return 3 }
    return Invoke-Session $todo $Label
}

function Start-Advanced {
    $total = $script:Steps.Count + 3
    Say-Title "Étape 1/$total : diagnostic"
    Show-Probe
    $health = Get-Health
    Say-Title "Étape 2/$total : point de restauration"
    if (-not $DryRun -and -not (Confirm-RestorePoint)) { return 3 }
    $chosen = @(); $n = 2
    $all = @(Get-Catalog)
    foreach ($cat in $script:Steps.Keys) {
        $n++
        Say-Title "Étape $n/$total : $($script:Steps[$cat])"
        $plans = @($all | Where-Object { $_.Cat -eq $cat } | ForEach-Object { Get-TweakPlan $_ })
        if ($cat -eq 'Applications') { $plans = @($plans | Where-Object { $_.Status -eq 'A-faire' }) }
        $todo = @($plans | Where-Object { $_.Status -eq 'A-faire' })
        $plans | Where-Object { $_.Status -ne 'A-faire' } | ForEach-Object { Show-Plan $_ }
        if (-not $todo.Count) { Say '  Rien à proposer.' 'Green'; continue }
        for ($i = 0; $i -lt $todo.Count; $i++) {
            $q = if ($todo[$i].Tweak.Quick) { ' (recommandé)' } else { '' }
            Say " $($i + 1).$q" 'Cyan'
            Show-Plan $todo[$i]
        }
        $hint = if ($cat -eq 'Applications') { 'numéros séparés par des virgules, Entrée = aucun' } else { 'numéros (1,3), r = recommandés, Entrée = aucun' }
        $answer = Read-Answer "Choix [$hint]"
        if ($answer -eq 'r' -and $cat -ne 'Applications') { $chosen += @($todo | Where-Object { $_.Tweak.Quick }) }
        else { $chosen += @(Select-ByNumber $todo $answer) }
    }
    Say-Title "Étape $total/$total : récapitulatif, application et vérification"
    if (-not $chosen.Count) { Say '  Aucun réglage choisi.'; return 0 }
    $chosen | ForEach-Object { Say "  - $($_.Tweak.Name)" 'White' }
    if ($DryRun) { Say '  Simulation : rien n''a été modifié.' 'Cyan'; return 0 }
    if (-not (Confirm-Step "Appliquer ces $($chosen.Count) réglage(s) ?")) { return 0 }
    return Invoke-Session $chosen 'Optimisation avancée' $health
}

function Select-ByNumber([object[]]$Items, [string]$Answer) {
    $numbers = @($Answer -split '[,; ]+' | Where-Object { $_ -match '^\d{1,4}$' } | ForEach-Object { [int]$_ } | Select-Object -Unique)
    foreach ($n in $numbers) { if ($n -ge 1 -and $n -le $Items.Count) { $Items[$n - 1] } }
}

function Start-Debloat {
    Say-Title 'Débloat maximum'
    $plans = @(Get-Catalog | Where-Object { $_.Cat -in 'Services', 'Confidentialite', 'Applications' } | ForEach-Object { Get-TweakPlan $_ } | Where-Object { $_.Status -eq 'A-faire' })
    $main = @($plans | Where-Object { -not $_.Tweak.Personal }); $extra = @($plans | Where-Object { $_.Tweak.Personal })
    if (-not $plans.Count) { Say '  Rien à retirer.' 'Green'; return 0 }
    $show = { param($items) for ($i = 0; $i -lt $items.Count; $i++) {
        Say ("  {0,2}. {1}" -f ($i + 1), $items[$i].Tweak.Name) 'White'
        if ($items[$i].Tweak.Note -and $items[$i].Tweak.Cat -eq 'Confidentialite') { Say "      Attention : $($items[$i].Tweak.Note)" 'Yellow' } } }
    if ($main.Count) {
        Say '  Sera retiré ou coupé :'; & $show $main
        if (-not $script:AssumeYes) {
            $keep = @(Select-ByNumber $main (Read-Answer 'Numéros à GARDER [Entrée = tout retirer]') | ForEach-Object { $_.Tweak.Id })
            $main = @($main | Where-Object { $keep -notcontains $_.Tweak.Id })
        }
    }
    if ($extra.Count) {
        Say; Say '  Souvent utilisées, gardées par défaut :'; & $show $extra
        if (-not $script:AssumeYes) { $main += @(Select-ByNumber $extra (Read-Answer 'Numéros à retirer AUSSI [Entrée = aucun]')) }
    }
    if (-not $main.Count) { Say '  Rien de choisi.'; return 0 }
    Say; Say "  Les données locales des applications retirées sont perdues. Une appli que Windows n'a pas gardée se reprend dans le Store." 'Yellow'
    if ($DryRun) { Say "  Simulation : $($main.Count) élément(s), rien n'a été modifié." 'Cyan'; return 0 }
    if (-not (Confirm-Step "Retirer ou couper ces $($main.Count) élément(s) ?")) { return 0 }
    if (-not (Confirm-RestorePoint)) { return 3 }
    Say '  PC fraîchement installé ? Windows ajoute des applis pendant les premières heures : relance le débloat demain.' 'Yellow'
    return Invoke-Session $main 'Débloat maximum'
}

function Show-Persistence {
    # À lancer après un redémarrage ou une mise à jour : relit chaque réglage des sessions actives.
    $seen = @{}; $ok = 0; $bad = 0
    $all = @(Get-Catalog)
    foreach ($j in @(Get-Journals | Where-Object { -not $_.Undone })) {
        foreach ($e in $j.Entries) {
            # La session la plus récente fait foi quand un réglage apparaît deux fois.
            if ($e.Restored -or $seen.ContainsKey($e.Key)) { continue }
            $seen[$e.Key] = $true
            $t = @($all | Where-Object { $_.Id -eq $e.Tweak })
            $c = @($t | ForEach-Object { $_.Changes } | Where-Object { (Get-ChangeKey $_) -eq $e.Key })
            if ($c.Count -ne 1) { continue }
            $now = Get-ChangeState $c[0] $e.After.Scheme
            # Service réparé : Windows peut changer son mode, seul « désactivé » est un retour en arrière.
            $holds = if ($null -eq $now) { $false } elseif ($t[0].Cat -eq 'Reparation') { $now.Value -ne 'disabled' } else { Test-SameState $now $e.After }
            if ($holds) { $ok++ } else { $bad++; Say "  [REVENU] $($t[0].Name)" 'Yellow' }
        }
    }
    Say "  $ok valeur(s) en place, $bad revenue(s) à un autre état." $(if ($bad) { 'Yellow' } else { 'Green' })
}

function Start-Undo {
    $open = @(Get-Journals | Where-Object { -not $_.Undone -and $_.Entries.Count })
    if ($Session) { $open = @($open | Where-Object { $_.Id -eq $Session }) }
    if (-not $open.Count) { Say '  Aucune session à annuler.' 'Yellow'; return 0 }
    $j = $open[0]
    if (-not $script:AssumeYes -and -not $Session -and $open.Count -gt 1) {
        for ($i = 0; $i -lt $open.Count; $i++) { Say "  $($i + 1). $($open[$i].Id) - $($open[$i].Label) ($($open[$i].Entries.Count) changement(s))" }
        $pick = @(Select-ByNumber $open (Read-Answer 'Session à annuler [numéro]'))
        if (-not $pick.Count) { return 0 }
        $j = $pick[0]
    } elseif (-not (Confirm-Step "Annuler la session $($j.Id) - $($j.Label) ?")) { return 0 }
    if (Undo-Journal $j) { Say '  Terminé. Redémarre pour que tout prenne effet.' 'Green'; return 0 }
    return 1
}

# ============================================================ Boîte à outils

function Invoke-Visible([string]$File, [string[]]$Arguments) {
    & $File @Arguments | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "$File : code $LASTEXITCODE" }
}

function Repair-Appx([string]$Name) {
    $p = Get-AppxInfo $Name
    if (-not $p) { $p = Get-AppxPackage -AllUsers -Name $Name | Select-Object -First 1 | ForEach-Object { [pscustomobject]@{ Family = $_.PackageFamilyName; Location = $_.InstallLocation } } }
    if (-not $p) { throw "$Name est absent de ce Windows. Essaie : wsreset.exe -i (réinstalle le Store), puis réinstalle depuis le Store." }
    Restore-AppxForUser (New-State $true $p.Family $null $null $p.Location)
    Say "  $Name réenregistré." 'Green'
}

function Clear-OldFiles([string[]]$Folders, [int]$Days) {
    $limit = (Get-Date).AddDays(-$Days); $freed = 0
    foreach ($dir in $Folders) {
        if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { continue }
        # On ne suit pas les jonctions : elles peuvent pointer vers des dossiers personnels.
        $stack = New-Object System.Collections.Stack; $stack.Push($dir)
        while ($stack.Count) {
            foreach ($item in @(Get-ChildItem -LiteralPath $stack.Pop() -Force -ErrorAction SilentlyContinue)) {
                if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
                if ($item.PSIsContainer) { $stack.Push($item.FullName) }
                elseif ($item.LastWriteTime -lt $limit -and $item.CreationTime -lt $limit) {
                    $size = $item.Length
                    try { Remove-Item -LiteralPath $item.FullName -Force; $freed += $size } catch { $null = $_ }
                }
            }
        }
    }
    Say "  $([math]::Round($freed / 1MB, 1)) Mo libérés." 'Green'
}

function New-Tool($Id, $Cat, $Name, [scriptblock]$Action, [string]$Warn = '') { @{ Id = $Id; Cat = $Cat; Name = $Name; Action = $Action; Warn = $Warn } }

function Get-Tools {
    # Warn renseigné = l'outil modifie quelque chose et demande toujours confirmation.
    New-Tool 'probe' 'Diagnostic' 'Diagnostic complet' { Show-Probe }
    New-Tool 'dpc' 'Diagnostic' 'Mesurer la charge DPC et interruptions (10 s)' {
        $s = @(1..10 | ForEach-Object { Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'"; Start-Sleep -Seconds 1 })
        foreach ($m in 'PercentDPCTime', 'PercentInterruptTime') {
            $x = $s | Measure-Object $m -Average -Maximum
            Say "  $m : moyenne $([math]::Round($x.Average, 1)) %, maximum $($x.Maximum) %"
        }
        Say '  Au repos, une moyenne au-dessus de quelques % oriente vers un pilote (réseau, audio, GPU).'
    }
    New-Tool 'top' 'Diagnostic' 'Processus les plus gourmands' {
        Get-Process | Sort-Object WorkingSet64 -Descending | Select-Object -First 15 Name, Id, @{ n = 'Mémoire (Mo)'; e = { [int]($_.WorkingSet64 / 1MB) } } | Format-Table -AutoSize | Out-Host
    }
    New-Tool 'startup' 'Diagnostic' 'Programmes lancés au démarrage' {
        Get-CimInstance Win32_StartupCommand | Select-Object Name, Command, Location | Format-List | Out-Host
        Say '  Pour en désactiver : Gestionnaire des tâches > Applications de démarrage.'
    }
    New-Tool 'events' 'Diagnostic' 'Erreurs système des 7 derniers jours' {
        $e = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Level = 1, 2; StartTime = (Get-Date).AddDays(-7) } -MaxEvents 500 -ErrorAction SilentlyContinue)
        if ($e.Count) { $e | Group-Object ProviderName, Id | Sort-Object Count -Descending | Select-Object -First 15 Count, Name | Format-Table -AutoSize | Out-Host } else { Say '  Aucune erreur.' 'Green' }
    }
    New-Tool 'battery' 'Diagnostic' 'Rapport de batterie' {
        $f = Join-Path $env:TEMP 'titane-batterie.html'; Invoke-Visible 'powercfg.exe' @('/batteryreport', '/output', $f); Say "  $f" 'Green'
    }

    New-Tool 'fix-services' 'Réparation' 'Réactiver les services coupés par un autre optimiseur' {
        $null = Start-Selection @(Get-Catalog | Where-Object { $_.Cat -eq 'Reparation' }) 'Réparation des services'
    }
    New-Tool 'sfc' 'Réparation' 'Vérifier les fichiers système (SFC)' { Invoke-Visible 'sfc.exe' @('/scannow') } 'Peut remplacer des fichiers système abîmés. Durée : 5 à 20 min.'
    New-Tool 'dism' 'Réparation' "Réparer l'image Windows (DISM)" { Invoke-Visible 'dism.exe' @('/Online', '/Cleanup-Image', '/RestoreHealth') } 'Télécharge des fichiers depuis Windows Update. Durée : 5 à 30 min.'
    New-Tool 'dism-check' 'Réparation' "Vérifier l'image Windows, sans réparer" { Invoke-Visible 'dism.exe' @('/Online', '/Cleanup-Image', '/CheckHealth') }
    New-Tool 'chkdsk' 'Réparation' 'Analyser le disque système en ligne' { Invoke-Visible 'chkdsk.exe' @($env:SystemDrive, '/scan') } 'Analyse seulement, mais sollicite le disque.'
    New-Tool 'bcd' 'Réparation' "Retirer les réglages d'horloge du démarrage" {
        $enum = (Invoke-Native 'bcdedit.exe' @('/enum', '{current}')).Out
        $found = @('useplatformclock', 'useplatformtick', 'disabledynamictick', 'tscsyncpolicy' | Where-Object { $enum -match "(?m)^$_\s" })
        if (-not $found.Count) { Say '  Rien à retirer.' 'Green' }
        foreach ($v in $found) { Invoke-Visible 'bcdedit.exe' @('/deletevalue', '{current}', $v) }
    } "Remet l'horloge par défaut de Windows. Non inclus dans -Undo."

    New-Tool 'net-test' 'Réseau' 'Tester la connexion' {
        if (Test-Network) { Say '  DNS et HTTPS fonctionnent.' 'Green' } else { Say '  Pas de connexion.' 'Red' }
    }
    New-Tool 'net-info' 'Réseau' 'Cartes, adresses et DNS' { Invoke-Visible 'ipconfig.exe' @('/all') }
    New-Tool 'flush-dns' 'Réseau' 'Vider le cache DNS' { Invoke-Visible 'ipconfig.exe' @('/flushdns') }
    New-Tool 'net-reset' 'Réseau' 'Réinitialiser Winsock et TCP/IP' {
        Invoke-Visible 'netsh.exe' @('winsock', 'reset')
        # netsh int ip reset renvoie souvent 1 (une clé verrouillée) alors que le reste a réussi.
        $r = Invoke-Native 'netsh.exe' @('int', 'ip', 'reset'); Say $r.Out; Say '  Redémarre le PC.' 'Yellow'
    } 'Efface une adresse IP fixe et peut casser un VPN. À réserver à un réseau déjà en panne. Non inclus dans -Undo.'

    New-Tool 'fix-store' 'Applications' 'Réparer le Microsoft Store' { Repair-Appx 'Microsoft.WindowsStore' } 'Réenregistre le Store pour ton compte.'
    New-Tool 'fix-snip' 'Applications' "Réparer l'outil Capture d'écran" { Repair-Appx 'Microsoft.ScreenSketch' } "Réenregistre l'outil pour ton compte."
    New-Tool 'fix-winget' 'Applications' 'Réparer winget' { Repair-Appx 'Microsoft.DesktopAppInstaller' } 'Réenregistre winget pour ton compte.'
    New-Tool 'fix-edge' 'Applications' 'Réparer Edge ou NVIDIA App (Paramètres)' { Start-Process 'ms-settings:appsfeatures'; Say '  Cherche l''application > ... > Modifier > Réparer.' }
    New-Tool 'apps' 'Applications' 'Lister les applications du Store installées' {
        Get-AppxPackage | Where-Object { -not $_.IsFramework } | Sort-Object Name | Select-Object Name, Version | Format-Table -AutoSize | Out-Host
    }
    New-Tool 'updates' 'Applications' 'Lister les mises à jour disponibles (winget)' { Invoke-Visible 'winget.exe' @('upgrade', '--disable-interactivity') }

    New-Tool 'temp' 'Stockage' 'Supprimer les fichiers temporaires de plus de 7 jours' {
        Clear-OldFiles @($env:TEMP, "$env:SystemRoot\Temp") 7
    } 'Suppression définitive.'
    New-Tool 'retrim' 'Stockage' 'Lancer un TRIM du disque système' { Optimize-Volume -DriveLetter $env:SystemDrive[0] -ReTrim -Verbose } 'Sans risque pour les données.'
    New-Tool 'smart' 'Stockage' 'Santé des disques' {
        Get-PhysicalDisk | Select-Object FriendlyName, MediaType, HealthStatus, @{ n = 'Go'; e = { [int]($_.Size / 1GB) } } | Format-Table -AutoSize | Out-Host
    }
    New-Tool 'winsxs' 'Stockage' 'Nettoyer les anciennes mises à jour Windows' { Invoke-Visible 'dism.exe' @('/Online', '/Cleanup-Image', '/StartComponentCleanup') } "Les mises à jour remplacées ne seront plus désinstallables. Durée : plusieurs minutes."
    New-Tool 'cleanmgr' 'Stockage' 'Ouvrir le nettoyage de disque Windows' { Start-Process 'cleanmgr.exe' }

    New-Tool 'gpu' 'GPU et affichage' 'Carte graphique, pilote et HAGS' {
        Get-CimInstance Win32_VideoController | Select-Object Name, DriverVersion, DriverDate, CurrentHorizontalResolution, CurrentVerticalResolution, CurrentRefreshRate | Format-List | Out-Host
        $h = Get-RegState 'HKLM\SYSTEM\CurrentControlSet\Control\GraphicsDrivers' 'HwSchMode'
        Say "  HAGS : $(if (-not $h.Exists) { 'réglage non exposé par le pilote' } elseif ($h.Value -eq 2) { 'activé' } else { 'désactivé' })"
    }
    New-Tool 'gpu-settings' 'GPU et affichage' 'Ouvrir les paramètres graphiques' { Start-Process 'ms-settings:display-advancedgraphics' }
    New-Tool 'shaders' 'GPU et affichage' 'Vider le cache DirectX' { Clear-OldFiles @("$env:LOCALAPPDATA\D3DSCache") 0 } 'Les jeux recompilent leurs shaders : saccades possibles au premier lancement.'
    # Windows 11 interdit aux scripts de couper les Widgets (pilote UCPD) : on ouvre la page, sans contourner.
    New-Tool 'widgets' 'GPU et affichage' 'Couper les Widgets (Paramètres de la barre des tâches)' { Start-Process 'ms-settings:taskbar'; Say '  Désactive l''interrupteur « Widgets ».' }
    New-Tool 'mpo' 'GPU et affichage' 'Écran qui scintille : couper MPO' { $null = Start-Selection @(Get-Tweak 'mpo-off') 'Contournement MPO' }

    New-Tool 'restore-point' 'Sauvegarde' 'Créer un point de restauration' { if (-not (New-SafetyRestorePoint)) { throw 'point de restauration non créé' } } 'Utilise un peu d''espace disque.'
    New-Tool 'sessions' 'Sauvegarde' 'Voir les sessions TITANE' {
        $j = @(Get-Journals)
        if (-not $j.Count) { Say '  Aucune session.' }
        foreach ($s in $j) { Say "  $($s.Id) - $($s.Label) - $($s.Entries.Count) changement(s)$(if ($s.Undone) { ' - annulée' })" }
    }
    New-Tool 'verify' 'Sauvegarde' 'Vérifier que les réglages tiennent (après redémarrage)' { Show-Persistence }
    New-Tool 'undo' 'Sauvegarde' 'Annuler une session TITANE' { $null = Start-Undo }
    New-Tool 'rstrui' 'Sauvegarde' 'Ouvrir la restauration du système Windows' { Start-Process 'rstrui.exe' }
}

function Invoke-Tool($Item) {
    Say-Title $Item.Name
    if ($Item.Warn) {
        Say "  $($Item.Warn)" 'Yellow'
        if ($DryRun) { Say '  Simulation : outil non lancé.' 'Cyan'; return 0 }
        if (-not (Confirm-Step '  Continuer ?')) { return 0 }
    }
    # Out-Host : la sortie de l'outil ne doit pas se mélanger au code de retour.
    try { & $Item.Action | Out-Host; return 0 } catch { Say "  Échec : $($_.Exception.Message)" 'Red'; return 1 }
}

function Start-Toolbox {
    $tools = @(Get-Tools)
    $cats = @($tools | ForEach-Object { $_.Cat } | Select-Object -Unique)
    while ($true) {
        Say-Title "Boîte à outils ($($tools.Count) outils)"
        for ($i = 0; $i -lt $cats.Count; $i++) { Say "  $($i + 1). $($cats[$i])" 'White' }
        Say '  0. Retour'
        $a = Read-Answer 'Catégorie'
        if ($a -in '0', '', 'q') { return 0 }
        $cat = @(Select-ByNumber $cats $a)
        if (-not $cat.Count) { continue }
        $sub = @($tools | Where-Object { $_.Cat -eq $cat[0] })
        Say-Title $cat[0]
        for ($i = 0; $i -lt $sub.Count; $i++) { Say "  $($i + 1). $($sub[$i].Name)$(if ($sub[$i].Warn) { ' *' })" 'White' }
        Say '  0. Retour        * = modifie le système, demande confirmation'
        $pick = @(Select-ByNumber $sub (Read-Answer 'Outil'))
        if ($pick.Count) { $null = Invoke-Tool $pick[0]; $null = Read-Answer 'Entrée pour continuer' }
    }
}

# ============================================================ Démarrage

function Show-List {
    foreach ($g in @(Get-Catalog) | Where-Object { $_.Cat -ne 'Reparation' } | Group-Object { $_.Cat }) {
        Say-Title $(if ($script:Steps.Contains($g.Name)) { $script:Steps[$g.Name] } else { $g.Name })
        foreach ($t in $g.Group) { Say ("  {0,-44} {1}{2}" -f $t.Id, $t.Name, $(if ($t.Quick) { ' [rapide]' } else { '' })) }
    }
    Say-Title 'Outils (-Tool <id>)'
    foreach ($t in Get-Tools) { Say ("  {0,-44} {1}" -f $t.Id, $t.Name) }
}

function Test-Admin {
    (New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-SameDesktopUser {
    # Élévation avec un autre compte : HKCU serait celui de l'administrateur, pas le tien.
    $mySession = [Diagnostics.Process]::GetCurrentProcess().SessionId
    $shell = @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" | Where-Object { $_.SessionId -eq $mySession })
    if (-not $shell.Count) { return $true }
    $owner = Invoke-CimMethod -InputObject $shell[0] -MethodName GetOwnerSid
    return ($owner.ReturnValue -ne 0 -or $owner.Sid -eq (Get-UserSid))
}

function Start-Menu {
    while ($true) {
        Say
        Say "  TITANE $script:Version - optimiseur Windows réversible" 'Cyan'
        Say '  1. Diagnostic (ne modifie rien)' 'White'
        Say '  2. Optimisation rapide (réglages sûrs, recommandés)' 'White'
        Say "  3. Optimisation avancée ($($script:Steps.Count + 3) étapes, tu choisis tout)" 'White'
        Say '  4. Débloat maximum (tu choisis quoi garder)' 'White'
        Say '  5. Boîte à outils' 'White'
        Say '  6. Annuler une session' 'White'
        Say '  0. Quitter'
        try {
            switch (Read-Answer 'Choix') {
                '1' { Show-Probe }
                '2' { $null = Start-Selection @(Get-Catalog | Where-Object { $_.Quick }) 'Optimisation rapide' }
                '3' { $null = Start-Advanced }
                '4' { $null = Start-Debloat }
                '5' { $null = Start-Toolbox }
                '6' { $null = Start-Undo }
                '0' { return 0 }
            }
        } catch {
            if ($_.Exception.Message -like 'Entrée terminée*') { return 0 }
            Say "  Erreur : $($_.Exception.Message)" 'Red'
        }
    }
}

function Invoke-Main {
    if ($List) { Show-List; return 0 }
    if ($env:OS -ne 'Windows_NT') { Say 'TITANE fonctionne uniquement sous Windows.' 'Red'; return 4 }
    if ($PSVersionTable.PSEdition -eq 'Core') { Say "Lance TITANE avec Windows PowerShell (powershell.exe) ou Lancer-TITANE.cmd, pas avec pwsh." 'Red'; return 4 }
    if ((Get-WindowsBuild) -lt 19041) { Say 'Windows 10 version 2004 ou plus récent requis.' 'Red'; return 4 }
    if ($ProbeOnly) { Show-Probe; return 0 }
    if (-not (Test-Admin)) { Say 'Droits administrateur requis : utilise Lancer-TITANE.cmd (seul -ProbeOnly et -List s''en passent).' 'Red'; return 4 }
    if (-not (Test-SameDesktopUser)) { Say "TITANE tourne sous un autre compte que celui de ta session : les réglages iraient au mauvais utilisateur. Connecte-toi avec un compte administrateur." 'Red'; return 4 }
    if ($Undo) { return Start-Undo }
    if ($Only) { return Start-Selection @(Get-Tweak @($Only -split ',' | ForEach-Object { $_.Trim() })) 'Réglages choisis' }
    if ($Quick) { return Start-Selection @(Get-Catalog | Where-Object { $_.Quick }) 'Optimisation rapide' }
    if ($Debloat) { return Start-Debloat }
    if ($Tool) {
        $t = @(Get-Tools | Where-Object { $_.Id -eq $Tool })
        if (-not $t.Count) { throw "Outil inconnu : $Tool (voir -List)" }
        return Invoke-Tool $t[0]
    }
    if ($Advanced) {
        if ($script:AssumeYes) { throw '-Advanced est interactif. Pour automatiser : -Only id1,id2 -Yes' }
        return Start-Advanced
    }
    if ($Toolbox) { return Start-Toolbox }
    return Start-Menu
}

# Chargé avec « . .\TITANE.ps1 » (tests) : on définit les fonctions sans rien lancer.
if ($MyInvocation.InvocationName -ne '.') {
    try { exit [int](Invoke-Main) } catch { Say "Erreur : $($_.Exception.Message)" 'Red'; exit 1 }
}
