# Modifie réellement Windows puis annule. À lancer sur une machine jetable, en administrateur.
BeforeDiscovery {
    . "$PSScriptRoot/../TITANE.ps1" -NoRestorePoint -Yes
    $ids = @(Get-Catalog | Where-Object { $_.Cat -ne 'Reparation' } | ForEach-Object { $_.Id })
    $safeTools = 'probe','dpc','top','startup','events','fix-services','dism-check','bcd','net-test','net-info','flush-dns','apps','retrim','smart','gpu','shaders','sessions','verify','temp','fix-store','fix-snip','fix-winget'
}
BeforeAll {
    # Chaque test part sans session ouverte : un échec ne doit pas en provoquer d'autres.
    function Close-Sessions { foreach ($j in @(Get-Journals | Where-Object { -not $_.Undone })) { $null = Undo-Journal $j } }
    . "$PSScriptRoot/../TITANE.ps1" -NoRestorePoint -Yes
    $script:Titane = (Resolve-Path "$PSScriptRoot/../TITANE.ps1").Path
    function Wait-AppsReady([int]$MaxSeconds) {
        # Une machine qui vient de démarrer enregistre encore les applis préinstallées du compte.
        $expected = @(Get-AppxProvisionedPackage -Online | ForEach-Object { $_.DisplayName })
        $names = @(Get-Catalog | Where-Object { $_.Cat -eq 'Applications' } | ForEach-Object { $_.Changes[0].Name } | Where-Object { $expected -contains $_ })
        # Windows 11 télécharge celle-ci à part, avec les Widgets : elle n'est pas dans la liste des préinstallées.
        if ((Get-AppxInfo 'MicrosoftWindows.Client.WebExperience') -and $names -notcontains 'Microsoft.StartExperiencesApp') { $names += 'Microsoft.StartExperiencesApp' }
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            $missing = @($names | Where-Object { -not (Get-AppxInfo $_) })
            if (-not $missing.Count -or $clock.Elapsed.TotalSeconds -ge $MaxSeconds) { break }
            Start-Sleep -Seconds 5
        }
        Write-Host "Applis attendues : $($names.Count), manquantes : $($missing -join ', '), attente : $([int]$clock.Elapsed.TotalSeconds) s"
    }
    function Initialize-TestMachine {
        Wait-AppsReady 180
        # Windows crée cette clé tout seul peu après la première connexion : on la crée d'avance.
        # D'autres réglages (web-search-off, recall-off...) couvrent la création et le retrait de clés.
        $key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\StorageSense\Parameters\StoragePolicy'
        if (-not (Test-Path $key)) { $null = New-Item $key -Force -ErrorAction Stop }
    }
    function Get-Snapshot {
        $o = @()
        foreach ($t in Get-Catalog) { foreach ($c in $t.Changes) {
            $s = Get-ChangeState $c
            # Windows bascule lui-même BITS entre manuel et automatique différé selon ses transferts en cours.
            if ((Get-ChangeKey $c) -eq 'Svc|BITS' -and $s.Value -ne 'disabled') { $s.Value = 'actif' }
            $keys = if ($c.Type -eq 'Reg') { @(Get-MissingKeys $c.Path) -join ',' }
            $o += "$(Get-ChangeKey $c) = $(if ($null -eq $s) { 'n/a' } else { "$($s.Exists)/$($s.Value)/$($s.Scheme)" }) [$keys]"
        } }
        $o -join "`n"
    }
    function Invoke-Cli([string[]]$Arguments, [string]$Stdin) {
        $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:Titane) + $Arguments
        $ErrorActionPreference = 'Continue'
        $out = if ($PSBoundParameters.ContainsKey('Stdin')) { $Stdin | & powershell.exe @a 2>&1 } else { & powershell.exe @a 2>&1 }
        [pscustomobject]@{ Code = $LASTEXITCODE; Out = (@($out) -join "`n") }
    }
}
Describe 'Aller-retour réel de chaque réglage' -Tag Reglages {
    BeforeAll { Initialize-TestMachine }
    It '<_>' -ForEach $ids {
        $t = Get-Tweak $_
        $snap = Get-Snapshot
        $plan = Get-TweakPlan $t
        if ($plan.Status -ne 'A-faire') { Set-ItResult -Skipped -Because $plan.Status; return }
        $journal = New-Journal 'test'
        Invoke-Tweak $plan $journal | Should -BeTrue
        (Get-TweakPlan $t).Status | Should -Be 'Deja'
        $u = Undo-Journal @(Get-Journals)[0]
        if ($t.Cat -eq 'Applications' -and -not (Get-AppxInfo $t.Changes[0].Name)) { Set-ItResult -Skipped -Because 'désinstallée ; Windows n''a pas gardé les fichiers (cas annoncé)'; return }
        $u | Should -BeTrue
        Get-Snapshot | Should -Be $snap
    }
    It 'valeurs opposées présentes au départ : tout est restauré' {
        $regs = @(Get-Catalog | Where-Object { $_.Cat -ne 'Reparation' } | ForEach-Object { $_.Changes } | Where-Object { $_.Type -eq 'Reg' })
        $initial = @($regs | ForEach-Object { [pscustomobject]@{ C = $_; Before = (Get-ChangeState $_); Keys = @(Get-MissingKeys $_.Path) } })
        try {
            foreach ($c in $regs) {
                $s = switch ($c.Kind) { 'DWord' { New-State $true ([int]$c.Value + 1) 'DWord' } 'String' { New-State $true '777' 'String' } 'Token' { New-State $true 'VRROptimizeEnable=0;' 'String' } }
                Set-RegState $c.Path $c.Name $s
            }
            $snap = Get-Snapshot
            $plans = @(Get-Catalog | Where-Object { @('Reparation', 'Applications') -notcontains $_.Cat } | ForEach-Object { Get-TweakPlan $_ } | Where-Object { $_.Status -eq 'A-faire' })
            Invoke-Session $plans 'complet' | Should -Be 0
            Undo-Journal @(Get-Journals)[0] | Should -BeTrue
            Get-Snapshot | Should -Be $snap
        } finally { foreach ($i in $initial) { Set-RegState $i.C.Path $i.C.Name $i.Before; Remove-EmptyKeys $i.Keys } }
    }
    It 'alimentation : part de valeurs opposées et y revient' {
        $scheme = Get-ActiveScheme; $snap = Get-Snapshot
        $balanced = '381b4222-f694-41f0-9685-ff5bb260df2e'
        $pw = @(Get-Catalog | Where-Object { $_.Cat -eq 'Energie' } | ForEach-Object { $_.Changes } | Where-Object { $_.Type -eq 'Power' })
        $null = Invoke-Native 'powercfg.exe' @('/setactive', $balanced)
        $old = @($pw | ForEach-Object { Get-ChangeState $_ })
        try {
            foreach ($c in $pw) { Set-PowerAc $balanced $c.Sub $c.Setting 1 }
            $before = Get-Snapshot
            $plans = @(Get-Catalog | Where-Object { $_.Cat -eq 'Energie' } | ForEach-Object { Get-TweakPlan $_ } | Where-Object { $_.Status -eq 'A-faire' })
            $plans.Count | Should -Be 3
            Invoke-Session $plans 'energie' | Should -Be 0
            Undo-Journal @(Get-Journals)[0] | Should -BeTrue
            Get-Snapshot | Should -Be $before
        } finally {
            for ($i = 0; $i -lt $pw.Count; $i++) { if ($old[$i]) { Set-PowerAc $balanced $pw[$i].Sub $pw[$i].Setting $old[$i].Value } }
            $null = Invoke-Native 'powercfg.exe' @('/setactive', $scheme)
        }
        Get-Snapshot | Should -Be $snap
    }
    It 'répare un service Windows Update désactivé' {
        $old = Get-ServiceMode 'wuauserv'
        try {
            Set-ServiceMode 'wuauserv' 'disabled'
            @(Get-StackedTweaks) -join ';' | Should -Match 'wuauserv'
            (Invoke-Cli @('-Tool', 'fix-services', '-Yes', '-NoRestorePoint')).Code | Should -Be 0
            Get-ServiceMode 'wuauserv' | Should -Be 'demand'
        } finally { Close-Sessions; Set-ServiceMode 'wuauserv' $old }
    }
}
Describe 'Ligne de commande et menus (powershell.exe)' -Tag Commandes {
    BeforeAll { Initialize-TestMachine }
    BeforeEach { Close-Sessions }
    AfterEach { Close-Sessions }
    It '-List et -ProbeOnly' {
        (Invoke-Cli @('-List')).Code | Should -Be 0
        $r = Invoke-Cli @('-ProbeOnly'); $r.Code | Should -Be 0 -Because $r.Out; $r.Out | Should -Match 'Processeur'
    }
    It 'rapide : simulation, application, seconde exécution, annulation' {
        $snap = Get-Snapshot
        $r = Invoke-Cli @('-Quick', '-DryRun', '-Yes'); $r.Code | Should -Be 0 -Because $r.Out
        Get-Snapshot | Should -Be $snap
        $r = Invoke-Cli @('-Quick', '-Yes', '-NoRestorePoint'); $r.Code | Should -Be 0 -Because $r.Out
        Get-Snapshot | Should -Not -Be $snap
        (Invoke-Cli @('-Quick', '-Yes', '-NoRestorePoint')).Out | Should -Match 'Rien'
        $r = Invoke-Cli @('-Undo', '-Yes'); $r.Code | Should -Be 0 -Because $r.Out
        Get-Snapshot | Should -Be $snap
    }
    It 'débloat maximum puis rapide : Windows marche encore, et tout s''annule' {
        # Certaines images de test livrent Windows Update déjà désactivé.
        $script:Wu = Get-ServiceMode 'wuauserv'
        if ($script:Wu -eq 'disabled') { Set-ServiceMode 'wuauserv' 'demand' }
        $snap = Get-Snapshot
        (Invoke-Cli @('-Debloat', '-DryRun', '-Yes')).Code | Should -Be 0
        Get-Snapshot | Should -Be $snap
        foreach ($mode in '-Debloat', '-Quick') {
            $r = Invoke-Cli @($mode, '-Yes', '-NoRestorePoint'); $r.Code | Should -Be 0 -Because $r.Out
            Write-Host $r.Out
        }
        @(Get-Catalog | Where-Object { $_.Cat -eq 'Applications' -and -not $_.Personal } | Where-Object { Get-AppxInfo $_.Changes[0].Name }).Count | Should -Be 0
        $v = Invoke-Cli @('-Tool', 'verify'); $v.Out | Should -Match ' 0 revenue' -Because $v.Out

        # Les pannes reprochées aux autres optimiseurs
        Test-Network | Should -BeTrue
        $edge = "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe"
        $out = Join-Path $TestDrive 'edge.txt'
        $p = Start-Process $edge -ArgumentList '--headless', '--disable-gpu', '--no-first-run', "--user-data-dir=$TestDrive\edge", '--dump-dom', 'https://www.microsoft.com' -RedirectStandardOutput $out -PassThru
        if (-not $p.WaitForExit(60000)) { $p.Kill() }
        (Get-Content $out -Raw) | Should -Match '<html'
        foreach ($s in 'wuauserv', 'BITS', 'CryptSvc') { Start-Service $s; (Get-Service $s).Status | Should -Be 'Running' }
        (New-Object -ComObject Microsoft.Update.Session).CreateUpdateSearcher().GetTotalHistoryCount() | Should -BeGreaterOrEqual 0
        foreach ($a in 'Microsoft.WindowsStore', 'Microsoft.ScreenSketch', 'Microsoft.WindowsCalculator') {
            $x = Get-AppxPackage $a; if ($x) { "$($x.Status)" | Should -Be 'Ok' -Because $a }
        }

        foreach ($i in 1, 2) { $r = Invoke-Cli @('-Undo', '-Yes'); $r.Code | Should -Be 0 -Because $r.Out; Write-Host $r.Out }
        if ($r.Out -notmatch 'REINSTALLER') { Get-Snapshot | Should -Be $snap }
        if ($script:Wu -eq 'disabled') { Stop-Service wuauserv -Force; Set-ServiceMode 'wuauserv' 'disabled' }
    }
    It '-Only avec plusieurs identifiants' {
        $snap = Get-Snapshot
        $r = Invoke-Cli @('-Only', 'faststart-off,web-search-off', '-Yes', '-NoRestorePoint'); $r.Code | Should -Be 0 -Because $r.Out
        (Get-TweakPlan (Get-Tweak 'web-search-off')).Status | Should -Be 'Deja'
        (Invoke-Cli @('-Undo', '-Yes')).Code | Should -Be 0
        Get-Snapshot | Should -Be $snap
    }
    It 'le lanceur .cmd démarre TITANE (déjà administrateur)' {
        $cmd = (Resolve-Path "$PSScriptRoot/../Lancer-TITANE.cmd").Path
        $out = @('0' | & cmd.exe /c $cmd 2>&1) -join "`n"
        $out | Should -Match '1\. Diagnostic'
        $out | Should -Match '0\. Quitter'
    }
    It 'identifiant inconnu : erreur, code 1' { (Invoke-Cli @('-Only', 'nimporte')).Code | Should -Be 1 }
    It 'menu principal, boîte à outils, sortie' { $r = Invoke-Cli @() "9`n5`n4`n3`n`n0`n0"; $r.Code | Should -Be 0 -Because $r.Out; $r.Out | Should -Match 'outils\)' }
    It 'avancé : 13 étapes en répondant r partout, puis annulation' {
        $snap = Get-Snapshot
        # Une question par étape qui a quelque chose à proposer, puis la confirmation.
        $n = @(Get-Catalog | Where-Object { $script:Steps.Contains($_.Cat) } | Where-Object { (Get-TweakPlan $_).Status -eq 'A-faire' } | ForEach-Object { $_.Cat } | Select-Object -Unique).Count
        $r = Invoke-Cli @('-Advanced', '-NoRestorePoint') (("r`n" * $n) + 'o')
        $r.Code | Should -Be 0 -Because $r.Out
        $r.Out | Should -Match '13/13'
        Get-Snapshot | Should -Not -Be $snap
        $null = Invoke-Cli @('-Undo', '-Yes')
        Get-Snapshot | Should -Be $snap
    }
    It 'entrée coupée : s''arrête sans boucler' { (Invoke-Cli @() '').Code | Should -BeIn 0, 1 }
}
Describe 'Boîte à outils' -Tag Outils {
    It 'outil <_>' -ForEach $safeTools {
        $r = Invoke-Cli @('-Tool', $_, '-Yes', '-NoRestorePoint')
        Write-Host $r.Out
        if ($r.Code -ne 0 -and $r.Out -match 'est absent de ce Windows') { Set-ItResult -Skipped -Because 'application absente'; return }
        $r.Code | Should -Be 0 -Because $r.Out
    }
}
Describe 'Journal protégé' -Tag Outils {
    It 'les utilisateurs simples ne peuvent pas écrire dans le dossier' {
        $null = Initialize-StateRoot
        $acl = Get-Acl $script:StateRoot
        $acl.AreAccessRulesProtected | Should -BeTrue
        $w = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | Where-Object { @('S-1-5-18', 'S-1-5-32-544') -notcontains $_.IdentityReference.Value -and ($_.FileSystemRights -band [Security.AccessControl.FileSystemRights]::Write) })
        $w.Count | Should -Be 0
    }
}
