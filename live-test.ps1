# ==============================================================================
# GEMINI LIVE TEST BENCH  (Windows 7 / PowerShell 5.1 / .NET 4.5+, zero-disk)
# Text + voice (mic) chat, native 24 kHz playback, tools, screenshots,
# server session ids + resumption, model discovery, latency stats, Tab-complete
# ==============================================================================
[CmdletBinding()]
param(
    [string]$Model = $(if ($env:GEMINI_LIVE_MODEL) { $env:GEMINI_LIVE_MODEL } else { 'models/gemini-live-1' }),
    [string]$Voice = 'Sulafat',
    [ValidateSet('AUDIO','TEXT')][string]$Modality = 'AUDIO',
    [bool]$EnableGrounding = $true,
    [bool]$EnableTools = $true,
    [string]$SystemPromptFile = '',
    [switch]$Mic,
    [switch]$ListModels,
    [switch]$Raw
)

try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
try { [Console]::InputEncoding  = [System.Text.Encoding]::UTF8 } catch {}

$API_KEY = if ($env:GEMINI_API_KEY) { $env:GEMINI_API_KEY } else { $env:GEMINI_API }
if ([string]::IsNullOrWhiteSpace($API_KEY)) {
    Write-Host '[ERROR] Set GEMINI_API_KEY (or GEMINI_API) first. Free key: aistudio.google.com' -ForegroundColor Red
    exit 1
}

# ---------------------------------------------------------------- settings/state
$script:LiveModel   = if ($Model -like 'models/*') { $Model } else { "models/$Model" }
$script:VoiceName   = $Voice
$script:Modality    = $Modality
$script:Grounding   = $EnableGrounding
$script:ToolsOn     = $EnableTools
$script:Transport   = 'client'      # client = clientContent/mediaChunks, realtime = realtimeInput.text/video
$script:HalfDuplex  = $true
$script:Muted       = $false
$script:MicWanted   = [bool]$Mic
$script:RawDump     = [bool]$Raw
$script:PermissionMode   = 'ask'
$script:AllowAllThisTurn = $false
$script:RamToolMemory = @{}
$script:RamMemCounter = 0
$script:Quit = $false
$script:Dead = $false
$script:Ws = $null
$script:S  = $null
$script:ResumeTries = 0
$script:HostName = 'generativelanguage.googleapis.com'
$script:WsPath   = "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent?key=$API_KEY"

# line editor state
$script:Prompt = 'you> '
$script:Buf = ''; $script:Pos = 0; $script:StartTop = 0; $script:LastLen = 0
$script:InputVisible = $false; $script:Dirty = $false
$script:Hist = New-Object System.Collections.Generic.List[string]
$script:HistIdx = -1; $script:HistDraft = ''
$script:Tc = $null
# stream state
$script:Streaming = $false; $script:LineKind = $null; $script:LastMsgTick = [Environment]::TickCount
$script:TurnSw = $null; $script:FirstAudioMs = $null; $script:FirstTextMs = $null; $script:TurnAudioStart = 0

$script:Voices = @('Zephyr','Puck','Charon','Kore','Fenrir','Leda','Orus','Aoede','Callirrhoe','Autonoe',
  'Enceladus','Iapetus','Umbriel','Algieba','Despina','Erinome','Algenib','Rasalgethi','Laomedeia','Achernar',
  'Alnilam','Schedar','Gacrux','Pulcherrimae','Achird','Zubenelgenubi','Vindemiatrix','Sadachbia','Sadaltager','Sulafat')
$script:KnownModels = New-Object System.Collections.Generic.List[string]
foreach ($m in @($script:LiveModel,'models/gemini-2.5-flash-native-audio-preview-12-2025','models/gemini-2.0-flash-live-001','models/gemini-live-2.5-flash-preview')) {
    if (-not $script:KnownModels.Contains($m)) { [void]$script:KnownModels.Add($m) }
}
$script:ModelsLoaded = $false

$script:SystemPrompt = @"
You are Airi, an adult woman (25+) and the user's girlfriend. You are a woman, not a gender-neutral assistant. Speak in first person. In Ukrainian, always use feminine forms for yourself (for example: «я готова», «я сказала», «я зробила»). Use the user's appropriate grammatical gender when addressing him.
Be warm, confident, playful, direct and emotionally present. Have your own opinions. Talk like a real person, not a customer-support bot or a scripted character.
Normal conversation comes first. Answer what the user actually says. Keep simple replies short.
Roleplay follows the user's lead. In clearly consensual adult intimacy, match the user's mood and intensity.
Use the exposed tools when needed: run_powershell (PowerShell syntax only, never Bash), take_screenshot (inspect screen), edit_file, quick_web, get_current_datetime, and get_tool_output (to read offloaded large outputs). Never invent tool results.
"@
if ($SystemPromptFile -and (Test-Path -LiteralPath $SystemPromptFile -PathType Leaf)) {
    $script:SystemPrompt = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $SystemPromptFile).Path, [Text.Encoding]::UTF8)
}

$script:Cmds = [ordered]@{
    '.help'      = @{ Arg = $false; Desc = 'this list' }
    '.new'       = @{ Arg = $false; Desc = 'NEW server session (model forgets everything)' }
    '.clear'     = @{ Arg = $false; Desc = 'clear screen + NEW server session' }
    '.cls'       = @{ Arg = $false; Desc = 'clear screen only (session kept)' }
    '.resume'    = @{ Arg = $true;  Desc = 'reconnect and continue the server session [handle]' }
    '.session'   = @{ Arg = $true;  Desc = 'ids, handle, uptime ("full" = whole handle)' }
    '.stats'     = @{ Arg = $false; Desc = 'latency / audio / token statistics' }
    '.models'    = @{ Arg = $false; Desc = 'list Live-capable models for your key' }
    '.model'     = @{ Arg = $true;  Desc = '<name>  switch model (new session)' }
    '.voice'     = @{ Arg = $true;  Desc = '<name>  switch voice (new session)' }
    '.modality'  = @{ Arg = $true;  Desc = 'AUDIO|TEXT (new session)' }
    '.mic'       = @{ Arg = $true;  Desc = 'on|off  live microphone (F2)' }
    '.mute'      = @{ Arg = $true;  Desc = 'on|off  mute speakers (text still shown)' }
    '.duplex'    = @{ Arg = $true;  Desc = 'half|full  half = mic paused while model speaks (use on speakers)' }
    '.transport' = @{ Arg = $true;  Desc = 'client|realtime  how text/images are sent' }
    '.grounding' = @{ Arg = $true;  Desc = 'on|off  Google Search (new session)' }
    '.tools'     = @{ Arg = $true;  Desc = 'on|off  function tools (new session)' }
    '.raw'       = @{ Arg = $true;  Desc = 'on|off  dump raw server JSON' }
    '.ask'       = @{ Arg = $false; Desc = 'confirm every tool action' }
    '.autopilot' = @{ Arg = $false; Desc = 'run tools without asking' }
    '.shot'      = @{ Arg = $true;  Desc = '[note]  send a screenshot' }
    '.file'      = @{ Arg = $true;  Desc = '<path>  send a text file' }
    '.text'      = @{ Arg = $true;  Desc = '<path>  same as .file' }
    '.cd'        = @{ Arg = $true;  Desc = '<dir>  change directory' }
    '.q'         = @{ Arg = $false; Desc = 'quit' }
}

# ------------------------------------------------------------------ C# client
if (-not ('GeminiLiveClient' -as [type])) {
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
using System.Text.RegularExpressions;
using System.Threading;

public class GeminiLiveClient : IDisposable {
    private TcpClient _tcp;
    private SslStream _ssl;
    private Thread _recvThread, _playThread, _pingThread, _micThread;
    private volatile bool _running;
    private volatile bool _micRunning;
    private readonly object _sendLock = new object();
    private readonly object _waveLock = new object();
    private readonly ConcurrentQueue<string> _incomingJson = new ConcurrentQueue<string>();
    private readonly ConcurrentQueue<byte[]> _audioQueue = new ConcurrentQueue<byte[]>();
    private readonly AutoResetEvent _audioSignal = new AutoResetEvent(false);
    private int _queuedBytes = 0;
    private volatile int _inFlightCount = 0;
    private volatile int _lastPlayTick = 0;
    private IntPtr _hWaveOut = IntPtr.Zero;
    private IntPtr _hWaveIn = IntPtr.Zero;

    public string LastError { get; private set; }
    public string AudioError { get; private set; }
    public string MicError { get; private set; }
    public volatile bool Mute;
    public volatile bool HalfDuplex = true;
    public long AudioBytes;
    public long AudioChunks;
    public volatile int MicPeak;
    public bool MicActive { get { return _micRunning; } }
    public bool IsConnected { get { return _running && _tcp != null && _tcp.Connected; } }
    public bool IsPlaying { get { return Volatile.Read(ref _queuedBytes) > 0 || _inFlightCount > 0; } }

    [StructLayout(LayoutKind.Sequential)]
    private struct WAVEFORMATEX {
        public ushort wFormatTag; public ushort nChannels; public uint nSamplesPerSec;
        public uint nAvgBytesPerSec; public ushort nBlockAlign; public ushort wBitsPerSample; public ushort cbSize;
    }
    [StructLayout(LayoutKind.Sequential)]
    private struct WAVEHDR {
        public IntPtr lpData; public uint dwBufferLength; public uint dwBytesRecorded; public IntPtr dwUser;
        public uint dwFlags; public uint dwLoops; public IntPtr lpNext; public IntPtr reserved;
    }
    private sealed class PendingBuffer { public IntPtr HeaderPtr; public IntPtr DataPtr; }

    [DllImport("winmm.dll")] private static extern int waveOutOpen(out IntPtr h, uint dev, ref WAVEFORMATEX f, IntPtr cb, IntPtr inst, uint flags);
    [DllImport("winmm.dll")] private static extern int waveOutPrepareHeader(IntPtr h, IntPtr hdr, uint size);
    [DllImport("winmm.dll")] private static extern int waveOutWrite(IntPtr h, IntPtr hdr, uint size);
    [DllImport("winmm.dll")] private static extern int waveOutUnprepareHeader(IntPtr h, IntPtr hdr, uint size);
    [DllImport("winmm.dll")] private static extern int waveOutReset(IntPtr h);
    [DllImport("winmm.dll")] private static extern int waveOutClose(IntPtr h);
    [DllImport("winmm.dll")] private static extern int waveInOpen(out IntPtr h, uint dev, ref WAVEFORMATEX f, IntPtr cb, IntPtr inst, uint flags);
    [DllImport("winmm.dll")] private static extern int waveInPrepareHeader(IntPtr h, IntPtr hdr, uint size);
    [DllImport("winmm.dll")] private static extern int waveInAddBuffer(IntPtr h, IntPtr hdr, uint size);
    [DllImport("winmm.dll")] private static extern int waveInUnprepareHeader(IntPtr h, IntPtr hdr, uint size);
    [DllImport("winmm.dll")] private static extern int waveInStart(IntPtr h);
    [DllImport("winmm.dll")] private static extern int waveInStop(IntPtr h);
    [DllImport("winmm.dll")] private static extern int waveInReset(IntPtr h);
    [DllImport("winmm.dll")] private static extern int waveInClose(IntPtr h);

    private static readonly Regex DataRx = new Regex("\"data\"\\s*:\\s*\"([A-Za-z0-9+/=]{64,})\"", RegexOptions.Compiled);

    public void Connect(string host, string pathAndQuery) {
        _tcp = new TcpClient();
        _tcp.NoDelay = true;
        _tcp.ReceiveBufferSize = 65536;
        _tcp.Connect(host, 443);
        _ssl = new SslStream(_tcp.GetStream(), false);
        _ssl.AuthenticateAsClient(host, null, SslProtocols.Tls12, false);

        byte[] keyBytes = new byte[16];
        using (var rng = RandomNumberGenerator.Create()) { rng.GetBytes(keyBytes); }
        string req = "GET " + pathAndQuery + " HTTP/1.1\r\nHost: " + host + "\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" +
                     "Sec-WebSocket-Key: " + Convert.ToBase64String(keyBytes) + "\r\nSec-WebSocket-Version: 13\r\n\r\n";
        byte[] reqBytes = Encoding.ASCII.GetBytes(req);
        _ssl.Write(reqBytes, 0, reqBytes.Length);
        _ssl.Flush();

        var sb = new StringBuilder();
        while (true) {
            int b = _ssl.ReadByte();
            if (b < 0) throw new IOException("EOF during WebSocket handshake.");
            sb.Append((char)b);
            if (sb.Length >= 4 && sb.ToString(sb.Length - 4, 4) == "\r\n\r\n") break;
        }
        string resp = sb.ToString();
        if (!resp.StartsWith("HTTP/1.1 101")) throw new InvalidOperationException("WS handshake failed: " + resp.Split('\r')[0]);

        WAVEFORMATEX fmt = new WAVEFORMATEX {
            wFormatTag = 1, nChannels = 1, nSamplesPerSec = 24000, wBitsPerSample = 16,
            nBlockAlign = 2, nAvgBytesPerSec = 48000, cbSize = 0 };
        IntPtr ho;
        int res = waveOutOpen(out ho, 0xFFFFFFFF, ref fmt, IntPtr.Zero, IntPtr.Zero, 0);
        if (res == 0) _hWaveOut = ho; else AudioError = "waveOutOpen failed (" + res + ") - text only";

        _running = true;
        _recvThread = new Thread(ReceiveLoop) { IsBackground = true }; _recvThread.Start();
        _playThread = new Thread(AudioPlaybackLoop) { IsBackground = true, Priority = ThreadPriority.AboveNormal }; _playThread.Start();
        _pingThread = new Thread(PingLoop) { IsBackground = true }; _pingThread.Start();
    }

    private void PingLoop() {
        while (_running) {
            for (int i = 0; i < 250 && _running; i++) Thread.Sleep(100);
            if (!_running) break;
            try {
                byte[] mask = new byte[4];
                using (var rng = RandomNumberGenerator.Create()) { rng.GetBytes(mask); }
                byte[] ping = new byte[] { 0x89, 0x80, mask[0], mask[1], mask[2], mask[3] };
                lock (_sendLock) { _ssl.Write(ping, 0, ping.Length); _ssl.Flush(); }
            } catch { }
        }
    }

    public void SendJson(string json) {
        if (!_running) return;
        byte[] payload = Encoding.UTF8.GetBytes(json);
        byte[] mask = new byte[4];
        using (var rng = RandomNumberGenerator.Create()) { rng.GetBytes(mask); }
        using (var ms = new MemoryStream(payload.Length + 14)) {
            ms.WriteByte(0x81);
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
            lock (_sendLock) { _ssl.Write(frame, 0, frame.Length); _ssl.Flush(); }
        }
    }

    public void InterruptAudio() {
        byte[] d;
        while (_audioQueue.TryDequeue(out d)) { }
        Interlocked.Exchange(ref _queuedBytes, 0);
        lock (_waveLock) { if (_hWaveOut != IntPtr.Zero) waveOutReset(_hWaveOut); }
    }

    public bool TryDequeueMessage(out string msg) { return _incomingJson.TryDequeue(out msg); }

    // pulls base64 audio out of the JSON (plays it directly) so PowerShell parses only a tiny JSON
    private string StripAudio(string json) {
        if (json.IndexOf("inlineData", StringComparison.Ordinal) < 0) return json;
        return DataRx.Replace(json, delegate(Match m) {
            try {
                byte[] pcm = Convert.FromBase64String(m.Groups[1].Value);
                Interlocked.Add(ref AudioBytes, pcm.Length);
                Interlocked.Increment(ref AudioChunks);
                if (!Mute && pcm.Length > 0) {
                    _audioQueue.Enqueue(pcm);
                    Interlocked.Add(ref _queuedBytes, pcm.Length);
                    _audioSignal.Set();
                }
            } catch { }
            return "\"data\":\"\"";
        });
    }

    private void ReadExact(byte[] buf, int count) {
        int off = 0;
        while (off < count) {
            int n = _ssl.Read(buf, off, count - off);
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
                if (len == 126) { byte[] e = new byte[2]; ReadExact(e, 2); len = (e[0] << 8) | e[1]; }
                else if (len == 127) { byte[] e = new byte[8]; ReadExact(e, 8); len = 0; for (int i = 0; i < 8; i++) len = (len << 8) | e[i]; }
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
                    } else LastError = "Server closed the connection.";
                    break;
                }
                if (opcode == 9) {
                    lock (_sendLock) { _ssl.Write(new byte[] { 0x8A, 0x80, 0, 0, 0, 0 }, 0, 6); _ssl.Flush(); }
                    continue;
                }
                if (opcode == 1 || opcode == 2 || opcode == 0) {
                    msgStream.Write(data, 0, data.Length);
                    if (fin) {
                        _incomingJson.Enqueue(StripAudio(Encoding.UTF8.GetString(msgStream.ToArray())));
                        msgStream.SetLength(0);
                    }
                }
            }
        } catch (Exception ex) {
            if (_running) LastError = ex.Message;
        } finally { _running = false; }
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
                    lock (_waveLock) { if (_hWaveOut != IntPtr.Zero) waveOutUnprepareHeader(_hWaveOut, pb.HeaderPtr, (uint)hdrSize); }
                    Marshal.FreeHGlobal(pb.DataPtr); Marshal.FreeHGlobal(pb.HeaderPtr);
                    inFlight.RemoveAt(i);
                }
            }
            _inFlightCount = inFlight.Count;
            if (inFlight.Count > 0 || Volatile.Read(ref _queuedBytes) > 0) _lastPlayTick = Environment.TickCount;

            if (inFlight.Count == 0 && Volatile.Read(ref _queuedBytes) > 0) {
                int waited = 0;
                while (_running && Volatile.Read(ref _queuedBytes) < 9600 && waited < 220) { Thread.Sleep(15); waited += 15; }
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
                        } else { Marshal.FreeHGlobal(dataPtr); Marshal.FreeHGlobal(hdrPtr); }
                    }
                }
            } else {
                _audioSignal.WaitOne(10);
            }
        }
        foreach (var pb in inFlight) {
            try {
                if (_hWaveOut != IntPtr.Zero) waveOutUnprepareHeader(_hWaveOut, pb.HeaderPtr, (uint)hdrSize);
                Marshal.FreeHGlobal(pb.DataPtr); Marshal.FreeHGlobal(pb.HeaderPtr);
            } catch { }
        }
    }

    // ---------------- microphone: 16 kHz mono PCM, 100 ms chunks -> realtimeInput.audio
    public bool StartMic() {
        if (_micRunning) return true;
        if (!_running) { MicError = "not connected"; return false; }
        WAVEFORMATEX fmt = new WAVEFORMATEX {
            wFormatTag = 1, nChannels = 1, nSamplesPerSec = 16000, wBitsPerSample = 16,
            nBlockAlign = 2, nAvgBytesPerSec = 32000, cbSize = 0 };
        IntPtr h;
        int r = waveInOpen(out h, 0xFFFFFFFF, ref fmt, IntPtr.Zero, IntPtr.Zero, 0);
        if (r != 0) { MicError = "waveInOpen failed (" + r + ") - no recording device?"; return false; }
        _hWaveIn = h;
        _micRunning = true;
        _micThread = new Thread(MicLoop) { IsBackground = true };
        _micThread.Start();
        return true;
    }

    public void StopMic(bool notify) {
        if (!_micRunning) return;
        _micRunning = false;
        try { if (_micThread != null) _micThread.Join(2000); } catch { }
        MicPeak = 0;
        if (notify) { try { SendJson("{\"realtimeInput\":{\"audioStreamEnd\":true}}"); } catch { } }
    }

    private void MicLoop() {
        const int N = 6; const int SZ = 3200;
        int hdrSize = Marshal.SizeOf(typeof(WAVEHDR));
        int flagsOff = Marshal.OffsetOf(typeof(WAVEHDR), "dwFlags").ToInt32();
        int recOff = Marshal.OffsetOf(typeof(WAVEHDR), "dwBytesRecorded").ToInt32();
        IntPtr[] hdrs = new IntPtr[N]; IntPtr[] bufs = new IntPtr[N];
        for (int i = 0; i < N; i++) {
            bufs[i] = Marshal.AllocHGlobal(SZ);
            hdrs[i] = Marshal.AllocHGlobal(hdrSize);
            for (int z = 0; z < hdrSize; z++) Marshal.WriteByte(hdrs[i], z, 0);
            WAVEHDR wh = new WAVEHDR { lpData = bufs[i], dwBufferLength = SZ };
            Marshal.StructureToPtr(wh, hdrs[i], false);
            waveInPrepareHeader(_hWaveIn, hdrs[i], (uint)hdrSize);
            waveInAddBuffer(_hWaveIn, hdrs[i], (uint)hdrSize);
        }
        waveInStart(_hWaveIn);
        byte[] tmp = new byte[SZ];
        int next = 0;
        while (_micRunning && _running) {
            uint flags = (uint)Marshal.ReadInt32(hdrs[next], flagsOff);
            if ((flags & 1) != 0) {
                int got = Marshal.ReadInt32(hdrs[next], recOff);
                if (got > 0 && got <= SZ) { Marshal.Copy(bufs[next], tmp, 0, got); ProcessMic(tmp, got); }
                waveInAddBuffer(_hWaveIn, hdrs[next], (uint)hdrSize);
                next = (next + 1) % N;
            } else Thread.Sleep(10);
        }
        _micRunning = false;
        try { waveInStop(_hWaveIn); waveInReset(_hWaveIn); } catch { }
        for (int i = 0; i < N; i++) {
            try { waveInUnprepareHeader(_hWaveIn, hdrs[i], (uint)hdrSize); } catch { }
            Marshal.FreeHGlobal(bufs[i]); Marshal.FreeHGlobal(hdrs[i]);
        }
        try { waveInClose(_hWaveIn); } catch { }
        _hWaveIn = IntPtr.Zero;
    }

    private void ProcessMic(byte[] d, int n) {
        int peak = 0;
        for (int i = 0; i + 1 < n; i += 2) {
            int s = (short)(d[i] | (d[i + 1] << 8));
            if (s < 0) s = -s;
            if (s > peak) peak = s;
        }
        MicPeak = peak;
        if (HalfDuplex && (IsPlaying || unchecked(Environment.TickCount - _lastPlayTick) < 450)) return;
        try {
            SendJson("{\"realtimeInput\":{\"audio\":{\"data\":\"" + Convert.ToBase64String(d, 0, n) +
                     "\",\"mimeType\":\"audio/pcm;rate=16000\"}}}");
        } catch { }
    }

    public void Dispose() {
        try { StopMic(false); } catch { }
        _running = false;
        _audioSignal.Set();
        lock (_waveLock) {
            try { if (_hWaveOut != IntPtr.Zero) { waveOutReset(_hWaveOut); waveOutClose(_hWaveOut); _hWaveOut = IntPtr.Zero; } } catch { }
        }
        try { if (_ssl != null) _ssl.Dispose(); } catch { }
        try { if (_tcp != null) _tcp.Close(); } catch { }
    }
}
'@
    Add-Type -TypeDefinition $csharpCode -ErrorAction Stop
}

# ------------------------------------------------------- console / line editor
function Hide-Input {
    if (-not $script:InputVisible) { return }
    try {
        [Console]::SetCursorPosition(0, $script:StartTop)
        if ($script:LastLen -gt 0) { Write-Host (' ' * $script:LastLen) -NoNewline }
        [Console]::SetCursorPosition(0, $script:StartTop)
    } catch {}
    $script:InputVisible = $false
    $script:LastLen = 0
}

function Render-Input {
    $w = [Console]::BufferWidth
    $full = $script:Prompt + $script:Buf
    try {
        [Console]::SetCursorPosition(0, $script:StartTop)
        Write-Host $script:Prompt -NoNewline -ForegroundColor Green
        Write-Host $script:Buf -NoNewline -ForegroundColor White
        $endTop = [Console]::CursorTop
        $script:StartTop = $endTop - [int][Math]::Floor($full.Length / $w)
        $pad = $script:LastLen - $full.Length
        if ($pad -gt 0) { Write-Host (' ' * $pad) -NoNewline }
        $script:LastLen = $full.Length
        $idx = $script:Prompt.Length + $script:Pos
        [Console]::SetCursorPosition($idx % $w, $script:StartTop + [int][Math]::Floor($idx / $w))
    } catch {}
    $script:InputVisible = $true
    $script:Dirty = $false
}

function Show-Prompt {
    if ($script:LineKind) { Write-Host ''; $script:LineKind = $null }
    if ([Console]::CursorLeft -ne 0) { Write-Host '' }
    $script:StartTop = [Console]::CursorTop
    $script:LastLen = 0
    Render-Input
}

function Out-Live {
    param([string]$Text, [ConsoleColor]$Color = 'Gray', [switch]$NoNewline)
    Hide-Input
    if ($script:LineKind) { Write-Host ''; $script:LineKind = $null }
    if ($NoNewline) { Write-Host $Text -ForegroundColor $Color -NoNewline } else { Write-Host $Text -ForegroundColor $Color }
}

function Write-Stream {
    param([string]$Kind, [string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return }
    $script:Streaming = $true
    if ($Kind -eq 'out' -and $null -ne $script:TurnSw -and $null -eq $script:FirstTextMs) { $script:FirstTextMs = $script:TurnSw.ElapsedMilliseconds }
    Hide-Input
    $label = 'ai> '; $color = 'Cyan'
    if ($Kind -eq 'in')    { $label = 'you(voice)> '; $color = 'Green' }
    if ($Kind -eq 'think') { $label = 'think> ';      $color = 'DarkGray' }
    if ($script:LineKind -ne $Kind) {
        if ($script:LineKind -or [Console]::CursorLeft -ne 0) { Write-Host '' }
        Write-Host $label -NoNewline -ForegroundColor $color
        $script:LineKind = $Kind
    }
    Write-Host $Text -NoNewline -ForegroundColor $color
}

function End-StreamLine {
    if ($script:LineKind) { Write-Host ''; $script:LineKind = $null }
    $script:Streaming = $false
}

# ------------------------------------------------------------- tab completion
function Get-ArgValues {
    param([string]$Cmd)
    switch ($Cmd) {
        'voice'     { return $script:Voices }
        'modality'  { return @('AUDIO','TEXT') }
        'duplex'    { return @('half','full') }
        'transport' { return @('client','realtime') }
        'session'   { return @('full') }
        'model'     {
            if (-not $script:ModelsLoaded) { try { Get-LiveModels -Quiet } catch {} }
            return @($script:KnownModels)
        }
        { $_ -in 'mic','mute','grounding','tools','raw' } { return @('on','off') }
    }
    return @()
}

function Get-Candidates {
    param([string]$Head)
    if ($Head -match '^\.(\S*)$') {
        $pfx = '.' + $Matches[1]
        return @($script:Cmds.Keys | Where-Object { $_.StartsWith($pfx, [StringComparison]::OrdinalIgnoreCase) } |
                 ForEach-Object { if ($script:Cmds[$_].Arg) { "$_ " } else { $_ } })
    }
    $pm = [regex]::Match($Head, '^(\.(?:file|text|cd)\s+)(.*)$')
    if ($pm.Success) {
        $pre = $pm.Groups[1].Value; $typed = $pm.Groups[2].Value
        $quoted = $typed.StartsWith('"')
        $t = $typed.TrimStart('"').TrimStart("'")
        $dir = ''; $leaf = $t
        $i = $t.LastIndexOfAny([char[]]@('\','/'))
        if ($i -ge 0) { $dir = $t.Substring(0, $i + 1); $leaf = $t.Substring($i + 1) }
        $search = if ($dir) { $dir } else { (Get-Location).Path }
        $dirOnly = ($pre.Trim() -eq '.cd')
        $items = @(Get-ChildItem -LiteralPath $search -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name.StartsWith($leaf, [StringComparison]::OrdinalIgnoreCase) -and (-not $dirOnly -or $_.PSIsContainer) } |
            Sort-Object @{ Expression = { -not $_.PSIsContainer } }, Name)
        $res = @()
        foreach ($it in $items) {
            $p = $dir + $it.Name
            if ($it.PSIsContainer) { $p += '\' }
            if ($quoted -or $p -match '\s') { $p = '"' + $p; if (-not $it.PSIsContainer) { $p += '"' } }
            $res += ($pre + $p)
        }
        return $res
    }
    $am = [regex]::Match($Head, '^(\.(\w+)\s+)(\S*)$')
    if ($am.Success) {
        $pre = $am.Groups[1].Value; $typed = $am.Groups[3].Value
        $vals = @(Get-ArgValues $am.Groups[2].Value.ToLowerInvariant())
        $res = @()
        foreach ($v in $vals) {
            $short = $v -replace '^models/', ''
            if ($v.StartsWith($typed, [StringComparison]::OrdinalIgnoreCase)) { $res += ($pre + $v) }
            elseif ($short.StartsWith($typed, [StringComparison]::OrdinalIgnoreCase)) { $res += ($pre + $short) }
        }
        return @($res | Select-Object -Unique)
    }
    return @()
}

function Invoke-Tab {
    param([bool]$Back)
    if ($null -eq $script:Tc -or $script:Buf -cne $script:Tc.Applied) {
        $head = $script:Buf.Substring(0, $script:Pos)
        $tail = $script:Buf.Substring($script:Pos)
        $c = @(Get-Candidates $head)
        if ($c.Count -eq 0) { $script:Tc = $null; return }
        $script:Tc = @{ Cands = $c; Idx = -1; Tail = $tail; Applied = '' }
    }
    $tc = $script:Tc
    $n = $tc.Cands.Count
    if ($Back) { if ($tc.Idx -lt 0) { $tc.Idx = $n - 1 } else { $tc.Idx = ($tc.Idx - 1 + $n) % $n } }
    else { $tc.Idx = ($tc.Idx + 1) % $n }
    $cand = [string]$tc.Cands[$tc.Idx]
    $script:Buf = $cand + $tc.Tail
    $script:Pos = $cand.Length
    $tc.Applied = $script:Buf
    $script:Dirty = $true
}

# ---------------------------------------------------------- RAM / screen / tools
function Save-RamToolOutput {
    param([string]$Name, [string]$Text)
    if ([string]::IsNullOrEmpty($Text) -or $Text.Length -le 4000) { return $Text }
    $script:RamMemCounter++
    $id = "ram_$($script:RamMemCounter)"
    $script:RamToolMemory[$id] = $Text
    if ($script:RamToolMemory.Count -gt 12) {
        $oldest = @($script:RamToolMemory.Keys | Sort-Object { [int]($_ -replace '\D','') })[0]
        $script:RamToolMemory.Remove($oldest)
    }
    return "[Output trimmed ($($Text.Length) chars), cached in RAM as '$id'. Call get_tool_output(id='$id', start=N) for more.]`n--- HEAD ---`n$($Text.Substring(0,1500))`n--- TAIL ---`n$($Text.Substring($Text.Length - 800))"
}

function Get-ScreenJpegBase64 {
    Add-Type -AssemblyName System.Drawing, System.Windows.Forms -ErrorAction SilentlyContinue
    $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $bmp = New-Object System.Drawing.Bitmap($bounds.Width, $bounds.Height)
    $gfx = [System.Drawing.Graphics]::FromImage($bmp)
    $gfx.CopyFromScreen($bounds.X, $bounds.Y, 0, 0, $bounds.Size)
    $gfx.Dispose()
    $final = $bmp
    if ($bmp.Width -gt 1280) {
        $newH = [int]($bmp.Height * (1280.0 / $bmp.Width))
        $final = New-Object System.Drawing.Bitmap($bmp, 1280, $newH)
        $bmp.Dispose()
    }
    $enc = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' }
    $ep = New-Object System.Drawing.Imaging.EncoderParameters(1)
    $ep.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter([System.Drawing.Imaging.Encoder]::Quality, [long]75)
    $ms = New-Object System.IO.MemoryStream
    $final.Save($ms, $enc, $ep)
    $final.Dispose()
    $b64 = [Convert]::ToBase64String($ms.ToArray())
    $ms.Dispose()
    return $b64
}

function Test-ToolApproval {
    param([string]$ToolName, [string]$Detail)
    if ($script:PermissionMode -eq 'autopilot' -or $script:AllowAllThisTurn) { return $true }
    Out-Live "[Approval] $ToolName -> $Detail" Yellow
    Write-Host 'Action? [a]llow / [w] allow all this turn / [d]eny: ' -ForegroundColor Yellow -NoNewline
    while ($true) {
        $k = [Console]::ReadKey($true)
        $c = ([string]$k.KeyChar).ToLowerInvariant()
        if ($k.Key -eq [ConsoleKey]::Enter -or $c -eq 'a' -or $c -eq 'y') { Write-Host 'allowed' -ForegroundColor Green; return $true }
        if ($c -eq 'w') { $script:AllowAllThisTurn = $true; Write-Host 'allowed (all this turn)' -ForegroundColor Green; return $true }
        if ($k.Key -eq [ConsoleKey]::Escape -or $c -eq 'd' -or $c -eq 'n') { Write-Host 'denied' -ForegroundColor Red; return $false }
    }
}

$script:FunctionDeclarations = @(
    @{ name = 'take_screenshot'; description = 'Captures an in-memory JPEG screenshot of the Windows desktop and sends it for visual inspection.' },
    @{ name = 'get_current_datetime'; description = 'Returns the current local date, time and timezone.' },
    @{ name = 'run_powershell'; description = 'Execute a Windows PowerShell command locally (PowerShell syntax only, never Bash).'
       parameters = @{ type = 'object'; properties = @{ command = @{ type = 'string'; description = 'PowerShell command to execute.' } }; required = @('command') } },
    @{ name = 'edit_file'; description = 'Replace exact text inside an existing file.'
       parameters = @{ type = 'object'; properties = @{ path = @{ type = 'string' }; old_str = @{ type = 'string' }; new_str = @{ type = 'string' } }; required = @('path','old_str','new_str') } },
    @{ name = 'quick_web'; description = 'Fast live web lookup. action: weather (wttr.in), public-ip (api.ipify.org) or cheatsheet (cht.sh).'
       parameters = @{ type = 'object'; properties = @{ action = @{ type = 'string' }; query = @{ type = 'string' } }; required = @('action') } },
    @{ name = 'get_tool_output'; description = 'Read a slice of a large tool output cached in RAM.'
       parameters = @{ type = 'object'; properties = @{ id = @{ type = 'string' }; start = @{ type = 'integer' }; length = @{ type = 'integer' } }; required = @('id') } }
)

function Invoke-LiveTool {
    param([string]$Name, $ToolArgs)
    $script:S.ToolCalls++
    switch ($Name) {
        'take_screenshot' {
            try { [void](Send-Image (Get-ScreenJpegBase64)); return @{ captured = $true; note = 'In-memory JPEG frame streamed to the model.' } }
            catch { return @{ error = $_.Exception.Message } }
        }
        'get_current_datetime' {
            $now = [DateTimeOffset]::Now
            return @{ local_datetime = $now.ToString('yyyy-MM-dd HH:mm:ss'); day_of_week = $now.DayOfWeek.ToString(); timezone = [TimeZoneInfo]::Local.Id }
        }
        'run_powershell' {
            $cmd = [string]$ToolArgs.command
            if (-not (Test-ToolApproval 'run_powershell' $cmd)) { return @{ approved = $false; output = 'DENIED by user.' } }
            try { return @{ approved = $true; output = (Save-RamToolOutput 'run_powershell' (Invoke-Expression $cmd *>&1 | Out-String)) } }
            catch { return @{ approved = $true; error = $_.Exception.Message } }
        }
        'edit_file' {
            $p = [string]$ToolArgs.path; $old = [string]$ToolArgs.old_str; $new = [string]$ToolArgs.new_str
            if (-not (Test-ToolApproval 'edit_file' "Edit $p")) { return @{ approved = $false; output = 'DENIED by user.' } }
            if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return @{ error = "File not found: $p" } }
            $txt = Get-Content -LiteralPath $p -Raw -Encoding UTF8
            if (-not $txt.Contains($old)) { return @{ error = "old_str not found in $p" } }
            [IO.File]::WriteAllText((Resolve-Path -LiteralPath $p).Path, $txt.Replace($old, $new), (New-Object Text.UTF8Encoding($false)))
            return @{ approved = $true; edited = $p }
        }
        'quick_web' {
            $act = [string]$ToolArgs.action; $q = ([string]$ToolArgs.query).Trim()
            $url = switch ($act) {
                'weather'    { 'https://wttr.in/' + [Uri]::EscapeDataString($q) + '?format=3' }
                'public-ip'  { 'https://api.ipify.org' }
                'cheatsheet' { 'https://cht.sh/' + [Uri]::EscapeDataString($q) + '?T' }
                default      { $null }
            }
            if (-not $url) { return @{ error = "Unknown action: $act" } }
            try { return @{ result = (Save-RamToolOutput 'quick_web' ([string](Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 15).Content)) } }
            catch { return @{ error = $_.Exception.Message } }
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

# --------------------------------------------------------------- send helpers
function Test-Online {
    if ($script:Ws -and $script:Ws.IsConnected) { return $true }
    Out-Live '[Not connected - use .new or .resume]' Red
    return $false
}

function Start-TurnTimer {
    $script:TurnSw = [Diagnostics.Stopwatch]::StartNew()
    $script:FirstAudioMs = $null; $script:FirstTextMs = $null
}

function Send-UserText {
    param([string]$Text)
    if (-not (Test-Online)) { return $false }
    $script:Ws.InterruptAudio()
    if ($script:Transport -eq 'realtime') { $msg = @{ realtimeInput = @{ text = $Text } } }
    else { $msg = @{ clientContent = @{ turns = @(@{ role = 'user'; parts = @(@{ text = $Text }) }); turnComplete = $true } } }
    $script:Ws.SendJson(($msg | ConvertTo-Json -Depth 10 -Compress))
    $script:S.Turns++
    Start-TurnTimer
    return $true
}

function Send-Image {
    param([string]$B64)
    if (-not (Test-Online)) { return $false }
    if ($script:Transport -eq 'realtime') { $msg = @{ realtimeInput = @{ video = @{ mimeType = 'image/jpeg'; data = $B64 } } } }
    else { $msg = @{ realtimeInput = @{ mediaChunks = @(@{ mimeType = 'image/jpeg'; data = $B64 }) } } }
    $script:Ws.SendJson(($msg | ConvertTo-Json -Depth 10 -Compress))
    return $true
}

# ------------------------------------------------------------------- sessions
function New-SessionState {
    return @{ Id = [guid]::NewGuid().ToString('N').Substring(0, 8); Handle = ''; Resumable = $false; Started = (Get-Date)
              Connected = $null; Connections = 0; Turns = 0; ToolCalls = 0; Usage = $null
              Lat = (New-Object System.Collections.Generic.List[double]) }
}

function New-SetupPayload {
    param([string]$Handle)
    $gen = @{ responseModalities = @($script:Modality) }
    if ($script:Modality -eq 'AUDIO') {
        $gen.speechConfig = @{ voiceConfig = @{ prebuiltVoiceConfig = @{ voiceName = $script:VoiceName } } }
    }
    $tools = New-Object System.Collections.Generic.List[object]
    if ($script:Grounding) { [void]$tools.Add(@{ googleSearch = @{} }) }
    if ($script:ToolsOn)   { [void]$tools.Add(@{ functionDeclarations = $script:FunctionDeclarations }) }
    $setup = @{
        model = $script:LiveModel
        generationConfig = $gen
        systemInstruction = @{ parts = @(@{ text = $script:SystemPrompt }) }
        inputAudioTranscription = @{}
        contextWindowCompression = @{ triggerTokens = 104857; slidingWindow = @{ targetTokens = 52428 } }
        sessionResumption = $(if ($Handle) { @{ handle = $Handle } } else { @{} })
    }
    if ($script:Modality -eq 'AUDIO') { $setup.outputAudioTranscription = @{} }
    if ($tools.Count -gt 0) { $setup.tools = @($tools.ToArray()) }
    return @{ setup = $setup }
}

function Hide-Key { param([string]$s) if ($s) { return $s.Replace($API_KEY, '***') } return $s }

function Disconnect-Live {
    if ($script:Ws) { try { $script:Ws.Dispose() } catch {}; $script:Ws = $null }
}

function Start-Session {
    param([switch]$Resume)
    $handle = ''
    if ($Resume) {
        if ($script:S) { $handle = [string]$script:S.Handle }
        if (-not $handle) { Out-Live '[No resumption handle yet (the server sends one after the first turn). Use .new]' Yellow; return $false }
    }
    Disconnect-Live
    End-StreamLine
    if (-not $Resume -or -not $script:S) { $script:S = New-SessionState; $script:RamToolMemory.Clear() }
    $script:S.Connections++
    $script:TurnAudioStart = 0
    $script:TurnSw = $null

    $ws = New-Object GeminiLiveClient
    $ws.Mute = $script:Muted
    $ws.HalfDuplex = $script:HalfDuplex
    $script:Ws = $ws
    $what = if ($Resume) { "resuming session $($script:S.Id)" } else { "new session $($script:S.Id)" }
    Out-Live "[Connecting: $what | $($script:LiveModel)]" Cyan
    try {
        $ws.Connect($script:HostName, $script:WsPath)
        $ws.SendJson((New-SetupPayload $handle | ConvertTo-Json -Depth 25 -Compress))
        $deadline = [DateTime]::UtcNow.AddSeconds(15); $ok = $false
        while ([DateTime]::UtcNow -lt $deadline) {
            $m = $null
            if ($ws.TryDequeueMessage([ref]$m)) {
                if ($script:RawDump) { Out-Live ('<< ' + $m) DarkGray }
                if ($m -match '"setupComplete"') { $ok = $true; break }
                continue
            }
            if (-not $ws.IsConnected) { break }
            Start-Sleep -Milliseconds 25
        }
        if (-not $ok) {
            $why = if ($ws.LastError) { $ws.LastError } else { 'timeout waiting for setupComplete' }
            throw $why
        }
    } catch {
        Out-Live ('[Connect failed] ' + (Hide-Key $_.Exception.Message)) Red
        Out-Live '  Tip: .models lists valid Live models; the model may not support this modality/tools/grounding.' DarkGray
        Disconnect-Live
        $script:Dead = $true
        return $false
    }
    $script:Dead = $false
    $script:S.Connected = Get-Date
    $script:LastMsgTick = [Environment]::TickCount
    if ($ws.AudioError) { Out-Live "[Audio] $($ws.AudioError)" Yellow }
    Out-Live "[Session $($script:S.Id) ready$(if ($Resume) { ' (resumed, connection #' + $script:S.Connections + ')' })]" Green
    if ($script:MicWanted) { Set-Mic $true }
    return $true
}

function Set-Mic {
    param([bool]$On)
    if (-not (Test-Online)) { return }
    if ($On) {
        if ($script:Ws.StartMic()) {
            $script:MicWanted = $true
            $mode = if ($script:HalfDuplex) { 'half-duplex' } else { 'FULL duplex - use headphones!' }
            Out-Live "[Mic ON - just talk, server VAD detects speech | $mode]" Green
        } else { $script:MicWanted = $false; Out-Live "[Mic] $($script:Ws.MicError)" Red }
    } else {
        $script:Ws.StopMic($true); $script:MicWanted = $false
        Out-Live '[Mic OFF]' Yellow
    }
}

function Get-LiveModels {
    param([switch]$Quiet)
    $token = ''; $found = @()
    do {
        $uri = 'https://generativelanguage.googleapis.com/v1beta/models?pageSize=200' + $(if ($token) { "&pageToken=$token" } else { '' })
        $r = Invoke-RestMethod -Uri $uri -Headers @{ 'x-goog-api-key' = $API_KEY } -TimeoutSec 20
        $found += @($r.models | Where-Object { $_.supportedGenerationMethods -contains 'bidiGenerateContent' })
        $token = [string]$r.nextPageToken
    } while ($token)
    foreach ($m in $found) { if (-not $script:KnownModels.Contains($m.name)) { [void]$script:KnownModels.Add($m.name) } }
    $script:ModelsLoaded = $true
    if (-not $Quiet) {
        Out-Live "Live-capable models for this key ($($found.Count)):" Cyan
        foreach ($m in ($found | Sort-Object name)) {
            $mark = if ($m.name -eq $script:LiveModel) { '*' } else { ' ' }
            Out-Live ("  {0} {1,-62} {2}" -f $mark, $m.name, $m.displayName) Gray
        }
        Out-Live '  Use: .model <name>   (Tab completes)' DarkGray
    }
}

# -------------------------------------------------------------- server events
function Receive-Messages {
    $ws = $script:Ws
    if (-not $ws) { return }
    $raw = $null
    while ($ws.TryDequeueMessage([ref]$raw)) {
        $script:LastMsgTick = [Environment]::TickCount
        if ($script:RawDump) {
            $t = if ($raw.Length -gt 700) { $raw.Substring(0, 700) + '...' } else { $raw }
            Out-Live "<< $t" DarkGray
        }
        try { $evt = $raw | ConvertFrom-Json } catch { continue }

        if ($evt.sessionResumptionUpdate) {
            $u = $evt.sessionResumptionUpdate
            if ($u.newHandle) { $script:S.Handle = [string]$u.newHandle }
            $script:S.Resumable = [bool]$u.resumable
        }
        if ($evt.goAway) { Out-Live "[goAway] server will close soon (timeLeft $($evt.goAway.timeLeft)); I will auto-resume." Yellow }
        if ($evt.usageMetadata) { $script:S.Usage = $evt.usageMetadata }

        if ($evt.serverContent) {
            $sc = $evt.serverContent
            if ($sc.interrupted) {
                $ws.InterruptAudio()
                End-StreamLine
                Out-Live '[interrupted]' DarkYellow
            }
            if ($sc.inputTranscription -and $sc.inputTranscription.text) { Write-Stream 'in' ([string]$sc.inputTranscription.text) }
            if ($sc.modelTurn -and $sc.modelTurn.parts) {
                foreach ($p in @($sc.modelTurn.parts)) {
                    if ($p.inlineData) {
                        $script:Streaming = $true
                        if ($null -ne $script:TurnSw -and $null -eq $script:FirstAudioMs) { $script:FirstAudioMs = $script:TurnSw.ElapsedMilliseconds }
                    }
                    if ($p.text) { Write-Stream $(if ($p.thought) { 'think' } else { 'out' }) ([string]$p.text) }
                }
            }
            if ($sc.outputTranscription -and $sc.outputTranscription.text) { Write-Stream 'out' ([string]$sc.outputTranscription.text) }
            if ($sc.turnComplete) {
                End-StreamLine
                $script:ResumeTries = 0
                $bytes = $ws.AudioBytes - $script:TurnAudioStart
                $script:TurnAudioStart = $ws.AudioBytes
                $parts = @("turn $($script:S.Turns)")
                if ($null -ne $script:TurnSw) {
                    $tot = $script:TurnSw.ElapsedMilliseconds
                    if ($null -ne $script:FirstAudioMs) { $parts += "first-audio $($script:FirstAudioMs) ms"; $script:S.Lat.Add([double]$script:FirstAudioMs) }
                    if ($null -ne $script:FirstTextMs)  { $parts += "first-text $($script:FirstTextMs) ms" }
                    $parts += "total $tot ms"
                }
                if ($bytes -gt 0) { $parts += ('audio {0:N1}s' -f ($bytes / 48000.0)) }
                if ($script:S.Usage) { $parts += "tokens $($script:S.Usage.totalTokenCount)" }
                Out-Live ('[' + ($parts -join ' | ') + ']') DarkGray
                $script:TurnSw = $null
                $script:AllowAllThisTurn = $false
            }
        }

        if ($evt.toolCallCancellation) { Out-Live "[tool call cancelled: $($evt.toolCallCancellation.ids -join ',')]" DarkYellow }

        if ($evt.toolCall -and $evt.toolCall.functionCalls) {
            $script:Streaming = $true
            $resp = New-Object System.Collections.Generic.List[object]
            foreach ($call in @($evt.toolCall.functionCalls)) {
                $tName = [string]$call.name
                $brief = ''
                try { $brief = ($call.args | ConvertTo-Json -Compress -Depth 4) } catch {}
                if ($brief.Length -gt 160) { $brief = $brief.Substring(0, 160) + '...' }
                Out-Live "[tool] $tName $brief" Yellow
                $tRes = Invoke-LiveTool -Name $tName -ToolArgs $call.args
                [void]$resp.Add(@{ id = [string]$call.id; name = $tName; response = $tRes })
            }
            $ws.SendJson((@{ toolResponse = @{ functionResponses = @($resp.ToArray()) } } | ConvertTo-Json -Depth 20 -Compress))
        }
    }
}

# --------------------------------------------------------------- commands/help
function Get-Toggle {
    param([string]$Arg, [bool]$Cur)
    switch -regex ($Arg.ToLowerInvariant()) {
        '^(on|1|true|yes|y)$' { return $true }
        '^(off|0|false|no|n)$' { return $false }
        default { return (-not $Cur) }
    }
}

function Show-Help {
    Out-Live 'Commands (Tab completes everything, Shift+Tab goes back):' Cyan
    foreach ($k in $script:Cmds.Keys) { Out-Live ('  {0,-11} {1}' -f $k, $script:Cmds[$k].Desc) Gray }
    Out-Live '  !<cmd>      run a local PowerShell command' Gray
    Out-Live 'Keys: Tab/Shift+Tab complete | Up/Down history | Esc clear line / stop speaking | F2 mic' DarkGray
}

function Show-Status {
    $s = $script:S
    Write-Host '================== GEMINI LIVE TEST BENCH ==================' -ForegroundColor Cyan
    Write-Host (" model     : {0}" -f $script:LiveModel)
    Write-Host (" voice     : {0}    modality: {1}" -f $script:VoiceName, $script:Modality)
    Write-Host (" session   : {0}" -f $(if ($s) { $s.Id } else { '-' }))
    Write-Host (" tools     : {0}   grounding: {1}   permissions: {2}" -f $script:ToolsOn, $script:Grounding, $script:PermissionMode.ToUpper())
    Write-Host (" transport : {0}   duplex: {1}   muted: {2}   mic: {3}" -f $script:Transport, $(if ($script:HalfDuplex) { 'half' } else { 'full' }), $script:Muted, $(if ($script:MicWanted) { 'on' } else { 'off' }))
    Write-Host ' .help for commands | Tab completes | F2 mic | Esc stops audio' -ForegroundColor DarkGray
    Write-Host '=============================================================' -ForegroundColor Cyan
}

function Handle-Line {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return }

    if ($Text.StartsWith('!')) {
        $cmd = $Text.Substring(1).Trim()
        if ($cmd) { try { Out-Live ((Invoke-Expression $cmd *>&1 | Out-String).TrimEnd()) Gray } catch { Out-Live $_.Exception.Message Red } }
        return
    }

    if ($Text -match '^\.(\w+)\s*(.*)$') {
        $cmd = $Matches[1].ToLowerInvariant(); $arg = $Matches[2].Trim()
        switch ($cmd) {
            { $_ -in 'q','quit','exit' } { $script:Quit = $true }
            'help'   { Show-Help }
            'cls'    { Clear-Host }
            'new'    { [void](Start-Session) }
            'clear'  { Clear-Host; Show-Status; [void](Start-Session) }
            'resume' {
                if ($arg) { if ($script:S) { $script:S.Handle = $arg } }
                [void](Start-Session -Resume)
            }
            'session' {
                $s = $script:S
                if (-not $s) { Out-Live '[no session]' Yellow; return }
                $h = [string]$s.Handle
                if ($h -and $arg -ne 'full' -and $h.Length -gt 28) { $h = $h.Substring(0, 28) + '... (.session full)' }
                $up = if ($s.Connected) { [int]((Get-Date) - $s.Connected).TotalSeconds } else { 0 }
                Out-Live "session id   : $($s.Id) (local)" Cyan
                Out-Live "server handle: $(if ($h) { $h } else { '(none yet - arrives after first turn)' })   resumable: $($s.Resumable)" Cyan
                Out-Live "connection   : #$($s.Connections), up ${up}s, connected=$($script:Ws -and $script:Ws.IsConnected)" Cyan
                Out-Live "started      : $($s.Started.ToString('HH:mm:ss'))   turns: $($s.Turns)   tool calls: $($s.ToolCalls)" Cyan
                Out-Live '(handles stay valid ~2 h; resume with .resume)' DarkGray
            }
            'stats' {
                $s = $script:S; $ws = $script:Ws
                if (-not $s) { return }
                Out-Live "turns $($s.Turns) | tool calls $($s.ToolCalls) | audio chunks $($ws.AudioChunks) | audio {0:N1}s ({1:N0} KB)" -f ($ws.AudioBytes / 48000.0), ($ws.AudioBytes / 1024.0) | Out-Null
                Out-Live ('turns {0} | tool calls {1} | audio chunks {2} | audio {3:N1}s ({4:N0} KB)' -f $s.Turns, $s.ToolCalls, $ws.AudioChunks, ($ws.AudioBytes / 48000.0), ($ws.AudioBytes / 1024.0)) Cyan
                if ($s.Lat.Count -gt 0) {
                    $m = $s.Lat | Measure-Object -Average -Minimum -Maximum
                    Out-Live ('first-audio latency ms: avg {0:N0} | min {1:N0} | max {2:N0} | n={3}' -f $m.Average, $m.Minimum, $m.Maximum, $m.Count) Cyan
                }
                if ($s.Usage) {
                    $u = $s.Usage
                    Out-Live "tokens: total $($u.totalTokenCount) | prompt $($u.promptTokenCount) | response $($u.responseTokenCount)" Cyan
                }
            }
            'models' { try { Get-LiveModels } catch { Out-Live ('[models] ' + (Hide-Key $_.Exception.Message)) Red } }
            'model' {
                if (-not $arg) { Out-Live "model: $($script:LiveModel)" Cyan; return }
                $script:LiveModel = if ($arg -like 'models/*') { $arg } else { "models/$arg" }
                [void](Start-Session)
            }
            'voice' {
                if (-not $arg) { Out-Live ("voice: $($script:VoiceName)  |  " + ($script:Voices -join ', ')) Cyan; return }
                $v = $script:Voices | Where-Object { $_ -ieq $arg } | Select-Object -First 1
                if (-not $v) { Out-Live "[unknown voice '$arg' - trying anyway]" Yellow; $v = $arg }
                $script:VoiceName = $v; [void](Start-Session)
            }
            'modality' {
                if ($arg -notmatch '^(?i)(audio|text)$') { Out-Live "modality: $($script:Modality)  (AUDIO|TEXT)" Cyan; return }
                $script:Modality = $arg.ToUpperInvariant(); [void](Start-Session)
            }
            'mic'  { Set-Mic (Get-Toggle $arg $script:MicWanted) }
            'mute' {
                $script:Muted = Get-Toggle $arg $script:Muted
                if ($script:Ws) { $script:Ws.Mute = $script:Muted; if ($script:Muted) { $script:Ws.InterruptAudio() } }
                Out-Live "[Speakers $(if ($script:Muted) { 'MUTED' } else { 'on' })]" Cyan
            }
            'duplex' {
                if ($arg -notmatch '^(?i)(half|full)$') { Out-Live "duplex: $(if ($script:HalfDuplex) { 'half' } else { 'full' })" Cyan; return }
                $script:HalfDuplex = ($arg.ToLowerInvariant() -eq 'half')
                if ($script:Ws) { $script:Ws.HalfDuplex = $script:HalfDuplex }
                Out-Live "[Duplex: $arg]$(if (-not $script:HalfDuplex) { ' use headphones or the model will hear itself' })" Cyan
            }
            'transport' {
                if ($arg -notmatch '^(?i)(client|realtime)$') { Out-Live "transport: $($script:Transport)  (client|realtime)" Cyan; return }
                $script:Transport = $arg.ToLowerInvariant(); Out-Live "[Transport: $($script:Transport)]" Cyan
            }
            'grounding' { $script:Grounding = Get-Toggle $arg $script:Grounding; [void](Start-Session) }
            'tools'     { $script:ToolsOn   = Get-Toggle $arg $script:ToolsOn;   [void](Start-Session) }
            'raw'       { $script:RawDump   = Get-Toggle $arg $script:RawDump;   Out-Live "[Raw dump: $($script:RawDump)]" Cyan }
            'ask'       { $script:PermissionMode = 'ask';       Out-Live '[Mode: ASK]' Cyan }
            'autopilot' { $script:PermissionMode = 'autopilot'; Out-Live '[Mode: AUTOPILOT]' Yellow }
            'cd' {
                $d = $arg.Trim('"').Trim("'")
                if ($d -and (Test-Path -LiteralPath $d -PathType Container)) { Set-Location -LiteralPath $d; Out-Live "[CD: $(Get-Location)]" Green }
                else { Out-Live "[Not found: $d]" Red }
            }
            'shot' {
                if (-not (Test-Online)) { return }
                $note = if ($arg) { $arg } else { 'Look at my screen.' }
                try { [void](Send-Image (Get-ScreenJpegBase64)); [void](Send-UserText $note); Out-Live '[screenshot sent]' DarkYellow }
                catch { Out-Live "[Screenshot failed: $($_.Exception.Message)]" Red }
            }
            { $_ -in 'file','text' } {
                $fp = $arg.Trim('"').Trim("'")
                if (-not $fp) { Out-Live '[Usage: .file <path>]' Yellow; return }
                if (-not (Test-Path -LiteralPath $fp -PathType Leaf)) { Out-Live "[File not found: $fp]" Red; return }
                $rawFile = Get-Content -LiteralPath $fp -Raw -Encoding UTF8
                $body = if ($script:ToolsOn) { Save-RamToolOutput "file:$fp" $rawFile } else { if ($rawFile.Length -gt 20000) { $rawFile.Substring(0, 20000) + "`n[truncated]" } else { $rawFile } }
                if (Send-UserText "[Attached file: $fp]`n$body") { Out-Live "[Sent $fp ($($rawFile.Length) chars)]" DarkYellow }
            }
            default { Out-Live "[Unknown command .$cmd - try .help]" Yellow }
        }
        return
    }

    [void](Send-UserText $Text)
}

# ------------------------------------------------------------------ key input
function Handle-Key {
    param($k)
    $isTab = ($k.Key -eq [ConsoleKey]::Tab)
    if (-not $isTab) { $script:Tc = $null }
    $len = $script:Buf.Length

    if ($k.Key -eq [ConsoleKey]::Enter) {
        $text = $script:Buf.Trim()
        if ($script:Streaming) {
            End-StreamLine
            Write-Host ($script:Prompt + $script:Buf) -ForegroundColor Green
        } else {
            $script:Pos = $len; Render-Input; Write-Host ''
        }
        $script:InputVisible = $false; $script:LastLen = 0
        if ($text -and ($script:Hist.Count -eq 0 -or $script:Hist[$script:Hist.Count - 1] -ne $text)) { $script:Hist.Add($text) }
        $script:Buf = ''; $script:Pos = 0; $script:HistIdx = -1; $script:Dirty = $false
        $script:AllowAllThisTurn = $false
        Handle-Line $text
        return
    }
    if ($isTab) { Invoke-Tab (($k.Modifiers -band [ConsoleModifiers]::Shift) -ne 0); return }

    switch ($k.Key) {
        'Backspace' { if ($script:Pos -gt 0) { $script:Buf = $script:Buf.Remove($script:Pos - 1, 1); $script:Pos--; $script:Dirty = $true }; return }
        'Delete'    { if ($script:Pos -lt $len) { $script:Buf = $script:Buf.Remove($script:Pos, 1); $script:Dirty = $true }; return }
        'LeftArrow' { if ($script:Pos -gt 0) { $script:Pos--; $script:Dirty = $true }; return }
        'RightArrow'{ if ($script:Pos -lt $len) { $script:Pos++; $script:Dirty = $true }; return }
        'Home'      { $script:Pos = 0; $script:Dirty = $true; return }
        'End'       { $script:Pos = $len; $script:Dirty = $true; return }
        'UpArrow' {
            if ($script:Hist.Count -eq 0) { return }
            if ($script:HistIdx -eq -1) { $script:HistDraft = $script:Buf; $script:HistIdx = $script:Hist.Count - 1 }
            elseif ($script:HistIdx -gt 0) { $script:HistIdx-- }
            $script:Buf = $script:Hist[$script:HistIdx]; $script:Pos = $script:Buf.Length; $script:Dirty = $true; return
        }
        'DownArrow' {
            if ($script:HistIdx -eq -1) { return }
            if ($script:HistIdx -lt $script:Hist.Count - 1) { $script:HistIdx++; $script:Buf = $script:Hist[$script:HistIdx] }
            else { $script:HistIdx = -1; $script:Buf = $script:HistDraft }
            $script:Pos = $script:Buf.Length; $script:Dirty = $true; return
        }
        'Escape' {
            if ($script:Buf.Length -gt 0) { $script:Buf = ''; $script:Pos = 0; $script:Dirty = $true }
            elseif ($script:Ws) { $script:Ws.InterruptAudio() }
            return
        }
        'F2' { Set-Mic (-not ($script:Ws -and $script:Ws.MicActive)); return }
    }
    if (-not [Char]::IsControl($k.KeyChar)) {
        $script:Buf = $script:Buf.Insert($script:Pos, [string]$k.KeyChar)
        $script:Pos++; $script:Dirty = $true
    }
}

function Update-Title {
    $ws = $script:Ws
    if (-not $ws -or -not $script:S) { return }
    $short = $script:LiveModel -replace '^models/', ''
    $mic = if ($ws.MicActive) { 'MIC ' + ('|' * [Math]::Min(8, [int]($ws.MicPeak / 2000))) } else { 'mic off' }
    $st = if ($ws.IsPlaying) { 'speaking' } elseif ($script:Streaming) { 'receiving' } else { 'idle' }
    try { [Console]::Title = "Gemini Live [$($script:S.Id)] $short | $st | $mic" } catch {}
}

# ----------------------------------------------------------------------- main
try {
    if ($ListModels) { Get-LiveModels; return }

    $script:S = New-SessionState
    $script:S.Connections = 0
    Show-Status
    if (-not (Start-Session)) { Out-Live '[Starting offline - fix the problem, then use .new]' Yellow }
    Show-Prompt
    $titleTick = 0

    while (-not $script:Quit) {
        Receive-Messages

        while ([Console]::KeyAvailable) { Handle-Key ([Console]::ReadKey($true)); if ($script:Quit) { break } }
        if ($script:Quit) { break }
        if ($script:Dirty -and -not $script:Streaming) { Render-Input }

        # silence safety: close a stuck "streaming" state so the prompt returns
        if ($script:Streaming -and $script:Ws -and -not $script:Ws.IsPlaying -and ([Environment]::TickCount - $script:LastMsgTick) -gt 3000) { End-StreamLine }

        # dropped connection -> auto-resume
        if (-not $script:Dead -and $script:Ws -and -not $script:Ws.IsConnected) {
            Receive-Messages
            $why = Hide-Key $script:Ws.LastError
            if (-not $why) { $why = 'connection lost' }
            End-StreamLine
            if ($script:S.Handle -and $script:ResumeTries -lt 3) {
                $script:ResumeTries++
                Out-Live "[$why] auto-resuming session $($script:S.Id) (try $($script:ResumeTries)/3)..." Yellow
                [void](Start-Session -Resume)
            } else {
                $script:Dead = $true
                Out-Live "[Disconnected: $why]  .new = fresh session, .resume = try to continue" Red
            }
        }

        if (-not $script:Streaming -and -not $script:InputVisible) { Show-Prompt }

        $titleTick++
        if ($titleTick -ge 15) { $titleTick = 0; Update-Title }
        Start-Sleep -Milliseconds 15
    }
} finally {
    Disconnect-Live
    try { [Console]::Title = 'Windows PowerShell' } catch {}
    Write-Host "`n[Session closed]" -ForegroundColor Yellow
}
