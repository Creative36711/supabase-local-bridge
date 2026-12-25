#Requires -Version 5.1
<#
    jobs.ps1 — фоновые задания: процессы, которые переживают шаг.

    Зачем отдельный файл: это не новое предметное действие, а управление
    процессами, которые мост и так запускает. Ядро (bridge.ps1) остаётся
    маленьким, а здесь одно место, где известно, что с процессом произошло:
    он ещё работает, завершился сам или исход неизвестен.

    Модель
    ------
      * каждый шаг запускает процесс в своём задании (job) с файлами логов;
      * пока не истёк таймаут шага, мост ждёт как раньше и возвращает вывод;
      * истёк — процесс НЕ убивается молча: шаг возвращает status 'timeout'
        и id задания. Дальше состояние, логи, ожидание и отмену задания
        запрашиваются шагами action 'job' (status/logs/wait/cancel/list);
      * дерево процессов живёт в Windows Job Object с KILL_ON_JOB_CLOSE:
        отмена останавливает всё дерево, а закрытие окна моста — всё, что
        мост запустил, вместо неопределённого состояния;
      * stdout/stderr пишутся в файлы по мере выполнения (без чтения через
        пайп в потоке PowerShell), поэтому незавершённое задание всё равно
        имеет читаемый лог, а мост не может зависнуть на полном буфере.

    Чего здесь нет: сети, канала и знания о конкретных программах. Задание —
    это файл, pid и логи; шаг 'job' — единственный потребитель.
#>

$script:JobsDir      = $null
$script:JobRunners   = @{}     # id -> RelayBridge.Runner живого процесса
$script:JobMeta      = @{}     # id -> hashtable из meta.json (кэш)
$script:JobKeep      = 40      # сколько каталогов заданий хранить
$script:JobPollMs    = 120
$script:JobProgressSecs  = 30
$script:JobHeartbeatSecs = 25
$script:JobRunnerType    = $null

# --------------------------------------------------------------- win32: job ---
# Запуск процесса с выводом в файлы и вложенным Job Object.
#
# Почему C#: чтение stdout/stderr в PowerShell-потоке требует runspace на
# чужом потоке (его нет), а синхронное чтение двух потоков вешает процесс на
# заполненном буфере. Здесь каждый поток обслуживает обычный .NET-поток,
# который просто перекладывает байты в файл. Байты не декодируются: кодировку
# задаёт шаг, и она применяется при чтении лога, поэтому cp1251/cp866 не
# зависят от консоли.
$script:JobRunnerSource = @'
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;

namespace RelayBridge
{
    [StructLayout(LayoutKind.Sequential)]
    public struct RelayBasicLimits
    {
        public long PerProcessUserTimeLimit;
        public long PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize;
        public UIntPtr MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass;
        public uint SchedulingClass;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct RelayIOCounters
    {
        public ulong ReadOperationCount;
        public ulong WriteOperationCount;
        public ulong OtherOperationCount;
        public ulong ReadTransferCount;
        public ulong WriteTransferCount;
        public ulong OtherTransferCount;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct RelayExtendedLimits
    {
        public RelayBasicLimits BasicLimitInformation;
        public RelayIOCounters IoInfo;
        public UIntPtr ProcessMemoryLimit;
        public UIntPtr JobMemoryLimit;
        public UIntPtr PeakProcessMemoryUsed;
        public UIntPtr PeakJobMemoryUsed;
    }

    public sealed class Runner
    {
        private const uint LimitKillOnJobClose = 0x2000;
        private const int ExtendedLimitInformation = 9;

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr CreateJobObject(IntPtr attributes, string name);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetInformationJobObject(IntPtr target, int infoClass, IntPtr info, uint infoLength);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool AssignProcessToJobObject(IntPtr target, IntPtr process);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool TerminateJobObject(IntPtr target, uint exitCode);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr handle);

        private Process child;
        private IntPtr tree = IntPtr.Zero;
        private Thread outThread;
        private Thread errThread;
        private long outBytes;
        private long errBytes;
        private long outTicks;
        private long errTicks;
        private bool disposed;

        private Runner(Process process, IntPtr treeHandle)
        {
            child = process;
            tree = treeHandle;
        }

        public int Pid
        {
            get { try { return child.Id; } catch { return 0; } }
        }

        public bool HasTree
        {
            get { return tree != IntPtr.Zero; }
        }

        public long OutputBytes
        {
            get { return Interlocked.Read(ref outBytes); }
        }

        public long ErrorBytes
        {
            get { return Interlocked.Read(ref errBytes); }
        }

        public DateTime LastOutputUtc
        {
            get
            {
                long ticks = Interlocked.Read(ref outTicks);
                if (ticks == 0) { ticks = Interlocked.Read(ref errTicks); }
                if (ticks == 0) { return DateTime.MinValue; }
                return new DateTime(ticks, DateTimeKind.Utc);
            }
        }

        public DateTime StartTimeUtc
        {
            get
            {
                try { return child.StartTime.ToUniversalTime(); }
                catch { return DateTime.MinValue; }
            }
        }

        public bool HasExited
        {
            get
            {
                try { return child.HasExited; }
                catch { return true; }
            }
        }

        public int ExitCode
        {
            get
            {
                try { return child.ExitCode; }
                catch { return int.MinValue; }
            }
        }

        public static Runner Start(string file, string arguments, string workdir,
                                   string outPath, string errPath,
                                   string[] envNames, string[] envValues)
        {
            ProcessStartInfo info = new ProcessStartInfo();
            info.FileName = file;
            info.Arguments = arguments;
            info.UseShellExecute = false;
            info.RedirectStandardOutput = true;
            info.RedirectStandardError = true;
            info.CreateNoWindow = true;
            if (workdir != null && workdir.Length > 0) { info.WorkingDirectory = workdir; }
            if (envNames != null && envValues != null)
            {
                for (int i = 0; i < envNames.Length; i++)
                {
                    info.EnvironmentVariables[envNames[i]] = envValues[i];
                }
            }

            Process process = new Process();
            process.StartInfo = info;
            IntPtr treeHandle = CreateTree();
            FileStream outStream = OpenLog(outPath);
            FileStream errStream = OpenLog(errPath);
            try
            {
                process.Start();
            }
            catch
            {
                if (outStream != null) { try { outStream.Dispose(); } catch { } }
                if (errStream != null) { try { errStream.Dispose(); } catch { } }
                if (treeHandle != IntPtr.Zero) { try { CloseHandle(treeHandle); } catch { } }
                try { process.Dispose(); } catch { }
                throw;
            }

            if (treeHandle != IntPtr.Zero)
            {
                bool assigned = false;
                try { assigned = AssignProcessToJobObject(treeHandle, process.Handle); }
                catch { assigned = false; }
                if (!assigned)
                {
                    try { CloseHandle(treeHandle); } catch { }
                    treeHandle = IntPtr.Zero;
                }
            }

            Runner runner = new Runner(process, treeHandle);
            runner.outThread = runner.StartPump(process.StandardOutput.BaseStream, outStream, false);
            runner.errThread = runner.StartPump(process.StandardError.BaseStream, errStream, true);
            return runner;
        }

        private static IntPtr CreateTree()
        {
            IntPtr handle = CreateJobObject(IntPtr.Zero, null);
            if (handle == IntPtr.Zero) { return IntPtr.Zero; }
            RelayExtendedLimits limits = new RelayExtendedLimits();
            limits.BasicLimitInformation.LimitFlags = LimitKillOnJobClose;
            int size = Marshal.SizeOf(typeof(RelayExtendedLimits));
            IntPtr buffer = Marshal.AllocHGlobal(size);
            try
            {
                Marshal.StructureToPtr(limits, buffer, false);
                if (!SetInformationJobObject(handle, ExtendedLimitInformation, buffer, (uint)size))
                {
                    CloseHandle(handle);
                    return IntPtr.Zero;
                }
            }
            catch
            {
                CloseHandle(handle);
                return IntPtr.Zero;
            }
            finally
            {
                Marshal.FreeHGlobal(buffer);
            }
            return handle;
        }

        private static FileStream OpenLog(string path)
        {
            if (path == null || path.Length == 0) { return null; }
            try
            {
                return new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.ReadWrite);
            }
            catch
            {
                return null;
            }
        }

        private Thread StartPump(Stream source, FileStream target, bool isError)
        {
            Thread thread;
            if (isError)
            {
                thread = new Thread(delegate() { Pump(source, target, true); });
            }
            else
            {
                thread = new Thread(delegate() { Pump(source, target, false); });
            }
            thread.IsBackground = true;
            thread.Start();
            return thread;
        }

        private void Pump(Stream source, FileStream target, bool isError)
        {
            byte[] buffer = new byte[32768];
            try
            {
                while (true)
                {
                    int read = source.Read(buffer, 0, buffer.Length);
                    if (read <= 0) { break; }
                    if (target != null)
                    {
                        try
                        {
                            target.Write(buffer, 0, read);
                            target.Flush();
                        }
                        catch
                        {
                            target = null;
                        }
                    }
                    long now = DateTime.UtcNow.Ticks;
                    if (isError)
                    {
                        Interlocked.Add(ref errBytes, read);
                        Interlocked.Exchange(ref errTicks, now);
                    }
                    else
                    {
                        Interlocked.Add(ref outBytes, read);
                        Interlocked.Exchange(ref outTicks, now);
                    }
                }
            }
            catch
            {
            }
            if (target != null)
            {
                try { target.Flush(); target.Dispose(); }
                catch { }
            }
        }

        public int Wait(int milliseconds)
        {
            try
            {
                if (!child.WaitForExit(milliseconds)) { return -1; }
                return child.ExitCode;
            }
            catch
            {
                return int.MinValue;
            }
        }

        public bool WaitStreams(int milliseconds)
        {
            Stopwatch watch = Stopwatch.StartNew();
            Thread[] threads = new Thread[] { outThread, errThread };
            for (int i = 0; i < threads.Length; i++)
            {
                Thread thread = threads[i];
                if (thread == null) { continue; }
                int left = milliseconds - (int)watch.ElapsedMilliseconds;
                if (left < 0) { left = 0; }
                bool joined;
                try { joined = thread.Join(left); }
                catch { joined = true; }
                if (!joined) { return false; }
            }
            return true;
        }

        // true — процесс (и всё дерево, если есть Job Object) остановлен.
        public bool KillTree(int milliseconds)
        {
            bool treeKilled = false;
            if (tree != IntPtr.Zero)
            {
                try { treeKilled = TerminateJobObject(tree, 1); }
                catch { treeKilled = false; }
            }
            if (!treeKilled)
            {
                try { child.Kill(); }
                catch { }
            }
            int code = Wait(milliseconds);
            if (code == -1) { return false; }
            WaitStreams(1500);
            return true;
        }

        public void Dispose()
        {
            if (disposed) { return; }
            disposed = true;
            try { WaitStreams(200); }
            catch { }
            // Закрытие дерева с KILL_ON_JOB_CLOSE гасит оставшихся потомков:
            // после завершения шага их не должно остаться без надзора.
            if (tree != IntPtr.Zero)
            {
                try { CloseHandle(tree); }
                catch { }
                tree = IntPtr.Zero;
            }
            try { child.Dispose(); }
            catch { }
        }
    }
}
'@

function Get-RelayJobRunnerType {
    if ($script:JobRunnerType) { return $script:JobRunnerType }
    if (-not ('RelayBridge.Runner' -as [type])) {
        Add-Type -TypeDefinition $script:JobRunnerSource -Language CSharp -ErrorAction Stop
    }
    $script:JobRunnerType = [RelayBridge.Runner]
    return $script:JobRunnerType
}

# ---------------------------------------------------------------- каталог -----
function Get-RelayJobsDir {
    if (-not $script:JobsDir) {
        $script:JobsDir = Join-Path $script:HomeDir 'jobs'
    }
    return $script:JobsDir
}

function Get-RelayJobDir {
    param([string]$Id)
    return (Join-Path (Get-RelayJobsDir) $Id)
}

function New-RelayJobId {
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')
    $salt = [guid]::NewGuid().ToString('N').Substring(0, 4)
    return ('job-' + $stamp + '-' + $salt)
}

function Get-RelayJobIds {
    <# Свежие сверху. Имя содержит время, поэтому сортировка строк достаточна
       и не требует читать файлы всех заданий. #>
    $base = Get-RelayJobsDir
    if (-not [IO.Directory]::Exists($base)) { return @() }
    $out = @()
    foreach ($dir in @([IO.Directory]::GetDirectories($base))) {
        $name = Split-Path $dir -Leaf
        if ($name -match '^job-[0-9]{8}-[0-9]{6}-[0-9a-f]{4}$') { $out += $name }
    }
    if ($out.Count -eq 0) { return @() }
    return @($out | Sort-Object -Descending)
}

function Resolve-RelayJobId {
    <# Пустой id или 'last' — самое свежее задание: так шаг 'job' работает сразу
       после шага, который отдал id, и не требует ручной подстановки. #>
    param([string]$Wanted)
    $want = ([string]$Wanted).Trim()
    $ids = @(Get-RelayJobIds)
    if (-not $want -or $want -eq 'last') {
        if ($ids.Count -eq 0) { return '' }
        return [string]$ids[0]
    }
    if ($ids -contains $want) { return $want }
    $found = @($ids | Where-Object { $_ -like ('*' + $want) })
    if ($found.Count -eq 1) { return [string]$found[0] }
    return ''
}

function ConvertTo-RelayMap {
    param($Value)
    $map = @{}
    if ($null -eq $Value) { return $map }
    foreach ($entry in (Get-MapEntries $Value)) { $map[[string]$entry.name] = $entry.value }
    return $map
}

function Get-RelayJobField {
    param($Meta, [string]$Name, $Default = $null)
    if ($null -eq $Meta) { return $Default }
    if ($Meta -is [Collections.IDictionary]) {
        if ($Meta.Contains($Name)) { return $Meta[$Name] }
        return $Default
    }
    $prop = $Meta.PSObject.Properties[$Name]
    if ($prop) { return $prop.Value }
    return $Default
}

function Set-RelayJobField {
    param($Meta, [string]$Name, $Value)
    if ($null -eq $Meta) { return }
    if ($Meta -is [Collections.IDictionary]) { $Meta[$Name] = $Value; return }
    if ($Meta.PSObject.Properties[$Name]) { $Meta.$Name = $Value }
    else { $Meta | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force | Out-Null }
}

function Get-RelayJobMeta {
    param([string]$Id)
    if (-not $Id) { return $null }
    if ($script:JobMeta.ContainsKey($Id)) { return $script:JobMeta[$Id] }
    $path = Join-Path (Get-RelayJobDir $Id) 'meta.json'
    if (-not [IO.File]::Exists($path)) { return $null }
    $map = ConvertTo-RelayMap (Read-Json $path)
    if ($map.Count -eq 0) { return $null }
    $script:JobMeta[$Id] = $map
    return $map
}

function Save-RelayJobMeta {
    param([string]$Id)
    $meta = Get-RelayJobMeta $Id
    if (-not $meta) { return }
    try { Write-Json -Path (Join-Path (Get-RelayJobDir $Id) 'meta.json') -Object $meta }
    catch { Log ('job ' + $Id + ': meta не записана (' + $_.Exception.Message + ')') 'warn' }
}

function Remove-RelayJobDir {
    param([string]$Id)
    if (-not $Id) { return }
    if ($script:JobMeta.ContainsKey($Id)) { $script:JobMeta.Remove($Id) }
    if ($script:JobRunners.ContainsKey($Id)) {
        try { $script:JobRunners[$Id].Dispose() } catch { }
        $script:JobRunners.Remove($Id)
    }
    $dir = Get-RelayJobDir $Id
    try {
        if ([IO.Directory]::Exists($dir)) { Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue }
    } catch { }
}

function Remove-OldRelayJobs {
    <# Храним ограниченное число каталогов: иначе логи долгих заданий копятся
       годами. Работающие задания не удаляем никогда. #>
    param([int]$Keep = 0)
    if ($Keep -le 0) { $Keep = $script:JobKeep }
    $ids = @(Get-RelayJobIds)
    if ($ids.Count -le $Keep) { return 0 }
    $removed = 0
    for ($i = $Keep; $i -lt $ids.Count; $i++) {
        $id = [string]$ids[$i]
        $meta = Get-RelayJobMeta $id
        if ($meta -and [string](Get-RelayJobField $meta 'state' '') -eq 'running') { continue }
        Remove-RelayJobDir $id
        $removed++
    }
    return $removed
}

# ---------------------------------------------------------------- запуск ------
function Get-RelayJobEncoding {
    param([int]$CodePage = 65001)
    if ($CodePage -le 0) { return [Text.Encoding]::UTF8 }
    try { return [Text.Encoding]::GetEncoding($CodePage) } catch { return [Text.Encoding]::UTF8 }
}

function Get-RelayCommandLabel {
    param([string]$Exe, [string]$ArgLine)
    $label = ([string]$Exe + ' ' + [string]$ArgLine).Trim()
    if ($label.Length -gt 400) { $label = $label.Substring(0, 400) + '...' }
    return $label
}

function Find-RelayJobByCommand {
    param([string]$Command)
    if (-not $Command) { return '' }
    foreach ($id in @(Get-RelayJobIds)) {
        $meta = Get-RelayJobMeta $id
        if (-not $meta) { continue }
        if ([string](Get-RelayJobField $meta 'state' '') -ne 'running') { continue }
        if ([string](Get-RelayJobField $meta 'command' '') -eq $Command) { return $id }
    }
    return ''
}

function Start-RelayJob {
    <# Запускает процесс и записывает meta.json. Вывод идёт в файлы рядом.
       Возвращает id задания; исключение = процесс не запустился. #>
    param(
        [string]$Exe,
        [string]$ArgLine = '',
        [string]$RunDir = '',
        [hashtable]$Env = $null,
        [string]$Action = 'exec',
        [int]$WaitTimeout = 0,
        [int]$MaxLifetime = 0,
        [int]$OutCodePage = 65001,
        [int]$ErrCodePage = 65001
    )
    $null = Get-RelayJobRunnerType
    $jobId = New-RelayJobId
    $dir = Get-RelayJobDir $jobId
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $outPath = Join-Path $dir 'stdout.log'
    $errPath = Join-Path $dir 'stderr.log'

    $names = New-Object 'System.Collections.Generic.List[string]'
    $values = New-Object 'System.Collections.Generic.List[string]'
    if ($Env) {
        foreach ($name in $Env.Keys) {
            $names.Add([string]$name)
            $values.Add([string]$Env[$name])
        }
    }

    $runner = $null
    try {
        $runner = [RelayBridge.Runner]::Start($Exe, $ArgLine, $RunDir, $outPath, $errPath, $names.ToArray(), $values.ToArray())
    } catch {
        Remove-RelayJobDir $jobId
        throw
    }

    $command = Get-RelayCommandLabel $Exe $ArgLine
    $started = (Get-Date).ToUniversalTime()
    $pidStarted = $runner.StartTimeUtc
    if ($pidStarted -eq [datetime]::MinValue) { $pidStarted = $started }

    $meta = @{
        id              = $jobId
        state           = 'running'
        created         = $started.ToString('o')
        started         = $pidStarted.ToString('o')
        finished        = $null
        pid             = $runner.Pid
        action          = [string]$Action
        file            = [string]$Exe
        arguments       = [string]$ArgLine
        workdir         = [string]$RunDir
        command         = $command
        task            = [string]$script:CurrentTaskId
        host            = [string]$script:HostId
        wait_timeout    = $WaitTimeout
        max_lifetime    = $MaxLifetime
        detached        = $false
        exit_code       = $null
        stdout_bytes    = 0
        stderr_bytes    = 0
        stdout_codepage = $OutCodePage
        stderr_codepage = $ErrCodePage
        streams_open    = $true
        job_object      = [bool]$runner.HasTree
        duplicate_of    = ''
        note            = ''
    }
    $script:JobMeta[$jobId] = $meta
    $script:JobRunners[$jobId] = $runner
    Save-RelayJobMeta $jobId
    Log ('job ' + $jobId + ' started: ' + $command) 'info'
    return $jobId
}

function Test-RelayJobPid {
    <# Живой ли процесс задания, если текущая сессия его не запускала (мост
       перезапускался). Совпадения pid мало: он переиспользуется, поэтому
       сверяем время старта. #>
    param($Meta)
    $pidValue = [int](Get-RelayJobField $Meta 'pid' 0)
    if ($pidValue -le 0) { return $false }
    $proc = $null
    try { $proc = Get-Process -Id $pidValue -ErrorAction Stop } catch { return $false }
    $started = [string](Get-RelayJobField $Meta 'started' '')
    if (-not $started) { return $true }
    try {
        $want = [datetime]::Parse($started, $null, [Globalization.DateTimeStyles]::RoundtripKind)
        $diff = [Math]::Abs(($proc.StartTime.ToUniversalTime() - $want.ToUniversalTime()).TotalSeconds)
        return ($diff -lt 5)
    } catch { return $true }
}

# ------------------------------------------------------------- состояние ------
function Format-RelaySpan {
    param([double]$Seconds)
    if ($Seconds -lt 0) { $Seconds = 0 }
    $total = [int][Math]::Round($Seconds)
    $hours = [int][Math]::Floor($total / 3600)
    $minutes = [int][Math]::Floor(($total % 3600) / 60)
    $rest = $total % 60
    if ($hours -gt 0) { return ('{0}h {1:d2}m' -f $hours, $minutes) }
    if ($minutes -gt 0) { return ('{0}m {1:d2}s' -f $minutes, $rest) }
    return ('' + $rest + 's')
}

function Get-RelayJobInfo {
    <# Единственное место, где решается состояние задания. Если исход проверить
       нельзя — это 'lost', а не «наверное завершилось»: код возврата и полнота
       вывода неизвестны, и повторять команду вслепую нельзя. #>
    param([string]$Id)
    $meta = Get-RelayJobMeta $Id
    if (-not $meta) { return $null }
    $state = [string](Get-RelayJobField $meta 'state' 'unknown')
    $streamsOpen = [bool](Get-RelayJobField $meta 'streams_open' $false)
    $tracked = $script:JobRunners.ContainsKey($Id)

    if ($state -eq 'running') {
        if ($tracked) {
            $runner = $script:JobRunners[$Id]
            $exited = $false
            try { $exited = $runner.HasExited } catch { $exited = $true }
            if ($exited) {
                # Поток может быть ещё открыт потомком (start /b ...): тогда дерево
                # не закрываем, иначе последние строки вывода потеряются. Ждём
                # закрытия в Wait-RelayJob или в следующем опросе.
                $closed = $false
                try { $closed = $runner.WaitStreams(0) } catch { $closed = true }
                Set-RelayJobField $meta 'state' 'finished'
                Set-RelayJobField $meta 'exit_code' $runner.ExitCode
                Set-RelayJobField $meta 'finished' ((Get-Date).ToUniversalTime().ToString('o'))
                Set-RelayJobField $meta 'stdout_bytes' $runner.OutputBytes
                Set-RelayJobField $meta 'stderr_bytes' $runner.ErrorBytes
                Set-RelayJobField $meta 'streams_open' (-not $closed)
                Set-RelayJobField $meta 'note' ''
                $state = 'finished'
                $streamsOpen = -not $closed
                if ($closed) {
                    try { $runner.Dispose() } catch { }
                    $script:JobRunners.Remove($Id)
                }
                Save-RelayJobMeta $Id
            } else {
                $streamsOpen = $true
            }
        } else {
            if (Test-RelayJobPid $meta) {
                # процесс жив, но им управляет не эта сессия: вывод всё равно
                # дописывается в те же файлы, поэтому лог читается, а отмена
                # идёт по pid дерева
                Set-RelayJobField $meta 'note' 'процесс запущен другой сессией моста: отмена по pid'
                $streamsOpen = $true
            } else {
                Set-RelayJobField $meta 'state' 'lost'
                Set-RelayJobField $meta 'finished' ((Get-Date).ToUniversalTime().ToString('o'))
                Set-RelayJobField $meta 'streams_open' $false
                Set-RelayJobField $meta 'note' 'мост не видел завершения: код возврата неизвестен'
                $state = 'lost'
                $streamsOpen = $false
                Save-RelayJobMeta $Id
            }
        }
    }

    if ($state -ne 'running' -and $streamsOpen -and $tracked) {
        # процесс вышел, но поток ещё открыт: как только потомок отпустит
        # дескриптор, досчитываем байты и закрываем дерево
        $runner = $script:JobRunners[$Id]
        $closed = $true
        try { $closed = $runner.WaitStreams(0) } catch { $closed = $true }
        if ($closed) {
            Set-RelayJobField $meta 'streams_open' $false
            Set-RelayJobField $meta 'stdout_bytes' $runner.OutputBytes
            Set-RelayJobField $meta 'stderr_bytes' $runner.ErrorBytes
            $streamsOpen = $false
            try { $runner.Dispose() } catch { }
            $script:JobRunners.Remove($Id)
            Save-RelayJobMeta $Id
        }
    }

    $startedText = [string](Get-RelayJobField $meta 'started' '')
    # Считаем в UTC. 'started' пишется как UTC с 'Z', а Get-Date даёт местное
    # время: на машине UTC+3 задание, начатое секунду назад, показывало
    # «прошло 3h 00m», и по этому числу нельзя было решить, живо ли оно.
    $startedAt = [datetime]::UtcNow
    if ($startedText) {
        try { $startedAt = [datetime]::Parse($startedText, $null, [Globalization.DateTimeStyles]::RoundtripKind) } catch { }
    }
    $finishedText = [string](Get-RelayJobField $meta 'finished' '')
    $endAt = [datetime]::UtcNow
    if ($finishedText) {
        try { $endAt = [datetime]::Parse($finishedText, $null, [Globalization.DateTimeStyles]::RoundtripKind) } catch { $endAt = [datetime]::UtcNow }
    }
    $elapsed = 0.0
    try { $elapsed = ($endAt - $startedAt).TotalSeconds } catch { }

    $lastWrite = [datetime]::MinValue
    $dir = Get-RelayJobDir $Id
    foreach ($name in @('stdout.log', 'stderr.log')) {
        $path = Join-Path $dir $name
        if ([IO.File]::Exists($path)) {
            $stamp = [IO.File]::GetLastWriteTimeUtc($path)
            if ($stamp -gt $lastWrite) { $lastWrite = $stamp }
        }
    }

    return @{
        id              = $Id
        state           = $state
        action          = [string](Get-RelayJobField $meta 'action' '')
        command         = [string](Get-RelayJobField $meta 'command' '')
        pid             = [int](Get-RelayJobField $meta 'pid' 0)
        job_object      = [bool](Get-RelayJobField $meta 'job_object' $false)
        started         = $startedText
        startedAt       = $startedAt
        finished        = $finishedText
        elapsed_sec     = $elapsed
        exit_code       = Get-RelayJobField $meta 'exit_code' $null
        stdout_bytes    = [long](Get-RelayJobField $meta 'stdout_bytes' 0)
        stderr_bytes    = [long](Get-RelayJobField $meta 'stderr_bytes' 0)
        streams_open    = $streamsOpen
        note            = [string](Get-RelayJobField $meta 'note' '')
        task            = [string](Get-RelayJobField $meta 'task' '')
        duplicate_of    = [string](Get-RelayJobField $meta 'duplicate_of' '')
        detached        = [bool](Get-RelayJobField $meta 'detached' $false)
        log_dir         = $dir
        last_output     = $lastWrite
        stdout_codepage = [int](Get-RelayJobField $meta 'stdout_codepage' 65001)
        stderr_codepage = [int](Get-RelayJobField $meta 'stderr_codepage' 65001)
        tracked         = $tracked
    }
}

function Get-RelayJobStateName {
    param([string]$Id)
    if (-not $Id) { return '' }
    $info = Get-RelayJobInfo $Id
    if (-not $info) { return '' }
    return [string]$info.state
}

function Format-RelayJobState {
    param($Info)
    switch ([string]$Info.state) {
        'running'   { return 'running — процесс ещё идёт' }
        'finished'  { return ('finished — процесс завершился сам, код возврата ' + [string]$Info.exit_code) }
        'cancelled' { return 'cancelled — остановлен мостом, код возврата программы неизвестен' }
        'lost'      { return 'lost — исход неизвестен: мост не видел завершения' }
        default     { return [string]$Info.state }
    }
}

function Format-RelayJobInfo {
    <# Человекочитаемый и однозначный статус: что известно, что нет. #>
    param($Info, [int]$Tail = 0)
    if (-not $Info) { return 'job: данных нет' }
    $lines = @()
    $lines += ('job ' + $Info.id)
    $lines += ('  состояние: ' + (Format-RelayJobState $Info))
    if ($Info.action) { $lines += ('  действие:  ' + $Info.action) }
    if ($Info.command) { $lines += ('  команда:   ' + $Info.command) }
    if ($Info.pid -gt 0) {
        $tree = 'дерево по pid (job object недоступен)'
        if ($Info.job_object) { $tree = 'дерево под job object, остановка подтверждается' }
        $lines += ('  pid:       ' + $Info.pid + ' (' + $tree + ')')
    }
    if ($Info.started) {
        $lines += ('  начато:    ' + $Info.started + ', прошло ' + (Format-RelaySpan $Info.elapsed_sec))
    }
    if ($Info.state -eq 'running') {
        $lines += '  код возврата: неизвестен (процесс ещё работает)'
    } elseif ($null -eq $Info.exit_code) {
        $lines += '  код возврата: неизвестен'
    } else {
        $lines += ('  код возврата: ' + [string]$Info.exit_code)
    }
    $fullness = 'вывод полный'
    if ($Info.streams_open) { $fullness = 'вывод неполный: потомок ещё держит поток' }
    if ($Info.state -eq 'running') { $fullness = 'вывод растёт, полного пока нет' }
    $age = ''
    if ($Info.last_output -ne [datetime]::MinValue -and $Info.state -eq 'running') {
        $idle = ((Get-Date).ToUniversalTime() - $Info.last_output).TotalSeconds
        $age = ', последний вывод ' + (Format-RelaySpan $idle) + ' назад'
    }
    $lines += ('  вывод:     ' + $fullness + ' (stdout ' + $Info.stdout_bytes + ' B, stderr ' + $Info.stderr_bytes + ' B' + $age + ')')
    $lines += ('  логи:      ' + (Join-Path $Info.log_dir 'stdout.log'))
    $lines += ('             ' + (Join-Path $Info.log_dir 'stderr.log'))
    if ($Info.note) { $lines += ('  примечание: ' + $Info.note) }
    if ($Info.duplicate_of) { $lines += ('  такая же команда уже выполнялась как ' + $Info.duplicate_of) }

    if ($Tail -gt 0) {
        # Сводка (status/wait/cancel): хвост stdout — половина предела
        # result.output, чтобы весь ответ целиком помещался в result.output
        # вызывающей стороны (6000); журналу (20000) он тем более не обрежется.
        # Полный хвост — только через op=logs (см. Invoke-JobStep).
        $outInfo = Read-RelayJobLogText -LogPath (Join-Path $Info.log_dir 'stdout.log') -CodePage $Info.stdout_codepage -TailLines $Tail -MaxChars ([Math]::Max(1000, [int]((Get-RelayResultOutputLimit) / 2)))
        if ($outInfo.text.Trim()) {
            $lines += '  последние строки stdout:'
            foreach ($line in @($outInfo.text -split "`r?`n")) { $lines += ('    ' + $line) }
            if ($outInfo.truncated) {
                $lines += ('    [вывод обрезан: показаны последние строки из ' + $outInfo.bytes + ' B]')
            }
        } elseif ($Info.state -eq 'running') {
            $lines += '  последние строки stdout: (пока пусто)'
        }
    }
    return ($lines -join "`n")
}

function Read-RelayJobLogText {
    <# Читает хвост лога по байтам, а не целиком: лог в сотни мегабайт не должен
       съедать память моста. Кодировку задаёт шаг, поэтому cp1251/cp866 читаются
       так же, как их писал процесс. #>
    param(
        [string]$LogPath,
        [int]$CodePage = 65001,
        [int]$TailLines = 0,
        [int]$MaxChars = 8000
    )
    $result = @{ text = ''; bytes = 0; truncated = $false; tail = $TailLines }
    if (-not $LogPath -or -not [IO.File]::Exists($LogPath)) { return $result }
    $info = New-Object IO.FileInfo($LogPath)
    $result.bytes = $info.Length
    if ($info.Length -le 0) { return $result }

    # BOM-и важнее outputEncoding: wsl.exe и другие процессы могут писать
    # UTF-16 даже когда шаг оставил стандартное ожидание UTF-8.
    $encoding = Get-RelayJobEncoding $CodePage
    $bomLength = 0
    $prefix = New-Object byte[] 3
    $prefixStream = New-Object IO.FileStream($LogPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try { $prefixRead = $prefixStream.Read($prefix, 0, 3) } finally { $prefixStream.Dispose() }
    if ($prefixRead -ge 2 -and $prefix[0] -eq 0xFF -and $prefix[1] -eq 0xFE) {
        $encoding = [Text.Encoding]::Unicode; $bomLength = 2
    } elseif ($prefixRead -ge 2 -and $prefix[0] -eq 0xFE -and $prefix[1] -eq 0xFF) {
        $encoding = [Text.Encoding]::BigEndianUnicode; $bomLength = 2
    } elseif ($prefixRead -ge 3 -and $prefix[0] -eq 0xEF -and $prefix[1] -eq 0xBB -and $prefix[2] -eq 0xBF) {
        $encoding = New-Object Text.UTF8Encoding($false); $bomLength = 3
    }

    $limit = 524288
    $take = [int64]$limit
    if ($info.Length -lt $take) { $take = $info.Length }
    $start = $info.Length - $take
    if ($bomLength -eq 2 -and $start -gt $bomLength -and (($start - $bomLength) % 2) -ne 0) {
        $start++
        $take = $info.Length - $start
    }
    $buffer = New-Object byte[] ([int]$take)
    $stream = New-Object IO.FileStream($LogPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $stream.Position = $start
        $read = 0
        while ($read -lt $take) {
            $chunk = $stream.Read($buffer, $read, [int]($take - $read))
            if ($chunk -le 0) { break }
            $read += $chunk
        }
        if ($read -le 0) { $buffer = New-Object byte[] 0 }
        elseif ($read -lt $take) {
            $trimmed = New-Object byte[] $read
            [Array]::Copy($buffer, $trimmed, $read)
            $buffer = $trimmed
        }
    } finally { $stream.Dispose() }

    if ($start -eq 0 -and $bomLength -gt 0 -and $buffer.Length -ge $bomLength) {
        $trimmed = New-Object byte[] ($buffer.Length - $bomLength)
        [Array]::Copy($buffer, $bomLength, $trimmed, 0, $trimmed.Length)
        $buffer = $trimmed
    }
    $text = $encoding.GetString($buffer)
    if ($start -gt 0) {
        $cut = $text.IndexOf("`n")
        if ($cut -ge 0) { $text = $text.Substring($cut + 1) }
        $result.truncated = $true
    }
    if ($TailLines -gt 0) {
        $lines = @($text -split "`r?`n")
        while ($lines.Count -gt 0 -and -not $lines[$lines.Count - 1].Trim()) {
            if ($lines.Count -eq 1) { break }
            $lines = @($lines[0..($lines.Count - 2)])
        }
        if ($lines.Count -gt $TailLines) {
            $text = ($lines[($lines.Count - $TailLines)..($lines.Count - 1)] -join "`n")
            $result.truncated = $true
        } else {
            $text = ($lines -join "`n")
        }
    }
    if ($MaxChars -gt 0 -and $text.Length -gt $MaxChars) {
        $cutAt = $text.Length - $MaxChars
        # Хвост не должен начинаться с младшего суррогата разрезанной пары:
        # такой символ санитайзер заменил бы на '?', а пара целиком всё равно
        # уже потеряна за границей хвоста — честнее начать со следующего символа.
        if ($cutAt -gt 0 -and $cutAt -lt $text.Length) {
            $firstKept = [int][char]$text[$cutAt]
            if ($firstKept -ge 0xDC00 -and $firstKept -le 0xDFFF) { $cutAt++ }
        }
        $text = $text.Substring($cutAt)
        $result.truncated = $true
    }
    $result.text = $text
    return $result
}

# ------------------------------------------------------------- остановка ------
function Stop-RelayJobTreeByPid {
    param([int]$RootPid)
    if ($RootPid -le 0) { return $false }
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & taskkill /T /F /PID $RootPid 2>&1 | Out-Null } catch { } finally { $ErrorActionPreference = $previous }
    for ($i = 0; $i -lt 25; $i++) {
        if (-not (Get-Process -Id $RootPid -ErrorAction SilentlyContinue)) { return $true }
        Start-Sleep -Milliseconds 200
    }
    return $false
}

function Stop-RelayJob {
    <# Остановка задания вместе с деревом. Возвращает факт подтверждённой
       остановки: 'unknown' не выдаём за 'cancelled'. #>
    param([string]$Id, [string]$Reason = 'cancel')
    $meta = Get-RelayJobMeta $Id
    if (-not $meta) { return @{ ok = $false; state = 'missing'; reason = 'нет такого задания' } }
    # Процесс мог завершиться между опросами: фиксируем это раньше, чем начнём
    # убивать — иначе известный код возврата был бы затёрт на «неизвестен».
    $null = Get-RelayJobInfo $Id
    $state = [string](Get-RelayJobField $meta 'state' 'unknown')
    if ($state -ne 'running') {
        return @{ ok = $true; state = $state; already = $true; tree = '' }
    }
    $stopped = $false
    $tree = 'root-only'
    if ($script:JobRunners.ContainsKey($Id)) {
        $runner = $script:JobRunners[$Id]
        try { $stopped = $runner.KillTree(5000) } catch { $stopped = $false }
        if ($runner.HasTree) { $tree = 'job-object' }
        if ($stopped) {
            # код возврата после TerminateJobObject — это код остановки, а не
            # код программы: записывать его как результат нельзя
            try { $runner.Dispose() } catch { }
            $script:JobRunners.Remove($Id)
        }
    } else {
        $stopped = Stop-RelayJobTreeByPid ([int](Get-RelayJobField $meta 'pid' 0))
        $tree = 'taskkill'
    }
    if ($stopped) {
        Set-RelayJobField $meta 'state' 'cancelled'
        Set-RelayJobField $meta 'finished' ((Get-Date).ToUniversalTime().ToString('o'))
        Set-RelayJobField $meta 'exit_code' $null
        Set-RelayJobField $meta 'streams_open' $false
        Set-RelayJobField $meta 'note' ('остановлено мостом (' + $Reason + '); код возврата программы неизвестен')
    } else {
        # Процесс мог остаться: врать про 'cancelled' нельзя
        Set-RelayJobField $meta 'note' ('остановка не подтверждена (' + $Reason + '): процесс мог остаться')
    }
    Save-RelayJobMeta $Id
    Log ('job ' + $Id + ' stop (' + $Reason + '): stopped=' + $stopped + ' tree=' + $tree) 'info'
    return @{ ok = $stopped; state = [string](Get-RelayJobField $meta 'state' 'running'); tree = $tree; already = $false }
}

# ------------------------------------------------------------- ожидание -------
function Wait-RelayJob {
    <# Ждём завершения, не забывая о канале: hello продлевает аренду задачи,
       а раз в 30 секунд уходит строка прогресса с хвостом лога, чтобы по
       relay_steps было видно, что задание живо. #>
    param(
        [string]$Id,
        [int]$Seconds = 120,
        [string]$Action = '',
        [int]$MaxLifetime = 0
    )
    $started = Get-Date
    $deadline = $started.AddSeconds([Math]::Max(0, $Seconds))
    $lastPulse = $started
    $lastProgress = $started
    while ($true) {
        $info = Get-RelayJobInfo $Id
        if (-not $info) { return $false }
        $now = Get-Date
        if ($info.state -ne 'running') {
            # процесс вышел. Если поток ещё держит потомок, даём дочитать, пока
            # не истекло ожидание шага: иначе теряется хвост вывода (start /b).
            if (-not $info.streams_open) { return $true }
            if ($now -ge $deadline) { return $true }
        } elseif ($now -ge $deadline) {
            return $false
        }

        if ($info.state -eq 'running' -and $MaxLifetime -gt 0 -and $info.elapsed_sec -ge $MaxLifetime) {
            Log ('job ' + $Id + ': max_lifetime ' + $MaxLifetime + 's истёк, останавливаю') 'warn'
            $null = Stop-RelayJob -Id $Id -Reason ('max_lifetime ' + $MaxLifetime + 's')
            return $true
        }

        if ($script:RemoteExecution -and ($now - $lastPulse).TotalSeconds -ge $script:JobHeartbeatSecs) {
            try { Send-Hello | Out-Null } catch { Log ('heartbeat: ' + $_.Exception.Message) 'warn' }
            $lastPulse = $now
        }
        if ($script:RemoteExecution -and $Action -and ($now - $lastProgress).TotalSeconds -ge $script:JobProgressSecs) {
            $tail = Read-RelayJobLogText -LogPath (Join-Path $info.log_dir 'stdout.log') -CodePage $info.stdout_codepage -TailLines 15 -MaxChars 1500
            $note = ('[идёт ' + (Format-RelaySpan $info.elapsed_sec) + ', pid ' + $info.pid + ', вывод ' + $info.stdout_bytes + ' B]')
            $output = $note
            if ($tail.text.Trim()) { $output = $tail.text + "`n" + $note }
            try {
                $null = Send-StepLog -TaskId $script:CurrentTaskId -Action $Action -Status 'progress' -Output $output -Ms ([int]((Get-Date) - $started).TotalMilliseconds) -Title $script:CurrentStepTitle
            } catch { }
            $lastProgress = $now
        }
        Start-Sleep -Milliseconds $script:JobPollMs
    }
}

function Update-RelayJobsWatchdog {
    <# Вызывается циклом опроса: фиксирует завершения без запроса и добивает
       задания, у которых истёк жёсткий предел времени (maxLifetime). #>
    foreach ($id in @(Get-RelayJobIds)) {
        $meta = Get-RelayJobMeta $id
        if (-not $meta) { continue }
        if ([string](Get-RelayJobField $meta 'state' '') -ne 'running') { continue }
        $info = Get-RelayJobInfo $id
        if (-not $info -or $info.state -ne 'running') { continue }
        $limit = [int](Get-RelayJobField $meta 'max_lifetime' 0)
        if ($limit -gt 0 -and $info.elapsed_sec -ge $limit) {
            $null = Stop-RelayJob -Id $id -Reason ('max_lifetime ' + $limit + 's')
        }
    }
}

function Initialize-RelayJobs {
    <# На старте сессии: подобрать задания, оставшиеся от прошлого запуска, и
       почистить старые каталоги. Задание, которое вёл прошлый мост, уже не
       отслеживается — честно помечаем его 'lost', если процесс не найден. #>
    $dir = Get-RelayJobsDir
    if (-not [IO.Directory]::Exists($dir)) { return }
    $running = 0
    foreach ($id in @(Get-RelayJobIds)) {
        $info = Get-RelayJobInfo $id
        if ($info -and $info.state -eq 'running') { $running++ }
    }
    $null = Remove-OldRelayJobs
    if ($running -gt 0) { Log ('jobs: найдено работающих заданий прошлой сессии: ' + $running) 'warn' }
}

function Close-RelayJobs {
    <# Закрытие окна: дерево процессов не оставляем без надзора. Job Object
       сделал бы это сам при выходе процесса, но состояние задания надо успеть
       записать, иначе следующий запуск не отличит его от живого. #>
    foreach ($id in @($script:JobRunners.Keys)) {
        $runner = $script:JobRunners[$id]
        try {
            $null = Get-RelayJobInfo $id
            $meta = Get-RelayJobMeta $id
            if ($meta -and [string](Get-RelayJobField $meta 'state' '') -eq 'running') {
                Set-RelayJobField $meta 'state' 'cancelled'
                Set-RelayJobField $meta 'finished' ((Get-Date).ToUniversalTime().ToString('o'))
                Set-RelayJobField $meta 'exit_code' $null
                Set-RelayJobField $meta 'streams_open' $false
                Set-RelayJobField $meta 'note' 'мост закрыт: дерево процессов остановлено, код возврата неизвестен'
                Save-RelayJobMeta $id
            }
        } catch { }
        try { $runner.Dispose() } catch { }
    }
    $script:JobRunners = @{}
}

function Get-RelayJobsSummary {
    <# Короткая сводка для meta ПК: агент видит работающие задания ещё до того,
       как поставит задачу, и не повторяет команду вслепую. #>
    $running = @()
    foreach ($id in @(Get-RelayJobIds)) {
        $meta = Get-RelayJobMeta $id
        if (-not $meta) { continue }
        if ([string](Get-RelayJobField $meta 'state' '') -ne 'running') { continue }
        $running += [string](Get-RelayJobField $meta 'command' $id)
    }
    # ключ не 'count': у Hashtable есть собственное свойство Count
    return @{ running = $running.Count; commands = $running }
}

# --------------------------------------------------------------- шаг: job -----
function Invoke-JobStep {
    <# action 'job': управление заданиями. Одно действие вместо четырёх, чтобы
       ядро не росло: op = status | logs | wait | cancel | list. #>
    param($Step)
    $op = [string]$Step.op
    if (-not $op) { $op = [string]$Step.mode }
    if (-not $op) { $op = 'list' }
    $op = $op.ToLowerInvariant()
    $wanted = [string]$Step.id
    if (-not $wanted) { $wanted = [string]$Step.job }

    if ($op -eq 'list') {
        $ids = @(Get-RelayJobIds)
        if ($ids.Count -eq 0) { return (Reply 'ok' 'заданий нет') }
        $lines = @('задания (' + $ids.Count + '):')
        foreach ($id in $ids) {
            $info = Get-RelayJobInfo $id
            if (-not $info) { continue }
            $exit = 'неизвестен'
            if ($null -ne $info.exit_code) { $exit = [string]$info.exit_code }
            $lines += ('  ' + $info.id + ': ' + $info.state + ', ' + $info.action + ', pid ' + $info.pid + ', код ' + $exit + ', ' + (Format-RelaySpan $info.elapsed_sec) + ', ' + $info.command)
        }
        return (Reply 'ok' ($lines -join "`n"))
    }

    $id = Resolve-RelayJobId $wanted
    if (-not $id) {
        $text = 'job: нет задания с id "' + $wanted + '"'
        if (-not $wanted) { $text = 'job: заданий нет' }
        return (Reply 'error' $text)
    }

    switch ($op) {
        'status' {
            $info = Get-RelayJobInfo $id
            return (Reply 'ok' (Format-RelayJobInfo $info -Tail 10) @{ job = $id })
        }
        'logs' {
            $info = Get-RelayJobInfo $id
            if (-not $info) { return (Reply 'error' ('job logs: нет задания ' + $id)) }
            $tail = 40
            if ($Step.tail) { try { $tail = [Math]::Max(1, [int]$Step.tail) } catch { } }
            $which = 'both'
            if ($Step.stream) { $which = ([string]$Step.stream).ToLowerInvariant() }
            # Хвост внутри предела журнала (20000) целиком: прежние 6000 на
            # поток давали до ~12600, и Invoke-Task обрезал ответ с начала,
            # теряя хвост stderr. Один поток получает весь бюджет минус
            # резерв на заголовок и пометки, оба потока делят бюджет пополам.
            # В result.output вызывающей стороны ответ обрежется до 6000 —
            # там по контракту только сводка, полный ответ читается из журнала.
            $logLimit = Get-RelayStepOutputLimit
            $streamBudget = $logLimit - 2048
            if ($which -eq 'both') { $streamBudget = [int](($logLimit - 2048) / 2) }
            $parts = @()
            $parts += (Format-RelayJobInfo $info)
            if ($which -eq 'both' -or $which -eq 'stdout') {
                $outInfo = Read-RelayJobLogText -LogPath (Join-Path $info.log_dir 'stdout.log') -CodePage $info.stdout_codepage -TailLines $tail -MaxChars $streamBudget
                $parts += '  --- stdout (последние ' + $tail + ' строк) ---'
                if ($outInfo.text) { $parts += $outInfo.text } else { $parts += '(пусто)' }
                if ($outInfo.truncated) { $parts += ('[stdout обрезан: показан хвост из ' + $outInfo.bytes + ' B; полный файл: ' + (Join-Path $info.log_dir 'stdout.log') + ' (пока каталог не вытеснен ротацией)]') }
            }
            if ($which -eq 'both' -or $which -eq 'stderr') {
                $errInfo = Read-RelayJobLogText -LogPath (Join-Path $info.log_dir 'stderr.log') -CodePage $info.stderr_codepage -TailLines $tail -MaxChars $streamBudget
                $parts += '  --- stderr (последние ' + $tail + ' строк) ---'
                if ($errInfo.text) { $parts += $errInfo.text } else { $parts += '(пусто)' }
                if ($errInfo.truncated) { $parts += ('[stderr обрезан: показан хвост из ' + $errInfo.bytes + ' B; полный файл: ' + (Join-Path $info.log_dir 'stderr.log') + ' (пока каталог не вытеснен ротацией)]') }
            }
            return (Reply 'ok' (Limit-RelayOutput ($parts -join "`n") $logLimit) @{ job = $id })
        }
        'wait' {
            $waitFor = 60
            if ($Step.timeout) { try { $waitFor = [Math]::Max(1, [int]$Step.timeout) } catch { } }
            $limit = 0
            $meta = Get-RelayJobMeta $id
            if ($meta) { $limit = [int](Get-RelayJobField $meta 'max_lifetime' 0) }
            $done = Wait-RelayJob -Id $id -Seconds $waitFor -Action 'job' -MaxLifetime $limit
            $info = Get-RelayJobInfo $id
            if (-not $done) {
                return (Reply 'timeout' (Format-RelayJobInfo $info -Tail 15) @{ job = $id })
            }
            $text = Format-RelayJobInfo $info -Tail 20
            if ($info.state -eq 'finished' -and $null -ne $info.exit_code -and [int]$info.exit_code -eq 0) {
                return (Reply 'ok' $text @{ job = $id })
            }
            if ($info.state -eq 'finished') { return (Reply 'error' $text @{ job = $id }) }
            if ($info.state -eq 'lost') { return (Reply 'timeout' $text @{ job = $id }) }
            return (Reply 'error' $text @{ job = $id })
        }
        'cancel' {
            $result = Stop-RelayJob -Id $id -Reason 'job cancel'
            $info = Get-RelayJobInfo $id
            $text = Format-RelayJobInfo $info -Tail 10
            if ($result.already) {
                return (Reply 'ok' (('уже нечего отменять: состояние ' + $result.state) + "`n" + $text) @{ job = $id })
            }
            if (-not $result.ok) {
                return (Reply 'error' (('остановка не подтверждена (' + $result.tree + '): процесс мог остаться живым') + "`n" + $text) @{ job = $id })
            }
            return (Reply 'ok' (('задание остановлено, дерево: ' + $result.tree) + "`n" + $text) @{ job = $id })
        }
        default {
            return (Reply 'error' ('job: неизвестная операция "' + $op + '"; есть list, status, logs, wait, cancel'))
        }
    }
}

# ------------------------------------------------------- шаг: общий ребёнок ----
function Limit-StepText {
    <# Ограничение текста шага пределом журнала relay_steps (20000), а не
       compact-пределом result.output (6000): прежняя обрезка здесь теряла
       вывод ps/python/exec до Invoke-Task, и в relay_steps доходило только
       6000 даже там, где БД разрешает 20000. Пометка общая и путь не
       обещает: каталог задания может быть удалён (короткий шаг без обрезки
       его не оставляет, оставленные каталоги вытесняет ротация), поэтому
       доступность лога из сохранённого текста шага не гарантируется. #>
    param([string]$Text, $Run = $null)
    if ($null -eq $Text) { return '' }
    $limit = Get-RelayStepOutputLimit
    $wasTruncated = [bool]($Run -and $Run.truncated)
    return (Limit-RelayOutput $Text $limit -WasTruncated:$wasTruncated)
}

function Join-StepRun {
    <# Текст ответа шага. Истёкшее ожидание отвечает статусом задания, а не
       «ошибкой»: иначе непонятно, работает процесс или нет. #>
    param($ChildRun, [int]$WaitFor)
    $text = ''
    if ($ChildRun.timedout -and $ChildRun.job) {
        $text = Format-RelayTimeoutRun $ChildRun.job ([bool]$ChildRun.stopped)
    } else {
        $text = Format-Child $ChildRun
    }
    return (Limit-StepText (Add-RelayRunNote $text $ChildRun) $ChildRun)
}

function Get-StepDetach {
    <# Что делать по таймауту. По умолчанию задание продолжает работать: молча
       убитый долгий процесс — это потерянный результат. onTimeout: kill
       возвращает прежнее поведение там, где продолжение недопустимо. #>
    param($Step)
    $choice = [string]$Step.onTimeout
    if (-not $choice) { $choice = [string]$Step.on_timeout }
    $choice = $choice.Trim().ToLowerInvariant()
    if ($choice -eq 'kill' -or $choice -eq 'stop' -or $choice -eq 'abort') { return $false }
    return $true
}

function Get-StepMaxLifetime {
    <# Жёсткий предел жизни фонового задания: 0 — без предела. Действует, пока
       мост открыт; закрытие окна гасит всё дерево. #>
    param($Step)
    $raw = $Step.maxLifetime
    if ($null -eq $raw) { $raw = $Step.max_lifetime }
    if ($null -eq $raw) { return 0 }
    try { return [Math]::Max(0, [int]$raw) } catch { return 0 }
}

function Add-RelayRunNote {
    param([string]$Text, $Run)
    if ($Run -and $Run.warning) { return ([string]$Run.warning + "`n" + $Text) }
    return $Text
}

function Format-RelayTimeoutRun {
    <# Ответ на истёкшее ожидание. Главное — не выдать себя за успех или за
       обычную ошибку: сказано, что процесс жив (или остановлен), где логи и
       что делать дальше. #>
    param([string]$Id, [bool]$Stopped)
    $info = Get-RelayJobInfo $Id
    $head = @()
    if ($Stopped) {
        $head += '[таймаут: ожидание истекло, задание остановлено; код возврата программы неизвестен]'
        $head += '[вывод неполный: показан хвост; полный лог — в файле задания (путь ниже, пока каталог не вытеснен ротацией)]'
    } else {
        $head += '[таймаут: ожидание истекло, задание продолжает работать]'
        $head += '[результат неизвестен: сначала job status / job logs / job wait, повторять команду пока нельзя]'
    }
    $body = Format-RelayJobInfo $info -Tail 20
    return (($head -join "`n") + "`n" + $body)
}

function Invoke-LongChild {
    <# Замена Invoke-Child для шагов: тот же набор полей в ответе плюс сведения
       о задании. Отличие ровно одно: по таймауту процесс не убивается молча,
       а превращается в задание, которым можно управлять. #>
    param(
        [string]$Exe,
        [string]$ArgLine = '',
        [int]$WaitSeconds = 120,
        [string]$RunDir = '',
        [hashtable]$Env = $null,
        [int]$OutCodePage = 65001,
        [int]$ErrCodePage = 65001,
        [string]$Action = 'exec',
        [bool]$Detach = $true,
        [int]$MaxLifetime = 0
    )
    $started = Get-Date
    $jobsError = ''
    $readError = ''
    try { $null = Get-RelayJobRunnerType } catch { $jobsError = $_.Exception.Message }
    if ($jobsError) {
        # нет фоновых заданий (например, Constrained Language Mode) — работаем
        # старым путём, но говорим об этом честно
        Log ('фоновые задания недоступны: ' + $jobsError) 'warn'
        $old = Invoke-Child -File $Exe -Arguments $ArgLine -TimeoutSec $WaitSeconds -WorkDir $RunDir `
            -EnvVars $Env -OutputEncoding (Get-RelayJobEncoding $OutCodePage) -ErrorEncoding (Get-RelayJobEncoding $ErrCodePage)
        $old['job'] = ''
        $old['detached'] = $false
        $old['stopped'] = $false
        $old['truncated'] = $false
        $old['outputComplete'] = $true
        $old['logDir'] = ''
        $old['warning'] = '[фоновые задания недоступны: ' + $jobsError + ']'
        return $old
    }

    # Проверка «не работает ли такая же команда» делается до запуска: иначе в
    # списке нашёлся бы сам новый процесс. Это предупреждение, а не запрет.
    $duplicate = Find-RelayJobByCommand (Get-RelayCommandLabel $Exe $ArgLine)
    $warning = ''
    if ($duplicate) {
        $warning = '[внимание: такая же команда уже выполняется как ' + $duplicate + ' — проверь его состояние, прежде чем полагаться на этот запуск]'
    }

    $jobId = Start-RelayJob -Exe $Exe -ArgLine $ArgLine -RunDir $RunDir -Env $Env -Action $Action `
        -WaitTimeout $WaitSeconds -MaxLifetime $MaxLifetime -OutCodePage $OutCodePage -ErrCodePage $ErrCodePage

    $expired = -not (Wait-RelayJob -Id $jobId -Seconds $WaitSeconds -Action $Action -MaxLifetime $MaxLifetime)
    $detached = $false
    $stopped = $false
    if ($expired) {
        if ($Detach) {
            $detached = $true
            $meta = Get-RelayJobMeta $jobId
            Set-RelayJobField $meta 'detached' $true
            Set-RelayJobField $meta 'duplicate_of' $duplicate
            Save-RelayJobMeta $jobId
        } else {
            $stopResult = Stop-RelayJob -Id $jobId -Reason 'on_timeout'
            $stopped = [bool]$stopResult.ok
            # остановку не подтвердили — значит задание надо считать живым и
            # оставить под наблюдением, а не делать вид, что всё закрыто
            if (-not $stopped) { $detached = $true }
        }
    }

    $meta = Get-RelayJobMeta $jobId
    # Хвост каждого потока читаем до предела журнала, а не compact-предела:
    # итог всё равно обрежут Limit-StepText/Invoke-Task с пометкой, зато вывод
    # между 6000 и 20000 доходит до relay_steps, а обрезанный сверх того
    # остаётся целиком в файле задания (каталог при truncated не удаляется).
    $outInfo = Read-RelayJobLogText -LogPath (Join-Path (Get-RelayJobDir $jobId) 'stdout.log') -CodePage $OutCodePage -MaxChars (Get-RelayStepOutputLimit)
    $errInfo = Read-RelayJobLogText -LogPath (Join-Path (Get-RelayJobDir $jobId) 'stderr.log') -CodePage $ErrCodePage -MaxChars (Get-RelayStepOutputLimit)
    $exitCode = $null
    if ($meta) { $exitCode = Get-RelayJobField $meta 'exit_code' $null }
    if ($detached) { $exitCode = $null }
    if ($null -ne $exitCode -and [int]$exitCode -eq [int]::MinValue) {
        # .NET не отдал код возврата: честнее сказать «неизвестен», чем показать
        # число, которого не было
        $exitCode = $null
        $readError = 'код возврата не получен'
    }
    $state = 'finished'
    if ($meta) { $state = [string](Get-RelayJobField $meta 'state' 'finished') }
    if ($state -eq 'cancelled' -and -not $detached) { $expired = $true; $stopped = $true }

    if (-not $readError) { $readError = '' }
    $run = @{
        code           = $exitCode
        out            = $outInfo.text
        err            = $errInfo.text
        ms             = [int]((Get-Date) - $started).TotalMilliseconds
        timedout       = $expired
        readError      = $readError
        job            = $jobId
        detached       = $detached
        stopped        = $stopped
        state          = $state
        truncated      = ($outInfo.truncated -or $errInfo.truncated)
        outputComplete = (-not [bool](Get-RelayJobField $meta 'streams_open' $false))
        logDir         = (Get-RelayJobDir $jobId)
        stdoutBytes    = $outInfo.bytes
        stderrBytes    = $errInfo.bytes
        warning        = $warning
    }

    # Синхронный шаг не оставляет мусора только если вывод целиком поместился
    # в ответ: не обрезан по потокам И объединённый текст не обрежет
    # Limit-StepText (stdout и stderr по отдельности могут влезть в предел
    # потока, а вместе — нет; запас 512 — на разделители и служебные строки).
    # Иначе каталог остаётся: полные логи лежат в нём, пока ротация не вытеснила.
    $fitsWhole = (($outInfo.text.Length + $errInfo.text.Length + 512) -le (Get-RelayStepOutputLimit))
    if (-not $detached -and -not $run.truncated -and $fitsWhole) {
        Remove-RelayJobDir $jobId
        # ссылки на вычищенное задание в результате быть не должно
        $run.job = ''
    }
    return $run
}
