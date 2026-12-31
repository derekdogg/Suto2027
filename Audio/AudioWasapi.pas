unit AudioWasapi;

// Live output for the audio engine: WASAPI shared mode, event-driven, on a
// dedicated real-time thread.
//
//   * The script thread never touches the engine. It sends TAudioCommands
//     through a lock-free single-producer/single-consumer queue; the audio
//     thread applies them at the start of each period, then renders straight
//     into the device buffer. Nothing is dropped: a full queue makes the
//     sender wait for the audio thread to catch up.
//   * The engine clock is the device clock: it advances by exactly the frames
//     the device takes. NowSample interpolates between periods with the
//     performance counter, so the time a script reads moves smoothly.
//   * The stream is opened as 32-bit float stereo at the engine's rate with
//     AUTOCONVERTPCM, so Windows converts to whatever the device runs at, and
//     a device change never needs the engine rebuilt.
//   * Device changes and losses (default device switched, headphones pulled,
//     driver reset) close the stream and open the new default device; the
//     engine, its voices and its clock carry on. With no device at all the
//     thread keeps the clock running in real time and retries every 500 ms.
//   * The thread registers with MMCSS ("Pro Audio"), masks floating-point
//     exceptions and flushes denormals to zero. An exception inside a period
//     is caught, counted, reported through Status and the device reopened:
//     the thread does not die.

interface

{$Q-}{$R-}
{$WARN SYMBOL_PLATFORM OFF}

uses
  Winapi.Windows, System.SysUtils, System.Classes, System.SyncObjs, AudioEngine;

type
  // Single producer (script thread), single consumer (audio thread).
  TCommandQueue = class
  private
    FSlots: array of TAudioCommand;
    FMask: Int64;
    FHead: Int64;    // next to read (consumer)
    FTail: Int64;    // next to write (producer)
  public
    constructor Create(Capacity: Integer);
    function TryPush(const C: TAudioCommand): Boolean;
    function TryPop(out C: TAudioCommand): Boolean;
    function Count: Integer;
  end;

  TOutputStatus = record
    Running: Boolean;          // a device stream is open
    DeviceName: string;
    DeviceRate: Integer;       // the device mix rate (Windows converts to it)
    LatencySec: Double;        // audio queued ahead of the device
    PeriodSec: Double;
    LowLatency: Boolean;       // a short-period (IAudioClient3) stream
    Channels: Integer;         // device channels written (stereo fills the first two)
    DeviceChanges: Integer;
    Underruns: Int64;
    Errors: Integer;
    LastError: string;
    CpuPercent: Double;        // render time / real time, smoothed
  end;

  TAudioOutput = class(TThread)
  private
    FEngine: TAudioEngine;
    FQueue: TCommandQueue;
    FWake: TEvent;               // device "buffer ready" event, also used to wake us
    FTargetSec: Double;
    FReopen: Integer;            // set by the device notifications
    // Published for the script thread (seqlock).
    FPubSeq: Int64;
    FPubPos: Int64;
    FPubStamp: Int64;
    FPubStats: TAudioStats;
    FPubPolyphony: Integer;
    FStatusLock: TCriticalSection;
    FStatus: TOutputStatus;
    FCpu: Double;
    FStarted: TEvent;
    procedure Publish;
    procedure SetError(const Msg: string);
  protected
    procedure Execute; override;
  public
    // TargetLatencySec: how much audio to keep queued ahead of the device.
    constructor Create(Engine: TAudioEngine; TargetLatencySec: Double);
    destructor Destroy; override;
    // Script thread. Waits (up to TimeoutMs) while the queue is full.
    function Send(const C: TAudioCommand; TimeoutMs: Cardinal = 2000): Boolean;
    // Engine clock now, in samples, smoothed between periods.
    function NowSample: Int64;
    function Stats(out Polyphony: Integer): TAudioStats;
    function Status: TOutputStatus;
    // Waits until the thread has tried its first device open.
    procedure WaitStarted(TimeoutMs: Cardinal);
    // Closes and reopens the device as a device change would (for tests).
    procedure ForceReopen;
    property Commands: TCommandQueue read FQueue;
  end;

implementation

uses
  Winapi.ActiveX, Winapi.MMSystem, System.Math, System.Diagnostics, System.Win.ComObj,
  Winapi.PropSys, AudioDsp;

// ---- COM declarations (Windows SDK mmdeviceapi.h / audioclient.h) -----------

const
  CLSID_MMDeviceEnumerator: TGUID = '{BCDE0395-E52F-467C-8E3D-C4579291692E}';
  IID_IAudioClient: TGUID = '{1CB9AD4C-DBFA-4C32-B178-C2F568A703B2}';
  IID_IAudioRenderClient: TGUID = '{F294ACFC-3146-4483-A7BF-ADDCA7C260E2}';
  KSDATAFORMAT_SUBTYPE_IEEE_FLOAT: TGUID = '{00000003-0000-0010-8000-00AA00389B71}';
  PKEY_Device_FriendlyName: TPropertyKey = (fmtid: '{A45C254E-DF1C-4EFD-8020-67D146A850E0}'; pid: 14);

  eRender = 0;
  eConsole = 0;
  AUDCLNT_SHAREMODE_SHARED = 0;
  AUDCLNT_STREAMFLAGS_EVENTCALLBACK    = $00040000;
  AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY = $08000000;
  AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM   = $80000000;
  AUDCLNT_E_DEVICE_INVALIDATED = HRESULT($88890004);
  STGM_READ = 0;
  WAVE_FORMAT_EXTENSIBLE = $FFFE;
  SPEAKER_FRONT_LEFT = 1;
  SPEAKER_FRONT_RIGHT = 2;

type
  IMMNotificationClient = interface(IUnknown)
    ['{7991EEC9-7E89-4D85-8390-6C703CEC60C0}']
    function OnDeviceStateChanged(pwstrDeviceId: LPCWSTR; dwNewState: DWORD): HRESULT; stdcall;
    function OnDeviceAdded(pwstrDeviceId: LPCWSTR): HRESULT; stdcall;
    function OnDeviceRemoved(pwstrDeviceId: LPCWSTR): HRESULT; stdcall;
    function OnDefaultDeviceChanged(flow: DWORD; role: DWORD; pwstrDefaultDeviceId: LPCWSTR): HRESULT; stdcall;
    function OnPropertyValueChanged(pwstrDeviceId: LPCWSTR; const key: TPropertyKey): HRESULT; stdcall;
  end;

  IMMDevice = interface(IUnknown)
    ['{D666063F-1587-4E43-81F1-B948E807363F}']
    function Activate(const iid: TGUID; dwClsCtx: DWORD; pActivationParams: Pointer; out ppInterface): HRESULT; stdcall;
    function OpenPropertyStore(stgmAccess: DWORD; out ppProperties: IPropertyStore): HRESULT; stdcall;
    function GetId(out ppstrId: LPWSTR): HRESULT; stdcall;
    function GetState(out pdwState: DWORD): HRESULT; stdcall;
  end;

  IMMDeviceEnumerator = interface(IUnknown)
    ['{A95664D2-9614-4F35-A746-DE8DB63617E6}']
    function EnumAudioEndpoints(dataFlow: DWORD; dwStateMask: DWORD; out ppDevices: IUnknown): HRESULT; stdcall;
    function GetDefaultAudioEndpoint(dataFlow: DWORD; role: DWORD; out ppEndpoint: IMMDevice): HRESULT; stdcall;
    function GetDevice(pwstrId: LPCWSTR; out ppDevice: IMMDevice): HRESULT; stdcall;
    function RegisterEndpointNotificationCallback(const pClient: IMMNotificationClient): HRESULT; stdcall;
    function UnregisterEndpointNotificationCallback(const pClient: IMMNotificationClient): HRESULT; stdcall;
  end;

  IAudioClient = interface(IUnknown)
    ['{1CB9AD4C-DBFA-4C32-B178-C2F568A703B2}']
    function Initialize(ShareMode: DWORD; StreamFlags: DWORD; hnsBufferDuration: Int64;
      hnsPeriodicity: Int64; pFormat: PWaveFormatEx; AudioSessionGuid: PGUID): HRESULT; stdcall;
    function GetBufferSize(out pNumBufferFrames: UINT32): HRESULT; stdcall;
    function GetStreamLatency(out phnsLatency: Int64): HRESULT; stdcall;
    function GetCurrentPadding(out pNumPaddingFrames: UINT32): HRESULT; stdcall;
    function IsFormatSupported(ShareMode: DWORD; pFormat: PWaveFormatEx; out ppClosestMatch: PWaveFormatEx): HRESULT; stdcall;
    function GetMixFormat(out ppDeviceFormat: PWaveFormatEx): HRESULT; stdcall;
    function GetDevicePeriod(out phnsDefaultDevicePeriod: Int64; out phnsMinimumDevicePeriod: Int64): HRESULT; stdcall;
    function Start: HRESULT; stdcall;
    function Stop: HRESULT; stdcall;
    function Reset: HRESULT; stdcall;
    function SetEventHandle(eventHandle: THandle): HRESULT; stdcall;
    function GetService(const riid: TGUID; out ppv): HRESULT; stdcall;
  end;

  // Windows 10+: shared-mode streams with periods shorter than the default.
  IAudioClient3 = interface(IAudioClient)
    ['{7ED4EE07-8E67-4CD4-8C1A-2B7A5987AD42}']
    // IAudioClient2
    function IsOffloadCapable(Category: DWORD; out pbOffloadCapable: BOOL): HRESULT; stdcall;
    function SetClientProperties(pProperties: Pointer): HRESULT; stdcall;
    function GetBufferSizeLimits(pFormat: PWaveFormatEx; bEventDriven: BOOL;
      out phnsMinBufferDuration, phnsMaxBufferDuration: Int64): HRESULT; stdcall;
    // IAudioClient3
    function GetSharedModeEnginePeriod(pFormat: PWaveFormatEx; out pDefaultPeriodInFrames,
      pFundamentalPeriodInFrames, pMinPeriodInFrames, pMaxPeriodInFrames: UINT32): HRESULT; stdcall;
    function GetCurrentSharedModeEnginePeriod(out ppFormat: PWaveFormatEx;
      out pCurrentPeriodInFrames: UINT32): HRESULT; stdcall;
    function InitializeSharedAudioStream(StreamFlags: DWORD; PeriodInFrames: UINT32;
      pFormat: PWaveFormatEx; AudioSessionGuid: PGUID): HRESULT; stdcall;
  end;

  IAudioRenderClient = interface(IUnknown)
    ['{F294ACFC-3146-4483-A7BF-ADDCA7C260E2}']
    function GetBuffer(NumFramesRequested: UINT32; out ppData: PByte): HRESULT; stdcall;
    function ReleaseBuffer(NumFramesWritten: UINT32; dwFlags: DWORD): HRESULT; stdcall;
  end;

  TFloatArray = array[0..(MaxInt div SizeOf(Single)) - 1] of Single;
  PFloatArray = ^TFloatArray;
  PWaveFormatExtensibleRec = ^TWaveFormatExtensible;
  TWaveFormatExtensible = packed record
    Format: TWaveFormatEx;
    wValidBitsPerSample: Word;
    dwChannelMask: DWORD;
    SubFormat: TGUID;
  end;

  // Device notifications arrive on a system thread: just flag a reopen.
  TDeviceWatcher = class(TInterfacedObject, IMMNotificationClient)
  private
    FOwner: TAudioOutput;
  public
    constructor Create(Owner: TAudioOutput);
    function OnDeviceStateChanged(pwstrDeviceId: LPCWSTR; dwNewState: DWORD): HRESULT; stdcall;
    function OnDeviceAdded(pwstrDeviceId: LPCWSTR): HRESULT; stdcall;
    function OnDeviceRemoved(pwstrDeviceId: LPCWSTR): HRESULT; stdcall;
    function OnDefaultDeviceChanged(flow: DWORD; role: DWORD; pwstrDefaultDeviceId: LPCWSTR): HRESULT; stdcall;
    function OnPropertyValueChanged(pwstrDeviceId: LPCWSTR; const key: TPropertyKey): HRESULT; stdcall;
  end;

function AvSetMmThreadCharacteristicsW(TaskName: PWideChar; var TaskIndex: DWORD): THandle; stdcall;
  external 'avrt.dll';
function AvRevertMmThreadCharacteristics(AvrtHandle: THandle): BOOL; stdcall;
  external 'avrt.dll';

{ TDeviceWatcher }

constructor TDeviceWatcher.Create(Owner: TAudioOutput);
begin
  inherited Create;
  FOwner := Owner;
end;

function TDeviceWatcher.OnDefaultDeviceChanged(flow, role: DWORD; pwstrDefaultDeviceId: LPCWSTR): HRESULT;
begin
  if (flow = eRender) and (role = eConsole) then
  begin
    TInterlocked.Exchange(FOwner.FReopen, 1);
    FOwner.FWake.SetEvent;
  end;
  Result := S_OK;
end;

function TDeviceWatcher.OnDeviceAdded(pwstrDeviceId: LPCWSTR): HRESULT;
begin
  Result := S_OK;
end;

function TDeviceWatcher.OnDeviceRemoved(pwstrDeviceId: LPCWSTR): HRESULT;
begin
  Result := S_OK;
end;

function TDeviceWatcher.OnDeviceStateChanged(pwstrDeviceId: LPCWSTR; dwNewState: DWORD): HRESULT;
begin
  Result := S_OK;
end;

function TDeviceWatcher.OnPropertyValueChanged(pwstrDeviceId: LPCWSTR; const key: TPropertyKey): HRESULT;
begin
  Result := S_OK;
end;

{ TCommandQueue }

constructor TCommandQueue.Create(Capacity: Integer);
var
  N: Integer;
begin
  inherited Create;
  N := 1;
  while N < Capacity do N := N * 2;
  SetLength(FSlots, N);
  FMask := N - 1;
end;

function TCommandQueue.TryPush(const C: TAudioCommand): Boolean;
var
  Tail: Int64;
begin
  Tail := FTail;   // only this thread writes FTail
  if Tail - TInterlocked.Read(FHead) >= Length(FSlots) then Exit(False);
  FSlots[Tail and FMask] := C;
  MemoryBarrier;   // the slot is written before the tail moves past it
  TInterlocked.Exchange(FTail, Tail + 1);
  Result := True;
end;

function TCommandQueue.TryPop(out C: TAudioCommand): Boolean;
var
  Head: Int64;
begin
  Head := FHead;   // only this thread writes FHead
  if Head >= TInterlocked.Read(FTail) then Exit(False);
  MemoryBarrier;
  C := FSlots[Head and FMask];
  MemoryBarrier;   // the slot is read before the producer may reuse it
  TInterlocked.Exchange(FHead, Head + 1);
  Result := True;
end;

function TCommandQueue.Count: Integer;
begin
  Result := TInterlocked.Read(FTail) - TInterlocked.Read(FHead);
end;

{ TAudioOutput }

constructor TAudioOutput.Create(Engine: TAudioEngine; TargetLatencySec: Double);
begin
  FEngine := Engine;
  FQueue := TCommandQueue.Create(8192);
  FWake := TEvent.Create(nil, False, False, '');
  FStarted := TEvent.Create(nil, True, False, '');
  FStatusLock := TCriticalSection.Create;
  FTargetSec := Clamp(TargetLatencySec, 0.003, 0.5);
  FPubStamp := TStopwatch.GetTimeStamp;
  FPubStats.LimiterMinGain := 1;
  FPubPolyphony := Engine.Polyphony;
  inherited Create(False);
end;

destructor TAudioOutput.Destroy;
begin
  Terminate;
  FWake.SetEvent;
  inherited;   // waits for Execute to finish
  FStatusLock.Free;
  FStarted.Free;
  FWake.Free;
  FQueue.Free;
end;

function TAudioOutput.Send(const C: TAudioCommand; TimeoutMs: Cardinal): Boolean;
var
  Waited: Cardinal;
begin
  Waited := 0;
  while not FQueue.TryPush(C) do
  begin
    if Waited >= TimeoutMs then Exit(False);
    Sleep(1);
    Inc(Waited);
  end;
  Result := True;
end;

procedure TAudioOutput.Publish;
begin
  TInterlocked.Increment(FPubSeq);   // odd: writing
  MemoryBarrier;
  FPubPos := FEngine.Position;
  FPubStamp := TStopwatch.GetTimeStamp;
  FPubStats := FEngine.Stats;
  FPubPolyphony := FEngine.Polyphony;
  MemoryBarrier;
  TInterlocked.Increment(FPubSeq);   // even: consistent
end;

function TAudioOutput.NowSample: Int64;
var
  S1, S2, Pos, Stamp, Ahead, MaxAhead: Int64;
begin
  repeat
    S1 := TInterlocked.Read(FPubSeq);
    MemoryBarrier;
    Pos := FPubPos;
    Stamp := FPubStamp;
    MemoryBarrier;
    S2 := TInterlocked.Read(FPubSeq);
  until (S1 = S2) and not Odd(S1);
  // Real time since that render, at the engine rate; never further than a
  // couple of periods (if the thread stalls, time stops rather than racing).
  Ahead := Round((TStopwatch.GetTimeStamp - Stamp) / TStopwatch.Frequency * FEngine.SampleRate);
  MaxAhead := Round(FTargetSec * FEngine.SampleRate);
  if Ahead > MaxAhead then Ahead := MaxAhead;
  if Ahead < 0 then Ahead := 0;
  Result := Pos + Ahead;
end;

function TAudioOutput.Stats(out Polyphony: Integer): TAudioStats;
var
  S1, S2: Int64;
begin
  repeat
    S1 := TInterlocked.Read(FPubSeq);
    MemoryBarrier;
    Result := FPubStats;
    Polyphony := FPubPolyphony;
    MemoryBarrier;
    S2 := TInterlocked.Read(FPubSeq);
  until (S1 = S2) and not Odd(S1);
end;

function TAudioOutput.Status: TOutputStatus;
begin
  FStatusLock.Enter;
  try
    Result := FStatus;
    Result.CpuPercent := FCpu;
  finally
    FStatusLock.Leave;
  end;
end;

procedure TAudioOutput.SetError(const Msg: string);
begin
  FStatusLock.Enter;
  try
    Inc(FStatus.Errors);
    FStatus.LastError := Msg;
  finally
    FStatusLock.Leave;
  end;
end;

procedure TAudioOutput.ForceReopen;
begin
  TInterlocked.Exchange(FReopen, 1);
  FWake.SetEvent;
end;

procedure TAudioOutput.WaitStarted(TimeoutMs: Cardinal);
begin
  FStarted.WaitFor(TimeoutMs);
end;

procedure TAudioOutput.Execute;
var
  Enumerator: IMMDeviceEnumerator;
  Watcher: IMMNotificationClient;
  Device: IMMDevice;
  Client: IAudioClient;
  Render: IAudioRenderClient;
  BufferFrames, Padding, Want, TargetFrames: UINT32;
  Data: PByte;
  Fmt: TWaveFormatExtensible;
  MixFmt: PWaveFormatEx;
  DefPeriod, MinPeriod: Int64;
  TaskIndex: DWORD;
  MmTask: THandle;
  Hr: HRESULT;
  NextRetry, NullStamp, T0: Int64;
  NullBuf: array of Single;
  Frames: Int64;
  Primed: Boolean;
  C: TAudioCommand;
  Wakes: Integer;
  LastProgress: Int64;         // when the device last took audio
  Channels: Integer;           // device frame width; 2 unless low-latency on a multichannel device
  Scratch: array of Single;    // stereo render buffer when Channels > 2

  procedure Drain;
  begin
    while FQueue.TryPop(C) do
      FEngine.Execute(C);
  end;

  procedure CloseStream;
  begin
    if Client <> nil then Client.Stop;
    Render := nil;
    Client := nil;
    Device := nil;
    Channels := 2;
    FStatusLock.Enter;
    try
      FStatus.Running := False;
    finally
      FStatusLock.Leave;
    end;
  end;

  function DeviceName(const D: IMMDevice): string;
  var
    Store: IPropertyStore;
    V: TPropVariant;
  begin
    Result := '';
    if Failed(D.OpenPropertyStore(STGM_READ, Store)) then Exit;
    PropVariantInit(V);
    if Succeeded(Store.GetValue(PKEY_Device_FriendlyName, V)) and (V.vt = VT_LPWSTR) then
      Result := V.pwszVal;
    PropVariantClear(V);
  end;

  function OpenStream: Boolean;
  var
    Name: string;
    DevRate: Integer;
    LowLat: Boolean;
    Client3: IAudioClient3;
    DefF, FundF, MinF, MaxF, PeriodF: UINT32;
  begin
    Result := False;
    if Failed(Enumerator.GetDefaultAudioEndpoint(eRender, eConsole, Device)) then Exit;
    if Failed(Device.Activate(IID_IAudioClient, CLSCTX_ALL, nil, Client)) then
    begin
      Device := nil;
      Exit;
    end;
    DevRate := 0;
    Channels := 2;
    LowLat := False;
    if Succeeded(Client.GetMixFormat(MixFmt)) then
    try
      DevRate := MixFmt^.nSamplesPerSec;
      Client.GetDevicePeriod(DefPeriod, MinPeriod);
      // Asked for less than the standard two default periods: try a short-
      // period stream. It must use the device's own format (no conversion),
      // so only when that is float at the engine's rate.
      if (FTargetSec * 1e7 < 2 * DefPeriod) and (Integer(MixFmt^.nSamplesPerSec) = FEngine.SampleRate) and
         (MixFmt^.wBitsPerSample = 32) and (MixFmt^.nChannels >= 2) and
         ((MixFmt^.wFormatTag = 3) or ((MixFmt^.wFormatTag = WAVE_FORMAT_EXTENSIBLE) and
          IsEqualGUID(PWaveFormatExtensibleRec(MixFmt)^.SubFormat, KSDATAFORMAT_SUBTYPE_IEEE_FLOAT))) and
         Supports(Client, IAudioClient3, Client3) and
         Succeeded(Client3.GetSharedModeEnginePeriod(MixFmt, DefF, FundF, MinF, MaxF)) then
      begin
        // Two periods should fit the target; periods come in FundF steps.
        PeriodF := Max(MinF, Round(FTargetSec * FEngine.SampleRate / 2));
        if FundF > 0 then PeriodF := ((PeriodF + FundF - 1) div FundF) * FundF;
        if PeriodF > MaxF then PeriodF := MaxF;
        if PeriodF < DefF then
        begin
          Hr := Client3.InitializeSharedAudioStream(AUDCLNT_STREAMFLAGS_EVENTCALLBACK, PeriodF, MixFmt, nil);
          if Succeeded(Hr) then
          begin
            LowLat := True;
            Channels := MixFmt^.nChannels;
            DefPeriod := Round(PeriodF / FEngine.SampleRate * 1e7);
          end
          else
          begin
            // A failed Initialize leaves the client unusable: start again.
            Client3 := nil;
            Client := nil;
            if Failed(Device.Activate(IID_IAudioClient, CLSCTX_ALL, nil, Client)) then
            begin
              Device := nil;
              Exit;
            end;
          end;
        end;
      end;
    finally
      CoTaskMemFree(MixFmt);
    end;
    Client3 := nil;
    FillChar(Fmt, SizeOf(Fmt), 0);
    Fmt.Format.wFormatTag := WAVE_FORMAT_EXTENSIBLE;
    Fmt.Format.nChannels := 2;
    Fmt.Format.nSamplesPerSec := FEngine.SampleRate;
    Fmt.Format.wBitsPerSample := 32;
    Fmt.Format.nBlockAlign := 8;
    Fmt.Format.nAvgBytesPerSec := FEngine.SampleRate * 8;
    Fmt.Format.cbSize := 22;
    Fmt.wValidBitsPerSample := 32;
    Fmt.dwChannelMask := SPEAKER_FRONT_LEFT or SPEAKER_FRONT_RIGHT;
    Fmt.SubFormat := KSDATAFORMAT_SUBTYPE_IEEE_FLOAT;
    if not LowLat then
    begin
      Client.GetDevicePeriod(DefPeriod, MinPeriod);
      // Room for the target plus two periods; the event fires once a period.
      Hr := Client.Initialize(AUDCLNT_SHAREMODE_SHARED,
        AUDCLNT_STREAMFLAGS_EVENTCALLBACK or AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM or
        AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY,
        Round(FTargetSec * 1e7) + 2 * DefPeriod, 0, @Fmt, nil);
    end
    else
      Hr := S_OK;
    if Failed(Hr) then
    begin
      SetError(Format('could not open the audio device (0x%.8x)', [Hr]));
      Client := nil;
      Device := nil;
      Exit;
    end;
    Client.GetBufferSize(BufferFrames);
    Client.SetEventHandle(FWake.Handle);
    if Failed(Client.GetService(IID_IAudioRenderClient, Render)) then
    begin
      Client := nil;
      Device := nil;
      Exit;
    end;
    // Keep the target queued, but never less than two device periods.
    TargetFrames := Max(Round(FTargetSec * FEngine.SampleRate),
                        Round(2 * DefPeriod / 1e7 * FEngine.SampleRate));
    if TargetFrames > BufferFrames then TargetFrames := BufferFrames;
    Name := DeviceName(Device);
    FStatusLock.Enter;
    try
      FStatus.Running := True;
      FStatus.DeviceName := Name;
      FStatus.DeviceRate := DevRate;
      FStatus.LatencySec := TargetFrames / FEngine.SampleRate;
      FStatus.PeriodSec := DefPeriod / 1e7;
      FStatus.LowLatency := LowLat;
      FStatus.Channels := Channels;
    finally
      FStatusLock.Leave;
    end;
    if Channels > 2 then SetLength(Scratch, 2 * BufferFrames);
    Primed := False;
    Result := True;
  end;

  procedure RenderInto(P: System.PSingle; N: UINT32);
  var
    i: Integer;
    Start: Int64;
    Spent: Double;
  begin
    Start := TStopwatch.GetTimeStamp;
    Drain;
    if Channels <= 2 then
      FEngine.Render(P, N)
    else
    begin
      // Stereo into the first two channels of a wider device frame.
      FEngine.Render(@Scratch[0], N);
      FillChar(P^, N * Cardinal(Channels) * SizeOf(Single), 0);
      for i := 0 to Integer(N) - 1 do
      begin
        PFloatArray(P)^[i * Channels] := Scratch[2 * i];
        PFloatArray(P)^[i * Channels + 1] := Scratch[2 * i + 1];
      end;
    end;
    Publish;
    Spent := (TStopwatch.GetTimeStamp - Start) / TStopwatch.Frequency;
    FCpu := FCpu * 0.95 + 0.05 * (100 * Spent / (N / FEngine.SampleRate));
  end;

begin
  NameThreadForDebugging('Suto audio');
  SetExceptionMask(exAllArithmeticExceptions);
  SetMXCSR(GetMXCSR or $8040);   // flush denormals to zero, denormals-are-zero
  CoInitializeEx(nil, COINIT_MULTITHREADED);
  TaskIndex := 0;
  MmTask := AvSetMmThreadCharacteristicsW('Pro Audio', TaskIndex);
  try
    try
      Enumerator := CreateComObject(CLSID_MMDeviceEnumerator) as IMMDeviceEnumerator;
      Watcher := TDeviceWatcher.Create(Self);
      Enumerator.RegisterEndpointNotificationCallback(Watcher);
    except
      on E: Exception do SetError('audio devices unavailable: ' + E.Message);
    end;
    SetLength(NullBuf, 2 * 4800);
    Channels := 2;
    Wakes := 0;
    LastProgress := 0;
    NextRetry := 0;
    NullStamp := TStopwatch.GetTimeStamp;
    while not Terminated do
    try
      if (Client = nil) and (Enumerator <> nil) and (TStopwatch.GetTimeStamp >= NextRetry) then
      begin
        if OpenStream then
        begin
          FStatusLock.Enter;
          try Inc(FStatus.DeviceChanges); finally FStatusLock.Leave; end;
        end
        else
          NextRetry := TStopwatch.GetTimeStamp + TStopwatch.Frequency div 2;
        FStarted.SetEvent;
      end;
      if Enumerator = nil then FStarted.SetEvent;

      if Client = nil then
      begin
        // No device: keep the clock (and every scheduled event) moving in
        // real time, 10 ms at a time, and throw the audio away.
        FWake.WaitFor(10);
        T0 := TStopwatch.GetTimeStamp;
        Frames := Round((T0 - NullStamp) / TStopwatch.Frequency * FEngine.SampleRate);
        if Frames > 4800 then Frames := 4800;
        if Frames > 0 then
        begin
          RenderInto(@NullBuf[0], Frames);
          NullStamp := T0;
        end;
        Continue;
      end;

      if not Primed then
      begin
        // Fill the target before starting, so the first period has audio.
        if Succeeded(Render.GetBuffer(TargetFrames, Data)) then
        begin
          RenderInto(System.PSingle(Data), TargetFrames);
          Render.ReleaseBuffer(TargetFrames, 0);
        end;
        Client.Start;
        Primed := True;
        Wakes := 0;
        LastProgress := TStopwatch.GetTimeStamp;
      end;

      FWake.WaitFor(200);
      if Terminated then Break;
      if TInterlocked.Exchange(FReopen, 0) <> 0 then
      begin
        CloseStream;
        NullStamp := TStopwatch.GetTimeStamp;
        NextRetry := 0;
        Continue;
      end;

      Hr := Client.GetCurrentPadding(Padding);
      if Failed(Hr) then
      begin
        if Hr = AUDCLNT_E_DEVICE_INVALIDATED then SetError('the audio device went away')
        else SetError(Format('audio device error (0x%.8x)', [Hr]));
        CloseStream;
        NullStamp := TStopwatch.GetTimeStamp;
        NextRetry := 0;
        Continue;
      end;
      Inc(Wakes);
      // The first wake after Start can find the buffer drained before any
      // audio was due: not a gap.
      if (Padding = 0) and (Wakes > 1) then
      begin
        FStatusLock.Enter;
        try Inc(FStatus.Underruns); finally FStatusLock.Leave; end;
      end;
      if Padding >= TargetFrames then
      begin
        // The device has stopped taking audio: Windows can suspend an
        // endpoint (a locked or sleeping PC) without reporting an error. The
        // engine clock is the device's, so everything would stop with it.
        // Run on the real-time clock with no device instead, and try the
        // device again every 2 s; sound comes back when it does.
        if TStopwatch.GetTimeStamp - LastProgress > TStopwatch.Frequency then
        begin
          SetError('the audio device stopped taking audio (PC locked or asleep?); playing silently until it is back');
          CloseStream;
          NullStamp := TStopwatch.GetTimeStamp;
          NextRetry := TStopwatch.GetTimeStamp + 2 * TStopwatch.Frequency;
        end;
        Continue;
      end;
      LastProgress := TStopwatch.GetTimeStamp;
      Want := TargetFrames - Padding;
      if Succeeded(Render.GetBuffer(Want, Data)) then
      begin
        RenderInto(System.PSingle(Data), Want);
        Render.ReleaseBuffer(Want, 0);
      end;
    except
      on E: Exception do
      begin
        SetError(E.ClassName + ': ' + E.Message);
        CloseStream;
        NullStamp := TStopwatch.GetTimeStamp;
        NextRetry := TStopwatch.GetTimeStamp + TStopwatch.Frequency div 2;
      end;
    end;
  finally
    FStarted.SetEvent;
    CloseStream;
    if (Enumerator <> nil) and (Watcher <> nil) then
      Enumerator.UnregisterEndpointNotificationCallback(Watcher);
    Watcher := nil;
    Enumerator := nil;
    if MmTask <> 0 then AvRevertMmThreadCharacteristics(MmTask);
    CoUninitialize;
  end;
end;

end.
