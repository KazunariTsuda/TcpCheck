param(
    [string]$BindAddress = '0.0.0.0',
    [ValidateRange(1,65535)][int]$Port = 5000,
    [ValidateRange(1,600000)][int]$IntervalMs = 1000,
    [ValidateRange(1,600000)][int]$TimeoutMs = 3000,
    [ValidateRange(0,65536)][int]$PayloadBytes = 0,
    [switch]$Nagle
)
$ErrorActionPreference = 'Stop'
function Stamp { [DateTimeOffset]::Now.ToString('yyyy-MM-dd HH:mm:ss.fff zzz') }
$listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Parse($BindAddress), $Port)
$seq = [long]0
$padding = 'X' * $PayloadBytes
try {
    $listener.Start()
    Write-Host "$(Stamp) LISTEN ${BindAddress}:${Port}; interval=${IntervalMs}ms; echo timeout=${TimeoutMs}ms; NoDelay=$(-not $Nagle)"
    Write-Host 'Press Ctrl+C to stop.'
    while ($true) {
        if (-not $listener.Pending()) { Start-Sleep -Milliseconds 100; continue }
        $client = $listener.AcceptTcpClient()
        $reader = $null; $writer = $null
        try {
            $client.NoDelay = -not $Nagle
            $client.ReceiveTimeout = $TimeoutMs
            $client.SendTimeout = $TimeoutMs
            $peer = $client.Client.RemoteEndPoint.ToString()
            Write-Host "$(Stamp) CONNECT $peer"
            $stream = $client.GetStream()
            $reader = [System.IO.StreamReader]::new($stream, [System.Text.Encoding]::ASCII, $false, 4096, $true)
            $writer = [System.IO.StreamWriter]::new($stream, [System.Text.Encoding]::ASCII, 4096, $true)
            $writer.NewLine = "`n"
            $writer.AutoFlush = $true
            while ($true) {
                $seq++
                $utc = [DateTimeOffset]::UtcNow.ToString('o')
                $message = "SEQ=$seq UTC=$utc DATA=$padding"
                $watch = [System.Diagnostics.Stopwatch]::StartNew()
                $writer.WriteLine($message)
                Write-Host "$(Stamp) TX seq=$seq bytes=$($message.Length + 1)"
                $reply = $reader.ReadLine()
                if ($null -eq $reply) { throw 'Peer closed the connection' }
                $rtt = $watch.Elapsed.TotalMilliseconds
                if ($reply -cne $message) { throw "Echo mismatch for seq=$seq" }
                Write-Host ('{0} RX seq={1} echo=OK app_RTT={2:F2}ms' -f (Stamp), $seq, $rtt)
                $remaining = [int][Math]::Max(0, $IntervalMs - $watch.Elapsed.TotalMilliseconds)
                if ($remaining -gt 0) { Start-Sleep -Milliseconds $remaining }
            }
        } catch {
            Write-Host "$(Stamp) DISCONNECT: $($_.Exception.Message)"
        } finally {
            # Close socket first so cleanup cannot block on the network.
            $client.Close()
            if ($null -ne $writer) { try { $writer.Dispose() } catch {} }
            if ($null -ne $reader) { try { $reader.Dispose() } catch {} }
        }
    }
} finally {
    $listener.Stop()
}
