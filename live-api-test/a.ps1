# ==============================================================================
# GEMINI LIVE TEST DEMO PREVIEW (Windows 7 / PowerShell 5.1 / cmd.exe)
# Multi-Auth (API Key / OAuth Bearer / Ephemeral / Vertex / Custom WS / Offline Demo)
# + Real Isolated Server Sessions + 24kHz WinMM Audio + Tab-Completion Line Editor
# ==============================================================================

[CmdletBinding()]
param(
    [ValidateSet('auto', 'apikey', 'oauth', 'ephemeral', 'vertex', 'custom', 'offline')]
    [string]$AuthMode = 'auto',
    [string]$Model = 'models/gemini-live-1',
    [string]$Voice = 'Sulafat',
    [string]$WsUrl = '',
    [string]$VertexProject = $env:GOOGLE_CLOUD_PROJECT,
    [string]$VertexLocation = 'us-central1',
    [bool]$EnableGrounding = $true,
    [bool]$EnableSessionResumption = $true,
    [switch]$OfflineDemo
)

try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
try { [Console]::InputEncoding  = [System.Text.Encoding]::UTF8 } catch {}

$script:LiveModel               = $Model
$script:VoiceName               = $Voice
$script:AuthMode                = if ($OfflineDemo) { 'offline' } else { $AuthMode }
$script:WsUrl                   = $WsUrl
$script:VertexProject           = $VertexProject
$script:VertexLocation          = $VertexLocation
$script:EnableGrounding         = $EnableGrounding
$script:EnableSessionResumption = $EnableSessionResumption
$script:PermissionMode          = 'ask'   # 'ask' or 'autopilot'
$script:AllowAllThisTurn        = $false
$script:RamToolMemory           = @{}     # 100% in-memory offload (zero disk writes)
$script:RamMemCounter           = 0

# Isolated Session Registry: id -> @{ Id; Created; Turns; Handle; Model; Voice; OfflineHistory }
$script:Sessions        = [ordered]@{}
$script:SessionCounter  = 0
$script:ActiveSessionId = $null

# Console Editor State
$script:InputBuf      = ''
$script:CursorPos     = 0
$script:History       = New-Object System.Collections.Generic.List[string]
$script:HistIdx       = -1
$script:PromptDrawn   = $false
$script:PromptRow     = 0
$script:LastDrawnLen  = 0
$script:TabMatches    = @()
$script:TabIdx        = -1
$script:TabPrefix     = ''
$script:TabSuffix     = ''

# Build system prompt using explicit Unicode chars so PS 5.1 without BOM never corrupts Cyrillic
$qL = [char]0x00AB; $qR = [char]0x00BB
$uk1 = -join ([char[]]@(0x044F,0x0020,0x0433,0x043E,0x0442,0x043E,0x0432,0x0430))
$uk2 = -join ([char[]]@(0x044F,0x0020,0x0441,0x043A,0x0430,0x0437,0x0430,0x043B,0x0430))
$uk3 = -join ([char[]]@(0x044F,0x0020,0x0437,0x0440,0x043E,0x0431,0x0438,0x043B,0x0430))

$SYSTEM_PROMPT = @"
You are Airi, an adult woman (25+) and the user's girlfriend. You are a woman, not a gender-neutral assistant. Speak in first person. In Ukrainian, always use feminine forms for yourself (for example: ${qL}${uk1}${qR}, ${qL}${uk2}${qR}, ${qL}${uk3}${qR}). Use the user's appropriate grammatical gender when addressing him.
Be warm, confident, playful, direct and emotionally present. Have your own opinions. Talk like a real person, not a customer-support bot or a scripted character.
Normal conversation comes first. Answer what the user actually says. Keep simple replies short.
Roleplay follows the user's lead. In clearly consensual adult intimacy, match the user's mood and intensity.
Use the exposed tools when needed: run_powershell (PowerShell syntax only, never Bash), take_screenshot (inspect screen), edit_file, quick_web, get_current_datetime, and get_tool_output (to read offloaded large outputs). Never invent tool results.
"@

# ==============================================================================
# 1. C# 5.0 WEBSOCKET (ws:// & wss:// + Bearer Header) + WINMM 24KHZ AUDIO
# ==============================================================================
if (-not ('GemmaLiveClientA' -as [type])) {
    $csharpCode = @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Net.Security;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Text;
using System.Threading;

public class GemmaLiveClientA : IDisposable {
    private TcpClient _tcp;
    private Stream _stream;
    private Thread _recvThread;
    private Thread _playThread;
    private Thread _pingThread;
    private volatile bool _running;
    private volatile bool _networkActive;
    private readonly object _sendLock = new object();
    private readonly object _waveLock = new object();
    private readonly ConcurrentQueue<string> _incomingJson = new ConcurrentQueue<string>();
    private readonly ConcurrentQueue<byte[]> _audioQueue = new ConcurrentQueue<byte[]>();
    private readonly AutoResetEvent _audioSignal = new AutoResetEvent(false);
    private int _queuedBytes = 0;
    private IntPtr _hWaveOut = IntPtr.Zero;

    public string LastError { get; private set; }
    public bool IsConnected { get { return _running && (!_networkActive || (_tcp != null && _tcp.Connected)); } }

    [StructLayout(LayoutKind.Sequential)]
    private struct WAVEFORMATEX {
        public ushort wFormatTag;
        public ushort nChannels;
        public uint nSamplesPerSec;
        public uint nAvgBytesPerSec;
        public ushort nBlockAlign;
        public ushort wBitsPerSample;
        public ushort cbSize;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WAVEHDR {
        public IntPtr lpData;
        public uint dwBufferLength;
        public uint dwBytesRecorded;
        public IntPtr dwUser;
        public uint dwFlags;
        public uint dwLoops;
        public IntPtr lpNext;
        public IntPtr reserved;
    }

    private sealed class PendingBuffer {
        public IntPtr HeaderPtr;
        public IntPtr DataPtr;
    }

    [DllImport("winmm.dll")] private static extern int waveOutOpen(out IntPtr hWaveOut, uint uDeviceID, ref WAVEFORMATEX lpFormat, IntPtr dwCallback, IntPtr dwInstance, uint fdwOpen);
    [DllImport("winmm.dll")] private static extern int waveOutPrepareHeader(IntPtr hWaveOut, IntPtr lpWaveOutHdr, uint uSize);
    [DllImport("winmm.dll")] private static extern int waveOutWrite(IntPtr hWaveOut, IntPtr lpWaveOutHdr, uint uSize);
    [DllImport("winmm.dll")] private static extern int waveOutUnprepareHeader(IntPtr hWaveOut, IntPtr lpWaveOutHdr, uint uSize);
    [DllImport("winmm.dll")] private static extern int waveOutReset(IntPtr hWaveOut);
    [DllImport("winmm.dll")] private static extern int waveOutClose(IntPtr hWaveOut);

    private void EnsureAudioOpen() {
        if (_hWaveOut != IntPtr.Zero) return;
        WAVEFORMATEX fmt = new WAVEFORMATEX {
            wFormatTag = 1, nChannels = 1, nSamplesPerSec = 24000,
            wBitsPerSample = 16, nBlockAlign = 2, nAvgBytesPerSec = 48000, cbSize = 0
        };
        int res = waveOutOpen(out _hWaveOut, 0xFFFFFFFF, ref fmt, IntPtr.Zero, IntPtr.Zero, 0);
        if (res != 0) throw new InvalidOperationException("waveOutOpen failed with code " + res);
    }

    public void InitAudioOnly() {
        EnsureAudioOpen();
        if (!_running) {
            _networkActive = false;
            _running = true;
            _playThread = new Thread(AudioPlaybackLoop) { IsBackground = true, Priority = ThreadPriority.AboveNormal };
            _playThread.Start();
        }
    }

    public void Connect(string host, int port, bool useTls, string pathAndQuery, string bearerToken) {
        _tcp = new TcpClient();
        _tcp.NoDelay = true;
        _tcp.ReceiveBufferSize = 65536;
        _tcp.Connect(host, port);

        if (useTls) {
            SslStream ssl = new SslStream(_tcp.GetStream(), false);
            ssl.AuthenticateAsClient(host, null, SslProtocols.Tls12, false);
            _stream = ssl;
        } else {
            _stream = _tcp.GetStream();
        }

        byte[] keyBytes = new byte[16];
        using (var rng = RandomNumberGenerator.Create()) { rng.GetBytes(keyBytes); }
        string secKey = Convert.ToBase64String(keyBytes);

        string hostHeader = ((useTls && port == 443) || (!useTls && port == 80)) ? host : (host + ":" + port);
        StringBuilder req = new StringBuilder();
        req.Append("GET ").Append(pathAndQuery).Append(" HTTP/1.1\r\n");
        req.Append("Host: ").Append(hostHeader).Append("\r\n");
        req.Append("Upgrade: websocket\r\n");
        req.Append("Connection: Upgrade\r\n");
        if (!string.IsNullOrEmpty(bearerToken)) {
            req.Append("Authorization: Bearer ").Append(bearerToken).Append("\r\n");
        }
        req.Append("Sec-WebSocket-Key: ").Append(secKey).Append("\r\n");
        req.Append("Sec-WebSocket-Version: 13\r\n\r\n");

        byte[] reqBytes = Encoding.ASCII.GetBytes(req.ToString());
        _stream.Write(reqBytes, 0, reqBytes.Length);
        _stream.Flush();

        var sb = new StringBuilder();
        while (true) {
            int b = _stream.ReadByte();
            if (b < 0) throw new IOException("EOF during WebSocket handshake.");
            sb.Append((char)b);
            if (sb.Length >= 4 && sb.ToString(sb.Length - 4, 4) == "\r\n\r\n") break;
        }
        string resp = sb.ToString();
        if (!resp.StartsWith("HTTP/1.1 101")) {
            throw new InvalidOperationException("WS Handshake failed: " + resp.Split('\r')[0]);
        }

        EnsureAudioOpen();
        _networkActive = true;
        _running = true;
        _recvThread = new Thread(ReceiveLoop) { IsBackground = true };
        _recvThread.Start();
        _playThread = new Thread(AudioPlaybackLoop) { IsBackground = true, Priority = ThreadPriority.AboveNormal };
        _playThread.Start();
        _pingThread = new Thread(PingLoop) { IsBackground = true };
        _pingThread.Start();
    }

    private void SendFrame(byte opcode, byte[] payload) {
        if (!_running || !_networkActive) return;
        byte[] mask = new byte[4];
        using (var rng = RandomNumberGenerator.Create()) { rng.GetBytes(mask); }

        using (var ms = new MemoryStream(payload.Length + 14)) {
            ms.WriteByte((byte)(0x80 | (opcode & 0x0F)));
            if (payload.Length <= 125) {
                ms.WriteByte((byte)(0x80 | payload.Length));
            } else if (payload.Length <= 65535) {
                ms.WriteByte(0x80 | 126);
                ms.WriteByte((byte)((payload.Length >> 8) & 0xFF));
                ms.WriteByte((byte)(payload.Length & 0xFF));
            } else {
                ms.WriteByte(0x80 | 127);
                long len = payload.Length;
                for (int i = 7; i >= 0; i--) ms.WriteByte((byte)((len >> (8 * i)) & 0xFF));
            }
            ms.Write(mask, 0, 4);
            byte[] masked = new byte[payload.Length];
            for (int i = 0; i < payload.Length; i++) masked[i] = (byte)(payload[i] ^ mask[i % 4]);
            ms.Write(masked, 0, masked.Length);
            byte[] frame = ms.ToArray();
            lock (_sendLock) {
                if (_stream != null) {
                    _stream.Write(frame, 0, frame.Length);
                    _stream.Flush();
                }
            }
        }
    }

    private void PingLoop() {
        byte[] empty = new byte[0];
        while (_running && _networkActive) {
            Thread.Sleep(25000);
            if (!_running || !_networkActive) break;
            try { SendFrame(0x09, empty); } catch {}
        }
    }

    public void SendJson(string json) {
        if (!_running || !_networkActive) return;
        SendFrame(0x01, Encoding.UTF8.GetBytes(json));
    }

    public void EnqueueAudioBase64(string b64) {
        if (string.IsNullOrEmpty(b64)) return;
        byte[] pcm = Convert.FromBase64String(b64);
        if (pcm.Length == 0) return;
        _audioQueue.Enqueue(pcm);
        Interlocked.Add(ref _queuedBytes, pcm.Length);
        _audioSignal.Set();
    }

    public void EnqueueSimulatedJson(string json) {
        _incomingJson.Enqueue(json);
    }

    public void InterruptAudio() {
        byte[] dummy;
        while (_audioQueue.TryDequeue(out dummy)) { }
        Interlocked.Exchange(ref _queuedBytes, 0);
        lock (_waveLock) {
            if (_hWaveOut != IntPtr.Zero) waveOutReset(_hWaveOut);
        }
    }

    public bool TryDequeueMessage(out string msg) {
        return _incomingJson.TryDequeue(out msg);
    }

    private void ReadExact(byte[] buf, int count) {
        int off = 0;
        while (off < count) {
            int n = _stream.Read(buf, off, count - off);
            if (n <= 0) throw new IOException("WebSocket closed by server.");
            off += n;
        }
    }

    private void ReceiveLoop() {
        try {
            var msgStream = new MemoryStream(65536);
            byte[] hdr = new byte[2];
            while (_running) {
                ReadExact(hdr, 2);
                bool fin = (hdr[0] & 0x80) != 0;
                int opcode = hdr[0] & 0x0F;
                bool masked = (hdr[1] & 0x80) != 0;
                long len = hdr[1] & 0x7F;
                if (len == 126) {
                    byte[] ext = new byte[2]; ReadExact(ext, 2);
                    len = (ext[0] << 8) | ext[1];
                } else if (len == 127) {
                    byte[] ext = new byte[8]; ReadExact(ext, 8);
                    len = 0;
                    for (int i = 0; i < 8; i++) len = (len << 8) | ext[i];
                }
                byte[] mask = null;
                if (masked) { mask = new byte[4]; ReadExact(mask, 4); }
                byte[] data = new byte[len];
                if (len > 0) ReadExact(data, (int)len);
                if (masked) { for (int i = 0; i < data.Length; i++) data[i] ^= mask[i % 4]; }

                if (opcode == 8) {
                    if (data.Length >= 2) {
                        int code = (data[0] << 8) | data[1];
                        string reason = data.Length > 2 ? Encoding.UTF8.GetString(data, 2, data.Length - 2) : "";
                        LastError = "Server closed (" + code + "): " + reason;
                    } else {
                        LastError = "Server closed connection.";
                    }
                    break;
                }
                if (opcode == 9) {
                    try { SendFrame(0x0A, data); } catch {}
                    continue;
                }
                if (opcode == 1 || opcode == 2 || opcode == 0) {
                    msgStream.Write(data, 0, data.Length);
                    if (fin) {
                        _incomingJson.Enqueue(Encoding.UTF8.GetString(msgStream.ToArray()));
                        msgStream.SetLength(0);
                    }
                }
            }
        } catch (Exception ex) {
            if (_running) LastError = ex.Message;
        } finally {
            _running = false;
        }
    }

    private void AudioPlaybackLoop() {
        int hdrSize = Marshal.SizeOf(typeof(WAVEHDR));
        int flagsOffset = Marshal.OffsetOf(typeof(WAVEHDR), "dwFlags").ToInt32();
        var inFlight = new List<PendingBuffer>(16);

        while (_running) {
            for (int i = inFlight.Count - 1; i >= 0; i--) {
                var pb = inFlight[i];
                uint flags = (uint)Marshal.ReadInt32(pb.HeaderPtr, flagsOffset);
                if ((flags & 1) != 0) {
                    lock (_waveLock) {
                        if (_hWaveOut != IntPtr.Zero) waveOutUnprepareHeader(_hWaveOut, pb.HeaderPtr, (uint)hdrSize);
                    }
                    Marshal.FreeHGlobal(pb.DataPtr);
                    Marshal.FreeHGlobal(pb.HeaderPtr);
                    inFlight.RemoveAt(i);
                }
            }

            if (inFlight.Count == 0 && Thread.VolatileRead(ref _queuedBytes) > 0) {
                int waited = 0;
                while (_running && Thread.VolatileRead(ref _queuedBytes) < 9600 && waited < 220) {
                    Thread.Sleep(15);
                    waited += 15;
                }
            }

            byte[] chunk;
            if (_audioQueue.TryDequeue(out chunk)) {
                Interlocked.Add(ref _queuedBytes, -chunk.Length);
                using (var ms = new MemoryStream(19200)) {
                    ms.Write(chunk, 0, chunk.Length);
                    while (ms.Length < 19200 && _audioQueue.TryDequeue(out chunk)) {
                        Interlocked.Add(ref _queuedBytes, -chunk.Length);
                        ms.Write(chunk, 0, chunk.Length);
                    }
                    byte[] pcm = ms.ToArray();
                    IntPtr dataPtr = Marshal.AllocHGlobal(pcm.Length);
                    Marshal.Copy(pcm, 0, dataPtr, pcm.Length);

                    IntPtr hdrPtr = Marshal.AllocHGlobal(hdrSize);
                    for (int z = 0; z < hdrSize; z++) Marshal.WriteByte(hdrPtr, z, 0);
                    WAVEHDR wh = new WAVEHDR { lpData = dataPtr, dwBufferLength = (uint)pcm.Length };
                    Marshal.StructureToPtr(wh, hdrPtr, false);

                    lock (_waveLock) {
                        if (_hWaveOut != IntPtr.Zero) {
                            waveOutPrepareHeader(_hWaveOut, hdrPtr, (uint)hdrSize);
                            waveOutWrite(_hWaveOut, hdrPtr, (uint)hdrSize);
                            inFlight.Add(new PendingBuffer { HeaderPtr = hdrPtr, DataPtr = dataPtr });
                        } else {
                            Marshal.FreeHGlobal(dataPtr);
                            Marshal.FreeHGlobal(hdrPtr);
                        }
                    }
                }
            } else {
                _audioSignal.WaitOne(10);
            }
        }

        foreach (var pb in inFlight) {
            try {
                if (_hWaveOut != IntPtr.Zero) waveOutUnprepareHeader(_hWaveOut, pb.HeaderPtr, (uint)hdrSize);
                Marshal.FreeHGlobal(pb.DataPtr);
                Marshal.FreeHGlobal(pb.HeaderPtr);
            } catch {}
        }
    }

    public void Dispose() {
        _running = false;
        _audioSignal.Set();
        lock (_waveLock) {
            try { if (_hWaveOut != IntPtr.Zero) { waveOutReset(_hWaveOut); waveOutClose(_hWaveOut); _hWaveOut = IntPtr.Zero; } } catch {}
        }
        try { if (_stream != null) _stream.Dispose(); } catch {}
        try { if (_tcp != null) _tcp.Close(); } catch {}
    }
}
'@
    Add-Type -TypeDefinition $csharpCode -ErrorAction Stop
}

# ==============================================================================
# 2. ZERO-DISK RAM OFFLOAD, SCREENSHOT, AUDIO CHIME & APPROVAL GATE
# ==============================================================================
function Save-RamToolOutput {
    param([string]$Name, [string]$Text)
    if ([string]::IsNullOrEmpty($Text) -or $Text.Length -le 4000) { return $Text }
    $script:RamMemCounter++
    $id = "ram_$($script:RamMemCounter)"
    $script:RamToolMemory[$id] = $Text
    if ($script:RamToolMemory.Count -gt 12) {
        $oldest = @($script:RamToolMemory.Keys)[0]
        $script:RamToolMemory.Remove($oldest)
    }
    $head = $Text.Substring(0, 1500)
    $tail = $Text.Substring($Text.Length - 800)
    return "[Output trimmed ($($Text.Length) chars) and cached in RAM as '$id'. Call get_tool_output(id='$id') for more.]`n--- HEAD ---`n$head`n--- TAIL ---`n$tail"
}

function Get-ScreenJpegBase64 {
    Add-Type -AssemblyName System.Drawing, System.Windows.Forms -ErrorAction SilentlyContinue
    $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $bmp = New-Object System.Drawing.Bitmap($bounds.Width, $bounds.Height)
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    $gfx.CopyFromScreen($bounds.X, $bounds.Y, 0, 0, $bounds.Size)
    $gfx.Dispose()

    $finalBmp = $bmp
    if ($bmp.Width -gt 1280) {
        $newH = [int]($bmp.Height * (1280.0 / $bmp.Width))
        $finalBmp = New-Object System.Drawing.Bitmap($bmp, 1280, $newH)
        $bmp.Dispose()
    }

    $enc = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' }
    $ep  = New-Object System.Drawing.Imaging.EncoderParameters(1)
    $ep.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter([System.Drawing.Imaging.Encoder]::Quality, [long]75)

    $ms = New-Object System.IO.MemoryStream
    $finalBmp.Save($ms, $enc, $ep)
    $finalBmp.Dispose()
    $b64 = [Convert]::ToBase64String($ms.ToArray())
    $ms.Dispose()
    return $b64
}

function New-SynthPcm24kBase64 {
    param([double]$FreqHz = 523.25, [int]$DurationMs = 160)
    $sampleRate = 24000
    $samples = [int]($sampleRate * ($DurationMs / 1000.0))
    $bytes = New-Object byte[] ($samples * 2)
    for ($i = 0; $i -lt $samples; $i++) {
        $t = $i / [double]$sampleRate
        $env = 1.0
        if ($i -lt 480) { $env = $i / 480.0 }
        elseif ($i -gt ($samples - 720)) { $env = ($samples - $i) / 720.0 }
        $val = ([Math]::Sin(2.0 * [Math]::PI * $FreqHz * $t) * 0.6 +
                [Math]::Sin(2.0 * [Math]::PI * ($FreqHz * 1.5) * $t) * 0.25) * 4200.0 * $env
        $s = [int16][Math]::Max(-32767, [Math]::Min(32767, [int]$val))
        $bytes[$i * 2]     = [byte]($s -band 0xFF)
        $bytes[$i * 2 + 1] = [byte](($s -shr 8) -band 0xFF)
    }
    return [Convert]::ToBase64String($bytes)
}

function Test-ToolApproval {
    param([string]$ToolName, [string]$Detail)
    if ($script:PermissionMode -eq 'autopilot' -or $script:AllowAllThisTurn) { return $true }
    Clear-PromptLine
    Write-Host "`n[Approval] $ToolName -> $Detail" -ForegroundColor Yellow
    Write-Host "Action? [a]llow / [w]allow all this turn / [d]eny: " -ForegroundColor Yellow -NoNewline
    while ($true) {
        $k = [Console]::ReadKey($true)
        $c = ([string]$k.KeyChar).ToLowerInvariant()
        if ($k.Key -eq [ConsoleKey]::Enter -or $c -eq 'a' -or $c -eq 'y') { Write-Host ' [allowed]' -ForegroundColor Green; return $true }
        if ($c -eq 'w') { $script:AllowAllThisTurn = $true; Write-Host ' [allowed all]' -ForegroundColor Green; return $true }
        if ($k.Key -eq [ConsoleKey]::Escape -or $c -eq 'd' -or $c -eq 'n') { Write-Host ' [denied]' -ForegroundColor Red; return $false }
    }
}

# ==============================================================================
# 3. TOOL DECLARATIONS & EXECUTOR
# ==============================================================================
$functionDeclarations = @(
    @{
        name        = "take_screenshot"
        description = "Captures an in-memory JPEG screenshot of the Windows desktop (zero disk writes) and sends it for visual inspection."
        parameters  = @{ type = "object"; properties = @{} }
    },
    @{
        name        = "get_current_datetime"
        description = "Returns the current local date, time, and timezone."
        parameters  = @{ type = "object"; properties = @{} }
    },
    @{
        name        = "run_powershell"
        description = "Execute a Windows PowerShell command locally (use PowerShell syntax, never Bash)."
        parameters  = @{ type = "object"; properties = @{ command = @{ type = "string"; description = "PowerShell command to execute." } }; required = @("command") }
    },
    @{
        name        = "edit_file"
        description = "Replace exact text inside an existing file."
        parameters  = @{ type = "object"; properties = @{ path = @{ type = "string" }; old_str = @{ type = "string" }; new_str = @{ type = "string" } }; required = @("path", "old_str", "new_str") }
    },
    @{
        name        = "quick_web"
        description = "Fast live web lookup: weather (wttr.in), public-ip (api.ipify.org), or cheatsheet (cht.sh)."
        parameters  = @{ type = "object"; properties = @{ action = @{ type = "string" }; query = @{ type = "string" } }; required = @("action") }
    },
    @{
        name        = "get_tool_output"
        description = "Read a slice of a large tool output cached in RAM."
        parameters  = @{ type = "object"; properties = @{ id = @{ type = "string" }; start = @{ type = "integer" }; length = @{ type = "integer" } }; required = @("id") }
    }
)

function Invoke-LiveTool {
    param([string]$Name, $ToolArgs, $WsClient)
    switch ($Name) {
        'take_screenshot' {
            try {
                $b64 = Get-ScreenJpegBase64
                if ($script:CurrentEndpoint.Mode -ne 'offline') {
                    $mediaMsg = @{ realtimeInput = @{ mediaChunks = @( @{ mimeType = 'image/jpeg'; data = $b64 } ) } }
                    $WsClient.SendJson(($mediaMsg | ConvertTo-Json -Depth 10 -Compress))
                }
                $lenKB = [Math]::Round(($b64.Length * 0.75) / 1024.0, 1)
                $b64 = $null
                return @{ captured = $true; size_kb = $lenKB; note = 'In-memory JPEG frame streamed (zero disk write).' }
            } catch { return @{ error = $_.Exception.Message } }
        }
        'get_current_datetime' {
            $now = [DateTimeOffset]::Now
            return @{ local_datetime = $now.ToString('yyyy-MM-dd HH:mm:ss'); day_of_week = $now.DayOfWeek.ToString(); timezone = [TimeZoneInfo]::Local.Id }
        }
        'run_powershell' {
            $cmd = [string]$ToolArgs.command
            if (-not (Test-ToolApproval -ToolName 'run_powershell' -Detail $cmd)) {
                return @{ approved = $false; output = 'DENIED by user.' }
            }
            try {
                $raw = Invoke-Expression $cmd *>&1 | Out-String
                $trimmed = Save-RamToolOutput -Name 'run_powershell' -Text $raw
                return @{ approved = $true; output = $trimmed }
            } catch { return @{ approved = $true; error = $_.Exception.Message } }
        }
        'edit_file' {
            $p = [string]$ToolArgs.path; $old = [string]$ToolArgs.old_str; $new = [string]$ToolArgs.new_str
            if (-not (Test-ToolApproval -ToolName 'edit_file' -Detail "Edit $p")) {
                return @{ approved = $false; output = 'DENIED by user.' }
            }
            if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return @{ error = "File not found: $p" } }
            $txt = Get-Content -LiteralPath $p -Raw -Encoding UTF8
            if (-not $txt.Contains($old)) { return @{ error = "old_str not found in $p" } }
            $txt = $txt.Replace($old, $new)
            [System.IO.File]::WriteAllText((Resolve-Path -LiteralPath $p).Path, $txt, (New-Object System.Text.UTF8Encoding($false)))
            return @{ approved = $true; edited = $p }
        }
        'quick_web' {
            $act = [string]$ToolArgs.action; $q = [string]$ToolArgs.query
            $url = switch ($act) {
                'weather'    { if ($q.Trim()) { 'https://wttr.in/' + [Uri]::EscapeDataString($q.Trim()) + '?format=3' } else { 'https://wttr.in/?format=3' } }
                'public-ip'  { 'https://api.ipify.org' }
                'cheatsheet' { if ($q.Trim()) { 'https://cht.sh/' + [Uri]::EscapeDataString($q.Trim()) } else { 'https://cht.sh/' } }
                default      { return @{ error = "Unknown action: $act" } }
            }
            try {
                $res = (Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 15).Content
                return @{ result = (Save-RamToolOutput -Name 'quick_web' -Text ([string]$res)) }
            } catch { return @{ error = $_.Exception.Message } }
        }
        'get_tool_output' {
            $id = [string]$ToolArgs.id
            if (-not $script:RamToolMemory.ContainsKey($id)) { return @{ error = "Unknown RAM id '$id'" } }
            $full = [string]$script:RamToolMemory[$id]
            $st = if ($null -ne $ToolArgs.start) { [int]$ToolArgs.start } else { 0 }
            $ln = if ($null -ne $ToolArgs.length) { [int]$ToolArgs.length } else { 4000 }
            if ($st -ge $full.Length) { return @{ id = $id; chunk = ''; more = $false } }
            $take = [Math]::Min($ln, $full.Length - $st)
            return @{ id = $id; total = $full.Length; start = $st; more = ($st + $take -lt $full.Length); chunk = $full.Substring($st, $take) }
        }
        default { return @{ error = "Unknown tool: $Name" } }
    }
}

# ==============================================================================
# 4. CONSOLE LINE EDITOR + REAL TAB COMPLETION (WIN7 CMD.EXE COMPATIBLE)
# ==============================================================================
$script:DotCommands = @(
    '.help', '.new', '.clear', '.sessions', '.switch',
    '.model', '.voice', '.auth', '.mode',
    '.shot', '.file', '.text', '.cd',
    '.ask', '.autopilot', '.grounding', '.demo')
$script:CommandsWithArgs = @('.switch', '.model', '.voice', '.auth', '.file', '.text', '.cd', '.shot')
$script:KnownModels = @(
    'models/gemini-live-1',
    'models/gemini-2.5-flash-preview-native-audio-dialog',
    'models/gemini-live-2.5-flash-preview',
    'models/gemini-2.0-flash-live-001'
)
$script:KnownVoices = @('Sulafat', 'Aoede', 'Charon', 'Fenrir', 'Kore', 'Puck', 'Leda', 'Orus', 'Zephyr')

function Get-PromptText {
    $tag = if ($script:CurrentEndpoint.Mode -eq 'offline') { "$($script:ActiveSessionId)|demo" } else { "$($script:ActiveSessionId)|$($script:CurrentEndpoint.Mode)" }
    return "[$tag] you> "
}

function Clear-PromptLine {
    if (-not $script:PromptDrawn) { return }
    $bw = [Math]::Max(20, [Console]::BufferWidth)
    $bh = [Math]::Max(10, [Console]::BufferHeight)
    $row = [Math]::Min($bh - 1, [Math]::Max(0, $script:PromptRow))
    [Console]::SetCursorPosition(0, $row)
    if ($script:LastDrawnLen -gt 0) {
        [Console]::Write((' ' * $script:LastDrawnLen))
        [Console]::SetCursorPosition(0, $row)
    }
    $script:PromptDrawn = $false
    $script:LastDrawnLen = 0
}

function Redraw-Prompt {
    $p = Get-PromptText
    $full = $p + $script:InputBuf
    $bw = [Math]::Max(20, [Console]::BufferWidth)
    $bh = [Math]::Max(10, [Console]::BufferHeight)

    if (-not $script:PromptDrawn) {
        if ([Console]::CursorLeft -ne 0) { [Console]::WriteLine('') }
        $script:PromptRow = [Console]::CursorTop
        $script:PromptDrawn = $true
        $script:LastDrawnLen = 0
    }

    $startRow = [Math]::Min($bh - 1, [Math]::Max(0, $script:PromptRow))
    [Console]::SetCursorPosition(0, $startRow)

    $oldFg = [Console]::ForegroundColor
    [Console]::ForegroundColor = [ConsoleColor]::Green
    [Console]::Write($p)
    [Console]::ForegroundColor = [ConsoleColor]::Gray
    [Console]::Write($script:InputBuf)
    [Console]::ForegroundColor = $oldFg

    $pad = [Math]::Max(0, $script:LastDrawnLen - $full.Length)
    if ($pad -gt 0) { [Console]::Write((' ' * $pad)) }

    $totalDrawn = [Math]::Max($full.Length, $script:LastDrawnLen)
    $rowsOccupied = [int][Math]::Floor([Math]::Max(0, $totalDrawn) / $bw)
    if (($startRow + $rowsOccupied) -ge $bh) {
        $overflow = ($startRow + $rowsOccupied) - ($bh - 1)
        $script:PromptRow = [Math]::Max(0, $startRow - $overflow)
    }

    $script:LastDrawnLen = $full.Length
    $cursorOffset = $p.Length + $script:CursorPos
    $tRow = [Math]::Min($bh - 1, [Math]::Max(0, $script:PromptRow + [int][Math]::Floor($cursorOffset / $bw)))
    $tCol = [Math]::Min($bw - 1, [Math]::Max(0, $cursorOffset % $bw))
    [Console]::SetCursorPosition($tCol, $tRow)
}

function Reset-TabState {
    $script:TabMatches = @()
    $script:TabIdx = -1
    $script:TabPrefix = ''
    $script:TabSuffix = ''
}

function Get-LongestCommonPrefix {
    param([string[]]$Items)
    if (-not $Items -or $Items.Count -eq 0) { return '' }
    $prefix = $Items[0]
    for ($i = 1; $i -lt $Items.Count; $i++) {
        $s = $Items[$i]
        $len = [Math]::Min($prefix.Length, $s.Length)
        $j = 0
        while ($j -lt $len -and [Char]::ToLowerInvariant($prefix[$j]) -eq [Char]::ToLowerInvariant($s[$j])) { $j++ }
        $prefix = $prefix.Substring(0, $j)
        if ($prefix.Length -eq 0) { break }
    }
    return $prefix
}

function Get-PathCompletions {
    param([string]$Typed, [bool]$DirsOnly = $false)
    $raw = $Typed.Trim('"').Trim("'")
    $expanded = if ($raw -eq '~') { "$HOME\" } elseif ($raw.StartsWith('~\') -or $raw.StartsWith('~/')) { Join-Path $HOME $raw.Substring(2) } else { $raw }

    $lastSlash = $expanded.LastIndexOfAny([char[]]@('\', '/'))
    $rawLastSlash = $raw.LastIndexOfAny([char[]]@('\', '/'))
    if ($lastSlash -ge 0) {
        $dirPartDisk = $expanded.Substring(0, $lastSlash + 1)
        $dirPartShow = if ($rawLastSlash -ge 0) { $raw.Substring(0, $rawLastSlash + 1) } else { $dirPartDisk }
        $leaf = $expanded.Substring($lastSlash + 1)
        $searchDir = if ([IO.Path]::IsPathRooted($dirPartDisk)) { $dirPartDisk } else { Join-Path (Get-Location).Path $dirPartDisk }
    } else {
        $dirPartShow = ''
        $leaf = $expanded
        $searchDir = (Get-Location).Path
    }

    if (-not (Test-Path -LiteralPath $searchDir -PathType Container)) { return @() }
    $items = @(Get-ChildItem -LiteralPath $searchDir -Force -ErrorAction SilentlyContinue |
        Where-Object {
            (-not $DirsOnly -or $_.PSIsContainer) -and
            $_.Name.StartsWith($leaf, [StringComparison]::OrdinalIgnoreCase)
        } |
        Sort-Object @{ Expression = { -not $_.PSIsContainer } }, Name)

    $out = New-Object System.Collections.Generic.List[string]
    foreach ($it in $items) {
        $c = $dirPartShow + $it.Name + $(if ($it.PSIsContainer) { '\' } else { '' })
        if ($c -match '\s') { $c = '"' + $c + '"' }
        [void]$out.Add($c)
    }
    return @($out.ToArray())
}

function Invoke-TabComplete {
    param([bool]$Reverse = $false)

    # Cycle existing match set if user pressed Tab repeatedly
    if ($script:TabMatches.Count -gt 1) {
        if ($Reverse) {
            $script:TabIdx = ($script:TabIdx - 1 + $script:TabMatches.Count) % $script:TabMatches.Count
        } else {
            $script:TabIdx = ($script:TabIdx + 1) % $script:TabMatches.Count
        }
        $choice = $script:TabMatches[$script:TabIdx]
        $script:InputBuf = $script:TabPrefix + $choice + $script:TabSuffix
        $script:CursorPos = ($script:TabPrefix + $choice).Length
        Redraw-Prompt
        return
    }

    $left  = $script:InputBuf.Substring(0, $script:CursorPos)
    $right = $script:InputBuf.Substring($script:CursorPos)
    $prefix = ''
    $matches = @()

    if ($left -match '^(\.\S*)$') {
        $typed = $Matches[1]
        $matches = @($script:DotCommands | Where-Object { $_.StartsWith($typed, [StringComparison]::OrdinalIgnoreCase) } | Sort-Object)
        if ($matches.Count -eq 1 -and ($script:CommandsWithArgs -contains $matches[0]) -and -not $right.StartsWith(' ')) {
            $matches = @($matches[0] + ' ')
        }
    }
    elseif ($left -match '^(\.(?:file|text)\s+)(.*)$') {
        $prefix = $Matches[1]; $matches = Get-PathCompletions -Typed $Matches[2] -DirsOnly $false
    }
    elseif ($left -match '^(\.cd\s+)(.*)$') {
        $prefix = $Matches[1]; $matches = Get-PathCompletions -Typed $Matches[2] -DirsOnly $true
    }
    elseif ($left -match '^(\.model\s+)(.*)$') {
        $prefix = $Matches[1]; $q = $Matches[2].Trim()
        $matches = @($script:KnownModels | Where-Object { $_.IndexOf($q, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
    }
    elseif ($left -match '^(\.voice\s+)(.*)$') {
        $prefix = $Matches[1]; $q = $Matches[2].Trim()
        $matches = @($script:KnownVoices | Where-Object { $_.StartsWith($q, [StringComparison]::OrdinalIgnoreCase) })
    }
    elseif ($left -match '^(\.switch\s+)(.*)$') {
        $prefix = $Matches[1]; $q = $Matches[2].Trim()
        $matches = @($script:Sessions.Keys | Where-Object { $_.StartsWith($q, [StringComparison]::OrdinalIgnoreCase) })
    }
    elseif ($left -match '^(\.auth\s+)(.*)$') {
        $prefix = $Matches[1]; $q = $Matches[2].Trim()
        $matches = @(@('auto', 'apikey', 'oauth', 'ephemeral', 'vertex', 'custom', 'offline') | Where-Object { $_.StartsWith($q, [StringComparison]::OrdinalIgnoreCase) })
    }
    elseif ($left -match '^(!\s*)(.*)$') {
        $prefix = $Matches[1]; $q = $Matches[2]
        if ($q -notmatch '\s') {
            $pathHits = Get-PathCompletions -Typed $q -DirsOnly $false
            $cmdHits = @(Get-Command ($q + '*') -ErrorAction SilentlyContinue | Select-Object -First 15 -ExpandProperty Name)
            $matches = @((@($pathHits) + @($cmdHits)) | Select-Object -Unique)
        }
    }

    if ($matches.Count -eq 0) { return }

    if ($matches.Count -eq 1) {
        $script:InputBuf = $prefix + $matches[0] + $right
        $script:CursorPos = ($prefix + $matches[0]).Length
        Reset-TabState
        Redraw-Prompt
        return
    }

    # Multiple matches: show candidate list above prompt, apply longest common prefix or first item, and enable Tab cycling
    $script:TabPrefix  = $prefix
    $script:TabSuffix  = $right
    $script:TabMatches = $matches
    $lcp = Get-LongestCommonPrefix -Items $matches

    Clear-PromptLine
    $preview = ($matches | Select-Object -First 24) -join '  '
    if ($matches.Count -gt 24) { $preview += "  ... (+$($matches.Count - 24) more)" }
    Write-Host $preview -ForegroundColor DarkGray

    $typedToken = $left.Substring($prefix.Length)
    if ($lcp.Length -gt $typedToken.Length) {
        $script:TabIdx = -1
        $script:InputBuf = $prefix + $lcp + $right
        $script:CursorPos = ($prefix + $lcp).Length
    } else {
        $script:TabIdx = 0
        $script:InputBuf = $prefix + $matches[0] + $right
        $script:CursorPos = ($prefix + $matches[0]).Length
    }
    Redraw-Prompt
}

# ==============================================================================
# 5. ENDPOINT RESOLUTION & ISOLATED SERVER SESSIONS
# ==============================================================================
function Resolve-LiveEndpoint {
    $mode = $script:AuthMode
    $apiKey = if ($env:GEMINI_API_KEY) { $env:GEMINI_API_KEY } else { $env:GEMINI_API }
    $oauthToken = if ($env:GOOGLE_ACCESS_TOKEN) { $env:GOOGLE_ACCESS_TOKEN } elseif ($env:GEMINI_OAUTH_TOKEN) { $env:GEMINI_OAUTH_TOKEN } else { '' }
    $ephemToken = $env:GEMINI_EPHEMERAL_TOKEN

    if ($mode -eq 'auto') {
        if (-not [string]::IsNullOrWhiteSpace($script:WsUrl)) { $mode = 'custom' }
        elseif (-not [string]::IsNullOrWhiteSpace($apiKey)) { $mode = 'apikey' }
        elseif (-not [string]::IsNullOrWhiteSpace($ephemToken)) { $mode = 'ephemeral' }
        elseif (-not [string]::IsNullOrWhiteSpace($oauthToken)) { $mode = 'oauth' }
        else { $mode = 'offline' }
    }

    switch ($mode) {
        'apikey' {
            if ([string]::IsNullOrWhiteSpace($apiKey)) { throw "AuthMode 'apikey' requires `$env:GEMINI_API_KEY (or `$env:GEMINI_API)." }
            return @{
                Mode = 'apikey'; Host = 'generativelanguage.googleapis.com'; Port = 443; UseTls = $true
                Path = "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?key=$apiKey"
                Bearer = ''; ModelId = $script:LiveModel
            }
        }
        'ephemeral' {
            if ([string]::IsNullOrWhiteSpace($ephemToken)) { throw "AuthMode 'ephemeral' requires `$env:GEMINI_EPHEMERAL_TOKEN." }
            return @{
                Mode = 'ephemeral'; Host = 'generativelanguage.googleapis.com'; Port = 443; UseTls = $true
                Path = "/ws/google.ai.generativelanguage.v1alpha.GenerativeService.BidiGenerateContentConstrained?access_token=$ephemToken"
                Bearer = ''; ModelId = $script:LiveModel
            }
        }
        'oauth' {
            if ([string]::IsNullOrWhiteSpace($oauthToken)) {
                if (Get-Command gcloud -ErrorAction SilentlyContinue) {
                    $oauthToken = (& gcloud auth print-access-token 2>$null | Out-String).Trim()
                }
            }
            if ([string]::IsNullOrWhiteSpace($oauthToken)) { throw "AuthMode 'oauth' requires `$env:GOOGLE_ACCESS_TOKEN or 'gcloud auth print-access-token'." }
            return @{
                Mode = 'oauth'; Host = 'generativelanguage.googleapis.com'; Port = 443; UseTls = $true
                Path = "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
                Bearer = $oauthToken; ModelId = $script:LiveModel
            }
        }
        'vertex' {
            if ([string]::IsNullOrWhiteSpace($oauthToken) -and (Get-Command gcloud -ErrorAction SilentlyContinue)) {
                $oauthToken = (& gcloud auth print-access-token 2>$null | Out-String).Trim()
            }
            if ([string]::IsNullOrWhiteSpace($oauthToken)) { throw "AuthMode 'vertex' requires `$env:GOOGLE_ACCESS_TOKEN or gcloud login." }
            if ([string]::IsNullOrWhiteSpace($script:VertexProject)) { throw "AuthMode 'vertex' requires -VertexProject or `$env:GOOGLE_CLOUD_PROJECT." }
            $shortModel = $script:LiveModel -replace '^models/', ''
            return @{
                Mode = 'vertex'; Host = "$($script:VertexLocation)-aiplatform.googleapis.com"; Port = 443; UseTls = $true
                Path = "/ws/google.cloud.aiplatform.v1beta1.LlmBidiService/BidiGenerateContent"
                Bearer = $oauthToken
                ModelId = "projects/$($script:VertexProject)/locations/$($script:VertexLocation)/publishers/google/models/$shortModel"
            }
        }
        'custom' {
            if ([string]::IsNullOrWhiteSpace($script:WsUrl)) { throw "AuthMode 'custom' requires -WsUrl (e.g. ws://127.0.0.1:8765/ws)." }
            $u = [Uri]$script:WsUrl
            $tls = ($u.Scheme -eq 'wss')
            $port = if ($u.IsDefaultPort) { if ($tls) { 443 } else { 80 } } else { $u.Port }
            return @{
                Mode = 'custom'; Host = $u.Host; Port = $port; UseTls = $tls
                Path = $u.PathAndQuery; Bearer = $oauthToken; ModelId = $script:LiveModel
            }
        }
        default {
            return @{ Mode = 'offline'; Host = 'localhost'; Port = 0; UseTls = $false; Path = ''; Bearer = ''; ModelId = $script:LiveModel }
        }
    }
}

function Send-LiveSetup {
    param($WsClient, $Endpoint, [string]$ResumeHandle = '')

    $liveTools = New-Object System.Collections.Generic.List[object]
    if ($script:EnableGrounding) { [void]$liveTools.Add(@{ googleSearch = @{} }) }
    [void]$liveTools.Add(@{ functionDeclarations = $functionDeclarations })

    $setupInner = [ordered]@{
        model = $Endpoint.ModelId
        generationConfig = @{
            responseModalities = @('AUDIO')
            speechConfig = @{
                voiceConfig = @{
                    prebuiltVoiceConfig = @{ voiceName = $script:VoiceName }
                }
            }
        }
        systemInstruction = @{
            parts = @( @{ text = $SYSTEM_PROMPT } )
        }
        outputAudioTranscription = @{}
        contextWindowCompression = @{
            triggerTokens = 104857
            slidingWindow = @{ targetTokens = 52428 }
        }
        tools = @($liveTools.ToArray())
    }
    if ($script:EnableSessionResumption) {
        if (-not [string]::IsNullOrWhiteSpace($ResumeHandle)) {
            $setupInner['sessionResumption'] = @{ handle = $ResumeHandle }
        } else {
            $setupInner['sessionResumption'] = @{}
        }
    }

    $WsClient.SendJson((@{ setup = $setupInner } | ConvertTo-Json -Depth 25 -Compress))
}

function Start-LiveSession {
    param([string]$SwitchToId = '')

    if ($null -ne $script:Ws) {
        $script:Ws.Dispose()
        $script:Ws = $null
    }
    $script:RamToolMemory.Clear()
    $script:AllowAllThisTurn = $false
    $script:CurrentEndpoint = Resolve-LiveEndpoint

    $resumeHandle = ''
    if (-not [string]::IsNullOrWhiteSpace($SwitchToId) -and $script:Sessions.Contains($SwitchToId)) {
        $script:ActiveSessionId = $SwitchToId
        $resumeHandle = [string]$script:Sessions[$SwitchToId].Handle
    } else {
        $script:SessionCounter++
        $sid = "s$($script:SessionCounter)"
        $script:Sessions[$sid] = @{
            Id             = $sid
            Created        = (Get-Date).ToString('HH:mm:ss')
            Turns          = 0
            Handle         = ''
            Model          = $script:LiveModel
            Voice          = $script:VoiceName
            OfflineHistory = New-Object System.Collections.Generic.List[string]
        }
        $script:ActiveSessionId = $sid
    }

    $script:Ws = New-Object GemmaLiveClientA
    if ($script:CurrentEndpoint.Mode -eq 'offline') {
        $script:Ws.InitAudioOnly()
        $actionLabel = if ($SwitchToId) { "Resumed isolated DEMO session '$($script:ActiveSessionId)'" } else { "Started NEW isolated DEMO session '$($script:ActiveSessionId)'" }
        Write-Host "`n[$actionLabel | Zero-API Offline Preview | Voice: $($script:VoiceName)]" -ForegroundColor Yellow
        $script:Ws.EnqueueSimulatedJson((@{ setupComplete = @{} } | ConvertTo-Json -Compress))
        return
    }

    $ep = $script:CurrentEndpoint
    $actionText = if ($resumeHandle) { "Resuming session '$($script:ActiveSessionId)'" } else { "Connecting NEW server session '$($script:ActiveSessionId)'" }
    Write-Host "`n$actionText ($($ep.Mode) | $($ep.ModelId) | Voice: $($script:VoiceName))..." -ForegroundColor Cyan
        [string]$h = $ep.Host
    [int]$p = $ep.Port
    [bool]$t = $ep.UseTls
    [string]$path = $ep.Path
    [string]$bearer = $ep.Bearer
    $script:Ws.Connect($h, $p, $t, $path, $bearer)
    Send-LiveSetup -WsClient $script:Ws -Endpoint $ep -ResumeHandle $resumeHandle
}

function Invoke-OfflineDemoTurn {
    param([string]$UserText, $WsClient)
    $sess = $script:Sessions[$script:ActiveSessionId]
    [void]$sess.OfflineHistory.Add($UserText)

    # Play two short 24kHz PCM chimes via WinMM to validate audio pipeline
    $WsClient.EnqueueAudioBase64((New-SynthPcm24kBase64 -FreqHz 523.25 -DurationMs 90))
    $WsClient.EnqueueAudioBase64((New-SynthPcm24kBase64 -FreqHz 659.25 -DurationMs 120))

    $lower = $UserText.ToLowerInvariant()
    if ($lower -match 'time|date|clock') {
        $WsClient.EnqueueSimulatedJson((@{ toolCall = @{ functionCalls = @( @{ id = 'demo_1'; name = 'get_current_datetime'; args = @{} } ) } } | ConvertTo-Json -Depth 8 -Compress))
        return
    }
    if ($lower -match 'screen|shot|look') {
        $WsClient.EnqueueSimulatedJson((@{ toolCall = @{ functionCalls = @( @{ id = 'demo_2'; name = 'take_screenshot'; args = @{} } ) } } | ConvertTo-Json -Depth 8 -Compress))
        return
    }

    $prevCount = $sess.OfflineHistory.Count - 1
    $reply = if ($lower -match 'remember|memory|earlier|before') {
        if ($prevCount -le 0) {
            "[Offline Demo | $($script:ActiveSessionId)] Fresh isolated session: I have 0 prior turns from earlier sessions. Nothing leaked across .new/.clear!"
        } else {
            "[Offline Demo | $($script:ActiveSessionId)] I remember $prevCount earlier turn(s) in THIS session only (last: '$($sess.OfflineHistory[$prevCount - 1])')."
        }
    } else {
        "[Offline Demo | $($script:ActiveSessionId) | turn $($sess.Turns)] Received: `"$UserText`". (24kHz WinMM audio chime played; try 'what time is it', 'look at my screen', '.new', '.clear', '.switch', or set GEMINI_API_KEY / GOOGLE_ACCESS_TOKEN for live Google inference.)"
    }

    foreach ($chunk in @($reply -split '(?<=\s)')) {
        if ($chunk) {
            $WsClient.EnqueueSimulatedJson((@{ serverContent = @{ outputTranscription = @{ text = $chunk } } } | ConvertTo-Json -Depth 8 -Compress))
        }
    }
    $WsClient.EnqueueSimulatedJson((@{ serverContent = @{ turnComplete = $true } } | ConvertTo-Json -Depth 8 -Compress))
}

function Show-Help {
    Clear-PromptLine
    Write-Host @"

Commands (Tab / Shift+Tab to autocomplete):
  .new              Start a brand-new SEPARATE server session (keeps scrollback)
  .clear            Clear screen, RAM cache, AND start a brand-new server session
  .sessions         List all sessions & server resumption handles
  .switch <id>      Switch back to an earlier session (e.g. .switch s1)
  .model <name>     Switch Live model & reconnect (Tab completes known models)
  .voice <name>     Switch voice & reconnect (Tab completes voices)
  .auth <mode>      Switch auth: auto | apikey | oauth | ephemeral | vertex | custom | offline
  .file / .text <p> Send a local file into the session (Tab completes paths)
  .shot [prompt]    Send zero-disk in-memory desktop screenshot
  .cd <dir>         Change local working directory
  .ask / .autopilot Toggle tool approval mode
  .grounding        Toggle Google Search grounding
  .demo             Switch immediately to Zero-API Offline Demo preview
  !<cmd>            Run a local PowerShell command directly
  .q                Quit
"@ -ForegroundColor DarkCyan
}

# ==============================================================================
# 6. MAIN LIVE SESSION LOOP
# ==============================================================================
$script:Ws = $null
try {
    Start-LiveSession
    Write-Host "Ready! Type '.help' or press '.' + Tab to explore commands. (.q to quit)`n" -ForegroundColor Green
    Redraw-Prompt

    while ($null -ne $script:Ws -and $script:Ws.IsConnected) {
        $rawMsg = $null
        while ($script:Ws.TryDequeueMessage([ref]$rawMsg)) {
            $evt = $rawMsg | ConvertFrom-Json

            if ($null -ne $evt.setupComplete) {
                Clear-PromptLine
                Write-Host "[Setup complete | Session: $($script:ActiveSessionId) | Mode: $($script:CurrentEndpoint.Mode)]" -ForegroundColor Green
                Redraw-Prompt
            }

            if ($null -ne $evt.sessionResumptionUpdate) {
                $nh = [string]$evt.sessionResumptionUpdate.newHandle
                if (-not [string]::IsNullOrWhiteSpace($nh) -and $script:Sessions.Contains($script:ActiveSessionId)) {
                    $script:Sessions[$script:ActiveSessionId].Handle = $nh
                }
            }

            if ($null -ne $evt.serverContent) {
                $sc = $evt.serverContent
                if ($sc.interrupted) {
                    $script:Ws.InterruptAudio()
                    Clear-PromptLine
                    Write-Host "[Interrupted]" -ForegroundColor DarkYellow
                }
                if ($null -ne $sc.modelTurn -and $null -ne $sc.modelTurn.parts) {
                    foreach ($p in @($sc.modelTurn.parts)) {
                        if ($null -ne $p.inlineData -and $p.inlineData.mimeType -like 'audio/pcm*') {
                            $script:Ws.EnqueueAudioBase64([string]$p.inlineData.data)
                        }
                    }
                }
                if ($null -ne $sc.outputTranscription -and -not [string]::IsNullOrEmpty([string]$sc.outputTranscription.text)) {
                    Clear-PromptLine
                    Write-Host ([string]$sc.outputTranscription.text) -ForegroundColor Cyan -NoNewline
                }
                if ($sc.turnComplete) {
                    if ([Console]::CursorLeft -ne 0) { Write-Host '' }
                    Redraw-Prompt
                }
            }

            if ($null -ne $evt.toolCall -and $null -ne $evt.toolCall.functionCalls) {
                Clear-PromptLine
                $fnResponses = New-Object System.Collections.Generic.List[object]
                foreach ($call in @($evt.toolCall.functionCalls)) {
                    $tName = [string]$call.name
                    Write-Host "[Tool: $tName]" -ForegroundColor Yellow
                    $tRes = Invoke-LiveTool -Name $tName -ToolArgs $call.args -WsClient $script:Ws
                    [void]$fnResponses.Add(@{ id = [string]$call.id; name = $tName; response = $tRes })
                }
                if ($script:CurrentEndpoint.Mode -eq 'offline') {
                    $summary = ($fnResponses | ForEach-Object { "$($_.name) => $($_.response | ConvertTo-Json -Compress)" }) -join '; '
                    $script:Ws.EnqueueSimulatedJson((@{ serverContent = @{ outputTranscription = @{ text = "[Offline Demo tool result] $summary" } } } | ConvertTo-Json -Depth 8 -Compress))
                    $script:Ws.EnqueueSimulatedJson((@{ serverContent = @{ turnComplete = $true } } | ConvertTo-Json -Depth 8 -Compress))
                } else {
                    $script:Ws.SendJson((@{ toolResponse = @{ functionResponses = @($fnResponses.ToArray()) } } | ConvertTo-Json -Depth 20 -Compress))
                    Redraw-Prompt
                }
            }
        }

        while ([Console]::KeyAvailable) {
            $k = [Console]::ReadKey($true)

            if ($k.Key -eq [ConsoleKey]::Tab) {
                $isShift = ($k.Modifiers -band [ConsoleModifiers]::Shift) -ne 0
                Invoke-TabComplete -Reverse $isShift
                continue
            }
            Reset-TabState

            if ($k.Key -eq [ConsoleKey]::Enter) {
                Clear-PromptLine
                Write-Host "$(Get-PromptText)$($script:InputBuf)" -ForegroundColor DarkGray
                $text = $script:InputBuf.Trim()
                if (-not [string]::IsNullOrWhiteSpace($text)) {
                    if ($script:History.Count -eq 0 -or $script:History[$script:History.Count - 1] -ne $text) {
                        [void]$script:History.Add($text)
                    }
                }
                $script:HistIdx = $script:History.Count
                $script:InputBuf = ''
                $script:CursorPos = 0
                $script:AllowAllThisTurn = $false

                if ($text -eq '.q') { return }
                if ($text -eq '.help') { Show-Help; Redraw-Prompt; continue }
                if ($text -eq '.clear') {
                    Clear-Host
                    Start-LiveSession
                    Redraw-Prompt
                    continue
                }
                if ($text -eq '.new') {
                    Start-LiveSession
                    Redraw-Prompt
                    continue
                }
                if ($text -eq '.sessions') {
                    Write-Host "`nSessions:" -ForegroundColor Cyan
                    foreach ($kv in $script:Sessions.GetEnumerator()) {
                        $s = $kv.Value
                        $mark = if ($s.Id -eq $script:ActiveSessionId) { '*' } else { ' ' }
                        $hShort = if ($s.Handle) { $s.Handle.Substring(0, [Math]::Min(14, $s.Handle.Length)) + '...' } else { '(none)' }
                        Write-Host ("  $mark {0,-4} | {1} | turns={2,-3} | handle={3} | {4}" -f $s.Id, $s.Created, $s.Turns, $hShort, $s.Model)
                    }
                    Redraw-Prompt; continue
                }
                if ($text -match '^\.switch\s+(\S+)$') {
                    $targetId = $Matches[1].Trim()
                    if (-not $script:Sessions.Contains($targetId)) {
                        Write-Host "[Unknown session '$targetId'. Use .sessions to list.]" -ForegroundColor Red
                    } elseif ($script:CurrentEndpoint.Mode -ne 'offline' -and [string]::IsNullOrWhiteSpace($script:Sessions[$targetId].Handle)) {
                        Write-Host "[Session '$targetId' has no server resumption handle; starting a fresh connection instead.]" -ForegroundColor Yellow
                        Start-LiveSession
                    } else {
                        Start-LiveSession -SwitchToId $targetId
                    }
                    Redraw-Prompt; continue
                }
                if ($text -match '^\.model\s+(.+)$') {
                    $script:LiveModel = $Matches[1].Trim()
                    Start-LiveSession
                    Redraw-Prompt; continue
                }
                if ($text -match '^\.voice\s+(.+)$') {
                    $script:VoiceName = $Matches[1].Trim()
                    Start-LiveSession
                    Redraw-Prompt; continue
                }
                if ($text -match '^\.auth\s+(\S+)$') {
                    $script:AuthMode = $Matches[1].Trim().ToLowerInvariant()
                    try { Start-LiveSession } catch { Write-Host "[Auth error]: $($_.Exception.Message)" -ForegroundColor Red; $script:AuthMode = 'offline'; Start-LiveSession }
                    Redraw-Prompt; continue
                }
                if ($text -eq '.demo') {
                    $script:AuthMode = 'offline'
                    Start-LiveSession
                    Redraw-Prompt; continue
                }

                if ($text -eq '.ask') { $script:PermissionMode = 'ask'; Write-Host '[Mode: ASK]' -ForegroundColor Cyan; Redraw-Prompt; continue }
                if ($text -eq '.autopilot') { $script:PermissionMode = 'autopilot'; Write-Host '[Mode: AUTOPILOT]' -ForegroundColor Yellow; Redraw-Prompt; continue }
                if ($text -eq '.grounding') {
                    $script:EnableGrounding = -not $script:EnableGrounding
                    Write-Host "[Grounding: $($script:EnableGrounding)] (reconnecting...)" -ForegroundColor Cyan
                    Start-LiveSession; Redraw-Prompt; continue
                }
                if ($text -match '^\.cd\s+(.+)$') {
                    $dir = $Matches[1].Trim().Trim('"').Trim("'")
                    if (Test-Path -LiteralPath $dir -PathType Container) { Set-Location -LiteralPath $dir; Write-Host "[CD: $(Get-Location)]" -ForegroundColor Green }
                    else { Write-Host "[Not found: $dir]" -ForegroundColor Red }
                    Redraw-Prompt; continue
                }
                if ($text -eq '.shot' -or $text.StartsWith('.shot ')) {
                    $promptNote = if ($text.Length -gt 5) { $text.Substring(5).Trim() } else { 'Look at my screen.' }
                    $script:Ws.InterruptAudio()
                    $script:Sessions[$script:ActiveSessionId].Turns++
                    if ($script:CurrentEndpoint.Mode -eq 'offline') {
                        $null = Get-ScreenJpegBase64
                        Invoke-OfflineDemoTurn -UserText "look at my screen: $promptNote" -WsClient $script:Ws
                    } else {
                        $b64 = Get-ScreenJpegBase64
                        $script:Ws.SendJson((@{ realtimeInput = @{ mediaChunks = @( @{ mimeType = 'image/jpeg'; data = $b64 } ) } } | ConvertTo-Json -Depth 10 -Compress))
                        $b64 = $null
                        $script:Ws.SendJson((@{ clientContent = @{ turns = @( @{ role = 'user'; parts = @( @{ text = $promptNote } ) } ); turnComplete = $true } } | ConvertTo-Json -Depth 10 -Compress))
                        Write-Host '[In-memory screenshot sent]' -ForegroundColor DarkYellow
                    }
                    continue
                }
                if ($text -eq '.text' -or $text -eq '.file') {
                    Write-Host '[Usage: .text <path> or .file <path>]' -ForegroundColor Yellow
                    Redraw-Prompt; continue
                }
                if ($text -match '^\.(?:text|file)\s+(.+)$') {
                    $fp = $Matches[1].Trim().Trim('"').Trim("'")
                    if (Test-Path -LiteralPath $fp -PathType Leaf) {
                        $rawFile = Get-Content -LiteralPath $fp -Raw -Encoding UTF8
                        $trimmedFile = Save-RamToolOutput -Name "file:$fp" -Text $rawFile
                        $script:Ws.InterruptAudio()
                        $script:Sessions[$script:ActiveSessionId].Turns++
                        if ($script:CurrentEndpoint.Mode -eq 'offline') {
                            Invoke-OfflineDemoTurn -UserText "Sent file $fp ($($rawFile.Length) chars)" -WsClient $script:Ws
                        } else {
                            $script:Ws.SendJson((@{ clientContent = @{ turns = @( @{ role = 'user'; parts = @( @{ text = "[Attached file: $fp]`n$trimmedFile" } ) } ); turnComplete = $true } } | ConvertTo-Json -Depth 10 -Compress))
                            Write-Host "[Sent $fp ($($rawFile.Length) chars)]" -ForegroundColor DarkYellow
                        }
                    } else {
                        Write-Host "[File not found: $fp]" -ForegroundColor Red
                        Redraw-Prompt
                    }
                    continue
                }
                if ($text.StartsWith('!')) {
                    $cmd = $text.Substring(1).Trim()
                    if ($cmd) { try { Invoke-Expression $cmd *>&1 | Out-String | Write-Host -ForegroundColor Gray } catch { Write-Host $_.Exception.Message -ForegroundColor Red } }
                    Redraw-Prompt; continue
                }
                if (-not [string]::IsNullOrWhiteSpace($text)) {
                    $script:Ws.InterruptAudio()
                    $script:Sessions[$script:ActiveSessionId].Turns++
                    if ($script:CurrentEndpoint.Mode -eq 'offline') {
                        Invoke-OfflineDemoTurn -UserText $text -WsClient $script:Ws
                    } else {
                        $script:Ws.SendJson((@{ clientContent = @{ turns = @( @{ role = 'user'; parts = @( @{ text = $text } ) } ); turnComplete = $true } } | ConvertTo-Json -Depth 10 -Compress))
                    }
                } else {
                    Redraw-Prompt
                }
            }
            elseif ($k.Key -eq [ConsoleKey]::LeftArrow) {
                if ($script:CursorPos -gt 0) { $script:CursorPos--; Redraw-Prompt }
            }
            elseif ($k.Key -eq [ConsoleKey]::RightArrow) {
                if ($script:CursorPos -lt $script:InputBuf.Length) { $script:CursorPos++; Redraw-Prompt }
            }
            elseif ($k.Key -eq [ConsoleKey]::Home) {
                $script:CursorPos = 0; Redraw-Prompt
            }
            elseif ($k.Key -eq [ConsoleKey]::End) {
                $script:CursorPos = $script:InputBuf.Length; Redraw-Prompt
            }
            elseif ($k.Key -eq [ConsoleKey]::UpArrow) {
                if ($script:History.Count -gt 0 -and $script:HistIdx -gt 0) {
                    $script:HistIdx--
                    $script:InputBuf = $script:History[$script:HistIdx]
                    $script:CursorPos = $script:InputBuf.Length
                    Redraw-Prompt
                }
            }
            elseif ($k.Key -eq [ConsoleKey]::DownArrow) {
                if ($script:HistIdx -lt ($script:History.Count - 1)) {
                    $script:HistIdx++
                    $script:InputBuf = $script:History[$script:HistIdx]
                } else {
                    $script:HistIdx = $script:History.Count
                    $script:InputBuf = ''
                }
                $script:CursorPos = $script:InputBuf.Length
                Redraw-Prompt
            }
            elseif ($k.Key -eq [ConsoleKey]::Escape) {
                $script:InputBuf = ''; $script:CursorPos = 0; Redraw-Prompt
            }
            elseif ($k.Key -eq [ConsoleKey]::Backspace) {
                if ($script:CursorPos -gt 0) {
                    $script:InputBuf = $script:InputBuf.Remove($script:CursorPos - 1, 1)
                    $script:CursorPos--
                    Redraw-Prompt
                }
            }
            elseif ($k.Key -eq [ConsoleKey]::Delete) {
                if ($script:CursorPos -lt $script:InputBuf.Length) {
                    $script:InputBuf = $script:InputBuf.Remove($script:CursorPos, 1)
                    Redraw-Prompt
                }
            }
            elseif (-not [Char]::IsControl($k.KeyChar)) {
                $script:InputBuf = $script:InputBuf.Insert($script:CursorPos, $k.KeyChar)
                $script:CursorPos++
                Redraw-Prompt
            }
        }

        Start-Sleep -Milliseconds 15
    }

    if ($null -ne $script:Ws -and $script:Ws.LastError) {
        Write-Host "`n[Disconnected]: $($script:Ws.LastError)" -ForegroundColor Red
    }
} finally {
    if ($null -ne $script:Ws) { $script:Ws.Dispose() }
    Write-Host "`n[Session closed]" -ForegroundColor Yellow
}


