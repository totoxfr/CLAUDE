# Logique du moteur sur un faux Windows en mémoire. Fonctionne aussi sous Linux.
BeforeAll {
    . "$PSScriptRoot/../TITANE.ps1" -NoRestorePoint -Yes
    function New-FakeWindows {
        $script:Reg = @{}; $script:Svc = @{}; $script:Broken = $null
        $script:StateRoot = Join-Path $TestDrive ([guid]::NewGuid())
    }
    function Get-Plans($Ids) { @(Get-Tweak $Ids | ForEach-Object { Get-TweakPlan $_ }) }
}
Describe 'Moteur' {
    BeforeEach {
        New-FakeWindows
        Mock Say {}
        Mock Get-WindowsBuild { 26100 }
        Mock Get-UserSid { 'S-1-test' }
        Mock Initialize-StateRoot { $d = Join-Path $script:StateRoot 'sessions'; $null = New-Item -ItemType Directory $d -Force; $d }
        Mock Get-RegState { $k = "$Path|$Name"; if ($script:Reg.ContainsKey($k)) { [pscustomobject]@{ Exists = $true; Kind = $script:Reg[$k].Kind; Value = $script:Reg[$k].Value } } else { [pscustomobject]@{ Exists = $false; Kind = $null; Value = $null } } }
        Mock Set-RegState {
            if ($script:Broken -eq $Name) { throw 'accès refusé' }
            if ($State.Exists) { $script:Reg["$Path|$Name"] = @{ Kind = $State.Kind; Value = $State.Value } } else { $script:Reg.Remove("$Path|$Name") }
        }
        Mock Get-MissingKeys { @() }
        Mock Remove-EmptyKeys {}
        Mock Get-ServiceMode { $script:Svc[$Name] }
        Mock Set-ServiceMode { $script:Svc[$Name] = $Mode }
        Mock Get-ActiveScheme { 'plan' }
        Mock Get-PowerAc { 1 }
        Mock Set-PowerAc {}
        Mock Get-Health { [ordered]@{ Reseau = $true; Store = $true } }
    }
    It 'applique puis annule à l''identique (valeur absente et valeur présente)' {
        $script:Reg['HKCU\Control Panel\Mouse|MouseSpeed'] = @{ Kind = 'String'; Value = '1' }
        Invoke-Session (Get-Plans 'mouse-accel-off') 't' | Should -Be 0
        $script:Reg.Count | Should -Be 3
        Undo-Journal @(Get-Journals)[0] | Should -BeTrue
        $script:Reg.Count | Should -Be 1
        $script:Reg['HKCU\Control Panel\Mouse|MouseSpeed'].Value | Should -BeExactly '1'
        @(Get-Journals)[0].Undone | Should -BeTrue
    }
    It 'annule le réglage entier si une de ses valeurs échoue' {
        $script:Broken = 'MouseThreshold2'
        Invoke-Session (Get-Plans 'mouse-accel-off') 't' | Should -Be 1
        $script:Reg.Count | Should -Be 0
    }
    It 'détecte une écriture ignorée par Windows' {
        Mock Set-RegState {}
        Invoke-Session (Get-Plans 'faststart-off') 't' | Should -Be 1
    }
    It 'journalise avant de modifier' {
        Mock Set-RegState { @(Get-Journals)[0].Entries.Count | Should -Be 1; $script:Reg["$Path|$Name"] = @{ Kind = $State.Kind; Value = $State.Value } }
        Invoke-Session (Get-Plans 'faststart-off') 't' | Should -Be 0
    }
    It 'ne touche pas à une valeur changée par l''utilisateur depuis' {
        $null = Invoke-Session (Get-Plans 'menu-delay') 't'
        $script:Reg['HKCU\Control Panel\Desktop|MenuShowDelay'].Value = '250'
        $null = Undo-Journal @(Get-Journals)[0]
        $script:Reg['HKCU\Control Panel\Desktop|MenuShowDelay'].Value | Should -Be '250'
    }
    It 'annule tout si un composant ne marche plus après' {
        $script:Calls = 0
        Mock Get-Health { $script:Calls++; [ordered]@{ Reseau = ($script:Calls -eq 1) } }
        Invoke-Session (Get-Plans 'menu-delay') 't' | Should -Be 2
        $script:Reg.Count | Should -Be 0
    }
    It 'préserve les autres options de la chaîne DirectX' {
        $k = 'HKCU\Software\Microsoft\DirectX\UserGpuPreferences|DirectXUserGlobalSettings'
        $script:Reg[$k] = @{ Kind = 'String'; Value = 'VRROptimizeEnable=0;SwapEffectUpgradeEnable=0;' }
        $null = Invoke-Session (Get-Plans 'windowed-opt') 't'
        $script:Reg[$k].Value | Should -Be 'VRROptimizeEnable=0;SwapEffectUpgradeEnable=1;'
        (Get-TweakPlan (Get-Tweak 'windowed-opt')).Status | Should -Be 'Deja'
        $null = Undo-Journal @(Get-Journals)[0]
        $script:Reg[$k].Value | Should -Be 'VRROptimizeEnable=0;SwapEffectUpgradeEnable=0;'
    }
    It 'refuse un journal qui vise une cible hors catalogue' {
        $j = New-Journal 'faux'
        $j.Entries = @([pscustomobject]@{ Tweak = 'menu-delay'; Key = 'Reg|HKLM\SOFTWARE\Evil|Run'; Before = (New-State $true 'x' 'String'); After = (New-State $false $null); CreatedKeys = @(); Restored = $false })
        Undo-Journal $j | Should -BeFalse
        $script:Reg.Count | Should -Be 0
    }
    It 'refuse d''annuler la session d''un autre compte' {
        $null = Invoke-Session (Get-Plans 'menu-delay') 't'
        Mock Get-UserSid { 'S-1-autre' }
        { Undo-Journal @(Get-Journals)[0] } | Should -Throw '*autre compte*'
    }
    It 'ne propose pas HAGS si le pilote ne l''expose pas' { (Get-Plans 'hags-on')[0].Status | Should -Be 'Indisponible' }
    It 'ne propose pas les réglages Windows 11 sur Windows 10' {
        Mock Get-WindowsBuild { 19045 }
        (Get-Plans 'windowed-opt')[0].Status | Should -Be 'Indisponible'
    }
    It 'répare un service désactivé, mais ignore un service déjà actif' {
        $script:Svc = @{ wuauserv = 'disabled'; UsoSvc = 'auto' }
        (Get-Plans 'fix-UsoSvc')[0].Status | Should -Be 'Deja'
        Invoke-Session (Get-Plans 'fix-wuauserv') 't' | Should -Be 0
        $script:Svc.wuauserv | Should -Be 'demand'
    }
    Context 'Débloat' {
        BeforeEach {
            $script:Apps = @{}
            foreach ($a in 'Microsoft.BingNews', 'Microsoft.BingWeather', 'MSTeams', 'Microsoft.WindowsStore') { $script:Apps[$a] = 1 }
            Mock Get-AppxInfo { if ($script:Apps.ContainsKey($Name)) { [pscustomobject]@{ FullName = $Name; Family = "$($Name)_x"; Location = 'C:\perdu' } } }
            Mock Remove-AppxForUser { $script:Apps.Remove($FullName) }
            Mock Get-TaskMode { $script:TaskState }
            Mock Set-TaskMode { $script:TaskState = $Mode }
            $script:TaskState = 'Disabled'
        }
        It 'retire le superflu, garde les applis personnelles et le Store' {
            Start-Debloat | Should -Be 0
            @($script:Apps.Keys | Sort-Object) -join ',' | Should -Be 'Microsoft.WindowsStore,MSTeams'
        }
        It 'respecte les numéros à garder et ceux à ajouter' {
            $script:AssumeYes = $false
            $main = @(Get-Catalog | Where-Object { $_.Cat -in 'Services', 'Confidentialite', 'Applications' } | ForEach-Object { Get-TweakPlan $_ } | Where-Object { $_.Status -eq 'A-faire' -and -not $_.Tweak.Personal } | ForEach-Object { $_.Tweak.Id })
            $script:KeepNumber = [array]::IndexOf($main, 'app-Microsoft.BingNews') + 1
            Mock Read-Answer { if ($Prompt -like '*GARDER*') { "$script:KeepNumber" } else { '1' } }
            Mock Confirm-Step { $true }
            try { Start-Debloat | Should -Be 0 } finally { $script:AssumeYes = $true }
            @($script:Apps.Keys | Sort-Object) -join ',' | Should -Be 'Microsoft.BingNews,Microsoft.WindowsStore'
        }
        It 'une appli non restaurable est signalée sans bloquer l''annulation' {
            $null = Invoke-Session (Get-Plans @('app-Microsoft.BingNews', 'menu-delay')) 't'
            Undo-Journal @(Get-Journals)[0] | Should -BeTrue
            $script:Reg.Count | Should -Be 0
            Should -Invoke Say -ParameterFilter { $Text -like '*A REINSTALLER*BingNews_x' }
        }
        It 'coupe puis réactive une tâche de télémétrie' {
            $script:TaskState = 'Enabled'
            Invoke-Session (Get-Plans 'task-ceip') 't' | Should -Be 0
            $script:TaskState | Should -Be 'Disabled'
            Undo-Journal @(Get-Journals)[0] | Should -BeTrue
            $script:TaskState | Should -Be 'Enabled'
        }
    }
    It 'verify signale un réglage remis par Windows' {
        $null = Invoke-Session (Get-Plans @('menu-delay', 'faststart-off')) 't'
        $script:Reg['HKCU\Control Panel\Desktop|MenuShowDelay'].Value = '400'
        Show-Persistence
        Should -Invoke Say -ParameterFilter { $Text -like '*1 valeur(s) en place, 1 revenue*' }
    }
    It 'verify accepte un service réparé dont Windows a changé le mode' {
        $script:Svc = @{ UsoSvc = 'disabled' }
        $null = Invoke-Session (Get-Plans 'fix-UsoSvc') 't'
        $script:Svc.UsoSvc = 'auto'
        Show-Persistence
        Should -Invoke Say -ParameterFilter { $Text -like '*1 valeur(s) en place, 0 revenue*' }
        $script:Svc.UsoSvc = 'disabled'
        Show-Persistence
        Should -Invoke Say -ParameterFilter { $Text -like '*0 valeur(s) en place, 1 revenue*' }
    }
    It 'DryRun n''écrit rien' {
        $DryRun = $true
        Start-Selection @(Get-Catalog | Where-Object Quick) 't' | Should -Be 0
        Should -Invoke Set-RegState -Times 0 -Exactly
        Should -Invoke Set-ServiceMode -Times 0 -Exactly
        Should -Invoke Set-PowerAc -Times 0 -Exactly
    }
    It '-Yes sans point de restauration possible s''arrête sans rien modifier' {
        Mock Confirm-RestorePoint { $false }
        Start-Selection (Get-Tweak 'menu-delay') 't' | Should -Be 3
        $script:Reg.Count | Should -Be 0
    }
}
Describe 'Garde-fous et catalogue' {
    It 'le catalogue entier passe les garde-fous' { foreach ($t in Get-Catalog) { foreach ($c in $t.Changes) { { Assert-ChangeAllowed $t $c } | Should -Not -Throw } } }
    It 'identifiants et cibles uniques' {
        $c = @(Get-Catalog)
        @($c.Id | Select-Object -Unique).Count | Should -Be $c.Count
        $k = @($c | Where-Object { $_.Cat -ne 'Reparation' } | ForEach-Object { $_.Changes } | ForEach-Object { Get-ChangeKey $_ })
        @($k | Select-Object -Unique).Count | Should -Be $k.Count
    }
    It 'les outils ont des identifiants uniques et sont répartis en 7 catégories' {
        $t = @(Get-Tools); @($t.Id | Select-Object -Unique).Count | Should -Be $t.Count
        @($t.Cat | Select-Object -Unique).Count | Should -Be 7
    }
    It 'bloque <n>' -ForEach @(
        @{ n = 'service désactivé'; c = @{ Type = 'Svc'; Name = 'MapsBroker'; Value = 'disabled' } }
        @{ n = 'Windows Update'; c = @{ Type = 'Svc'; Name = 'wuauserv'; Value = 'demand' } }
        @{ n = 'Store'; c = @{ Type = 'Appx'; Name = 'Microsoft.WindowsStore' } }
        @{ n = 'Capture'; c = @{ Type = 'Appx'; Name = 'Microsoft.ScreenSketch' } }
        @{ n = 'tâche Windows Update'; c = @{ Type = 'Task'; Path = '\Microsoft\Windows\UpdateOrchestrator\'; Name = 'x'; Value = 'Disabled' } }
        @{ n = 'NVIDIA'; c = @{ Type = 'Appx'; Name = 'NVIDIACorp.NVIDIAControlPanel' } }
        @{ n = 'TCP/IP'; c = @{ Type = 'Reg'; Path = 'HKLM\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters'; Name = 'x'; Value = 1 } }
        @{ n = 'Widgets (verrouillé par Windows)'; c = @{ Type = 'Reg'; Path = 'HKLM\SOFTWARE\Policies\Microsoft\Dsh'; Name = 'x'; Value = 0 } }
        @{ n = 'Edge'; c = @{ Type = 'Reg'; Path = 'HKLM\SOFTWARE\Policies\Microsoft\Edge'; Name = 'x'; Value = 1 } }
    ) { { Assert-ChangeAllowed @{ Id = 'x'; Cat = 'Noyau' } $c } | Should -Throw 'Garde-fou*' }
    It 'aucun téléchargement ni exécution de code distant dans le script' {
        [IO.File]::ReadAllText((Resolve-Path "$PSScriptRoot/../TITANE.ps1")) | Should -Not -Match 'Invoke-WebRequest|Invoke-RestMethod|DownloadString|DownloadFile|Invoke-Expression|\biex\b|EncodedCommand'
    }
}
Describe 'Nettoyage des fichiers temporaires' {
    It 'garde les fichiers récents et ne suit pas les liens' {
        Mock Say {}
        $t = Join-Path $TestDrive 'temp'; $perso = Join-Path $TestDrive 'perso'
        $null = New-Item -ItemType Directory $t, $perso
        foreach ($f in "$t/vieux", "$t/recent", "$perso/photo") { Set-Content $f 'x' }
        foreach ($f in "$t/vieux", "$perso/photo") { $i = Get-Item $f; $i.CreationTime = $i.LastWriteTime = (Get-Date).AddDays(-30) }
        $null = New-Item -ItemType $(if ($env:OS) { 'Junction' } else { 'SymbolicLink' }) -Path "$t/lien" -Target $perso
        Clear-OldFiles @($t) 7
        "$t/recent", "$perso/photo" | Should -Exist
        if ($env:OS) { "$t/vieux" | Should -Not -Exist }
    }
}
