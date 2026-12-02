param([string] $Address)
$ErrorActionPreference = 'Stop'
$runtime = Join-Path $PSScriptRoot 'runtime'
$addressFile = Join-Path $PSScriptRoot '..\..\WildMeets\lan-test\runtime\address.txt'
if (!$Address) { $Address = (Get-Content -LiteralPath $addressFile -Raw).Trim() }
$ip = [Net.IPAddress]::Parse($Address)
$octets = $ip.GetAddressBytes()
if ($octets.Length -ne 4 -or !(
    $octets[0] -eq 10 -or
    ($octets[0] -eq 172 -and $octets[1] -ge 16 -and $octets[1] -le 31) -or
    ($octets[0] -eq 192 -and $octets[1] -eq 168)
)) { throw 'Enter the LAN IPv4 address used by the desktop server.' }
$Address = $ip.ToString()
if ($Address -ne (Get-Content -LiteralPath $addressFile -Raw).Trim()) {
    throw 'Start WildMeets LAN on this address first.'
}
$network = & docker inspect --format '{{range $name, $value := .NetworkSettings.Networks}}{{$name}}{{end}}' wildmeets-local-lan-proxy-1
if ($LASTEXITCODE -ne 0 -or !$network) { throw 'Start the desktop WildMeets LAN server first.' }
$image = & docker inspect --format '{{.Image}}' wildmeets-local-lan-proxy-1
if ($LASTEXITCODE -ne 0 -or !$image) { throw 'Cannot find the local HAProxy image.' }

New-Item -ItemType Directory -Force -Path $runtime | Out-Null
$openssl = Join-Path $env:ProgramFiles 'Git\usr\bin\openssl.exe'
function Run-OpenSSL {
    & $openssl @args
    if ($LASTEXITCODE -ne 0) { throw 'OpenSSL failed to prepare the LAN certificates.' }
}
Push-Location -LiteralPath $runtime
try {
    if (!(Test-Path -LiteralPath root.key) -or !(Test-Path -LiteralPath root.pem)) {
        Run-OpenSSL req -x509 -newkey rsa:3072 -noenc -sha256 -days 730 `
            -subj '/CN=WildMeets iPhone Test Root' -addext 'basicConstraints=critical,CA:TRUE,pathlen:0' `
            -addext 'keyUsage=critical,keyCertSign,cRLSign' -keyout root.key -out root.pem
    }
    Run-OpenSSL x509 -in root.pem -outform DER -out WildMeets-iPhone-Test-Root.cer
    [IO.File]::WriteAllText((Join-Path $runtime 'leaf.cnf'), @"
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=IP:$Address
"@)
    if (!(Test-Path -LiteralPath tls.pem) -or !(Test-Path -LiteralPath address.txt) -or
        $Address -ne (Get-Content -LiteralPath address.txt -Raw).Trim()) {
        Run-OpenSSL req -new -newkey rsa:2048 -noenc -sha256 -subj "/CN=$Address" -keyout leaf.key -out leaf.csr
        Run-OpenSSL x509 -req -in leaf.csr -CA root.pem -CAkey root.key -CAcreateserial `
            -days 365 -sha256 -extfile leaf.cnf -out leaf.pem
        [IO.File]::WriteAllText((Join-Path $runtime 'tls.pem'), [IO.File]::ReadAllText((Join-Path $runtime 'leaf.pem')) +
            [IO.File]::ReadAllText((Join-Path $runtime 'leaf.key')))
        [IO.File]::WriteAllText((Join-Path $runtime 'address.txt'), $Address)
    } else {
        & $openssl x509 -in leaf.pem -checkend 0 -noout | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'The test certificate expired. Move tls.pem aside and start again.' }
    }
    [IO.File]::WriteAllText((Join-Path $runtime 'haproxy.cfg'), @"
defaults
  mode http
  timeout connect 5s
  timeout client 60s
  timeout server 60s
  timeout tunnel 1h

frontend iphone_https
  bind :3544 ssl crt /etc/wildmeets/tls.pem ssl-min-ver TLSv1.2
  acl iphone_origin hdr(Origin) -m str https://${Address}:3544
  acl translator path /translator/socket
  http-request deny deny_status 403 if translator !iphone_origin
  http-request set-header Origin https://${Address}:3542 if iphone_origin
  http-request set-header X-Forwarded-Proto https
  http-request set-header Host ${Address}:3542
  use_backend livekit_signal if { path_beg /rtc }
  use_backend voice_translator if translator
  default_backend wildmeets_app

backend wildmeets_app
  server app app:3540

backend livekit_signal
  server livekit livekit:7880

backend voice_translator
  server relay host.docker.internal:3543 maxconn 8
"@ + "`n")
} finally {
    Pop-Location
}

$container = 'wildmeets-iphone-lan'
$existing = & docker ps -aq --filter "name=^/$container$" --filter 'label=org.wildmeets.iphone-test=true'
if ($LASTEXITCODE -ne 0) { throw 'Docker is not available.' }
if ($existing) {
    & docker rm -f $existing | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Cannot restart the iPhone test gateway.' }
}
& docker run -d --name $container --label 'org.wildmeets.iphone-test=true' --network $network `
    --publish "${Address}:3544:3544" --restart unless-stopped --memory 64m --security-opt no-new-privileges `
    --mount "type=bind,source=$runtime\haproxy.cfg,target=/usr/local/etc/haproxy/haproxy.cfg,readonly" `
    --mount "type=bind,source=$runtime\tls.pem,target=/etc/wildmeets/tls.pem,readonly" $image | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'The separate iPhone test gateway did not start.' }
Write-Host "WildMeets iPhone: https://${Address}:3544"
Write-Host "Install only this public certificate on the test iPhone: $runtime\WildMeets-iPhone-Test-Root.cer"
