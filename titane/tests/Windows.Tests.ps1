# Modifie réellement Windows puis annule. À lancer sur une machine jetable, en administrateur.
BeforeDiscovery {
    . "$PSScriptRoot/../TITANE.ps1" -NoRestorePoint -Yes
    $ids = @(Get-Catalog | Where-Object { $_.Cat -ne 'Reparation' } | ForEach-Object { $_.Id })
    $safeTools = 'probe','dpc','top','startup','events','fix-services','dism-check','bcd','net-test','net-info','flush-dns','apps','retrim','smart','gpu','shaders','sessions','temp','fix-store','fix-snip','fix-winget'
}
BeforeAll {
    . "$PSScriptRoot/../TITANE.ps1" -NoRestorePoint -Yes
    $script:Titane = (Resolve-Path "$PSScriptRoot/../TITANE.ps1").Path
    function Get-Snapshot {
        $o = @()
        foreach ($t in Get-Catalog) { foreach ($c in $t.Changes) {
            $s = Get-ChangeState $c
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
Describe 'Aller-retour réel de chaque réglage' {
    It '<_>' -ForEach $ids {
        $t = Get-Tweak $_
        $snap = Get-Snapshot
        $plan = Get-TweakPlan $t
        if ($plan.Status -ne 'A-faire') { Set-ItResult -Skipped -Because $plan.Status; return }
        $journal = New-Journal 'test'
        Invoke-Tweak $plan $journal | Should -BeTrue
        (Get-TweakPlan $t).Status | Should -Be 'Deja'
        $u = Undo-Journal @(Get-Journals)[0]
        if ($t.Cat -eq 'Applications' -and -not $u) { Set-ItResult -Skipped -Because 'désinstallée ; Windows n''a pas gardé les fichiers (cas annoncé)'; return }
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
    It 'répare un service Windows Update désactivé' {
        $old = Get-ServiceMode 'wuauserv'
        try {
            Set-ServiceMode 'wuauserv' 'disabled'
            @(Get-StackedTweaks) -join ';' | Should -Match 'wuauserv'
            (Invoke-Cli @('-Tool', 'fix-services', '-Yes', '-NoRestorePoint')).Code | Should -Be 0
            Get-ServiceMode 'wuauserv' | Should -Be 'demand'
        } finally { Set-ServiceMode 'wuauserv' $old }
    }
}
Describe 'Ligne de commande et menus (powershell.exe)' {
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
    It '-Only avec plusieurs identifiants' {
        $snap = Get-Snapshot
        $r = Invoke-Cli @('-Only', 'faststart-off,web-search-off', '-Yes', '-NoRestorePoint'); $r.Code | Should -Be 0 -Because $r.Out
        (Get-TweakPlan (Get-Tweak 'web-search-off')).Status | Should -Be 'Deja'
        (Invoke-Cli @('-Undo', '-Yes')).Code | Should -Be 0
        Get-Snapshot | Should -Be $snap
    }
    It 'identifiant inconnu : erreur, code 1' { (Invoke-Cli @('-Only', 'nimporte')).Code | Should -Be 1 }
    It 'menu principal, boîte à outils, sortie' { $r = Invoke-Cli @() "9`n4`n4`n3`n`n0`n0"; $r.Code | Should -Be 0 -Because $r.Out; $r.Out | Should -Match 'outils\)' }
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
Describe 'Boîte à outils' {
    It 'outil <_>' -ForEach $safeTools {
        $r = Invoke-Cli @('-Tool', $_, '-Yes', '-NoRestorePoint')
        Write-Host $r.Out
        if ($r.Code -ne 0 -and $r.Out -match 'est absent de ce Windows') { Set-ItResult -Skipped -Because 'application absente'; return }
        $r.Code | Should -Be 0 -Because $r.Out
    }
}
Describe 'Journal protégé' {
    It 'les utilisateurs simples ne peuvent pas écrire dans le dossier' {
        $null = Initialize-StateRoot
        $acl = Get-Acl $script:StateRoot
        $acl.AreAccessRulesProtected | Should -BeTrue
        $w = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | Where-Object { @('S-1-5-18', 'S-1-5-32-544') -notcontains $_.IdentityReference.Value -and ($_.FileSystemRights -band [Security.AccessControl.FileSystemRights]::Write) })
        $w.Count | Should -Be 0
    }
}
