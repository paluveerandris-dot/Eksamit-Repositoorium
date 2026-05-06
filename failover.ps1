# -----------------------------
# KONFIGURATSIOONI BLOKK
# -----------------------------
# Siin on kõik peamised seadistused, mida saab muuta ilma skripti loogikat puutumata.

# Primaarne VM, mida jälgitakse.
$PrimaryVM = "Zabbix-Primary"
# Standby VM, mida kasutatakse failoveri korral.
$StandbyVM = "Zabbix-Standby"
# Primaarse VM võrgu-IP, mida pingitakse kättesaadavuse kontrolliks.
$PrimaryIP = "192.168.0.20"
# Logifaili asukoht. Kõik sündmused kirjutatakse siia.
$LogFile = if ($PSScriptRoot) { Join-Path -Path $PSScriptRoot -ChildPath "failover.log" } else { "C:\HyperV\Scripts\failover.log" }
# Kaust, kuhu Hyper-V exportid salvestatakse.
$ExportPath = "E:\loputoo\export"
# Uue standby nimi, mis luuakse exporti pealt pärast failoverit.
$NewStandbyVM = "Zabbix-Standby-New"
# Hyper-V VM konfiguratsioonifailide sihtkaust importimisel.
$VmStorePath = "E:\HyperV\VMs"
# Hyper-V virtuaalketaste (VHD/VHDX) sihtkaust importimisel.
$VhdStorePath = "E:\HyperV\VHDs"
# Virtuaalne switch, millega imporditud VM võrku ühendatakse.
$SwitchName = "Default Switch"
# Mitu kordust tehakse enne kui host/VM loetakse "mitte kättesaadavaks".
$UnreachableThreshold = 2
# Viivitus korduskatsete vahel sekundites.
$RetryDelaySeconds = 3

# Kas automaatne export on lubatud.
$AutoExportEnabled = $true
# Millisest VM-ist automaatne export tehakse (vaikimisi primaarne VM).
$ExportSourceVM = $PrimaryVM
# Auto-export intervall minutites (360 = 6 tundi).
$ExportIntervalMinutes = 360
# Mitu viimast exporti hoida alles (vanemad kustutatakse).
$ExportKeepCount = 3
# Markerfail, kuhu salvestatakse viimase õnnestunud exporti timestamp.
$LastExportMarkerFile = Join-Path -Path $ExportPath -ChildPath "last-export.txt"

function Write-Log {
    param([string]$Message)
    # Ühtne logimise helper:
    # - lisab automaatselt ajatembli
    # - hoiab logisõnumid ühes formaadis
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    Add-Content -Path $LogFile -Value "$timestamp - $Message"
}

function Invoke-ScheduledExport {
    param(
        [string]$VmName,
        [string]$BaseExportPath,
        [int]$IntervalMinutes,
        [int]$KeepCount,
        [string]$MarkerFile
    )

    try {
        # 1) Veendu, et exporti baaskaust eksisteerib.
        if (-not (Test-Path -Path $BaseExportPath)) {
            New-Item -Path $BaseExportPath -ItemType Directory -Force | Out-Null
            Write-Log "Created export base path: $BaseExportPath"
        }

        # 2) Loe viimane exportiaeg markerfailist.
        #    Kui faili ei ole, tähendab see et export pole varem jooksnud.
        $lastExportTime = $null
        if (Test-Path -Path $MarkerFile) {
            $rawTimestamp = (Get-Content -Path $MarkerFile -ErrorAction SilentlyContinue | Select-Object -First 1)
            if ($rawTimestamp) {
                # TryParse vajab [ref] jaoks olemasolevat DateTime muutujat; $null viit ei sobi.
                $parsedExportTime = [DateTime]::MinValue
                if ([DateTime]::TryParse($rawTimestamp.Trim(), [ref]$parsedExportTime)) {
                    $lastExportTime = $parsedExportTime
                }
            }
        }

        # 3) Kui viimane exportiaeg on olemas, kontrolli kas intervall on täis.
        #    Kui intervall ei ole täis, jätame exporti vahele.
        if ($lastExportTime) {
            $minutesSinceExport = ((Get-Date) - $lastExportTime).TotalMinutes
            if ($minutesSinceExport -lt $IntervalMinutes) {
                Write-Log "Auto-export skipped. Next export in $([math]::Ceiling($IntervalMinutes - $minutesSinceExport)) minute(s)."
                return
            }
        }

        # 4) Koosta jooksu-spetsiifiline exportikaust (VMName + timestamp).
        #    Nii jääb iga export eraldi kataloogi.
        $timestampSuffix = Get-Date -Format "yyyyMMdd-HHmmss"
        $exportRunPath = Join-Path -Path $BaseExportPath -ChildPath "$VmName-$timestampSuffix"
        New-Item -Path $exportRunPath -ItemType Directory -Force | Out-Null

        # 5) Käivita Hyper-V export.
        Write-Log "Starting auto-export for VM '$VmName' to '$exportRunPath'."
        Export-VM -Name $VmName -Path $exportRunPath -ErrorAction Stop

        # 6) Salvesta markerisse "viimane edukas exporti aeg".
        #    Seda kasutatakse järgmistes käivitustes intervalli arvutamiseks.
        Set-Content -Path $MarkerFile -Value ((Get-Date).ToString("o")) -Encoding UTF8
        Write-Log "Auto-export completed for VM '$VmName'."

        # 7) Housekeeping: hoia ainult N viimast exporti.
        #    Vanemad kustutatakse, et ketas täis ei saaks.
        if ($KeepCount -gt 0) {
            $oldExports = Get-ChildItem -Path $BaseExportPath -Directory -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -like "$VmName-*" } |
                Sort-Object LastWriteTime -Descending |
                Select-Object -Skip $KeepCount

            foreach ($oldExport in $oldExports) {
                Remove-Item -Path $oldExport.FullName -Recurse -Force -ErrorAction SilentlyContinue
                Write-Log "Removed old export folder: $($oldExport.FullName)"
            }
        }
    }
    catch {
        # Kui export ebaõnnestub, logime vea ja skript jätkab.
        # See on oluline, et failoveri põhiloogika ei jääks seisma ainult exporti vea tõttu.
        Write-Log "Auto-export failed for VM '$VmName'. Error: $($_.Exception.Message)"
    }
}

function Test-HostReachable {
    param(
        [string]$ComputerName,
        [int]$Attempts,
        [int]$DelaySeconds
    )

    # Proovime hosti saavutada mitu korda, et vältida valehäireid
    # lühikese võrgu "blipi" tõttu.
    for ($i = 1; $i -le $Attempts; $i++) {
        if (Test-Connection -ComputerName $ComputerName -Count 2 -Quiet) {
            return $true
        }
        if ($i -lt $Attempts) {
            Start-Sleep -Seconds $DelaySeconds
        }
    }

    return $false
}

function Test-VMHeartbeatReachable {
    param(
        [string]$VmName,
        [int]$Attempts,
        [int]$DelaySeconds
    )

    # Heartbeat kontroll näitab, kas külalis-OS VM sees vastab Hyper-V hostile.
    for ($i = 1; $i -le $Attempts; $i++) {
        $heartbeat = Get-VMIntegrationService -VMName $VmName -Name "Heartbeat" -ErrorAction SilentlyContinue
        if ($heartbeat -and $heartbeat.PrimaryStatusDescription -eq "OK") {
            return $true
        }
        if ($i -lt $Attempts) {
            Start-Sleep -Seconds $DelaySeconds
        }
    }

    return $false
}

function Stop-UnreachableVM {
    param([string]$VmName)

    # Kui VM on endiselt "Running", aga tervisekontrollid ebaõnnestuvad,
    # peatame VM-i sunniviisiliselt, et vältida "poolkatkise" seisundi jätkumist.
    $state = (Get-VM -Name $VmName -ErrorAction Stop).State
    if ($state -eq "Running") {
        Write-Log "VM '$VmName' is running but unreachable. Stopping VM."
        Stop-VM -Name $VmName -Force -ErrorAction Stop
        Write-Log "VM '$VmName' stopped."
    }
}

function New-StandbyFromExport {
    param(
        [string]$ExportPath,
        [string]$NewVmName,
        [string]$OldStandbyVmName,
        [string]$VmStorePath,
        [string]$VhdStorePath,
        [string]$SwitchName
    )

    try {
        # Ohutus: kui uus standby VM on juba olemas, ei loo duplikaati.
        $existingVm = Get-VM -Name $NewVmName -ErrorAction SilentlyContinue
        if ($existingVm) {
            Write-Log "New standby VM '$NewVmName' already exists. Skipping creation."
            return
        }

        # Otsime exportide seast kõige uuema VM konfiguratsioonifaili (.vmcx).
        # See tagab, et taastamine toimub värskeimast backupist.
        $vmcx = Get-ChildItem -Path $ExportPath -Recurse -Filter *.vmcx -ErrorAction Stop |
            Sort-Object LastWriteTime -Descending |
            Select-Object -First 1
        if (-not $vmcx) {
            Write-Log "No .vmcx file found under export path: $ExportPath"
            return
        }

        Write-Log "Importing new standby VM from export: $($vmcx.FullName)"

        # Loome igale import-jooksule unikaalsed VM/VHD kaustad.
        $timestampSuffix = Get-Date -Format "yyyyMMdd-HHmmss"
        $vmStorePathRun = Join-Path -Path $VmStorePath -ChildPath "$NewVmName-$timestampSuffix"
        $vhdStorePathRun = Join-Path -Path $VhdStorePath -ChildPath "$NewVmName-$timestampSuffix"

        New-Item -Path $vmStorePathRun -ItemType Directory -Force | Out-Null
        New-Item -Path $vhdStorePathRun -ItemType Directory -Force | Out-Null

        Write-Log "Using VM path: $vmStorePathRun"
        Write-Log "Using VHD path: $vhdStorePathRun"

        # Importime VM-i koopiana ja genereerime uue ID,
        # et ei tekiks konflikti originaal-VM identiteediga.
        $importedVm = Import-VM -Path $vmcx.FullName -Copy -GenerateNewId -VirtualMachinePath $vmStorePathRun -VhdDestinationPath $vhdStorePathRun -ErrorAction Stop
        Rename-VM -VM $importedVm -NewName $NewVmName -ErrorAction Stop

        # Ühendame võrgukaardi määratud switchi külge.
        if ($SwitchName) {
            Get-VMNetworkAdapter -VMName $NewVmName -ErrorAction Stop | Connect-VMNetworkAdapter -SwitchName $SwitchName -ErrorAction Stop
        }

        # Eemaldame päritud ISO mountid.
        # Muidu võib VM bootida valest allikast või jääda media puudumise vea taha.
        $dvdDrives = Get-VMDvdDrive -VMName $NewVmName -ErrorAction SilentlyContinue
        if ($dvdDrives) {
            foreach ($dvdDrive in $dvdDrives) {
                if ($dvdDrive.Path) {
                    Write-Log "Clearing DVD ISO path on '$NewVmName': $($dvdDrive.Path)"
                    Set-VMDvdDrive -VMName $NewVmName -ControllerNumber $dvdDrive.ControllerNumber -ControllerLocation $dvdDrive.ControllerLocation -Path $null -ErrorAction Stop
                }
            }
        }

        # Käivitame uue standby VM-i ja kontrollime selle käivitusseisundit.
        Write-Log "New standby VM created successfully: $NewVmName"
        Write-Log "Starting new standby VM: $NewVmName"
        Start-VM -Name $NewVmName -ErrorAction Stop | Out-Null
        Start-Sleep -Seconds 10
        $newStandbyState = (Get-VM -Name $NewVmName -ErrorAction Stop).State
        Write-Log "New standby VM state after start: $newStandbyState"

        if ($newStandbyState -eq "Running") {
            # Heartbeat-kontroll annab kinnituse, et külalis-OS vastab.
            $newStandbyReachable = Test-VMHeartbeatReachable -VmName $NewVmName -Attempts $UnreachableThreshold -DelaySeconds $RetryDelaySeconds
            if ($newStandbyReachable) {
                Write-Log "New standby VM heartbeat is reachable: $NewVmName"
            } else {
                Write-Log "New standby VM heartbeat is not reachable: $NewVmName"
            }

            # Kui uus standby töötab, peatame vana standby VM-i,
            # et vältida paralleelseid aktiivseid eksemplare.
            $oldStandbyState = (Get-VM -Name $OldStandbyVmName -ErrorAction SilentlyContinue).State
            if ($oldStandbyState -eq "Running") {
                Write-Log "New standby is active. Stopping old standby VM: $OldStandbyVmName"
                Stop-VM -Name $OldStandbyVmName -Force -ErrorAction Stop
                Write-Log "Old standby VM stopped: $OldStandbyVmName"
            } elseif ($oldStandbyState) {
                Write-Log "Old standby VM already not running: $OldStandbyVmName (state: $oldStandbyState)"
            }
        }
    }
    catch {
        # Kui import või seadistamine ebaõnnestub, logime detailselt vea.
        Write-Log "Failed to create new standby VM '$NewVmName'. Error: $($_.Exception.Message)"
    }
}

# -----------------------------
# PÕHILOOGIKA
# -----------------------------
# Käivitub iga kord, kui skript jooksma pannakse (käsitsi või Task Schedulerist).
Write-Log "Failover check started."

# Auto-export kontroll:
# Kui lubatud, siis skript teeb exporti ainult juhul kui intervall on täitunud.
if ($AutoExportEnabled) {
    Invoke-ScheduledExport -VmName $ExportSourceVM -BaseExportPath $ExportPath -IntervalMinutes $ExportIntervalMinutes -KeepCount $ExportKeepCount -MarkerFile $LastExportMarkerFile
}

# Loeme mõlema VM hetke seisundid.
$primaryVmState = (Get-VM -Name $PrimaryVM -ErrorAction Stop).State
$standbyVmState = (Get-VM -Name $StandbyVM -ErrorAction Stop).State

Write-Log "Primary VM state: $primaryVmState"
Write-Log "Standby VM state: $standbyVmState"

# Primaarse VM kättesaadavus:
# - ainult siis kui VM on Running
# - kontroll võrgutasemel (ping IP-le)
$primaryReachable = $false
if ($primaryVmState -eq "Running") {
    $primaryReachable = Test-HostReachable -ComputerName $PrimaryIP -Attempts $UnreachableThreshold -DelaySeconds $RetryDelaySeconds
}

# Kui primaarne on korras, lõpetame skripti (failoverit pole vaja).
if ($primaryReachable) {
    Write-Log "Primary reachable at $PrimaryIP. No action needed."
    exit
}

# Kui primaarne pole kättesaadav, alustame failoveri tegevusi.
Write-Log "Primary is not reachable."
if ($primaryVmState -eq "Running") {
    Stop-UnreachableVM -VmName $PrimaryVM
}

# Kui standby juba töötab, kontrollime heartbeat'i.
# Kui heartbeat on OK, ei tee lisategevusi.
if ($standbyVmState -eq "Running") {
    $standbyReachable = Test-VMHeartbeatReachable -VmName $StandbyVM -Attempts $UnreachableThreshold -DelaySeconds $RetryDelaySeconds
    if ($standbyReachable) {
    Write-Log "Standby already running. No action taken."
    exit
    }

    Write-Log "Standby is not reachable."
    Stop-UnreachableVM -VmName $StandbyVM
}

# Käivitame standby VM-i (kui ta ei olnud usaldusväärselt töökorras).
Write-Log "Starting standby VM: $StandbyVM"
# Logi kontekst: oleme jõudnud tegevuseni, kus varu ei olnud usaldusväärne (heartbeat ei kinnitanud)
# või varu polnud Running olekus; järgmine samm on varu käivitamine.
Write-Log "Standby is not reachable."
Start-VM -Name $StandbyVM | Out-Null

# Ootame veidi, et VM jõuaks state'i uuendada.
Start-Sleep -Seconds 20

$standbyVmStateAfter = (Get-VM -Name $StandbyVM).State
Write-Log "Standby state after start: $standbyVmStateAfter"

# Kui standby läks edukalt Running olekusse,
# proovime kohe teha uue standby eksemplari viimasest exportist.
if ($standbyVmStateAfter -eq "Running") {
    Write-Log "Attempting to create new standby VM from export."
    New-StandbyFromExport -ExportPath $ExportPath -NewVmName $NewStandbyVM -OldStandbyVmName $StandbyVM -VmStorePath $VmStorePath -VhdStorePath $VhdStorePath -SwitchName $SwitchName
} else {
    Write-Log "Standby did not reach Running state; skipping new standby creation."
}