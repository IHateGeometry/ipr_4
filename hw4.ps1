#requires -Version 7.0
param(
    [Parameter(Mandatory)][string]$FolderId,
    [ValidatePattern('^hw4-[a-z0-9]+$')][string]$Name = 'hw4-lab8',
    [string]$Zone = 'ru-central1-a',
    [string]$Web1Zone = 'ru-central1-d',
    [string]$Web2Zone = 'ru-central1-e'
)

$ErrorActionPreference = 'Stop'
$dir = Join-Path $PSScriptRoot $Name
$evidence = Join-Path $dir 'evidence'
New-Item -ItemType Directory -Force $evidence | Out-Null

# Команды для ключа при первом запуске
# New-Item -ItemType Directory -Force .\hw4-lab8
# ssh-keygen -t ed25519 -N '' -f .\hw4-lab8\lab_ed25519
$key = Join-Path $dir 'lab_ed25519'
if (!(Test-Path -LiteralPath $key) -or !(Test-Path -LiteralPath "$key.pub")) {
    throw "Create an SSH key at $key first"
}
$null = & ssh-keygen -y -P '' -f $key
if ($LASTEXITCODE) { throw 'Use an SSH key without a passphrase' }
$publicKey = (Get-Content -Raw -LiteralPath "$key.pub").Trim()

$ipv4 = & curl.exe --noproxy '*' -fsS --max-time 10 https://api.ipify.org
$ip = $null
if ($LASTEXITCODE -or ![Net.IPAddress]::TryParse(([string]$ipv4).Trim(), [ref]$ip) -or $ip.AddressFamily -ne 'InterNetwork') {
    throw 'Could not find the public IPv4 address for SSH and HTTP'
}
$client = "$ip/32"
$started = Get-Date
$deadline = $started.AddMinutes(40)
$runId = [guid]::NewGuid().ToString('N').Substring(0, 8)
$created = [Collections.Generic.List[object]]::new()
$cleaning = $false

function Cloud {
    if (!$cleaning -and (Get-Date) -gt $deadline) { throw 'Time limit reached' }
    $folder = @('--folder-id', $FolderId)
    if ($args -contains '--folder-id') { $folder = @() }
    $result = & yc @args @folder --format json --no-browser --no-user-output --timeout 150s
    if ($LASTEXITCODE) { throw "yc $($args[0..2] -join ' ') failed" }
    if ($result) { $result -join "`n" | ConvertFrom-Json }
}

function Create($service, $kind, $suffix) {
    $item = [pscustomobject]@{ Service = $service; Kind = $kind; Name = "$Name-$suffix"; Id = $null }
    $created.Add($item)
    Write-Host "Creating $($item.Name)"
    $resource = Cloud $service $kind create --name $item.Name --labels "hw4-run=$runId" @args
    $item.Id = $resource.id
    if (!$item.Id) { throw "No resource ID for $($item.Name)" }
    $resource
}

function Save-Json($file, $data) {
    ConvertTo-Json -InputObject $data -Depth 30 | Set-Content -LiteralPath (Join-Path $evidence $file)
}

function Remote($machine, $command) {
    for ($attempt = 0; $attempt -lt 7; $attempt++) {
        $result = & ssh -F $sshConfig $machine $command
        if ($LASTEXITCODE -eq 0) { return $result }
        Start-Sleep -Seconds 4
    }
    throw "SSH command on $machine failed"
}

function Requests($count) {
    for ($i = 0; $i -lt $count; $i++) {
        if ((Get-Date) -gt $deadline) { throw 'Time limit reached' }
        $reply = & curl.exe --noproxy '*' -fsS --max-time 4 -H 'Connection: close' "http://$publicAddress/" 2>$null
        if ($LASTEXITCODE -eq 0) { $reply }
    }
}

$login = @"
#cloud-config
users:
  - name: lab
    ssh_authorized_keys:
      - $publicKey
    sudo: 'ALL=(ALL) NOPASSWD:ALL'
    shell: /bin/bash
    lock_passwd: true
ssh_pwauth: false
"@
$server = @'
write_files:
  - path: /opt/hw4/server.py
    content: |
      import socket
      from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

      class Handler(BaseHTTPRequestHandler):
          def do_GET(self):
              if self.path not in ('/', '/health'):
                  self.send_error(404)
                  return
              reply = 'OK' if self.path == '/health' else 'Hello from ' + socket.gethostname()
              body = (reply + '\n').encode()
              self.send_response(200)
              self.send_header('Content-Type', 'text/plain; charset=utf-8')
              self.send_header('Content-Length', str(len(body)))
              self.end_headers()
              self.wfile.write(body)

      ThreadingHTTPServer(('0.0.0.0', 8080), Handler).serve_forever()
  - path: /etc/systemd/system/hw4-web.service
    content: |
      [Unit]
      Description=HW4 HTTP server
      After=network.target

      [Service]
      User=nobody
      ExecStart=/usr/bin/python3 /opt/hw4/server.py
      Restart=on-failure

      [Install]
      WantedBy=multi-user.target
runcmd:
  - [systemctl, daemon-reload]
  - [systemctl, enable, --now, hw4-web.service]
'@
$probeData = Join-Path $dir "probe-$runId.yaml"
$webData = Join-Path $dir "web-$runId.yaml"
$login | Set-Content -LiteralPath $probeData -Encoding ascii
($login + "`n" + $server) | Set-Content -LiteralPath $webData -Encoding ascii

try {
    $image = Cloud compute image get-latest-from-family ubuntu-2404-lts --folder-id standard-images
    if (!$image.id) { throw 'Ubuntu image not found' }

    # По одной ВМ на зону из-за квоты
    $net = Create vpc network net
    $subnet = Create vpc subnet subnet --network-id $net.id --zone $Zone --range '10.42.80.0/24'
    $subnet1 = Create vpc subnet web1-subnet --network-id $net.id --zone $Web1Zone --range '10.42.81.0/24'
    $subnet2 = Create vpc subnet web2-subnet --network-id $net.id --zone $Web2Zone --range '10.42.82.0/24'
    $webRanges = '[10.42.81.0/24,10.42.82.0/24]'

    $albGroup = Create vpc security-group alb-sg --network-id $net.id `
        --rule "direction=ingress,protocol=tcp,port=80,v4-cidrs=$client" `
        --rule 'direction=ingress,protocol=tcp,port=30080,predefined=loadbalancer_healthchecks' `
        --rule "direction=egress,protocol=tcp,port=8080,v4-cidrs=$webRanges"
    $probeGroup = Create vpc security-group probe-sg --network-id $net.id `
        --rule "direction=ingress,protocol=tcp,port=22,v4-cidrs=$client" `
        --rule "direction=egress,protocol=tcp,port=22,v4-cidrs=$webRanges" `
        --rule "direction=egress,protocol=tcp,port=8080,v4-cidrs=$webRanges"
    $webGroup = Create vpc security-group web-sg --network-id $net.id `
        --rule "direction=ingress,protocol=tcp,port=8080,security-group-id=$($albGroup.id)" `
        --rule "direction=ingress,protocol=tcp,port=22,security-group-id=$($probeGroup.id)"
    $address = Create vpc address alb-ip --external-ipv4 "zone=$Zone"
    $publicAddress = $address.external_ipv4_address.address

    $web1Ip = '10.42.81.11'
    $web2Ip = '10.42.82.12'
    $machines = @(
        @{ Name = 'probe'; Zone = $Zone; Subnet = $subnet.id; Ip = '10.42.80.20'; Sg = $probeGroup.id; Data = $probeData }
        @{ Name = 'web1'; Zone = $Web1Zone; Subnet = $subnet1.id; Ip = $web1Ip; Sg = $webGroup.id; Data = $webData }
        @{ Name = 'web2'; Zone = $Web2Zone; Subnet = $subnet2.id; Ip = $web2Ip; Sg = $webGroup.id; Data = $webData }
    )
    $vms = @{}
    foreach ($vm in $machines) {
        $nick = $vm.Name
        $nic = "subnet-id=$($vm.Subnet),ipv4-address=$($vm.Ip),security-group-ids=$($vm.Sg)"
        if ($nick -eq 'probe') { $nic += ',nat-ip-version=ipv4' }
        $vms[$nick] = Create compute instance $nick --zone $vm.Zone --hostname "$Name-$nick" `
            --platform standard-v3 --cores 2 --core-fraction 20 --memory 2 --metadata 'enable-oslogin=false' `
            --network-interface $nic --metadata-from-file "user-data=$($vm.Data)" `
            --create-boot-disk "name=$Name-$nick-$runId-disk,image-id=$($image.id),type=network-hdd,size=15,auto-delete=true"
        Save-Json "$nick.json" ($vms[$nick] | Select-Object id, name, created_at, zone_id, status, resources, boot_disk, network_interfaces)
    }
    Save-Json 'network.json' $net
    Save-Json 'subnets.json' @($subnet, $subnet1, $subnet2)
    Save-Json 'security-groups.json' @($albGroup, $probeGroup, $webGroup)

    $probePublic = $vms.probe.network_interfaces[0].primary_v4_address.one_to_one_nat.address
    if (!$probePublic -or !$publicAddress) { throw 'Missing public IP address' }
    $sshConfig = Join-Path $dir "ssh-$runId.conf"
    $knownHosts = Join-Path $dir "known-hosts-$runId"
    @"
Host probe
    HostName $probePublic
Host web1
    HostName $web1Ip
    ProxyJump probe
Host web2
    HostName $web2Ip
    ProxyJump probe
Host *
    User lab
    IdentityFile "$($key.Replace('\','/'))"
    UserKnownHostsFile "$($knownHosts.Replace('\','/'))"
    StrictHostKeyChecking accept-new
    BatchMode yes
    ConnectTimeout 7
"@ | Set-Content -LiteralPath $sshConfig -Encoding ascii

    $sshLog = Join-Path $evidence 'ssh.txt'
    '> ssh probe "hostname; ip -brief address"' | Set-Content -LiteralPath $sshLog
    Remote probe 'hostname; ip -brief address' | Add-Content -LiteralPath $sshLog
    @('', '> ssh web1 "hostname; ip -brief address; systemctl is-active hw4-web"') | Add-Content -LiteralPath $sshLog
    Remote web1 'hostname; ip -brief address; systemctl is-active hw4-web' | Add-Content -LiteralPath $sshLog

    $direct = Remote probe "curl -sS --connect-timeout 4 --max-time 5 http://${web1Ip}:8080/ 2>&1; code=`$?; echo curl_exit=`$code; test `$code -eq 28"
    @("> ssh probe 'curl --connect-timeout 4 --max-time 5 http://${web1Ip}:8080/'") + $direct |
        Set-Content -LiteralPath (Join-Path $evidence 'direct-access.txt')

    $targets = Create alb target-group targets --target "subnet-id=$($subnet1.id),ip-address=$web1Ip" `
        --target "subnet-id=$($subnet2.id),ip-address=$web2Ip"
    $backend = Create alb backend-group backend
    $health = Cloud alb backend-group add-http-backend --backend-group-id $backend.id --name web `
        --weight 1 --port 8080 --target-group-id $targets.id `
        --http-healthcheck 'healthy-threshold=2,unhealthy-threshold=2,timeout=1s,interval=3s,path=/health'
    Save-Json 'health-check.json' $health
    $router = Create alb http-router router
    $null = Cloud alb virtual-host create web --http-router-id $router.id
    $null = Cloud alb virtual-host append-http-route root --http-router-id $router.id --virtual-host-name web `
        --prefix-path-match / --backend-group-id $backend.id
    $alb = Create alb load-balancer alb --network-id $net.id --security-group-id $albGroup.id `
        --location "subnet-id=$($subnet.id),zone=$Zone" --disable-logging
    $null = Cloud alb load-balancer autoscale --id $alb.id --min-zone-size 2 --max-size 2
    Save-Json 'load-balancer.json' (Cloud alb load-balancer add-listener --id $alb.id --listener-name http `
        --http-router-id $router.id --external-ipv4-endpoint "port=80,address=$publicAddress")

    $first = "Hello from $Name-web1"
    $second = "Hello from $Name-web2"
    $before = @()
    for ($i = 0; $i -lt 15; $i++) {
        $before += @(Requests 4)
        if ($before -contains $first -and $before -contains $second) { break }
        Start-Sleep -Seconds 4
    }
    if ($before -notcontains $first -or $before -notcontains $second) { throw 'Expected responses from both VMs' }
    $stateArgs = @('--id', $alb.id, '--target-group-id', $targets.id, '--backend-group-id', $backend.id)
    $httpLog = Join-Path $evidence 'load-balancer-tests.txt'
    @("$(Get-Date -Format o) | Before stopping the service", "> curl http://$publicAddress/ (repeated)") + $before |
        Set-Content -LiteralPath $httpLog
    Save-Json 'targets-before.json' @(Cloud alb load-balancer target-states @stateArgs)

    $stopped = Remote web1 'sudo systemctl stop hw4-web; systemctl is-active hw4-web || test $? -eq 3'
    Add-Content -LiteralPath $httpLog -Value @('', "$(Get-Date -Format o) | Stop service on web1",
        '> ssh web1 "sudo systemctl stop hw4-web; systemctl is-active hw4-web"', $stopped)
    for ($i = 0; $i -lt 12; $i++) {
        $states = @(Cloud alb load-balancer target-states @stateArgs)
        $state1 = ($states | Where-Object { $_.target.ip_address -eq $web1Ip }).status.zone_statuses.status
        $state2 = ($states | Where-Object { $_.target.ip_address -eq $web2Ip }).status.zone_statuses.status
        if ($state1 -contains 'UNHEALTHY' -and $state2 -contains 'HEALTHY') { break }
        if ($i -eq 11) { throw 'The target status did not change after stopping web1' }
        Start-Sleep -Seconds 5
    }
    $after = @(Requests 8)
    if ($after.Count -ne 8 -or ($after | Where-Object { $_ -ne $second })) { throw 'Expected all 8 replies from web2' }
    @('', "$(Get-Date -Format o) | After failed health checks", "> curl http://$publicAddress/ (8 requests)") + $after |
        Add-Content -LiteralPath $httpLog
    Save-Json 'targets-after.json' $states
    Save-Json 'capture-ready.json' @{ network = $net.id; subnet = $subnet.id; probe = $vms.probe.id; web1 = $vms.web1.id;
        web2 = $vms.web2.id; alb = $alb.id; folder = $FolderId; ip = $publicAddress }

    Write-Host 'Checks passed. Up to 9 minutes for screenshots.'
    $done = Join-Path $dir 'capture-complete'
    $screenshotsUntil = (Get-Date).AddMinutes(9)
    while ((Get-Date) -lt $screenshotsUntil -and (Get-Date) -lt $deadline) {
        $marker = Get-Item -LiteralPath $done -ErrorAction SilentlyContinue
        if ($marker -and $marker.LastWriteTime -ge $started) { break }
        Start-Sleep -Seconds 3
    }
} finally {
    $cleaning = $true
    Write-Host 'Removing lab resources'
    for ($i = $created.Count - 1; $i -ge 0; $i--) {
        $item = $created[$i]
        try {
            if (!$item.Id) {
                $item.Id = (Cloud $item.Service $item.Kind list | Where-Object {
                    $_.name -eq $item.Name -and $_.labels.'hw4-run' -eq $runId
                }).id
            }
            if ($item.Id) { $null = Cloud $item.Service $item.Kind delete $item.Id }
        } catch { Write-Warning "Could not remove $($item.Name): $_" }
    }
    $diskNames = 'probe', 'web1', 'web2' | ForEach-Object { "$Name-$_-$runId-disk" }
    foreach ($disk in @(Cloud compute disk list | Where-Object { $_.name -in $diskNames })) {
        $null = Cloud compute disk delete $disk.id
    }
    $remaining = @(
        foreach ($kind in ($created | ForEach-Object { "$($_.Service) $($_.Kind)" } | Sort-Object -Unique)) {
            $service, $type = $kind.Split(' ')
            Cloud $service $type list | Where-Object { $_.labels.'hw4-run' -eq $runId } | Select-Object id, name
        }
    )
    $remaining += @(Cloud compute disk list | Where-Object { $_.name -in $diskNames } | Select-Object id, name)
    Save-Json 'remaining-resources.json' $remaining
    if ($remaining.Count) { throw 'Some lab resources still exist. See remaining-resources.json' }
}
