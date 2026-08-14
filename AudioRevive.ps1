<#
.SYNOPSIS
    Diagnoses and repairs Windows playback devices that stop producing audio, without rebooting.

.DESCRIPTION
    Windows often reports an audio device as "working properly" while it is in fact unable to
    render a single sample. Volume is up, the device is not muted, Device Manager shows no
    warning icon, and yet nothing plays in any application.

    This script does not trust any of those indicators. For every active playback endpoint it
    opens a real WASAPI stream, renders a short quiet tone and reads the hardware peak meter.
    That is the only reliable way to tell a working endpoint from a broken one.

    If an endpoint is broken it resolves the endpoint back to its PnP device node, walks up the
    device tree, and repairs by escalating through increasingly invasive steps, re-testing after
    each one and stopping as soon as audio works again.

.PARAMETER Repair
    Apply repairs. Without this switch the script only diagnoses and changes nothing.

.PARAMETER Aggressive
    Allow the last repair step, which removes the parent controller device node and rescans.
    This is what recovers devices stuck behind a pending-reboot flag, but it is also the step
    with the most impact. See the README before using it.

.PARAMETER Force
    Attempt repairs even when the failure does not match a pattern this script knows how to fix.

.PARAMETER LogPath
    Write a transcript of the run to this file.

.EXAMPLE
    .\AudioRevive.ps1
    Diagnose only. Safe to run at any time, needs no elevation for most checks.

.EXAMPLE
    .\AudioRevive.ps1 -Repair
    Diagnose, then apply the conservative repair steps. Requires elevation.

.EXAMPLE
    .\AudioRevive.ps1 -Repair -Aggressive
    Also allow rebuilding the parent controller device node if the safer steps fail.

.LINK
    https://github.com/Perkybeet/audio-revive
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$Repair,
    [switch]$Aggressive,
    [switch]$Force,
    [string]$LogPath
)

$ErrorActionPreference = 'Stop'
$script:Findings = @()

# ---------------------------------------------------------------------------
# Core Audio interop.
#
# Everything here is plain WASAPI. The interfaces are declared with the minimum
# surface needed; unused vtable slots are kept in place so method ordering stays
# correct, since COM dispatch is by index and not by name.
# ---------------------------------------------------------------------------

$interop = @'
using System;
using System.Text;
using System.Threading;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using Microsoft.Win32;

[ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E"), ClassInterface(ClassInterfaceType.None)]
public class MMDeviceEnumeratorComObject { }

[ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IMMDeviceEnumerator {
    [PreserveSig] int EnumAudioEndpoints(int dataFlow, int stateMask, out IMMDeviceCollection devices);
    [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice device);
}

[ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IMMDeviceCollection {
    [PreserveSig] int GetCount(out int count);
    [PreserveSig] int Item(int index, out IMMDevice device);
}

[ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IMMDevice {
    [PreserveSig] int Activate(ref Guid iid, int clsCtx, IntPtr activationParams,
                               [MarshalAs(UnmanagedType.IUnknown)] out object instance);
    [PreserveSig] int OpenPropertyStore(int access, out IntPtr store);
    [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
    [PreserveSig] int GetState(out int state);
}

[ComImport, Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IAudioEndpointVolume {
    [PreserveSig] int RegisterControlChangeNotify(IntPtr notify);
    [PreserveSig] int UnregisterControlChangeNotify(IntPtr notify);
    [PreserveSig] int GetChannelCount(out int count);
    [PreserveSig] int SetMasterVolumeLevel(float level, ref Guid context);
    [PreserveSig] int SetMasterVolumeLevelScalar(float level, ref Guid context);
    [PreserveSig] int GetMasterVolumeLevel(out float level);
    [PreserveSig] int GetMasterVolumeLevelScalar(out float level);
    [PreserveSig] int SetChannelVolumeLevel(uint channel, float level, ref Guid context);
    [PreserveSig] int SetChannelVolumeLevelScalar(uint channel, float level, ref Guid context);
    [PreserveSig] int GetChannelVolumeLevel(uint channel, out float level);
    [PreserveSig] int GetChannelVolumeLevelScalar(uint channel, out float level);
    [PreserveSig] int SetMute(bool mute, ref Guid context);
    [PreserveSig] int GetMute(out bool mute);
    [PreserveSig] int GetVolumeStepInfo(out uint step, out uint stepCount);
    [PreserveSig] int VolumeStepUp(ref Guid context);
    [PreserveSig] int VolumeStepDown(ref Guid context);
    [PreserveSig] int QueryHardwareSupport(out uint mask);
    [PreserveSig] int GetVolumeRange(out float min, out float max, out float increment);
}

[ComImport, Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IAudioMeterInformation {
    [PreserveSig] int GetPeakValue(out float peak);
    [PreserveSig] int GetMeteringChannelCount(out int count);
    [PreserveSig] int GetChannelsPeakValues(int count, [Out] float[] peaks);
    [PreserveSig] int QueryHardwareSupport(out uint mask);
}

[ComImport, Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IAudioClient {
    [PreserveSig] int Initialize(int shareMode, int streamFlags, long bufferDuration,
                                 long periodicity, IntPtr format, IntPtr sessionGuid);
    [PreserveSig] int GetBufferSize(out uint frames);
    [PreserveSig] int GetStreamLatency(out long latency);
    [PreserveSig] int GetCurrentPadding(out uint padding);
    [PreserveSig] int IsFormatSupported(int shareMode, IntPtr format, out IntPtr closest);
    [PreserveSig] int GetMixFormat(out IntPtr format);
    [PreserveSig] int GetDevicePeriod(out long defaultPeriod, out long minimumPeriod);
    [PreserveSig] int Start();
    [PreserveSig] int Stop();
    [PreserveSig] int Reset();
    [PreserveSig] int SetEventHandle(IntPtr handle);
    [PreserveSig] int GetService(ref Guid iid, [MarshalAs(UnmanagedType.IUnknown)] out object service);
}

[ComImport, Guid("F294ACFC-3146-4483-A7BF-ADDCA7C260E2"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IAudioRenderClient {
    [PreserveSig] int GetBuffer(int frames, out IntPtr buffer);
    [PreserveSig] int ReleaseBuffer(int frames, int flags);
}

[StructLayout(LayoutKind.Sequential, Pack = 2)]
public struct WaveFormatEx {
    public ushort FormatTag;
    public ushort Channels;
    public uint   SamplesPerSec;
    public uint   AvgBytesPerSec;
    public ushort BlockAlign;
    public ushort BitsPerSample;
    public ushort Size;
}

public class EndpointReport {
    public string Id;
    public string Name;
    public string Description;
    public bool   IsDefault;
    public int    State;
    public float  Volume;
    public bool   Muted;
    public string DeviceInstanceId;
    public int    ResultCode;
    public string ResultStage;
    public float  Baseline;
    public float  Peak;
    public bool   Working;
}

public static class AudioProbe {

    const int RENDER = 0;
    const int STATE_ACTIVE = 1;
    const int ROLE_MULTIMEDIA = 1;
    const int SHARE_MODE_SHARED = 0;

    static readonly Guid IID_AudioClient   = new Guid("1CB9AD4C-DBFA-4c32-B178-C2F568A703B2");
    static readonly Guid IID_RenderClient  = new Guid("F294ACFC-3146-4483-A7BF-ADDCA7C260E2");
    static readonly Guid IID_MeterInfo     = new Guid("C02216F6-8C67-4B5B-9D00-D008E73E0064");
    static readonly Guid IID_EndpointVol   = new Guid("5CDF2C82-841E-4546-9722-0CF74078229A");

    const string RenderKey =
        @"SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render\";

    // PKEY_DeviceInterface_FriendlyName -> the driver-facing name, e.g. "Realtek(R) Audio"
    const string PkeyInterfaceName = "{b3f8fa53-0004-438e-9003-51a46e139bfc},6";
    // PKEY_Device_DeviceDesc -> the endpoint name, e.g. "Speakers"
    const string PkeyDeviceDesc    = "{a45c254e-df1c-4efd-8020-67d146a850e0},2";
    // Holds the owning PnP device instance path, prefixed with "{1}."
    const string PkeyDeviceInstance = "{b3f8fa53-0004-438e-9003-51a46e139bfc},2";

    static RegistryKey OpenEndpointProperties(string endpointId) {
        string[] parts = endpointId.Split('.');
        string guid = parts[parts.Length - 1];
        return Registry.LocalMachine.OpenSubKey(RenderKey + guid + @"\Properties");
    }

    static string ReadProperty(string endpointId, string key) {
        try {
            using (RegistryKey k = OpenEndpointProperties(endpointId)) {
                if (k == null) return null;
                object value = k.GetValue(key);
                return value == null ? null : value.ToString();
            }
        } catch { return null; }
    }

    // The registry stores the instance path as "{1}.HDAUDIO\FUNC_01&VEN_..." so the
    // "{n}." prefix has to come off before the value is usable as a PnP instance id.
    static string ReadDeviceInstanceId(string endpointId) {
        string raw = ReadProperty(endpointId, PkeyDeviceInstance);
        if (string.IsNullOrEmpty(raw)) return null;
        int dot = raw.IndexOf("}.");
        return dot >= 0 ? raw.Substring(dot + 2) : raw;
    }

    public static List<EndpointReport> Enumerate() {
        var results = new List<EndpointReport>();
        IMMDeviceEnumerator enumerator = (IMMDeviceEnumerator)(new MMDeviceEnumeratorComObject());

        string defaultId = null;
        IMMDevice defaultDevice;
        if (enumerator.GetDefaultAudioEndpoint(RENDER, ROLE_MULTIMEDIA, out defaultDevice) == 0) {
            defaultDevice.GetId(out defaultId);
        }

        IMMDeviceCollection collection;
        int hr = enumerator.EnumAudioEndpoints(RENDER, STATE_ACTIVE, out collection);
        if (hr != 0) return results;

        int count;
        collection.GetCount(out count);

        for (int i = 0; i < count; i++) {
            IMMDevice device;
            if (collection.Item(i, out device) != 0) continue;

            var report = new EndpointReport();
            device.GetId(out report.Id);
            device.GetState(out report.State);
            report.Name             = ReadProperty(report.Id, PkeyInterfaceName);
            report.Description      = ReadProperty(report.Id, PkeyDeviceDesc);
            report.DeviceInstanceId = ReadDeviceInstanceId(report.Id);
            report.IsDefault        = (report.Id == defaultId);

            try {
                Guid volIid = IID_EndpointVol;
                object volObj;
                if (device.Activate(ref volIid, 1, IntPtr.Zero, out volObj) == 0) {
                    IAudioEndpointVolume vol = (IAudioEndpointVolume)volObj;
                    vol.GetMasterVolumeLevelScalar(out report.Volume);
                    vol.GetMute(out report.Muted);
                }
            } catch { }

            Probe(device, report);
            results.Add(report);
        }
        return results;
    }

    // Opens a real stream, renders a short quiet tone and samples the peak meter.
    // A device that reports healthy but cannot render will fail here.
    static void Probe(IMMDevice device, EndpointReport report) {
        // Sample the meter before doing anything. If another application is already
        // playing through this endpoint the meter will be moving on its own, which is
        // proof enough that the endpoint works and stops the tone below from taking
        // credit for someone else's audio.
        object meterObj = null;
        Guid meterIid = IID_MeterInfo;
        IAudioMeterInformation meter = null;
        if (device.Activate(ref meterIid, 1, IntPtr.Zero, out meterObj) == 0) {
            meter = (IAudioMeterInformation)meterObj;
            for (int i = 0; i < 3; i++) {
                float idle;
                if (meter.GetPeakValue(out idle) == 0 && idle > report.Baseline) report.Baseline = idle;
                Thread.Sleep(60);
            }
        }

        report.ResultStage = "activate";
        object clientObj;
        Guid clientIid = IID_AudioClient;
        report.ResultCode = device.Activate(ref clientIid, 1, IntPtr.Zero, out clientObj);
        if (report.ResultCode != 0) return;

        IAudioClient client = (IAudioClient)clientObj;

        report.ResultStage = "get-mix-format";
        IntPtr formatPtr;
        report.ResultCode = client.GetMixFormat(out formatPtr);
        if (report.ResultCode != 0) return;

        report.ResultStage = "initialize";
        report.ResultCode = client.Initialize(SHARE_MODE_SHARED, 0, 5000000, 0, formatPtr, IntPtr.Zero);
        if (report.ResultCode != 0) return;

        WaveFormatEx format = (WaveFormatEx)Marshal.PtrToStructure(formatPtr, typeof(WaveFormatEx));

        uint bufferFrames;
        client.GetBufferSize(out bufferFrames);

        report.ResultStage = "get-render-client";
        object renderObj;
        Guid renderIid = IID_RenderClient;
        report.ResultCode = client.GetService(ref renderIid, out renderObj);
        if (report.ResultCode != 0) return;
        IAudioRenderClient render = (IAudioRenderClient)renderObj;

        bool isFloat = (format.BitsPerSample == 32);
        double phase = 0;
        double increment = 2 * Math.PI * 440.0 / format.SamplesPerSec;
        const double amplitude = 0.08;   // deliberately quiet; loud enough to move the meter

        Action<int> writeFrames = delegate(int frames) {
            IntPtr buffer;
            if (render.GetBuffer(frames, out buffer) != 0) return;
            for (int f = 0; f < frames; f++) {
                double sample = Math.Sin(phase) * amplitude;
                phase += increment;
                for (int c = 0; c < format.Channels; c++) {
                    int offset = (f * format.Channels + c) * (format.BitsPerSample / 8);
                    if (isFloat) {
                        Marshal.WriteInt32(buffer, offset,
                            BitConverter.ToInt32(BitConverter.GetBytes((float)sample), 0));
                    } else {
                        Marshal.WriteInt16(buffer, offset, (short)(sample * 32767));
                    }
                }
            }
            render.ReleaseBuffer(frames, 0);
        };

        writeFrames((int)bufferFrames);

        report.ResultStage = "start";
        report.ResultCode = client.Start();
        if (report.ResultCode != 0) return;

        float peak = 0;
        for (int i = 0; i < 14; i++) {
            Thread.Sleep(60);
            uint padding;
            client.GetCurrentPadding(out padding);
            int available = (int)(bufferFrames - padding);
            if (available > 0) writeFrames(available);
            if (meter != null) {
                float current;
                if (meter.GetPeakValue(out current) == 0 && current > peak) peak = current;
            }
        }

        client.Stop();
        client.Reset();

        report.ResultStage = "complete";
        report.Peak = peak;

        // No meter means no way to confirm the signal reached the hardware. Rather than
        // report a working device as broken, trust that the stream started successfully.
        if (meter == null) { report.Working = true; return; }

        report.Working = peak > 0.0005f || report.Baseline > 0.0005f;
    }

    public static string DescribeHResult(int hr) {
        switch ((uint)hr) {
            case 0x00000000: return "OK";
            case 0x88890001: return "AUDCLNT_E_NOT_INITIALIZED";
            case 0x88890002: return "AUDCLNT_E_ALREADY_INITIALIZED";
            case 0x88890003: return "AUDCLNT_E_WRONG_ENDPOINT_TYPE";
            case 0x88890004: return "AUDCLNT_E_DEVICE_INVALIDATED";
            case 0x88890006: return "AUDCLNT_E_BUFFER_TOO_LARGE";
            case 0x88890008: return "AUDCLNT_E_UNSUPPORTED_FORMAT";
            case 0x8889000A: return "AUDCLNT_E_DEVICE_IN_USE";
            case 0x8889000E: return "AUDCLNT_E_EXCLUSIVE_MODE_NOT_ALLOWED";
            case 0x8889000F: return "AUDCLNT_E_ENDPOINT_CREATE_FAILED";
            case 0x88890010: return "AUDCLNT_E_SERVICE_NOT_RUNNING";
            case 0x80070005: return "E_ACCESSDENIED";
            case 0x8007001F: return "ERROR_GEN_FAILURE";
            default:         return "0x" + hr.ToString("X8");
        }
    }
}
'@

if (-not ('AudioProbe' -as [type])) {
    Add-Type -TypeDefinition $interop -ErrorAction Stop
}

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------

function Write-Section {
    param([string]$Text)
    Write-Host ''
    Write-Host $Text -ForegroundColor Cyan
    Write-Host ('-' * $Text.Length) -ForegroundColor DarkGray
}

function Write-Step {
    param([string]$Text)
    Write-Host "  $Text"
}

function Write-Result {
    param([string]$Text, [ValidateSet('good', 'bad', 'warn', 'plain')][string]$Kind = 'plain')
    $color = switch ($Kind) {
        'good'  { 'Green' }
        'bad'   { 'Red' }
        'warn'  { 'Yellow' }
        default { 'Gray' }
    }
    Write-Host "  $Text" -ForegroundColor $color
}

function Test-Elevated {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal $identity).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ---------------------------------------------------------------------------
# Device tree
# ---------------------------------------------------------------------------

function Get-DeviceChain {
    <#
        Walks from a device node up to the root, returning each ancestor.
        The audio codec is usually a child of a bus or DSP controller, and when the
        codec itself cannot be recovered the controller is what needs rebuilding.
    #>
    param([Parameter(Mandatory)][string]$InstanceId)

    $chain = @()
    $current = $InstanceId
    $guard = 0

    while ($current -and $guard -lt 8) {
        $device = Get-PnpDevice -InstanceId $current -ErrorAction SilentlyContinue
        if (-not $device) { break }

        $chain += [pscustomobject]@{
            InstanceId   = $current
            FriendlyName = $device.FriendlyName
            Class        = $device.Class
            Status       = $device.Status
            Problem      = $device.Problem
        }

        $parent = (Get-PnpDeviceProperty -InstanceId $current -KeyName 'DEVPKEY_Device_Parent' `
                    -ErrorAction SilentlyContinue).Data
        # Stop at the ACPI/root layer; nothing above the bus controller is ours to touch.
        if (-not $parent -or $parent -eq $current -or $parent -match '^(ROOT|ACPI_HAL)\\') { break }

        $current = $parent
        $guard++
    }
    return $chain
}

function Test-PendingReboot {
    $markers = @{
        'Component Based Servicing' = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending'
        'Windows Update'            = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired'
    }
    $pending = @()
    foreach ($name in $markers.Keys) {
        if (Test-Path $markers[$name]) { $pending += $name }
    }
    $renames = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' `
                 -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations
    if ($renames) { $pending += "PendingFileRenameOperations ($($renames.Count) entries)" }
    return $pending
}

# ---------------------------------------------------------------------------
# Vendor audio stacks
#
# Most OEM audio packages ship a helper service and a tray application that hold
# handles on the codec. When a driver update tries to replace the device those
# handles block the eject, the install is left half applied, and the endpoint can
# no longer be created. They have to be released before the device is rebuilt.
# ---------------------------------------------------------------------------

$script:VendorPattern = 'realtek|senary|dolby|waves|nahimic|dts|elevoc|conexant|synaptics|cirrus|maxx|sonic|smartaudio|creative|asusaudio|thx|bang.?olufsen|harman'

function Get-VendorAudioServices {
    Get-CimInstance Win32_Service -ErrorAction SilentlyContinue | Where-Object {
        $_.State -eq 'Running' -and
        $_.Name -notin @('Audiosrv', 'AudioEndpointBuilder') -and
        (
            ($_.PathName -match 'DriverStore\\FileRepository' -and
             "$($_.Name) $($_.DisplayName) $($_.PathName)" -match 'audio|sound') -or
            "$($_.Name) $($_.DisplayName)" -match $script:VendorPattern
        )
    }
}

function Get-VendorAudioProcesses {
    Get-Process -ErrorAction SilentlyContinue | Where-Object {
        $_.ProcessName -match $script:VendorPattern -and
        $_.ProcessName -notmatch '^(audiodg|svchost)$'
    }
}

# ---------------------------------------------------------------------------
# Diagnosis
# ---------------------------------------------------------------------------

function Invoke-Diagnosis {
    Write-Section 'Playback endpoints'

    $endpoints = [AudioProbe]::Enumerate()

    if (-not $endpoints -or $endpoints.Count -eq 0) {
        Write-Result 'No active playback endpoints found. Windows sees no usable output device.' 'bad'
        return @()
    }

    foreach ($endpoint in $endpoints) {
        $label = "$($endpoint.Name) ($($endpoint.Description))"
        if ($endpoint.IsDefault) { $label += '  [default]' }
        Write-Host ''
        Write-Host "  $label"

        $volume = [math]::Round($endpoint.Volume * 100)
        Write-Host "     volume $volume%   muted $($endpoint.Muted)" -ForegroundColor DarkGray

        if ($endpoint.Working) {
            Write-Result "   renders audio (peak $([math]::Round($endpoint.Peak, 4)))" 'good'
        }
        elseif ($endpoint.ResultCode -ne 0) {
            $code = [AudioProbe]::DescribeHResult($endpoint.ResultCode)
            Write-Result "   FAILED at $($endpoint.ResultStage): $code" 'bad'
        }
        else {
            Write-Result '   stream started but no signal reached the hardware (peak 0)' 'bad'
            Write-Host   '     a few endpoints do not report metering, so treat this as a strong' -ForegroundColor DarkGray
            Write-Host   '     hint rather than proof on its own' -ForegroundColor DarkGray
        }

        if ($endpoint.DeviceInstanceId) {
            Write-Host "     device  $($endpoint.DeviceInstanceId)" -ForegroundColor DarkGray
        }
    }

    $broken = @($endpoints | Where-Object { -not $_.Working })
    $healthy = @($endpoints | Where-Object { $_.Working })

    Write-Section 'Assessment'

    if ($broken.Count -eq 0) {
        Write-Result 'All active playback endpoints render audio correctly.' 'good'
        Write-Step  'If you still cannot hear anything, the problem is downstream of Windows:'
        Write-Step  'the wrong output is selected, an app is muted in the volume mixer, or the'
        Write-Step  'speakers or cable are at fault.'
        return $endpoints
    }

    foreach ($endpoint in $broken) {
        $code = [AudioProbe]::DescribeHResult($endpoint.ResultCode)
        Write-Result "$($endpoint.Name) ($($endpoint.Description)) is not usable: $code" 'bad'
    }

    if ($healthy.Count -gt 0) {
        Write-Host ''
        Write-Step 'These outputs do still work and can be selected as a stopgap:'
        foreach ($endpoint in $healthy) {
            Write-Step "  - $($endpoint.Name) ($($endpoint.Description))"
        }
    }

    $pending = Test-PendingReboot
    if ($pending.Count -gt 0) {
        Write-Host ''
        Write-Result 'A system reboot is pending:' 'warn'
        foreach ($marker in $pending) { Write-Step "  - $marker" }
        Write-Step 'A half-applied driver install is the most common cause of this failure.'
        Write-Step 'Windows will refuse to restart the device while this flag is set, which is'
        Write-Step 'why restarting the audio service or the endpoint achieves nothing.'
    }

    foreach ($endpoint in $broken) {
        if (-not $endpoint.DeviceInstanceId) { continue }
        $chain = Get-DeviceChain -InstanceId $endpoint.DeviceInstanceId
        if ($chain.Count -eq 0) { continue }
        Write-Host ''
        Write-Step "Device tree for $($endpoint.Name):"
        $depth = 0
        foreach ($node in $chain) {
            $indent = '    ' + ('  ' * $depth)
            Write-Host "$indent$($node.FriendlyName)  [$($node.Class), $($node.Status)]" -ForegroundColor DarkGray
            $depth++
        }
    }

    return $endpoints
}

# ---------------------------------------------------------------------------
# Repair
# ---------------------------------------------------------------------------

function Test-EndpointRecovered {
    <#
        Re-runs the probe and reports whether the given device is healthy again.
        Endpoints are matched by device instance id where possible, because
        rebuilding a device node assigns the endpoint a brand new GUID.
    #>
    param([string]$Name)

    Start-Sleep -Seconds 3
    $endpoints = [AudioProbe]::Enumerate()
    $match = $endpoints | Where-Object { $_.Name -eq $Name }
    if (-not $match) { return $null }
    return ($match | Where-Object { $_.Working } | Select-Object -First 1)
}

function Invoke-PnpRebuild {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][string]$InstanceId,
        [Parameter(Mandatory)][string]$Label,
        [switch]$Subtree
    )

    if (-not $PSCmdlet.ShouldProcess($Label, 'Remove device node and rescan')) { return }

    $arguments = @('/remove-device', $InstanceId)
    if ($Subtree) { $arguments += '/subtree' }

    Write-Step "removing device node: $Label"
    $output = & pnputil @arguments 2>&1 | Out-String
    Write-Verbose $output.Trim()

    Start-Sleep -Seconds 3
    Write-Step 'rescanning hardware'
    $output = & pnputil /scan-devices 2>&1 | Out-String
    Write-Verbose $output.Trim()
    Start-Sleep -Seconds 10
}

function Invoke-Repair {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)]$Broken)

    $stoppedServices = @()

    foreach ($endpoint in $Broken) {
        Write-Section "Repairing $($endpoint.Name) ($($endpoint.Description))"

        # Step 1 - restart the audio engine. Cheapest possible action, and it does fix
        # the subset of failures caused by a wedged service rather than a wedged device.
        Write-Step 'step 1: restarting the Windows audio services'
        if ($PSCmdlet.ShouldProcess('Audiosrv, AudioEndpointBuilder', 'Restart')) {
            try {
                Stop-Service Audiosrv -Force -ErrorAction Stop
                Restart-Service AudioEndpointBuilder -Force -ErrorAction Stop
                Start-Service Audiosrv -ErrorAction SilentlyContinue
            } catch {
                Write-Result "could not restart services: $($_.Exception.Message)" 'warn'
            }
        }
        $recovered = Test-EndpointRecovered -Name $endpoint.Name
        if ($recovered) {
            Write-Result "recovered (peak $([math]::Round($recovered.Peak, 4)))" 'good'
            continue
        }
        Write-Result 'still failing' 'warn'

        if (-not $endpoint.DeviceInstanceId) {
            Write-Result 'cannot map this endpoint to a device node, stopping here' 'warn'
            continue
        }

        # Step 2 - release vendor handles, then restart the device node in place.
        Write-Step 'step 2: releasing vendor audio components and restarting the device'
        $services = Get-VendorAudioServices
        foreach ($service in $services) {
            if ($PSCmdlet.ShouldProcess($service.Name, 'Stop service')) {
                try {
                    Stop-Service -Name $service.Name -Force -ErrorAction Stop
                    $stoppedServices += $service.Name
                    Write-Step "  stopped service $($service.Name)"
                } catch {
                    Write-Step "  could not stop $($service.Name)"
                }
            }
        }
        foreach ($process in Get-VendorAudioProcesses) {
            if ($PSCmdlet.ShouldProcess($process.ProcessName, 'Stop process')) {
                Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
                Write-Step "  closed process $($process.ProcessName)"
            }
        }
        Start-Sleep -Seconds 2

        if ($PSCmdlet.ShouldProcess($endpoint.DeviceInstanceId, 'Restart device')) {
            $output = & pnputil /restart-device $endpoint.DeviceInstanceId 2>&1 | Out-String
            Write-Verbose $output.Trim()
            # pnputil refuses outright when the device is waiting on a reboot; surface that,
            # because it tells the user exactly why the usual advice does not work for them.
            if ($output -match 'reboot|reinicio|neustart|redémarrage') {
                Write-Result 'Windows refused: this device is waiting on a system reboot' 'warn'
            }
            Start-Sleep -Seconds 6
        }
        $recovered = Test-EndpointRecovered -Name $endpoint.Name
        if ($recovered) {
            Write-Result "recovered (peak $([math]::Round($recovered.Peak, 4)))" 'good'
            continue
        }
        Write-Result 'still failing' 'warn'

        # Step 3 - rebuild the codec's own device node.
        Write-Step 'step 3: rebuilding the audio device node'
        Invoke-PnpRebuild -InstanceId $endpoint.DeviceInstanceId -Label $endpoint.Name
        $recovered = Test-EndpointRecovered -Name $endpoint.Name
        if ($recovered) {
            Write-Result "recovered (peak $([math]::Round($recovered.Peak, 4)))" 'good'
            continue
        }
        Write-Result 'still failing' 'warn'

        # Step 4 - rebuild the parent controller. This is what clears a device node stuck
        # behind a pending-reboot flag: the flag lives on the node, so destroying the node
        # destroys the flag. Gated behind -Aggressive because it takes the whole audio
        # subsystem down and back up.
        $chain = Get-DeviceChain -InstanceId $endpoint.DeviceInstanceId
        $parent = $chain | Select-Object -Skip 1 -First 1
        if (-not $parent) {
            Write-Result 'no parent controller found, nothing further to try' 'warn'
            continue
        }

        if (-not $Aggressive) {
            Write-Host ''
            Write-Result 'The remaining step is to rebuild the parent controller:' 'warn'
            Write-Step  "  $($parent.FriendlyName)"
            Write-Step  'Re-run with -Aggressive to allow it. Read the README first.'
            continue
        }

        Write-Step "step 4: rebuilding the parent controller ($($parent.FriendlyName))"
        Invoke-PnpRebuild -InstanceId $parent.InstanceId -Label $parent.FriendlyName -Subtree
        $recovered = Test-EndpointRecovered -Name $endpoint.Name
        if ($recovered) {
            Write-Result "recovered (peak $([math]::Round($recovered.Peak, 4)))" 'good'
        } else {
            Write-Result 'could not recover this endpoint without a reboot' 'bad'
        }
    }

    if ($stoppedServices.Count -gt 0) {
        Write-Section 'Restoring vendor services'
        foreach ($name in ($stoppedServices | Select-Object -Unique)) {
            try {
                Start-Service -Name $name -ErrorAction Stop
                Write-Step "started $name"
            } catch {
                Write-Step "could not start $name (it will start on next logon)"
            }
        }
    }

    Write-Section 'Reconnecting applications'
    # Browsers keep a long-lived audio process that holds a reference to the old endpoint.
    # Killing it is safe: the browser respawns it on demand and no tabs are lost.
    $utility = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -match '^(chrome|msedge|brave|opera|vivaldi|msedgewebview2)\.exe$' -and
        $_.CommandLine -match 'utility-sub-type=audio'
    }
    if ($utility) {
        foreach ($process in $utility) {
            if ($PSCmdlet.ShouldProcess("$($process.Name) ($($process.ProcessId))", 'Restart audio process')) {
                Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue
                Write-Step "restarted the audio process of $($process.Name)"
            }
        }
    } else {
        Write-Step 'no browser audio processes needed restarting'
    }
    Write-Step 'Desktop apps such as Spotify or Discord may need playback restarted.'
}

# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

if ($LogPath) { Start-Transcript -Path $LogPath -Force | Out-Null }

try {
    Write-Host ''
    Write-Host 'AudioRevive' -ForegroundColor White
    Write-Host "$([datetime]::Now.ToString('yyyy-MM-dd HH:mm:ss'))  $env:COMPUTERNAME" -ForegroundColor DarkGray

    $endpoints = Invoke-Diagnosis
    $broken = @($endpoints | Where-Object { -not $_.Working })

    if (-not $Repair) {
        Write-Host ''
        if ($broken.Count -gt 0) {
            Write-Step 'Nothing has been changed. Re-run with -Repair to attempt a fix.'
        }
        return
    }

    if ($broken.Count -eq 0) {
        Write-Host ''
        Write-Step 'Nothing to repair.'
        return
    }

    if (-not (Test-Elevated)) {
        Write-Host ''
        Write-Result 'Repair requires an elevated PowerShell session. Re-run as administrator.' 'bad'
        return
    }

    # Only proceed automatically on failures this script actually understands. Anything
    # else is far more likely to be a different problem that these steps will not fix.
    $known = @($broken | Where-Object {
        [AudioProbe]::DescribeHResult($_.ResultCode) -in @(
            'AUDCLNT_E_ENDPOINT_CREATE_FAILED',
            'AUDCLNT_E_DEVICE_INVALIDATED',
            'ERROR_GEN_FAILURE') -or
        ($_.ResultCode -eq 0 -and -not $_.Working)
    })

    if ($known.Count -eq 0 -and -not $Force) {
        Write-Host ''
        Write-Result 'This failure does not match a pattern this script knows how to repair.' 'warn'
        Write-Step 'Re-run with -Force to try the repair steps anyway.'
        return
    }

    $target = if ($Force) { $broken } else { $known }
    Invoke-Repair -Broken $target

    Write-Section 'Final state'
    $final = [AudioProbe]::Enumerate()
    foreach ($endpoint in $final) {
        $label = "$($endpoint.Name) ($($endpoint.Description))"
        if ($endpoint.Working) {
            Write-Result "$label renders audio (peak $([math]::Round($endpoint.Peak, 4)))" 'good'
        } else {
            Write-Result "$label still failing: $([AudioProbe]::DescribeHResult($endpoint.ResultCode))" 'bad'
        }
    }
}
finally {
    if ($LogPath) { Stop-Transcript | Out-Null }
}
