param([string]$cmd)
# One-shot SOAP console client for TrinityCore worldserver (raw HTTP over TCP —
# pwsh 7 inside the forever image, no curl needed).
# Returns the <result>/<faultstring> text of the console command.
$ErrorActionPreference = 'Stop'
$body = "POST / HTTP/1.1`r`nHost: world:7878`r`nAuthorization: Basic Rk9SRVZFUldFQjpjaGFuZ2VtZS1zb2Fw`r`nContent-Type: text/xml; charset=utf-8`r`n"
$xmlStr = '<SOAP-ENV:Envelope xmlns:SOAP-ENV="http://schemas.xmlsoap.org/soap/envelope/" xmlns:ns1="urn:TC"><SOAP-ENV:Body><ns1:executeCommand><command>' + $cmd + '</command></ns1:executeCommand></SOAP-ENV:Body></SOAP-ENV:Envelope>'
$xml = [System.Text.Encoding]::UTF8.GetBytes($xmlStr)
$body += "Content-Length: $($xml.Length)`r`nConnection: close`r`n`r`n"
$client = [System.Net.Sockets.TcpClient]::new("world", 7878)
$stream = $client.GetStream()
$req = [System.Text.Encoding]::ASCII.GetBytes($body) + $xml
$stream.Write($req, 0, $req.Length)
$stream.ReadTimeout = 10000
$buf = New-Object byte[] 65536
$out = ""
try { while (($n = $stream.Read($buf, 0, $buf.Length)) -gt 0) { $out += [System.Text.Encoding]::UTF8.GetString($buf, 0, $n) } } catch {}
if ($out -match "(?s)<result>(.*?)</result>") { Write-Host ("RESULT: " + $Matches[1].Replace("&#xD;","")) }
elseif ($out -match "(?s)<faultstring>(.*?)</faultstring>") { Write-Host ("FAULT: " + $Matches[1].Replace("&#xD;","")) }
else { Write-Host "RAW-TAIL:" $out.Substring([Math]::Max(0, $out.Length - 200)) }
