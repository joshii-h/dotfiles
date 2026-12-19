#Requires -Version 7
<#
.SYNOPSIS
  sysup für Windows – Gegenstück zum Linux-sysup aus den Dotfiles.

.DESCRIPTION
  Aktualisiert alles, was sich ohne Neustart aktualisieren lässt, und schreibt
  am Ende eine Zusammenfassung wie das Linux-sysup (↑ Update, + neu, − entfernt).

  Jobs:
    dotfiles  git pull des Dotfiles-Repos (~\Projects\dotfiles, Forgejo = SSOT)
    winget    alle winget-Pakete (Ausnahmen: ~/.config/sysup/winget-skip.txt)
    windows   Windows Update inkl. Treiber (installiert, startet NIE neu;
              Feature-Upgrades werden übersprungen)
    store     Microsoft-Store-Apps (Store-Updatescan anstossen)
    defender  Defender-Signaturen
    wsl       WSL-Kernel + apt in allen WSL-Distros
    dev       rustup, npm -g, scoop, pip (alle Pythons; Umgebungen mit lokalen
              Builds wie torch+rocm nur melden), cargo install-update, dotnet tools,
              bun, PowerShell-Module des Benutzers
    devadm    Admin-Teil von dev (läuft automatisch mit dev): pip für Pythons
              ausserhalb des Benutzerprofils, systemweite PowerShell-Module, choco
              (startet erst nach winget, damit sich die MSI-Installer nicht
              gegenseitig blockieren)

  Admin-Rechte: dotfiles und dev laufen als Benutzer im aufrufenden Fenster, der
  Rest in einem versteckten erhöhten Helfer. Das Fenster zeigt alle Jobs an. Aus
  einer Admin-Shell gestartet läuft alles direkt erhöht.

  Logs und Zusammenfassungen: %LOCALAPPDATA%\sysup (die letzten 10 Läufe).
  Während des Laufs bricht ein Wächter angekündigte (zeitverzögerte) Neustarts ab.
  Sofortige Neustarts eines Installers kann er nicht abfangen; solche Pakete
  stehen mit "~" in winget-skip.txt und laufen nur mit -Attended.

.EXAMPLE
  sysup                       # alles
  sysup -Only winget,windows  # nur diese Jobs
  sysup -Skip store           # alles ausser Store
  sysup -Attended             # auch Hersteller-Installer, die evtl. sofort neu starten
#>
[CmdletBinding()]
param(
    [string[]]$Only,
    [string[]]$Skip,
    [switch]$Attended,
    # intern: so startet das unerhöhte sysup seinen versteckten Admin-Helfer
    [switch]$Worker,
    [string]$Stamp,
    [int]$ParentPid
)
# "a,b" kommt über pwsh -File als ein String an -> aufteilen und prüfen
$valid = 'dotfiles','winget','windows','store','defender','wsl','dev'
$Only = @($Only | ForEach-Object { $_ -split ',' } | ForEach-Object Trim | Where-Object { $_ })
$Skip = @($Skip | ForEach-Object { $_ -split ',' } | ForEach-Object Trim | Where-Object { $_ })
$bad = @($Only + $Skip | Where-Object { $_ -notin $valid -and -not ($Worker -and $_ -eq 'devadm') })
if ($bad) { Write-Host "Unbekannte Jobs: $($bad -join ', ') (gültig: $($valid -join ', '))" -ForegroundColor Red; exit 2 }

$ErrorActionPreference = 'Continue'
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

$userHome = $env:USERPROFILE   # nicht $PWD: erhöht startet die Shell oft in System32
$cfgDir   = Join-Path $userHome '.config\sysup'
$logDir   = Join-Path $userHome 'AppData\Local\sysup'
if (-not $Stamp) { $Stamp = Get-Date -Format 'yyyyMMdd-HHmmss' }
New-Item -ItemType Directory -Force $logDir, $cfgDir | Out-Null

if ($Worker) { $jobs = @($Only) }
else {
    $jobs = $valid
    if ($Only) { $jobs = $jobs | Where-Object { $_ -in $Only } }
    if ($Skip) { $jobs = $jobs | Where-Object { $_ -notin $Skip } }
    $jobs = @($jobs)
    # dev hat einen Admin-Teil (choco, systemweite Pythons und Module) als eigenen Job
    if ('dev' -in $jobs) { $jobs += 'devadm' }
}

# --- Ausnahmeliste für winget ---------------------------------------------------
# Eine ID pro Zeile, Text nach # = Begründung. "~ID" = nur mit -Attended.
$skipFile = Join-Path $cfgDir 'winget-skip.txt'
if (-not (Test-Path $skipFile)) {
@'
# winget-IDs, die sysup NICHT aktualisiert (eine pro Zeile, Text nach # = Begründung)
# "~ID" = nur mit "sysup -Attended" (Installer kann sofort neu starten)
TeamSpeakSystems.TeamSpeakClient.Beta.6   # winget kennt die installierte Beta-Version falsch (5.0.0) -> würde downgraden
'@ | Set-Content $skipFile -Encoding utf8
}
$skipNotes = @()
try {
    $entries = Get-Content $skipFile -EA Stop | ForEach-Object { ($_ -replace '#.*$','').Trim() } | Where-Object { $_ }
    $wingetSkip = @($entries | Where-Object { $_ -notlike '~*' })
    $attendedOnly = @($entries | Where-Object { $_ -like '~*' } | ForEach-Object { $_.Substring(1).Trim() })
    if (-not $Attended) { $wingetSkip += $attendedOnly }
} catch {
    # ohne Ausnahmeliste lieber gar nicht als z.B. TeamSpeak downgraden
    $skipNotes += "  ✗ winget-skip.txt nicht lesbar ($($_.Exception.Message)) – winget-Job ausgelassen"
    $jobs = @($jobs | Where-Object { $_ -ne 'winget' })
}

# Pakete, die die laufende Shell abschiessen würden: nur aktualisieren, wenn sysup
# nicht selbst daraus läuft (MSIX-Update beendet alle Prozesse des Pakets).
$selfHosted = @()
$exe = (Get-Process -Id $PID).Path
if ($exe -like '*WindowsApps*PowerShell*') { $selfHosted += 'Microsoft.PowerShell' }
if (Get-Process WindowsTerminal -EA SilentlyContinue) { $selfHosted += 'Microsoft.WindowsTerminal' }

# --- Job-Definitionen -----------------------------------------------------------
# Jeder Job läuft als eigener pwsh-Prozess mit Log; Zeilen mit "  " vorne sind
# Berichtszeilen für die Zusammenfassung, der Rest ist Fortschritt.
$jobScripts = @{}

$jobScripts.dotfiles = {
    param($repo)
    if (-not (Test-Path (Join-Path $repo '.git'))) { "  ⊘ kein Dotfiles-Repo unter $repo"; return }
    $old = git -C $repo rev-parse HEAD
    $o = git -C $repo pull --ff-only 2>&1 | Out-String
    $rc = $LASTEXITCODE
    if ($rc -ne 0) { "  ✗ git pull: $(($o.Trim() -split "`r?`n")[0])"; return }
    $new = git -C $repo rev-parse HEAD
    if ($old -eq $new) { "  ✓ Dotfiles aktuell"; return }
    "    ↑ Dotfiles $($old.Substring(0,7)) → $($new.Substring(0,7)) ($(git -C $repo rev-list --count "$old..$new") Commits)"
    git -C $repo log --format='      %s' "$old..$new" -- windows
}

$jobScripts.winget = {
    param($skip, $selfHosted, $snapBefore, $snapAfter)
    # Modul muss zur App-Installer-Version passen, sonst "Failed to create instance"
    try { Update-PSResource Microsoft.WinGet.Client -Scope AllUsers -TrustRepository -EA Stop }
    catch { try { Install-PSResource Microsoft.WinGet.Client -Scope AllUsers -TrustRepository -EA Stop } catch { "… Modul-Update fehlgeschlagen: $_" } }
    Import-Module Microsoft.WinGet.Client -EA Stop
    try { $null = Get-WinGetPackage -Id Microsoft.AppInstaller -EA Stop }
    catch { throw "WinGet-Modul $((Get-Module Microsoft.WinGet.Client).Version) spricht nicht mit winget $(winget --version): $_ (Abhilfe: Repair-WinGetPackageManager -Latest)" }
    # MSIX-Pakete ohne Quelle haben die Version in der ID -> herausnehmen, sonst
    # erscheint jedes Update als "+ neu" und "− entfernt"
    $snap = { Get-WinGetPackage -EA SilentlyContinue | Where-Object Id | ForEach-Object {
        [pscustomobject]@{ Id = ($_.Id -replace '^(MSIX\\[^_]+)_\d+(\.\d+)*_', '$1_'); Name = $_.Name; Version = $_.InstalledVersion } } }
    & $snap | Export-Clixml $snapBefore
    $ups = Get-WinGetPackage | Where-Object { $_.IsUpdateAvailable }
    $total = @($ups | Where-Object { $_.Id -notin $skip -and $_.Id -notin $selfHosted }).Count
    $n = 0
    foreach ($p in $ups) {
        if ($p.Id -in $skip)       { "  ⊘ übersprungen (winget-skip.txt): $($p.Name) $($p.InstalledVersion) -> $($p.AvailableVersions[0])"; continue }
        if ($p.Id -in $selfHosted) { "  ⊘ übersprungen (läuft gerade, sysup würde sich selbst beenden): $($p.Name)"; continue }
        $n++
        "… [$n/$total] $($p.Name) $($p.InstalledVersion) -> $($p.AvailableVersions[0])"
        foreach ($try in 1, 2) {
            $out = winget upgrade --id $p.Id --exact --silent --accept-package-agreements --accept-source-agreements --disable-interactivity 2>&1 | Out-String
            $rc = $LASTEXITCODE
            $out -split "`r?`n" | Where-Object { $_ -match '\S' -and $_ -notmatch '^\s*[-\\|/]\s*$' -and $_ -notmatch '[█▒]' } | Select-Object -Last 4
            # 0x8A150102 = Installer meldet Fehler, meist 1618 (andere Installation läuft) -> einmal wiederholen
            if ($rc -eq -1978334974 -and $try -eq 1) { "… andere Installation läuft, neuer Versuch in 30 s"; Start-Sleep 30; continue }
            break
        }
        # 0x8A15002B = kein passendes Update mehr (z.B. schon von choco/WU erledigt) -> kein Fehler
        if ($rc -ne 0 -and $rc -ne -1978335189) {
            $why = switch ($rc) { -1978335226 { 'Installer fehlgeschlagen' } -1978334974 { 'Installer meldet Fehler/läuft gerade' } default { 'winget-Fehler' } }
            "  ! $($p.Name): $why (Exit-Code 0x$('{0:X8}' -f $rc))"
        }
    }
    & $snap | Export-Clixml $snapAfter
}

$jobScripts.windows = {
    $s = New-Object -ComObject Microsoft.Update.Session
    $s.ClientApplicationID = 'sysup'
    $searcher = $s.CreateUpdateSearcher()
    "… suche Updates (Software + Treiber)"
    try { $r = $searcher.Search("IsInstalled=0 and IsHidden=0") } catch { "  ✗ Suche fehlgeschlagen: $_"; return }
    $todo = New-Object -ComObject Microsoft.Update.UpdateColl
    $pending = 0
    foreach ($u in $r.Updates) {
        # schon installiert, wartet nur auf den Neustart (zählt bis dahin als "nicht installiert")
        if ($u.RebootRequired) { "  ⟳ wartet auf Neustart: $($u.Title)"; $pending++; continue }
        # Feature-Upgrades brauchen mehrere Neustarts und stellen gern die Bootreihenfolge um
        if (@($u.Categories | ForEach-Object Name) -contains 'Upgrades') { "  ⊘ Feature-Upgrade übersprungen (manuell einspielen): $($u.Title)"; continue }
        # Treiber (Type 2) markieren sich oft als "kann Eingabe verlangen", installieren aber still
        if ($u.InstallationBehavior.CanRequestUserInput -and $u.Type -ne 2) { "  ⊘ braucht Eingabe, übersprungen: $($u.Title)"; continue }
        if (-not $u.EulaAccepted) { $u.AcceptEula() }
        [void]$todo.Add($u)
    }
    if ($todo.Count -eq 0) { if (-not $pending) { "  ✓ Windows ist aktuell" }; return }
    # einzeln laden und installieren, damit die Anzeige "[2/5] Titel" zeigen kann
    $d = $s.CreateUpdateDownloader()
    $inst = @()
    for ($n = 0; $n -lt $todo.Count; $n++) {
        $u = $todo.Item($n)
        "… lade [$($n + 1)/$($todo.Count)] $($u.Title)"
        $one = New-Object -ComObject Microsoft.Update.UpdateColl; [void]$one.Add($u)
        try { $d.Updates = $one; [void]$d.Download() } catch { "… Download: $($_.Exception.Message)" }
        if ($u.IsDownloaded) { $inst += $u } else { "  ! Download fehlgeschlagen: $($u.Title)" }
    }
    if ($inst.Count -eq 0) { return }
    $i = $s.CreateUpdateInstaller(); $i.ForceQuiet = $true
    $needReboot = $false
    for ($n = 0; $n -lt $inst.Count; $n++) {
        $t = $inst[$n].Title
        "… installiere [$($n + 1)/$($inst.Count)] $t"
        $one = New-Object -ComObject Microsoft.Update.UpdateColl; [void]$one.Add($inst[$n])
        try {
            $i.Updates = $one
            $res = $i.Install()
            $rc = $res.GetUpdateResult(0).ResultCode   # 2=ok 3=ok mit Fehlern 4=Fehler 5=abgebrochen
            if ($res.RebootRequired) { $needReboot = $true }
        } catch { $rc = "Fehler: $($_.Exception.Message)" }
        switch ($rc) { 2 { "    ↑ $t" } 3 { "    ↑ $t (mit Fehlern)" } default { "  ✗ $t (Ergebnis $rc)" } }
    }
    if ($needReboot) { "  ⟳ Neustart nötig, um die Windows-Updates abzuschliessen (sysup startet nie selbst neu)" }
}

$jobScripts.store = {
    "… stosse Store-Updatescan an"
    try {
        $c = Get-CimInstance -Namespace root\cimv2\mdm\dmmap -ClassName MDM_EnterpriseModernAppManagement_AppManagement01 -EA Stop
        $r = Invoke-CimMethod -InputObject $c -MethodName UpdateScanMethod -EA Stop
        "  ✓ Store-Updates angestossen (laufen im Hintergrund weiter, Ergebnis $($r.ReturnValue))"
    } catch { "  ✗ Store-Scan fehlgeschlagen: $($_.Exception.Message)" }
}

$jobScripts.defender = {
    $before = (Get-MpComputerStatus).AntivirusSignatureVersion
    # schlägt gern fehl, wenn Windows gerade selbst aktualisiert -> einmal wiederholen
    try { Update-MpSignature -EA Stop }
    catch {
        "… $($_.Exception.Message) – neuer Versuch in 15 s"; Start-Sleep 15
        try { Update-MpSignature -EA Stop } catch { "  ✗ $($_.Exception.Message)"; return }
    }
    $after = (Get-MpComputerStatus).AntivirusSignatureVersion
    if ($before -ne $after) { "    ↑ Defender-Signaturen  $before → $after" } else { "  ✓ Defender-Signaturen aktuell ($after)" }
}

$jobScripts.wsl = {
    # WSL_UTF8=1: wsl.exe gibt UTF-8 statt UTF-16 aus
    "… wsl --update"
    $o = wsl.exe --update 2>&1 | Out-String
    $o.Trim() -split "`r?`n" | Where-Object { $_ } | Select-Object -Last 3 | ForEach-Object { "  $_" }
    $distros = (wsl.exe -l -q 2>&1 | Out-String) -split "`r?`n" | ForEach-Object Trim | Where-Object { $_ -and $_ -notlike 'docker-desktop*' }
    foreach ($d in $distros) {
        "… apt in $d"
        $o = wsl.exe -d $d -u root -- sh -c 'command -v apt-get >/dev/null || { echo "kein apt"; exit 0; }; export DEBIAN_FRONTEND=noninteractive; apt-get update -qq && apt-get -y -qq -o Dpkg::Options::=--force-confold full-upgrade | grep -E "^(Setting up|Inst|E:)" ; apt-get -y -qq autoremove >/dev/null' 2>&1
        $set = @($o | Where-Object { $_ -like 'Setting up*' })
        $err = @($o | Where-Object { $_ -like 'E:*' })
        if ($set.Count) { "    ↑ $d`: $($set.Count) Pakete aktualisiert" } else { "  ✓ $d aktuell" }
        $err | ForEach-Object { "  ! $d`: $_" }
    }
}

# dev und devadm teilen sich den Block: $adminPart = $false ist der Benutzer-Teil,
# $true der Teil, der Admin-Rechte braucht.
$jobScripts.dev = {
    param($adminPart)
    if (-not $adminPart -and (Get-Command rustup -EA SilentlyContinue)) {
        "… rustup update"
        $o = rustup update 2>&1 | Out-String
        ($o -split "`r?`n") | Where-Object { $_ -match 'updated -|installed -' } | ForEach-Object { "    ↑ rustup: $($_.Trim())" }
        if ($o -match 'unchanged') { "  ✓ Rust-Toolchains aktuell" }
    }
    if (-not $adminPart -and (Get-Command npm -EA SilentlyContinue)) {
        "… npm -g update"
        $out = (npm outdated -g --json 2>$null | Out-String)
        $old = if ($out.Trim()) { $out | ConvertFrom-Json } else { $null }
        if ($old -and $old.PSObject.Properties.Count) {
            npm update -g 2>&1 | Select-Object -Last 3
            foreach ($p in $old.PSObject.Properties) { "    ↑ npm: $($p.Name)  $($p.Value.current) → $($p.Value.latest)" }
        } else { "  ✓ npm-Globalpakete aktuell" }
    }
    if (-not $adminPart -and (Get-Command scoop -EA SilentlyContinue)) {
        "… scoop update"
        # scoop schreibt per Write-Host -> *>&1, sonst landet nichts in $o
        scoop update *>&1 | Out-Null
        $o = scoop update '*' *>&1 | Out-String
        ($o -split "`r?`n") | Where-Object { $_ -match "^Updating '|was updated from" } | ForEach-Object { "    ↑ scoop: $($_.Trim())" }
        if ($o -match 'Latest versions for all apps are installed') { "  ✓ Scoop-Apps aktuell" }
    }
    if (Get-Command py -EA SilentlyContinue) {
        # alle Pythons, die der Launcher kennt. Lokale Builds (Version mit "+", z.B. torch+rocm)
        # werden per Constraint festgehalten, der Rest wird aktualisiert. Pakete, die beim Upgrade
        # eine Abhängigkeit brechen, werden zurückgesetzt und 14 Tage gesperrt (holds-Datei),
        # damit nicht jeder Lauf dasselbe hoch- und wieder runterzieht.
        $norm = { param($n) ($n -replace '[-_.]+', '-').ToLowerInvariant() }
        $freeze = { param($exe) $h = @{}; & $exe -m pip list --format=freeze --disable-pip-version-check 2>$null | ForEach-Object { if ($_ -match '^([^=\s]+)==(.+)$') { $h[(& $norm $Matches[1])] = $Matches[2] } }; $h }
        # Pythons im Benutzerprofil gehören zum Benutzer-Teil, alle anderen (z.B. C:\Python313) zum Admin-Teil
        $pys = py -0p 2>$null | ForEach-Object { if ($_ -match '-V:(\S+)\s+\*?\s*(\S.*)$') { [pscustomobject]@{ V = $Matches[1]; Exe = $Matches[2].Trim() } } } |
            Where-Object { ($_.Exe -like "$env:USERPROFILE\*") -ne [bool]$adminPart }
        foreach ($p in $pys) {
            "… pip (Python $($p.V))"
            $holdDir = Join-Path $env:LOCALAPPDATA 'sysup'; New-Item -ItemType Directory -Force $holdDir | Out-Null
            $holdFile = Join-Path $holdDir "pip-holds-$($p.V).txt"
            $holds = @{}
            if (Test-Path $holdFile) {
                Get-Content $holdFile | ForEach-Object { if ($_ -match '^(\S+)==(\S+)\s+(\d{4}-\d{2}-\d{2})$' -and ([datetime]$Matches[3]) -gt (Get-Date).AddDays(-14)) { $holds[$Matches[1]] = @($Matches[2], $Matches[3]) } }
            }
            $json = & $p.Exe -m pip list --outdated --format=json --disable-pip-version-check 2>$null | Out-String
            $old = @(if ($json.Trim()) { $json | ConvertFrom-Json })
            $before = & $freeze $p.Exe
            $localPins = @($before.Keys | Where-Object { $before[$_] -match '\+' } | Sort-Object | ForEach-Object { "$_==$($before[$_])" })
            $local = @($localPins | ForEach-Object { ($_ -split '==')[0] })
            if ($local.Count) { "  ⊘ pip $($p.V): festgehalten (lokale Builds): $($local -join ', ')" }
            if ($holds.Count) { "  ⊘ pip $($p.V): gesperrt nach Konflikt: $(($holds.Keys | Sort-Object) -join ', ')" }
            $todo = @($old | Where-Object { $n = & $norm $_.name; $local -notcontains $n -and -not $holds.ContainsKey($n) })
            if (-not $todo.Count) { if (-not $old.Count) { "  ✓ pip $($p.V): aktuell" }; continue }
            $cons = Join-Path $env:TEMP "sysup-pip-constraints-$($p.V).txt"
            Set-Content -Encoding ascii -Path $cons -Value (@($localPins) + @($holds.Keys | ForEach-Object { "$_==$($holds[$_][0])" }))
            $pipArgs = @('-m', 'pip', 'install', '-U', '--disable-pip-version-check', '-q', '-c', $cons)
            $o = & $p.Exe @pipArgs @($todo.name) 2>&1 | Out-String
            if ($LASTEXITCODE -ne 0) {
                # Sammel-Upgrade scheitert schon an einem Konflikt: einzeln nachziehen
                "  ! pip $($p.V): Sammel-Upgrade fehlgeschlagen ($(($o.Trim() -split "`r?`n")[-1])), versuche einzeln"
                foreach ($q in $todo) {
                    $o = & $p.Exe @pipArgs $q.name 2>&1 | Out-String
                    if ($LASTEXITCODE -ne 0) { "  ✗ pip $($p.V): $($q.name): $(($o.Trim() -split "`r?`n")[-1])" }
                }
            }
            # pip check: "A 1.0 has requirement Y<2, but you have Y 2.1" -> das geänderte Paket zurücksetzen
            # (A, falls A neu ist und Y unverändert; sonst Y). Bis zu 3 Durchgänge.
            $rolled = @{}
            for ($i = 0; $i -lt 3; $i++) {
                $after = & $freeze $p.Exe
                $chk = @(& $p.Exe -m pip check --disable-pip-version-check 2>&1)
                if ($LASTEXITCODE -eq 0) { break }
                $targets = @($chk | ForEach-Object {
                    if ("$_" -match '^(\S+) \S+ has requirement .*but you have (\S+) ') {
                        $a = & $norm $Matches[1]; $y = & $norm $Matches[2]
                        if ($before[$y] -and $before[$y] -ne $after[$y]) { $y }
                        elseif ($before[$a] -and $before[$a] -ne $after[$a]) { $a }
                    } elseif ("$_" -match '^(\S+) \S+ requires (\S+), which is not installed') {
                        $a = & $norm $Matches[1]; if ($before[$a] -and $before[$a] -ne $after[$a]) { $a }
                    }
                } | Where-Object { $_ -and -not $rolled.ContainsKey($_) } | Sort-Object -Unique)
                if (-not $targets.Count) { break }
                foreach ($t in $targets) {
                    $o = & $p.Exe -m pip install --disable-pip-version-check -q -c $cons "$t==$($before[$t])" 2>&1 | Out-String
                    if ($LASTEXITCODE -eq 0) { $rolled[$t] = $before[$t] }
                    else { "  ✗ pip $($p.V): Zurücksetzen von $t fehlgeschlagen: $(($o.Trim() -split "`r?`n")[-1])"; $rolled[$t] = $null }
                }
            }
            $after = & $freeze $p.Exe
            foreach ($t in $rolled.Keys) { if ($rolled[$t]) { $holds[$t] = @($rolled[$t], (Get-Date -Format 'yyyy-MM-dd')) } }
            Set-Content -Encoding ascii -Path $holdFile -Value @($holds.Keys | Sort-Object | ForEach-Object { "$_==$($holds[$_][0]) $($holds[$_][1])" })
            foreach ($q in $todo) {
                $n = & $norm $q.name
                if ($rolled[$n]) { "  ↩ pip $($p.V): $($q.name) bleibt auf $($before[$n]) (Konflikt, 14 Tage gesperrt)" }
                elseif ($after[$n] -and $after[$n] -ne $before[$n]) { "    ↑ pip $($p.V): $($q.name)  $($before[$n]) → $($after[$n])" }
                else { "  ⊘ pip $($p.V): $($q.name) nicht aktualisiert (Abhängigkeiten oder Fehler)" }
            }
            foreach ($t in @($rolled.Keys | Where-Object { $rolled[$_] })) { if (-not ($todo | Where-Object { (& $norm $_.name) -eq $t })) { "  ↩ pip $($p.V): $t zurück auf $($before[$t]) (Konflikt, 14 Tage gesperrt)" } }
            $chk = @(& $p.Exe -m pip check --disable-pip-version-check 2>&1)
            if ($LASTEXITCODE -ne 0) { $chk | ForEach-Object { "  ! pip $($p.V): $_" } }
        }
    }
    if (-not $adminPart -and (Get-Command cargo-install-update -EA SilentlyContinue)) {
        # Nur prüfen (-l), installiert wird per cargo-binstall: fertige Release-Programme.
        # Lokal kompilierte .exe blockiert Smart App Control (os error 4551).
        "… cargo install-update -l"
        # -g: auch git-Crates prüfen; die gibt es nicht als Release, also nur melden
        $o = cargo install-update -l -g 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            "  ✗ cargo: $(($o.Trim() -split "`r?`n")[-1])"
            if ($o -match '4551|Application Control') { "    → Smart App Control blockiert cargo-update; neu installieren mit: cargo binstall -y --force cargo-update" }
        } else {
            $rows = @(($o -split "`r?`n") | Where-Object { $_ -match '\sYes\s*$' })
            $need = @($rows | Where-Object { $_ -match '^(\S+)\s+v\S+\s+v\S+\s+Yes' } | ForEach-Object { ($_ -split '\s+')[0] })
            $gitNeed = @($rows | Where-Object { $_ -notmatch '^(\S+)\s+v\S+\s+v\S+\s+Yes' } | ForEach-Object { ($_.Trim() -split '\s+')[0] })
            foreach ($g in $gitNeed) { "  ! cargo: $g (git) hat ein Update; kein Release vorhanden, lokal bauen würde Smart App Control blockieren" }
            if (-not $need.Count) { if (-not $gitNeed.Count) { "  ✓ cargo-Programme aktuell" } }
            elseif (Get-Command cargo-binstall -EA SilentlyContinue) {
                # kein Kompilieren als Fallback: lokal gebaute .exe würde Smart App Control blockieren
                foreach ($c in $need) {
                    $o = cargo binstall -y --disable-strategies compile $c 2>&1 | Out-String
                    if ($LASTEXITCODE -ne 0) { "  ✗ cargo binstall $($c): kein fertiges Release ($(($o.Trim() -split "`r?`n")[-1]))" }
                    else { "    ↑ cargo: $c" }
                }
            } else { "  ! cargo: Updates verfügbar ($($need -join ', ')), aber cargo-binstall fehlt" }
        }
    }
    if (-not $adminPart -and (Get-Command dotnet -EA SilentlyContinue)) {
        $tools = @(dotnet tool list -g 2>$null | Select-Object -Skip 2 | Where-Object { $_.Trim() })
        if ($tools.Count) {
            "… dotnet tool update"
            $o = dotnet tool update -g --all 2>&1 | Out-String
            ($o -split "`r?`n") | Where-Object { $_ -match 'was successfully updated' } | ForEach-Object { "    ↑ dotnet: $($_.Trim())" }
            if ($o -notmatch 'was successfully updated') { "  ✓ .NET-Tools aktuell" }
        }
    }
    if (-not $adminPart -and (Get-Command bun -EA SilentlyContinue)) {
        "… bun upgrade"
        $o = bun upgrade 2>&1 | Out-String
        if ($o -match 'Upgraded') { "    ↑ bun: $((($o.Trim() -split "`r?`n") | Where-Object { $_ -match 'Upgraded' } | Select-Object -First 1).Trim())" } else { "  ✓ bun aktuell" }
        bun update -g 2>&1 | Select-Object -Last 3
    }
    if (Get-Command Update-PSResource -EA SilentlyContinue) {
        "… PowerShell-Module"
        foreach ($scope in $(if ($adminPart) { 'AllUsers' } else { 'CurrentUser' })) {
            foreach ($m in @(Get-InstalledPSResource -Scope $scope -EA SilentlyContinue | Group-Object Name)) {
                $cur = ($m.Group | Sort-Object Version -Descending | Select-Object -First 1).Version
                $latest = (Find-PSResource $m.Name -EA SilentlyContinue).Version
                if ($latest -and $latest -gt $cur) {
                    try { Update-PSResource $m.Name -Scope $scope -TrustRepository -EA Stop; "    ↑ Modul: $($m.Name)  $cur → $latest" }
                    catch { "  ! Modul $($m.Name): $($_.Exception.Message)" }
                }
            }
        }
    }
    if ($adminPart -and (Get-Command choco -EA SilentlyContinue)) {
        "… choco upgrade all"
        $o = choco upgrade all -y --no-progress 2>&1 | Out-String
        ($o -split "`r?`n") | Where-Object { $_ -match 'upgraded \d+/\d+|^ - ' -and $_ -notmatch 'pending system reboot' } | ForEach-Object { "  $($_.Trim())" }
    }
}

# --- Jobs starten ---------------------------------------------------------------
$snapB = Join-Path $logDir "winget-before-$stamp.xml"
$snapA = Join-Path $logDir "winget-after-$stamp.xml"
$start = Get-Date

# Desktop sauber halten: Verknüpfungen, die Installer während des Laufs neu anlegen,
# kommen am Ende wieder weg. Was vorher da war, bleibt.
$desktops = @([Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('CommonDesktopDirectory')) | Where-Object { $_ }
function Get-DesktopLinks { Get-ChildItem $desktops -Filter *.lnk -File -EA SilentlyContinue | ForEach-Object FullName }
$linksBefore = @(Get-DesktopLinks)
$deskFile = Join-Path $logDir "desktop-$Stamp.log"   # was der Admin-Helfer entfernt hat
function Remove-NewDesktopLinks {
    foreach ($l in @(Get-DesktopLinks | Where-Object { $_ -notin $linksBefore })) {
        try { Remove-Item -LiteralPath $l -Force -EA Stop; Split-Path $l -Leaf } catch {}
    }
}

# Ohne Admin-Rechte gestartet: die Jobs, die sie brauchen, übernimmt ein versteckter
# erhöhter Helfer (-Worker); dieses Fenster führt den Rest selbst aus und zeigt alles an.
# Beide Seiten sprechen nur über die Logdateien miteinander.
$adminJobs = 'winget','windows','store','defender','wsl','devadm'
$remote = @(if (-not $isAdmin -and -not $Worker) { $jobs | Where-Object { $_ -in $adminJobs } })
$local  = @($jobs | Where-Object { $_ -notin $remote })
$logOf  = @{}; foreach ($j in $jobs) { $logOf[$j] = Join-Path $logDir "$j-$Stamp.log" }
$stopFile = Join-Path $logDir "stop-$Stamp"
$running = @{}   # lokale Jobs
$helper = $null
$jobScripts.devadm = $jobScripts.dev

# Übliche Dauer je Job = Median der letzten 10 regulär beendeten Läufe (dauer.csv: Job;Sekunden;Lauf)
$histFile = Join-Path $logDir 'dauer.csv'
$hist = @(if (Test-Path $histFile) { Import-Csv $histFile -Delimiter ';' -Header Job, Secs, Stamp })
$usual = @{}
foreach ($g in ($hist | Group-Object Job)) {
    $v = @($g.Group | Select-Object -Last 10 | ForEach-Object { [double]$_.Secs } | Sort-Object)
    $usual[$g.Name] = $v[[int][Math]::Floor(($v.Count - 1) / 2)]
}

# 42 s / 10 min 03 s / 1 h 05 min
function Format-Dauer([timespan]$t) {
    if ($t.TotalHours -ge 1)       { '{0} h {1:00} min' -f [int][Math]::Floor($t.TotalHours), $t.Minutes }
    elseif ($t.TotalMinutes -ge 1) { '{0} min {1:00} s' -f $t.Minutes, $t.Seconds }
    else                           { '{0} s' -f [Math]::Max(0, $t.Seconds) }
}

function Start-SysupJob($j) {
    $log = $logOf[$j]
    # Die Logdatei markiert den Start (Erstellzeit) – auch für das Fenster, das nur zuschaut
    New-Item -ItemType File -Force $log | Out-Null
    $args_ = switch ($j) {
        'winget'   { ,@($wingetSkip, $selfHosted, $snapB, $snapA) }
        'dotfiles' { ,@(,(Join-Path $userHome 'Projects\dotfiles')) }
        'dev'      { ,@(,$false) }
        'devadm'   { ,@(,$true) }
        default    { ,@() }
    }
    $script:running[$j] = Start-Job -Name "sysup-$j" -ScriptBlock {
        param($sb, $a, $log)
        # Jobs erben sonst Codepage 850 -> git/winget-Umlaute und ↑ kämen kaputt an
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
        $env:WSL_UTF8 = '1'
        $sb = [scriptblock]::Create($sb)
        try { & $sb @a *>&1 | ForEach-Object { "$_" } | Tee-Object -FilePath $log -Append | Out-Null; "__SYSUP_RC=0" | Add-Content $log }
        catch { "  ✗ Abbruch: $_" | Add-Content $log; "__SYSUP_RC=1" | Add-Content $log }
    } -ArgumentList $jobScripts[$j].ToString(), $args_, $log
}

function Test-WorkerAlive {
    if (-not $helper) { return $false }
    try { -not $helper.HasExited } catch { -not $helper.WaitForExit(0) }
}

# Zustand eines Jobs aus seiner Logdatei: wartet (noch kein Log), läuft, fertig
function Get-SysupState($j) {
    $log = $logOf[$j]
    $alive = if ($j -in $remote) { Test-WorkerAlive } else { -not $running.ContainsKey($j) -or $running[$j].State -eq 'Running' }
    if (-not (Test-Path $log)) { return @{ State = $(if ($alive) { 'wartet' } else { 'fertig' }) } }
    $f = Get-Item $log
    $last = "$(Get-Content $log -Tail 1 -EA SilentlyContinue)".Trim()
    if ($last -like '__SYSUP_RC=*' -or -not $alive) { return @{ State = 'fertig'; Begin = $f.CreationTime; End = $f.LastWriteTime } }
    @{ State = 'läuft'; Begin = $f.CreationTime; Last = $last }
}

# devadm (choco) erst nach winget: parallele MSI-Installer scheitern mit 1618
$deferred = if ('devadm' -in $local -and 'winget' -in $local) { 'devadm' } else { $null }

try {
    # Neustart-Wächter: bricht angekündigte Shutdowns während des Laufs ab
    if ($isAdmin) { Start-Job -Name 'sysup-guard' { while ($true) { shutdown.exe /a 2>$null | Out-Null; Start-Sleep 3 } } | Out-Null }

    if ($remote) {
        $a = @('-NoProfile', '-File', "`"$PSCommandPath`"", '-Worker', '-Stamp', $Stamp, '-ParentPid', $PID, '-Only', ($remote -join ','))
        if ($Attended) { $a += '-Attended' }
        try { $helper = Start-Process (Get-Process -Id $PID).Path -Verb RunAs -WindowStyle Hidden -ArgumentList $a -PassThru -EA Stop }
        catch { $skipNotes += "  ✗ Admin-Teil nicht gestartet ($($_.Exception.Message)) – ausgelassen: $($remote -join ', ')" }
    }
    foreach ($j in $local) { if ($j -ne $deferred) { Start-SysupJob $j } }

    # Fortschritt: ein Balken je Job mit dessen letzter Logzeile
    while ($true) {
        $states = @{}; foreach ($j in $jobs) { $states[$j] = Get-SysupState $j }
        if ($deferred -and $states.winget.State -eq 'fertig') { Start-SysupJob $deferred; $deferred = $null; continue }
        if (-not ($states.Values | Where-Object { $_.State -ne 'fertig' })) { break }
        if ($Worker) {
            # Helfer: keine Anzeige; aufhören, wenn das Hauptfenster abbricht oder verschwindet
            if ((Test-Path $stopFile) -or ($ParentPid -and -not (Get-Process -Id $ParentPid -EA SilentlyContinue))) { break }
            Start-Sleep 1
            continue
        }
        for ($i = 0; $i -lt $jobs.Count; $i++) {
            $j = $jobs[$i]; $s = $states[$j]
            $txt = switch ($s.State) {
                'wartet' { if ($j -eq 'devadm' -and 'winget' -in $jobs) { 'wartet auf winget' } else { 'startet …' } }
                'fertig' { if ($s.Begin) { "fertig ($(Format-Dauer ($s.End - $s.Begin)))" } else { 'nicht gelaufen' } }
                default {
                    # Laufzeit je Job, nicht seit sysup-Start
                    $el = (Get-Date) - $s.Begin
                    # Prognose: Median der letzten Läufe minus bisherige Laufzeit (grobe Schätzung)
                    $rest = if ($usual[$j]) {
                        $r = $usual[$j] - $el.TotalSeconds
                        if ($r -ge 1) { ", noch ca. $(Format-Dauer ([timespan]::FromSeconds($r)))" } else { ', länger als üblich' }
                    }
                    $st = "läuft ($(Format-Dauer $el)$rest)"
                    # die kompakte Fortschrittsanzeige von pwsh 7 zeigt nur Activity + Status -> letzte Logzeile anhängen
                    if ($s.Last) { "$st – $($s.Last -replace '^[…\s]+','')" } else { $st }
                }
            }
            Write-Progress -Id ($i + 1) -Activity $j.PadRight(8) -Status $txt.Substring(0, [Math]::Min(110, $txt.Length))
        }
        Start-Sleep 2
    }
} finally {
    # auch bei Ctrl+C: Wächter, laufende Jobs und den Helfer nicht als Leichen zurücklassen
    if (-not $Worker) { for ($i = 0; $i -lt $jobs.Count; $i++) { Write-Progress -Id ($i + 1) -Activity $jobs[$i] -Completed } }
    if (Test-WorkerAlive) { New-Item -ItemType File -Force $stopFile | Out-Null }
    Get-Job -Name 'sysup-*' | Where-Object State -eq 'Running' | Stop-Job
    Get-Job -Name 'sysup-guard' -EA SilentlyContinue | Remove-Job -Force
}
if ($Worker) {
    Get-Job -Name 'sysup-*' | Remove-Job -Force
    $gone = @(Remove-NewDesktopLinks)
    if ($gone) { $gone | Set-Content $deskFile -Encoding utf8 }
    exit 0
}
# der Helfer räumt den Desktop noch auf (der öffentliche braucht Admin-Rechte)
if ($helper) { try { [void]$helper.WaitForExit(15000) } catch {} }

# --- Zusammenfassung ------------------------------------------------------------
$summary = New-Object System.Collections.Generic.List[string]
$skipNotes | ForEach-Object { $summary.Add($_) }
foreach ($j in $jobs) {
    $summary.Add("--- $j ---")
    $log = $logOf[$j]
    $s = Get-SysupState $j
    $content = if (Test-Path $log) { Get-Content $log } else { @() }
    if ($j -eq 'winget' -and (Test-Path $snapB) -and (Test-Path $snapA)) {
        $b = @{}; Import-Clixml $snapB | ForEach-Object { $b[$_.Id] = $_ }
        $a = @{}; Import-Clixml $snapA | ForEach-Object { $a[$_.Id] = $_ }
        $up = foreach ($k in $a.Keys) { if ($b.ContainsKey($k) -and $b[$k].Version -ne $a[$k].Version) { '    ↑ {0,-45} {1} → {2}' -f $a[$k].Name, $b[$k].Version, $a[$k].Version } }
        $new = foreach ($k in $a.Keys) { if (-not $b.ContainsKey($k)) { '    + {0,-45} {1}' -f $a[$k].Name, $a[$k].Version } }
        $gone = foreach ($k in $b.Keys) { if (-not $a.ContainsKey($k)) { '    − {0,-45} {1}' -f $b[$k].Name, $b[$k].Version } }
        $hdr = @(); if ($up) { $hdr += "↑ $(@($up).Count) Updates" }; if ($new) { $hdr += "+ $(@($new).Count) neu" }; if ($gone) { $hdr += "− $(@($gone).Count) entfernt" }
        $summary.Add('  ' + $(if ($hdr) { $hdr -join '  ' } else { 'keine Paketänderungen' }))
        @($up) + @($new) + @($gone) | Where-Object { $_ } | Sort-Object | ForEach-Object { $summary.Add($_) }
        $content | Where-Object { $_ -match '^  [!⊘✗]' } | ForEach-Object { $summary.Add($_) }
    } else {
        $content | Where-Object { $_ -match '^  ' } | ForEach-Object { $summary.Add($_) }
    }
    if (-not ($content -match '^__SYSUP_RC=')) { $summary.Add('  ✗ nicht regulär beendet') }
    elseif (($content -match '^__SYSUP_RC=0') -and $s.Begin) {
        # nur reguläre Läufe zählen für die Prognose
        $hist += [pscustomobject]@{ Job = $j; Secs = [int]($s.End - $s.Begin).TotalSeconds; Stamp = $stamp }
    }
    $summary.Add("  volles Log: $log")
    $summary.Add('')
}
$reboot = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') -or
          (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending')
$gone = @(if (Test-Path $deskFile) { Get-Content $deskFile }) + @(Remove-NewDesktopLinks)
if ($gone) { $summary.Add("⊘ Neue Desktop-Verknüpfungen entfernt: $(($gone | Sort-Object -Unique) -join ', ')") }
if ($reboot) { $summary.Add('⟳ Neustart ausstehend – bald bewusst neu starten und Windows im Bootmenü wählen (sysup startet nie selbst neu)') }
$summary.Add("✓ Done in $(Format-Dauer ((Get-Date) - $start))")

$hist | Group-Object Job | ForEach-Object { $_.Group | Select-Object -Last 10 } |
    ForEach-Object { "$($_.Job);$($_.Secs);$($_.Stamp)" } | Set-Content $histFile -Encoding utf8

$sumFile = Join-Path $logDir "summary-$stamp.txt"
$summary | Set-Content $sumFile -Encoding utf8
foreach ($l in $summary) {
    $c = switch -Regex ($l) {
        '^---'        { 'White'; break }
        'volles Log'  { 'DarkGray'; break }
        '✗'           { 'Red'; break }
        '^\s*↑'       { 'Cyan'; break }
        '^\s*\+'      { 'Green'; break }
        '^\s*−'       { 'Red'; break }
        '!|⊘|⟳'       { 'Yellow'; break }
        '↑'           { 'Cyan'; break }
        default       { 'Gray' }
    }
    Write-Host $l -ForegroundColor $c
}
Write-Host "(Zusammenfassung: $sumFile)" -ForegroundColor DarkGray
Get-Job -Name 'sysup-*' | Remove-Job -Force

# Aufräumen: je Art die letzten 10 Läufe behalten
Get-ChildItem $logDir -File | Group-Object { $_.Name -replace '-\d{8}-\d{6}.*$','' } | ForEach-Object {
    $_.Group | Sort-Object LastWriteTime -Descending | Select-Object -Skip 10 | Remove-Item -Force
}
