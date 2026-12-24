# Scourge Uploader: a small Windows app that puts 40217S robot code on the V5 brain.
#
# How it works, in plain terms:
#   * The programmer pushes code to GitHub. A GitHub Action builds it and posts a
#     "release" with three core files: hot.package.bin, cold.package.bin,
#     project.pros. Newer releases may also carry the three Scourge Tester files.
#   * There is code for more than one robot (Meteor, Chronos, Fireball). The window shows one robot's
#     builds at a time, and a build made for another robot is never uploaded.
#   * This app keeps a few builds, each in <InstallDir>\builds\<tag>: the newest one, the
#     last three "full builds" (the final build of a work session, listed in full-builds.json),
#     and any build someone chose to keep. Each folder has the core files, and the tester
#     files in its tester folder when they are present. A drop-down picks which build the
#     rest of the app uses.
#   * When you click "Upload to robot", the app runs the official PROS tool
#     (pros.exe upload ...) once per program the picked build has (slots 1 to 4, in
#     order). PROS sends the files over USB.
#
# Why the code looks the way it does:
#   * WinForms windows only like to be touched from the thread that made them
#     (the "UI thread"). Slow work (downloads, uploads, USB checks) runs on
#     background threads in a "runspace pool" so the window never freezes.
#   * Background threads never touch the window. They hand back a result, and
#     a WinForms Timer (which always fires on the UI thread) picks the result up
#     and updates the screen. That is our way of marshaling work back to the
#     UI thread, and it is safer in PowerShell than Control.Invoke because a
#     PowerShell script block cannot run on a thread that has no runspace.
#
# Options:
#   -SelfTest           build the window without showing it, run a few checks,
#                       print a summary, exit 0 (pass) or 1 (fail). Used by CI.
#   -InstallDir <path>  where pros-cli, the builds folder, robot.json, and selected.json live.
#                       Default: %LOCALAPPDATA%\ScourgeUploader
#   -SendCtrlC <pid>    internal helper: sends Ctrl+C to the console of that process and
#                       exits. Record results starts it so the PROS terminal gets a normal
#                       Ctrl+C instead of being killed outright.
#
# Must run on Windows PowerShell 5.1 (the version built into Windows 10 and 11),
# so this file sticks to plain ASCII and 5.1 syntax.

param(
    [switch]$SelfTest,
    [string]$InstallDir = '',
    [switch]$AfterUpdate,
    [int]$SendCtrlC = 0
)

$ErrorActionPreference = 'Stop'

# Helper mode (see -SendCtrlC above). Runs before anything else loads. The app starts
# this in its own short-lived process, because attaching to another console changes
# the console of whoever does it and must never happen inside the app.
if ($SendCtrlC -gt 0) {
    $sent = $false
    try {
        Add-Type -Namespace Scourge -Name CtrlC -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)] public static extern bool FreeConsole();
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)] public static extern bool AttachConsole(uint processId);
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)] public static extern bool SetConsoleCtrlHandler(System.IntPtr handler, bool add);
[System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)] public static extern bool GenerateConsoleCtrlEvent(uint ctrlEvent, uint processGroupId);
'@
        [void][Scourge.CtrlC]::FreeConsole()
        if ([Scourge.CtrlC]::AttachConsole([uint32]$SendCtrlC)) {
            # Ignore Ctrl+C in this helper, then send it to everything on that console.
            [void][Scourge.CtrlC]::SetConsoleCtrlHandler([System.IntPtr]::Zero, $true)
            $sent = [Scourge.CtrlC]::GenerateConsoleCtrlEvent([uint32]0, [uint32]0)
            Start-Sleep -Milliseconds 300
            [void][Scourge.CtrlC]::FreeConsole()
        }
    } catch { $sent = $false }
    if ($sent) { exit 0 }
    exit 1
}
if (-not $InstallDir) {
    $InstallDir = Join-Path $env:LOCALAPPDATA 'ScourgeUploader'
}

# The relay needs TLS 1.2. This setting covers every thread in this process.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------
# Everything comes from the team relay, which asks for the team password on every request
# (X-Scourge-Session header, a token the relay hands out at login). Nothing is read from GitHub. The relay address is not a secret.
#   <RelayBase>/builds                        build list and full-build notes
#   <RelayBase>/asset?tag=<tag|latest>&name=<file>   release.json and the build files
#   <RelayBase>/manifest?app=windows          this app's newest version and SHA-256
#   <RelayBase>/download?app=windows          this app's newest script
$script:RelayBase = 'https://scourge-results.scourge.workers.dev'
$script:AssetNames = @('hot.package.bin', 'cold.package.bin', 'project.pros')
$script:TesterAssetNames = @('tester-hot.package.bin', 'tester-cold.package.bin', 'tester-project.pros')
# One robot source builds four programs that differ only in the hot file;
# cold.package.bin and project.pros are shared. Each mode has its own fixed
# slot and program name so the four sit on the brain side by side, and one
# click uploads every program the picked build has, in slot order.
# Slot 4 is the Cascade Only (lift-only troubleshooting) program in newer builds,
# published as cascade-hot.package.bin. Build 437 onward that program is already
# slot 4 even when the release still ships it as autopath-hot.package.bin. Builds
# before 437 shipped the real Auto Pathing program under that file name. Resolve-SlotFour
# (shared code) decides which one a release has; this entry is the default "not in this build" row.
$script:SlotFourNew = @{ Label = 'Cascade Only'; Asset = 'cascade-hot.package.bin'; Slot = 4; Name = 'Scourge Cascade' }
$script:Modes = @(
    @{ Label = 'Competition'; Asset = 'hot.package.bin';            Slot = 1; Name = 'Scourge' },
    @{ Label = 'Auton Test';  Asset = 'auton-test-hot.package.bin'; Slot = 2; Name = 'Scourge Auton Test' },
    @{ Label = 'Drive Test';  Asset = 'drive-test-hot.package.bin'; Slot = 3; Name = 'Scourge Drive Test' },
    $script:SlotFourNew
)
# The other robots have two programs. Slot 2 is the same file for every robot. Chronos only ever had names
# for its programs, not for its slots, so its labels are empty.
$script:OtherModes = @{
    Chronos = @(
        @{ Label = '';            Asset = 'hot.package.bin';            Slot = 1; Name = 'Chronos' },
        @{ Label = '';            Asset = 'auton-test-hot.package.bin'; Slot = 2; Name = 'Chronos 2' }
    )
    Fireball = @(
        @{ Label = 'Competition'; Asset = 'hot.package.bin';            Slot = 1; Name = 'Fireball' },
        @{ Label = 'Skills';      Asset = 'auton-test-hot.package.bin'; Slot = 2; Name = 'Fireball Skills' }
    )
}
# The robot picked in the Robot code section (robot.json). Everything on the Upload view follows it;
# the Route Map is always Meteor's.
$script:Robot = 'Meteor'
$script:UploaderVersion = '2.15.0'
$script:UploaderScriptPath = $PSCommandPath
# Builds stay on this computer, each in builds\<tag>: the newest, the last three full builds, and
# the ones someone kept (kept.json). selected.json says which one the window shows and uploads. That
# file is Meteor's pick; Chronos and Fireball have selected-chronos.json and selected-fireball.json next to it.
# Set-SelectedBuild points the three paths below at the picked build; until one is picked they
# name the old single-build place, where an install that could not be moved forward still has its build.
# CI publishes a build for every push, so one work session can make several. The last one of a
# session is a "full build"; the relay's /builds answer lists them, each with a note.
$script:FullBuildsToShow = 3
$script:SelectedFile = Join-Path $InstallDir 'selected.json'
$script:SelectedTag = ''
$script:ProjectDir = Join-Path $InstallDir 'project'
$script:BinDir     = Join-Path $script:ProjectDir 'bin'
$script:VersionFile = Join-Path $InstallDir 'version.json'
$script:ProsDir    = Join-Path $InstallDir 'pros-cli'
$script:PollSeconds = 5        # how often to check for a plugged-in brain while idle
$script:UploadTimeoutSec = 600 # wireless uploads through a controller can take minutes
$script:LinkWaitSec = 30       # how long to wait for the controller's radio link between slots
$script:ResultsUrl = $script:RelayBase + '/results'
# The web uploader with its Practice tab showing. The browser signs in with the team password by itself; this app's
# session token is never put in an address.
$script:PracticeUrl = $script:RelayBase + '/?tab=practice'
$script:OpenAddress = { param($Address) Start-Process $Address } # -SelfTest puts its own here

# ---------------------------------------------------------------------------
# Shared code. These functions are used in two places:
#   1. on background threads (the text of this block is copied into each job)
#   2. directly, in -SelfTest mode
# So they must not touch the window or use any $script: variables.
# ---------------------------------------------------------------------------
$SharedCode = {
    $ProgressPreference = 'SilentlyContinue'

    # Put one line into the shared log queue (the UI shows it in Details).
    function Add-SharedLog {
        param($Sync, [string]$Line)
        if ($null -ne $Sync) { $Sync.Log.Enqueue($Line) }
    }

    function Get-ReleaseAssetPath {
        param([string]$Root, [string]$AssetName)
        $assetRoot = $Root
        $fileName = $AssetName
        if ($AssetName -like 'tester-*') {
            $assetRoot = Join-Path $Root 'tester'
            $fileName = $AssetName.Substring(7)
        }
        # Test-mode hot files live outside bin so PROS never sees them when it
        # uploads the Competition project folder.
        if (($AssetName -like '*-test-hot.package.bin') -or ($AssetName -eq 'cascade-hot.package.bin')) { return Join-Path $Root ('modes\' + $AssetName) }
        if ($fileName -eq 'project.pros') { return Join-Path $assetRoot $fileName }
        return Join-Path $assetRoot ('bin\' + $fileName)
    }

    # Which slot 4 program a release has, from the asset names it lists (or the files a build folder holds)
    # and its tag. Returns a mode entry (its Asset is the file to use) or $null when slot 4 is not in this build.
    # Cascade Only file present: Cascade Only. Else autopath-hot.package.bin from build 437 on: still the
    # Cascade Only program (those releases kept the old file name). Else the same file before 437: the real Auto Pathing.
    function Resolve-SlotFour {
        param([string[]]$Names = @(), [string]$Tag = '')
        $names = @($Names)
        if ($names -contains 'cascade-hot.package.bin') {
            return @{ Label = 'Cascade Only'; Asset = 'cascade-hot.package.bin'; Slot = 4; Name = 'Scourge Cascade' }
        }
        if ($names -contains 'autopath-hot.package.bin') {
            if ((Get-BuildNumber $Tag) -ge 437) {
                return @{ Label = 'Cascade Only'; Asset = 'autopath-hot.package.bin'; Slot = 4; Name = 'Scourge Cascade' }
            }
            return @{ Label = 'Auto Pathing'; Asset = 'autopath-hot.package.bin'; Slot = 4; Name = 'Scourge Auto Pathing' }
        }
        return $null
    }

    # Build a small project folder for a test mode: the shared files plus the
    # mode's hot file under the name PROS expects (bin\hot.package.bin).
    # Rebuilt from scratch each time so a stale file can never get uploaded.
    function New-ModeProject {
        param([string]$ProjectDir, [string]$ModeAsset, [string]$StageDir)
        if (Test-Path $StageDir) { Remove-Item -Path $StageDir -Recurse -Force }
        New-Item -ItemType Directory -Path (Join-Path $StageDir 'bin') -Force | Out-Null
        Copy-Item -Path (Get-ReleaseAssetPath -Root $ProjectDir -AssetName 'project.pros') -Destination (Join-Path $StageDir 'project.pros') -Force
        Copy-Item -Path (Get-ReleaseAssetPath -Root $ProjectDir -AssetName 'cold.package.bin') -Destination (Join-Path $StageDir 'bin\cold.package.bin') -Force
        Copy-Item -Path (Get-ReleaseAssetPath -Root $ProjectDir -AssetName $ModeAsset) -Destination (Join-Path $StageDir 'bin\hot.package.bin') -Force
        return $StageDir
    }

    # Run pros.exe and collect what it prints.
    # Returns a hashtable: ExitCode, Output (last 2000 lines), TimedOut, StartError.
    #   -Sync   shared hashtable from the app. Lines go to $Sync.Log (unless
    #           -Quiet) and the running process is listed in $Sync.Procs so the
    #           app can kill it if the window is closed.
    function Invoke-Pros {
        param(
            [string]$ProsExe,
            [string]$Arguments,
            [string]$WorkDir,
            [int]$TimeoutSec = 60,
            [string]$StdinText = '',
            $Sync = $null,
            [switch]$Quiet
        )
        $result = @{ ExitCode = -1; Output = ''; TimedOut = $false; StartError = '' }
        # Only the newest lines are kept, so a process that prints forever
        # cannot use up all the memory. Error messages are at the end anyway.
        $maxLines = 2000
        $lines = New-Object 'System.Collections.Generic.Queue[string]'
        $logSync = $Sync
        if ($Quiet) { $logSync = $null }

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $ProsExe
        $psi.Arguments = $Arguments
        $psi.WorkingDirectory = $WorkDir
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.RedirectStandardInput = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
        # Ask Python (PROS is written in Python) to print lines right away and in UTF-8.
        $psi.EnvironmentVariables['PYTHONUNBUFFERED'] = '1'
        $psi.EnvironmentVariables['PYTHONIOENCODING'] = 'utf-8'

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        try {
            [void]$proc.Start()
        } catch {
            $result.StartError = $_.Exception.Message
            return $result
        }
        $procId = $proc.Id
        if ($null -ne $Sync) { $Sync.Procs[$procId] = $proc }

        try {
            # PROS can ask yes/no questions (for example "remove old libraries to
            # make room?"). We pre-type the answers, then close the input so any
            # other question ends right away instead of waiting forever.
            try {
                if ($StdinText) { $proc.StandardInput.Write($StdinText) }
                $proc.StandardInput.Close()
            } catch { }

            # Read normal output and error output at the same time. Each
            # ReadLineAsync() is a "Task" we can wait on for a short moment, so
            # neither stream can fill up and block PROS.
            $deadline = (Get-Date).AddSeconds($TimeoutSec)
            $outTask = $proc.StandardOutput.ReadLineAsync()
            $errTask = $proc.StandardError.ReadLineAsync()
            try {
                while (($null -ne $outTask) -or ($null -ne $errTask)) {
                    if ((Get-Date) -gt $deadline) {
                        $result.TimedOut = $true
                        try { $proc.Kill() } catch { }
                        break
                    }
                    if (($null -ne $outTask) -and $outTask.Wait(50)) {
                        $line = $outTask.Result
                        if ($null -eq $line) {
                            $outTask = $null
                        } else {
                            $lines.Enqueue($line)
                            if ($lines.Count -gt $maxLines) { [void]$lines.Dequeue() }
                            Add-SharedLog $logSync $line
                            $outTask = $proc.StandardOutput.ReadLineAsync()
                        }
                    }
                    if (($null -ne $errTask) -and $errTask.Wait(50)) {
                        $line = $errTask.Result
                        if ($null -eq $line) {
                            $errTask = $null
                        } else {
                            $lines.Enqueue($line)
                            if ($lines.Count -gt $maxLines) { [void]$lines.Dequeue() }
                            Add-SharedLog $logSync $line
                            $errTask = $proc.StandardError.ReadLineAsync()
                        }
                    }
                }
            } catch {
                $lines.Enqueue('(reading PROS output failed: ' + $_.Exception.Message + ')')
            }

            if (-not $result.TimedOut) { [void]$proc.WaitForExit(10000) }
            if ($proc.HasExited) { $result.ExitCode = $proc.ExitCode }
        } catch {
            # Most likely the app is closing and already killed this process.
            $lines.Enqueue('(PROS was stopped: ' + $_.Exception.Message + ')')
        } finally {
            # Runs even if the app stops this background job early: never
            # leave pros.exe running, because it would keep the USB port busy.
            try {
                if (-not $proc.HasExited) {
                    $proc.Kill()
                    [void]$proc.WaitForExit(3000)
                }
            } catch { }
            if ($null -ne $Sync) { $Sync.Procs.Remove($procId) }
            try { $proc.Dispose() } catch { }
        }
        $result.Output = ($lines.ToArray() -join "`n")
        return $result
    }

    # Upload the downloaded project to the brain. Never builds anything.
    function Invoke-RobotUpload {
        param([string]$ProsExe, [string]$ProjectDir, [int]$Slot, [string]$Name, [int]$TimeoutSec = 600, $Sync = $null)
        # PROS prefers bin\monolith.bin if it is newer than the hot/cold files,
        # so make sure one never sits in the folder.
        $mono = Join-Path $ProjectDir 'bin\monolith.bin'
        if (Test-Path $mono) { Remove-Item -Path $mono -Force }
        $arguments = 'upload --slot ' + $Slot + ' --name "' + $Name + '" --after screen --no-analytics --no-sentry'
        Add-SharedLog $Sync ('> pros ' + $arguments)
        # PROS (pros-cli 3.5.6) can ask two yes/no questions during an upload,
        # and we answer "y" to each (three y's to be safe):
        #   1. "There are too many files on the V5. PROS can remove the following
        #      suggested old files: ..." The brain holds at most 3 PROS
        #      libraries. If there are more, PROS offers to delete the oldest
        #      libraries AND the programs on the brain that use them (they could
        #      not run without them anyway). Saying yes is what a programmer
        #      uploading from the PROS VS Code extension normally clicks. It can
        #      remove older programs from other slots. (PROS also deletes broken
        #      leftover files on its own, without asking.)
        #   2. "You're about to upload ... bytes wirelessly" (only when going
        #      through a controller). Yes means wait for the slow upload.
        return Invoke-Pros -ProsExe $ProsExe -Arguments $arguments -WorkDir $ProjectDir -TimeoutSec $TimeoutSec -StdinText "y`ny`ny`n" -Sync $Sync
    }

    # Counting while recording. One state hashtable per recording session, shared with
    # the window through $Sync.Rec. AP, AM and AS lines are rows of ONE autopath
    # recording, so they are counted as rows, never as tests. AL rows (the wall
    # sensor log) are counted apart as sensor rows, and AD rows (a driver recording's
    # controller log) as driver rows: neither changes the row count or whether the
    # recording is whole. Anything else is a tester result: a value, grouped by test name.
    function New-RecordState {
        return @{
            Values = 0
            Tests = (New-Object 'System.Collections.Concurrent.ConcurrentDictionary[string,bool]')
            Seqs = (New-Object 'System.Collections.Generic.HashSet[int]')
            SensorSeqs = (New-Object 'System.Collections.Generic.HashSet[int]')
            SensorRows = 0
            DriverSeqs = (New-Object 'System.Collections.Generic.HashSet[int]')
            DriverRows = 0
            Expected = 0; Seen = 0; MaxSeq = -1; Begun = 0; Full = 0; Cut = 0; Open = $false; Last = ''; Orphan = $false
        }
    }

    # Feeds one cleaned "SCOURGE,..." line into the state.
    function Add-RecordLine {
        param($St, [string]$Line)
        if ($null -eq $St) { return }
        $parts = $Line.Split(',')
        if ($parts.Count -lt 3) { return }
        $tag = $parts[1]
        if ($tag -eq 'HELLO') { return }
        # A real record has 5 fields and ends with a comma. A line cut short does not.
        $wire = ($parts.Count -eq 5) -and ($parts[4].Length -eq 0)
        if (($tag -eq 'BEGIN') -and ($parts[2] -eq 'autopath')) {
            if ($St.Open) { $St.Cut = $St.Cut + 1; $St.Last = 'cut' }
            $expected = 0
            if ($wire) {
                $b = ConvertFrom-WireBegin $parts[3]
                if ($null -ne $b) { $expected = [int]$b.Expected }
            }
            $St.Seqs.Clear()
            $St.SensorSeqs.Clear()
            $St.SensorRows = 0
            $St.DriverSeqs.Clear()
            $St.DriverRows = 0
            $St.Expected = $expected; $St.Seen = 0; $St.MaxSeq = -1
            $St.Open = $true
            $St.Begun = $St.Begun + 1
            return
        }
        if (($tag -eq 'END') -and ($parts[2] -eq 'autopath')) {
            if (-not $St.Open) {
                # An END with no BEGIN before it: the radio attached late, so the recording is incomplete.
                $St.Orphan = $true
                if ($St.Full -eq 0) { $St.Last = 'cut' }
                return
            }
            $n = -1
            if ($wire) { [void][int]::TryParse($parts[3], [ref]$n) }
            $whole = ($St.Expected -gt 0) -and ($St.Seen -eq $St.Expected) -and ($St.MaxSeq -eq ($St.Expected - 1)) -and ($n -eq $St.Expected)
            if ($whole) { $St.Full = $St.Full + 1; $St.Last = 'full' } else { $St.Cut = $St.Cut + 1; $St.Last = 'cut' }
            $St.Open = $false
            return
        }
        if (($tag -eq 'AP') -or ($tag -eq 'AM') -or ($tag -eq 'AS')) {
            if ($St.Open -and $wire) {
                $seq = -1
                if ([int]::TryParse($parts[2], [ref]$seq) -and ($seq -ge 0)) {
                    if ($St.Seqs.Add($seq)) {
                        $St.Seen = $St.Seen + 1
                        if ($seq -gt $St.MaxSeq) { $St.MaxSeq = $seq }
                    }
                }
            } elseif ($wire) {
                # A row with no BEGIN before it: the radio attached late. Counts as cut off.
                $St.Orphan = $true
                if ($St.Full -eq 0) { $St.Last = 'cut' }
            }
            return
        }
        if ($tag -eq 'AL') {
            # A sensor row: counted once per number, only inside an open recording and only when
            # well formed. Anything else is ignored (it is never a tester value).
            if ($St.Open -and $wire -and (Test-WireSensorPayload $parts[3])) {
                $seq = -1
                if ([int]::TryParse($parts[2], [ref]$seq) -and ($seq -ge 0)) {
                    if ($St.SensorSeqs.Add($seq)) { $St.SensorRows = $St.SensorRows + 1 }
                }
            }
            return
        }
        if ($tag -eq 'AD') {
            # A driver row: the same rule as a sensor row, with its own count.
            if ($St.Open -and $wire -and (Test-WireDriverPayload $parts[3])) {
                $seq = -1
                if ([int]::TryParse($parts[2], [ref]$seq) -and ($seq -ge 0)) {
                    if ($St.DriverSeqs.Add($seq)) { $St.DriverRows = $St.DriverRows + 1 }
                }
            }
            return
        }
        if ($tag -ne 'END') {
            if ($tag -ne 'BEGIN') {
                $St.Values = $St.Values + 1
                [void]$St.Tests.TryAdd([string]$tag, $true)
            } else {
                [void]$St.Tests.TryAdd([string]$parts[2], $true)
            }
        }
    }

    # The recording ended (Stop was clicked, or the terminal quit) with a recording still open.
    function Close-RecordState {
        param($St)
        if ($null -eq $St) { return }
        if ($St.Open) { $St.Cut = $St.Cut + 1; $St.Last = 'cut'; $St.Open = $false }
    }

    # Starts the helper process that sends Ctrl+C to another process's console.
    function Start-CtrlCHelper {
        param([string]$ScriptPath, [int]$TargetPid)
        if ((-not $ScriptPath) -or (-not (Test-Path -LiteralPath $ScriptPath))) { return $null }
        $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        if (-not (Test-Path -LiteralPath $ps)) { return $null }
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $ps
        $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $ScriptPath + '" -SendCtrlC ' + $TargetPid
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        try { return [System.Diagnostics.Process]::Start($psi) } catch { return $null }
    }

    # Sends Ctrl+C to a process we started with CreateNoWindow (its own hidden
    # console), so PROS sees a normal interrupt rather than a kill. This does NOT put a
    # controller's radio back: PROS closes the port before it sends the command that
    # leaves the download channel, so a controller can stay laggy after a recording
    # (the person is told to turn it off and on). True when the helper says it was sent.
    function Send-ProsCtrlC {
        param([int]$TargetPid, [string]$ScriptPath)
        $helper = Start-CtrlCHelper -ScriptPath $ScriptPath -TargetPid $TargetPid
        if ($null -eq $helper) { return $false }
        try {
            if (-not $helper.WaitForExit(10000)) { try { $helper.Kill() } catch { }; return $false }
            return ($helper.ExitCode -eq 0)
        } finally { try { $helper.Dispose() } catch { } }
    }

    # Ctrl+C first, up to GraceMs for the process to close itself, then the hard stop.
    # Returns 'exited' (was already gone), 'clean', or 'forced'.
    function Stop-ProsProcess {
        param($Proc, [string]$ScriptPath, [int]$GraceMs = 3000)
        if ($Proc.HasExited) { return 'exited' }
        $sent = Send-ProsCtrlC -TargetPid $Proc.Id -ScriptPath $ScriptPath
        if ($sent -and $Proc.WaitForExit($GraceMs)) { return 'clean' }
        try { $Proc.Kill(); [void]$Proc.WaitForExit(3000) } catch { }
        return 'forced'
    }

    # One run of "pros terminal": copies every SCOURGE line into the open writer.
    # When Stop is requested it sends Ctrl+C, keeps reading for up to 3 s so the
    # terminal is not blocked on a full pipe while it closes, then ends it if it is still there.
    function Read-ProsTerminal {
        param([string]$ProsExe, [string]$WorkDir, $Writer, $Sync, [string]$ScriptPath)
        $out = @{ StartError = ''; ExitCode = -1; Stderr = ''; Lines = 0; Requested = $false; StopMode = '' }
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $ProsExe
        $psi.Arguments = 'terminal --no-banner --no-analytics --no-sentry'
        $psi.WorkingDirectory = $WorkDir
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
        $psi.EnvironmentVariables['PYTHONUNBUFFERED'] = '1'
        $psi.EnvironmentVariables['PYTHONIOENCODING'] = 'utf-8'
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        try { [void]$proc.Start() } catch { $out.StartError = $_.Exception.Message; return $out }
        $id = $proc.Id
        $Sync.Procs[$id] = $proc
        $stderrLines = New-Object 'System.Collections.Generic.Queue[string]'
        $began = Get-Date
        $stopAt = $null
        $graceMs = 0
        try {
            $outTask = $proc.StandardOutput.ReadLineAsync()
            $errTask = $proc.StandardError.ReadLineAsync()
            while ($true) {
                if ($Sync.RecordStop -and ($null -eq $stopAt)) {
                    $out.Requested = $true
                    $sent = Send-ProsCtrlC -TargetPid $id -ScriptPath $ScriptPath
                    $stopAt = Get-Date
                    if ($sent) {
                        $graceMs = 3000
                        Add-SharedLog $Sync 'Recording: sent Ctrl+C to the PROS terminal.'
                    } else {
                        Add-SharedLog $Sync 'Recording: could not send Ctrl+C to the PROS terminal.'
                    }
                }
                if (($null -ne $stopAt) -and (((Get-Date) - $stopAt).TotalMilliseconds -ge $graceMs)) { break }
                # A terminal that has stayed up this long has linked; stop saying we are waiting.
                if (((Get-Date) - $began).TotalSeconds -ge 5) { $Sync.RecordNote = '' }
                $didRead = $false
                foreach ($stream in @('out', 'err')) {
                    $task = if ($stream -eq 'out') { $outTask } else { $errTask }
                    if (($null -ne $task) -and $task.Wait(50)) {
                        $line = $task.Result
                        if ($stream -eq 'out') { if ($null -eq $line) { $outTask = $null } else { $outTask = $proc.StandardOutput.ReadLineAsync() } }
                        else { if ($null -eq $line) { $errTask = $null } else { $errTask = $proc.StandardError.ReadLineAsync() } }
                        if ($null -ne $line) {
                            if ($stream -eq 'err') {
                                $stderrLines.Enqueue([string]$line)
                                Add-SharedLog $Sync ('[pros] ' + [string]$line)
                            }
                            $match = [regex]::Match([string]$line, 'SCOURGE,.*$')
                            if ($match.Success) {
                                $clean = $match.Value.Trim()
                                $Writer.WriteLine($clean)
                                $Writer.Flush()
                                $out.Lines = $out.Lines + 1
                                $Sync.RecordNote = ''
                                Add-RecordLine $Sync.Rec $clean
                            }
                        }
                        $didRead = $true
                    }
                }
                if ((-not $didRead) -and $proc.HasExited -and ($null -eq $outTask) -and ($null -eq $errTask)) { break }
            }
        } finally {
            if (-not $proc.HasExited) {
                $out.StopMode = 'forced'
                try { $proc.Kill(); [void]$proc.WaitForExit(3000) } catch { }
            } elseif ($out.Requested) {
                $out.StopMode = 'clean'
            }
            try { if ($proc.HasExited) { $out.ExitCode = $proc.ExitCode } } catch { }
            $Sync.Procs.Remove($id)
            try { $proc.Dispose() } catch { }
        }
        $out.Stderr = ($stderrLines.ToArray() -join "`n")
        return $out
    }

    # Records tester and autopath results into a CSV. Retry is for a controller: its
    # terminal can take several seconds to attach while the radio switches channel, and
    # may quit early, so launch again for up to RetrySec while nothing has arrived.
    function Invoke-ProsRecording {
        param([string]$ProsExe, [string]$WorkDir, [string]$FilePath, $Sync, [bool]$Retry = $false, [string]$ScriptPath = '', [int]$RetrySec = 30)
        $writer = $null
        $res = $null
        $attempts = 0
        try {
            $parent = Split-Path $FilePath -Parent
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
            $writer = New-Object System.IO.StreamWriter($FilePath, $false, (New-Object System.Text.UTF8Encoding($false)))
            $writer.WriteLine('kind,test,key,value,unit')
            $writer.Flush()
            $started = Get-Date
            while ($true) {
                $attempts++
                $one = Read-ProsTerminal -ProsExe $ProsExe -WorkDir $WorkDir -Writer $writer -Sync $Sync -ScriptPath $ScriptPath
                if ($one.StartError) { return @{ Status = 'error'; Error = $one.StartError } }
                $res = $one
                if (-not $Retry) { break }
                if ($Sync.RecordStop -or $one.Requested -or ($one.Lines -gt 0)) { break }
                if (((Get-Date) - $started).TotalSeconds -ge $RetrySec) { break }
                $Sync.RecordNote = "Waiting for the robot's radio..."
                Add-SharedLog $Sync ('Recording: the PROS terminal ended early, trying again (attempt ' + ($attempts + 1) + ').')
                for ($w = 0; ($w -lt 10) -and (-not $Sync.RecordStop); $w++) { Start-Sleep -Milliseconds 100 }
            }
        } finally {
            Close-RecordState $Sync.Rec
            $Sync.RecordNote = ''
            if ($null -ne $writer) { try { $writer.Close() } catch { } }
        }
        $requestedStop = $res.Requested -or [bool]$Sync.RecordStop
        $stderr = [string]$res.Stderr
        if ((-not $requestedStop) -and ($res.ExitCode -ne 0)) {
            if (-not $stderr) { $stderr = 'pros terminal exited with code ' + $res.ExitCode + '.' }
            return @{ Status = 'error'; ExitCode = $res.ExitCode; Error = $stderr; FilePath = $FilePath; StopMode = $res.StopMode; Attempts = $attempts }
        }
        return @{ Status = 'stopped'; ExitCode = $res.ExitCode; Error = $stderr; FilePath = $FilePath; StopMode = $res.StopMode; Attempts = $attempts }
    }

    function Get-FileSha256 {
        param([string]$Path)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            $bytes = [System.IO.File]::ReadAllBytes($Path)
            return ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace('-', '').ToLowerInvariant()
        } finally {
            $sha.Dispose()
        }
    }

    # Turn PROS output into a plain-English result.
    # Returns @{ Ok; Kind; Message; Detail }.
    function Get-UploadOutcome {
        param($Run, [int]$Slot)
        if ($null -eq $Run) {
            return @{ Ok = $false; Kind = 'Failed'; Message = 'Upload failed: nothing came back from the upload task.'; Detail = '' }
        }
        if ($Run.Error) {
            return @{ Ok = $false; Kind = 'Failed'; Message = ('Upload failed: ' + $Run.Error); Detail = '' }
        }
        if ($Run.Stopped) {
            return @{ Ok = $false; Kind = 'WrongRobot'; Message = [string]$Run.Stopped; Detail = '' }
        }
        if ($Run.StartError) {
            return @{ Ok = $false; Kind = 'NoPros'; Message = 'Could not start the PROS uploader. Run the install command again.'; Detail = $Run.StartError }
        }
        $out = [string]$Run.Output
        if ($Run.TimedOut) {
            return @{ Ok = $false; Kind = 'Timeout'; Message = 'The upload took too long and was stopped. Unplug the cable, plug it back in, and try again.'; Detail = '' }
        }
        if (($out -match 'Finished uploading') -and ($Run.ExitCode -eq 0)) {
            return @{ Ok = $true; Kind = 'Success'; Message = ('Uploaded to slot ' + $Slot + '. Run it from the brain screen.'); Detail = '' }
        }
        if ($out -match 'Multiple .* were found') {
            return @{ Ok = $false; Kind = 'Multiple'; Message = 'More than one VEX device is plugged in. Unplug everything except the brain, then try again.'; Detail = '' }
        }
        if (($out -match 'No v5 ports were found') -or ($out -match 'No port provided or located')) {
            return @{ Ok = $false; Kind = 'NoBrain'; Message = 'No brain found. Plug USB into the controller, or the brain as a backup, turn the brain on, and close VEXcode. Still failing? Try another cable, since some only charge.'; Detail = '' }
        }
        if ($out -match "doesn't appear to be connected to a V5 Brain") {
            return @{ Ok = $false; Kind = 'NoLink'; Message = 'The controller is plugged in but is not linked to the brain. Plug the cable into the brain instead.'; Detail = '' }
        }
        # The brain stopped answering partway: through a controller, the radio link dropped (PROS serial messages).
        if (($out -match "Couldn't find the response header") -or ($out -match 'Could not transfer V5 Controller to download channel') -or ($out -match "Device didn't ACK") -or ($out -match 'No response')) {
            return @{ Ok = $false; Kind = 'LinkLost'; Message = "Upload failed. The robot's radio didn't answer (link dropped). Wait for the controller to reconnect, then try again."; Detail = '' }
        }
        if (($out -match 'could not open port') -or ($out -match 'Access is denied') -or ($out -match 'PermissionError')) {
            return @{ Ok = $false; Kind = 'PortBusy'; Message = 'Another program is using the brain. Close VEXcode or any other VEX app, then try again.'; Detail = '' }
        }
        if ($out -match 'No output files were found') {
            return @{ Ok = $false; Kind = 'NoCode'; Message = 'The robot code files are missing. Click Get latest code, then try again.'; Detail = '' }
        }
        # Anything else: show the last thing PROS said.
        $last = ''
        $all = @($out -split "`n" | Where-Object { $_.Trim() -ne '' })
        if ($all.Count -gt 0) { $last = $all[$all.Count - 1].Trim() }
        if ($last.Length -gt 140) { $last = $last.Substring(0, 140) + '...' }
        $msg = 'Upload failed. See Details for the full PROS output.'
        if ($last) { $msg = 'Upload failed. PROS said: ' + $last }
        return @{ Ok = $false; Kind = 'Failed'; Message = $msg; Detail = $out }
    }

    # Read "pros lsusb" output. Looks like:
    #   VEX EDR V5 System Ports:
    #   COM3 - VEX Robotics V5 Brain - 1234 (COM3)
    #   There are no connected VEX EDR V5 User Ports
    # Returns 'brain', 'controller', 'both' (one brain and one controller), 'multiple', or 'none'.
    function Get-BrainState {
        param([string]$Output)
        $inSystem = $false
        $ports = New-Object System.Collections.Generic.List[string]
        foreach ($raw in ($Output -split "`n")) {
            $line = $raw.Trim()
            if ($line -match '^VEX EDR V5 System Ports:') { $inSystem = $true; continue }
            if (($line -match '^VEX EDR') -or ($line -match '^There are no')) { $inSystem = $false; continue }
            if ($inSystem -and ($line -match '^\S+ - ')) { $ports.Add($line) }
        }
        if ($ports.Count -eq 0) { return 'none' }
        if ($ports.Count -gt 1) {
            $controllers = @($ports | Where-Object { $_ -match 'Controller' }).Count
            if (($ports.Count -eq 2) -and ($controllers -eq 1)) { return 'both' }
            return 'multiple'
        }
        if ($ports[0] -match 'Controller') { return 'controller' }
        return 'brain'
    }

    # ------------------------------------------------------------------
    # The team relay. Every request carries the session token (from POST /login) in the X-Scourge-Session header
    # (never in the address, never logged; the password itself is only ever sent to /login). Only https is used, except this computer's own
    # loopback address (-SelfTest and the installer's tests), and a redirect is never
    # followed, so the password cannot be sent to another host.
    # ------------------------------------------------------------------

    function Test-RelayUrl {
        param([string]$Url)
        return (($Url -like 'https://*') -or ($Url -like 'http://127.0.0.1:*'))
    }

    # The HTTP status a failed request got, or 0 when nothing answered.
    function Get-RelayHttpStatus {
        param($ErrorRecord)
        $resp = $null
        try { $resp = $ErrorRecord.Exception.Response } catch { }
        if ($null -eq $resp) { return 0 }
        try { return [int]$resp.StatusCode } catch { return 0 }
    }

    # Downloads one relay address into a file. Throws like Invoke-WebRequest does, so a caller can
    # read the status from the error (Get-RelayHttpStatus).
    function Invoke-RelayFile {
        param([string]$Uri, [string]$Code, [string]$OutFile, [int]$TimeoutSec = 20)
        if (-not (Test-RelayUrl $Uri)) { throw 'The relay address is not secure, so it was not used.' }
        $headers = @{}
        if ($Code) { $headers['X-Scourge-Session'] = [string]$Code }
        Invoke-WebRequest -Uri $Uri -OutFile $OutFile -UseBasicParsing -TimeoutSec $TimeoutSec -MaximumRedirection 0 -Headers $headers
    }

    # The words for a 429 (the relay's rate limit). Nothing retries by itself.
    function Get-RelayBusyText {
        return 'Too many tries from this network. Wait a minute and try again.'
    }

    # Reads one relay address as UTF-8 text.
    # Returns @{ Status = 'ok' | 'unauthorized' (401) | 'notfound' (404) | 'offline' | 'error'; Http; Text; Error }.
    function Get-RelayText {
        param([string]$Uri, [string]$Code, [int]$TimeoutSec = 20)
        $tmp = [System.IO.Path]::GetTempFileName()
        try {
            try {
                Invoke-RelayFile -Uri $Uri -Code $Code -OutFile $tmp -TimeoutSec $TimeoutSec
            } catch {
                $http = Get-RelayHttpStatus $_
                if ($http -eq 401) { return @{ Status = 'unauthorized'; Http = 401; Text = ''; Error = 'The team password was not accepted.' } }
                if ($http -eq 404) { return @{ Status = 'notfound'; Http = 404; Text = ''; Error = 'The relay has no such file.' } }
                if ($http -eq 429) { return @{ Status = 'error'; Http = 429; Text = ''; Error = (Get-RelayBusyText) } }
                if ($http -gt 0) {
                    # The relay's own words for a failure (for example 503 "not set up"), when it sent any.
                    $body = ''
                    try {
                        $sr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream(), [System.Text.Encoding]::UTF8)
                        try { $body = $sr.ReadToEnd() } finally { $sr.Dispose() }
                    } catch { }
                    return @{ Status = 'error'; Http = $http; Text = $body; Error = ('The relay answered with HTTP ' + $http + '.') }
                }
                if ($_.Exception -is [System.Net.WebException]) { return @{ Status = 'offline'; Http = 0; Text = ''; Error = $_.Exception.Message } }
                return @{ Status = 'error'; Http = 0; Text = ''; Error = $_.Exception.Message }
            }
            $text = ''
            try { $text = [System.IO.File]::ReadAllText($tmp, [System.Text.Encoding]::UTF8) } catch { return @{ Status = 'error'; Http = 200; Text = ''; Error = $_.Exception.Message } }
            return @{ Status = 'ok'; Http = 200; Text = $text; Error = '' }
        } finally {
            Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue
        }
    }

    # Logs in: POST <relay>/login with {"code": <password>}. This is the only place the password is sent; the relay
    # answers with a session token, which is all the app keeps. 429 is 'ratelimited'; 503 with "not set up"
    # (the relay's password switch is still off) is 'notsetup'. Only 401 means the password is wrong.
    # Returns @{ Status = 'ok' | 'unauthorized' | 'notsetup' | 'ratelimited' | 'offline' | 'error'; Session; Expires; Error }.
    function Invoke-TeamLogin {
        param([string]$RelayBase, [string]$Password, [int]$TimeoutSec = 20)
        $uri = $RelayBase.TrimEnd('/') + '/login'
        if (-not (Test-RelayUrl $uri)) { return @{ Status = 'error'; Error = 'The relay address is not secure, so it was not used.' } }
        $text = ''
        try {
            $bytes = [System.Text.Encoding]::UTF8.GetBytes((@{ code = $Password } | ConvertTo-Json -Compress))
            # Content-Type goes through -ContentType: PowerShell 5.1 refuses it inside -Headers.
            $resp = Invoke-WebRequest -Uri $uri -UseBasicParsing -TimeoutSec $TimeoutSec -MaximumRedirection 0 -Method Post -Body $bytes -ContentType 'application/json; charset=utf-8'
            $text = [System.Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray())
        } catch {
            $http = Get-RelayHttpStatus $_
            if ($http -eq 401) { return @{ Status = 'unauthorized'; Error = 'That password was not accepted.' } }
            if ($http -eq 429) { return @{ Status = 'ratelimited'; Error = (Get-RelayBusyText) } }
            if ($http -gt 0) {
                $body = ''
                try {
                    $sr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream(), [System.Text.Encoding]::UTF8)
                    try { $body = $sr.ReadToEnd() } finally { $sr.Dispose() }
                } catch { }
                if (($http -eq 503) -and ($body -match 'not set up')) { return @{ Status = 'notsetup'; Error = 'The team service is not switched on yet.' } }
                return @{ Status = 'error'; Error = ('The relay answered with HTTP ' + $http + '.') }
            }
            if ($_.Exception -is [System.Net.WebException]) { return @{ Status = 'offline'; Error = $_.Exception.Message } }
            return @{ Status = 'error'; Error = $_.Exception.Message }
        }
        try {
            $d = $text | ConvertFrom-Json
            $tok = ''
            if (($null -ne $d) -and ($null -ne $d.PSObject.Properties['session'])) { $tok = [string]$d.session }
            if (($d.ok -eq $true) -and ($tok -match '^[A-Za-z0-9._~-]{8,512}$')) {
                $exp = 0
                if ($null -ne $d.PSObject.Properties['expires']) { try { $exp = [long]$d.expires } catch { } }
                return @{ Status = 'ok'; Session = $tok; Expires = $exp; Error = '' }
            }
        } catch { }
        return @{ Status = 'error'; Error = 'The relay gave an unexpected answer.' }
    }

    # Checks a saved session token: GET <relay>/session answers 200 while it is good and 401 once it has
    # expired or the password changed. Only 'unauthorized' means the token is no good; every other answer
    # is just "could not check".
    # Returns @{ Status = 'ok' | 'unauthorized' | 'ratelimited' | 'offline' | 'error'; Error }.
    function Test-TeamSession {
        param([string]$RelayBase, [string]$Code, [int]$TimeoutSec = 15)
        $r = Get-RelayText -Uri ($RelayBase.TrimEnd('/') + '/session') -Code $Code -TimeoutSec $TimeoutSec
        if ($r.Http -eq 429) { return @{ Status = 'ratelimited'; Error = (Get-RelayBusyText) } }
        if ($r.Status -eq 'ok') {
            try {
                $d = $r.Text | ConvertFrom-Json
                if (($null -ne $d) -and ($null -ne $d.PSObject.Properties['ok']) -and ($d.ok -eq $true)) { return @{ Status = 'ok'; Error = '' } }
            } catch { }
            return @{ Status = 'error'; Error = 'The relay gave an unexpected answer.' }
        }
        return @{ Status = [string]$r.Status; Error = [string]$r.Error }
    }

    # Ask the relay for a build's release.json: the newest build's (tag latest) or an older one's.
    # release.json fields: tag, title, notes, built_at (built_at may be missing
    # on older builds).
    # Returns @{ Status = 'ok' | 'none' | 'unauthorized' | 'offline' | 'error'; Release; Error }.
    # 'none' means there is no release.json yet (no build published, or the
    # newest build is from before release.json existed).
    # With -Tag it reads that older build's release.json instead of the newest one's.
    function Get-LatestRelease {
        param([string]$RelayBase, [string]$Code = '', [string]$Tag = '')
        $which = 'latest'
        if ($Tag) {
            if ($Tag -notmatch '^[A-Za-z0-9._-]+$') { return @{ Status = 'error'; Error = 'The build tag has characters that are not allowed.' } }
            $which = $Tag
        }
        $uri = $RelayBase.TrimEnd('/') + '/asset?tag=' + $which + '&name=release.json'
        $text = ''
        # The relay now and then answers 5xx once and is fine a second later, so a 5xx is tried again once.
        for ($attempt = 1; $attempt -le 2; $attempt++) {
            $got = Get-RelayText -Uri $uri -Code $Code -TimeoutSec 20
            if (($got.Status -eq 'error') -and ($got.Http -ge 500) -and ($attempt -lt 2)) { Start-Sleep -Milliseconds 800; continue }
            if ($got.Status -eq 'unauthorized') { return @{ Status = 'unauthorized'; Error = [string]$got.Error } }
            if ($got.Status -eq 'notfound') { return @{ Status = 'none' } }
            if ($got.Status -eq 'offline') { return @{ Status = 'offline'; Error = [string]$got.Error } }
            if ($got.Status -ne 'ok') { return @{ Status = 'error'; Error = [string]$got.Error } }
            $text = [string]$got.Text
            break
        }
        try {
            $rel = $text | ConvertFrom-Json
        } catch {
            return @{ Status = 'error'; Error = 'The release information file is damaged.' }
        }
        $tag = [string]$rel.tag
        # The tag becomes part of a web address, so only allow safe characters.
        if ($tag -notmatch '^[A-Za-z0-9._-]+$') {
            return @{ Status = 'error'; Error = 'The release information has no valid tag.' }
        }
        # Keep the date as text. Some PowerShell versions turn it into a DateTime.
        $built = $rel.built_at
        if ($built -is [datetime]) { $built = $built.ToUniversalTime().ToString('o') }
        # SHA-256 fingerprints of each file (newer builds only). $null = not given.
        $hashes = $null
        if ($null -ne $rel.sha256) {
            $hashes = @{}
            foreach ($prop in $rel.sha256.PSObject.Properties) {
                $hashes[[string]$prop.Name] = ([string]$prop.Value).ToLowerInvariant()
            }
        }
        return @{
            Status  = 'ok'
            Release = @{
                Tag     = $tag
                Name    = [string]$rel.title
                Notes   = [string]$rel.notes
                BuiltAt = [string]$built
                Sha256  = $hashes
            }
        }
    }

    # This app's newest version and SHA-256, from the relay (GET /manifest?app=windows).
    # Returns @{ Status = 'ok' | 'unauthorized' | 'offline' | 'error'; Version; Sha256; Error }.
    function Get-RemoteUploaderManifest {
        param([string]$RelayBase, [string]$Code = '')
        $got = Get-RelayText -Uri ($RelayBase.TrimEnd('/') + '/manifest?app=windows') -Code $Code -TimeoutSec 20
        if ($got.Status -eq 'unauthorized') { return @{ Status = 'unauthorized'; Error = [string]$got.Error } }
        if ($got.Status -ne 'ok') { return @{ Status = 'offline'; Error = [string]$got.Error } }
        try { $m = $got.Text | ConvertFrom-Json } catch { return @{ Status = 'error'; Error = 'The uploader manifest is damaged.' } }
        if (($null -eq $m) -or ($null -eq $m.PSObject.Properties['version']) -or ($null -eq $m.PSObject.Properties['sha256'])) { return @{ Status = 'error'; Error = 'The uploader manifest is incomplete.' } }
        $version = [string]$m.version
        $hash = ([string]$m.sha256).ToLowerInvariant()
        if ($version -notmatch '^\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?$') { return @{ Status = 'error'; Error = 'The uploader manifest has an invalid version.' } }
        if ($hash -notmatch '^[0-9a-f]{64}$') { return @{ Status = 'error'; Error = 'The uploader manifest has an invalid SHA-256 fingerprint.' } }
        return @{ Status = 'ok'; Version = $version; Sha256 = $hash }
    }

    function Save-UploaderUpdate {
        param([string]$RelayBase, [string]$Code, [string]$ScriptPath, [string]$ExpectedVersion, [string]$ExpectedSha256)
        $tmp = [System.IO.Path]::GetTempFileName()
        try {
            try {
                Invoke-RelayFile -Uri ($RelayBase.TrimEnd('/') + '/download?app=windows') -Code $Code -OutFile $tmp -TimeoutSec 60
            } catch {
                if ((Get-RelayHttpStatus $_) -eq 401) { return @{ Status = 'unauthorized'; Error = 'The team password was not accepted.' } }
                if ((Get-RelayHttpStatus $_) -eq 429) { return @{ Status = 'error'; Error = (Get-RelayBusyText) } }
                return @{ Status = 'error'; Error = ('Could not download the uploader update: ' + $_.Exception.Message) }
            }
            # The relay sends the script's bytes exactly as stored. Hash those downloaded bytes exactly.
            $actual = Get-FileSha256 -Path $tmp
            if ($actual -ne $ExpectedSha256) { return @{ Status = 'error'; Error = ('Uploader update SHA-256 mismatch. Expected ' + $ExpectedSha256 + ' but got ' + $actual + '.') } }
            $bak = $ScriptPath + '.bak'
            try {
                if (Test-Path $bak) { Remove-Item -Path $bak -Force }
                Copy-Item -Path $ScriptPath -Destination $bak -Force
                Move-Item -Path $tmp -Destination $ScriptPath -Force
            } catch { return @{ Status = 'error'; Error = ('Could not replace the uploader script. The current copy was kept. ' + $_.Exception.Message) } }
            return @{ Status = 'updated'; Version = $ExpectedVersion }
        } finally { Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue }
    }

    # ------------------------------------------------------------------
    # Several builds on one computer. Each build is its own folder, builds\<tag>,
    # with the layout one build always had (project.pros, bin\, tester\, modes\)
    # plus that build's version.json. selected.json holds the tag the window uses.
    # These take plain data and no window state, so a background thread and
    # -SelfTest can use them too.
    # ------------------------------------------------------------------

    # "build-313-3c15a66" -> 313, and so is "fireball-build-313-3c15a66". Any other tag -> -1, which sorts
    # after every numbered build.
    function Get-BuildNumber {
        param([string]$Tag)
        if ($Tag -match '^(?:(?:chronos|fireball)-)?build-(\d{1,9})-[0-9a-fA-F]+$') { return [int]$Matches[1] }
        return -1
    }

    # The number in a build tag as text, or ''. Looser than Get-BuildNumber: names are made from it, and a
    # tag from a hand-edited file should still read as "Build 3".
    function Get-TagNumber {
        param([string]$Tag)
        if ($Tag -match '^(?:(?:chronos|fireball)-)?build-(\d+)-') { return $Matches[1] }
        return ''
    }

    # ------------------------------------------------------------------
    # Which robot a build is for. The web app and the relay follow the same rule (web/robots.js), and
    # -SelfTest checks this copy against the cases they share (web/test/fixtures/robots.json).
    # Two different questions, never mixed: Get-BuildRobot is what the build itself says, and decides an
    # upload. Get-ListedRobot is whose list it shows in, and falls back to the tag.
    # ------------------------------------------------------------------

    function Get-RobotNames { return @('Meteor', 'Chronos', 'Fireball') }

    # " FIREBALL " -> "Fireball". Any other name -> ''. Compared byte for byte apart from case, so a name with
    # an invisible character in it is not taken for a robot.
    function Get-KnownRobot {
        param([string]$Name)
        foreach ($r in @(Get-RobotNames)) { if ([string]::Equals($r, $Name.Trim(), [System.StringComparison]::OrdinalIgnoreCase)) { return $r } }
        return ''
    }

    # Meteor's builds are tagged build-925-ad50dc5. The others carry their name in front
    # (fireball-build-12-abc1234), so their run numbers can't be mistaken for Meteor's. Four Chronos builds
    # from before that have plain tags.
    function Test-BuildTag {
        param([string]$Tag)
        return ($Tag -cmatch '^(?:(?:chronos|fireball)-)?build-[0-9]{1,9}-[0-9a-f]{7}\z')
    }

    # The robot named in the tag itself, or ''.
    function Get-RobotInTag {
        param([string]$Tag)
        if ((Test-BuildTag $Tag) -and ($Tag -cmatch '^(chronos|fireball)-')) { return (Get-KnownRobot $Matches[1]) }
        return ''
    }

    # "Build 925" is Meteor. A robot's name as a whole word ("RED Chronos") is that robot.
    function Get-RobotInName {
        param([string]$Name)
        if ($Name -match '^Build [0-9]+\z') { return 'Meteor' }
        $found = @($Name -csplit '[^A-Za-z0-9]+' | ForEach-Object { Get-KnownRobot $_ } | Where-Object { $_ } | Select-Object -Unique)
        if ($found.Count -eq 1) { return [string]$found[0] }
        return ''
    }

    function Get-RobotInText {
        param([string]$Notes, [string]$Title)
        $lines = @($Notes -split "`n" | ForEach-Object { $_.Trim() })
        # Builds made since the picker say it outright.
        $said = @($lines | Where-Object { $_ -match '^Robot:' } | ForEach-Object { Get-KnownRobot $_.Substring(6) })
        if ($said.Count -gt 0) {
            if (@($said | Select-Object -Unique).Count -eq 1) { return [string]$said[0] }
            return ''
        }
        if ($Notes.Trim()) {
            if ($lines[0] -match '^Built from robot code commit [0-9a-f]{7,40}\z') { return 'Meteor' }
            if ($lines[0] -match '^Built from [0-9a-f]+:\s*(.*)\z') { return (Get-RobotInName $Matches[1].Trim()) }
            return ''
        }
        $t = $Title.Trim()
        if ($t -match '^(.*?)\s*\(Build [0-9]+\)\z') { return (Get-RobotInName $Matches[1]) }
        if ($t -match '^(Build [0-9]+)(?:\s*\([0-9a-f]+\))?\z') { return (Get-RobotInName $Matches[1]) }
        return ''
    }

    # The robot a build is for, or '' when it doesn't say, or says two different things.
    function Get-BuildRobot {
        param([string]$Tag, [string]$Notes = '', [string]$Title = '')
        if (-not (Test-BuildTag $Tag)) { return '' }
        $byTag = Get-RobotInTag $Tag
        if ($byTag -and (-not $Notes.Trim()) -and (-not $Title.Trim())) { return $byTag }
        $byText = Get-RobotInText -Notes $Notes -Title $Title
        if ($byTag -and ($byTag -cne $byText)) { return '' }
        return $byText
    }

    # Whose list a build shows in. One that doesn't say goes by its tag, so it is seen (with the reason it
    # can't be uploaded) and not lost. Never use this to decide an upload.
    function Get-ListedRobot {
        param([string]$Tag, [string]$Notes = '', [string]$Title = '')
        $own = Get-BuildRobot -Tag $Tag -Notes $Notes -Title $Title
        if (-not $own) { $own = Get-RobotInTag $Tag }
        if (-not $own) { $own = 'Meteor' }
        return $own
    }

    # '' when this build may go on the picked robot, else why not, in plain words.
    function Get-UploadStopText {
        param([string]$Tag, [string]$Notes = '', [string]$Title = '', [string]$Robot = '')
        $name = $Tag
        $n = Get-BuildNumber $Tag
        if ($n -ge 0) { $name = 'Build ' + $n }
        if (-not $name) { $name = 'This build' }
        $own = Get-BuildRobot -Tag $Tag -Notes $Notes -Title $Title
        if (-not $own) { return ($name + " doesn't say which robot it is for, so it can't be uploaded.") }
        if ($own -cne $Robot) {
            $picked = $Robot
            if (-not $picked) { $picked = 'no robot' }
            return ($name + ' is for ' + $own + ', but ' + $picked + ' is picked. Pick ' + $own + ' to upload it.')
        }
        return ''
    }

    # The same for a build on this computer, from its own version.json. A file that is missing or can't be
    # read says nothing about its robot, so that build is stopped too.
    function Get-VersionStopText {
        param([string]$Path, [string]$Robot)
        $tag = ''; $notes = ''; $title = ''
        try {
            $v = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            $tag = [string]$v.tag; $notes = [string]$v.notes; $title = [string]$v.name
        } catch { }
        return (Get-UploadStopText -Tag $tag -Notes $notes -Title $title -Robot $Robot)
    }

    function Get-NothingPublishedText {
        param([string]$Robot)
        return ('No ' + $Robot + ' build is published yet, so there is nothing to upload.')
    }

    # The line on top of the Route Map. '' for the robot whose routes it draws.
    function Get-MapRobotNote {
        param([string]$Robot)
        if ($Robot -ceq 'Meteor') { return '' }
        return ("These routes are Meteor's. " + $Robot + ' has none here yet.')
    }

    # The published builds in a /builds answer: @{ Tag; BuiltAt (when it was published); Robot; Name (its
    # program name, like "RED Chronos", or '') }. The relay names the robot when the notes do; a relay from
    # before that sends only titles, which sort them too.
    function Read-PublishedRows {
        param($Releases)
        $seen = @{}
        foreach ($r in @($Releases)) {
            if ($null -eq $r) { continue }
            $t = [string]$r.tag
            if (((Get-BuildNumber $t) -lt 0) -or $seen.ContainsKey($t)) { continue }
            $seen[$t] = $true
            $when = $r.published_at
            if ($when -is [datetime]) { $when = $when.ToUniversalTime().ToString('o') }
            $title = [string]$r.name
            $robot = Get-KnownRobot ([string]$r.robot)
            if (-not $robot) { $robot = Get-ListedRobot -Tag $t -Title $title }
            $name = ''
            if ($title -cmatch '^([A-Za-z0-9][A-Za-z0-9 _-]{0,19}?)\s*\(Build \d+\)\z') { $name = $Matches[1] }
            @{ Tag = $t; BuiltAt = [string]$when; Robot = $robot; Name = $name }
        }
    }

    # What is known about each build: tag -> @{ Robot; When }. A stored build's own notes beat the relay's
    # list. When is the published time if there is one, so two builds are never ordered by two clocks.
    function Get-BuildFacts {
        param($Stored, $Published)
        $facts = @{}
        foreach ($p in @($Published)) { if ($null -ne $p) { $facts[[string]$p.Tag] = @{ Robot = [string]$p.Robot; When = [string]$p.BuiltAt } } }
        foreach ($s in @($Stored)) {
            if ($null -eq $s) { continue }
            $t = [string]$s.Tag
            $when = ''
            if ($facts.ContainsKey($t)) { $when = [string]$facts[$t].When }
            if (-not $when) { $when = [string]$s.BuiltAt }
            $robot = [string]$s.Robot
            if (-not $robot) { $robot = Get-ListedRobot -Tag $t }
            $facts[$t] = @{ Robot = $robot; When = $when }
        }
        return $facts
    }

    function Get-TagRobot {
        param([string]$Tag, [hashtable]$Facts = @{})
        if (($null -ne $Facts) -and $Facts.ContainsKey($Tag) -and $Facts[$Tag].Robot) { return [string]$Facts[$Tag].Robot }
        return (Get-ListedRobot -Tag $Tag)
    }

    # A time as a number that sorts. No time, or one that can't be read, is 0 (the oldest).
    function Get-WhenTicks {
        param([string]$Text)
        if (-not $Text) { return [long]0 }
        try {
            $styles = [System.Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal'
            return [long][datetime]::Parse($Text, [System.Globalization.CultureInfo]::InvariantCulture, $styles).Ticks
        } catch { return [long]0 }
    }

    # One robot's builds out of a mixed list, newest first.
    function Select-RobotBuilds {
        param($Builds, [string]$Robot = 'Meteor', [hashtable]$Facts = @{})
        $mine = @(@($Builds) | Where-Object { ($null -ne $_) -and ((Get-TagRobot ([string]$_.Tag) $Facts) -ceq $Robot) })
        return @(Sort-Builds -Builds $mine -Robot $Robot -Facts $Facts)
    }

    # The build Get latest code gets. Meteor: the one marked Latest. The others: their newest full build,
    # else their last published one; the Latest mark is what older uploaders take, so it is never theirs.
    # '' when there is none.
    function Get-NewestFor {
        param([string]$Robot, [string]$Latest = '', $Published, $FullBuilds, [hashtable]$Facts = @{})
        if ($Robot -ceq 'Meteor') {
            if (-not $Latest) { return '' }
            if ((Get-TagRobot $Latest $Facts) -ceq $Robot) { return $Latest }
        } else {
            $fulls = @(Select-RobotBuilds -Builds $FullBuilds -Robot $Robot -Facts $Facts)
            if ($fulls.Count -gt 0) { return [string]$fulls[0].Tag }
        }
        $rows = @(Select-RobotBuilds -Builds $Published -Robot $Robot -Facts $Facts)
        if ($rows.Count -gt 0) { return [string]$rows[0].Tag }
        return ''
    }

    # Where a robot's picked build is remembered. Meteor's file is the one from before the robot picker.
    function Get-SelectedPath {
        param([string]$Folder, [string]$Robot = 'Meteor')
        if ($Robot -ceq 'Meteor') { return (Join-Path $Folder 'selected.json') }
        return (Join-Path $Folder ('selected-' + $Robot.ToLowerInvariant() + '.json'))
    }

    # robot.json holds the picked robot. A missing or damaged file, or a robot this app doesn't know, is Meteor.
    function Read-RobotName {
        param([string]$Path)
        $name = ''
        try {
            if (Test-Path -LiteralPath $Path) { $name = Get-KnownRobot ([string]([System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json).robot) }
        } catch { }
        if (-not $name) { $name = 'Meteor' }
        return $name
    }

    # Written whole and then moved into place, like selected.json.
    function Write-RobotName {
        param([string]$Path, [string]$Robot)
        $tmp = $Path + '.tmp'
        [System.IO.File]::WriteAllText($tmp, (@{ robot = $Robot } | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    }

    # Newest first. The build number decides, not the date: the number is what the
    # build server counts up, and a tag from a clock that was wrong still sorts right.
    # Items are @{ Tag; BuiltAt }; BuiltAt only breaks a tie (and orders unnumbered tags).
    # That holds for Meteor. Chronos 874 was built after 875 and 877, so the other robots go by time first
    # ($Facts from Get-BuildFacts, else BuiltAt) and by number only on a tie.
    function Sort-Builds {
        param($Builds, [string]$Robot = 'Meteor', [hashtable]$Facts = @{})
        $items = @($Builds | Where-Object { $null -ne $_ })
        if ($items.Count -le 1) { return $items }
        if ($Robot -cne 'Meteor') {
            return @($items | Sort-Object `
                @{ Expression = { $w = [string]$_.BuiltAt; if (($null -ne $Facts) -and $Facts.ContainsKey([string]$_.Tag)) { $w = [string]$Facts[[string]$_.Tag].When }; Get-WhenTicks $w }; Descending = $true }, `
                @{ Expression = { Get-BuildNumber ([string]$_.Tag) }; Descending = $true }, `
                @{ Expression = { [string]$_.Tag }; Descending = $false })
        }
        return @($items | Sort-Object `
            @{ Expression = { Get-BuildNumber ([string]$_.Tag) }; Descending = $true }, `
            @{ Expression = { [string]$_.BuiltAt }; Descending = $true }, `
            @{ Expression = { [string]$_.Tag }; Descending = $false })
    }

    # Every published build of every robot, highest number first, as Read-PublishedRows gives them, for the
    # Older build list. The relay's /builds answer carries them (robot builds only, drafts left out).
    # Returns @{ Status = 'ok' | 'unauthorized' | 'error'; Source = 'relay'; Builds; Partial = $false; ApiError = ''; Error }.
    function Get-ReleaseBuildList {
        param([string]$RelayBase, [string]$Code = '')
        $fail = { param([string]$St, [string]$Why) @{ Status = $St; Source = ''; Builds = @(); Partial = $false; ApiError = ''; Error = $Why } }
        $got = Get-RelayText -Uri ($RelayBase.TrimEnd('/') + '/builds') -Code $Code -TimeoutSec 30
        if ($got.Status -eq 'unauthorized') { return (& $fail 'unauthorized' ([string]$got.Error)) }
        if ($got.Status -ne 'ok') { return (& $fail 'error' ([string]$got.Error)) }
        try { $d = $got.Text | ConvertFrom-Json } catch { return (& $fail 'error' 'The list of builds is damaged.') }
        if (($null -eq $d) -or ($null -eq $d.PSObject.Properties['releases'])) { return (& $fail 'error' 'The answer is not a list of builds.') }
        $list = @(Read-PublishedRows $d.releases)
        if ($list.Count -eq 0) { return (& $fail 'error' 'The answer lists no builds.') }
        return @{ Status = 'ok'; Source = 'relay'; Builds = @(Sort-Builds $list); Partial = $false; ApiError = ''; Error = '' }
    }

    # A full-builds.json tag: build-<number>-<7 lowercase hex>, with chronos- or fireball- in front for those robots.
    function Test-FullBuildTag {
        param([string]$Tag)
        return ($Tag -cmatch '^(?:(?:chronos|fireball)-)?build-\d+-[0-9a-f]{7}$')
    }

    # Reads full-builds.json: {"version":1,"builds":[{"tag":"build-313-3c15a66","note":"..."}, ...]}.
    # The order in the file does not matter. Entries whose tag is not build-N-sha7 are left out and named
    # in Skipped, a tag listed twice counts once, and the list comes back newest first.
    # A file that names no full builds at all (no list, an empty one, only bad entries, or a version other
    # than 1) is not Ok: taken as good, it would let the next cleanup remove every full build.
    # Returns @{ Ok; Builds = @(@{ Tag; Note; BuiltAt }); Skipped (bad entries); Error (why it is not Ok) }.
    function Read-FullBuilds {
        param([string]$Text)
        $bad = { param([string]$Why) @{ Ok = $false; Builds = @(); Skipped = @(); Error = $Why } }
        try { $d = $Text | ConvertFrom-Json } catch { return (& $bad 'It is not JSON.') }
        if (($null -eq $d) -or ($d -is [array]) -or ($d -isnot [System.Management.Automation.PSCustomObject])) { return (& $bad 'It is not a full-builds file.') }
        $v = $d.PSObject.Properties['version']
        if (($null -eq $v) -or (($v.Value -isnot [int]) -and ($v.Value -isnot [long])) -or ($v.Value -ne 1)) { return (& $bad 'Its version is not 1.') }
        $p = $d.PSObject.Properties['builds']
        if (($null -eq $p) -or ($p.Value -isnot [array])) { return (& $bad 'It has no list of builds.') }
        $seen = @{}
        $list = New-Object System.Collections.ArrayList
        $skipped = New-Object System.Collections.Generic.List[string]
        foreach ($b in @($p.Value)) {
            $tag = ''
            if ($b -is [System.Management.Automation.PSCustomObject]) { $tag = [string]$b.tag }
            if (-not (Test-FullBuildTag $tag)) {
                if ($tag) { $skipped.Add($tag) } else { $skipped.Add('(an entry with no tag)') }
                continue
            }
            if ($seen.ContainsKey($tag)) { continue }
            $seen[$tag] = $true
            # The note is shown on one line, so line breaks and other control characters become spaces.
            $note = (([string]$b.note) -replace '[\x00-\x1f\x7f]', ' ').Trim()
            [void]$list.Add(@{ Tag = $tag; Note = $note; BuiltAt = '' })
        }
        if ($list.Count -eq 0) { return (& $bad 'It lists no good build tags.') }
        return @{ Ok = $true; Builds = @(Sort-Builds $list.ToArray()); Skipped = @($skipped.ToArray()); Error = '' }
    }

    # The last good copy of full-builds.json, saved next to selected.json.
    function Read-FullBuildsCache {
        param([string]$Path)
        try {
            if ($Path -and (Test-Path -LiteralPath $Path)) { return (Read-FullBuilds ([System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8))) }
        } catch { }
        return @{ Ok = $false; Builds = @(); Skipped = @(); Error = 'There is no saved copy.' }
    }

    # The full-builds list: the relay's copy when it can be read (and then saved to $CachePath),
    # else the last good copy, else an empty list. Never throws: Get latest code must not fail over it.
    # The relay's /builds answer carries full-builds.json as full_builds, and the published builds beside it.
    # Returns @{ Status = 'ok' | 'cache' | 'none'; Builds; Skipped (entries left out); Error;
    #            Published (Read-PublishedRows, $null when the list was not read); Relay (Get-RelayText's Status) }.
    function Get-FullBuilds {
        param([string]$RelayBase, [string]$Code = '', [string]$CachePath)
        $err = ''
        $published = $null
        $got = Get-RelayText -Uri ($RelayBase.TrimEnd('/') + '/builds') -Code $Code -TimeoutSec 30
        if ($got.Status -eq 'ok') {
            try {
                $d = $got.Text | ConvertFrom-Json
                if (($null -ne $d) -and ($null -ne $d.PSObject.Properties['releases']) -and ($null -ne $d.releases)) { $published = @(Read-PublishedRows $d.releases) }
                $fb = $null
                if (($null -ne $d) -and ($null -ne $d.PSObject.Properties['full_builds'])) { $fb = $d.full_builds }
                if ($null -eq $fb) {
                    $err = 'The relay could not read full-builds.json.'
                } else {
                    $text = $fb | ConvertTo-Json -Depth 6 -Compress
                    $r = Read-FullBuilds $text
                    if ($r.Ok) {
                        if ($CachePath) {
                            $part = $CachePath + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
                            try {
                                # Its own temp name: the startup check and Get latest code can both save at once.
                                [System.IO.File]::WriteAllText($part, $text, (New-Object System.Text.UTF8Encoding($false)))
                                Move-Item -LiteralPath $part -Destination $CachePath -Force
                            } catch { Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue }
                        }
                        return @{ Status = 'ok'; Builds = $r.Builds; Skipped = $r.Skipped; Error = ''; Published = $published; Relay = 'ok' }
                    }
                    $err = 'The published full-builds.json is damaged. ' + $r.Error
                }
            } catch {
                $err = $_.Exception.Message
            }
        } else {
            $err = [string]$got.Error
        }
        $c = Read-FullBuildsCache $CachePath
        if ($c.Ok) { return @{ Status = 'cache'; Builds = $c.Builds; Skipped = $c.Skipped; Error = $err; Published = $published; Relay = [string]$got.Status } }
        return @{ Status = 'none'; Builds = @(); Skipped = @(); Error = $err; Published = $published; Relay = [string]$got.Status }
    }

    # The full builds the drop-down shows and this computer keeps: the $Count newest (for Meteor the
    # highest-numbered), less the one already shown as the newest build. One robot's list goes in.
    function Select-ShownFullBuilds {
        param($FullBuilds, [string]$Newest = '', [int]$Count = 3, [string]$Robot = 'Meteor', [hashtable]$Facts = @{})
        return @(@(Sort-Builds -Builds @($FullBuilds) -Robot $Robot -Facts $Facts) | Select-Object -First $Count | Where-Object { [string]$_.Tag -cne $Newest })
    }

    # A name for a kept build: 1 to 40 characters after trimming, on one line. Returns the problem, or ''.
    function Get-KeptNameError {
        param([string]$Name)
        $n = ([string]$Name).Trim()
        if (-not $n) { return 'Enter a name.' }
        if ($n.Length -gt 40) { return 'Use 40 characters or fewer.' }
        if ($n -match '[\x00-\x1f\x7f]') { return 'Use one line of text.' }
        return ''
    }

    # kept.json, this computer's own list of builds someone chose to keep:
    # {"version":1,"kept":{"<tag>":{"name":"<name>"}}}. A missing file is an empty list. A file that cannot
    # be read is Damaged: the list is empty, Get latest code removes nothing, and the file stays as it is
    # until someone keeps or renames a build (Write-KeptBuilds then saves it as kept.json.bak).
    # An entry whose name is blank, too long, or not a name (a hand edit) stays kept: dropping it would let
    # Get latest code remove that build. Its name is made good, cut to 40 characters or "Build N".
    # A tag that could not be a build folder is left out; no such folder can be removed anyway.
    # Returns @{ Kept (tag -> name); Damaged; Error }.
    function Read-KeptBuilds {
        param([string]$Path)
        $kept = @{}
        if (-not (Test-Path -LiteralPath $Path)) { return @{ Kept = $kept; Damaged = $false; Error = '' } }
        try {
            $d = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            if (($null -eq $d) -or ($d -is [array]) -or ($d -isnot [System.Management.Automation.PSCustomObject]) -or ($d.kept -isnot [System.Management.Automation.PSCustomObject])) { throw 'It has no kept list.' }
            foreach ($p in $d.kept.PSObject.Properties) {
                $tag = [string]$p.Name
                # The tag becomes a folder name, so only the same safe characters as everywhere else.
                if (($tag -notmatch '^[A-Za-z0-9._-]+$') -or ($tag -match '^\.+$')) { continue }
                $name = ''
                if ($p.Value -is [System.Management.Automation.PSCustomObject]) { $name = (([string]$p.Value.name) -replace '[\x00-\x1f\x7f]', ' ').Trim() }
                if ($name.Length -gt 40) { $name = $name.Substring(0, 40).Trim() }
                if (-not $name) { $num = Get-TagNumber $tag; if ($num) { $name = 'Build ' + $num } else { $name = $tag } }
                if ($name.Length -gt 40) { $name = $name.Substring(0, 40) }
                $kept[$tag] = $name
            }
        } catch {
            return @{ Kept = @{}; Damaged = $true; Error = $_.Exception.Message }
        }
        return @{ Kept = $kept; Damaged = $false; Error = '' }
    }

    # Written whole and then swapped into place, so a crash never leaves half a file. A damaged
    # kept.json is copied to kept.json.bak before it is replaced, so nothing in it is lost.
    # A missing kept.json means "nothing kept", so there must be no moment without one: another window
    # reading then would let Get latest code remove kept builds. Move-Item -Force and File.Replace both
    # leave such a moment (the old file goes first); MoveFileEx renames the new file over the old in one step.
    function Write-KeptBuilds {
        param([string]$Path, [hashtable]$Kept)
        if ((Test-Path -LiteralPath $Path) -and (Read-KeptBuilds $Path).Damaged) { Copy-Item -LiteralPath $Path -Destination ($Path + '.bak') -Force }
        $map = [ordered]@{}
        foreach ($t in @(@($Kept.Keys) | Sort-Object)) { $map[[string]$t] = [ordered]@{ name = ([string]$Kept[$t]).Trim() } }
        $json = [ordered]@{ version = 1; kept = $map } | ConvertTo-Json -Depth 4
        $tmp = $Path + '.tmp'
        [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
        if (-not ('Scourge.KeptFile' -as [type])) {
            Add-Type -Namespace Scourge -Name KeptFile -MemberDefinition '[System.Runtime.InteropServices.DllImport("kernel32.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode, SetLastError = true)] public static extern bool MoveFileEx(string from, string to, int flags);'
        }
        # 9 = replace an existing file (1) and return only once the move is on the disk (8).
        if (-not [Scourge.KeptFile]::MoveFileEx($tmp, $Path, 9)) { throw (New-Object System.ComponentModel.Win32Exception([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())) }
    }

    # The tag becomes a folder name, so only the same safe characters the release check allows.
    function Get-BuildFolder {
        param([string]$InstallDir, [string]$Tag)
        if (($Tag -notmatch '^[A-Za-z0-9._-]+$') -or ($Tag -match '^\.+$')) { throw 'That is not a valid build tag.' }
        return (Join-Path (Join-Path $InstallDir 'builds') $Tag)
    }

    # A build counts only when its three core files and its version.json are all there.
    function Test-BuildComplete {
        param([string]$Folder)
        return (Test-Path (Join-Path $Folder 'project.pros')) -and
               (Test-Path (Join-Path $Folder 'bin\hot.package.bin')) -and
               (Test-Path (Join-Path $Folder 'bin\cold.package.bin')) -and
               (Test-Path (Join-Path $Folder 'version.json'))
    }

    # Every complete build in builds\, highest number first, as @{ Tag; BuiltAt; Name; Folder; Robot (whose list
    # it shows in, from its own notes) }.
    # A half-downloaded folder (.download), a leftover (.old), or a folder whose
    # version.json names a different tag is not a build.
    function Get-StoredBuilds {
        param([string]$InstallDir)
        $root = Join-Path $InstallDir 'builds'
        if (-not (Test-Path $root)) { return @() }
        $list = New-Object System.Collections.ArrayList
        foreach ($d in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
            if ($d.Name -match '\.(download|old)$') { continue }
            if (-not (Test-BuildComplete $d.FullName)) { continue }
            try {
                $v = [System.IO.File]::ReadAllText((Join-Path $d.FullName 'version.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            } catch { continue }
            if ([string]$v.tag -ne $d.Name) { continue }
            $built = $v.built_at
            if ($built -is [datetime]) { $built = $built.ToUniversalTime().ToString('o') }
            [void]$list.Add(@{ Tag = $d.Name; BuiltAt = [string]$built; Name = [string]$v.name; Folder = $d.FullName
                Robot = (Get-ListedRobot -Tag $d.Name -Notes ([string]$v.notes) -Title ([string]$v.name)) })
        }
        return @(Sort-Builds $list.ToArray())
    }

    # Which builds stay: exactly the tags in $Protect (the newest, the full builds shown, the kept
    # ones, the one picked). Nothing else can be using a build meanwhile: the window runs Get latest
    # code only while it is otherwise idle. Returns @{ Keep; Evict } as tag lists, newest first.
    function Select-BuildsToKeep {
        param($Builds, [string[]]$Protect = @())
        $sorted = @(Sort-Builds $Builds)
        $keepTags = New-Object System.Collections.Generic.List[string]
        $evict = New-Object System.Collections.Generic.List[string]
        foreach ($b in $sorted) {
            $t = [string]$b.Tag
            if (@($Protect) -ccontains $t) { $keepTags.Add($t) } else { $evict.Add($t) }
        }
        return @{ Keep = @($keepTags.ToArray()); Evict = @($evict.ToArray()) }
    }

    # Deletes the builds Select-BuildsToKeep drops. Best effort: a folder Explorer or a
    # virus scanner has open can be left half deleted; Initialize-Builds clears such pieces at the next start.
    # Only $Robot's builds can go. Returns the tags that went.
    function Remove-OldBuilds {
        param([string]$InstallDir, [string[]]$Protect = @(), $Sync = $null, [string]$Robot = 'Meteor')
        $mine = @(Get-StoredBuilds $InstallDir | Where-Object { [string]$_.Robot -ceq $Robot })
        $keepPlan = Select-BuildsToKeep -Builds $mine -Protect $Protect
        $gone = New-Object System.Collections.Generic.List[string]
        foreach ($t in $keepPlan.Evict) {
            try {
                Remove-Item -LiteralPath (Get-BuildFolder -InstallDir $InstallDir -Tag $t) -Recurse -Force -ErrorAction Stop
                $gone.Add($t)
            } catch {
                Add-SharedLog $Sync ('Could not remove old build ' + $t + ', it will be tried again later: ' + $_.Exception.Message)
            }
        }
        return @($gone.ToArray())
    }

    # The tag in selected.json, or '' when the file is missing, damaged, or names something unsafe.
    function Read-SelectedTag {
        param([string]$Path)
        try {
            if (-not (Test-Path -LiteralPath $Path)) { return '' }
            $d = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            $t = [string]$d.tag
            if (($t -match '^[A-Za-z0-9._-]+$') -and ($t -notmatch '^\.+$')) { return $t }
        } catch { }
        return ''
    }

    # Written whole and then moved into place, so a crash never leaves half a pointer.
    function Write-SelectedTag {
        param([string]$Path, [string]$Tag)
        $tmp = $Path + '.tmp'
        [System.IO.File]::WriteAllText($tmp, (@{ tag = $Tag } | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    }

    # The newest of some tags of one robot.
    function Get-NewestTag {
        param([string[]]$Tags, [string]$Robot = 'Meteor', [hashtable]$Facts = @{})
        $items = @($Tags | Where-Object { $_ } | ForEach-Object { @{ Tag = [string]$_; BuiltAt = '' } })
        if ($items.Count -eq 0) { return '' }
        return [string](@(Sort-Builds -Builds $items -Robot $Robot -Facts $Facts)[0].Tag)
    }

    # The tag to use when the wanted one may be gone: the wanted tag if it is stored, else the newest stored.
    function Resolve-SelectedTag {
        param([string]$Wanted, [string[]]$Stored, [string]$Robot = 'Meteor', [hashtable]$Facts = @{})
        if ($Wanted -and (@($Stored) -contains $Wanted)) { return $Wanted }
        return (Get-NewestTag -Tags $Stored -Robot $Robot -Facts $Facts)
    }

    # After Get latest code: someone who had the newest build picked moves up to the new newest;
    # someone who picked an older build on purpose stays on it. The lists are one robot's. $Latest is the
    # build Get latest code just got: with nothing picked, that one is used if it is here.
    function Get-TagAfterDownload {
        param([string[]]$Before, [string[]]$After, [string]$Selected, [string]$Robot = 'Meteor', [hashtable]$Facts = @{}, [string]$Latest = '')
        $newest = Get-NewestTag -Tags $After -Robot $Robot -Facts $Facts
        if ((-not $Selected) -or (@($After) -notcontains $Selected)) {
            if ($Latest -and (@($After) -ccontains $Latest)) { return $Latest }
            return $newest
        }
        if ($Selected -ceq (Get-NewestTag -Tags $Before -Robot $Robot -Facts $Facts)) { return $newest }
        return $Selected
    }

    # The line shown after Get latest code. When a build picked on purpose is not the newest one
    # stored, it says so, because Upload still sends the picked one. $KeptNames holds kept builds' names
    # (tag -> name); a kept build reads as "Practice auton (Build 308)". $Newest is the build to call the
    # newest when it is not simply the highest number (the other robots).
    function Get-DownloadStatusText {
        param([string]$Status, [string[]]$Downloaded, [string[]]$After, [string]$Selected, [hashtable]$KeptNames = @{}, [string]$Newest = '')
        $label = {
            param([string]$t)
            $num = Get-TagNumber $t
            $plain = $t
            if ($num) { $plain = 'build ' + $num }
            if ($KeptNames.ContainsKey($t) -and $KeptNames[$t]) {
                if ($num) { $KeptNames[$t] + ' (Build ' + $num + ')' } else { $KeptNames[$t] + ' (' + $t + ')' }
            } else { $plain }
        }
        if (-not $Newest) { $Newest = Get-NewestTag $After }
        $text = ''
        if ($Status -eq 'downloaded') {
            $names = @($Downloaded | ForEach-Object { & $label $_ })
            if ($names.Count -le 1) { $text = 'Downloaded ' + ($names -join '') + '.' }
            else { $text = 'Downloaded ' + $names.Count + ' builds (' + ($names -join ', ') + ').' }
        } else {
            $text = 'You already have the latest code.'
        }
        if ($Selected -and $newest -and ($Selected -cne $newest)) {
            return @{ Text = ($text + ' Still using ' + (& $label $Selected) + ' (you picked it). Pick ' + (& $label $newest) + ' in the drop-down to use it.'); Kind = 'info' }
        }
        # Builds came down but none of them is the one in use: say which build Upload will send.
        if (($Status -eq 'downloaded') -and $Selected -and (@($Downloaded) -cnotcontains $Selected)) {
            return @{ Text = ($text + ' Using ' + (& $label $Selected) + '.'); Kind = 'info' }
        }
        if ($Status -eq 'downloaded') { return @{ Text = ($text + ' Ready to upload.'); Kind = 'success' } }
        return @{ Text = $text; Kind = 'info' }
    }

    # Before builds\ existed, one build lived in project\ with version.json beside it. Moves
    # that build to builds\<tag> so nobody loses it. Returns the tag moved, or '' when
    # there was nothing to move or it could not be done (the old folder is then left alone).
    function Move-LegacyProject {
        param([string]$InstallDir)
        $project = Join-Path $InstallDir 'project'
        $versionPath = Join-Path $InstallDir 'version.json'
        if (-not ((Test-Path $project) -and (Test-Path $versionPath))) { return '' }
        $dest = ''
        try {
            $tag = [string]([System.IO.File]::ReadAllText($versionPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json).tag
            $dest = Get-BuildFolder -InstallDir $InstallDir -Tag $tag
            if (Test-Path $dest) { return '' }
            New-Item -ItemType Directory -Path (Split-Path $dest -Parent) -Force | Out-Null
            # version.json goes into the folder first, so the one rename below leaves a whole build.
            Copy-Item -LiteralPath $versionPath -Destination (Join-Path $project 'version.json') -Force
            Move-Item -LiteralPath $project -Destination $dest
        } catch {
            # Put the folder back if it was already moved, so the old layout is whole again.
            if ($dest -and (Test-Path $dest) -and (-not (Test-Path $project))) { try { Move-Item -LiteralPath $dest -Destination $project } catch { } }
            if (Test-Path $project) { Remove-Item -LiteralPath (Join-Path $project 'version.json') -Force -ErrorAction SilentlyContinue }
            return ''
        }
        Remove-Item -LiteralPath $versionPath -Force -ErrorAction SilentlyContinue
        return $tag
    }

    # The relay address of one file of a build.
    function Get-RelayAssetUrl {
        param([string]$RelayBase, [string]$Tag, [string]$Name)
        return ($RelayBase.TrimEnd('/') + '/asset?tag=' + [uri]::EscapeDataString($Tag) + '&name=' + [uri]::EscapeDataString($Name))
    }

    # Download one release into builds\<tag>, checking every file against the fingerprints in
    # its release.json. $Release is the Release hashtable Get-LatestRelease returns.
    # Every file comes from the relay: <RelayBase>/asset?tag=<tag>&name=<file>, with the team password.
    # Returns @{ Status = 'downloaded' | 'current' | 'unauthorized' | 'offline' | 'error'; Release; Error }.
    function Save-ReleaseBuild {
        param($Release, [string]$RelayBase, [string]$Code, [string]$InstallDir, [string[]]$AssetNames, $Sync = $null)
        $rel = $Release
        $testerNames = @('tester-hot.package.bin', 'tester-cold.package.bin', 'tester-project.pros')
        $testerMentioned = $false
        $testerCandidate = $false
        if ($null -ne $rel.Sha256) {
            $testerCandidate = $true
            foreach ($n in $testerNames) {
                if ($rel.Sha256.ContainsKey($n)) { $testerMentioned = $true } else { $testerCandidate = $false }
            }
        }

        # Test-mode hot files are optional the same way: older releases do not
        # list them, and a bad one only turns that mode off.
        $modeNames = @('auton-test-hot.package.bin', 'drive-test-hot.package.bin')
        $listedModes = @()
        if ($null -ne $rel.Sha256) {
            $listedModes = @($modeNames | Where-Object { $rel.Sha256.ContainsKey($_) })
            # Slot 4 is one program, so only the file Resolve-SlotFour picks is fetched.
            $slotFourPick = Resolve-SlotFour -Names @($rel.Sha256.Keys | ForEach-Object { [string]$_ }) -Tag ([string]$rel.Tag)
            if ($null -ne $slotFourPick) { $listedModes += $slotFourPick.Asset }
        }

        $projectDir = Get-BuildFolder -InstallDir $InstallDir -Tag $rel.Tag
        $haveAll = $true
        foreach ($n in $AssetNames) {
            if (-not (Test-Path (Get-ReleaseAssetPath -Root $projectDir -AssetName $n))) { $haveAll = $false }
        }
        if ($testerCandidate) {
            foreach ($n in $testerNames) {
                if (-not (Test-Path (Get-ReleaseAssetPath -Root $projectDir -AssetName $n))) { $haveAll = $false }
            }
        }
        foreach ($n in $listedModes) {
            # A test-mode copy counts only if it still matches this release's
            # fingerprint; otherwise the whole build downloads again and is checked.
            $p = Get-ReleaseAssetPath -Root $projectDir -AssetName $n
            if (-not (Test-Path $p)) { $haveAll = $false; continue }
            $actual = (Get-FileHash -Path $p -Algorithm SHA256).Hash.ToLowerInvariant()
            if ($actual -ne ([string]$rel.Sha256[$n]).ToLowerInvariant()) { $haveAll = $false }
        }
        function Write-VersionMetadata {
            param($Release, [string]$DownloadedAt, [string]$Folder)
            $ver = @{
                tag           = $Release.Tag
                name          = $Release.Name
                notes         = $Release.Notes
                built_at      = $Release.BuiltAt
                downloaded_at = $DownloadedAt
            }
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText((Join-Path $Folder 'version.json'), ($ver | ConvertTo-Json), $utf8NoBom)
        }
        # The folder is named for the tag, so finding every file in it means this build is already here.
        if ($haveAll) {
            $downloadedAt = (Get-Date).ToUniversalTime().ToString('o')
            $existingVersionPath = Join-Path $projectDir 'version.json'
            if (Test-Path $existingVersionPath) {
                try {
                    $existingVersion = [System.IO.File]::ReadAllText($existingVersionPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
                    if ($null -ne $existingVersion.PSObject.Properties['downloaded_at']) {
                        $existingDownloadedAt = [string]$existingVersion.downloaded_at
                        if ($existingDownloadedAt) { $downloadedAt = $existingDownloadedAt }
                    }
                } catch { }
            }
            Write-VersionMetadata -Release $rel -DownloadedAt $downloadedAt -Folder $projectDir
            return @{ Status = 'current'; Release = $rel; TesterAvailable = $testerCandidate }
        }

        # Download into a side folder first, then swap it in. If the download
        # breaks halfway, nothing else changes: the other builds are separate
        # folders. Every file comes from the same tag, so all of them belong to one build.
        $stage = $projectDir + '.download'
        if (Test-Path $stage) { Remove-Item -Path $stage -Recurse -Force }
        New-Item -ItemType Directory -Path (Join-Path $stage 'bin') -Force | Out-Null
        try {
            foreach ($n in $AssetNames) {
                $dest = Get-ReleaseAssetPath -Root $stage -AssetName $n
                New-Item -ItemType Directory -Path (Split-Path $dest -Parent) -Force | Out-Null
                $url = Get-RelayAssetUrl -RelayBase $RelayBase -Tag $rel.Tag -Name $n
                try {
                    Invoke-RelayFile -Uri $url -Code $Code -OutFile $dest -TimeoutSec 120
                } catch {
                    $resp = $_.Exception.Response
                    if (($null -ne $resp) -and ([int]$resp.StatusCode -eq 404)) {
                        throw ('Build ' + $rel.Tag + ' is missing ' + $n + '. Ask the programmer to check the build.')
                    }
                    throw
                }
                if ((-not (Test-Path $dest)) -or ((Get-Item $dest).Length -eq 0)) {
                    throw ('Downloaded file ' + $n + ' is empty.')
                }
            }
            if ($null -ne $rel.Sha256) {
                foreach ($n in $AssetNames) {
                    $file = Get-ReleaseAssetPath -Root $stage -AssetName $n
                    $expected = $rel.Sha256[$n]
                    $actual = (Get-FileHash -Path $file -Algorithm SHA256).Hash.ToLowerInvariant()
                    if ((-not $expected) -or ($actual -ne $expected)) {
                        throw ('Download was damaged (' + $n + ' failed its SHA-256 check), try Get latest code again.')
                    }
                }
            }
        } catch {
            $err = $_.Exception
            Remove-Item -Path $stage -Recurse -Force -ErrorAction SilentlyContinue
            # A refused password stops the whole download; the caller asks for it again.
            if ((Get-RelayHttpStatus $_) -eq 401) { return @{ Status = 'unauthorized'; Error = 'The team password was not accepted.' } }
            if ((Get-RelayHttpStatus $_) -eq 429) { return @{ Status = 'error'; Error = (Get-RelayBusyText) } }
            # No server answer at all means no internet.
            # (PowerShell 5.1 reports that as a WebException with no Response.)
            if ((($err -is [System.Net.WebException]) -and ($null -eq $err.Response)) -or
                ($err.GetType().Name -eq 'HttpRequestException')) {
                return @{ Status = 'offline'; Error = $err.Message }
            }
            return @{ Status = 'error'; Error = $err.Message }
        }

        $testerReady = $false
        if ($testerCandidate) {
            try {
                foreach ($n in $testerNames) {
                    $dest = Get-ReleaseAssetPath -Root $stage -AssetName $n
                    New-Item -ItemType Directory -Path (Split-Path $dest -Parent) -Force | Out-Null
                    $url = Get-RelayAssetUrl -RelayBase $RelayBase -Tag $rel.Tag -Name $n
                    try {
                        Invoke-RelayFile -Uri $url -Code $Code -OutFile $dest -TimeoutSec 120
                    } catch {
                        $resp = $_.Exception.Response
                        if (($null -ne $resp) -and ([int]$resp.StatusCode -eq 404)) {
                            throw ('Build ' + $rel.Tag + ' is missing ' + $n + '.')
                        }
                        throw
                    }
                    if ((-not (Test-Path $dest)) -or ((Get-Item $dest).Length -eq 0)) {
                        throw ('Downloaded file ' + $n + ' is empty.')
                    }
                    $expected = $rel.Sha256[$n]
                    $actual = (Get-FileHash -Path $dest -Algorithm SHA256).Hash.ToLowerInvariant()
                    if ($actual -ne $expected) {
                        throw ('Download was damaged (' + $n + ' failed its SHA-256 check).')
                    }
                }
                $testerReady = $true
            } catch {
                $testerError = $_.Exception.Message
                Remove-Item -Path (Join-Path $stage 'tester') -Recurse -Force -ErrorAction SilentlyContinue
                Add-SharedLog $Sync ('Tester download unavailable: ' + $testerError)
            }
        } elseif ($testerMentioned) {
            Add-SharedLog $Sync 'Tester download unavailable: the release tester fingerprints are incomplete.'
        }

        foreach ($n in $listedModes) {
            $dest = Get-ReleaseAssetPath -Root $stage -AssetName $n
            try {
                New-Item -ItemType Directory -Path (Split-Path $dest -Parent) -Force | Out-Null
                Invoke-RelayFile -Uri (Get-RelayAssetUrl -RelayBase $RelayBase -Tag $rel.Tag -Name $n) -Code $Code -OutFile $dest -TimeoutSec 120
                if ((-not (Test-Path $dest)) -or ((Get-Item $dest).Length -eq 0)) { throw ('Downloaded file ' + $n + ' is empty.') }
                $actual = (Get-FileHash -Path $dest -Algorithm SHA256).Hash.ToLowerInvariant()
                if ($actual -ne $rel.Sha256[$n]) { throw ('Download was damaged (' + $n + ' failed its SHA-256 check).') }
            } catch {
                Remove-Item -Path $dest -Force -ErrorAction SilentlyContinue
                Add-SharedLog $Sync ('Test mode download unavailable (' + $n + '): ' + $_.Exception.Message)
            }
        }

        # version.json goes in before the folder moves into place, so a build only
        # counts as stored once it is whole.
        try {
            Write-VersionMetadata -Release $rel -DownloadedAt ((Get-Date).ToUniversalTime().ToString('o')) -Folder $stage
        } catch {
            Remove-Item -Path $stage -Recurse -Force -ErrorAction SilentlyContinue
            return @{ Status = 'error'; Error = ('Could not write the build information. ' + $_.Exception.Message) }
        }

        # Swap the new folder in without ever deleting a working copy first:
        #   builds\<tag> -> builds\<tag>.old, new -> builds\<tag>, then delete the .old one.
        # (A copy exists here only when an earlier download of this tag was incomplete or failed its check.)
        # If the middle step fails, the .old folder goes back to being the build.
        $old = $projectDir + '.old'
        if (Test-Path $old) { Remove-Item -Path $old -Recurse -Force }
        $hadOld = Test-Path $projectDir
        try {
            if ($hadOld) { Move-Item -Path $projectDir -Destination $old }
        } catch {
            Remove-Item -Path $stage -Recurse -Force -ErrorAction SilentlyContinue
            return @{ Status = 'error'; Error = ('Could not replace the old copy of this build (is a file open?). ' + $_.Exception.Message) }
        }
        try {
            Move-Item -Path $stage -Destination $projectDir
        } catch {
            $moveError = $_.Exception.Message
            if ($hadOld) { Move-Item -Path $old -Destination $projectDir }
            Remove-Item -Path $stage -Recurse -Force -ErrorAction SilentlyContinue
            return @{ Status = 'error'; Error = ('Could not put the new code in place. ' + $moveError) }
        }
        if ($hadOld) { Remove-Item -Path $old -Recurse -Force -ErrorAction SilentlyContinue }

        return @{ Status = 'downloaded'; Release = $rel; TesterAvailable = $testerReady }
    }

    # The release Get latest code is after, once /builds was read ($Full from Get-FullBuilds).
    # Meteor: $Info, the answer for the tag "latest", as always. If that is another robot's build, marked
    # Latest by mistake, Meteor's newest published build is asked for instead.
    # The others never ask for "latest". Returns what Get-LatestRelease returns, plus the Status 'empty':
    # the list was read and names no build of this robot. A list that was not read is never 'empty'.
    function Get-RobotRelease {
        param([string]$RelayBase, [string]$Code, [string]$Robot, $Info, $Full, [hashtable]$Facts = @{})
        if ($Robot -ceq 'Meteor') {
            if ($Info.Status -ne 'ok') { return $Info }
            if ((Get-ListedRobot -Tag $Info.Release.Tag -Notes $Info.Release.Notes -Title $Info.Release.Name) -ceq $Robot) { return $Info }
        }
        if ($null -eq $Full.Published) {
            if (@('unauthorized', 'offline') -contains [string]$Full.Relay) { return @{ Status = [string]$Full.Relay; Error = [string]$Full.Error } }
            return @{ Status = 'error'; Error = ('The list of builds could not be read. ' + [string]$Full.Error).Trim() }
        }
        $latest = ''
        if ($Robot -ceq 'Meteor') { $latest = [string]$Info.Release.Tag }
        $Facts = $Facts.Clone()
        if ($latest) { $Facts[$latest] = @{ Robot = (Get-ListedRobot -Tag $latest -Notes $Info.Release.Notes -Title $Info.Release.Name); When = '' } }
        $want = Get-NewestFor -Robot $Robot -Latest $latest -Published $Full.Published -FullBuilds $Full.Builds -Facts $Facts
        if (-not $want) { return @{ Status = 'empty'; Error = '' } }
        $got = Get-LatestRelease -RelayBase $RelayBase -Code $Code -Tag $want
        if (($got.Status -eq 'ok') -and ($got.Release.Tag -cne $want)) { return @{ Status = 'error'; Error = ('The release information for ' + $want + ' names a different build.') } }
        return $got
    }

    # Get latest code: download the picked robot's newest release and its last full builds, then drop
    # builds of that robot nobody needs any more.
    #   * The newest build comes from release.json (as it always did); see Get-RobotRelease.
    #   * The full builds are the robot's $FullCount newest tags in full-builds.json (Get-FullBuilds:
    #     the published copy, else the last good copy, else none). Trouble with that list never fails
    #     this; the newest build still comes down.
    #   * One build failing (a damaged file) fails only that build.
    #   * What stays: the newest, the full builds shown, every tag in $KeptTags, and $SelectedTag
    #     (the build in use), however old, plus whatever kept.json and every robot's pick file in $InstallDir
    #     say at that moment, and every build of another robot. The rest goes, but only once the newest build is
    #     safely stored and turned out to be this robot's, only when the list names a full build of this robot, and only
    #     when a full-builds list was read and kept.json could be read (both when the window started,
    #     $KeptDamaged false, and again just before removing): without both, a build to keep cannot be
    #     told from the rest, so nothing is removed.
    # Returns @{ Status = 'downloaded' | 'current' | 'empty' | 'none' | 'unauthorized' | 'offline' | 'error'; Release (the newest);
    #            Downloaded (tags fetched this time); Failed (tag -> reason); Evicted (tags removed);
    #            FullBuilds; FullStatus; Published; Error }.
    function Save-LatestRelease {
        param([string]$RelayBase, [string]$Code, [string]$InstallDir, [string[]]$AssetNames, [string]$SelectedTag = '',
            [string]$FullBuildsCache = '', [string[]]$KeptTags = @(), [bool]$KeptDamaged = $false, [int]$FullCount = 3, $Sync = $null, [string]$Robot = 'Meteor')
        if (-not $Robot) { $Robot = 'Meteor' }
        $info = $null
        if ($Robot -ceq 'Meteor') {
            $info = Get-LatestRelease -RelayBase $RelayBase -Code $Code
            if ($info.Status -ne 'ok') { return $info }
        }

        $full = Get-FullBuilds -RelayBase $RelayBase -Code $Code -CachePath $FullBuildsCache
        $facts = Get-BuildFacts -Stored @(Get-StoredBuilds $InstallDir) -Published $full.Published
        $info = Get-RobotRelease -RelayBase $RelayBase -Code $Code -Robot $Robot -Info $info -Full $full -Facts $facts
        if ($info.Status -ne 'ok') {
            $info.FullBuilds = $full.Builds; $info.FullStatus = $full.Status; $info.Published = $full.Published
            return $info
        }
        $latest = $info.Release
        if ($full.Status -eq 'cache') { Add-SharedLog $Sync ('Full builds: using the saved list, the published one could not be read (' + $full.Error + ')') }
        elseif ($full.Status -eq 'none') { Add-SharedLog $Sync ('Full builds unavailable, so only the newest build was fetched: ' + $full.Error) }
        if (@($full.Skipped).Count -gt 0) { Add-SharedLog $Sync ('Full builds: left out entries whose tag is not build-N-<7 lowercase hex>: ' + (@($full.Skipped) -join ', ')) }
        $robotFull = @(Select-RobotBuilds -Builds $full.Builds -Robot $Robot -Facts $facts)
        $shownFull = @(Select-ShownFullBuilds -FullBuilds $robotFull -Newest $latest.Tag -Count $FullCount -Robot $Robot -Facts $facts | ForEach-Object { [string]$_.Tag })
        $wanted = @($latest.Tag) + $shownFull

        $downloaded = New-Object System.Collections.Generic.List[string]
        $failed = @{}
        $latestResult = $null
        foreach ($tag in $wanted) {
            $rel = $null
            if ($tag -ceq $latest.Tag) {
                $rel = $latest
            } else {
                $older = Get-LatestRelease -RelayBase $RelayBase -Code $Code -Tag $tag
                if ($older.Status -eq 'unauthorized') { return @{ Status = 'unauthorized'; Error = [string]$older.Error } }
                if (($older.Status -eq 'ok') -and ($older.Release.Tag -ceq $tag)) {
                    $rel = $older.Release
                } else {
                    $failed[$tag] = if ($older.Error) { [string]$older.Error } else { 'It has no release information.' }
                    Add-SharedLog $Sync ('Could not get ' + $tag + ': ' + $failed[$tag])
                    continue
                }
            }
            $r = Save-ReleaseBuild -Release $rel -RelayBase $RelayBase -Code $Code -InstallDir $InstallDir -AssetNames $AssetNames -Sync $Sync
            if ($r.Status -eq 'unauthorized') { return @{ Status = 'unauthorized'; Error = [string]$r.Error } }
            if ($tag -ceq $latest.Tag) { $latestResult = $r }
            if ($r.Status -eq 'downloaded') { $downloaded.Add($tag) }
            elseif ($r.Status -ne 'current') {
                $failed[$tag] = [string]$r.Error
                if ($tag -cne $latest.Tag) { Add-SharedLog $Sync ('Could not get ' + $tag + ': ' + $r.Error) }
            }
        }

        # Only drop old builds once the newest one is safely stored.
        $evicted = @()
        if (($latestResult.Status -eq 'downloaded') -or ($latestResult.Status -eq 'current')) {
            # $KeptTags and $SelectedTag are this window's copies. Another window may have kept or picked a
            # build since, so kept.json and the pick files are read again now, and what they say stays too.
            $keptNow = Read-KeptBuilds (Join-Path $InstallDir 'kept.json')
            if ($full.Status -eq 'none') {
                Add-SharedLog $Sync 'No old builds were removed, because the full-builds list could not be read.'
            } elseif ($KeptDamaged -or $keptNow.Damaged) {
                Add-SharedLog $Sync 'No old builds were removed, because kept.json could not be read, so which builds are kept is not known.'
            } elseif ((Get-ListedRobot -Tag $latest.Tag -Notes $latest.Notes -Title $latest.Name) -cne $Robot) {
                Add-SharedLog $Sync ('No old builds were removed, because ' + $latest.Tag + ' turned out not to be a ' + $Robot + ' build.')
            } elseif ($robotFull.Count -eq 0) {
                Add-SharedLog $Sync ('No old builds were removed, because no full builds are listed for ' + $Robot + '.')
            } else {
                $pickedNow = @(Get-RobotNames | ForEach-Object { Read-SelectedTag (Get-SelectedPath -Folder $InstallDir -Robot $_) })
                $protect = @(@($latest.Tag, $SelectedTag) + $pickedNow + $shownFull + @($KeptTags) + @($keptNow.Kept.Keys) | Where-Object { $_ })
                $evicted = @(Remove-OldBuilds -InstallDir $InstallDir -Protect $protect -Sync $Sync -Robot $Robot)
            }
        }
        $out = @{ Release = $latest; Downloaded = @($downloaded.ToArray()); Failed = $failed; Evicted = $evicted; TesterAvailable = $latestResult.TesterAvailable; FullBuilds = $full.Builds; FullStatus = $full.Status; Published = $full.Published }
        if (($latestResult.Status -eq 'downloaded') -or ($latestResult.Status -eq 'current')) {
            if ($downloaded.Count -gt 0) { $out.Status = 'downloaded' } else { $out.Status = 'current' }
        } else {
            $out.Status = $latestResult.Status
            $out.Error = $latestResult.Error
        }
        return $out
    }

    # Downloads one build by its tag (picked from the Older build list, or a listed build that is not
    # here yet), checked against that build's own release.json like every other build. Removes nothing:
    # an older build picked this way stays until the next Get latest code, unless it is kept.
    # Returns Save-ReleaseBuild's result plus Tag.
    function Save-OneBuild {
        param([string]$RelayBase, [string]$Code, [string]$InstallDir, [string[]]$AssetNames, [string]$Tag, $Sync = $null)
        $info = Get-LatestRelease -RelayBase $RelayBase -Code $Code -Tag $Tag
        if ($info.Status -eq 'none') { return @{ Status = 'error'; Tag = $Tag; Error = ('Build ' + $Tag + ' has no release information, so it cannot be checked.') } }
        if ($info.Status -ne 'ok') { $info.Tag = $Tag; return $info }
        if ($info.Release.Tag -cne $Tag) { return @{ Status = 'error'; Tag = $Tag; Error = ('The release information for ' + $Tag + ' names a different build.') } }
        $r = Save-ReleaseBuild -Release $info.Release -RelayBase $RelayBase -Code $Code -InstallDir $InstallDir -AssetNames $AssetNames -Sync $Sync
        $r.Tag = $Tag
        return $r
    }

    # ------------------------------------------------------------------
    # Route Map: reading recordings and measuring misses. Plain data in,
    # plain data out, so the window, a background thread, and -SelfTest can
    # all use it. Field frame: origin at the field center, inches, +Y away
    # from our station, +X to our right, heading 0 = +Y, clockwise positive.
    # ------------------------------------------------------------------

    # Reads a text file that another program may still be writing to. A plain
    # ReadAllText would fail while Record results has the file open.
    function Read-SharedText {
        param([string]$Path)
        # A results file is a few hundred KB. Anything this big is not one, so do not read it.
        if ((New-Object System.IO.FileInfo($Path)).Length -gt 50MB) { throw 'The file is over 50 MB.' }
        $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
            try { return $sr.ReadToEnd() } finally { $sr.Dispose() }
        } finally { $fs.Dispose() }
    }

    # Parses the payload of one AP, AM, or AS row. Returns $null when it is not a
    # valid row of that kind. V holds the numbers (the type word's slot stays 0).
    function ConvertFrom-WireRow {
        param([string]$Tag, [string]$Payload)
        $count = 0
        $wordAt = -1
        if ($Tag -eq 'AP') { $count = 9 }
        elseif ($Tag -eq 'AM') { $count = 8; $wordAt = 1 }
        elseif ($Tag -eq 'AS') { $count = 10; $wordAt = 2 }
        else { return $null }
        $p = $Payload.Split(';')
        if ($p.Length -ne $count) { return $null }
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $ns = [System.Globalization.NumberStyles]::AllowLeadingSign
        $v = New-Object 'int[]' $count
        $word = ''
        for ($i = 0; $i -lt $count; $i++) {
            if ($i -eq $wordAt) {
                if ($p[$i].Length -eq 0) { return $null }
                $word = $p[$i]
                continue
            }
            $n = 0
            if (-not [int]::TryParse($p[$i], $ns, $inv, [ref]$n)) { return $null }
            $v[$i] = $n
        }
        return @{ V = $v; Word = $word }
    }

    # True when the payload is a well formed AL row (the wall sensor log), the same rule as
    # tools/autopath/wire.py: 15 to 18 parts; 0 time, 1 first sample (not below 0), 2 one of
    # "-OSA", 3 to 6 numbers, 7 four letters from "URLSCBFW-?", 8 on numbers. Numbers are
    # read as long so the legal 2147483647 never overflows.
    function Test-WireSensorPayload {
        param([string]$Payload)
        $p = $Payload.Split(';')
        if (($p.Length -lt 15) -or ($p.Length -gt 18)) { return $false }
        if ($p[2].Length -ne 1) { return $false }
        if ('-OSA'.IndexOf($p[2][0]) -lt 0) { return $false }
        if ($p[7].Length -ne 4) { return $false }
        foreach ($c in $p[7].ToCharArray()) {
            if ('URLSCBFW-?'.IndexOf($c) -lt 0) { return $false }
        }
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $ns = [System.Globalization.NumberStyles]::AllowLeadingSign
        for ($i = 0; $i -lt $p.Length; $i++) {
            if (($i -eq 2) -or ($i -eq 7)) { continue }
            $n = [long]0
            if (-not [long]::TryParse($p[$i], $ns, $inv, [ref]$n)) { return $false }
            if (($n -gt 2147483648) -or ($n -lt -2147483648)) { return $false }
            if (($i -eq 1) -and ($n -lt 0)) { return $false }
        }
        return $true
    }

    # True when the payload is a well formed AD row (a driver recording's controller log):
    # exactly 17 whole numbers, part 1 (the AP sample it belongs to) not below 0, and every
    # number within 2^31 either way, like an AL row.
    function Test-WireDriverPayload {
        param([string]$Payload)
        $p = $Payload.Split(';')
        if ($p.Length -ne 17) { return $false }
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $ns = [System.Globalization.NumberStyles]::AllowLeadingSign
        for ($i = 0; $i -lt $p.Length; $i++) {
            $n = [long]0
            if (-not [long]::TryParse($p[$i], $ns, $inv, [ref]$n)) { return $false }
            if (($n -gt 2147483648) -or ($n -lt -2147483648)) { return $false }
            if (($i -eq 1) -and ($n -lt 0)) { return $false }
        }
        return $true
    }

    # BEGIN payload: v=1;kind;side;rows;build
    function ConvertFrom-WireBegin {
        param([string]$Payload)
        $p = $Payload.Split(';')
        if ($p.Length -lt 5) { return $null }
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $ns = [System.Globalization.NumberStyles]::AllowLeadingSign
        $ver = $p[0].Trim()
        if ($ver.StartsWith('v=', [System.StringComparison]::Ordinal)) { $ver = $ver.Substring(2) }
        $version = 0
        $rows = 0
        if (-not [int]::TryParse($ver, $ns, $inv, [ref]$version)) { return $null }
        if (-not [int]::TryParse($p[3], $ns, $inv, [ref]$rows)) { return $null }
        $side = $p[2].Trim()
        if (($side -cne 'L') -and ($side -cne 'R')) { return $null }
        return @{ Version = $version; Kind = $p[1].Trim(); Side = $side; Expected = $rows; Build = ($p[4..($p.Length - 1)] -join ';') }
    }

    # Closes one open recording: it becomes a session, or a rejection that says why.
    function Complete-WireSession {
        param($Op, $EndRows, $Sessions, $Rejected)
        $got = $Op.Rows.Count
        $expected = [int]$Op.Expected
        $top = $expected
        foreach ($k in $Op.Rows.Keys) { if (($k + 1) -gt $top) { $top = $k + 1 } }
        $missing = New-Object System.Collections.Generic.List[int]
        for ($i = 0; ($i -lt $top) -and ($missing.Count -lt 8); $i++) {
            if (-not $Op.Rows.ContainsKey($i)) { [void]$missing.Add($i) }
        }
        $missingCount = $top - $got
        $fail = ''
        if ($Op.Conflict) { $fail = [string]$Op.Conflict }
        elseif ($Op.Version -ne 1) { $fail = 'unknown wire version ' + $Op.Version + ' (this reader knows version 1).' }
        elseif ($null -eq $EndRows) { $fail = 'no END line (the send was cut off) after ' + $got + ' of ' + $expected + ' rows.' }
        elseif ($EndRows -ne $expected) { $fail = 'BEGIN says ' + $expected + ' rows but END says ' + $EndRows + ' (received ' + $got + ').' }
        elseif ($missingCount -gt 0) { $fail = 'received ' + $got + ' of ' + $expected + ' rows with gaps.' }
        elseif ($got -ne $expected) { $fail = 'received ' + $got + ' rows but BEGIN says ' + $expected + '.' }
        if ($fail) {
            $text = 'Rejected ' + $Op.Kind + ' recording: ' + $fail
            if ($missing.Count -gt 0) {
                $text += ' Missing row numbers: ' + ($missing.ToArray() -join ', ')
                if ($missingCount -gt $missing.Count) { $text += ' and ' + ($missingCount - $missing.Count) + ' more' }
                $text += '.'
            }
            [void]$Rejected.Add(@{ Kind = $Op.Kind; Reason = $fail; Got = $got; Expected = $expected; MissingCount = $missingCount; Missing = $missing.ToArray(); Text = $text; Source = '' })
            return
        }
        $t = New-Object 'System.Collections.Generic.List[double]'
        $xs = New-Object 'System.Collections.Generic.List[double]'
        $ys = New-Object 'System.Collections.Generic.List[double]'
        $hs = New-Object 'System.Collections.Generic.List[double]'
        $marks = New-Object System.Collections.ArrayList
        $events = New-Object System.Collections.ArrayList
        $sb = New-Object System.Text.StringBuilder
        for ($i = 0; $i -lt $expected; $i++) {
            $r = $Op.Rows[$i]
            $v = $r.Row.V
            [void]$sb.Append($r.Tag).Append('|').Append($r.Payload).Append("`n")
            # Values on the wire are hundredths (x, y, heading) and milliseconds.
            if ($r.Tag -eq 'AP') {
                $t.Add($v[0] / 1000.0); $xs.Add($v[1] / 100.0); $ys.Add($v[2] / 100.0); $hs.Add($v[3] / 100.0)
            } elseif ($r.Tag -eq 'AM') {
                [void]$marks.Add(@{ T = $v[0] / 1000.0; Type = $r.Row.Word; X = $v[2] / 100.0; Y = $v[3] / 100.0; H = $v[4] / 100.0; Lift = $v[5]; Tilt = $v[6]; Claw = $v[7] })
            } else {
                [void]$events.Add(@{ T = $v[0] / 1000.0; Step = $v[1]; Type = $r.Row.Word; Tx = $v[3] / 100.0; Ty = $v[4] / 100.0; Th = $v[5] / 100.0; X = $v[6] / 100.0; Y = $v[7] / 100.0; H = $v[8] / 100.0; Ok = $v[9] })
            }
        }
        $tArr = $t.ToArray(); $xArr = $xs.ToArray(); $yArr = $ys.ToArray(); $hArr = $hs.ToArray()
        # Samples are drawn as a line, so they must be in time order. They nearly always are.
        $n = $tArr.Length
        $inOrder = $true
        for ($i = 1; $i -lt $n; $i++) { if ($tArr[$i] -lt $tArr[$i - 1]) { $inOrder = $false; break } }
        if (-not $inOrder) {
            $keys = [double[]]$tArr.Clone()
            $idx = New-Object 'int[]' $n
            for ($i = 0; $i -lt $n; $i++) { $idx[$i] = $i }
            [Array]::Sort([Array]$keys, [Array]$idx)
            $nx = New-Object 'double[]' $n; $ny = New-Object 'double[]' $n; $nh = New-Object 'double[]' $n
            for ($i = 0; $i -lt $n; $i++) { $nx[$i] = $xArr[$idx[$i]]; $ny[$i] = $yArr[$idx[$i]]; $nh[$i] = $hArr[$idx[$i]] }
            $tArr = $keys; $xArr = $nx; $yArr = $ny; $hArr = $nh
        }
        $markArr = @($marks.ToArray())
        $eventArr = @($events.ToArray())
        $markSorted = $true
        for ($i = 1; $i -lt $markArr.Count; $i++) { if ($markArr[$i].T -lt $markArr[$i - 1].T) { $markSorted = $false } }
        if (-not $markSorted) { $markArr = @($markArr | Sort-Object -Property T) }
        $eventSorted = $true
        for ($i = 1; $i -lt $eventArr.Count; $i++) { if ($eventArr[$i].T -lt $eventArr[$i - 1].T) { $eventSorted = $false } }
        if (-not $eventSorted) { $eventArr = @($eventArr | Sort-Object -Property T) }
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            $hash = ([BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Op.Kind + '|' + $Op.Side + '|' + $sb.ToString())))).Replace('-', '')
        } finally { $sha.Dispose() }
        [void]$Sessions.Add(@{
            Kind = $Op.Kind; Side = $Op.Side; WasSide = $Op.Side; Rows = $expected; SensorRows = $Op.Sensors.Count; DriverRows = $Op.Drivers.Count; Build = $Op.Build
            Fingerprint = $hash; T = $tArr; X = $xArr; Y = $yArr; H = $hArr
            Marks = $markArr; Events = $eventArr; Source = ''; When = ''; Order = ''
        })
    }

    # Reads recording text (a results file, or anything with SCOURGE lines in it).
    # Text before "SCOURGE," on a line is dropped. A recording counts only when it
    # has BEGIN, every row number from 0 with no gap, and a matching END. A repeat
    # of a whole recording is kept once (the last copy). Returns
    # @{ Sessions = complete recordings as sent; Rejected = why the others failed }.
    function ConvertFrom-ScourgeWire {
        param([string]$Text)
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $ns = [System.Globalization.NumberStyles]::AllowLeadingSign
        $sessions = New-Object System.Collections.ArrayList
        $rejected = New-Object System.Collections.ArrayList
        $orphans = 0
        $op = $null
        foreach ($raw in ($Text -split '[\r\n]+')) {
            $line = $raw
            if ($line.IndexOf([char]27) -ge 0) { $line = [regex]::Replace($line, '\x1b\[[0-9;?]*[ -/]*[@-~]', '') }
            $at = $line.IndexOf('SCOURGE,', [System.StringComparison]::Ordinal)
            if ($at -lt 0) { continue }
            if ($at -gt 0) { $line = $line.Substring($at) }
            $pieces = @($line)
            if ($line.IndexOf('SCOURGE,', 1, [System.StringComparison]::Ordinal) -ge 0) { $pieces = [regex]::Split($line, '(?=SCOURGE,)') }
            foreach ($rawPiece in $pieces) {
                $piece = $rawPiece.Trim()
                if (-not $piece.StartsWith('SCOURGE,', [System.StringComparison]::Ordinal)) { continue }
                $f = $piece.Split(',')
                # A real record ends with a comma, so its last field is empty. A line
                # that got cut short loses that comma, which is how it is caught.
                if (($f.Length -ne 5) -or ($f[4].Length -ne 0)) { continue }
                $tag = $f[1]
                if (($tag -eq 'BEGIN') -and ($f[2] -eq 'autopath')) {
                    $b = ConvertFrom-WireBegin $f[3]
                    if ($null -eq $b) { continue }
                    if ($null -ne $op) { Complete-WireSession $op $null $sessions $rejected }
                    $op = @{
                        Expected = $b.Expected; Kind = $b.Kind; Side = $b.Side; Build = $b.Build; Version = $b.Version
                        Rows = (New-Object 'System.Collections.Generic.Dictionary[int,object]'); Conflict = $null
                        Sensors = (New-Object 'System.Collections.Generic.HashSet[int]')
                        Drivers = (New-Object 'System.Collections.Generic.HashSet[int]')
                    }
                } elseif (($tag -eq 'END') -and ($f[2] -eq 'autopath')) {
                    $endRows = 0
                    if (-not [int]::TryParse($f[3], $ns, $inv, [ref]$endRows)) { continue }
                    if ($null -eq $op) { $orphans++; continue }
                    Complete-WireSession $op $endRows $sessions $rejected
                    $op = $null
                } elseif (($tag -eq 'AP') -or ($tag -eq 'AM') -or ($tag -eq 'AS')) {
                    $seq = 0
                    if (-not [int]::TryParse($f[2], $ns, $inv, [ref]$seq)) { continue }
                    if ($seq -lt 0) { continue }
                    $row = ConvertFrom-WireRow $tag $f[3]
                    if ($null -eq $row) { continue }
                    if ($null -eq $op) { $orphans++; continue }
                    if ($op.Rows.ContainsKey($seq)) {
                        $old = $op.Rows[$seq]
                        if (($old.Tag -ne $tag) -or ($old.Payload -ne $f[3])) { $op.Conflict = 'row ' + $seq + ' arrived twice with different contents.' }
                        continue
                    }
                    $op.Rows[$seq] = @{ Tag = $tag; Payload = $f[3]; Row = $row }
                } elseif ($tag -eq 'AL') {
                    # Sensor rows: counted once per number inside an open recording. A bad row, a repeat
                    # or one with no recording open is ignored, and never conflicts with the recording.
                    if ($null -eq $op) { continue }
                    $seq = 0
                    if (-not [int]::TryParse($f[2], $ns, $inv, [ref]$seq)) { continue }
                    if ($seq -lt 0) { continue }
                    if (-not (Test-WireSensorPayload $f[3])) { continue }
                    [void]$op.Sensors.Add($seq)
                } elseif ($tag -eq 'AD') {
                    # Driver rows: the same rule as sensor rows, counted on their own.
                    if ($null -eq $op) { continue }
                    $seq = 0
                    if (-not [int]::TryParse($f[2], $ns, $inv, [ref]$seq)) { continue }
                    if ($seq -lt 0) { continue }
                    if (-not (Test-WireDriverPayload $f[3])) { continue }
                    [void]$op.Drivers.Add($seq)
                }
            }
        }
        if ($null -ne $op) { Complete-WireSession $op $null $sessions $rejected }
        if ($orphans -gt 0) {
            [void]$rejected.Add(@{ Kind = '?'; Reason = 'rows with no BEGIN before them'; Got = $orphans; Expected = 0; MissingCount = 0; Missing = @(); Text = 'Some rows had no BEGIN line before them (the capture started in the middle of a send).'; Source = '' })
        }
        $unique = New-Object System.Collections.Specialized.OrderedDictionary
        foreach ($s in $sessions) {
            if ($unique.Contains($s.Fingerprint)) { $unique.Remove($s.Fingerprint) }
            $unique.Add($s.Fingerprint, $s)
        }
        $kept = New-Object System.Collections.ArrayList
        foreach ($s in $unique.Values) { [void]$kept.Add($s) }
        return @{ Sessions = @($kept.ToArray()); Rejected = @($rejected.ToArray()) }
    }

    # A recording made on the RIGHT side is shown in the LEFT frame (the field is
    # symmetric about the line y = -x): (x, y) -> (-y, -x), heading -> 270 - heading.
    # "0.0 - y" instead of "-y" so zero stays zero and never prints as -0.
    function ConvertTo-LeftFrame {
        param($S)
        if ($S.Side -ne 'R') { return $S }
        $out = Get-MirroredSession $S
        $out.Side = 'L'
        $out.WasSide = 'R'
        return $out
    }

    # The same recording reflected across the line y = -x, whatever side it is on.
    # The reflection undoes itself, so mirroring twice gives the original back.
    function Get-MirroredSession {
        param($S)
        $n = $S.X.Length
        $nx = New-Object 'double[]' $n; $ny = New-Object 'double[]' $n; $nh = New-Object 'double[]' $n
        for ($i = 0; $i -lt $n; $i++) {
            $nx[$i] = 0.0 - $S.Y[$i]
            $ny[$i] = 0.0 - $S.X[$i]
            $nh[$i] = 270.0 - $S.H[$i]
        }
        $out = @{}
        foreach ($k in $S.Keys) { $out[$k] = $S[$k] }
        $out.X = $nx; $out.Y = $ny; $out.H = $nh
        $marks = New-Object System.Collections.ArrayList
        foreach ($m in $S.Marks) {
            $c = @{}
            foreach ($k in $m.Keys) { $c[$k] = $m[$k] }
            $c.X = 0.0 - $m.Y; $c.Y = 0.0 - $m.X; $c.H = 270.0 - $m.H
            [void]$marks.Add($c)
        }
        $events = New-Object System.Collections.ArrayList
        foreach ($e in $S.Events) {
            $c = @{}
            foreach ($k in $e.Keys) { $c[$k] = $e[$k] }
            $c.Tx = 0.0 - $e.Ty; $c.Ty = 0.0 - $e.Tx; $c.Th = 270.0 - $e.Th
            $c.X = 0.0 - $e.Y; $c.Y = 0.0 - $e.X; $c.H = 270.0 - $e.H
            [void]$events.Add($c)
        }
        $out.Marks = @($marks.ToArray())
        $out.Events = @($events.ToArray())
        return $out
    }

    # Which numbers a step's AS row can be judged on. Same rule as the desktop
    # report tool: drives and grabs and drops have a target spot, turns and grabs
    # and drops have a target heading, the opening and toggles have neither.
    function Get-StepTargets {
        param([string]$Type)
        if (($Type -eq 'drive') -or ($Type -eq 'grab_stack') -or ($Type -eq 'grab_pin') -or ($Type -eq 'drop')) {
            return @{ Pos = $true; Head = ($Type -ne 'drive') }
        }
        if ($Type -eq 'turn') { return @{ Pos = $false; Head = $true } }
        return @{ Pos = $false; Head = $false }
    }

    # Under 1 in is good, under 3 in is close, anything more is a miss.
    function Get-MissBand {
        param($Miss)
        if ($null -eq $Miss) { return 'none' }
        if ($Miss -lt 1.0) { return 'good' }
        if ($Miss -lt 3.0) { return 'warn' }
        return 'bad'
    }

    # One row per AS step event: how far the robot ended from where the step aimed.
    # Miss = straight-line inches between target spot and final spot (null when the
    # step has no target spot). HMiss = heading error in degrees, 0 to 180.
    function Get-MissRows {
        param($S)
        $rows = New-Object System.Collections.ArrayList
        foreach ($e in $S.Events) {
            $want = Get-StepTargets ([string]$e.Type)
            $miss = $null
            $hmiss = $null
            if ($want.Pos) {
                $dx = $e.X - $e.Tx
                $dy = $e.Y - $e.Ty
                $miss = [math]::Sqrt($dx * $dx + $dy * $dy)
            }
            if ($want.Head) {
                $d = ($e.H - $e.Th) % 360.0
                if ($d -gt 180.0) { $d -= 360.0 } elseif ($d -le -180.0) { $d += 360.0 }
                $hmiss = [math]::Abs($d)
            }
            [void]$rows.Add(@{ Step = $e.Step; Type = [string]$e.Type; Ok = $e.Ok; Miss = $miss; HMiss = $hmiss; Band = (Get-MissBand $miss) })
        }
        return $rows.ToArray()
    }

    function Get-KindLabel {
        param([string]$Kind, [string]$Side = 'L')
        $label = $Kind
        if ($Kind -eq 'teach_open') { $label = 'Teach after open' }
        elseif ($Kind -eq 'teach_start') { $label = 'Teach from start' }
        elseif ($Kind -eq 'push') { $label = 'Push test' }
        elseif ($Kind -eq 'run') { $label = 'Run' }
        if ($Side -eq 'R') { $label += ' (R)' }
        return $label
    }

    # "2026-10-30 10:15" to "Oct 30, 10:15 AM".
    function Format-MapWhen {
        param([string]$When)
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        try { return [datetime]::ParseExact($When, 'yyyy-MM-dd HH:mm', $inv).ToString('MMM d, h:mm tt', $inv) } catch { return $When }
    }

    function Get-FileWhen {
        param($File)
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $m = [regex]::Match($File.Name, '^results-(\d{8})-(\d{6})')
        if ($m.Success) {
            try { return [datetime]::ParseExact($m.Groups[1].Value + $m.Groups[2].Value, 'yyyyMMddHHmmss', $inv).ToString('yyyy-MM-dd HH:mm', $inv) } catch { }
        }
        return $File.LastWriteTime.ToString('yyyy-MM-dd HH:mm', $inv)
    }

    # The box around everything a recording touched, or $null if it has no points.
    function Get-SessionBounds {
        param($S)
        $minX = [double]::MaxValue; $minY = [double]::MaxValue
        $maxX = [double]::MinValue; $maxY = [double]::MinValue
        $any = $false
        $n = $S.X.Length
        for ($i = 0; $i -lt $n; $i++) {
            $any = $true
            if ($S.X[$i] -lt $minX) { $minX = $S.X[$i] }
            if ($S.X[$i] -gt $maxX) { $maxX = $S.X[$i] }
            if ($S.Y[$i] -lt $minY) { $minY = $S.Y[$i] }
            if ($S.Y[$i] -gt $maxY) { $maxY = $S.Y[$i] }
        }
        $pts = New-Object System.Collections.ArrayList
        foreach ($m in $S.Marks) { [void]$pts.Add(@($m.X, $m.Y)) }
        foreach ($e in $S.Events) {
            [void]$pts.Add(@($e.X, $e.Y))
            if ((Get-StepTargets ([string]$e.Type)).Pos) { [void]$pts.Add(@($e.Tx, $e.Ty)) }
        }
        foreach ($p in $pts) {
            $any = $true
            if ($p[0] -lt $minX) { $minX = $p[0] }
            if ($p[0] -gt $maxX) { $maxX = $p[0] }
            if ($p[1] -lt $minY) { $minY = $p[1] }
            if ($p[1] -gt $maxY) { $maxY = $p[1] }
        }
        if (-not $any) { return $null }
        return @{ MinX = $minX; MaxX = $maxX; MinY = $minY; MaxY = $maxY }
    }

    # Picks how many screen pixels one inch gets, and which field point sits in
    # the middle of the drawing area. Whole field: the full wall-to-wall square.
    # Fit to path: the path's box, at least MinSpan inches across (so a short path
    # does not zoom in absurdly) plus Margin inches on every side.
    function Get-MapViewport {
        param([double]$Width, [double]$Height, [double]$Pad, [bool]$Whole, $Bounds, [double]$Wall = 70.1, [double]$MinSpan = 36.0, [double]$Margin = 12.0)
        $cx = 0.0; $cy = 0.0
        $spanW = 2.0 * $Wall; $spanH = 2.0 * $Wall
        if ((-not $Whole) -and ($null -ne $Bounds)) {
            $spanW = [math]::Max($Bounds.MaxX - $Bounds.MinX, $MinSpan) + 2.0 * $Margin
            $spanH = [math]::Max($Bounds.MaxY - $Bounds.MinY, $MinSpan) + 2.0 * $Margin
            $cx = ($Bounds.MinX + $Bounds.MaxX) / 2.0
            $cy = ($Bounds.MinY + $Bounds.MaxY) / 2.0
        }
        $scale = [math]::Min(($Width - 2.0 * $Pad) / $spanW, ($Height - 2.0 * $Pad) / $spanH)
        if ($scale -lt 0.01) { $scale = 0.01 }
        return @{ Scale = $scale; Cx = $cx; Cy = $cy }
    }

    # Reads every results-*.csv in a folder. Sessions come back in file-name order
    # (the names carry the date), already in the LEFT frame. A recording sent twice,
    # even in two files, appears once. Skip = files to leave alone (the one being
    # recorded right now). Cache (optional hashtable) remembers files that did not
    # change, so reopening the tab does not read them again.
    function Read-ScourgeResults {
        param([string]$Folder, [string[]]$Skip = @(), $Cache = $null)
        $result = @{ Status = 'ok'; Sessions = @(); Rejected = @(); Files = 0; Unreadable = 0; Error = '' }
        if ((-not $Folder) -or (-not (Test-Path -LiteralPath $Folder))) { return $result }
        $files = @()
        try {
            $files = @(Get-ChildItem -LiteralPath $Folder -Filter 'results-*.csv' -File -ErrorAction Stop | Sort-Object -Property Name)
        } catch {
            $result.Status = 'error'
            $result.Error = 'Could not read the results folder: ' + $_.Exception.Message
            return $result
        }
        $unique = New-Object System.Collections.Specialized.OrderedDictionary
        $allRejected = New-Object System.Collections.ArrayList
        foreach ($file in $files) {
            $skipThis = $false
            foreach ($s in $Skip) { if ($s -and ($s -ieq $file.FullName)) { $skipThis = $true } }
            if ($skipThis) { continue }
            $result.Files++
            if ($file.Length -gt 50MB) {
                $result.Unreadable++
                [void]$allRejected.Add(@{ Kind = '?'; Reason = 'file over 50 MB'; Got = 0; Expected = 0; MissingCount = 0; Missing = @(); Text = ($file.Name + ': skipped, the file is over 50 MB.'); Source = $file.Name })
                continue
            }
            $stamp = [string]$file.Length + '|' + [string]$file.LastWriteTimeUtc.Ticks
            $entry = $null
            if (($null -ne $Cache) -and $Cache.ContainsKey($file.FullName) -and ($Cache[$file.FullName].Stamp -eq $stamp)) { $entry = $Cache[$file.FullName] }
            if ($null -eq $entry) {
                $text = ''
                try { $text = Read-SharedText $file.FullName } catch {
                    $result.Unreadable++
                    [void]$allRejected.Add(@{ Kind = '?'; Reason = 'unreadable'; Got = 0; Expected = 0; MissingCount = 0; Missing = @(); Text = ($file.Name + ': could not be read.'); Source = $file.Name })
                    continue
                }
                $parsed = ConvertFrom-ScourgeWire $text
                $when = Get-FileWhen $file
                $mine = New-Object System.Collections.ArrayList
                $k = 0
                foreach ($s in $parsed.Sessions) {
                    $left = ConvertTo-LeftFrame $s
                    $left.Source = $file.Name
                    $left.When = $when
                    $left.Order = $file.Name + '#' + $k.ToString('000')
                    $k++
                    [void]$mine.Add($left)
                }
                foreach ($r in $parsed.Rejected) {
                    $r.Source = $file.Name
                    $r.Text = $file.Name + ': ' + $r.Text
                }
                $entry = @{ Stamp = $stamp; Sessions = @($mine.ToArray()); Rejected = @($parsed.Rejected) }
                if ($null -ne $Cache) { $Cache[$file.FullName] = $entry }
            }
            foreach ($s in $entry.Sessions) {
                if ($unique.Contains($s.Fingerprint)) { $unique.Remove($s.Fingerprint) }
                $unique.Add($s.Fingerprint, $s)
            }
            foreach ($r in $entry.Rejected) { [void]$allRejected.Add($r) }
        }
        $kept = New-Object System.Collections.ArrayList
        foreach ($s in $unique.Values) { [void]$kept.Add($s) }
        # A rejected copy is not worth a warning once the same recording arrived
        # complete in that file or a later one.
        $shown = New-Object System.Collections.ArrayList
        foreach ($r in $allRejected) {
            $replaced = $false
            foreach ($s in $kept) {
                if (($s.Kind -eq $r.Kind) -and ($s.Rows -eq $r.Expected) -and ([string]::CompareOrdinal([string]$s.Source, [string]$r.Source) -ge 0)) { $replaced = $true }
            }
            if (-not $replaced) { [void]$shown.Add($r) }
        }
        $result.Sessions = @($kept.ToArray())
        $result.Rejected = @($shown.ToArray())
        return $result
    }

    # ------------------------------------------------------------------
    # Route Map cloud data: what GET <relay>/map answers. "sim" is the predicted
    # route of one build, one entry per routine and side, all in the LEFT frame
    # (the Right entry has the same samples as the Left one). "recorded" is the programmer's hand recordings: routes (cleaned
    # waypoints) and sessions (raw samples, already in the LEFT frame). Times
    # are milliseconds. Parsed with JavaScriptSerializer because
    # ConvertFrom-Json on Windows PowerShell 5.1 refuses large documents.
    # ------------------------------------------------------------------

    # A value from a parsed JSON object, or $null. The comma keeps an array in one piece.
    function Get-JsonValue {
        param($Obj, [string]$Name)
        # ContainsKey exists on both a Hashtable and the Dictionary the serializer returns (whose Contains is hidden).
        if (($Obj -is [System.Collections.IDictionary]) -and $Obj.ContainsKey($Name)) { return ,$Obj[$Name] }
        return $null
    }

    function Get-JsonNumber {
        param($V, [double]$Default = 0.0)
        if (($null -eq $V) -or ($V -is [bool])) { return $Default }
        try { return [double]$V } catch { return $Default }
    }

    # Points with t, x, y, h as parallel arrays. Scale turns the time into seconds.
    # Points missing t, x, or y are skipped. Out-of-order times are put in order.
    function ConvertFrom-CloudSamples {
        param($List, [double]$Scale)
        $t = New-Object 'System.Collections.Generic.List[double]'
        $xs = New-Object 'System.Collections.Generic.List[double]'
        $ys = New-Object 'System.Collections.Generic.List[double]'
        $hs = New-Object 'System.Collections.Generic.List[double]'
        if ($List -is [System.Collections.IList]) {
            foreach ($p in $List) {
                if (-not ($p -is [System.Collections.IDictionary])) { continue }
                $pt = Get-JsonValue $p 't'
                $px = Get-JsonValue $p 'x'
                $py = Get-JsonValue $p 'y'
                if (($null -eq $pt) -or ($null -eq $px) -or ($null -eq $py)) { continue }
                $t.Add((Get-JsonNumber $pt) * $Scale)
                $xs.Add((Get-JsonNumber $px))
                $ys.Add((Get-JsonNumber $py))
                $hs.Add((Get-JsonNumber (Get-JsonValue $p 'h')))
            }
        }
        $tArr = $t.ToArray(); $xArr = $xs.ToArray(); $yArr = $ys.ToArray(); $hArr = $hs.ToArray()
        $n = $tArr.Length
        $inOrder = $true
        for ($i = 1; $i -lt $n; $i++) { if ($tArr[$i] -lt $tArr[$i - 1]) { $inOrder = $false; break } }
        if (-not $inOrder) {
            $keys = [double[]]$tArr.Clone()
            $idx = New-Object 'int[]' $n
            for ($i = 0; $i -lt $n; $i++) { $idx[$i] = $i }
            [Array]::Sort([Array]$keys, [Array]$idx)
            $nx = New-Object 'double[]' $n; $ny = New-Object 'double[]' $n; $nh = New-Object 'double[]' $n
            for ($i = 0; $i -lt $n; $i++) { $nx[$i] = $xArr[$idx[$i]]; $ny[$i] = $yArr[$idx[$i]]; $nh[$i] = $hArr[$idx[$i]] }
            $tArr = $keys; $xArr = $nx; $yArr = $ny; $hArr = $nh
        }
        return @{ T = $tArr; X = $xArr; Y = $yArr; H = $hArr }
    }

    # Seconds per time unit: the file says "s" or "ms", otherwise a session whose
    # times reach 1000 or more is taken to be milliseconds.
    function Get-CloudTimeScale {
        param($Sess, [string]$Unit)
        if ($Unit -eq 's') { return 1.0 }
        if ($Unit -eq 'ms') { return 0.001 }
        $mx = 0.0
        foreach ($k in @('samples', 'marks', 'events')) {
            $l = Get-JsonValue $Sess $k
            if ($l -is [System.Collections.IList]) {
                foreach ($o in $l) {
                    $tv = Get-JsonValue $o 't'
                    if ($null -ne $tv) { $a = [math]::Abs((Get-JsonNumber $tv)); if ($a -gt $mx) { $mx = $a } }
                }
            }
        }
        if ($mx -ge 1000.0) { return 0.001 }
        return 1.0
    }

    # One recorded session in the same shape Read-ScourgeResults gives (LEFT frame),
    # marked Source = 'cloud'. WasSide is the side it was recorded on.
    function ConvertFrom-CloudSession {
        param($Sess, [string]$Unit, [string]$Id)
        $scale = Get-CloudTimeScale $Sess $Unit
        $pts = ConvertFrom-CloudSamples (Get-JsonValue $Sess 'samples') $scale
        $marks = New-Object System.Collections.ArrayList
        $ml = Get-JsonValue $Sess 'marks'
        if ($ml -is [System.Collections.IList]) {
            foreach ($m in $ml) {
                if (-not ($m -is [System.Collections.IDictionary])) { continue }
                $mt = Get-JsonValue $m 't'
                if ($null -eq $mt) { continue }
                [void]$marks.Add(@{
                    T = (Get-JsonNumber $mt) * $scale; Type = [string](Get-JsonValue $m 'type')
                    X = (Get-JsonNumber (Get-JsonValue $m 'x')); Y = (Get-JsonNumber (Get-JsonValue $m 'y')); H = (Get-JsonNumber (Get-JsonValue $m 'h'))
                    Lift = [int](Get-JsonNumber (Get-JsonValue $m 'lift')); Tilt = 0; Claw = 0
                })
            }
        }
        $events = New-Object System.Collections.ArrayList
        $el = Get-JsonValue $Sess 'events'
        if ($el -is [System.Collections.IList]) {
            foreach ($e in $el) {
                if (-not ($e -is [System.Collections.IDictionary])) { continue }
                $et = Get-JsonValue $e 't'
                if ($null -eq $et) { continue }
                $step = -1
                $sv = Get-JsonValue $e 'step'
                if ($null -ne $sv) { $step = [int](Get-JsonNumber $sv (-1.0)) }
                # ok may be true/false or 1/0; a missing value counts as fine.
                $ok = 1
                $ov = Get-JsonValue $e 'ok'
                if (($null -ne $ov) -and ((Get-JsonNumber $ov 1.0) -eq 0.0) -and (-not ($ov -is [bool]))) { $ok = 0 }
                if (($ov -is [bool]) -and (-not $ov)) { $ok = 0 }
                [void]$events.Add(@{
                    T = (Get-JsonNumber $et) * $scale; Step = $step; Type = [string](Get-JsonValue $e 'type')
                    Tx = (Get-JsonNumber (Get-JsonValue $e 'tx')); Ty = (Get-JsonNumber (Get-JsonValue $e 'ty')); Th = (Get-JsonNumber (Get-JsonValue $e 'th'))
                    X = (Get-JsonNumber (Get-JsonValue $e 'x')); Y = (Get-JsonNumber (Get-JsonValue $e 'y')); H = (Get-JsonNumber (Get-JsonValue $e 'h'))
                    Ok = $ok
                })
            }
        }
        $markArr = @($marks.ToArray())
        $eventArr = @($events.ToArray())
        $sorted = $true
        for ($i = 1; $i -lt $markArr.Count; $i++) { if ($markArr[$i].T -lt $markArr[$i - 1].T) { $sorted = $false } }
        if (-not $sorted) { $markArr = @($markArr | Sort-Object -Property T) }
        $sorted = $true
        for ($i = 1; $i -lt $eventArr.Count; $i++) { if ($eventArr[$i].T -lt $eventArr[$i - 1].T) { $sorted = $false } }
        if (-not $sorted) { $eventArr = @($eventArr | Sort-Object -Property T) }
        $side = 'L'
        if ([string](Get-JsonValue $Sess 'side') -ceq 'R') { $side = 'R' }
        $slot = ''
        $slotV = Get-JsonValue $Sess 'for_slot'
        if ($null -ne $slotV) { $slot = ([string]$slotV).Trim() }
        return @{
            Kind = [string](Get-JsonValue $Sess 'kind'); Side = 'L'; WasSide = $side
            Rows = ($pts.T.Length + $markArr.Count + $eventArr.Count); Build = [string](Get-JsonValue $Sess 'build')
            Fingerprint = ('cloud|' + $Id + '|' + $side)
            T = $pts.T; X = $pts.X; Y = $pts.Y; H = $pts.H
            Marks = $markArr; Events = $eventArr
            Source = 'cloud'; When = [string](Get-JsonValue $Sess 'when'); Order = ('cloud#' + $Id); ForSlot = $slot
        }
    }

    # Turns the text of a GET /map answer into plain data.
    # Returns @{ Status = 'ok'; Sim; SimIsLatest; Recorded; RecordedUpdated; Note } or
    # @{ Status = 'error'; Error }. Sim and Recorded are $null when the service had none.
    #   Sim      = @{ Tag; Build; Routes = @( @{ Key; Side; Field ('override', 'skills' or 'pinnacle'); Name; Id; Label; Builtin; TotalMs; T; X; Y; H; Marks; Events } ) }
    #              Key is the route slot ('A', 'oskills', 'backup'), 'AWP' for the match routine, or 'skills' for the
    #              Skills route of older data. Every route on the Skills field is one fixed start, Left frame only.
    #   Recorded = @{ Routes = @( @{ Slot; HasStart; StartX; StartY; Wp = @( @{ X; Y; H; Step } ) } ); Sessions }
    function ConvertFrom-CloudMap {
        param([string]$Text)
        $root = $null
        try {
            Add-Type -AssemblyName System.Web.Extensions
            $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
            $ser.MaxJsonLength = [int]::MaxValue
            $ser.RecursionLimit = 200
            $root = $ser.DeserializeObject($Text)
        } catch { return @{ Status = 'error'; Error = 'The route data was not valid JSON.' } }
        if (-not ($root -is [System.Collections.IDictionary])) { return @{ Status = 'error'; Error = 'The route data was not an object.' } }
        $okV = Get-JsonValue $root 'ok'
        if (($okV -isnot [bool]) -or (-not $okV)) { return @{ Status = 'error'; Error = 'The service did not return route data.' } }
        try {
            $simOut = $null
            $sim = Get-JsonValue $root 'sim'
            if ($sim -is [System.Collections.IDictionary]) {
                $routes = New-Object System.Collections.ArrayList
                $rl = Get-JsonValue $sim 'routes'
                if ($rl -is [System.Collections.IList]) {
                    foreach ($r in $rl) {
                        if (-not ($r -is [System.Collections.IDictionary])) { continue }
                        $side = [string](Get-JsonValue $r 'side')
                        $key = 'AWP'
                        $hasSlot = $false
                        $slotV = Get-JsonValue $r 'slot'
                        if (($null -ne $slotV) -and ([string]$slotV).Trim()) { $key = ([string]$slotV).Trim(); $hasSlot = $true }
                        # A Skills route runs once from a fixed start in field coordinates, so it is always the Left frame.
                        # Each route on the Skills field keeps its own slot as its key (OSkills, Skills 5+5 and any later
                        # one get their own entry). Older data marks the one Skills route only by the id or slot 'skills',
                        # and a Skills-field route with no slot is that one too.
                        $fieldTag = [string](Get-JsonValue $r 'field')
                        if (([string](Get-JsonValue $r 'id') -ieq 'skills') -or (($fieldTag -ceq 'skills') -and (-not $hasSlot))) { if ($fieldTag -cne 'pinnacle') { $key = 'skills' } }
                        if ($key -ieq 'skills') { $key = 'skills'; $side = 'L' }
                        # A Pinnacle route is in true field coordinates, so it is never mirrored.
                        $fieldName = 'override'
                        if ($fieldTag -ceq 'pinnacle') { $fieldName = 'pinnacle' } elseif (($fieldTag -ceq 'skills') -or ($key -ceq 'skills')) { $fieldName = 'skills'; $side = 'L' }
                        if (($side -cne 'L') -and ($side -cne 'R')) { continue }
                        # label is the routine's name on the controller, which recorded runs carry, so a run finds its
                        # route by it. builtin marks a routine like BACKUP that runs on the match field under its own
                        # slot: it has both sides like AWP, and it is not a taught route.
                        $labelText = ''
                        $labelV = Get-JsonValue $r 'label'
                        if ($null -ne $labelV) { $labelText = ([string]$labelV).Trim() }
                        $builtinV = Get-JsonValue $r 'builtin'
                        $pts = ConvertFrom-CloudSamples (Get-JsonValue $r 'samples') 0.001
                        [void]$routes.Add(@{
                            Key = $key; Side = $side; Field = $fieldName; Name = [string](Get-JsonValue $r 'name'); Id = [string](Get-JsonValue $r 'id'); TotalMs = (Get-JsonNumber (Get-JsonValue $r 'total_ms'))
                            Label = $labelText; Builtin = (($builtinV -is [bool]) -and $builtinV)
                            T = $pts.T; X = $pts.X; Y = $pts.Y; H = $pts.H; Marks = @(); Events = @()
                        })
                    }
                }
                $simOut = @{
                    Tag = [string](Get-JsonValue $sim 'tag'); Build = [int](Get-JsonNumber (Get-JsonValue $sim 'build'))
                    Routes = @($routes.ToArray())
                }
            }
            $recOut = $null
            $rec = Get-JsonValue $root 'recorded'
            if ($rec -is [System.Collections.IDictionary]) {
                $unit = [string](Get-JsonValue $rec 'time_unit')
                $routes = New-Object System.Collections.ArrayList
                $rl = Get-JsonValue $rec 'routes'
                if ($rl -is [System.Collections.IList]) {
                    foreach ($r in $rl) {
                        if (-not ($r -is [System.Collections.IDictionary])) { continue }
                        $slot = ''
                        $slotV = Get-JsonValue $r 'slot'
                        if ($null -ne $slotV) { $slot = ([string]$slotV).Trim() }
                        if (-not $slot) { continue }
                        $wps = New-Object System.Collections.ArrayList
                        $wl = Get-JsonValue $r 'waypoints'
                        if ($wl -is [System.Collections.IList]) {
                            foreach ($w in $wl) {
                                $wx = Get-JsonValue $w 'x'
                                $wy = Get-JsonValue $w 'y'
                                if (($null -eq $wx) -or ($null -eq $wy)) { continue }
                                [void]$wps.Add(@{ X = (Get-JsonNumber $wx); Y = (Get-JsonNumber $wy); H = (Get-JsonNumber (Get-JsonValue $w 'heading')); Step = [int](Get-JsonNumber (Get-JsonValue $w 'step') (-1.0)) })
                            }
                        }
                        $hasStart = $false; $sx = 0.0; $sy = 0.0
                        $st = Get-JsonValue $r 'start'
                        if (($st -is [System.Collections.IDictionary]) -and ([string](Get-JsonValue $st 'kind') -eq 'pose') -and ($null -ne (Get-JsonValue $st 'x')) -and ($null -ne (Get-JsonValue $st 'y'))) {
                            $hasStart = $true; $sx = Get-JsonNumber (Get-JsonValue $st 'x'); $sy = Get-JsonNumber (Get-JsonValue $st 'y')
                        }
                        [void]$routes.Add(@{ Slot = $slot; HasStart = $hasStart; StartX = $sx; StartY = $sy; Wp = @($wps.ToArray()) })
                    }
                }
                $sessions = New-Object System.Collections.ArrayList
                $sl = Get-JsonValue $rec 'sessions'
                if ($sl -is [System.Collections.IList]) {
                    $seen = @{}
                    $k = 0
                    foreach ($sess in $sl) {
                        $k++
                        if (-not ($sess -is [System.Collections.IDictionary])) { continue }
                        $id = [string](Get-JsonValue $sess 'id')
                        if (-not $id) { $id = 'session-' + $k }
                        if ($seen.ContainsKey($id)) { $seen[$id] = $seen[$id] + 1; $id = $id + '-' + $seen[$id] } else { $seen[$id] = 1 }
                        [void]$sessions.Add((ConvertFrom-CloudSession $sess $unit $id))
                    }
                }
                $recOut = @{ Routes = @($routes.ToArray()); Sessions = @($sessions.ToArray()) }
            }
            $note = ''
            if ($rec -is [System.Collections.IDictionary]) { $note = [string](Get-JsonValue $rec 'note') }
            $latest = $false
            $latestV = Get-JsonValue $root 'sim_is_latest'
            if (($latestV -is [bool]) -and $latestV) { $latest = $true }
            return @{
                Status = 'ok'; Sim = $simOut; SimIsLatest = $latest; Recorded = $recOut
                RecordedUpdated = [string](Get-JsonValue $root 'recorded_updated'); Note = $note
            }
        } catch {
            return @{ Status = 'error'; Error = ('The route data had an unexpected shape: ' + $_.Exception.Message) }
        }
    }

    # Cache file: the answer exactly as received, written whole and then moved into place.
    function Write-CloudCache {
        param([string]$Path, [string]$Text)
        $dir = Split-Path $Path -Parent
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        $tmp = $Path + '.tmp'
        [System.IO.File]::WriteAllText($tmp, $Text, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    }

    function Read-CloudCache {
        param([string]$Path)
        if ((-not $Path) -or (-not (Test-Path -LiteralPath $Path))) { return @{ Status = 'none' } }
        $text = ''
        try { $text = Read-SharedText $Path } catch { return @{ Status = 'none' } }
        $parsed = ConvertFrom-CloudMap $text
        if ($parsed.Status -ne 'ok') { return @{ Status = 'none' } }
        return @{ Status = 'ok'; Data = $parsed; Fetched = (Get-Item -LiteralPath $Path).LastWriteTimeUtc.ToString('o') }
    }

    # Asks the relay for the map. The session token goes only in the X-Scourge-Session header of
    # this one request, is never logged, and redirects are not followed so it can
    # never be sent anywhere else. Status: ok, unauthorized (HTTP 401), offline (no
    # answer at all), or error.
    function Get-CloudMap {
        param([string]$MapUrl, [string]$Build, [string]$Code, [string]$CachePath)
        # Only https, except this computer's own loopback address (used by -SelfTest).
        if (($MapUrl -notlike 'https://*') -and ($MapUrl -notlike 'http://127.0.0.1:*')) { return @{ Status = 'error'; Error = 'The route service address is not secure, so it was not used.' } }
        $url = $MapUrl
        if ($Build) { $url += '?build=' + [uri]::EscapeDataString($Build) }
        $text = ''
        try {
            $req = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create($url)
            $req.Method = 'GET'
            $req.Timeout = 20000
            $req.ReadWriteTimeout = 30000
            $req.AllowAutoRedirect = $false
            $req.UserAgent = 'ScourgeUploader'
            $req.Accept = 'application/json'
            $req.Headers.Add('X-Scourge-Session', $Code)
            $resp = $req.GetResponse()
            try {
                if ([int]$resp.StatusCode -ne 200) { return @{ Status = 'error'; Error = ('The route service answered with HTTP ' + [int]$resp.StatusCode + '.') } }
                if ($resp.ContentLength -gt 20MB) { return @{ Status = 'error'; Error = 'The route data is over 20 MB, so it was not read.' } }
                $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
                try { $text = $sr.ReadToEnd() } finally { $sr.Dispose() }
            } finally { $resp.Close() }
        } catch [System.Net.WebException] {
            $er = $_.Exception.Response
            if ($null -eq $er) { return @{ Status = 'offline'; Error = $_.Exception.Message } }
            $status = 0
            try { $status = [int]$er.StatusCode } catch { }
            try { $er.Close() } catch { }
            if ($status -eq 401) { return @{ Status = 'unauthorized'; Error = '' } }
            if ($status -eq 429) { return @{ Status = 'error'; Error = (Get-RelayBusyText) } }
            return @{ Status = 'error'; Error = ('The route service answered with HTTP ' + $status + '.') }
        } catch {
            return @{ Status = 'error'; Error = $_.Exception.Message }
        }
        $parsed = ConvertFrom-CloudMap $text
        if ($parsed.Status -ne 'ok') { return $parsed }
        $cacheError = ''
        try { Write-CloudCache -Path $CachePath -Text $text } catch { $cacheError = $_.Exception.Message }
        return @{ Status = 'ok'; Data = $parsed; Fetched = [DateTime]::UtcNow.ToString('o'); CacheError = $cacheError }
    }

    # ------------------------------------------------------------------
    # Proposed auto plans: someone draws lines on the Route Map, says what the
    # robot does along them, and sends that to <relay>/plans, which files it as
    # an issue for the programmer. A plan never changes a route or robot code.
    # Same rules, wording, and JSON as the web map (web/map.html: strokeToLine,
    # addPlanLine, snapToLines, buildPlan, validatePlan), so the relay takes
    # either. Points are true field inches, whichever side is showing.
    #   line   = @{ X = double[]; Y = double[] }
    #   action = @{ Type; Line (counts from 1); Along (inches from the line's start); AtX; AtY; Detail }
    # ------------------------------------------------------------------

    # The shared contract's limits (ROUTE_SYNC_SPEC.md). The relay checks them again.
    function Get-PlanLimits {
        return @{ Name = 80; Note = 2000; Lines = 50; PerLine = 500; Total = 3000; Coord = 100.0; MinLen = 1.0; Tol = 1.0; Actions = 200; Detail = 120 }
    }

    # What the robot can do along a line, in the spec's order. Glyph is the letter on the map.
    function Get-PlanActionTypes {
        return @(
            @{ Type = 'score'; Label = 'Score on Goal'; Group = 'Score and grab'; Glyph = 'S' },
            @{ Type = 'grab_stack'; Label = 'Grab stack'; Group = 'Score and grab'; Glyph = 'G' },
            @{ Type = 'grab_pin'; Label = 'Grab Pin'; Group = 'Score and grab'; Glyph = 'G' },
            @{ Type = 'grab_wall'; Label = 'Grab from wall'; Group = 'Score and grab'; Glyph = 'G' },
            @{ Type = 'grab_loader'; Label = 'Grab from Loader'; Group = 'Score and grab'; Glyph = 'G' },
            @{ Type = 'toggle'; Label = 'Turn Toggle'; Group = 'Toggle and roller'; Glyph = 'T' },
            @{ Type = 'roller_on'; Label = 'Roller on'; Group = 'Toggle and roller'; Glyph = 'R' },
            @{ Type = 'roller_reverse'; Label = 'Roller reverse'; Group = 'Toggle and roller'; Glyph = 'R' },
            @{ Type = 'roller_off'; Label = 'Roller off'; Group = 'Toggle and roller'; Glyph = 'R' },
            @{ Type = 'lift_floor'; Label = 'Lift to floor'; Group = 'Lift'; Glyph = 'L' },
            @{ Type = 'lift_alliance'; Label = 'Lift to Alliance Goal'; Group = 'Lift'; Glyph = 'L' },
            @{ Type = 'lift_neutral'; Label = 'Lift to Neutral Goal'; Group = 'Lift'; Glyph = 'L' },
            @{ Type = 'lift_cup_pin'; Label = 'Lift to Cup and Pin'; Group = 'Lift'; Glyph = 'L' },
            @{ Type = 'claw_open'; Label = 'Open claw'; Group = 'Claw'; Glyph = 'C' },
            @{ Type = 'claw_close'; Label = 'Close claw'; Group = 'Claw'; Glyph = 'C' },
            @{ Type = 'drive_backward'; Label = 'Back up along this line'; Group = 'Drive'; Glyph = 'D' },
            @{ Type = 'wait'; Label = 'Pause'; Group = 'Drive'; Glyph = 'P' }
        )
    }

    function Get-PlanActionType {
        param([string]$Type)
        foreach ($t in (Get-PlanActionTypes)) { if ($t.Type -ceq $Type) { return $t } }
        return $null
    }

    # Two decimal places the way the page rounds (JavaScript Math.round: halves go up,
    # not to even). Adding 0.0 turns a -0 into 0.
    function Get-PlanRound {
        param([double]$V)
        return ([math]::Floor($V * 100.0 + 0.5) / 100.0) + 0.0
    }

    function Get-PlanLineLength {
        param($L)
        $d = 0.0
        for ($i = 1; $i -lt $L.X.Length; $i++) {
            $dx = $L.X[$i] - $L.X[$i - 1]; $dy = $L.Y[$i] - $L.Y[$i - 1]
            $d += [math]::Sqrt($dx * $dx + $dy * $dy)
        }
        return $d
    }

    # Ramer-Douglas-Peucker: keep the points that bend the line by more than Tol
    # inches, drop the rest. Uses its own stack, so a long scribble is no problem.
    function Get-PlanSimplified {
        param([double[]]$Xs, [double[]]$Ys, [double]$Tol)
        $n = $Xs.Length
        if ($n -lt 3) { return @{ X = [double[]]$Xs.Clone(); Y = [double[]]$Ys.Clone() } }
        $keep = New-Object 'bool[]' $n
        $keep[0] = $true
        $keep[$n - 1] = $true
        $stack = New-Object 'System.Collections.Generic.Stack[int[]]'
        $stack.Push([int[]]@(0, ($n - 1)))
        while ($stack.Count -gt 0) {
            $ab = $stack.Pop()
            $a = $ab[0]; $b = $ab[1]
            $ax = $Xs[$a]; $ay = $Ys[$a]
            $dx = $Xs[$b] - $ax; $dy = $Ys[$b] - $ay
            $l2 = $dx * $dx + $dy * $dy
            $far = -1
            $fd = $Tol
            for ($i = $a + 1; $i -lt $b; $i++) {
                $u = 0.0
                if ($l2 -ne 0) { $u = (($Xs[$i] - $ax) * $dx + ($Ys[$i] - $ay) * $dy) / $l2 }
                if ($u -lt 0) { $u = 0.0 } elseif ($u -gt 1) { $u = 1.0 }
                $ex = $Xs[$i] - ($ax + $u * $dx); $ey = $Ys[$i] - ($ay + $u * $dy)
                $d = [math]::Sqrt($ex * $ex + $ey * $ey)
                if ($d -gt $fd) { $fd = $d; $far = $i }
            }
            if ($far -ge 0) {
                $keep[$far] = $true
                $stack.Push([int[]]@($a, $far))
                $stack.Push([int[]]@($far, $b))
            }
        }
        $ox = New-Object 'System.Collections.Generic.List[double]'
        $oy = New-Object 'System.Collections.Generic.List[double]'
        for ($i = 0; $i -lt $n; $i++) { if ($keep[$i]) { $ox.Add($Xs[$i]); $oy.Add($Ys[$i]) } }
        return @{ X = $ox.ToArray(); Y = $oy.ToArray() }
    }

    # A drawn stroke becomes a plan line: simplified at 1 in and rounded to 2
    # places. $null when it is under 1 in long, so nothing is added.
    function ConvertTo-PlanLine {
        param([double[]]$Xs, [double[]]$Ys)
        if ($Xs.Length -lt 2) { return $null }
        $lim = Get-PlanLimits
        $s = Get-PlanSimplified $Xs $Ys $lim.Tol
        $n = $s.X.Length
        $x = New-Object 'double[]' $n
        $y = New-Object 'double[]' $n
        for ($i = 0; $i -lt $n; $i++) { $x[$i] = Get-PlanRound $s.X[$i]; $y[$i] = Get-PlanRound $s.Y[$i] }
        $line = @{ X = $x; Y = $y }
        if (($n -lt 2) -or ((Get-PlanLineLength $line) -lt $lim.MinLen)) { return $null }
        return $line
    }

    # One more line, or the plain sentence for the limit that stops it. The lines
    # are never changed when it says no. Returns @{ Lines; Error }.
    function Add-PlanLine {
        param($Lines, $Line)
        $lim = Get-PlanLimits
        $all = @()
        if ($null -ne $Lines) { $all = @($Lines) }
        $total = 0
        foreach ($l in $all) { $total += $l.X.Length }
        if ($all.Count -ge $lim.Lines) { return @{ Lines = $all; Error = ('A plan holds up to ' + $lim.Lines + ' lines. Undo or clear a line to draw another.') } }
        if ($Line.X.Length -gt $lim.PerLine) { return @{ Lines = $all; Error = ('That line has too many bends to keep (over ' + $lim.PerLine + ' points). Draw it with fewer turns.') } }
        if (($total + $Line.X.Length) -gt $lim.Total) { return @{ Lines = $all; Error = ('This plan has reached its limit of ' + $lim.Total + ' points. Undo or clear a line to draw more.') } }
        return @{ Lines = @($all + @($Line)); Error = '' }
    }

    # The spot on a plan line nearest to a click, or $null when no line is within
    # Reach inches. Within 3 in of a line's end, measured along the line, it snaps
    # to that exact end. The nearest line wins; on a tie the earlier one does.
    # Returns @{ Line (from 1); Along; AtX; AtY; AtEnd }.
    function Find-PlanSnap {
        param($Lines, [double]$X, [double]$Y, [double]$Reach)
        $all = @()
        if ($null -ne $Lines) { $all = @($Lines) }
        $best = $null
        for ($li = 0; $li -lt $all.Count; $li++) {
            $l = $all[$li]
            $run = 0.0
            for ($i = 1; $i -lt $l.X.Length; $i++) {
                $ax = $l.X[$i - 1]; $ay = $l.Y[$i - 1]
                $dx = $l.X[$i] - $ax; $dy = $l.Y[$i] - $ay
                $l2 = $dx * $dx + $dy * $dy
                $len = [math]::Sqrt($l2)
                $u = 0.0
                if ($l2 -ne 0) { $u = [math]::Max(0.0, [math]::Min(1.0, ((($X - $ax) * $dx + ($Y - $ay) * $dy) / $l2))) }
                $px = $ax + $u * $dx; $py = $ay + $u * $dy
                $d = [math]::Sqrt(($X - $px) * ($X - $px) + ($Y - $py) * ($Y - $py))
                if (($null -eq $best) -or ($d -lt ($best.D - 1e-9))) { $best = @{ D = $d; Li = $li; Px = $px; Py = $py; Along = ($run + $u * $len) } }
                $run += $len
            }
        }
        if (($null -eq $best) -or (-not ($best.D -le $Reach))) { return $null }
        $l = $all[$best.Li]
        $n = $l.X.Length
        $total = Get-PlanLineLength $l
        $toStart = $best.Along
        $toEnd = $total - $best.Along
        if (($toEnd -le 3.0) -and ($toEnd -lt $toStart)) {
            return @{ Line = [int]($best.Li + 1); Along = (Get-PlanRound $total); AtX = (Get-PlanRound $l.X[$n - 1]); AtY = (Get-PlanRound $l.Y[$n - 1]); AtEnd = $true }
        }
        if ($toStart -le 3.0) { return @{ Line = [int]($best.Li + 1); Along = 0.0; AtX = (Get-PlanRound $l.X[0]); AtY = (Get-PlanRound $l.Y[0]); AtEnd = $false } }
        return @{ Line = [int]($best.Li + 1); Along = (Get-PlanRound $best.Along); AtX = (Get-PlanRound $best.Px); AtY = (Get-PlanRound $best.Py); AtEnd = $false }
    }

    # Route order: by line, then inches along, then the order they were placed.
    function Sort-PlanActions {
        param($Actions)
        $all = @()
        if ($null -ne $Actions) { $all = @($Actions) }
        $keyed = New-Object System.Collections.ArrayList
        for ($i = 0; $i -lt $all.Count; $i++) {
            [void]$keyed.Add([pscustomobject]@{ A = $all[$i]; L = [int]$all[$i].Line; D = [double]$all[$i].Along; I = $i })
        }
        return @(@($keyed.ToArray() | Sort-Object -Property L, D, I) | ForEach-Object { $_.A })
    }

    # Where an action sits, in words: "Line 2, at the end", "Line 2, 14 in along".
    function Get-PlanActionPlace {
        param($Action, $Lines)
        $all = @()
        if ($null -ne $Lines) { $all = @($Lines) }
        $n = [int]$Action.Line
        $total = 0.0
        if (($n -ge 1) -and ($n -le $all.Count)) { $total = Get-PlanLineLength $all[$n - 1] }
        $a = [double]$Action.Along
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        if ($a -ge ($total - 0.005)) { $where = 'at the end' }
        elseif ($a -le 0.005) { $where = 'at the start' }
        else {
            $f = '0'
            if ($a -lt 10) { $f = '0.0' }
            $where = $a.ToString($f, $inv) + ' in along'
        }
        return ('Line ' + $n + ', ' + $where)
    }

    # The plan body the relay takes (schema 1), as ordered dictionaries so the JSON
    # keeps the page's key order. Build is the shown prediction's tag, or empty for
    # none. actions is left out when there are none, field unless it is 'pinnacle'.
    function New-PlanBody {
        param([string]$Name, [string]$Note, [string]$Side, [string]$Build, $Lines, $Actions, [string]$Field = '')
        $body = [ordered]@{}
        $body['schema'] = 1
        $body['kind'] = 'proposed-auto-plan'
        $body['name'] = $Name.Trim()
        if ($Side -ceq 'R') { $body['side'] = 'R' } else { $body['side'] = 'L' }
        $body['note'] = $Note.Trim()
        if ($Build) {
            if ($Build.Length -gt 100) { $Build = $Build.Substring(0, 100) }
            $body['build'] = $Build
        } else { $body['build'] = $null }
        $lineList = New-Object System.Collections.ArrayList
        if ($null -ne $Lines) {
            foreach ($l in @($Lines)) {
                $pts = New-Object System.Collections.ArrayList
                for ($i = 0; $i -lt $l.X.Length; $i++) { [void]$pts.Add([double[]]@((Get-PlanRound $l.X[$i]), (Get-PlanRound $l.Y[$i]))) }
                [void]$lineList.Add([ordered]@{ points = $pts })
            }
        }
        $body['lines'] = $lineList
        $acts = @()
        if ($null -ne $Actions) { $acts = @($Actions) }
        if ($acts.Count -gt 0) {
            $actList = New-Object System.Collections.ArrayList
            foreach ($a in $acts) {
                [void]$actList.Add([ordered]@{
                    type = [string]$a.Type; line = [int]$a.Line; along = (Get-PlanRound ([double]$a.Along))
                    at = [double[]]@((Get-PlanRound ([double]$a.AtX)), (Get-PlanRound ([double]$a.AtY))); detail = ([string]$a.Detail).Trim()
                })
            }
            $body['actions'] = $actList
        }
        # Only a Pinnacle plan says its field, so a plan on the Override field is the same bytes as before.
        if ($Field -ceq 'pinnacle') { $body['field'] = 'pinnacle' }
        return $body
    }

    function Test-PlanNumber {
        param($V)
        if (($V -is [double]) -or ($V -is [int]) -or ($V -is [long]) -or ($V -is [decimal]) -or ($V -is [single])) {
            $d = [double]$V
            return (-not ([double]::IsNaN($d) -or [double]::IsInfinity($d)))
        }
        return $false
    }

    function Test-PlanPoint {
        param($P, [double]$Coord)
        return (($P -is [System.Collections.IList]) -and ($P.Count -eq 2) -and (Test-PlanNumber $P[0]) -and (Test-PlanNumber $P[1]) -and ([math]::Abs([double]$P[0]) -le $Coord) -and ([math]::Abs([double]$P[1]) -le $Coord))
    }

    # $null when the plan keeps every limit, else the sentence to show. Checked
    # right before sending, so a plan that breaks one never goes out.
    function Test-PlanBody {
        param($Plan)
        $lim = Get-PlanLimits
        if (($null -eq $Plan) -or (-not ($Plan -is [System.Collections.IDictionary])) -or ($Plan['schema'] -isnot [int]) -or ($Plan['schema'] -ne 1) -or ([string]$Plan['kind'] -cne 'proposed-auto-plan')) { return 'This is not a plan this app can send.' }
        $name = $Plan['name']
        if (($name -isnot [string]) -or ($name.Length -eq 0)) { return 'Give the plan a name before sending it.' }
        if ($name.Length -gt $lim.Name) { return ('The name can be up to ' + $lim.Name + ' characters.') }
        $note = $Plan['note']
        if (($note -isnot [string]) -or ($note.Length -gt $lim.Note)) { return ('The note can be up to ' + $lim.Note + ' characters.') }
        if (($Plan['side'] -cne 'L') -and ($Plan['side'] -cne 'R')) { return 'The plan needs a side.' }
        if ((@($Plan.Keys) -ccontains 'field') -and ($Plan['field'] -cne 'override') -and ($Plan['field'] -cne 'pinnacle')) { return 'The plan names a field this app does not know.' }
        if ((@($Plan.Keys) -ccontains 'field') -and ($Plan['field'] -ceq 'pinnacle') -and ($Plan['side'] -cne 'L')) { return 'A Pinnacle plan is drawn in true field coordinates, so its side is L.' }
        $build = $Plan['build']
        if (($null -ne $build) -and (($build -isnot [string]) -or ($build.Length -gt 100))) { return 'The build name is too long.' }
        $lines = $Plan['lines']
        if (($lines -isnot [System.Collections.IList]) -or ($lines.Count -eq 0)) { return 'Draw at least one line before sending.' }
        if ($lines.Count -gt $lim.Lines) { return ('A plan holds up to ' + $lim.Lines + ' lines.') }
        $total = 0
        foreach ($l in $lines) {
            $pts = $null
            if ($l -is [System.Collections.IDictionary]) { $pts = $l['points'] }
            if (($pts -isnot [System.Collections.IList]) -or ($pts.Count -lt 2) -or ($pts.Count -gt $lim.PerLine)) { return ('Each line needs 2 to ' + $lim.PerLine + ' points.') }
            $total += $pts.Count
            foreach ($p in $pts) { if (-not (Test-PlanPoint $p $lim.Coord)) { return 'A point is outside the field.' } }
        }
        if ($total -gt $lim.Total) { return ('A plan holds up to ' + $lim.Total + ' points in all.') }
        if (@($Plan.Keys) -cnotcontains 'actions') { return $null }
        $actions = $Plan['actions']
        if (($actions -isnot [System.Collections.IList]) -or ($actions.Count -gt $lim.Actions)) { return ('A plan holds up to ' + $lim.Actions + ' actions.') }
        foreach ($a in $actions) {
            if (($a -isnot [System.Collections.IDictionary]) -or ($a['type'] -isnot [string]) -or ($a['type'] -cnotmatch '^[a-z_]{1,30}\z')) { return 'An action has no usable type.' }
            $ln = $a['line']
            $pts = $null
            if ((($ln -is [int]) -or ($ln -is [long])) -and ($ln -ge 1) -and ($ln -le $lines.Count)) { $pts = $lines[[int]$ln - 1]['points'] }
            if ($null -eq $pts) { return 'An action points at a line that is not in the plan.' }
            $len = 0.0
            for ($i = 1; $i -lt $pts.Count; $i++) {
                $dx = [double]$pts[$i][0] - [double]$pts[$i - 1][0]; $dy = [double]$pts[$i][1] - [double]$pts[$i - 1][1]
                $len += [math]::Sqrt($dx * $dx + $dy * $dy)
            }
            $along = $a['along']
            if ((-not (Test-PlanNumber $along)) -or ([double]$along -lt 0) -or ([double]$along -gt ($len + 1))) { return 'An action sits off the end of its line.' }
            if (-not (Test-PlanPoint $a['at'] $lim.Coord)) { return 'An action is outside the field.' }
            if (($a['detail'] -isnot [string]) -or ($a['detail'].Length -gt $lim.Detail)) { return ('An action detail can be up to ' + $lim.Detail + ' characters.') }
        }
        return $null
    }

    # JSON text for a plan body: ordered dictionaries, lists, strings, numbers,
    # true/false and null. Anything past plain ASCII is written as \uXXXX, which
    # reads back the same, so the bytes on the wire are always plain ASCII.
    function Add-PlanJson {
        param($Sb, $V)
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        if ($null -eq $V) { [void]$Sb.Append('null'); return }
        if ($V -is [bool]) { if ($V) { [void]$Sb.Append('true') } else { [void]$Sb.Append('false') }; return }
        if ($V -is [string]) {
            [void]$Sb.Append('"')
            foreach ($ch in $V.ToCharArray()) {
                $code = [int]$ch
                if ($ch -eq '"') { [void]$Sb.Append('\"') }
                elseif ($ch -eq '\') { [void]$Sb.Append('\\') }
                elseif ($code -eq 10) { [void]$Sb.Append('\n') }
                elseif ($code -eq 13) { [void]$Sb.Append('\r') }
                elseif ($code -eq 9) { [void]$Sb.Append('\t') }
                elseif (($code -lt 32) -or ($code -gt 126)) { [void]$Sb.Append('\u' + $code.ToString('x4')) }
                else { [void]$Sb.Append($ch) }
            }
            [void]$Sb.Append('"')
            return
        }
        if (($V -is [int]) -or ($V -is [long])) { [void]$Sb.Append($V.ToString($inv)); return }
        if (($V -is [double]) -or ($V -is [single]) -or ($V -is [decimal])) {
            $d = [double]$V
            if ([double]::IsNaN($d) -or [double]::IsInfinity($d)) { [void]$Sb.Append('null') }
            elseif ($d -eq 0) { [void]$Sb.Append('0') }
            else { [void]$Sb.Append($d.ToString('R', $inv)) }
            return
        }
        if ($V -is [System.Collections.IDictionary]) {
            [void]$Sb.Append('{')
            $first = $true
            foreach ($k in $V.Keys) {
                if (-not $first) { [void]$Sb.Append(',') }
                $first = $false
                Add-PlanJson $Sb ([string]$k)
                [void]$Sb.Append(':')
                Add-PlanJson $Sb $V[$k]
            }
            [void]$Sb.Append('}')
            return
        }
        if ($V -is [System.Collections.IList]) {
            [void]$Sb.Append('[')
            for ($i = 0; $i -lt $V.Count; $i++) {
                if ($i -gt 0) { [void]$Sb.Append(',') }
                Add-PlanJson $Sb $V[$i]
            }
            [void]$Sb.Append(']')
            return
        }
        Add-PlanJson $Sb ([string]$V)
    }

    function ConvertTo-PlanJson {
        param($Plan)
        $sb = New-Object System.Text.StringBuilder
        Add-PlanJson $sb $Plan
        return $sb.ToString()
    }

    # What the relay's answer to POST /plans means. Status: sent (with Issue, the
    # issue number, 0 if the relay gave none), unauthorized (HTTP 401), or error
    # with Detail, the relay's own error text when it sent one.
    function ConvertFrom-PlanReply {
        param([int]$StatusCode, [string]$Text)
        if ($StatusCode -eq 401) { return @{ Status = 'unauthorized'; Detail = '' } }
        if ($StatusCode -eq 429) { return @{ Status = 'error'; Detail = (Get-RelayBusyText) } }
        $reply = $null
        try {
            Add-Type -AssemblyName System.Web.Extensions
            $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
            $reply = $ser.DeserializeObject($Text)
        } catch { $reply = $null }
        if (($StatusCode -lt 200) -or ($StatusCode -gt 299)) {
            $detail = ''
            $ev = Get-JsonValue $reply 'error'
            if ($ev -is [string]) { $detail = ($ev -replace '\p{Cc}', ' ').Trim() }
            if ($detail.Length -gt 120) { $detail = $detail.Substring(0, 120) }
            if (-not $detail) { $detail = 'the relay answered ' + $StatusCode }
            return @{ Status = 'error'; Detail = $detail }
        }
        $okV = Get-JsonValue $reply 'ok'
        if (($okV -isnot [bool]) -or (-not $okV)) { return @{ Status = 'error'; Detail = 'the relay gave an unexpected answer' } }
        $issue = 0
        $iv = Get-JsonValue $reply 'issue'
        if (($iv -is [int]) -or ($iv -is [long])) { $issue = [long]$iv }
        return @{ Status = 'sent'; Issue = $issue }
    }

    # Sends a plan's JSON to the relay. The session token goes only in the X-Scourge-Session
    # header of this one request, is never logged, and redirects are not followed.
    # Status: sent, unauthorized, offline (no answer at all), or error with Detail.
    function Send-ProposedPlan {
        param([string]$Url, [string]$Code, [string]$Body, [string]$Client, [int]$TimeoutMs = 30000)
        # Only https, except this computer's own loopback address (used by -SelfTest).
        if (($Url -notlike 'https://*') -and ($Url -notlike 'http://127.0.0.1:*')) { return @{ Status = 'error'; Detail = 'the relay address is not secure' } }
        if (-not $Code) { return @{ Status = 'error'; Detail = 'the team password is needed first' } }
        $status = 0
        $text = ''
        try {
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
            $req = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create($Url)
            $req.Method = 'POST'
            $req.Timeout = $TimeoutMs
            $req.ReadWriteTimeout = $TimeoutMs
            $req.AllowAutoRedirect = $false
            $req.UserAgent = 'ScourgeUploader'
            $req.Accept = 'application/json'
            $req.ContentType = 'application/json'
            $req.Headers.Add('X-Scourge-Session', $Code)
            $req.Headers.Add('X-Scourge-Client', $Client)
            $req.ContentLength = $bytes.Length
            $rs = $req.GetRequestStream()
            try { $rs.Write($bytes, 0, $bytes.Length) } finally { $rs.Close() }
            $resp = $req.GetResponse()
            try {
                $status = [int]$resp.StatusCode
                $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
                try { $text = $sr.ReadToEnd() } finally { $sr.Dispose() }
            } finally { $resp.Close() }
        } catch [System.Net.WebException] {
            $er = $_.Exception.Response
            if ($null -eq $er) { return @{ Status = 'offline'; Detail = '' } }
            try {
                $status = [int]$er.StatusCode
                $sr = New-Object System.IO.StreamReader($er.GetResponseStream(), [System.Text.Encoding]::UTF8)
                try { $text = $sr.ReadToEnd() } finally { $sr.Dispose() }
            } catch { } finally { try { $er.Close() } catch { } }
        } catch {
            return @{ Status = 'error'; Detail = 'network error' }
        }
        return (ConvertFrom-PlanReply $status $text)
    }
}

# Make the shared functions available on this (main) thread too.
. $SharedCode

# Background job bodies. Each runs on a background thread with two inputs:
# $Sync (shared log queue) and $A (a hashtable of arguments). The last value a
# body outputs is its result.
# Every upload goes through $UploadBody, so the last check of the build's robot sits here, right before
# anything is sent: $A.Robot against the notes in $A.VersionFile. A job that leaves either out is refused.
$UploadBody   = {
    $stop = Get-VersionStopText -Path ([string]$A.VersionFile) -Robot ([string]$A.Robot)
    if ($stop) { return @{ ExitCode = -1; Output = ''; TimedOut = $false; StartError = ''; Stopped = $stop } }
    Invoke-RobotUpload -ProsExe $A.ProsExe -ProjectDir $A.ProjectDir -Slot $A.Slot -Name $A.Name -TimeoutSec $A.Timeout -Sync $Sync
}
$RecordBody  = { Invoke-ProsRecording -ProsExe $A.ProsExe -WorkDir $A.WorkDir -FilePath $A.FilePath -Sync $Sync -Retry $A.Retry -ScriptPath $A.ScriptPath }
# Waits a second (the link may not have dropped yet), then asks the brain for its system version. Through a
# controller that goes over the radio, so it fails while the link is down; lsusb cannot tell.
$LinkProbeBody = { Start-Sleep -Seconds 1; Invoke-Pros -ProsExe $A.ProsExe -Arguments 'v5 status --no-analytics --no-sentry' -WorkDir $A.WorkDir -TimeoutSec $A.Timeout -Sync $Sync -Quiet }
$LsusbBody    = { Invoke-Pros -ProsExe $A.ProsExe -Arguments 'lsusb --target v5 --no-analytics --no-sentry' -WorkDir $A.WorkDir -TimeoutSec 20 -Sync $Sync -Quiet }
# The startup check also reads the full-builds list, so the drop-down can label the builds before any download.
# The answer names its robot, because another one may be picked by the time it is in.
$CheckBody    = {
    $r = $null
    if ([string]$A.Robot -ceq 'Meteor') {
        $r = Get-LatestRelease -RelayBase $A.RelayBase -Code $A.Code
        # A refused password is dealt with first; the rest of the check would be refused too.
        if ($r.Status -eq 'unauthorized') { $r.FullBuilds = @(); $r.FullStatus = 'none'; $r.Robot = [string]$A.Robot; return $r }
    }
    $f = Get-FullBuilds -RelayBase $A.RelayBase -Code $A.Code -CachePath $A.FullBuildsCache
    $facts = Get-BuildFacts -Stored @(Get-StoredBuilds $A.InstallDir) -Published $f.Published
    $r = Get-RobotRelease -RelayBase $A.RelayBase -Code $A.Code -Robot ([string]$A.Robot) -Info $r -Full $f -Facts $facts
    $r.FullBuilds = $f.Builds
    $r.FullStatus = $f.Status
    $r.Published = $f.Published
    $r.Robot = [string]$A.Robot
    $r
}
$SendBody = {
    $result = @{ Status = 'error'; Error = '' }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $json = @{ title = [string]$A.Title; body = [string]$A.Body } | ConvertTo-Json -Compress
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
        # Content-Type goes through -ContentType: PowerShell 5.1 refuses it inside -Headers.
        $headers = @{ 'X-Scourge-Client' = 'windows-uploader ' + [string]$A.Version }
        # The relay needs the team password for every send (and uses it to put a route recording on the map). Never logged.
        # (The app always has one; with none the relay answers 401.)
        if ($A.Code) { $headers['X-Scourge-Session'] = [string]$A.Code }
        # Only https, except this computer's own loopback address (used by -SelfTest). A redirect is never followed.
        if (($A.ResultsUrl -notlike 'https://*') -and ($A.ResultsUrl -notlike 'http://127.0.0.1:*')) { $result.Error = 'The relay address is not secure, so it was not used.'; return $result }
        try {
            $response = Invoke-WebRequest -Uri $A.ResultsUrl -UseBasicParsing -TimeoutSec 60 -Method Post -Body $bytes -Headers $headers -ContentType 'application/json; charset=utf-8' -MaximumRedirection 0
            $statusCode = [int]$response.StatusCode
            $responseText = [string]$response.Content
        } catch {
            $response = $_.Exception.Response
            $statusCode = 0
            if ($null -ne $response) { try { $statusCode = [int]$response.StatusCode } catch { } }
            if ($statusCode -eq 401) { $result.Status = 'unauthorized'; $result.Error = 'The team password was not accepted.'; return $result }
            if ($statusCode -eq 429) { $result.Error = 'Too many tries from this network. Wait a minute and try again.'; return $result }
            if ($statusCode -eq 0) { $result.Error = $_.Exception.Message } else { $result.Error = 'Relay returned HTTP ' + $statusCode + '.' }
            return $result
        }
        if ($statusCode -ne 201) { $result.Error = 'Relay returned HTTP ' + $statusCode + '.'; return $result }
        try { $payload = $responseText | ConvertFrom-Json } catch { $result.Error = 'Relay returned invalid JSON.'; return $result }
        if (($null -eq $payload.PSObject.Properties['ok']) -or ($payload.ok -ne $true)) { $result.Error = 'Relay response was not successful.'; return $result }
        if ($null -eq $payload.PSObject.Properties['issues']) { $result.Error = 'Relay response had no issues.'; return $result }
        $numbers = New-Object System.Collections.Generic.List[string]
        foreach ($n in @($payload.issues)) {
            if (-not (([string]$n) -match '^\d+$')) { $result.Error = 'Relay response had an invalid issue number.'; return $result }
            [void]$numbers.Add([string]$n)
        }
        if ($numbers.Count -eq 0) { $result.Error = 'Relay response had no issue numbers.'; return $result }
        $result.Status = 'success'
        $result.Issues = @($numbers.ToArray())
        # on_map says whether the service could put the recording on the map; absent on an older service.
        $result.OnMap = $null
        if (($null -ne $payload.PSObject.Properties['on_map']) -and ($payload.on_map -is [bool])) { $result.OnMap = [bool]$payload.on_map }
        return $result
    } catch { $result.Error = $_.Exception.Message; return $result }
}
# The result carries ForClick so a startup check that finishes after a click
# never acts on the click.
$UploaderCheckBody = {
    $m = $null
    try { $m = Get-RemoteUploaderManifest -RelayBase $A.RelayBase -Code $A.Code } catch { $m = @{ Status = 'error'; Error = $_.Exception.Message } }
    $m.ForClick = [bool]$A.ForClick
    $m
}
$DownloadBody = { Save-LatestRelease -RelayBase $A.RelayBase -Code $A.Code -InstallDir $A.InstallDir -AssetNames $A.AssetNames -SelectedTag $A.SelectedTag -FullBuildsCache $A.FullBuildsCache -KeptTags $A.KeptTags -KeptDamaged ([bool]$A.KeptDamaged) -FullCount $A.FullCount -Sync $Sync -Robot ([string]$A.Robot) }
$OlderListBody = { Get-ReleaseBuildList -RelayBase $A.RelayBase -Code $A.Code }
$OneBuildBody = { Save-OneBuild -RelayBase $A.RelayBase -Code $A.Code -InstallDir $A.InstallDir -AssetNames $A.AssetNames -Tag $A.Tag -Sync $Sync }
$MapBody = { Read-ScourgeResults -Folder $A.Folder -Skip $A.Skip -Cache $A.Cache }
$CloudBody = { $r = Get-CloudMap -MapUrl $A.MapUrl -Build $A.Build -Code $A.Code -CachePath $A.CachePath; $r.Build = [string]$A.Build; $r }
$CloudCacheBody = {
    # A build with no saved copy of its own may use the single copy older uploaders kept, if it is that build's.
    $r = Read-CloudCache -Path $A.Path
    if (($r.Status -ne 'ok') -and $A.LegacyPath) {
        # Only if that copy is this build's own prediction; another build's would be shown as this one's.
        $old = Read-CloudCache -Path $A.LegacyPath
        if (($old.Status -eq 'ok') -and ($null -ne $old.Data.Sim) -and ([string]$old.Data.Sim.Tag -ceq [string]$A.Build)) { $r = $old }
    }
    $r.Build = [string]$A.Build
    $r
}
$PlanSendBody = { Send-ProposedPlan -Url $A.Url -Code $A.Code -Body $A.Body -Client $A.Client }

# ---------------------------------------------------------------------------
# Small helpers used by the window and by -SelfTest
# ---------------------------------------------------------------------------
function Find-ProsExe {
    if (Test-Path $script:ProsDir) {
        $f = Get-ChildItem -Path $script:ProsDir -Filter 'pros.exe' -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $f) { return $f.FullName }
    }
    return $null
}

function Test-HaveCode {
    return (Test-Path (Join-Path $script:ProjectDir 'project.pros')) -and
           (Test-Path (Join-Path $script:BinDir 'hot.package.bin')) -and
           (Test-Path (Join-Path $script:BinDir 'cold.package.bin'))
}

# A robot's slots, in slot order: four for Meteor, two for the others.
function Get-RobotModes {
    param([string]$Robot = $script:Robot)
    if ($script:OtherModes.ContainsKey($Robot)) { return $script:OtherModes[$Robot] }
    return $script:Modes
}

# The slots for a downloaded build, in slot order: @{ Mode; Present }. A mode the build lacks stays in
# the list with Present false (shown as "Not in this build"). A slot the robot does not have is not in the
# list at all. Meteor's slot 4 comes from Resolve-SlotFour, fed the files the build folder holds (the
# folder is named for the tag).
function Get-BuildSlots {
    param([string]$Root = $script:ProjectDir, [string]$Robot = $script:Robot)
    $modes = @(Get-RobotModes $Robot)
    $held = @('cascade-hot.package.bin', 'autopath-hot.package.bin' | Where-Object { Test-Path (Get-ReleaseAssetPath -Root $Root -AssetName $_) })
    $slotFour = Resolve-SlotFour -Names $held -Tag (Split-Path $Root -Leaf)
    $rows = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt [math]::Min(3, $modes.Count); $i++) {
        $m = $modes[$i]
        # Slot 1 goes up under the build's program name when it has one (a different robot's code).
        $upName = Get-UploadName $m $Root
        if ($upName -cne [string]$m.Name) { $m = $m.Clone(); $m.Name = $upName }
        $rows.Add(@{ Mode = $m; Present = [bool](Test-Path (Get-ReleaseAssetPath -Root $Root -AssetName $m.Asset)) })
    }
    if ($modes.Count -lt 4) { return $rows.ToArray() }
    if ($null -ne $slotFour) { $rows.Add(@{ Mode = $slotFour; Present = $true }) } else { $rows.Add(@{ Mode = $script:SlotFourNew; Present = $false }) }
    return $rows.ToArray()
}

# "slot 1", "slots 1 and 2", "slots 1, 2, and 3", "slots 1, 2, 3, and 4".
function Format-SlotList {
    param([int[]]$Slots)
    $n = @($Slots | ForEach-Object { [string]$_ })
    if ($n.Count -eq 0) { return 'no slots' }
    if ($n.Count -eq 1) { return ('slot ' + $n[0]) }
    if ($n.Count -eq 2) { return ('slots ' + $n[0] + ' and ' + $n[1]) }
    return ('slots ' + (($n[0..($n.Count - 2)]) -join ', ') + ', and ' + $n[$n.Count - 1])
}

function Format-FirstUpper {
    param([string]$Text)
    if (-not $Text) { return $Text }
    return ($Text.Substring(0, 1).ToUpperInvariant() + $Text.Substring(1))
}

# What a slot is called in a sentence: its label, or its program's name for a robot with no slot labels.
function Get-ModeText {
    param($Mode)
    if ($Mode.Label) { return [string]$Mode.Label }
    return [string]$Mode.Name
}

# A slot the build has no program for keeps whatever was on it before, so the messages say so.
function Get-SkippedSlotText {
    param($Mode)
    $what = 'slot ' + $Mode.Slot + ' program'
    if ($Mode.Label) { $what = $Mode.Label + ' version' }
    return ('Slot ' + $Mode.Slot + ' skipped: this build has no ' + $what + ', so slot ' + $Mode.Slot + ' still has its old program.')
}

function Get-UploadProgressText {
    param([string]$Build, [int]$Index, [int]$Count, $Mode)
    return ('Uploading ' + $Build + ', ' + $Index + ' of ' + $Count + ': ' + $Mode.Name + ' (slot ' + $Mode.Slot + ')... Keep the cable plugged in.')
}

function Get-IdleUploadText {
    param([string]$Build, $Rows)
    $slots = @($Rows | Where-Object { $_.Present } | ForEach-Object { [int]$_.Mode.Slot })
    return ('Ready to upload ' + $Build + ' to ' + (Format-SlotList $slots) + '.')
}

# Stops at the first failure: which slots finished, which failed, which were not uploaded.
function Get-UploadFailureText {
    param([int[]]$Done, [int]$Failed, [string]$Reason, [int[]]$NotUploaded, [string[]]$Skipped)
    $r = $Reason
    if ($r.StartsWith('Upload failed. ')) { $r = $r.Substring('Upload failed. '.Length) }
    # "PROS said: <last line>" may not end in a period, and more sentences follow.
    if (-not $r.EndsWith('.')) { $r += '.' }
    $parts = New-Object System.Collections.Generic.List[string]
    if (@($Done).Count -gt 0) { $parts.Add((Format-FirstUpper (Format-SlotList $Done)) + ' done.') }
    $parts.Add('Slot ' + $Failed + ' failed: ' + $r)
    if (@($NotUploaded).Count -gt 0) { $parts.Add((Format-FirstUpper (Format-SlotList $NotUploaded)) + ' not uploaded.') }
    foreach ($t in @($Skipped)) { if ($t) { $parts.Add($t) } }
    $parts.Add('Upload again to finish.')
    return ($parts -join ' ')
}

function Get-UploadSuccessText {
    param([string]$Build, [int[]]$Done, [string[]]$Skipped, [bool]$RemovedLibraries = $false)
    $t = 'Uploaded ' + $Build + ' to ' + (Format-SlotList $Done) + '. Run them from the brain screen.'
    $sk = @($Skipped | Where-Object { $_ })
    if ($sk.Count -gt 0) { $t += ' ' + ($sk -join ' ') }
    if ($RemovedLibraries) { $t += ' PROS removed old libraries (and programs that used them) to make room.' }
    return $t
}

function Test-HaveTester {
    foreach ($n in $script:TesterAssetNames) {
        if (-not (Test-Path (Get-ReleaseAssetPath -Root $script:ProjectDir -AssetName $n))) { return $false }
    }
    return $true
}

# Reads version.json. Returns $null if there is none.
function Get-InstalledBuild {
    if (-not (Test-Path $script:VersionFile)) { return $null }
    try {
        $text = [System.IO.File]::ReadAllText($script:VersionFile, [System.Text.Encoding]::UTF8)
        return ($text | ConvertFrom-Json)
    } catch {
        return $null
    }
}

# Points the project, bin, and version.json paths at one stored build. Everything that
# uploads or reads the code goes through those three paths, so this is the whole "swap".
# -Save also remembers the pick for the next start, in the file of the robot whose list the build is in.
function Set-SelectedBuild {
    param([string]$Tag, [switch]$Save)
    # The old single-build folder is Meteor's. Another robot with nothing picked gets a folder that is never there.
    if ($Tag) { $script:ProjectDir = Get-BuildFolder -InstallDir $InstallDir -Tag $Tag }
    elseif ($script:Robot -ceq 'Meteor') { $script:ProjectDir = Join-Path $InstallDir 'project' }
    else { $script:ProjectDir = Join-Path $InstallDir 'builds\none' }
    $script:BinDir = Join-Path $script:ProjectDir 'bin'
    # With no pick the old single-build layout applies: its version.json sits beside project, not in it.
    if ($Tag -or ($script:Robot -cne 'Meteor')) { $script:VersionFile = Join-Path $script:ProjectDir 'version.json' } else { $script:VersionFile = Join-Path $InstallDir 'version.json' }
    $script:SelectedTag = $Tag
    if ($Save -and $Tag) { Save-RobotPick -Robot (Get-FolderRobot $script:ProjectDir) -Tag $Tag }
}

# The pick files, robot.json, and kept.json all sit next to selected.json, which stays Meteor's.
function Get-RobotPickPath {
    param([string]$Robot)
    if ($Robot -ceq 'Meteor') { return $script:SelectedFile }
    return (Get-SelectedPath -Folder (Split-Path $script:SelectedFile -Parent) -Robot $Robot)
}
function Get-RobotFile { return (Join-Path (Split-Path $script:SelectedFile -Parent) 'robot.json') }

function Save-RobotPick {
    param([string]$Robot, [string]$Tag)
    try { Write-SelectedTag -Path (Get-RobotPickPath $Robot) -Tag $Tag } catch { }
}

# Get-BuildFacts for the builds on this computer and the published list this run has read.
function Get-WindowFacts { return (Get-BuildFacts -Stored @(Get-StoredBuilds $InstallDir) -Published $script:Published) }

# One robot's stored builds as tags, newest first.
function Get-RobotTags {
    param([string]$Robot)
    $stored = @(Get-StoredBuilds $InstallDir)
    $facts = Get-BuildFacts -Stored $stored -Published $script:Published
    return @(Select-RobotBuilds -Builds $stored -Robot $Robot -Facts $facts | ForEach-Object { [string]$_.Tag })
}

# The build a robot opens on: its saved pick while that is stored and its own, else its newest stored one, else ''.
function Get-RobotPick {
    param([string]$Robot)
    $tags = @(Get-RobotTags $Robot)
    $want = Read-SelectedTag (Get-RobotPickPath $Robot)
    if ($want -and ($tags -ccontains $want)) { return $want }
    if ($tags.Count -gt 0) { return $tags[0] }
    return ''
}

# The build the Route Map is for. Its routes are Meteor's, so it is Meteor's picked build whatever robot is
# picked. $script:MapTag is $null while that is simply the build the window shows (see Update-BuildInfo).
function Get-MapTag {
    if ($null -eq $script:MapTag) { return [string]$script:InstalledTag }
    return [string]$script:MapTag
}

# kept.json and the saved full-builds list sit next to selected.json.
function Get-KeptPath { return (Join-Path (Split-Path $script:SelectedFile -Parent) 'kept.json') }
function Get-FullBuildsCachePath { return (Join-Path (Split-Path $script:SelectedFile -Parent) 'full-builds.json') }

# Reads kept.json into $script:Kept (tag -> name). A damaged file reads as no kept builds and is left
# alone; KeptNote says so in Details once the window is up.
function Initialize-KeptBuilds {
    $r = Read-KeptBuilds (Get-KeptPath)
    $script:Kept = $r.Kept
    $script:KeptDamaged = [bool]$r.Damaged
    $script:KeptNote = ''
    if ($r.Damaged) { $script:KeptNote = 'kept.json could not be read (' + $r.Error + '), so no builds show as kept and Get latest code removes no builds. It is left as it is until you keep or rename a build; then it is saved as kept.json.bak.' }
}

# Runs once at start. Brings a single-build install forward to builds\, reads the kept builds and the
# last saved full-builds list, and picks the saved robot's saved build (or its newest when the pointer is
# missing, damaged, or names a build that is gone or another robot's). Nothing is deleted here: old builds go only after
# Get latest code has stored a checked newest build.
function Initialize-Builds {
    try { [void](Move-LegacyProject -InstallDir $InstallDir) } catch { }
    Initialize-KeptBuilds
    $cached = Read-FullBuildsCache (Get-FullBuildsCachePath)
    $script:FullBuilds = @($cached.Builds)
    $script:FullKnown = [bool]$cached.Ok
    $root = Join-Path $InstallDir 'builds'
    if (Test-Path $root) {
        # A download that was cut off leaves a .download folder; a swap cut off leaves .old, which is the
        # build itself when its own folder is missing. A folder that is no longer a whole build (a delete
        # that hit a locked file) is a leftover too.
        foreach ($d in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
            try {
                if (($d.Name -notlike '*.download') -and ($d.Name -notlike '*.old') -and (-not (Test-BuildComplete $d.FullName))) { Remove-Item -LiteralPath $d.FullName -Recurse -Force }
                elseif ($d.Name -like '*.download') { Remove-Item -LiteralPath $d.FullName -Recurse -Force }
                elseif ($d.Name -like '*.old') {
                    $own = Join-Path $root ($d.Name.Substring(0, $d.Name.Length - 4))
                    if (Test-Path $own) { Remove-Item -LiteralPath $d.FullName -Recurse -Force } else { Move-Item -LiteralPath $d.FullName -Destination $own }
                }
            } catch { }
        }
    }
    # A staging copy is removed when its upload ends. One left by a window that was closed mid-upload goes here.
    foreach ($d in @(Get-ChildItem -LiteralPath $InstallDir -Directory -Filter 'project.mode-*' -ErrorAction SilentlyContinue)) {
        $owner = 0
        if ([int]::TryParse($d.Name.Substring('project.mode-'.Length), [ref]$owner) -and (-not (Get-Process -Id $owner -ErrorAction SilentlyContinue))) {
            try { Remove-Item -LiteralPath $d.FullName -Recurse -Force } catch { }
        }
    }
    # Before the robot picker there was one pick. If it was another robot's build, it stays that robot's pick.
    $old = Read-SelectedTag $script:SelectedFile
    foreach ($b in @(Get-StoredBuilds $InstallDir | Where-Object { $old -and ([string]$_.Tag -ceq $old) -and ([string]$_.Robot -cne 'Meteor') })) {
        $path = Get-RobotPickPath ([string]$b.Robot)
        if (-not (Read-SelectedTag $path)) { try { Write-SelectedTag -Path $path -Tag $old } catch { } }
    }
    $script:Robot = Read-RobotName (Get-RobotFile)
    Set-SelectedBuild (Get-RobotPick $script:Robot) -Save
}

# The program name a release carries in its notes: "Built from 427398c: Chronos" gives "Chronos". Scourge
# builds say "Build 313" there, so they give '' (no name), and so does anything that is not a short plain name.
# This is the one place the name is read; every label and the slot 1 brain name go through it.
function Get-ProgramName {
    param([string]$Notes)
    $subject = ([string](Split-ReleaseNotes $Notes).Subject).Trim()
    if (-not $subject) { return '' }
    if ($subject -match '^Build \d+$') { return '' }
    if ($subject -cnotmatch '^[A-Za-z0-9][A-Za-z0-9 _-]{0,19}$') { return '' }
    return $subject
}

# Slot 2's brain name, from a body line of exactly "Slot 2: <name>" in the notes ("Slot 2: BLUE Chronos").
# It counts only when the build has a slot 1 program name too (so Scourge builds never change) and the
# name passes the same plain-name check. '' when there is none.
function Get-Slot2Name {
    param([string]$Notes)
    if (-not (Get-ProgramName $Notes)) { return '' }
    $lines = @(([string]$Notes) -split "`r?`n")
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $line = $lines[$i].Trim()
        if ($line -cmatch '^Slot 2:\s*(.*)$') {
            $name = $Matches[1].Trim()
            if ($name -match '^Build \d+$') { return '' }
            if ($name -cnotmatch '^[A-Za-z0-9][A-Za-z0-9 _-]{0,19}$') { return '' }
            return $name
        }
    }
    return ''
}

# The program name of the build stored in one folder, read from its version.json. '' when there is none.
function Get-FolderProgramName {
    param([string]$Folder)
    if (-not $Folder) { return '' }
    $path = Join-Path $Folder 'version.json'
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    try {
        $v = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        return (Get-ProgramName ([string]$v.notes))
    } catch { return '' }
}

# Slot 2's name for the build stored in one folder, read from its version.json. '' when there is none.
function Get-FolderSlot2Name {
    param([string]$Folder)
    if (-not $Folder) { return '' }
    $path = Join-Path $Folder 'version.json'
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    try {
        $v = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        return (Get-Slot2Name ([string]$v.notes))
    } catch { return '' }
}

# The robot whose list the build in one folder is in, from its version.json, else from the folder's name.
function Get-FolderRobot {
    param([string]$Folder)
    $tag = Split-Path $Folder -Leaf
    try {
        $v = [System.IO.File]::ReadAllText((Join-Path $Folder 'version.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        return (Get-ListedRobot -Tag $tag -Notes ([string]$v.notes) -Title ([string]$v.name))
    } catch { return (Get-ListedRobot -Tag $tag) }
}

# The program name of a build by tag. One that is not downloaded has no notes here; its name is in the
# published list once this run has read it.
function Get-TagProgramName {
    param([string]$Tag)
    if (($Tag -notmatch '^[A-Za-z0-9._-]+$') -or ($Tag -match '^\.+$')) { return '' }
    $folder = Join-Path (Join-Path $InstallDir 'builds') $Tag
    if (Test-Path -LiteralPath (Join-Path $folder 'version.json')) { return (Get-FolderProgramName $folder) }
    return [string]$script:PublishedNames[$Tag]
}

# The brain name a slot's program goes up under. Slot 1 of a build with a program name uses it;
# slot 2 uses the notes' "Slot 2:" name when there is one. A Chronos build without that line uses slot 1's
# name with a 2 after it, so nothing on Chronos is called Scourge. Every other slot, and every build
# without a name, keeps the mode's own name.
function Get-UploadName {
    param($Mode, [string]$Folder)
    if ([int]$Mode.Slot -eq 1) {
        $p = Get-FolderProgramName $Folder
        if ($p) { return $p }
    }
    if ([int]$Mode.Slot -eq 2) {
        $p = Get-FolderSlot2Name $Folder
        if ($p) { return $p }
        $p = Get-FolderProgramName $Folder
        if ($p -and ((Get-FolderRobot $Folder) -ceq 'Chronos')) { return ($p.Substring(0, [math]::Min(18, $p.Length)).Trim() + ' 2') }
    }
    return [string]$Mode.Name
}

# "Build 313" from a CI tag, with no program name. Not a CI tag: the tag itself.
function Get-BuildNumberOnly {
    param([string]$Tag)
    $n = Get-TagNumber $Tag
    if ($n) { return 'Build ' + $n }
    return $Tag
}

# "Build 313", the short name of a build in the drop-down, or "Chronos (Build 601)" for a build that
# carries a program name. Not a CI tag: the tag itself.
function Get-BuildNumberText {
    param([string]$Tag)
    $plain = Get-BuildNumberOnly $Tag
    if ($plain -ceq $Tag) { return $plain }
    $program = Get-TagProgramName $Tag
    if ($program) { return ($program + ' (' + $plain + ')') }
    return $plain
}

# A build's name at the start of a sentence or as a title: "Build 313", or for a kept build its
# name with the number after it, "Practice auton (Build 308)".
function Get-BuildDisplayName {
    param([string]$Tag)
    $plain = Get-BuildNumberText $Tag
    if ($Tag -and $script:Kept.ContainsKey($Tag)) {
        $plain = Get-BuildNumberOnly $Tag
        if ($plain -ceq $Tag) { return ($script:Kept[$Tag] + ' (' + $Tag + ')') }
        return ($script:Kept[$Tag] + ' (' + $plain + ')')
    }
    return $plain
}

# "Nov 7, 11:36 AM" in this computer's time zone, or '' when there is no time.
function Format-BuildShortDate {
    param([string]$Text)
    if (-not $Text) { return '' }
    try {
        $styles = [System.Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal'
        return [datetime]::Parse($Text, [System.Globalization.CultureInfo]::InvariantCulture, $styles).ToLocalTime().ToString('MMM d, h:mm tt', [System.Globalization.CultureInfo]::InvariantCulture)
    } catch { return '' }
}

# The rows of the build drop-down, in order. Each is @{ Kind = 'build' | 'older'; Group; Header; Tag;
# Title; When; Label; Stored; Text }. Header is the group name painted above the first row of a group.
#   NEWEST       the newest release (once this run has asked GitHub, else the newest build here),
#                labelled "newest", plus "test build" when the full-builds list does not name it
#   FULL BUILDS  the $FullCount highest-numbered full builds, less the newest; label = its note
#   KEPT         builds kept on this computer and not listed above; label = the name given
#   ON THIS COMPUTER  any other stored build (one picked from the older list, or left by 2.7)
#   Older build...    opens the list of every published build
# Only $Robot's builds are listed ($Facts from Get-BuildFacts says whose each one is). For a robot other than
# Meteor the newest is the build Get latest code gets, and "test build" shows only when it has full builds
# listed. $Picked is the build in use: if it is stored but turned out to be another robot's, it leads the list
# as itself, so the box never shows a build that is not the one in use.
# A kept build's name leads its label in whichever group it sits. A row whose build is not here yet
# says "Not downloaded"; picking it downloads it. Plain data in, so -SelfTest checks it without a window.
function Get-PickerEntries {
    param([string]$Latest, $FullBuilds, [bool]$FullKnown, [hashtable]$Kept = @{}, $Stored, [int]$FullCount = 3,
        [string]$Robot = 'Meteor', [hashtable]$Facts = @{}, [string]$Picked = '')
    $dot = ' ' + [char]0x00B7 + ' '
    $storedBy = @{}
    foreach ($b in @($Stored)) { if ($null -ne $b) { $storedBy[[string]$b.Tag] = $b } }
    $notes = @{}
    $robotFull = @(Select-RobotBuilds -Builds $FullBuilds -Robot $Robot -Facts $Facts)
    foreach ($f in $robotFull) { $notes[[string]$f.Tag] = [string]$f.Note }
    if (($Robot -cne 'Meteor') -and ($robotFull.Count -eq 0)) { $FullKnown = $false }
    $mine = @(Select-RobotBuilds -Builds @($storedBy.Values) -Robot $Robot -Facts $Facts)
    if ($Latest -and ((Get-TagRobot $Latest $Facts) -cne $Robot)) { $Latest = '' }
    $newest = $Latest
    if (($Robot -ceq 'Meteor') -or (-not $Latest)) { $newest = Get-NewestTag -Tags @(@($Latest) + @($mine | ForEach-Object { [string]$_.Tag })) -Robot $Robot -Facts $Facts }
    $rows = New-Object System.Collections.ArrayList
    $shown = @{}
    $add = {
        param([string]$Group, [string]$Header, [string]$Tag, [string]$GroupLabel)
        $parts = New-Object System.Collections.Generic.List[string]
        if ($Kept.ContainsKey($Tag)) { $parts.Add([string]$Kept[$Tag]) }
        if ($GroupLabel) { $parts.Add($GroupLabel) }
        $label = ($parts.ToArray() -join $dot)
        $isStored = $storedBy.ContainsKey($Tag)
        $when = 'Not downloaded'
        if ($isStored) { $when = Format-BuildShortDate ([string]$storedBy[$Tag].BuiltAt) }
        $title = Get-BuildNumberText $Tag
        $text = $title
        if ($when) { $text += '   ' + $when }
        if ($label) { $text += '   ' + $label }
        $shown[$Tag] = $true
        [void]$rows.Add(@{ Kind = 'build'; Group = $Group; Header = $Header; Tag = $Tag; Title = $title; When = $when; Label = $label; Stored = $isStored; Text = $text })
    }
    if ($Picked -and $storedBy.ContainsKey($Picked) -and ((Get-TagRobot $Picked $Facts) -cne $Robot)) { & $add 'picked' '' $Picked '' }
    if ($newest) {
        $l = 'newest'
        if ($FullKnown -and (-not $notes.ContainsKey($newest))) { $l = 'newest, test build' }
        & $add 'newest' 'NEWEST' $newest $l
    }
    $h = 'FULL BUILDS'
    foreach ($f in @(Select-ShownFullBuilds -FullBuilds $robotFull -Newest $newest -Count $FullCount -Robot $Robot -Facts $Facts)) {
        $t = [string]$f.Tag
        if ($shown.ContainsKey($t)) { continue }
        $note = [string]$f.Note
        if (-not $note) { $note = 'full build' }
        & $add 'full' $h $t $note
        $h = ''
    }
    $h = 'KEPT'
    foreach ($k in @(Select-RobotBuilds -Builds @(@($Kept.Keys) | ForEach-Object { @{ Tag = [string]$_; BuiltAt = '' } }) -Robot $Robot -Facts $Facts)) {
        $t = [string]$k.Tag
        if ($shown.ContainsKey($t)) { continue }
        & $add 'kept' $h $t ''
        $h = ''
    }
    $h = 'ON THIS COMPUTER'
    foreach ($b in $mine) {
        $t = [string]$b.Tag
        if ($shown.ContainsKey($t)) { continue }
        & $add 'other' $h $t ''
        $h = ''
    }
    [void]$rows.Add(@{ Kind = 'older'; Group = 'older'; Header = ''; Tag = ''; Title = 'Older build...'; When = ''; Label = ''; Stored = $false; Text = 'Older build...' })
    return @($rows.ToArray())
}

# The CI notes look like "Built from <sha>: <commit subject>".
function Split-ReleaseNotes {
    param([string]$Notes)
    $first = ''
    if ($Notes) { $first = ($Notes -split "`n")[0].Trim() }
    if ($first -match '^Built from ([0-9a-fA-F]+):\s*(.*)$') {
        $sha = $Matches[1]
        if ($sha.Length -gt 7) { $sha = $sha.Substring(0, 7) }
        return @{ Sha = $sha; Subject = $Matches[2] }
    }
    if ($first -match '^Built from robot code commit ([0-9a-fA-F]{7,40})$') {
        $sha = $Matches[1]
        if ($sha.Length -gt 7) { $sha = $sha.Substring(0, 7) }
        return @{ Sha = $sha; Subject = '' }
    }
    return @{ Sha = ''; Subject = '' }
}

function Format-BuildDate {
    param([string]$Text)
    if (-not $Text) { return '' }
    try {
        $styles = [System.Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal'
        $d = [datetime]::Parse($Text, [System.Globalization.CultureInfo]::InvariantCulture, $styles)
        return $d.ToLocalTime().ToString('MMM d, yyyy h:mm tt')
    } catch {
        return $Text
    }
}

# ---------------------------------------------------------------------------
# Look and feel. One accent color; everything else is neutral gray.
# Sizes are in pixels at 100% scaling and follow an 8 px grid. Update-Layout
# multiplies them by the screen scale (see Px) on high-DPI screens.
# ---------------------------------------------------------------------------
$script:Colors = @{}
$script:Fonts = @{}

function Initialize-Theme {
    $c = $script:Colors
    $c.Back        = [System.Drawing.Color]::White
    $c.HeaderBack  = [System.Drawing.Color]::FromArgb(247, 248, 250)
    $c.Line        = [System.Drawing.Color]::FromArgb(228, 231, 236)
    $c.Text        = [System.Drawing.Color]::FromArgb(23, 26, 31)
    $c.Muted       = [System.Drawing.Color]::FromArgb(102, 110, 122)
    $c.Accent      = [System.Drawing.Color]::FromArgb(48, 86, 211)
    $c.AccentHover = [System.Drawing.Color]::FromArgb(38, 72, 186)
    $c.AccentDown  = [System.Drawing.Color]::FromArgb(30, 58, 156)
    $c.Disabled    = [System.Drawing.Color]::FromArgb(228, 231, 236)
    $c.SecHover    = [System.Drawing.Color]::FromArgb(242, 244, 247)
    $c.SecDown     = [System.Drawing.Color]::FromArgb(230, 233, 238)
    $c.Border      = [System.Drawing.Color]::FromArgb(200, 205, 213)
    $c.Good        = [System.Drawing.Color]::FromArgb(31, 138, 76)
    $c.Warn        = [System.Drawing.Color]::FromArgb(201, 138, 4)
    $c.Bad         = [System.Drawing.Color]::FromArgb(180, 35, 24)
    $c.Idle        = [System.Drawing.Color]::FromArgb(154, 161, 172)
    $c.LogBack     = [System.Drawing.Color]::FromArgb(247, 248, 250)
    # The row under the mouse in the build drop-down: a light wash of the accent.
    $c.PickHot     = [System.Drawing.Color]::FromArgb(236, 241, 253)
    # Route Map proposed plans, the same colors as the web map: plan lines and their actions.
    $c.Plan        = [System.Drawing.Color]::FromArgb(194, 87, 12)
    $c.Act         = [System.Drawing.Color]::FromArgb(74, 63, 181)
    # Words on the accent, and the closed build box. Only the robots' looks give these colors of their own.
    $c.OnAccent    = [System.Drawing.Color]::White
    $c.PickBack    = $c.Back
    # What a look is swapped back to, and the Route Map drawing's own copy (Set-Look).
    $script:PlainColors = $c.Clone()
    $script:MapColors = $c.Clone()

    $f = $script:Fonts
    $f.Base    = New-Object System.Drawing.Font('Segoe UI', 9)
    $f.Title   = New-Object System.Drawing.Font('Segoe UI Semibold', 15)
    $f.Sub     = New-Object System.Drawing.Font('Segoe UI', 9.5)
    $f.Section = New-Object System.Drawing.Font('Segoe UI Semibold', 8)
    $f.Strong  = New-Object System.Drawing.Font('Segoe UI Semibold', 10)
    $f.BaseStrong = New-Object System.Drawing.Font('Segoe UI Semibold', 9)
    $f.Small   = New-Object System.Drawing.Font('Segoe UI', 8.5)
    $f.Button  = New-Object System.Drawing.Font('Segoe UI Semibold', 11)
    $f.Status  = New-Object System.Drawing.Font('Segoe UI', 9.5)
    $f.Mono    = New-Object System.Drawing.Font('Consolas', 8.5)
    $f.PlanTag = New-Object System.Drawing.Font('Consolas', 7.5, [System.Drawing.FontStyle]::Bold)
    $f.Glyph   = New-Object System.Drawing.Font('Segoe UI Semibold', 7)
}

# ---------------------------------------------------------------------------
# The robots' looks. Each robot has a dark theme with its own colors, a banner picture on its button and a
# ground picture at the foot of the window. The switch "Robot Themes" in Details turns them off, and off is
# the plain window: its colors, its layout, its controls drawn by Windows. Nothing depends on a look: if a
# picture or a paint fails, the plain drawing under it stays.
# One rule for shapes, the same in all three uploaders: what you press is a pill, what holds things is a box.
# The window is always built plain. Set-Look then swaps the palette and recolors what is there.
# ---------------------------------------------------------------------------
# BEGIN LOOK PICTURES (scripts/embed-look.mjs writes this block from web/look)
$script:LookPictures = @{
    Meteor = '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAUEBAQEAwUEBAQGBQUGCA0ICAcHCBALDAkNExAUExIQEhIUFx0ZFBYcFhISGiMaHB4fISEhFBkkJyQgJh0gISD/2wBDAQUGBggHCA8ICA8gFRIVICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICD/wgARCAFYAYADASIAAhEBAxEB/8QAGwAAAgMBAQEAAAAAAAAAAAAAAAECAwQFBgf/xAAYAQEBAQEBAAAAAAAAAAAAAAAAAQIDBP/aAAwDAQACEAMQAAAB+MAAAAAADTAAQABpgDoGCY0TboY7BuVim5XCk5aikSuRqdhMsseldTpyOzDT089vAOLNxpdfL0EGZ1wQPL7AABoGmACAMTGJjoGxDaJuVRcnZGTlYpuWsKTdypN2IJUWFtwXnV6czqKvpw0cuHKzspdfPsotTSTrl4oHl9jEA0wAQYADoYwZJE3Ii5SqLm7ISlKyM5S1mDk7mMpO5im6Vjv1iN8ulvmdJY98bcMMOdlRXnqRFnQiuUqdON4E1w9IDABAGAOhkhSJ2KTaKTmRlKVkXOdVzseswLCyDnK5rUiyNktGswvl0d8Y7Y87fO7HVXnoqSGdkRZ0BWpU6sbjAhjeZBy7MAAaAMGSpSJoSJWEnOxWSuspnpurHZq6hxD1WWOAe459eYh3ses8yd9++dV12zpwjZHk6zPOLPQoIylYZ006wrKsbVThjooizqgDHRgIMBsdE1JCanYTLLCxz1l+o852N8/VKEs0ouljrr0cqw6XN6cF4N3Vgedq9bz+nLj1dzk9eHCrtrWNEq1UGpQdaFbqzpVOGOkYOONiFLUwzsARtSokpJKSnY5k7HaX6yrbtO+eX1HP9BrnrJY870vHLl3059GE13ZUX6OTZZ1rcWqWWLZQeU4fsvH9OdFdle8xHFmMHXLGt152q3DGyLWdJClg05oBo2nUpRssdkbLmVsNFzb1dXrenLhaO3yzBr3YenK2iUCd+V+b2bLMmpbXk2lOLvJOR0lz7OsZr5c3kvUcyvIVaaOvKuuVaQrlVnSrcMbjFqaUWpUCiLCaGmjalUpxlc2WV22Was2nePaet+Y+/wDT4K6exyM6M+qzz+3z+Pp8DWe5VzOnz67Iz5EvZ7vl+3XRqtE55sxGTpYabNdXCJeZzOhzumKq51JCqVedRg450kKVJqVALFhKNNHKMqnOuy5stqssuvo0bx0vceI996vDONvZvLyt/e5XPvjzrJw9V2fVdjquSRVbM+uNXR4fSrq4dUU5Obq8Yt14ejrHkeL0eXVdM6pqFcoZ1GLUKLUqQKhqE01GhJOMqnOuyyy2m65uvz3ax1PoPzr3fp8naj1fP649nHZiuMPO7GXPXzHRpu8/sPOb+dz7bN3A9Mufp8gTv9LzTst4OvrJg3x5W8cTLZnzuFU686jCUJVFxVJqEClABA1AEcoyJTrnZbbTZZfdnu1jf6vx/Z7ef67xrevrl47adDpx8lL0/Im+G5X8PXg5Po8vPrxt+jLvGzKtBZk7PPua+xl12aPAej8hy700TqWMHHNjFxFBqVJpRBACUAGANppKUZWWWVTsvtots07ubp3z9x9D+Me97eb0HE9ZhTkZ5XdeHIy+gxc+3Iq1rn3qp6nMuehLzvXzu2u7DZbRyOPKYpUY7KDhnSi4Ci4yqLUqBQAAgUABpg00lKEqnZVNLrKLLNFuezWd3Z89p6cvqfpfjnruvm3W7uJrn0efbAphPnZ6V8Dt8/PSqdUNTfzM2aWOadHLuoEcdFFwgg4yxjKMqTSiCAEoANAAAwEcosnKuVltlM6usomzotzT1Nuzk275+u9Z8t09vN9Ms+e79c+i8rmuxl5OHpy63Fw4+feeaNPH0OtR59XEipBxlUXGVIIQKUABArQA0AADTBoSUoSJyrlZbOmVl06ZJfKiVmieZ6mueJ3O0xFmuGaJdVCGdSiozTSiriRlEKCIpRAoggBAAoDEDE0AAMTG4tJOLJuDsslVItdUrLXS7LiplqrLJqCJKKlkooaSlaSBClBCgKAAE0o0AAAANAADQDEwaEk4sk4OpuDSbrZYVllhAJEUSIg0kNClBIaBQFAACaViAAGgAAaAAAGgBgJg0I3EJOISEVIiEiIkiISIgxACAAUQQAACUAGgAaAAaAAABiAAAAAaBgAAjEDEDEDEDEDEDEAAAAJpQAAAAAGCAAAGgAGmhoAGAhghiGhiYCYCYCBiYAIAACUBiBiBiAAAAAAGgGgAAAAAAAABoAAGgAAABoAAAAaAAAAAAAAYCYAgAA//xAAtEAACAgIBAwMDBAEFAAAAAAABAgADBBESEyFAECAiFCNQBTAxMzIVNEJDgP/aAAgBAQABBQL8MBFXcrr3ESbCLkZG4T+J1FXcrriLOQUX3wnz9ftCKu5XXFXULgS26M34jXoq7ldcA1GeWWajHfn6/ZAmoq7ldcAAj2Rn0GbZ9xPj6mpr2a9gE1FTcrr3OwD2QtqM2z7ifI1NezXsAgEVOUSvc3qWWTcZtn3E+PqamvXU17AIBFXlETcJAllsHeM3vMPiampqanGcTrjOM4zXpqAQLAm4qRm0Hs3ANxm9x9D4gECzjBSxnTOxicWsVa6kxTYwwqtWYXf6Mm23GsqnGKkC7ipHcAO5Y63Cf2D4on6bVSY61cdDjYqcFoZjubE12tLCV1Xa5u6fSkr09EJLH1HYsdQn9g+GJqagExmZRj96nuBFOnr1ZyFglf3I3cMIQLKq6lVIagScddXYba1DD7yfEAgE1AJ+nYZtdqlDU1qKtKWev4dLtoCIdzqxn4OLNvvuADCs/wCeXT0nPvPiAQCBYtLtK6NNUu17LUr9lbU6r1xXZpp1cSxSQGHBDxbkDBD2jJ2yh1KDD7T4girEx3leFqW2JXXjW8iOGydxWbZIMTjZVVzEPdu4iNzZ6VA4uo56lbBkhhTYzK+Ln3HwhFEwqORx8O2HHnRHJK1rU8dqojN8Ucyp9WWWiM3ZT86hqcYfjOmNa6divyn8wuTdlUsa2GvQ+MIs/S7QCWat+LxlISpOdVlbaflWvULHaqiA/WMo6h1yXs6/xvYdOUsNiAOLE/wZXBUaEusWunIIZz6nwh6CLK5i3/ZNSFrk6NldvxNikXU85/DovWsFFgjVswXmMrrvVZj3rYm+8KbllaoWK9LqKqdSwXFeq1/9hhh8QQRZV/lSPjvi19ANtSPCQI6LpPuR6OMrdXsJ+JSmy21uDi1FRMwRHJm5eruoXtbWzLQtdqtR0znf7kww+GIIIsp/yxu4f4WBBxsRSt9Wk+Sy1ytlGSXl1StZm18RiLTbVkYoLV/KquAnkI0s0RlX8WxgAQ9kyHDWmGHxRBKphmZCfHGvgYFv5jrqy5GMYTEd2mR3TuGpKu3Wyccpmaj3Lw6/Jf8ArzLOK/LSdSrGyb+OKxhh8QQQQSuYDRl5IFIvTkssZ+ol2w5SxbEZZjg9O5+DrYUg/mvjbW1VYYP8F+Nf3Nf3OuOwosFn1GdZtmMPjCCCIZg2aNR5V5dUpZrXIstratiTX2dWAV+mGxy4eng9dW4quk5JaWVgU/ss61xxqmU12O7sFrW9+dph8YegimY9nF8K3ktic0702VFN2qOJRdsC0erkmigu1aErhtblwsK1VFmvXg7oyDGD12H435+VupjD5AggiNMHI0aXDrkUcgvKsiwlXqDO9JE3ZDucAWtTp1UUsYKQoCMgyLIMrtz5zOvFV1lhdifJHoIplVmjhZUUhktpHPkFNbbV1BnREt+21S9Z7UC1tcK51zOgxP8Ap928q2zHZs1uNljOxMPmAxWlF3A4mb25h63rsqlLLy7yw6t5jq47ikZlljPplXrCuDOvCV/qWVUuRkWZFhMJ80egMVpVeUOLnTqLcn9NpyLJYbQzrwWy9azdq0mhgPpzDVqN2hMJ/AbgMDRLNTHzWrb6nFsiWy1Oql2HcsowviURY2o7KJbcIzQmE/gtwGB4LYmU6xc4z68T65Y2aI+WTHuZoWhaE/gt+m5ucpynOc5znOcpym5v8Nubm5ubm5ubm/xG/Tc36bm/xm//AGZ//8QAJREAAgIBBAICAgMAAAAAAAAAAAECEQMSIDAxIUAQQTJCEyJw/9oACAEDAQE/AfTbG7IQ+xem2Nj8kY+o2NnYo7EvQbGzsS2JcV/NFFEmNiV7ULin5RjjpW2cb6P4n9lFfKFwv4yeEYn/AF3tbFxOcV2LLH6FUmJ14FvfIzIqZjl5plKjTwPkZlE6IZaFNPfrV1ysyokhIVpkHssQ4q75sitH5RLNdmMbE7JSpGPyrNdSp87R+LJw/ZHRjyKPY8i02Y5eCUl+xCUekVbsXPKNjuPg78Ci12UmiM0lQ5JiS7F6LiSxGloc5mhkcYl6dFGk0lf43//EACIRAAICAAcAAwEAAAAAAAAAAAABAhEQEiAhMDFAIjJBcP/aAAgBAgEBPwHxpCG/Klg35EhI6L0N+BISwvQ+WyyxIS8MSTvTGVGdanwrCPZNb60+ZJmRnSK1rlREkiy+BciIDJQscWteV1fNAT2w7JLRQxPbmgzp4UTwoStkjL8edM+yIy/HhONijuTQk/wkn2y6VD50zvfCy2OLbKoY/CmKZszKi0OQ35LLLL/jf//EADgQAAEDAwIEBAQEAwkAAAAAAAEAAhESITEDQRAiUWETQFBxMoGRoSAjYrEzQtEkMFJwcpDB4fH/2gAIAQEABj8C9Lgenx/kV24R6ZOy7cIUn0uThduM+lSVJwu34I9Bnb+5vhXx+CB5+zSoi6FRE9EGDSmc0r+EWN6r+GshqDGGe65m26/gv+CPPP1dQVFmAh/Zr7Qh4jTUdlLdKT+lS73Vsq/CyL3Gho+6MYVVNPorw3eENSb7qlrbqb26qoYF13K/Md8lHCJnZco91fZEH5K7ii5rp7eheIYoGU5jfgI+6pB+aoBP9VLD8uFQPKqg66IwgdkI34Y4Qp2Pn+Vql5EKGw1nxIQLVZ6p+ntNlTKAyOizCK5jCkGVBMKSonhKldx524hS+ypY2VRqadRzMXTiTqX7oUGR3XMqm8Icd1e0K3MnNiCsLEhXH0VtuN1UIg9PNh8VXgBVvIa45Uv1Znspy5Evt7Qjm66BYuqolPj6IDC2Rp3XNk8I6qDF1vCkcKBaEfN+EXUmZaVTTLXI1agbmFLbEIkiHIQrtiVCAY5oPUlB2xV0ATElUVd0CrIHdAgyhBEq1iqsKdynHogR082GavMES3mG65H2/wAKkXH7IiETpX/TuFcIBxP0Xh6Dv9RVLrxuhpl0e6PjMmBkLl2UcIVrdkBN0fEtayqBti6DZN8nosRHmhwmP/ESbMzK5rEWq6rnH/SlFmq3nG/VV6Qh24Rbqcmp+6LXu+a53JrHOlWH0Qa4H5XUxwsQjXAKaJtKmKjO6qZ8/ZO80OAKhUxZAhdkXgkGEWuu791pzp7oOaZCc3UAyp0LwMIV6MHKmQb5AUNddXVlGFQ0w3C8VuV+Y6x7IkG3mxw8M7WRiU5pRhdkVcWYICFOWnAUtDgo1NQtOxV3B89UeRNNx3CAa653RRFSLj90NQjPwq1qhHnBwpBpJRA5r7lVACYTuX6IgcHmYunDMhGmQequmtcJnCpFyF4cFcrXdCVZ4HucpzRA/wCUKmXTdMEho5kG7jzkcJUP/kH1XIZjbhZxnfvwa10UlOAa2esqnU+yvhVsHwq4DNQiFDiDCBqIkXjdFjSHAHCOJiVBHw7p2o5Od184Co4fCIVs/dVNbI3Tm7BVINViJQIdzbtUKQ+Oira91XRMJmd5QAbB/dTosI9kH6me6a+wLhK8MZOfPAcSNxdsptomy3hyPRdAoLUA0Lku44XOQeyhWMIVZ27qTpkt6oGmlAAgkBFzjJPnpWeAcmE4UE3HC1SjPZD+UJunuNwgGGEHRaUwDViq85TTqOr2H6VS5guiA1vui5xv6Dnh1aoOcSnS0gdkHtaR7qr6ynWmTZHSFiRdZb/RAsku3lFgdAPZQ14juEdTVMn0OQsq2VcWVkPFBEoGQe8oU/Oyrb8Tvi9lGB6SCdlNbT8kA3UhvsqW61PyUB3iMX52NgFA429Jzwys8c/7Q3//xAArEAEAAgEEAQMDBAMBAQAAAAABABEhEDFBUWEwcYFAkaEgULHRweHwgPH/2gAIAQEAAT8h+rqBA0DQNCEDQ+JL5ZiUVG8j3fEujF+oqGtQIGgSoGpAhF7xLXO0EI2cRsMv3ixfqKlSpUCEBKgaVqECCXJ4sQhAZxXEW1ixdV+iqVpUqVKlQIEqVpWoQgI78S+sYhiGYGUs7xVaxYuqxfoKlSpUqVKlSoQEqVKgahoEX87S+moBnAmad4lixYt6rF+gAlSpUqVKlQggipUqGoNEls2I3CUNFxoQglzFi6sXQX1qlSpUqVKlSoQRUqVDVWjSW7RlsRvUoxB8E4SeTQFi6rF0Fi+qECBKgQIECEEEVK1KjK0cfBFWxGEpQgvicZEu2XYbRixdLixRRYvqBoSoECGgSSRxTwvU9kxiTdo1lsZ3C/OxD6gjuhiLx3PYosWLoxRYosX1AlQIECBqBJdqPaG5/Co4FczmveZcldy1Ls9AgCU8XCcBXGuG9I+8j2QnkZaztObZPAieEQ+CcbaLFi6LFixRYsX0yBAgQIECGBLqOXfxzN0s+G4KveOAgVRthb+8tODdq55r2gRomXErFizfJiEVl5SpYDkFsKTLY8wadlxdCQqt2gHxMghbLtOIixYwIsWMUWMfTIQIECCEGiaOn+Jissw5N1HjGm/UVEdnK/mWqx+88TIaei4cMuYQW53DzATMqH30IlBf3Qt2X0mCpG1URiPYm1B5GY9461MqLFi6CxY+mQhAgQNRNKWpNu5gK1Yxx/yop8leZvob5im8p3EoGwa5JY2B+ZtpxSVynuZt2rqCHO2/ca2eZnE1ArwdRwpRfLNLHVYxRix9MhCBAgfoO3kfMrzjyuJgHkrd/aCIwcFvhvECXa39JQTv3shtyC9BD2igGUOd2GLiEFcxmYblxi/BDC5ucy+BjpLJws2qOmOaHUxixRYsWPpkIQgQSyYW44q1+INMbpZgVVjGCOwSwyxjJ5GFzHuxVLMJev34jNiXvUIG7v8AEYPUDW8tbiyI7lBiyWFi85xBdhPaHETZzCgRTvBJkm/OOeLslaq94Sm7uCUAGYxixYsUWPqEIQg0AQawBzVyg5K3yniGB0St0Se6xXMShtuLKFMW6LcHnHFHLuBxKlvNiDcNP2MsWQDa8JVetwp7iZjguIefiYquYuqWjKWgeIdlycR59bELXjeypQQbP8xFSUx0LGLFjHR9EhCENG+HBHabXyPvEDyaPI9MUCwoptPNGeSNYpx0SiAp5m0XbCgvsrQR5v7UP9zJdm57gTzdl5jrHETuHLDXAmQ82fEzQfZlYLOxOmM95bhH2uWlZ5CBgxgHc56ipApgIIQCNDGKMY+qQ0GjdHkqNRUlC8ROxcB4hE2ck5IRsf7+DBaU62Y9M91/0xEBgvJUWgTizZCcpvdqobC2ScZjoYuK0SwDvDjYpTcAUgTGS7JQFkgFt2hTMDKDTa8oh3drpczObOKG4ONVaijGOj6ZCEP0DP3JiQdBKYTuMiAVeUfEyFX6bP8AeOVgunyi6rvhHZ8QXMco/wDmZWOO7V/7nWF3df8A1CAx1suA6ctWMxod7W8QUop90AAmtx+UzBnnuWcjRyMGNTpnxUUZHpncGPscxrYmFtviYPwyQ1Nlb6VFFjHR9MhD9IflQUQJvDNvWOacwnT3g0+gp8zmzYx1EhOmOGVFKccRwBJvvEtwsyLcuEi+GmE6PuNQ1SsvXBG0kuWFiIwHbuV9+7U4vaKwoPMQCbpN2JK64L/iNqjJg2RFDwWOKKOj6xCENG+Kklx7JZYJYhUiMg1cstQ8njiW4NJ1cvFryuOUc+YDRExRzXIzX2RLiD7kdcGzkY7Jiq3RcOSYBik8L0QWcDINp2Wh5lElXrMyzFGDpDeRpuu7mJGxjv50FFFjGPrEP0DfFkl5nD2ZXzyEuWD52cFdlSwIwIzJE1nlFAwcPEG4ZXwsa/zEBUMNNZuXJJKp1Mhw5mI+URxU2tKqyMcFby4l3qK5MeJbzgJyUoLQis66YvJ5j0oFvMKl3L0FFjGPrkIfoGY0kBcxrr94lG996f3MROlxzHDkzvLhnMJxFZXZSOuWPHEuETjkO5u+IXJWbnbqZ+vbr4jYKQPCy305VmbAShwWCdOcKL4DdikvCGMtTPtDJKFccUYx0fVIQhoNGaZIhioKYnbE5sgHYd1cPE3OLfapUTQWfDBHJDNwcYRMrDY7mNp4gHuN+toltJi2Jf0TDF0y2XaDYZmxr2QGx55j/mPTWSvKGpsSvY8QBw7JzjTUWMdGPrkIajmaIg7QWyyozLyb+2Lsjd4CK2/AlbvD+oNQB+acirub8jvcp2mON/mIIpz1mZG+zE7FFybsxrcwA3SspBswnhGVe0JVp/EFk3aWQBeksY6MY+uQhoGKUsYxDQvCb+u4ohs59pgluO6Jfs5/7ID2RLG9sXMg37d/mCZsXN711ES799Ey3q37+Ypb5GTH9y0AGiwqfECD8oU5QWbkphLt0loBc6Ci6MY/QEIQYQYOhVHFHEJA4RwOfaXjjg8f1HG92uw5nxhOTAWSqw5jSqo9WZ2WjOoB1I+J1LQPkqBLKWWxfaBY3MXqOBZU42rjAGtLGOjF+jIQYMUHQr5l0Jsj8GKpuGS5ulg2zXtFGPzVykfeGoFAOmDN/VuWRNyVuVXSLB2YnljneZK1pYsXRYx+jIQYMGDDQV8xUIxTLtO4Zi7MD8AD+IuB3fBuYMJm1pIu7QcqC0BBPMTNIuyuuLF0WXo/SXBgwYMGDCadJhu5hM4LcgnKOkWyE3CPPrCxdLi6P01y4MGDCBhBB5Q89F574+UZZZYWOlxdL+ouDBgwYMv9YTDDCy4uly/rCXBgy4Oi9S9RZcuXLl/sFy5cuXL0XLly5cuXLl/sVy5cuXLly5cuXL1uX+x3Lly5cuXLly5cv9ouXLly/wDxx//aAAwDAQACAAMAAAAQ8888QBPrcQ70MEzQJJ2gS4Oa880oFbisQfI4stHi4HR0+3lx8MoJjcILKAUsI2j8Z0GTwG+HU4B7c44FrfA0QLtYfwc4mkwlcAbe46HHykCz61VPMgZeVH4x8BnQmv8AhkL8V5DIfbVJFRefj4FWP0Vhl04eo8jWeV3O47fUvqExGIXy4hLdjJJjd9EKbSsEJ4K+NSgHRypVdnJfdkUKSaaY+IA6CRmMPmH0oHrF+nt2uu0nM6B3GODwAUdn3XAdm/S8xzM5w+Fcn7jww6tTszHafcwCy28DxPAEsZQqwrGCXGTaF9LJYFLgXPKM6InkJUZcwaeLcaNy88CxPHPEYjYNxOYb+oGt+lMMO7oXHLPKNeiTc35Lqj94dNOT/GxfOOLPGC0kemnemYfibgc7JgVLPPLPHCPcrE4hQZ63cr3J41DPHPHPNOCAb5lDDTz47eG0RPHNPHPOPPPLAMRT7/vvj4wVPPPOHPNPFHMGGNCCCDCAQROOOPPPPHHPPPPPHPHPPHPPHPPPPIIHPP/EACARAQEBAAIDAQEBAQEAAAAAAAEAERAhMDFBIFFAYHH/2gAIAQMBAT8Q8qyy2zLZzq+iEeVZZZeTOSr6sEdQb4ttllmeTOdfEEEG+M2WXhs4s7F2PUEEG8AeDZg7e+Dw4Wcr1gzogsyDYQg/ay28BugXgd5xb7QrscdETMs2EIP0yytWT0uWo2+cPq3kx2ye4IQR+GZlvcJPtaL8tU7HOTo8JpCCCCD8szwLT+x/wMdSAvcfkcct7yHcEEH6ZngVQljrH1xw73+c72+53PbBByflmF2DZv8A7aOSxPy3ttlCfknu7Yo9wQeJktSz0eyUO5b7N9pYG2q7Nk/wfyEvot2DxsltJ3/GLIR7EYxiDZaftnAdQu+e/hnlZIBlhfhs7jtlOkOYQde72fcZwRjg8iSW0C6dW/c2QZkO7Me7ODgjyJJJMTYgRA4Dz5ZZZZZZZZ/iyyyyyz/Jln4z/kf/xAAhEQEBAQABBQADAQEAAAAAAAABABEQICEwMUFAUXFgkf/aAAgBAgEBPxDyhBBZwHAMvmS+YIILOAtIA4V4XxZwEEQcml2jF4XPEZZBBwFvIaExeFyUvgyCy0OALLbcChbstuz2lll6iCC7HW29jjM51Y+p9RD9ltvUspeoghYHuyzuc5+2culvCyyz1EEr0T9Z0idGz752O/CxiWWWeojhtJ809yt22E8HOabwu0sss9RF7Sw2AwDtwiZ07fyI7EsvgIhl2S2i5ICy4yC/aHrJexll8RFg2/zs7WT1fEGs4L1kcc+yHR7gyXxERwf9OKHZfWUw2jhbtcvsRAt8w2dg8e7c7sh9SD3kCQ/STmMuXyjY37LfpA/bIj+cK8Mz5Rhi74s3jfwdtttt4238LbbeN/F3o3/I/wD/xAAqEAEAAgICAgIBBAMAAwEAAAABABEhMUFRYXEQgaEgkbHBMEDwUNHxYP/aAAgBAQABPxD/AB4nMIfG/cMfGPisYh5gMCqgXmBDKYZpuB1KTMriWTRUF0QtUEubqUUEdDobYyKC4O4VAaJkQsjdBosdKtsyVZxEV/zVPE+oDKzK7lEqVCBWYEC4eEZ1BOIG5ran5SyYCiGYMS/iVe4xXjkyqRR47gKivqJFVk/Gox2qu4yq5mNqLnUD8/5K+C4ECVKariVjEDGIELQjT4eGWOpTxC3Hw0cQy3U/HxRWI7WLlJqOYGOWCg6vEyAoIgpqowIdvERXFl13qXjTF8SsWyoo/H+WpUqBK+j5AzCSkO8BwQ94vUp4qGUMiVRqHNlcRy18DuyVmZYKrtM5gIXvUAoVAdVvRFt5Zcty+/MbrErNygj8r/hJ+Pj0QJ6gQyguoYQyh4Qk8YeEM8mZZWJSQkgwiualAeo5wanI7l9KSo1EsFDmX0oNDzLDgCH4YN1b0RFeVmG2PaL5hncImO5k/wAW3ENw+AxMkIMoQWIdYVNQ+JYyg1DklfA5BEidbicS11GXJKi2Mtobe/EdnER3MDQHiXZYhS3giR5yqyz6i/tO71FumeeeS55v1a+KqbYECEDMIIFzDOGfEG1CSCbJguDPU6QyiJqUBqJuoNZm1zDo/TuXCp/PqYPAh3AoY0TDZ9ReVF9ujRORljFx4m8wA+PA2zzZnl/RuVXwYlQgQgZ+DR/XwAucFS2p4ZwkTq/Mw6+HxnrPSH7JgFSnJBria8QSpX8ocFDR34njoityslB1EVXP8RIlBtZ0k/mLGfiyYgXw1GgzHubcy/bL9zB+jj4PgIGoEDmeCB4ghCMvNTwwz1ErV+4uMTFqDZYNuF9QTxctRjEtDRQR61MqBLaxAo6DjuVOoaO4QCriYtBOBHqgljWhtQK0nacxJWJcR5gLuIACsTy3PPPL84v6uIFuYGNQL4gPPwEcnwZZ+OaJdVzGSiHbRsDbwLZftCuNHVO1VBk8+IdrGVDW7DPviE3HkW8ed/VTJxMrJHz3LKS2Bqnv9vEInliVVnOotNWgaVEKKvMpKrlQihqAhiPHccUh5IyLTiXGV6G2VltHrmbMys8yzTAzaYlGLxOIm6bczM0/IX1+jmECBAgQXNGJ4Pgt4nj+C91BpbgAwS7e37Rao5Hh+xAeLxDlTQSr6GjHMFASsazgYxe6mgM0F3bW8ouOyJgp5Y1KwLZmJSVbeoxZrd3B6dR6wKLmnWqgNC06AfY4lVYshdJ2D/xNeXHmGp0dRaDhiiKnQ0dSwYIMOD4quYlWp2SjTqLkj2XKVpjRxZfEXM8V+nZUAmKgEEFzRiJ1LUmmeKZDEyimpSByrsyfhWDbomUV89NGofx0alrdefqCAV6MuVNMRCSzZas8A4gVSLIuX4iUgy1Chpwv9kCdGgH6L4lWN2Wp+dxsp1lr91r3Fn2GxunMYtRwagVG+5oBHiXA7PAP7wNCBcSn8RDOP1BF8vHBFt7jfmo1uoZXKD4uRZszGbmaK2LnMXiLX6CBCHqDiC4Jkmr49WMy7ZFoxGeJhDeTaKsDpUPqDUqlSmVx9GHiMgFamwVob3dyobYnV7eCIVAVpLBGRQ0NeOpRntYHbybqLRjgW143LSqJfb9QBac158zdBlDVa59QgYXJ8MTbRXuMRg5BohESjh/uvwweg5U0PJG2s2eo9wL3FAmJzEVbmbcxWyrmPCVFs+Fi/OZxDpnmCCCWTV8TKYjuictRqh9YY/eXhddS/wBv9fUADBu0CzSE3Rtx+Ig3zZ2LV7W/Uplkd4Fb9LL+2GlIHapd08Q8KZhHHh2QVtGBwI1SqbayPrk9RoGBDBwXSRwoKI0neGJB22aLXcB9SueQeSVo0MOX1Eb5TzxDcqlthmyMTDE8MdwwRThWbP8A3/UrVr41b4mWio6Z2Yil5nUyo8zJ3Fcd5ixepef0nmFwQQXDMwENDEVBW4pLoWYB4H9y7QPEz7f6P3lI9nAe1H+7YBY1oo6RxXNwNVXwQu0OsdagYRwvA5V8koMgsSqUcUn3Ny4psdx0G5HFKMZOGYlFlfySzrQKN57eoyrqpEC72QKzcrgVi7/qUnDfKjm4HdxZw4PMAZhVD5nmOKrMmCm7Y2oUIV08MWaGmRdmpYLXQYaGSLyTmXZXRMVojoe5dc803SjF/cui3FxF8xfh+eYQh1B8Dm4eZZqXJiMHDvBSy/Oq+4U8SBqZrFAAqy+XUsUA0O1nRcVrdo2wetEICi7Z7Jl/eEUGWgJcIKZBs9kYUsgVVfXqWObdOHsiuorCmzL4cjN/9j5hTKpd99QU1JS4dseSH2w7DGPUceLhHOIC0oUD6lkyt4M7lDdFu2ozZLnsdlwZMcMHcIkFaRHHJwEpMWBisZfxHLg3cNXnMU5mPuF8SizFp+C5jLz8m4Q4m02mhNYcFQZuoCmDuOBEsCp9Kn1uJnTb5Bb6uO4zIIFi0wdCVn6jG03K+BzzrcGdiDz+53BittjCUcvXiO0OGmW/jXuH7gYEB5Y1cNnUcvl6jKUE0rXddPcsjVC2ilYlW5rrasfUsbUCalM3GU0VPNYi0y+izwy4CtpSYmhtuIX5S9IqpUHRuO7B6PrsmC0aR4Za3oKt0vI9f3ARCBttYKjhxmu6z/6+o9xx7zNlR3HuK34XqMep7jj55hCG5t8OBKlTgR4ViPkU2UyikTIINF+OJQgNrK6T73v3Ly2OWGsnk8mTzGrL6aPoD+ZU/W10eHUeGgtV4OnTyTO4rZQ8MRztGF9eI7pIVA6Hb6IO8jogxq6+oYcsL2XVm+2pYWRrd+eNRNKEXpmCAMlUQXZaLLlEaSvMWexyNX23/UvoMd2hxE0IjA39e8zRFDzKtJ3GrNoGlOvx+7LjEA60TFWbalt8x7jixHF3FeI4jNx/SQ/QCTYg1xNiGnXCXeYqpczwLJZqnpqq1MzBLd2cgxde6h6RSnwWD0Sm3UT0Cc2UxjxqWgBzTPcjUI1euLHdmgy8xVC08jg/BmIJpHDNXWKH9ym0lsiH/dREI07IoXUfIfpm+KIIvhs1kYInoikZeEFcFsWNtVNBBfIJRqm6N+Lg60AaFjPYQoCyVNFbbiEaqFqcPKuvcWirlAyDBXku4mFUw5xHSxm8/BmSK3c8ouYosZ5nNy/g3PuG4TabHHx7fD1JkjMXeBDO1VQoDBY5EcI/URQBAEHOP2iTfCm6OK9TVkS5pWH94U1sAV3Z4T/swnA8GbLtNOCrgR3sXI+eLh21ZSFPLmnL6h4GRkGMIcQGImwWbrgIJjHg67V2xhRco8am9EfyfzDc3zZESQzYshXGtTgDE0inJDqXTZG2P36iCAbC3gfP8S1faV6caHXm421BcgYXQ7oli5VtIcw1TiJe5s7jG4tDUVxix+FeCcfqITb48fi8E1ZqCvpJiub7TBY4xDZyAhdbr2TG4QOEeMXMWnHSlZGuE0xVYQUoH/5KzhYMH7lRwQjW2YGUJe13ducVDhAEW5J1iN8sLv8AggQmi6cg8GpXiAI2DikpqFuveA3mK1bSFq2Y5l+fmIDxwwUbJMqF8wAHhpCBdPTUq8MHEPI+olBQRVoCjnczgYaEtNvNf3L9OI3dzZTLrj6Zyi8xjqOvh/T6hqHcIvU3JtiKLUWFSvJMnFa3H5kpmMyC1jE980te4HGFrFb2Ksfcw7mE64pQv+5SEh2M/wDMTo4mww8ysqCaG9c9SolKl2l4fgiLGrY2X3/UDSJcwrYn9x8tfI2l5hytEWY/DUtUWTY3+cSigMWCOTDuNLddKStHVc+IwzQBkdF7ZSTbVHaivP8AEsvFYtmjrEzizItCVWOLPeZjQtU0XxLFzPNN0d3HNGo+ox6jFqPX6jUOM3D5UWRYI8BHplGSFnZu9ynXI1L285A6ezzLDxcGM4D0FEfDOK4vHhw6cagAqLBM5SCs66ErD+4RvoA+tTciINnuEzHHS0fsZRnQXCs7vnzLr0sEu3k6gd0SOQHt2eI96RDH4Tr8zAbhWxauvJFerYEprw8xjIqkTwv/ALhkCwAprTRx4lS47B7LwTK+GyYDdF+Ze8MHJKVmRuN+ou4o6izF+p5jL/P6z3D4WGPFxxajeI+5QGcaDD6iBPZXU7q9EbA2krlEqr61Bd4NSJ7sbwu4C5MAASbv03+ZZchZhvAvkyXK/wBgLYWHxoobNwP26F0OGAQVBXl7vqWMA3Fw9vqYGZ1qDls5Xz4iSgKZR+35jwXrkWsFMqO/Q6GyavuZtJPQC3eT1UFEgstbgMYY1oErUHKtrw6hgGDkAPDxaEsXMzvc4oooxRRj+8d18epx+ohCe0UcWosnEykqOZcncz1Cs3ZL1j51Lm3BX4ZGwR1rEQARK80CU+jP7+IlQupOAvF/mGaLiyryxLkZh5t4ldEWW7dxqyHDQXm4QSjJduxC0nO1flmLRKcI4K8RhSaDd7I4c8DnBq+q3xCOJ5hGmgtOEcxFBdBV20YNm+ofP1vYO83/APfUaiglbljLrjxFiLmKLO54fD8c/ruXiD3DudIo4vuaouMxAzHXpG4VgLCdQUIouD930N0zCry5KUQw17/iINABGkvFmckw4UG6bseP2gV1uEx4uNM17zA5ygzMA0wF/wD1EpjPCRarzUR6M6Q8+HdxnleiHHXK7lmxkPURbH0sabhFty4LdoddynLxcR4zyauB0lgz7Gn7l7b20r+JeuYq4fgXO4mLqLojF3GP+El4qGovg/ifU1Qh3KkpiIblPUOaZZ709R8u1DGObTgjRcXyt59y1FqpsuAr6gvTVAUDAleJks7UGnQ4UPDFbva0uqxWjWI1pVA3lbSvU3KEbaZDWbedQEg2ZOW+HO/G+dShlzTXmXgl4PXqXKqsBQdgurldjKGHrAguApQcBwTfTEVzMVxYiixdT6o+47i9TmX8cf4TqDxBii+LudTsldSvmKyCKb5L3AqwrbbjLlowrKzXmZbLl9hdr+H95Uqq2E/3qUvNdQb4S6jwVWivg3h/PiZhKlwQFoHPr+Ih10aoXK9N1iMXY2Bt1b3G22No3EunUwpctvO5e7mbudGovLqcEUW4p3Gcf5S4NwfMUVJKJyPx97CEldNxqQoETpi4CCo1ZDcqiwI5psrH/MTTEI5jndflctrBVSrvOneSPL4LRORuuPpqPaNxa/a/cUiDgIVtqoItCpUQLFbYubcxe5tiMXv4HLcWKLOZzieY/wCQhhgw8pkn/FfJ+mU1mVVmPTNRRG8QEGVyMrxTqmCA3sYdkH7iS1rEXVvgJbXA9sdb66MS269pZeZaufh8kvzH4C4qLzFjHUcR/wApCDBhBT4afh/YlP1PLFNMbAQoQMNyi8xSQruHbVjN0y83E+pkilxpPJFiIvmL/p3BgwjJUybnkmH1Bh5wtzDDcv3O8V3cXyxe5abiRXKx7PwL5I4NR/ZFlxYvmMzHqMP84wc9wYMUPgeWGGGdMMNw85wzNqm+5buPl8LLTmPlGHhcW4vNxxF8xYvPxdS/9C8Qf2l/tB6gwcQc+IeUHCSTyhjc8Ge833NYy5bj5T2jD0i4itRWL9RYs5+Ljn/TJcGDBhlUOkI9ofJ13LTSe00l+YsfKML3Fi8y/h18X/p38XL7grBL3Lgy023NMyhmX7lv0DLmabj0lxfuLjcXz83H/YJfUuDBly7g5+FuJ7TyjwuXe5cvlly+osv5vOJc3/skFgy2XLly3uXL8y5bUuXLOWXL+MS55uL/AL9/GpcuXL8S/MuX5nE/E5+PPxf+/cxf6Lly/m8TiWS5fx9/HH/hcf8Alr//AAf/2Q=='
    MeteorGround = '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gHTdpF2iE46vpCEwhCEIQnOAAQhCE8svBQhCEIQhCsF7F7F7FbFFFdg+AJyQCE8eu9hBNsz4hbOEm3F8hJvxTrBPgf0wUUUUUUVGRkZGRERERBBJJPAL5XAeBCegQggm2E/wRqhLqMp8eCgfks/DC+fAfMVuyty9z9n75gT73P0VuVuXuXufIUXh/JJGF8hG5VhCCScDDYbjw3gQhCdrWnLB97CEwRGRURgsvEpSlKUpSlKUpSlKUpSlKUpSlKXsAAHe5e58gnEYwPkIMiBoMsNxtsMQhCdk+4hCGRkXgFKUpeZeVSlLyqXClKUpSlKUpeUCU24t4TiCURUIw3DUbjVoPcQhPAzgXgFLy3RAdm4TQ/13NwpSlxpeTcKUpSl5ABNuJGomEmqE0u0Nw00wSGg0QncwmFwUpSl7XU/x4al51KUpS8QEy1EoW9Cf1LsDb0GaMQ0GmicT59KX1GlLw0pSlKUuInXRsStRb0aw0jNhiWg1zqX0drSR9O8XUm1VRSlKUuBK1FqGmGgY20g1dUTipfSln08FcKUpSlEy6MTa5luq/wADZ0YzfTn2XUbrviKUpS/9LR//2gAMAwEAAgADAAAAELPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPONPPPPPHPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPffffef/wDvfPPvPf8A7z9x9999988888888888888888888888888888899/3zzzXjDDDDDTDDDDDDDDDDzjDzDDDDLXzzz79998888Yscc88888898RNBzzDDTDzDDDCCDDCCBBBBBBBBBBBBBBCCDDDDDDDDDDLDDzTNUIM88888889jDLzDjDDDDDCLCK/tN9td99999999999tfNtNNNBBBCDDDDDTjDD8884088957LzDDDDDDBBBNdd977xxxxhhNNNNNNNNNNRxxxx2999tNBBBBDDDC/8APPGPfeYywwwwwwwQQRTfffccRTTXff8A/v8A/wD/AP8A/wD/AP8A3/8A/wD+0M0HHX33000EEILLzzzz3MMMMMMMMEE1333nEE133/8A/wB+9/wwww80888808w+4+0l/wD001HH/wB9tJCC8885LTDCLDDBBNd99xhNd/8A/wDvOPM9/v8A/wD/AP8AT/8Azzz/AP8A/wB/w418/wD/AP8AbTUdffTTfPex4wwwggQRXffZYTff/wDvPvP/AP8A3+884wxWzTTRSQQ0882v3/xw08//AP8A1NR1999rzjDDDDBBF995Bdd//wC48/8A9/vMMU0zzyjCDCBDBBTzz1fwlOOP/wDvzzjv/wDSUcb1wwwwwwQTffeQXfP+48//AP8AzjFM8wwEy2uOOOOOuOOeyMAw08NJT3v/AP8AdP8A/wDbQQywwwwwQXffYRff/wDPuP8A/wAwxXOMDLjsussssulssssstvrjumEPLAU9/wD9MPf/AP8ARywwwwQXffYRff8A+PP/AP7jN84sGaq2KKy+4AAAAAAE8oyGey2zOyQ8MBT/AP8A8PP/APDDDDBBd9FBF9/7jj3/AIw/EDDvsjhinIFPCABTTTSQdfIFLFKhmnrmmNDA9/8AsNP8MMMEF331F33/AL7/AP8AsN3iwrrpiSDRyGwTQWl4Y4KZIZGhHQShSKop67rDglP/APTDDDBBF99hd9/77/8A8ydE07TiwazYcQtRRsyij3hoIecnyF9bXEDJKDgsrhNLC8//AMMEEX32FX3v8yadpr+e/wC/990MM8OazNz3PbjxQQM4IbarxmEIWCo+UuS2eY8/T/DBF99lXzy+yDjCV+/r5jXX99uLT1++CC9ttO+zDf8AMFLS476gIlh66f72HJlMLQwScY7gIM8wQQUQQsggggku4hivzz/+4ww8/wD+8MPv/wD/AIwt/T3sPr4gAYb77tRsMEcAwwwwxywwwywwwwwwwwzzwxzj380wggg888/wy+9/7ww9/wD88sLHXz9+LAqbXwe+888993333zzzzz3zzzzzz3333zyxwwwww001HHHHHGMILPMMIc893/8A/wCwQv8A/wA88888888888888888888888888888888888888888888sMNNdDHDzzCTzCCRz/wDPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPDTTzzzwxzw/PPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPfPff/PPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPPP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'
    Chronos = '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'
    ChronosGround = '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAYEBQYFBAYGBQYHBwYIChAKCgkJChQODwwQFxQYGBcUFhYaHSUfGhsjHBYWICwgIyYnKSopGR8tMC0oMCUoKSj/2wBDAQcHBwoIChMKChMoGhYaKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCgoKCj/wgARCAIcA+gDASIAAhEBAxEB/8QAGgABAQEBAQEBAAAAAAAAAAAAAAECAwQFB//EABgBAQEBAQEAAAAAAAAAAAAAAAABAgME/9oADAMBAAIQAxAAAAH8pAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAKRRFAAAAAAAAAAAAAEAAAKRRFEAURRFEURRFEURRFEURRFEURRFEURRFEUJRFEURRFCURRFEURRFCUShFACUAAAAAAAAACkKRVRRFEUSgAAAShAEAAAAAAAAAAAAAAAAAAAAAABQQFAAAAAAAAAAAAAAAAAACkKRRFhQAEFBFACURVRaZaGWrWWqYdFc3UcnYcBzAABQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAABRFEURQAAABCkURRFtRRGlZu7XN1tvG9rXC9lc7YVmHRykdpyh2nJHWc5J0cxBgAAAAAAAAAAAAUQpAFEURRFEURQABFAAAAAAAAAAAAAAEBRQAApFEVSaEb1pyvbVvC92nK7yW88nZwkds8mXSYkmmUVmxZBQBAAhQQAAApFEURRFEUAAAAAAAAAAAAAAAABQAAAAAAAAAAApFEUSy0KSatZu96vG+jWnn12lZ1jFdpwzl3zymXTOWZYkVAEIQsBYUAAAAAAAAAAAAAAAEBQAABQAAAAAAAAAAAAAAAAAAUWACwAFBbWbrdcr33u+fXdpjWeZ3zwzHbHOYbzJmakQBYQAABBAAFAAAAAAAAAAAAAAAFAAAAAAAAAAAAAABQAAAAAAAAAApGhFtR03u8denW3n6bxq6vnzJ6OfGYdM5mJWUWEAABAAAAAABRAFRFEWBRCkKRYAAAABQAAAAAAAAAAAUAAAAAAAAAAKQABRFpFVLbWb03q8dejXRx6OdvaebMnbHOc2pJmVJFhAAAAAACkAAACkURRFEURRFEURRFEVEUZFAAAAAAAAAABQAAAAAAAAAAAAApFAtRQKS73u8tejfS8Ornp2z58ZdueJzmpGYRFhCAAKRRFEoFEURRKBRFEURRKABRFEURRFEURRFEVHMAAAAAAAAUAAAAAAAAAAAAKQoAFCkqka3q89duvR5+vTG7ucOcd+fKc5vMYgQQABCUAFEUACkURQWBRFEWkW1loZbGG1ZbGLu1zdC83VXJ1HJ1HJ1hzdEcnSSYbHnGAAAAAAUAAAAAAAAAAAAWBRKUAUFtZ1vru8OnodLjfLnXflyzibzlzWGYAAlEVEURQAKRRKBRFEttZaGbq1i7tvO9bpxvfdea+rVvkvs0eK+2nj16rXlvpR573HG9S8nVHN0HN0HJ1HGd1nnnpHketXwh5sgAAABQAAAAAAAAAAABQFCkUGtaub269HDrvl0vXPnzl155zylRmBAAAAAABURaRVRQWmbaZurpi9N6vC+nenl169r49+u15t9kc9aSykBAlVnNdHKV3nOxt5c2eyeSV7Hj7HeZ8uXseJXtvh1XscOkbeYelwHyR58gAABQAAAAAAAAAABQFCkWkuum7y3331vPpjjXflymJrOXNYZgAAAABRFEUCgpFpm6tZvTe7xvo6aebXr0vm36By3pKpEIVBXnxqeqeOV68+ToenTyRccZJ2nJHXtj16rxXhmamWJrWPXqu7w7t5ycpbnZfVb0uvHnGZpllsbeUcYAAAFAAAAAAAAFgUBQpKtS767vHr2dLLy5V25YnOWRzgSggpFpm70cnfdeZ6qvkey143sHjntkeO+rJ5r3VxvXptw36emr5enppy3pmqRDJo412z5canrx5cnpnD1118/bw5SZnOakSdfd4d9L18kzhZGZrXO17uPnW6zGYsR07+S6vTGZJUsa9fiu77fLgVNZjt079KeRb4hwyAAFAAAAAAAAFAUKSrU1vr0vHr1z0upwwdOeZylhiBABrVuHfpp5+naaZ3mbvS8pp1codXJXVyHW8adbxHe8Kd9eanq15NZvrvm3l1YZbnLlZ35+fNd+nl9xrwejxZInPOmei9fbzz1vDz6xziRmBFRRLCUAEFQAAEFQUFs7aZ9uuHTXXx5ziVhiYEABQAAAAAAApKUKSrU1vr0vLr0x1u8ccZdOcnKWGYEALrrq8um3Rbibu5zh0nNJtzmXRgbmUaZGmRthbu8ydGFdLzV1vNb1vK111xtd9eex1561hx1255efHTnzkJJr1eX19L6PDeEM2YgQAAAQUhZRFEABFEAspr1+K6vfjJIRFQZEBQAAAAAABQFFtTWuvS8+u8dbvHLnl0xlxgmZUFAXpq466nRWM6bzmZakRYQECFAAAAIVBRVQaZppm1u81dby1p0vO6vXfC6ennnfN5ufv58p5Gs4iWEaGWhltWGxh0HN0HN0HNsYbhlpGLYRURYAAJYAAZAAAAAAAApRaS669Lz67z1u88cRvGXGEZgACyjd31piaazGQmVIVBYkVBUFQVBUFQVBUFuaLBRQFRVuRq5V01yunW87u9unn1XfhvrzeG+6yeHXt0vh17aeLXrHlvpHnvccHccHceeekeXPsHhz9CHz8fSyfOnv5yeOejGXFuYmGpEBFEUYAAAAAALQoa6buOu3a2cuZ05RxhGIAAAN03J0tkAmViFRFgABFggAAAAAAKAFVBUFBUtEosVq4tdNctaddctdL6e3i6R688+fN3z48ntz44nsnjR655R6p5R63kHseQe2+EfQ18+r9G/O1X0Hj6HfF0vn4++J83n9HhJ5J2585hqZRRzAAAAAq1Ld6uOnTfaxjlXTlJxhGIAAQAWt0JukRZEWAEWCAEFQBAAKAAACVFVBQAAoUsFubVShLVuRvXPWnTfLW726efWnTyeycHim8c8oAABKEoAuRq4pu81dunmur7u3zOmr9KeT0Vnze+Hy8+3zZnFpznEQAALRbU3vr1vPpOXS9OWJylkc4EAIAACtVSatiQBYSCFQBKACCFQVBUFQVBQAoAAAJUVQABasFsVQLFbuLXTXPW716cNdHbx+u8HgnTnyyiiARACwVBUGmaLKW5Vvpxur7vR8vv0vu4dNr8161nyR58gKtTV7bvPrrHa654xiWRygQAABFEUSqNSatgWEhAEApCVAAAAAAAAAAAsFQUAKACLBRQKFW5tVKBV1i111y1u9evDXR18ftz53hm8c8pYACRUFQVBUoBbmlSl1i16PZ83v2vvZTXxFcsK3bnp013sc+ZrEnGWGYAEAFEVUURQqaAokgSiJUAAAAAAAAAAAAAAAACwVKAoAJUVQBbUVpKBV1i111y1u9uvn6bPJ9Dz+eeVZiQCWQlgAAsFSlQWwVKa1z1XteZ31w1rrmY6zl0u+WZyiJzlgLEVKCkoCkVUVUus0hAgJFgAAFgEAAAAAWAAAFAAAAAAAVBQoAIsFFAqxWktBV1lXXfLfS9unn7V5eXv8XmmJZIBFkQAAFgLBbmlSiwbZbenGOfW6zJxlhAQAKCgpKtSqS3erjXbXR5ues85BlAQAQAAAAAAAAAAAAAAAFAAAAALBUoCgLCUUCrGmkosVrfPWr13y31ejhrrzfPz248MxYJRJZAAAAAFQVKUVECxAACgoFBVK1U1vt1vPv13bz8fo8PKZiZgkIAAAAAAAAAAAAAAAAAAAUAAAAABUoCgLCUUFtS0oLLWunLe3Xrw31u/F9Dy+aeeamJARZEAAAAAABQQAACqSgq1Kot6dLnr079Lz71muc8kmOVzyzJZCIAAAAAAAAAAAAAAAAAAAABQAAAAAFSgKAsJRSxbbFUVdY1XTfLp1va8+0eDHo4ebOVglGVkAAAAAChVZEAKoKKVNNVN679bz9G+mrLOWbvjz46muKcpIYkJAkAAAABQAAAAAAAAAAAAAAAAAUAAAABUoCgiy0CrFaS0sVrpy3t168d9b08P0PJ5ZwlmYBJUQAAACgoVp0vJXOCgoNVNOm7nrvv1ue1mbrnnGk4a52ZyzwzYZSEQCEAAAAAABQAAAAAAAAAAAAAAAAUAAAABUoCglS0FtubVFWy103z31vfM65fPz05+fMAlkRYAAKCg1NVt2enXiV5ci0W01e3S5767budzjL04c+VnXfkZnux5crcpyzc2QiRZZCEUAAUAAAAAFAAAAAAAAAAAAAAABQAAAAFCgLCUUsttS0sta6cum3Tv5+vS8fP7vF5ZmWSASWQAKLKKtOme/S+h1b18erwxLbo6Xv1ue91rVxngb4TnnNknJYZiBc2CWQgBAQAAAAFAAAABQAAAAAAAAAAAAAAAUAAAAsoCgVLYFtubVS1enPWnXpy6db28Pu8vCeeWc4BBEAqgos3pr28PZ30cWnz63wk6679rOsyu+fLFnTndHHHrZeOevOZ5Z3482RmCCWQAEBAhUoAAAFAAABQAAAAAAAAAAAAAAAAUAAABUoCrLYC1LooW51p03z31vfF1h4JrPDMBFkALKLLWumfV1vXV83TXNyc867zv1rTmt4OMjKcZWUbvO111wmm+dzzgQlhBAQAEQAFigAAAUAAAFAAAAAAAAAAAAAAABQAAACygKCUtSy2rLSy1vpy6dL168O9eHn15ebMAlkAUVdTpq9PXz6ejWPJ045kRxn//xAAkEAACAwABBAMBAQEBAAAAAAAAAQIREhAgQFBgITAxAxNBkP/aAAgBAQABBQL/AM6KKKKKK9vooooorpssssv2miiiiubLLLLL9sooyVzZZZZft1FGSubNFl+4UZMlcWaNF+40ZMlcWaLL9xoyZK4s0WX7jRRko+CzRov3KjJkos0aL9zoyZPgs0aL9zoUTPFjkX7pQomT8NDkX7pQomeNDkX7pQoijxoci/dKMiiUWORr3WhRK4chyL8dRRRRRRRRRRRRRRRRXlqFEUT8HIci/EUUUUZMmTJkyYMGDJkyZMmTJkyYMGTBnydCiUWOQ34WiijJkyZMGTJRXotCiKPDkORfgqKMmTJkyZK7Wy/K0KJRY5F+BooyZMmTJX12WaNGxfJJ0aNGjRoj8jdGjRo0aI2xujRo34xIUT8GxyL7+ijJkyZK+qzRoXyN0nI0WWWQVjdKUr6YRJOiUr6YQJSolK+b8Uoiifg5Dl31FGTIoGSvossfwaNGjRZFWfinLphGz8U5X0wiSdEnfQkQgSnQ30JX4ehREj8HIvvaKFEURRK+izRo0J2L4P6MvoirIql/SXShf0SUp30p0f6sbvoRBxRL+hfRGNiSj4WhRKLHIb+2jLMM/wAzBgwjKMowjCMH+ZgwZMmRRMldd8SkaNFl8QRJ0N9MZUP+jZfcQgNqJKV+DoUT8GxyL+uhQMFLiyyyyyyyyyyyyyyz467NDkaIDJPpgj8U33yRCBKdDfgkhRPwchy+uhQKXFl9lZZo0aLGMvhEfz+jH0Igj+jH3sY2JKJOfgkhRPwchy+qhRKXeWWXxSHAXwP+jG+n+aH8KT71C/okpTvwKQon4OQ39VGfB2Xw4jj0IU0lKd+fSFE/ByG/qoS5svwdifDiONegpCifg5Df1pc34ixPhwGq+yiiiiiivF0KJ+DkN/Wl4+yz9HAoooyZMmDBgwYMGDBgwYMGDBgyZKK8DQo8Njf2V5JPjJgyUV2VGTA4DiUV3iiUNjfoSYnxZo0bNmzZs2bNmzZs2bNmzRfS4jgOJXcKJRY5fbXmEyyRZZZf2WWWaNGxTNdDiOI12iQlw5ekJ8SjY+0ssUhTFLlxHErsEhLhsv0tMkrGq7dSFMUuGiURr7aFHhsb9OTGrGq7hSIyE+JRGvrSKGxv1FMasaruLIyE74lH6UhLhy9UTJKxqu5jIi7+lLhsv1ZEo2PuYsT6kihsb9YQice5RCXRQlw362uJx7mL5S4bL9dTP0kq7lISLG/YESVp9y321D9LQia7hvtUhRH8D9MR+klXiqEhRPwm/TkTVj8QkKIlxNj9OXE14ahIUSuJMk/UESVp+ESFES5ciT9RQia8FQkJctjkN+pomrXgEhIS5chyG/VFxNfPfJCiJcNjY36uj+i+Oyj9SQkJcXwxor1dH/JdlBfSkJCXDY2aFIslQ36shH9F2KILrSEhLixsbG+b9ZRNfH3oihdSQkJcNjY368j/AJL70QQ+lISEuGxsb9fQj+n790UIm+hIS6Ghoor19H9PuiiKJMk+EhIS4bGzRo0Wj4MmBx9ciS/H9iILiTGJCQuGxsvoss0bJSv1xH/Jfv1IihEmN8IXDH7MuJ/v1RIjJc//xAAeEQEAAgIDAAMAAAAAAAAAAAARAFABECBAYDCAkP/aAAgBAwEBPwH8VjTdF+9QhCkNPSIVBp6BeHNu3WaZvXzpD4iFqxjGMYxjxL5++WfIsfWZ6B7bOv/EACURAAIDAAAGAgMBAQAAAAAAAAABAhESECAhMDFQA0ATIlFhcP/aAAgBAgEBPwH/AJxRRkyZ9pRkyZMnQ6FmjRo16+jJgyUi0aNGi/ZUYZgyi0aNmi/Z0KDMGUWkbNl+1oUGKBSRpDma9tQoMUDohzHNl+2oUGKB0Q5jmy/bqIvjKSHNDmy/pUUUZMmTDMMwzJkyV9mhQYoI0kP5By79FGTDMGUfqWjSNGjTNM0zTNM0zRr66QvjKSHMc2+9RQoMwfqWjRfJlmWUZKRlCRSKRRkz9VRsUC0h/IOXdoUGZP1NGuNGSkKuGzb4N0aErLHIQug5Fiv6ahYoJDkkOZfPRlmWUUUKBSRo0+KRSLRouupZZaSJSvgnRvjpjd8FKhyvgojf0KFAUUhzQ53yqLPxmEZidDpx6FIyjJgopFovoPoixH+EnfeSsSSHLv0KBlIcxyvkSFA6I0aLLLLLLLLNGi+GUx/GO1xj0HLvqVDd99QsykOY5XyJWKJZZfessvg4DjXLRRkyZMlFfTULFFIcxyvlUSy/p2WJnkcCkfqWizRo0aNGi0fqZHBld1RsUEhzrwOV8qQuhf2ExMcbKSLiaRo2bNmzSLR0MnVF/wBM34HHsqIof0ckhzvmS+4mJlWSjXasU2WmUX/SUeaiMC1ElO+dffTPJKNdxSo6M8GU+SMLKUSXyF+oTPJONd1PXQ8cEhQ/o514HL1aY+pKNdxHkjA6RJTv1yZJWNdxMlP+DfZUSkhv0iEycfq0KA5V4JP0yZ5JKvpqJSQ3ZXqEz5Fa+jRGA5V4Ks6IlK/ULhJU+0lyqIkkXYokh+qR8i7KEuNEYl0VZ0RsfyDfqkPqh9iCG+CRGJZQ5F+tQia686EqQkJCjR5OiPJlH4xxr1sT5FzwjwchKuDdDZZpm2N362JPxzRR/hPp04f/xAAZEAEAAgMAAAAAAAAAAAAAAAAhAHBgsMD/2gAIAQEABj8C2lLfJfrDPDhmP//EACMQAAMAAQQDAQEBAQEAAAAAAAABERAgITBAMVBgQWFRcZD/2gAIAQEAAT8h/wDN+EJohCfZnQms6I2Nir6w0JqdEbEauUpfnpwwmCzYjYgZedS/VQmCKwxFSxYeKl+shCxBCTZEjDwUv1sIJxBCEVIajDxUv1sIIIIyjZDUYeKl+umCcRSmwaoZYYpeN/RwgmEEZRCGGGaX6+EE4ihEGqGGGL9hCCfAkRshqsLcbL9hCCfCkRsGiwtyl7sIQhCEIQhCEIQhMT4GEE+FQbIaYW5S92EIQnyEFksSGiwtyl7MJ8vBBNhhDVYWzGy9edaYhCEIQhCE9zCCd4Uq8lSwsYxfTQhCEITjH+9fE9pBCuHYIWFsy+ihCEJwG1wcckkkk68n7HCCd4UqGiwtKXvwhCaGgv5EVmwSQRfBwQpg2RDC6L3YQhMqCCKKKQki56ioqLRtIggqKX2MEzwJUNFhbsvdhCCCKCKKKQjiqIJJzOxFn/7P+sEe5+Bajt6UQELivWUGvDEErxgdF7cIQQRQRRRSkXBUSNBl3hH9B5dH6hBWFKURfdiVKClwtz9AhdsCl9SgkUwbYDBvtwmCKCxEokJrgVeB4GWX/WVjGwWY2XNBsVA3lH7sSo1i4RRkN2K2Ia3uXL229NBVhSirwwN2XnhCEIQhCYhCCC0RUpFqo1GoywxhYPxGKUpRgPxQ3om7mxhxb0WGxtB7bl0Fn9FPYOtDwg39JBVgSLyNVgoXjhX+C/yECwzqKCctFiCwUgk1ziDGGHiW5+5IWen8aP4Q61Uuq6qXCEiu7EI/0SCd4EkErAxeGCdjGJP0SCpfnOgLwIKamg8FhK6x4jeKXNXgux91jewlKhewPb3L6CDXgiECg2XggnZ/oJBV+ZKUpSlKUpSlKUpS4IoLIoobFN7FgiNoSsmiKg3WublDnFtZfYNl78K4NsCg3wpmf6iQUpSlKUpSlKUpSlKUpSlKUpcEUKNx/gfxPwbDH5ehFWOFmPrTUyu5tBbji334VwbYDWXF1pmJF5Nl4KUpSlL0KUpSlKUpRMQQ2fkv4GLR5bk8vI7+RsfZmm4vchXBtgNZeFMxK8lLkpezSlKUpSiwKmLY74BCuDbAay8KVP8AU8FGL6GlKUpRYHnyW8DdKEIQhCcACEIQhPSQVYNsBrLxiUKNl9LSlKUogg0h/lhRZWdfwf8APJgdhhlsN8IQeudaCrBEiI1l4kqIUb9XSlExPAmQxISSQToREjUeQtxidpLAkRHC3xpU8Dfr6JiYmJ46FIIGuD5PA0UhIlKstIQ8yy11ksCRDRYG+RCwvskxMTE8CoR/g2KyUpSlKUpSlyWJhFYKRiaeGkyvjHEa6UKkBtLA3ypF9rRMTE8CZBsI0+lS4JxqwIeGqX8Y2JzQph2WF0XlShfcJiYmJ4EoOYfUomMWJTwh44E5FWDZYaF5lt7lYTExMTwLQe3WomQwoY98U+JLCkQhFS63rR496mJiYngWhcPrUWAviUKERtLA3zoXv0xMTE8CULMPrJm8RcCWHZYXXySYmJiYxIJMvqp47LSlhSIiVL8mhMTExhiyqGsPS+i2igqIFSwt/LITExMYT2P2H2IPCWHZYXRfmUxMTxNRC7W8PmQmUIDRFS9SD+HTEJjYhY8PrbLC304JCOwY/h0xMYY/dDHpfQRUvTmUSBqxjy/hEITHPCF3qYKs81BZzDH8QhCY5IIPDy+ddJLQz4JobD0P4ZCGFuibHrfKuhBVnlGEpF2Mfwy0IQhD4hIMeh8y50tLLcJFx4eX8ShDG4mxj1PtLL0piObbw/jUIQ+AaHh9BcC0JaXW5opbyx/ELQhCGFuiAY8seHxpalpSz0NLreh/ALnQhDlAx9FN+FLQelBwN0Rv9GjYeh/FrShDjVCR5eXxrhEtDnjK7HhSMZUUeX8ghCwY3hj0PgQsLrJoPSg8voUpY38itCEIcsGPiQtDeFi0paDPGg1vW9D+QQhh7hI8vhQsLXgeLQlo8bn0GiFkSYPkWLYtAlm0hsYwaNxsTU8P2i6S4VoQhDi7UY8vUhCKPFAoxaDPGgyKQoRhoMQHpfyaELBbietCEITD4WNsmmh3lcLFgZ56n8gsoQsXuwm4fIkixWwuTDD4Hrfw64ULCELBeMD4UeQux4DDx//aAAwDAQACAAMAAAAQ8888888888888888888888888888888888888888888888888+88888888888888888++++++++++++++++++++++8++++8+++++88+8888888888844wwwwgAAAIM8888888888888888888888888888888888888888888844w0AAMCyCe84z5L11z88888888888888888888888888888888888888wyyyOCCC6yyzHVhUs4McmUQHz88888888888++y6+yyyyyyCCyCCCCCCCCCCCCKG+OOO+D9XZmcf1gaHrrfwiCGC8886yyyyyCCCCCCCCCCCCCCCCCCCCCCCKCOOe+2yoJdogTN9mTXNyeu2KSCCAAACCCCCCCCC+CCCCCCCCCCCCCCCCCCGOu+FFNt9/Rr57TV2/f8e+iC+++qmmCCCCCCCCCCCCCCCCCCCGGGCCmiKAABBBBBFd9++z/UzwpEHt/wDeAvvvvvvvjsstsuutvggggggggggoggkkgAAAAAQQQQQQTvvutZZv/rZpbfvvvffPPj/vvvr/AL//AP8A/wD/ACCCCCCCCiKaCCAAABBBBBBBCCCO++5xPE6oE2Bte++++95h01tBF99tNBxxxxxxBzCCCKCCSiBAABBBBBBCCCCKOO95r4v6WuBhN9++eyyOOy9Hi3/JFz93hOEMMGK3xSCSCCCAAABBBBBCCCCCG+991Fry618TBBRyyyGK++i/pXxmkrOaTtf9s+OOudu9CSCCCAAABBBBCCCCGe+953URVoGpjBBBBNN+6B9J7lo16xNs8+y28e3V5XbpU1xCCSCAAABBBBCCCCe+957A4Hxsf/8A/ffcdfeQ394D1l/gPMq6bi3dPtwysMtqu1ggggggAAQQQQgghvvebcovIb/v++42XvDFrsj5FTgNsGRAOIEUbmUTEYyh+rDDRfkjggAAQQQQghvvebYciNMYz9HI9JZ/Xa5wYXoNqWAjt2g4ncsa0wzz7jTTfXbIjyggAAQQQggnvebZUHkEQx4DwSGb4UwswLUdZDux5sChy73eggwzx08/vfffct7fQgAAQQQgjvvdbXNHpzw/M4d/H8tssss9v8dHGBCdvV2S18/8fc88/RS7e1vfffQAAAQQQhnvc3jiir/fb6aXNpznrvLPPvPjrr898bPJdCy6SIZ/4YAMb9UA3j+/ffQAQQQhvf2jBGL/AH33luiY77z7t/8A/wDn/wD/AD++eu7a68e78dXcR/RdNRXSc1UrfnzxBBBCe5okaSv9999jSue86fzNN/8A/vvvvzTdvt/vjGubOYnXv+cceWcfaRbrnMTPQQhvdY8CTffffffdnvF9zfvv/wD/AP8A/wD/AP8Avvvvzfv/AL6zLxrJVi9l37ra54+MFAwDwI72pLf3333333u7x83/AO//APffffffffff/wD/AO+/v+3+sB8sG12P9pGOOOayODz1M9uwi0d9++yxxzd8E+//APffffffffffffffff8A/wC+/wD/AP7wjSxZtm21b777743X5sIUKr/377qZ73WfvX/333XLLIJLJLb733333333/wC+/v8AvviPNqu1vSdvgklvrWZg5bffvvumuYxm6a/fesggggggggggktvvvfffffff/vr/AL7wkUAF8f1H6oIJLb3nPmKb76ZbEtXcU2b6IIEEEEEIIIIIIILL773333333/76/f7zLiMXl2na4IIILX38Ib7qamdQSCuNJ3kEEEEEEEEEIIIIIIJL773333333/76/wCuM0o4tP1R+KCCGe+zO+6CBrBhA14Jtu6CCCAAABBBBCCCCCCCS+++999999/+/wC9/krbdW3afrghnvp8Punu4HlmGDw2sfggggiggAAQQQQgggggglvvvvffffff/v8A76hVDCke1b4J76acLZ30IuZ5369l354IIIJIYIoAEEEEIIIIIIJb77733333376//pLmMXpUH7766kTznU/xTWwN9/fnoIIIIIIIIKIAEEEIIIIIIILb77733333/wC+++sclDB9p++6eJrxo8OZPSJi/n+hCCGKCCCCCSGAABBBCCCCCCCC2+++99999/8AqVzN2DLCadvrrVxv6xEvHCbR11aqggvPGggggggogAQQQQgggggggtvvvfffff8A7/qpLyo8ulb5VLwAz//EAB0RAAMAAgMBAQAAAAAAAAAAAAABERAgMEBQIXD/2gAIAQMBAT8Q/OYQhPVhCEzSlKX0IQmKUpfUhCHwpS+rCExS+ZOOEPhSl9eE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'
    Fireball = '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAUEBAQEAwUEBAQGBQUGCA0ICAcHCBALDAkNExAUExIQEhIUFx0ZFBYcFhISGiMaHB4fISEhFBkkJyQgJh0gISD/2wBDAQUGBggHCA8ICA8gFRIVICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICD/wgARCAFYAYADASIAAhEBAxEB/8QAGwAAAgMBAQEAAAAAAAAAAAAAAAECAwUEBgf/xAAaAQACAwEBAAAAAAAAAAAAAAAAAQIDBAUG/9oADAMBAAIQAxAAAAH42DjIBgAJikgQDHKMlKU4zhZO6q6u7uOh5OrzvSjF8ndHSpvfFomfXk83oabaMOO7mW009VPXGxYupjWUclVte/jQ6+WLUqJ1zqLKrGa2T359OqpNacImnETQpMEyStUomnx12y5raW4gTpcozTldV016C5dNOnv6+fS5/Zndbr4tGNfouozq9CiUqei3urhh8HoM6583R3Tg/L43qPPdLJk1dVXR4q4+3mlGiM425YgpRlFIQA0gGhAKTTTd1E4y9Ji0xqvUGrqAGDlGalb1cvRTq6Ojlvp16mvjbXO6236Dz27yqoc+7yrPkcupzLUup9qqyefR6HLFo0cud+Nha+d16syrqp3c7krvrtz8cLa7scFKMoJA4oBoBCAGpARkxASEAADbUk3ONkZztq6a7rOiHTRt7Nzh9LyevX359+SfsLOPZu4OHxb3Pn0c2i77s/FTrZTedka1GPp+NyfSZvXsxuX0GVqoy6+h6efmV3VaMNUZxnXFNOKBOIAIAYxNNiEMAbAG5KScra7IWS6uforv6uijozdDR9d473nK24y0OGvTvep8X6dcvV5efjvx7kvN9kzt4r7KJeao0c+nqZvNq1S1YuTtZO2ODydvH1fPUV3VW5qoWQnXBSjKKAcUAAA0AIYmMaY2005SUoylZC2Fk7jpp02XLpz7uj3vi/cczRe9Z58mHwdXnXv3rsPTD1lnLwy5e9PzvRpjved2rtdHjOD1uByuz5vF9Hh69XnuTt5Ov56im+q2iquyE661KMoRGmgASGAgGhppjTTc42KcpanDRprthe43aPFr5Ood09fDvv7ebqwR9BOnmrw8WJu2mzN9A+23Hw5/oPNRlydfndWzb6GFlVeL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'
    FireballGround = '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'
}
# END LOOK PICTURES
$script:LookOn = $false
$script:LookFilling = $false
$script:LookImages = @{}
$script:LookGround = @{ Key = ''; Image = $null }
$script:StatusKind = 'info'

function ConvertTo-Color {
    param([string]$Hex)
    return [System.Drawing.Color]::FromArgb([Convert]::ToInt32($Hex.Substring(0, 2), 16), [Convert]::ToInt32($Hex.Substring(2, 2), 16), [Convert]::ToInt32($Hex.Substring(4, 2), 16))
}

# The same colors as the web app's look.css. Good, Warn and Bad mean the same with every robot, so they are the same.
function Get-LookColors {
    param([string]$Robot)
    $hex = @{
        Back = '000000'; Text = 'F3F4F6'; Good = '3FD68B'; Warn = 'FFD84A'; Bad = 'FF5C74'; Idle = '858A94'
        Disabled = '202226'; DisabledText = '9599A1'; Plan = 'C2570C'; Act = '7062DC'
    }
    $own = @{
        Meteor = @{ Accent = 'A6DDF2'; AccentHover = 'C2E9F8'; AccentDown = '86C4DC'; Fill = 'BFE8F7'; FillTop = 'E4F6FD'; FillLow = '9FD3E8'; OnFill = '06151C'; HeaderBack = '0C1114'; Line = '24303A'; Border = '3A4A55'; Control = '1C262C'; SecHover = '26333B'; SecDown = '141C21'; SegOn = '24313A'; Muted = '9CADB6'; PickHot = '2A3842' }
        Chronos = @{ Accent = 'BE96FF'; AccentHover = 'D2B6FF'; AccentDown = 'A277EC'; Fill = '7A35EE'; FillTop = '8F4CFF'; FillLow = '6722D8'; OnFill = 'FFFFFF'; HeaderBack = '0B0713'; Line = '2A1D42'; Border = '45316B'; Control = '20143A'; SecHover = '2C1C50'; SecDown = '150D27'; SegOn = '2E1C54'; Muted = 'A99DBE'; PickHot = '35225E' }
        Fireball = @{ Accent = 'FFA24A'; AccentHover = 'FFBA78'; AccentDown = 'E08430'; Fill = 'FF8A1E'; FillTop = 'FFB347'; FillLow = 'FA6A08'; OnFill = '1D0A00'; HeaderBack = '110A07'; Line = '3A2418'; Border = '5A3A28'; Control = '2C1B12'; SecHover = '3A2418'; SecDown = '1C110B'; SegOn = '41261A'; Muted = 'BBA698'; PickHot = '4A2C1E' }
    }[$Robot]
    $out = @{}
    foreach ($set in @($hex, $own)) { foreach ($k in @($set.Keys)) { $out[$k] = ConvertTo-Color $set[$k] } }
    $out.OnAccent = $out.OnFill
    $out.LogBack = $out.HeaderBack
    $out.PickBack = $out.Control
    return $out
}

# The Route Map drawing keeps its own colors with every robot; the looks are dark, so these are its dark ones.
function Get-DarkMapColors {
    $hex = @{
        Back = '1E1E1E'; HeaderBack = '171717'; Line = '2A2A2A'; Border = '6E6E73'; Text = 'E8E8EA'; Muted = '9A9EA6'; Idle = '8F95A0'; Accent = '7A98FF'
        Good = '3FD68B'; Warn = 'FFD84A'; Bad = 'FF5C74'; Plan = 'C2570C'; Act = '7062DC'
    }
    $out = @{}
    foreach ($k in @($hex.Keys)) { $out[$k] = ConvertTo-Color $hex[$k] }
    return $out
}

function Get-LookPicture {
    param([string]$Name)
    if (-not $script:LookImages.ContainsKey($Name)) {
        $script:LookImages[$Name] = $null
        try {
            if ($script:LookPictures[$Name]) {
                # The picture is copied, so the stream it came from does not have to stay open.
                $ms = New-Object System.IO.MemoryStream(, [Convert]::FromBase64String([string]$script:LookPictures[$Name]))
                $raw = [System.Drawing.Image]::FromStream($ms)
                $script:LookImages[$Name] = New-Object System.Drawing.Bitmap($raw)
                $raw.Dispose(); $ms.Dispose()
            }
        } catch { $script:LookImages[$Name] = $null }
    }
    return $script:LookImages[$Name]
}

function Get-LookFile { return (Join-Path (Split-Path $script:SelectedFile -Parent) 'look.json') }

# On unless this computer switched it off. A missing or damaged file is on.
function Read-LookPick {
    try {
        $path = Get-LookFile
        if (Test-Path -LiteralPath $path) { if (([System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json).on -eq $false) { return $false } }
    } catch { }
    return $true
}

function Save-LookPick {
    param([bool]$On)
    $path = Get-LookFile
    $tmp = $path + '.tmp'
    [System.IO.File]::WriteAllText($tmp, (@{ on = $On } | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

function New-RoundPath {
    param($R, [int]$Radius)
    $d = [math]::Min(2 * $Radius, [math]::Min($R.Width, $R.Height))
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $p.AddArc($R.Left, $R.Top, $d, $d, 180, 90)
    $p.AddArc(($R.Right - $d), $R.Top, $d, $d, 270, 90)
    $p.AddArc(($R.Right - $d), ($R.Bottom - $d), $d, $d, 0, 90)
    $p.AddArc($R.Left, ($R.Bottom - $d), $d, $d, 90, 90)
    $p.CloseFigure()
    return $p
}

# Whether the usual dotted outline should show: only once someone uses the keyboard, as Windows does it.
function Test-FocusCue {
    param($Button)
    if (-not $Button.Focused) { return $false }
    try { return [bool]([System.Windows.Forms.Control].GetProperty('ShowFocusCues', [System.Reflection.BindingFlags]'Instance,NonPublic').GetValue($Button, $null)) } catch { return $true }
}

# Draws a button over the plain one while a look is on.
function Show-ButtonFace {
    param($Button, $G)
    if (-not $script:LookOn) { return }
    $c = $script:Colors
    $r = $Button.ClientRectangle
    if (($r.Width -lt 4) -or ($r.Height -lt 4)) { return }
    if ($Button.Name -ceq 'robot') { Show-RobotBanner $Button $G; return }
    $hot = $Button.Enabled -and $r.Contains($Button.PointToClient([System.Windows.Forms.Cursor]::Position))
    $down = $hot -and $Button.Capture
    $primary = ([string]$Button.Tag -eq 'primary')
    $segOn = ([string]$Button.Tag -eq 'segment') -and ($Button.BackColor.ToArgb() -eq $c.Accent.ToArgb())
    $text = $c.Text
    if ($primary) { $text = $c.OnFill }
    if (-not $Button.Enabled) { $text = $c.DisabledText }
    $res = New-Object System.Collections.Generic.List[object]
    try {
        [System.Windows.Forms.ButtonRenderer]::DrawParentBackground($G, $r, $Button)
        $G.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $body = New-Object System.Drawing.Rectangle(0, 0, ($r.Width - 1), ($r.Height - 1))
        $radius = [int][math]::Ceiling($r.Height / 2)
        $path = New-RoundPath $body $radius
        $res.Add($path)
        if ($primary -and $Button.Enabled) {
            $top = $c.FillTop; $low = $c.FillLow
            if ($down) { $top = $c.FillLow }
            $brush = New-Object System.Drawing.Drawing2D.LinearGradientBrush((New-Object System.Drawing.Point(0, -1)), (New-Object System.Drawing.Point(0, ($r.Height + 1))), $top, $low)
        } else {
            $fill = $c.Control
            if ($primary) { $fill = $c.Disabled } elseif ($segOn) { $fill = $c.SegOn } elseif ($down) { $fill = $c.SecDown } elseif ($hot) { $fill = $c.SecHover }
            if ((-not $primary) -and (-not $Button.Enabled) -and (-not $segOn)) { $fill = $c.HeaderBack }
            $brush = New-Object System.Drawing.SolidBrush($fill)
        }
        $res.Add($brush)
        $G.FillPath($brush, $path)
        if (-not $primary) {
            $edge = $c.Line
            if ($segOn) { $edge = $c.Accent }
            $pen = New-Object System.Drawing.Pen($edge)
            $res.Add($pen)
            $G.DrawPath($pen, $path)
        }
        $flags = [System.Windows.Forms.TextFormatFlags]'HorizontalCenter, VerticalCenter, SingleLine, NoPrefix, EndEllipsis, PreserveGraphicsClipping'
        [System.Windows.Forms.TextRenderer]::DrawText($G, $Button.Text, $Button.Font, $r, $text, $flags)
        if (Test-FocusCue $Button) {
            $in = New-RoundPath (New-Object System.Drawing.Rectangle((Px 3), (Px 3), ($r.Width - 1 - 2 * (Px 3)), ($r.Height - 1 - 2 * (Px 3)))) ([math]::Max(1, $radius - (Px 3)))
            $res.Add($in)
            $fp = New-Object System.Drawing.Pen($text, [single](Px 1))
            $fp.DashStyle = [System.Drawing.Drawing2D.DashStyle]::Dot
            $res.Add($fp)
            $G.DrawPath($fp, $in)
        }
    } finally { foreach ($o in $res) { try { $o.Dispose() } catch { } } }
}

# One robot's button: its picture on the right, its name on the left, on the same black as the other two. The picture
# fades out before it reaches an edge, and the bar of light under the picked one belongs to its own button.
function Show-RobotBanner {
    param($Button, $G)
    $c = $script:Colors
    $r = $Button.ClientRectangle
    $on = ([string]$Button.Text -ceq $script:Robot)
    $res = New-Object System.Collections.Generic.List[object]
    try {
        [System.Windows.Forms.ButtonRenderer]::DrawParentBackground($G, $r, $Button)
        $G.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $path = New-RoundPath (New-Object System.Drawing.Rectangle(0, 0, ($r.Width - 1), ($r.Height - 1))) (Px 10)
        $res.Add($path)
        $G.FillPath([System.Drawing.Brushes]::Black, $path)
        $img = Get-LookPicture ([string]$Button.Text)
        if ($null -ne $img) {
            $state = $G.Save()
            $G.SetClip($path)
            $h = [int]($r.Height * 1.36)
            $w = [int]($h * $img.Width / $img.Height)
            $x = $r.Right - $w
            $y = [int](($r.Height * 0.5) - ($h * 0.43))
            $dim = 0.64
            if ($on) { $dim = 1.0 }
            if (-not $Button.Enabled) { $dim *= 0.5 }
            $m = New-Object System.Drawing.Imaging.ColorMatrix
            $m.Matrix00 = $dim; $m.Matrix11 = $dim; $m.Matrix22 = $dim
            $ia = New-Object System.Drawing.Imaging.ImageAttributes
            $res.Add($ia)
            $ia.SetColorMatrix($m)
            $G.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
            $G.DrawImage($img, (New-Object System.Drawing.Rectangle($x, $y, $w, $h)), 0, 0, $img.Width, $img.Height, [System.Drawing.GraphicsUnit]::Pixel, $ia)
            $clear = [System.Drawing.Color]::FromArgb(0, 0, 0, 0)
            $side = [int]($w * 0.26)
            $deep = [int]($r.Height * 0.24)
            # Left, right, top, bottom. Each starts one pixel outside, where the gradient would otherwise wrap round.
            foreach ($f in @(
                @((New-Object System.Drawing.Rectangle(($x - 1), 0, ($side + 1), $r.Height)), 0),
                @((New-Object System.Drawing.Rectangle(($r.Right - $side), 0, ($side + 1), $r.Height)), 180),
                @((New-Object System.Drawing.Rectangle(($x - 1), -1, ($w + 2), ($deep + 1))), 90),
                @((New-Object System.Drawing.Rectangle(($x - 1), ($r.Bottom - $deep), ($w + 2), ($deep + 1))), 270))) {
                $fb = New-Object System.Drawing.Drawing2D.LinearGradientBrush($f[0], [System.Drawing.Color]::Black, $clear, [single]$f[1])
                $fb.WrapMode = [System.Drawing.Drawing2D.WrapMode]::TileFlipXY
                $res.Add($fb)
                $G.FillRectangle($fb, $f[0])
            }
            $G.Restore($state)
            $G.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        }
        $edge = $c.Line
        if ($on) { $edge = $c.Accent }
        $pen = New-Object System.Drawing.Pen($edge)
        $res.Add($pen)
        $G.DrawPath($pen, $path)
        $font = $script:Fonts.Base
        $text = [System.Drawing.Color]::FromArgb(201, 204, 210)
        if ($on) { $font = $script:Fonts.Strong; $text = [System.Drawing.Color]::White }
        if (-not $Button.Enabled) { $text = $c.DisabledText }
        $flags = [System.Windows.Forms.TextFormatFlags]'Left, VerticalCenter, SingleLine, NoPrefix, EndEllipsis, PreserveGraphicsClipping, NoPadding'
        [System.Windows.Forms.TextRenderer]::DrawText($G, $Button.Text, $font, (New-Object System.Drawing.Rectangle((Px 14), 0, ($r.Width - (Px 14)), $r.Height)), $text, $flags)
        if ($on) {
            $barPath = New-RoundPath (New-Object System.Drawing.Rectangle((Px 14), ($r.Height - (Px 8)), ($r.Width - 1 - 2 * (Px 14)), (Px 3))) ([math]::Max(1, [int]((Px 3) / 2)))
            $bar = New-Object System.Drawing.SolidBrush($c.Fill)
            $res.Add($barPath); $res.Add($bar)
            $G.FillPath($bar, $barPath)
        }
        if (Test-FocusCue $Button) {
            $in = New-RoundPath (New-Object System.Drawing.Rectangle((Px 3), (Px 3), ($r.Width - 1 - 2 * (Px 3)), ($r.Height - 1 - 2 * (Px 3)))) (Px 7)
            $fp = New-Object System.Drawing.Pen([System.Drawing.Color]::White, [single](Px 1))
            $fp.DashStyle = [System.Drawing.Drawing2D.DashStyle]::Dot
            $res.Add($in); $res.Add($fp)
            $G.DrawPath($fp, $in)
        }
    } finally { foreach ($o in $res) { try { $o.Dispose() } catch { } } }
}

# Where the three robot buttons go with a look on: one width for all, the same whole-pixel gap twice, the first and
# the last in line with everything under them.
function Get-BannerBounds {
    param([int]$Left, [int]$Width, [int]$Top)
    $w = [int][math]::Floor(($Width - 2 * (Px 6)) / 3)
    if ((($Width - 3 * $w) % 2) -ne 0) { $w-- }
    $gap = [int](($Width - 3 * $w) / 2)
    return @(0, 1, 2 | ForEach-Object { New-Object System.Drawing.Rectangle(($Left + $_ * ($w + $gap)), $Top, $w, (Px 56)) })
}

# Cuts a control to a pill or a round-cornered box while a look is on. Radius 0 is a pill.
function Set-RoundRegion {
    param($Control, [int]$Radius = 0, [bool]$On = $script:LookOn)
    $was = $Control.Region
    if ($On -and ($Control.Width -gt 4) -and ($Control.Height -gt 4)) {
        if ($Radius -le 0) { $Radius = [int][math]::Ceiling($Control.Height / 2) }
        $p = New-RoundPath (New-Object System.Drawing.Rectangle(0, 0, $Control.Width, $Control.Height)) $Radius
        try { $Control.Region = New-Object System.Drawing.Region($p) } finally { $p.Dispose() }
    } elseif ($null -ne $was) { $Control.Region = $null }
    if ($null -ne $was) { $was.Dispose() }
}

# The picked robot's ground picture at the foot of the window, behind everything. Scaled once per size.
function Show-LookGround {
    param($G, $Size)
    if (-not $script:LookOn) { return }
    $img = Get-LookPicture ($script:Robot + 'Ground')
    if ($null -eq $img) { return }
    $w = [math]::Max($Size.Width, (Px 600))
    $h = [int]($w * $img.Height / $img.Width)
    $key = $script:Robot + ' ' + $w
    if ($script:LookGround.Key -cne $key) {
        $scaled = New-Object System.Drawing.Bitmap($w, $h, [System.Drawing.Imaging.PixelFormat]::Format32bppPArgb)
        $sg = [System.Drawing.Graphics]::FromImage($scaled)
        try { $sg.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic; $sg.DrawImage($img, 0, 0, $w, $h) } finally { $sg.Dispose() }
        if ($null -ne $script:LookGround.Image) { $script:LookGround.Image.Dispose() }
        $script:LookGround = @{ Key = $key; Image = $scaled }
    }
    $G.DrawImageUnscaled($script:LookGround.Image, [int](($Size.Width - $w) / 2), ($Size.Height - $h))
}

# Dark title bar and scroll bars where this Windows has them.
function Set-DarkFrame {
    param($Control, [bool]$On)
    try {
        if (-not $Control.IsHandleCreated) { return }
        if ($Control -is [System.Windows.Forms.Form]) {
            $v = [int]$On
            [void][Scourge.NativeMethods]::DwmSetWindowAttribute($Control.Handle, 20, [ref]$v, 4)
        } else {
            # A plain $null would arrive as an empty text, which means the old look without any theme.
            $none = [System.Management.Automation.Language.NullString]::Value
            if ($On) { [void][Scourge.NativeMethods]::SetWindowTheme($Control.Handle, 'DarkMode_Explorer', $none) }
            else { [void][Scourge.NativeMethods]::SetWindowTheme($Control.Handle, $none, $none) }
        }
    } catch { }
}

function Set-FieldLook {
    param($Box)
    if ($script:LookOn) {
        $Box.BackColor = $script:Colors.Control
        $Box.ForeColor = $script:Colors.Text
    } else {
        $Box.ResetBackColor()
        $Box.ResetForeColor()
    }
    Set-DarkFrame $Box $script:LookOn
}

# The column heads of a list are drawn by Windows, light, whatever the list's colors are.
function Show-ListHead {
    param($E)
    $c = $script:Colors
    $back = New-Object System.Drawing.SolidBrush($c.Control)
    $pen = New-Object System.Drawing.Pen($c.Line)
    try {
        $E.Graphics.FillRectangle($back, $E.Bounds)
        $E.Graphics.DrawLine($pen, $E.Bounds.Left, ($E.Bounds.Bottom - 1), $E.Bounds.Right, ($E.Bounds.Bottom - 1))
    } finally { $back.Dispose(); $pen.Dispose() }
    $flags = [System.Windows.Forms.TextFormatFlags]'VerticalCenter, SingleLine, NoPrefix, EndEllipsis'
    if ($E.Header.TextAlign -eq [System.Windows.Forms.HorizontalAlignment]::Right) { $flags = $flags -bor [System.Windows.Forms.TextFormatFlags]::Right }
    $r = New-Object System.Drawing.Rectangle(($E.Bounds.Left + (Px 4)), $E.Bounds.Top, ($E.Bounds.Width - 2 * (Px 4)), $E.Bounds.Height)
    [System.Windows.Forms.TextRenderer]::DrawText($E.Graphics, $E.Header.Text, $script:Fonts.Base, $r, $c.Muted, $flags)
}

# An error gets a dark red plate while a look is on, so no picture or color can hide it.
function Update-StatusLook {
    $st = $script:Ui.Status
    $pad = [System.Windows.Forms.Padding]::Empty
    $back = [System.Drawing.Color]::Transparent
    if ($script:LookOn -and ($script:StatusKind -eq 'error') -and $st.Text) {
        $pad = New-Object System.Windows.Forms.Padding((Px 10), (Px 7), (Px 10), (Px 7))
        $back = ConvertTo-Color '3A0A14'
        $st.ForeColor = [System.Drawing.Color]::White
    }
    if ($st.BackColor -ne $back) { $st.BackColor = $back }
    Set-RoundRegion $st (Px 10) ($back.A -eq 255)
    if ($st.Padding -ne $pad) { $st.Padding = $pad; Update-Layout }
}

# Windows draws the frame and arrow of a drop-down and the empty end of a list's column heads itself, always
# light. While a look is on, this paints over them right after Windows has. Without it they are just light.
$script:Overpaints = @{}
function Initialize-Overpaint {
    if ('Scourge.Overpaint' -as [type]) { return }
    Add-Type -ReferencedAssemblies 'System.Windows.Forms', 'System.Drawing' -TypeDefinition @'
namespace Scourge {
    public class Overpaint : System.Windows.Forms.NativeWindow {
        [System.Runtime.InteropServices.DllImport("user32.dll")] public static extern System.IntPtr SendMessage(System.IntPtr window, int message, System.IntPtr w, System.IntPtr l);
        [System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool GetClientRect(System.IntPtr window, out Box box);
        struct Box { public int Left, Top, Right, Bottom; }
        public System.Drawing.Color Fill, Edge, Ink;
        // A drop-down has From = -1. A list's heads: the empty end starts at From.
        public int From = -1;
        public int Arrow = 17;
        protected override void WndProc(ref System.Windows.Forms.Message m) {
            base.WndProc(ref m);
            if (m.Msg != 0x000F && m.Msg != 0x0317 && m.Msg != 0x0318) return;
            try {
                Box b;
                if (!GetClientRect(Handle, out b)) return;
                using (System.Drawing.Graphics g = m.Msg == 0x000F ? System.Drawing.Graphics.FromHwnd(Handle) : System.Drawing.Graphics.FromHdc(m.WParam))
                using (System.Drawing.SolidBrush fill = new System.Drawing.SolidBrush(Fill))
                using (System.Drawing.Pen edge = new System.Drawing.Pen(Edge)) {
                    if (From >= 0) {
                        if (b.Right > From) { g.FillRectangle(fill, From, 0, b.Right - From, b.Bottom); g.DrawLine(edge, From, b.Bottom - 1, b.Right, b.Bottom - 1); }
                        return;
                    }
                    g.FillRectangle(fill, b.Right - Arrow - 8, 1, Arrow + 7, b.Bottom - 2);
                    using (System.Drawing.Pen inner = new System.Drawing.Pen(Fill)) { g.DrawRectangle(inner, 0, 0, b.Right - 1, b.Bottom - 1); g.DrawRectangle(inner, 1, 1, b.Right - 3, b.Bottom - 3); }
                    g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
                    int d = b.Bottom - 1;
                    using (System.Drawing.Drawing2D.GraphicsPath pill = new System.Drawing.Drawing2D.GraphicsPath()) {
                        pill.AddArc(0, 0, d, d, 90, 180);
                        pill.AddArc(b.Right - 1 - d, 0, d, d, 270, 180);
                        pill.CloseFigure();
                        g.DrawPath(edge, pill);
                    }
                    using (System.Drawing.Pen ink = new System.Drawing.Pen(Ink, Arrow / 11f)) {
                        g.SmoothingMode = System.Drawing.Drawing2D.SmoothingMode.AntiAlias;
                        float x = b.Right - Arrow / 2f - 7, y = b.Bottom / 2f, k = Arrow / 4.5f;
                        g.DrawLines(ink, new System.Drawing.PointF[] { new System.Drawing.PointF(x - k, y - k / 2), new System.Drawing.PointF(x, y + k / 2), new System.Drawing.PointF(x + k, y - k / 2) });
                    }
                }
            } catch { }
        }
    }
}
'@
}

function Set-Overpaint {
    param($Control)
    try {
        $key = [System.Runtime.CompilerServices.RuntimeHelpers]::GetHashCode($Control)
        $op = $script:Overpaints[$key]
        if (-not $script:LookOn) {
            if ($null -ne $op) { $op.ReleaseHandle(); $script:Overpaints.Remove($key) }
            return
        }
        if (-not $Control.IsHandleCreated) { return }
        Initialize-Overpaint
        $handle = $Control.Handle
        $isList = ($Control -is [System.Windows.Forms.ListView])
        # LVM_GETHEADER: the column heads are a window of their own.
        if ($isList) { $handle = [Scourge.Overpaint]::SendMessage($handle, 0x101F, [IntPtr]::Zero, [IntPtr]::Zero) }
        if ($null -eq $op) { $op = New-Object Scourge.Overpaint; $script:Overpaints[$key] = $op }
        $op.Fill = $script:Colors.Control
        $op.Edge = $script:Colors.Line
        if (-not $isList) { $op.Edge = $script:Colors.Border }
        $op.Ink = $script:Colors.Muted
        $op.Arrow = [System.Windows.Forms.SystemInformation]::VerticalScrollBarWidth
        if ($isList) { $sum = 0; foreach ($col in $Control.Columns) { $sum += $col.Width }; $op.From = $sum }
        if ($op.Handle -ne $handle) {
            if ($op.Handle -ne [IntPtr]::Zero) { $op.ReleaseHandle() }
            $op.AssignHandle($handle)
        }
        $Control.Invalidate($true)
    } catch { }
}

# Recolors one control: whatever color it has now is looked up in the old palette and becomes the new
# palette's color of the same name. Labels that change color while the app runs (a status, a miss) keep their meaning.
function Update-ControlLook {
    param($Control, $Old)
    $c = $script:Colors
    $swap = {
        param($Color, $Names)
        foreach ($n in $Names) { if ($Old[$n].ToArgb() -eq $Color.ToArgb()) { return $c[$n] } }
        return $Color
    }
    if ($Control -is [System.Windows.Forms.Button]) {
        if ([string]$Control.Tag -eq 'segment') { Set-SegmentStyle $Control ($Control.BackColor.ToArgb() -eq $Old.Accent.ToArgb()) }
        elseif ([string]$Control.Tag -eq 'primary') {
            $Control.ForeColor = $c.OnAccent
            $Control.FlatAppearance.MouseOverBackColor = $c.AccentHover
            $Control.FlatAppearance.MouseDownBackColor = $c.AccentDown
            Update-ButtonLook $Control
        } else {
            $Control.ForeColor = $c.Text
            $Control.BackColor = $c.Back
            $Control.FlatAppearance.MouseOverBackColor = $c.SecHover
            $Control.FlatAppearance.MouseDownBackColor = $c.SecDown
            Update-ButtonLook $Control
        }
        $Control.Invalidate()
    } elseif ($Control -is [System.Windows.Forms.CheckBox]) {
        $Control.ForeColor = $c.Text
    } elseif ($Control -is [System.Windows.Forms.LinkLabel]) {
        $Control.LinkColor = $c.Accent
        $Control.ActiveLinkColor = $c.AccentDown
        if ($Control.DisabledLinkColor.ToArgb() -eq $Old.Idle.ToArgb()) { $Control.DisabledLinkColor = $c.Idle }
        if ($script:LookOn) { $Control.BackColor = [System.Drawing.Color]::Transparent } else { $Control.ResetBackColor() }
    } elseif ($Control -is [System.Windows.Forms.TextBox]) {
        Set-FieldLook $Control
    } elseif ($Control -is [System.Windows.Forms.ComboBox]) {
        Set-FieldLook $Control
        if ($script:LookOn) { $Control.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat } else { $Control.FlatStyle = [System.Windows.Forms.FlatStyle]::Standard }
        Set-Overpaint $Control
        # The route box writes its own text only with a look on, so the words keep clear of the round end.
        if ($Control -eq $script:Ui.MapRouteBox) {
            $height = $Control.ItemHeight
            if ($script:LookOn) { $Control.DrawMode = [System.Windows.Forms.DrawMode]::OwnerDrawFixed; $Control.ItemHeight = $height } else { $Control.DrawMode = [System.Windows.Forms.DrawMode]::Normal }
        }
        Set-RoundRegion $Control
    } elseif ($Control -is [System.Windows.Forms.ListView]) {
        $Control.OwnerDraw = $script:LookOn
        $Control.BackColor = $c.Back
        $Control.ForeColor = $c.Text
        foreach ($it in $Control.Items) { foreach ($sub in $it.SubItems) { $sub.ForeColor = & $swap $sub.ForeColor @('Text', 'Muted', 'Good', 'Warn', 'Bad'); $sub.BackColor = [System.Drawing.Color]::Empty } }
        Set-DarkFrame $Control $script:LookOn
        Set-Overpaint $Control
        # Windows keeps traces of the dark drawing in a list (cut words, gaps in the picked row), so it starts afresh.
        # That must not count as a click on the picked run.
        if ((-not $script:LookOn) -and $Control.IsHandleCreated) {
            $filling = $script:MapFilling
            $script:MapFilling = $true
            try { [void][System.Windows.Forms.Control].GetMethod('RecreateHandle', [System.Reflection.BindingFlags]'Instance,NonPublic').Invoke($Control, $null) } catch { } finally { $script:MapFilling = $filling }
        }
    } elseif ($Control -is [System.Windows.Forms.Label]) {
        $Control.ForeColor = & $swap $Control.ForeColor @('Text', 'Muted', 'Accent', 'Good', 'Warn', 'Bad', 'Idle')
        if ($Control.BackColor.A -eq 255) { $Control.BackColor = & $swap $Control.BackColor @('Line') }
    }
    foreach ($child in $Control.Controls) { Update-ControlLook $child $Old }
}

# Puts the picked robot's look on, or takes it off again.
function Set-Look {
    param([bool]$On, [switch]$Save)
    $ui = $script:Ui
    $old = $script:Colors.Clone()
    $oldDot = $ui.Dot.Tag
    $script:LookOn = $On
    $new = $script:PlainColors
    $map = $script:PlainColors
    if ($On) { $new = Get-LookColors $script:Robot; $map = Get-DarkMapColors }
    foreach ($k in @($new.Keys)) { $script:Colors[$k] = $new[$k] }
    foreach ($k in @($map.Keys)) { $script:MapColors[$k] = $map[$k] }
    $c = $script:Colors
    $form = $ui.Form
    $form.SuspendLayout()
    try {
        Set-DoubleBuffered $form
        $form.BackColor = $c.Back
        $form.ForeColor = $c.Text
        foreach ($ctl in $form.Controls) { Update-ControlLook $ctl $old }
        $ui.Header.BackColor = $c.HeaderBack
        $ui.MapCanvas.BackColor = $script:MapColors.HeaderBack
        $ui.Log.BackColor = $c.LogBack
        if ($On) { $ui.Dot.BackColor = [System.Drawing.Color]::Transparent } else { $ui.Dot.BackColor = $c.Back }
        foreach ($n in 'Good', 'Warn', 'Idle') { if ($oldDot.ToArgb() -eq $old[$n].ToArgb()) { $ui.Dot.Tag = $c[$n] } }
        $color = $c.Text
        if ($script:StatusKind -eq 'success') { $color = $c.Good } elseif ($script:StatusKind -eq 'error') { $color = $c.Bad } elseif ($script:StatusKind -eq 'working') { $color = $c.Muted }
        $ui.Status.ForeColor = $color
        Update-StatusLook
        $script:LookFilling = $true
        try { $ui.LookSwitch.Checked = $On } finally { $script:LookFilling = $false }
    } finally { $form.ResumeLayout($false) }
    Update-Layout
    Set-DarkFrame $form $On
    $form.Invalidate($true)
    if ($Save) { try { Save-LookPick $On } catch { Add-LogText ('Could not remember the Robot Themes switch: ' + $_.Exception.Message) } }
}

# At the start of the app. A look that can't be put on must not stop the app: the plain window is used.
function Start-Look { if (Read-LookPick) { Show-Look } }

function Show-Look {
    try { Set-Look $true } catch {
        $why = $_.Exception.Message
        $script:LookOn = $false
        try { Set-Look $false } catch { }
        Add-LogText ('The robot themes could not be shown, so the plain window is used: ' + $why)
    }
}

function New-Label {
    param([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H, $Font, $Color)
    $l = New-Object System.Windows.Forms.Label
    $l.AutoSize = $false
    $l.Text = $Text
    $l.Location = New-Object System.Drawing.Point($X, $Y)
    $l.Size = New-Object System.Drawing.Size($W, $H)
    $l.Font = $Font
    $l.ForeColor = $Color
    $l.BackColor = [System.Drawing.Color]::Transparent
    $l.AutoEllipsis = $true
    # Labels show names people type, like "R&D auton"; "&" must show as itself, not underline the next letter.
    $l.UseMnemonic = $false
    return $l
}

function New-Line {
    param([int]$X, [int]$Y, [int]$W)
    $l = New-Object System.Windows.Forms.Label
    $l.AutoSize = $false
    $l.Location = New-Object System.Drawing.Point($X, $Y)
    $l.Size = New-Object System.Drawing.Size($W, 1)
    $l.BackColor = $script:Colors.Line
    return $l
}

# Paints a button for its current state (normal or disabled).
function Update-ButtonLook {
    param($Button)
    $c = $script:Colors
    if ($Button.Tag -eq 'primary') {
        if ($Button.Enabled) { $Button.BackColor = $c.Accent } else { $Button.BackColor = $c.Disabled }
    } else {
        if ($Button.Enabled) { $Button.FlatAppearance.BorderColor = $c.Border } else { $Button.FlatAppearance.BorderColor = $c.Line }
    }
}

function New-FlatButton {
    param([string]$Text, [int]$X, [int]$Y, [int]$W, [int]$H, [bool]$Primary)
    $c = $script:Colors
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.Location = New-Object System.Drawing.Point($X, $Y)
    $b.Size = New-Object System.Drawing.Size($W, $H)
    $b.FlatStyle = [System.Windows.Forms.FlatStyle]::Flat
    $b.UseVisualStyleBackColor = $false
    $b.Cursor = [System.Windows.Forms.Cursors]::Hand
    if ($Primary) {
        $b.Tag = 'primary'
        $b.Font = $script:Fonts.Button
        $b.ForeColor = $c.OnAccent
        $b.FlatAppearance.BorderSize = 0
        $b.FlatAppearance.MouseOverBackColor = $c.AccentHover
        $b.FlatAppearance.MouseDownBackColor = $c.AccentDown
    } else {
        $b.Tag = 'secondary'
        $b.Font = $script:Fonts.Base
        $b.ForeColor = $c.Text
        $b.BackColor = $c.Back
        $b.FlatAppearance.BorderSize = 1
        $b.FlatAppearance.MouseOverBackColor = $c.SecHover
        $b.FlatAppearance.MouseDownBackColor = $c.SecDown
    }
    Update-ButtonLook $b
    $b.Add_EnabledChanged({ param($s, $e) Update-ButtonLook $s })
    $b.Add_Paint({ param($s, $e) try { Show-ButtonFace $s $e.Graphics } catch { } })
    return $b
}

# A small rounded "S" tile used as the window icon.
function New-AppIcon {
    $size = 32
    $bmp = New-Object System.Drawing.Bitmap($size, $size)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = 14
    $e = $size - 1
    $path.AddArc(0, 0, $d, $d, 180, 90)
    $path.AddArc($e - $d, 0, $d, $d, 270, 90)
    $path.AddArc($e - $d, $e - $d, $d, $d, 0, 90)
    $path.AddArc(0, $e - $d, $d, $d, 90, 90)
    $path.CloseFigure()
    $brush = New-Object System.Drawing.SolidBrush($script:Colors.Accent)
    $g.FillPath($brush, $path)
    $font = New-Object System.Drawing.Font('Segoe UI Semibold', 17, [System.Drawing.FontStyle]::Regular, [System.Drawing.GraphicsUnit]::Pixel)
    $fmt = New-Object System.Drawing.StringFormat
    $fmt.Alignment = [System.Drawing.StringAlignment]::Center
    $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
    $g.DrawString('S', $font, [System.Drawing.Brushes]::White, (New-Object System.Drawing.RectangleF(0, 0, $size, $size)), $fmt)
    $g.Dispose(); $brush.Dispose(); $font.Dispose(); $fmt.Dispose(); $path.Dispose()
    return [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

# ---------------------------------------------------------------------------
# The window. All controls are stored in $script:Ui so other functions can
# reach them. New-MainForm only creates the controls; Update-Layout (below)
# decides where each one goes, top to bottom:
#   header
#   ROBOT CODE: build title + Get latest code button, build details,
#               newer-code notice (only when there is one)
#   UPLOAD:     slot + program name, name problem message (only when needed),
#               big upload button
#   brain connection indicator
#   status line (only when it has text)
#   Show details link, then the raw PROS log (only when expanded)
# Hidden items take no space, and the window height always fits the content.
# ---------------------------------------------------------------------------
$script:Ui = @{}
$script:Scale = 1.0
$script:NoticeShown = $false
$script:SlotHintShown = $false
$script:UploadRun = $null
$script:DetailsShown = $false
$script:UploaderUpdateReady = $false
$script:LatestUploaderVersion = ''
$script:TesterBuildTag = ''
# Builds: the full-builds list (FullKnown once one was read, now or from the saved copy), the kept
# builds (tag -> name), and the rows the drop-down shows (Get-PickerEntries).
$script:FullBuilds = @()
$script:FullKnown = $false
$script:Kept = @{}
$script:KeptDamaged = $false
$script:KeptNote = ''
# Said once a damaged kept.json is replaced (Save-KeptList).
$script:KeptRescuedText = 'The kept list (kept.json) could not be read, so every build on this computer is now kept and none is lost. Stop keeping the ones you do not want.'
$script:PickerEntries = @()
$script:KeepLinksShown = $false
# The published builds of every robot, once this run has read the relay's list, and their program names by tag.
$script:Published = @()
$script:PublishedNames = @{}
# NoBuilds: the list was read and names no build of the picked robot. StopText: why the build in use can't go
# on the picked robot, or ''. DownloadRobot: the robot the running download is for. MapTag: see Get-MapTag.
$script:NoBuilds = $false
$script:StopText = ''
$script:DownloadRobot = 'Meteor'
$script:MapTag = $null
# How wide the build column of the open drop-down is; Update-BuildPicker measures it.
$script:PickerTitleW = 0
$script:Recording = $false
# The section is hidden for the other robots; this is for anything that gets there another way.
$script:TestsElsewhereText = 'Robot tests are for Meteor. Pick Meteor to use them.'
$script:ResultsPath = ''
# The file Send uses: the newest recording worth sending (see Get-RecordOutcome). Empty after a good send.
$script:SendPath = ''
$script:RecordedViaController = $false
# A file that was sent without a team code and so is not on the map; Send is offered for it again once a code is saved.
$script:NeedsCodeFile = ''
$script:LastRecordNote = ''
# What the connection check last saw: brain, controller, multiple, none, or unknown.
$script:ConnState = 'unknown'
# Which view is showing: 'upload' (the original window) or 'map' (Route Map).
$script:View = 'upload'
# Route Map data and view state. Sessions come from Read-ScourgeResults.
$script:Map = @{
    Sessions = @(); Local = @(); Rejected = @(); Selected = -1; SelectedFp = ''
    Whole = $false; Loaded = $false; Loading = $false; Error = ''
}
# Route Map data from the team relay. Sessions are the cloud recordings, merged with the local
# ones into $script:Map.Sessions. Route is 'AWP' or a taught slot letter; Side is L or R.
$script:Cloud = @{
    Inited = $false; Code = ''; Fetching = $false; Again = $false; Pending = $false
    CacheLoaded = $false; Fresh = $false; Offline = $false; Unauthorized = $false; Error = ''
    Data = $null; Sessions = @(); Fetched = ''; Route = 'AWP'; Side = 'L'; Keys = ''
}
$script:CloudFilling = $false
# A match autonomous period is cut at 15 s and a Skills run goes up to 60 s, so a recorded run
# longer than this is a Skills run whatever label the robot gave it.
$script:SkillsRunMinSeconds = 20.0
$script:MirrorCache = @{}
$script:MapFieldR = $null
$script:PinnacleField = $null
$script:SkillsField = $null
# Where the team code is kept: encrypted for this Windows user, never in the repo or the log.
$script:SettingsPath = Join-Path ([Environment]::GetFolderPath('ApplicationData')) 'ScourgeUploader\settings.json'
$script:MapCache = [hashtable]::Synchronized(@{})
$script:MapLoading = $false
$script:MapReload = $false
$script:MapFilling = $false
$script:MapPaintError = $false
$script:MapNoteLogged = ''
$script:MapField = $null
# A proposed plan being drawn on the Route Map (see "Proposed auto plans" in the shared code).
# Lines and Actions are replaced, never changed in place, so Undo can keep the old arrays.
# Side and Field are the side and field showing when the first line was drawn. Stroke is the drag in progress.
# Pick is the spot the action menu is open at; PickHit is what a menu click adds to.
# Hot is the action picked in the list, drawn with a ring. The name and note live in their boxes.
$script:Plan = @{
    On = $false; Lines = @(); Actions = @(); Side = ''; Field = ''; ViewField = ''; Undo = (New-Object System.Collections.ArrayList)
    Stroke = $null; StrokeLost = $false; Sending = $false; Msg = ''; MsgKind = ''; Pick = $null; PickHit = $null; Hot = -1; Filling = $false; SentCode = ''
}
# Where the last paint put the field: screen x = Ox + x * Sc, screen y = Oy - y * Sc.
$script:PlanView = $null
# -SelfTest sets this to lay the Route Map out for a short screen (0 = the screen decides).
$script:MapMaxHeight = 0
# How many pixels high the Upload view may get in -SelfTest (0 = no limit). The app asks the screen (Get-WindowRoom).
$script:WindowRoom = 0
$script:ScrollWidth = 0
# Which of Update-PlanLayout's room-saving steps the last layout needed (0 = none).
$script:PlanLayoutLevel = 0

# Converts a size picked at 100% scaling into real pixels for this screen.
function Px {
    param([double]$Value)
    return [int][math]::Round($Value * $script:Scale)
}

# Places a wrapping label and makes it exactly as tall as its text needs.
function Set-WrappedLabel {
    param($Label, [int]$X, [int]$Y, [int]$W)
    $pref = $Label.GetPreferredSize((New-Object System.Drawing.Size($W, 0)))
    $Label.SetBounds($X, $Y, $W, [math]::Max($pref.Height, 1))
}

function New-MainForm {
    $c = $script:Colors
    $f = $script:Fonts
    $ui = $script:Ui

    # How big is a "pixel at 100%" on this screen? 96 DPI = 100%, 144 DPI = 150%.
    # Fonts are in points, so Windows already draws them at the right size.
    try {
        $g = [System.Drawing.Graphics]::FromHwnd([IntPtr]::Zero)
        $script:Scale = $g.DpiX / 96.0
        $g.Dispose()
    } catch {
        $script:Scale = 1.0
    }

    $form = New-Object System.Windows.Forms.Form
    $form.SuspendLayout()
    # We place everything ourselves (Update-Layout), so no automatic scaling.
    $form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
    $form.Text = 'Scourge Uploader'
    $form.Font = $f.Base
    $form.BackColor = $c.Back
    $form.ForeColor = $c.Text
    # Fixed size: no resizing and no maximize, but minimize still works.
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedSingle
    $form.MaximizeBox = $false
    $form.MinimizeBox = $true
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    try { $form.Icon = New-AppIcon } catch { }
    $form.Add_Paint({ param($s, $e) try { Show-LookGround $e.Graphics $s.ClientSize } catch { } })
    $form.Add_HandleCreated({ param($s, $e) if ($script:LookOn) { Set-DarkFrame $s $true } })
    $ui.Form = $form

    # Header band
    $ui.Header = New-Object System.Windows.Forms.Panel
    $ui.Header.BackColor = $c.HeaderBack
    $ui.HeaderTitle = New-Label 'Scourge Uploader' 0 0 10 10 $f.Title $c.Text
    $ui.HeaderSub = New-Label '40217S robot code' 0 0 10 10 $f.Sub $c.Muted
    $ui.Header.Controls.AddRange(@($ui.HeaderTitle, $ui.HeaderSub))
    $ui.HeaderLine = New-Line 0 0 10
    # View switch, right side of the header: Upload and Route Map. Practice stands apart from them: it opens the
    # browser (the arrow says so), where game controllers are known to work, and nothing in this window changes.
    $ui.SegUpload = New-FlatButton 'Upload' 0 0 10 10 $false
    $ui.SegMap = New-FlatButton 'Route Map' 0 0 10 10 $false
    $ui.SegUpload.Tag = 'segment'
    $ui.SegMap.Tag = 'segment'
    $ui.PracticeButton = New-FlatButton ('Practice ' + [char]0x2197) 0 0 10 10 $false
    $ui.PracticeButton.AccessibleName = 'Practice, opens in your browser'
    $ui.Header.Controls.AddRange(@($ui.SegUpload, $ui.SegMap, $ui.PracticeButton))
    $form.Controls.AddRange(@($ui.Header, $ui.HeaderLine))

    # Robot code section
    $ui.CodeLabel = New-Label 'ROBOT CODE' 0 0 10 10 $f.Section $c.Muted
    # Which robot the builds below are for, drawn like the view switch in the header. Tab and the arrow keys
    # reach each one and Space picks it. AccessibleName says which one is picked, since only color shows it.
    $ui.RobotButtons = @(Get-RobotNames | ForEach-Object { $rb = New-FlatButton $_ 0 0 10 10 $false; $rb.Tag = 'segment'; $rb.Name = 'robot'; $rb })
    $ui.BuildTitle = New-Label 'No robot code downloaded yet' 0 0 10 10 $f.Strong $c.Text
    # The build drop-down takes the title's place once a build is on this computer. It is drawn by
    # Show-BuildPickerItem: group names above the first row of each group, and each row's number,
    # build time, and label in columns. Its closed box is as tall as the Mode box below.
    $ui.BuildBox = New-Object System.Windows.Forms.ComboBox
    $ui.BuildBox.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
    $ui.BuildBox.DrawMode = [System.Windows.Forms.DrawMode]::OwnerDrawVariable
    $ui.BuildBox.IntegralHeight = $false
    $ui.BuildBox.Add_SizeChanged({ param($s, $e) if ($script:LookOn) { Set-RoundRegion $s } })
    $ui.BuildBox.Add_HandleCreated({ param($s, $e) if ($script:LookOn) { Set-Overpaint $s } })
    # Windows lets the mouse wheel pick the next row of a closed drop-down, and a pick here is used at once. The wheel
    # scrolls the window instead; it only moves through the builds while the list is open.
    $ui.BuildBox.Add_MouseWheel({
        param($s, $e)
        if ($s.DroppedDown) { return }
        $e.Handled = $true
        $form = $script:Ui.Form
        if ($form.AutoScroll) { $form.AutoScrollPosition = New-Object System.Drawing.Point(0, (-$form.AutoScrollPosition.Y - $e.Delta)) }
    })
    $ui.BuildBox.Visible = $false
    # The closed box cuts a long note or name short; hovering it shows the picked build's whole row.
    $ui.BuildTip = New-Object System.Windows.Forms.ToolTip
    $ui.BuildTip.SetToolTip($ui.PracticeButton, 'Open the driving simulator in your browser. Sign in there once with the team password.')
    $ui.BuildMeta = New-Label '' 0 0 10 10 $f.Small $c.Muted
    $ui.BuildMeta.AutoEllipsis = $false
    # Keep, rename, or stop keeping the picked build. Only the ones that apply show.
    $ui.KeepLink = New-Object System.Windows.Forms.LinkLabel
    $ui.RenameLink = New-Object System.Windows.Forms.LinkLabel
    $ui.UnkeepLink = New-Object System.Windows.Forms.LinkLabel
    $ui.KeepLink.Text = 'Keep this build...'
    $ui.RenameLink.Text = 'Rename...'
    $ui.UnkeepLink.Text = 'Stop keeping'
    foreach ($lnk in @($ui.KeepLink, $ui.RenameLink, $ui.UnkeepLink)) {
        $lnk.AutoSize = $true
        $lnk.Font = $f.Small
        $lnk.LinkColor = $c.Accent
        $lnk.ActiveLinkColor = $c.AccentDown
        $lnk.DisabledLinkColor = $c.Idle
        $lnk.LinkBehavior = [System.Windows.Forms.LinkBehavior]::HoverUnderline
        $lnk.Visible = $false
    }
    $ui.GetButton = New-FlatButton 'Get latest code' 0 0 10 10 $false
    $ui.Notice = New-Label '' 0 0 10 10 $f.Small $c.Accent
    $ui.Notice.AutoEllipsis = $false
    $ui.Notice.Visible = $false
    $ui.MidLine = New-Line 0 0 10
    $form.Controls.AddRange(@(@($ui.CodeLabel) + $ui.RobotButtons + @($ui.BuildTitle, $ui.BuildBox, $ui.BuildMeta, $ui.KeepLink, $ui.RenameLink, $ui.UnkeepLink, $ui.GetButton, $ui.Notice, $ui.MidLine)))

    # Upload section
    $ui.UploadLabel = New-Label 'UPLOAD' 0 0 10 10 $f.Section $c.Muted
    # A read-only list of the slots the picked build uploads: slot, mode, program name. Four rows; a robot
    # with fewer slots hides the rest. Update-SlotList fills it in and greys out a mode the build lacks.
    $ui.SlotRows = New-Object System.Collections.Generic.List[object]
    $ui.SlotCtls = New-Object System.Collections.Generic.List[object]
    foreach ($m in $script:Modes) {
        $row = @{
            Slot = (New-Label ('Slot ' + $m.Slot) 0 0 10 10 $f.Base $c.Muted)
            Mode = (New-Label $m.Label 0 0 10 10 $f.Base $c.Text)
            Name = (New-Label $m.Name 0 0 10 10 $f.Base $c.Text)
        }
        $ui.SlotRows.Add($row)
        foreach ($k in 'Slot', 'Mode', 'Name') { $ui.SlotCtls.Add($row[$k]) }
    }
    # The idle line: which slots the button will fill. Hidden while an upload runs.
    $ui.SlotHint = New-Label '' 0 0 10 10 $f.Small $c.Muted
    $ui.SlotHint.AutoEllipsis = $false
    $ui.SlotHint.Visible = $false
    $ui.SlotCtls.Add($ui.SlotHint)
    $ui.UploadButton = New-FlatButton 'Upload to robot' 0 0 10 10 $true
    $form.Controls.AddRange(@($ui.UploadLabel, $ui.UploadButton))
    $form.Controls.AddRange($ui.SlotCtls.ToArray())

    # Robot tests section
    $ui.TestsLine = New-Line 0 0 10
    $ui.TestsLabel = New-Label 'ROBOT TESTS' 0 0 10 10 $f.Section $c.Muted
    $ui.TestsHelper = New-Label 'Measure the robot with the Scourge Tester program, then send the results. Plug USB into the controller, or the brain as a backup.' 0 0 10 10 $f.Small $c.Muted
    $ui.TesterButton = New-FlatButton 'Put tester on robot' 0 0 10 10 $false
    $ui.RecordButton = New-FlatButton 'Record results' 0 0 10 10 $false
    $ui.ResultsStatus = New-Label 'No results yet' 0 0 10 10 $f.Base $c.Muted
    # Autopath messages are a full sentence, so this label wraps instead of cutting them off.
    $ui.ResultsStatus.AutoEllipsis = $false
    $ui.SendButton = New-FlatButton 'Send results' 0 0 10 10 $false
    $ui.OpenFolderLink = New-Object System.Windows.Forms.LinkLabel
    $ui.OpenFolderLink.Text = 'Open folder'
    $ui.OpenFolderLink.AutoSize = $true
    $ui.OpenFolderLink.LinkColor = $c.Accent
    $ui.OpenFolderLink.ActiveLinkColor = $c.AccentDown
    $ui.OpenFolderLink.LinkBehavior = [System.Windows.Forms.LinkBehavior]::HoverUnderline
    # The tester program and the results are Meteor's, so this section hides while another robot is picked.
    # Results that were not sent yet wait, and are back with Meteor.
    $ui.TestControls = @($ui.TestsLine, $ui.TestsLabel, $ui.TestsHelper, $ui.TesterButton, $ui.RecordButton, $ui.ResultsStatus, $ui.SendButton, $ui.OpenFolderLink)
    $form.Controls.AddRange($ui.TestControls)

    # Connection indicator: a small colored dot plus a label.
    $ui.Dot = New-Object System.Windows.Forms.Panel
    $ui.Dot.BackColor = $c.Back
    $ui.Dot.Tag = $c.Idle
    $ui.Dot.Add_Paint({
        param($s, $e)
        $e.Graphics.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $brush = New-Object System.Drawing.SolidBrush($s.Tag)
        $e.Graphics.FillEllipse($brush, 0, 0, $s.Width - 1, $s.Height - 1)
        $brush.Dispose()
    })
    $ui.ConnLabel = New-Label 'Checking for a brain...' 0 0 10 10 $f.Base $c.Muted
    $form.Controls.AddRange(@($ui.Dot, $ui.ConnLabel))

    # Status line (as tall as its text)
    $ui.Status = New-Label '' 0 0 10 10 $f.Status $c.Text
    $ui.Status.AutoEllipsis = $false
    $ui.Status.Visible = $false
    $ui.Status.Add_SizeChanged({ param($s, $e) if ($s.BackColor.A -eq 255) { Set-RoundRegion $s (Px 10) $true } })
    $form.Controls.Add($ui.Status)

    # Collapsible details log (collapsed by default)
    $ui.DetailsLink = New-Object System.Windows.Forms.LinkLabel
    $ui.DetailsLink.Text = 'Show details'
    $ui.DetailsLink.AutoSize = $true
    $ui.DetailsLink.LinkColor = $c.Accent
    $ui.DetailsLink.ActiveLinkColor = $c.AccentDown
    $ui.DetailsLink.LinkBehavior = [System.Windows.Forms.LinkBehavior]::HoverUnderline
    $ui.Log = New-Object System.Windows.Forms.TextBox
    $ui.Log.Multiline = $true
    $ui.Log.ReadOnly = $true
    $ui.Log.WordWrap = $true
    $ui.Log.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
    $ui.Log.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $ui.Log.BackColor = $c.LogBack
    $ui.Log.Font = $f.Mono
    $ui.Log.Visible = $false
    $ui.Log.Add_HandleCreated({ param($s, $e) if ($script:LookOn) { Set-DarkFrame $s $true } })
    $ui.PasswordLink = New-Object System.Windows.Forms.LinkLabel
    $ui.PasswordLink.Text = 'Change team password'
    $ui.PasswordLink.AutoSize = $true
    $ui.PasswordLink.LinkColor = $c.Accent
    $ui.PasswordLink.ActiveLinkColor = $c.AccentDown
    $ui.PasswordLink.LinkBehavior = [System.Windows.Forms.LinkBehavior]::HoverUnderline
    # Turns the robots' looks on and off. Off is the plain window.
    $ui.LookSwitch = New-Object System.Windows.Forms.CheckBox
    $ui.LookSwitch.Text = 'Robot Themes'
    $ui.LookSwitch.AutoSize = $true
    $ui.LookSwitch.BackColor = [System.Drawing.Color]::Transparent
    $ui.LookSwitch.ForeColor = $c.Text
    $ui.LookSwitch.Visible = $false
    $ui.LookSwitch.Add_CheckedChanged({ param($s, $e) if (-not $script:LookFilling) { Invoke-Safe { Set-Look $script:Ui.LookSwitch.Checked -Save } } })
    $form.Controls.AddRange(@($ui.DetailsLink, $ui.PasswordLink, $ui.Log, $ui.LookSwitch))

    # Everything above except the header belongs to the Upload view. The Route Map
    # view has its own controls and hides these.
    $ui.UploadControls = @($ui.CodeLabel, $ui.BuildTitle, $ui.BuildBox, $ui.BuildMeta, $ui.KeepLink, $ui.RenameLink, $ui.UnkeepLink, $ui.GetButton, $ui.Notice, $ui.MidLine,
        $ui.UploadLabel, $ui.UploadButton,
        $ui.TestsLine, $ui.TestsLabel, $ui.TestsHelper, $ui.TesterButton, $ui.RecordButton, $ui.ResultsStatus, $ui.SendButton, $ui.OpenFolderLink,
        $ui.Dot, $ui.ConnLabel, $ui.Status, $ui.DetailsLink, $ui.PasswordLink, $ui.Log, $ui.LookSwitch)
    $ui.UploadControls = @($ui.UploadControls) + $ui.SlotCtls.ToArray() + $ui.RobotButtons
    New-RouteMapControls $form
    Update-ViewButtons
    Update-RobotButtons

    Update-Layout
    $form.ResumeLayout($false)

    # Timers fire on the UI thread, so their handlers may touch controls.
    $ui.JobTimer = New-Object System.Windows.Forms.Timer
    $ui.JobTimer.Interval = 100
    $ui.JobTimer.Add_Tick({ Invoke-Safe { Update-Jobs } })
    $ui.PollTimer = New-Object System.Windows.Forms.Timer
    $ui.PollTimer.Interval = $script:PollSeconds * 1000
    $ui.PollTimer.Add_Tick({ Invoke-Safe { Start-ConnectionCheck } })

    # Button, text box, and link handlers
    foreach ($rb in $ui.RobotButtons) { $rb.Add_Click({ param($s, $e) Invoke-Safe { Select-Robot ([string]$s.Text) } }) }
    $ui.GetButton.Add_Click({ Invoke-Safe { Start-Download } })
    $ui.UploadButton.Add_Click({ Invoke-Safe { Start-Upload } })
    # Scrolling moves it, and then the ground picture behind everything has to stay at the foot of the window.
    $ui.UploadButton.Add_LocationChanged({ if ($script:LookOn) { $script:Ui.Form.Invalidate($true) } })
    $ui.TesterButton.Add_Click({ Invoke-Safe { Start-TesterUpload } })
    $ui.RecordButton.Add_Click({ Invoke-Safe { if ($script:Recording) { Stop-Recording } else { Start-Recording } } })
    $ui.SendButton.Add_Click({ Invoke-Safe { Send-Results } })
    $ui.OpenFolderLink.Add_LinkClicked({ Invoke-Safe { Open-ResultsFolder } })
    $ui.BuildBox.Add_SelectedIndexChanged({ Invoke-Safe { Select-Build } })
    $ui.BuildBox.Add_MeasureItem({ param($s, $e) try { Measure-BuildPickerItem $e } catch { } })
    $ui.BuildBox.Add_DrawItem({ param($s, $e) try { Show-BuildPickerItem $s $e } catch { } })
    $ui.KeepLink.Add_LinkClicked({ Invoke-Safe { Invoke-KeepBuild } })
    $ui.RenameLink.Add_LinkClicked({ Invoke-Safe { Invoke-RenameBuild } })
    $ui.UnkeepLink.Add_LinkClicked({ Invoke-Safe { Remove-KeptBuild $script:SelectedTag } })
    $ui.DetailsLink.Add_LinkClicked({ Invoke-Safe { Set-DetailsVisible (-not $script:DetailsShown) } })
    $ui.PasswordLink.Add_LinkClicked({ Invoke-Safe { Switch-TeamPassword } })
    $ui.SegUpload.Add_Click({ Invoke-Safe { Set-View 'upload' } })
    $ui.SegMap.Add_Click({ Invoke-Safe { Set-View 'map' } })
    $ui.PracticeButton.Add_Click({ Invoke-Safe { Open-Practice } })
    $ui.MapWholeButton.Add_Click({ Invoke-Safe { Switch-MapWhole } })
    $ui.MapRefresh.Add_LinkClicked({ Invoke-Safe { Start-MapRefresh } })
    $ui.MapRouteBox.Add_SelectedIndexChanged({ Invoke-Safe { Select-CloudRoute } })
    $ui.MapSideL.Add_Click({ Invoke-Safe { Set-CloudSide 'L' } })
    $ui.MapSideR.Add_Click({ Invoke-Safe { Set-CloudSide 'R' } })
    $ui.MapList.Add_SelectedIndexChanged({ Invoke-Safe { Select-MapSession } })
    # Proposed plan: a drag on the field draws a line, a click on a line opens the action menu.
    $ui.PlanOpenButton.Add_Click({ Invoke-Safe { Enter-PlanMode } })
    $ui.PlanDone.Add_Click({ Invoke-Safe { Exit-PlanMode } })
    $ui.PlanUndo.Add_Click({ Invoke-Safe { Undo-PlanStep } })
    $ui.PlanClear.Add_Click({ Invoke-Safe { Clear-PlanLines } })
    $ui.PlanSend.Add_Click({ Invoke-Safe { Send-PlanFromMap } })
    $ui.PlanRemove.Add_Click({ Invoke-Safe { Remove-PlanAction $script:Plan.Hot } })
    $ui.PlanNameBox.Add_TextChanged({ Invoke-Safe { Update-PlanTyping } })
    $ui.PlanNoteBox.Add_TextChanged({ Invoke-Safe { Update-PlanTyping } })
    $ui.PlanDetailBox.Add_TextChanged({ Invoke-Safe { Set-PlanDetail } })
    $ui.PlanActList.Add_SelectedIndexChanged({ Invoke-Safe { Select-PlanAction } })
    $ui.MapCanvas.Add_MouseDown({
        param($s, $e)
        if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
        Invoke-Safe { Start-PlanStroke $e.X $e.Y }
    })
    $ui.MapCanvas.Add_MouseMove({
        param($s, $e)
        if ($null -eq $script:Plan.Stroke) { return }
        # The button came up without a MouseUp (Alt+Tab, the Windows key, a popup): the half-drawn line is thrown away.
        if (($e.Button -band [System.Windows.Forms.MouseButtons]::Left) -eq 0) { Invoke-Safe { Stop-PlanStroke }; return }
        Invoke-Safe { Add-PlanStrokePoint $e.X $e.Y }
    })
    $ui.MapCanvas.Add_MouseCaptureChanged({
        param($s, $e)
        # Something else may have taken the mouse in the middle of a drag. WinForms also lets go of the
        # mouse just before a normal MouseUp, so this only marks the stroke; the job timer's next tick
        # throws it away if MouseUp has not finished it by then.
        if (($null -ne $script:Plan.Stroke) -and (-not $s.Capture)) { $script:Plan.StrokeLost = $true }
    })
    $ui.MapCanvas.Add_MouseUp({
        param($s, $e)
        if (($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) -or ($null -eq $script:Plan.Stroke)) { return }
        Invoke-Safe { Complete-PlanStroke $e.X $e.Y }
    })
    # Shown: the controls now have their real sizes, so lay out again. In
    # -SelfTest the window may be shown for a screenshot; do not start the app.
    $form.Add_Shown({
        Invoke-Safe {
            Update-Layout
            if (-not $SelfTest) { Start-App }
        }
    })
    $form.Add_FormClosing({
        param($s, $e)
        if ($script:Busy -and ($script:BusyKind -eq 'upload')) {
            $answer = [System.Windows.Forms.MessageBox]::Show($s,
                'An upload is still running. If you close now, the program on the brain may be incomplete. Close anyway?',
                'Scourge Uploader',
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Warning)
            if ($answer -ne [System.Windows.Forms.DialogResult]::Yes) { $e.Cancel = $true; return }
        }
        $script:Ui.JobTimer.Stop()
        $script:Ui.PollTimer.Stop()
        # Kill any pros.exe still running. Otherwise it could keep holding the
        # brain's USB port and the next upload would fail.
        Stop-Background
    })

    return $form
}

# Puts every control in place, top to bottom, skipping hidden ones, then sizes
# the window to fit. Called whenever something that changes height changes.
# (We track visibility in our own flags because WinForms reports every
# control as hidden until the window itself is on screen.)
function Update-Layout {
    $ui = $script:Ui
    $form = $ui.Form
    if ($null -eq $form) { return }
    if ($script:View -eq 'map') { Update-MapLayout; return }
    $scrolled = Reset-FormScroll
    $W = Px 480
    $M = Px 24
    $inner = $W - 2 * $M

    $form.SuspendLayout()

    # Header
    $ui.Header.SetBounds(0, 0, $W, (Px 72))
    $ui.HeaderTitle.SetBounds($M, (Px 12), $inner, (Px 30))
    $ui.HeaderSub.SetBounds($M, (Px 42), $inner, (Px 20))
    $ui.HeaderLine.SetBounds(0, (Px 72), $W, 1)
    Set-ViewButtonBounds $W $M

    # Robot code section. The robot buttons share the heading's row: a row of their own would push the
    # status line off a laptop screen 768 pixels high.
    # With a look on they are three wide picture buttons instead, and the heading gives way to them. The rows under
    # them stand a little closer then, so the window is no taller than the plain one.
    $look = $script:LookOn
    $ui.CodeLabel.Visible = -not $look
    if ($look) {
        $at = @(Get-BannerBounds $M $inner (Px 81))
        for ($i = 0; $i -lt $ui.RobotButtons.Count; $i++) { $ui.RobotButtons[$i].Bounds = $at[$i] }
        $y = Px 148
    } else {
        $robotW = Set-RobotButtonBounds $W $M (Px 80)
        $ui.CodeLabel.SetBounds($M, (Px 87), ($inner - $robotW - (Px 8)), (Px 16))
        $y = Px 124
    }
    $btnW = Px 128
    $ui.GetButton.SetBounds(($M + $inner - $btnW), ($y - (Px 4)), $btnW, (Px 32))
    $textW = $inner - $btnW - (Px 16)
    # With two or more builds the drop-down sits where the title is (it names the build), the same
    # width as the title. A drop-down sets its own height from the font, like the Mode box below.
    $ui.BuildBox.Visible = $script:BuildPickerShown
    $ui.BuildTitle.Visible = -not $script:BuildPickerShown
    $ui.BuildTitle.SetBounds($M, $y, $textW, (Px 22))
    $ui.BuildBox.SetBounds($M, $y, $textW, $ui.BuildBox.Height)
    # The open list runs the full width, under the button, so notes and names have room.
    $ui.BuildBox.DropDownWidth = $inner
    if ($script:BuildPickerShown) { $y += [math]::Max((Px 24), ($ui.BuildBox.Height + (Px 1))) } else { $y += Px 24 }
    # As far under the drop-down as everything else is from its neighbor.
    if ($look -and $script:BuildPickerShown) { $y += Px 7 }
    Set-WrappedLabel $ui.BuildMeta $M $y $textW
    $y += $ui.BuildMeta.Height
    # Keep this build... for a build that is not kept; Rename... and Stop keeping for one that is.
    $isKept = $script:KeepLinksShown -and $script:Kept.ContainsKey([string]$script:SelectedTag)
    $ui.KeepLink.Visible = $script:KeepLinksShown -and (-not $isKept)
    $ui.RenameLink.Visible = $isKept
    $ui.UnkeepLink.Visible = $isKept
    if ($script:KeepLinksShown) {
        $y += Px 4
        if ($isKept) {
            $ui.RenameLink.Location = New-Object System.Drawing.Point($M, $y)
            $ui.UnkeepLink.Location = New-Object System.Drawing.Point(($M + $ui.RenameLink.PreferredSize.Width + (Px 12)), $y)
        } else {
            $ui.KeepLink.Location = New-Object System.Drawing.Point($M, $y)
        }
        $y += $ui.KeepLink.PreferredSize.Height
    }
    # Keep clear of the button even when the details text is short.
    $y = [math]::Max($y, $ui.GetButton.Bottom)
    $ui.Notice.Visible = $script:NoticeShown
    if ($script:NoticeShown) {
        $y += Px 8
        Set-WrappedLabel $ui.Notice $M $y $inner
        $y += $ui.Notice.Height
    }
    if ($look) { $y += Px 8 } else { $y += Px 16 }
    $ui.MidLine.SetBounds($M, $y, $inner, 1)
    if ($look) { $y += Px 8 } else { $y += Px 16 }

    # Upload section
    $ui.UploadLabel.SetBounds($M, $y, $inner, (Px 16))
    $y += Px 24
    $slotW = Px 56
    $modeX = $M + $slotW + (Px 8)
    $modeW = Px 120
    $nameX = $modeX + $modeW + (Px 8)
    $nameW = $M + $inner - $nameX
    $slotCount = @(Get-RobotModes).Count
    for ($i = 0; $i -lt $ui.SlotRows.Count; $i++) {
        $row = $ui.SlotRows[$i]
        $shown = ($i -lt $slotCount)
        foreach ($k in 'Slot', 'Mode', 'Name') { $row[$k].Visible = $shown }
        if (-not $shown) { continue }
        $row.Slot.SetBounds($M, $y, $slotW, (Px 20))
        $row.Mode.SetBounds($modeX, $y, $modeW, (Px 20))
        # With no label for the slot, the name takes its place.
        if ($row.Mode.Text) { $row.Name.SetBounds($nameX, $y, $nameW, (Px 20)) }
        else { $row.Mode.Visible = $false; $row.Name.SetBounds($modeX, $y, ($M + $inner - $modeX), (Px 20)) }
        $y += Px 24
    }
    $ui.SlotHint.Visible = $script:SlotHintShown
    if ($script:SlotHintShown) {
        $y += Px 2
        Set-WrappedLabel $ui.SlotHint $M $y $inner
        $y += $ui.SlotHint.Height
    }
    $y += Px 14
    $ui.UploadButton.SetBounds($M, $y, $inner, (Px 48))
    $y += Px 48

    # Robot tests section, Meteor only
    $hasTests = Test-RobotTests
    foreach ($ctl in $ui.TestControls) { $ctl.Visible = $hasTests }
    if ($hasTests) {
        if ($look) { $y += Px 11 } else { $y += Px 20 }
        $ui.TestsLine.SetBounds($M, $y, $inner, 1)
        if ($look) { $y += Px 10 } else { $y += Px 16 }
        $ui.TestsLabel.SetBounds($M, $y, $inner, (Px 16))
        $y += Px 22
        Set-WrappedLabel $ui.TestsHelper $M $y $inner
        $y += $ui.TestsHelper.Height + (Px 12)
        $half = [int](($inner - (Px 8)) / 2)
        $ui.TesterButton.SetBounds($M, $y, $half, (Px 34))
        $ui.RecordButton.SetBounds(($M + $half + (Px 8)), $y, $half, (Px 34))
        $y += (Px 34) + (Px 12)
        $sendW = Px 112
        $ui.SendButton.SetBounds(($M + $inner - $sendW), $y - (Px 4), $sendW, (Px 30))
        Set-WrappedLabel $ui.ResultsStatus $M $y ($inner - $sendW - (Px 12))
        $y += [math]::Max($ui.ResultsStatus.Height, (Px 22)) + (Px 2)
        $ui.OpenFolderLink.Location = New-Object System.Drawing.Point($M, $y)
        $y += $ui.OpenFolderLink.PreferredSize.Height
    }

    # Connection row
    $y += Px 16
    $rowH = Px 20
    $dot = Px 10
    $ui.Dot.SetBounds($M, ($y + [int](($rowH - $dot) / 2)), $dot, $dot)
    $ui.ConnLabel.SetBounds(($M + $dot + (Px 8)), $y, ($inner - $dot - (Px 8)), $rowH)
    $y += $rowH

    # Status line
    $hasStatus = [bool]$ui.Status.Text
    $ui.Status.Visible = $hasStatus
    if ($hasStatus) {
        $y += Px 8
        Set-WrappedLabel $ui.Status $M $y $inner
        $y += $ui.Status.Height
    }

    # Details
    $y += Px 12
    $ui.DetailsLink.Location = New-Object System.Drawing.Point($M, $y)
    $ui.PasswordLink.Location = New-Object System.Drawing.Point(($M + $inner - $ui.PasswordLink.PreferredSize.Width), $y)
    $y += $ui.DetailsLink.PreferredSize.Height
    $ui.LookSwitch.Visible = $script:DetailsShown
    $ui.Log.Visible = $script:DetailsShown
    if ($script:DetailsShown) {
        $y += Px 8
        $ui.LookSwitch.Location = New-Object System.Drawing.Point($M, $y)
        $y += $ui.LookSwitch.PreferredSize.Height + (Px 8)
        $ui.Log.SetBounds($M, $y, $inner, (Px 176))
        $y += Px 176
    }
    $y += Px 16

    $size = New-Object System.Drawing.Size($W, $y)
    # What this layout wants, before Windows trims a window that is taller than the screen.
    $script:UploadLayoutSize = $size
    # On a short screen the foot of the window would lie below its edge, out of reach. It scrolls there instead.
    $room = Get-WindowRoom
    $tall = (($room -gt 0) -and ($y -gt $room))
    if ($tall) {
        $bar = [System.Windows.Forms.SystemInformation]::VerticalScrollBarWidth
        $form.AutoScrollMinSize = New-Object System.Drawing.Size(0, $y)
        $size = New-Object System.Drawing.Size(($W + $bar), $room)
        $form.AutoScroll = $true
        $resized = (($form.ClientSize.Height -ne $room) -or ($script:ScrollWidth -ne $size.Width))
        if ($resized) { $form.ClientSize = $size; $script:ScrollWidth = $size.Width }
        $form.ResumeLayout($true)
        $form.AutoScrollPosition = New-Object System.Drawing.Point(0, $scrolled)
        # Only then, so a window somebody is dragging stays in the hand.
        if ($resized -and ($form.WindowState -ne [System.Windows.Forms.FormWindowState]::Minimized)) { Move-FormOnScreen }
    } else {
        $script:ScrollWidth = 0
        if ($form.ClientSize -ne $size) { $form.ClientSize = $size }
        $form.ResumeLayout($false)
    }
    # The ground picture hangs on the lower edge, so it has to be drawn again wherever that edge went.
    if ($script:LookOn) { $form.Invalidate($true) }
}

# How many pixels of content fit on this screen above the taskbar, or 0 for no limit. -SelfTest sets its own.
function Get-WindowRoom {
    if ($SelfTest) { return $script:WindowRoom }
    try {
        $form = $script:Ui.Form
        return ([System.Windows.Forms.Screen]::FromControl($form).WorkingArea.Height - ($form.Height - $form.ClientSize.Height))
    } catch { return 0 }
}

# Back to the top and without the scroll bar. Everything is placed from there. Returns how far down it was.
function Reset-FormScroll {
    $form = $script:Ui.Form
    if (-not $form.AutoScroll) { return 0 }
    $down = -$form.AutoScrollPosition.Y
    $form.AutoScrollPosition = New-Object System.Drawing.Point(0, 0)
    $form.AutoScroll = $false
    $form.AutoScrollMinSize = [System.Drawing.Size]::Empty
    $form.AutoScroll = $false
    return $down
}

# ---------------------------------------------------------------------------
# Route Map view. Two views share one window: Upload (the original layout) and
# Route Map (a field drawing on the left, session list and last-run misses on
# the right). The drawing is plain System.Drawing, no web view and no extra files.
# ---------------------------------------------------------------------------

# Panels and list views flicker when they repaint unless double buffering is on.
# WinForms keeps that switch protected, so it is reached through reflection.
function Set-DoubleBuffered {
    param($Control)
    $prop = $Control.GetType().GetProperty('DoubleBuffered', [System.Reflection.BindingFlags]'Instance,NonPublic')
    if ($null -ne $prop) { $prop.SetValue($Control, $true, $null) }
}

function New-MapListView {
    param([string[]]$Columns, [int[]]$Widths)
    $c = $script:Colors
    $lv = New-Object System.Windows.Forms.ListView
    $lv.View = [System.Windows.Forms.View]::Details
    $lv.FullRowSelect = $true
    $lv.MultiSelect = $false
    $lv.HideSelection = $false
    $lv.HeaderStyle = [System.Windows.Forms.ColumnHeaderStyle]::Nonclickable
    $lv.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $lv.Font = $script:Fonts.Base
    $lv.BackColor = $c.Back
    $lv.ForeColor = $c.Text
    # Only with a look on (OwnerDraw): the rows draw as always, the column heads in the look's colors.
    $lv.Add_DrawColumnHeader({ param($s, $e) try { Show-ListHead $e } catch { $e.DrawDefault = $true } })
    $lv.Add_DrawItem({ param($s, $e) $e.DrawDefault = $true })
    $lv.Add_DrawSubItem({ param($s, $e) $e.DrawDefault = $true })
    $lv.Add_HandleCreated({ param($s, $e) if ($script:LookOn) { Set-DarkFrame $s $true; Set-Overpaint $s } })
    $lv.Add_ColumnWidthChanged({ param($s, $e) if ($script:LookOn) { Set-Overpaint $s } })
    $lv.OwnerDraw = $script:LookOn
    for ($i = 0; $i -lt $Columns.Length; $i++) { [void]$lv.Columns.Add($Columns[$i], $Widths[$i]) }
    Set-DoubleBuffered $lv
    return $lv
}

function New-RouteMapControls {
    param($Form)
    $c = $script:Colors
    $f = $script:Fonts
    $ui = $script:Ui

    $ui.MapCanvas = New-Object System.Windows.Forms.Panel
    $ui.MapCanvas.BackColor = $c.HeaderBack
    Set-DoubleBuffered $ui.MapCanvas
    $ui.MapCanvas.Add_Paint({
        param($s, $e)
        try {
            Show-RouteMapCanvas $e.Graphics $s.ClientSize
        } catch {
            # Say it once in Details instead of on every repaint.
            if (-not $script:MapPaintError) {
                $script:MapPaintError = $true
                try { Add-LogText ('Route Map drawing: ' + ($_ | Out-String)) } catch { }
            }
        }
    })

    # One line over the field while another robot is picked (Get-MapRobotNote).
    $ui.MapRobotNote = New-Label '' 0 0 10 10 $f.Base $c.Text

    $ui.MapWholeButton = New-FlatButton 'Whole field' 0 0 10 10 $false
    $ui.MapWholeButton.Tag = 'segment'
    # Route picker and side: AWP or a taught route, Left or Right.
    $ui.MapRouteBox = New-Object System.Windows.Forms.ComboBox
    $ui.MapRouteBox.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
    $ui.MapRouteBox.Add_DrawItem({
        param($s, $e)
        try {
            $c = $script:Colors
            $back = $c.Control
            $edit = (($e.State -band [System.Windows.Forms.DrawItemState]::ComboBoxEdit) -ne 0)
            if ((-not $edit) -and (($e.State -band [System.Windows.Forms.DrawItemState]::Selected) -ne 0)) { $back = $c.PickHot }
            $brush = New-Object System.Drawing.SolidBrush($back)
            try { $e.Graphics.FillRectangle($brush, $e.Bounds) } finally { $brush.Dispose() }
            if ($e.Index -lt 0) { return }
            $r = New-Object System.Drawing.Rectangle(($e.Bounds.Left + (Px 10)), $e.Bounds.Top, ($e.Bounds.Width - (Px 10)), $e.Bounds.Height)
            [System.Windows.Forms.TextRenderer]::DrawText($e.Graphics, [string]$s.Items[$e.Index], $s.Font, $r, $c.Text, [System.Windows.Forms.TextFormatFlags]'Left, VerticalCenter, SingleLine, NoPrefix, EndEllipsis')
        } catch { }
    })
    $ui.MapRouteBox.Add_SizeChanged({ param($s, $e) if ($script:LookOn) { Set-RoundRegion $s } })
    $ui.MapRouteBox.Add_HandleCreated({ param($s, $e) if ($script:LookOn) { Set-Overpaint $s } })
    $ui.MapSideL = New-FlatButton 'Left' 0 0 10 10 $false
    $ui.MapSideL.Tag = 'segment'
    $ui.MapSideR = New-FlatButton 'Right' 0 0 10 10 $false
    $ui.MapSideR.Tag = 'segment'
    # One line about where the route data came from (the team password is asked for at startup).
    $ui.MapCloudNote = New-Label '' 0 0 10 10 $f.Small $c.Muted
    $ui.MapCloudNote.AutoEllipsis = $false
    $ui.MapSessionsLabel = New-Label 'SESSIONS' 0 0 10 10 $f.Section $c.Muted
    $ui.MapRefresh = New-Object System.Windows.Forms.LinkLabel
    $ui.MapRefresh.Text = 'Refresh'
    $ui.MapRefresh.AutoSize = $true
    $ui.MapRefresh.LinkColor = $c.Accent
    $ui.MapRefresh.ActiveLinkColor = $c.AccentDown
    $ui.MapRefresh.LinkBehavior = [System.Windows.Forms.LinkBehavior]::HoverUnderline
    $ui.MapList = New-MapListView @('Kind', 'When', 'Rows') @((Px 124), (Px 136), (Px 48))
    $ui.MapList.Columns[2].TextAlign = [System.Windows.Forms.HorizontalAlignment]::Right
    $ui.MapRejected = New-Label '' 0 0 10 10 $f.Small $c.Bad
    $ui.MapRejected.AutoEllipsis = $false
    $ui.MapLine = New-Line 0 0 10
    $ui.MapRunLabel = New-Label 'LAST RUN' 0 0 10 10 $f.Section $c.Muted
    $ui.MapRunSummary = New-Label '' 0 0 10 10 $f.Small $c.Muted
    $ui.MapRunSummary.AutoEllipsis = $false
    $ui.MapTable = New-MapListView @('Step', 'Miss (in)', 'Turn (deg)') @((Px 136), (Px 86), (Px 86))
    $ui.MapTable.Columns[1].TextAlign = [System.Windows.Forms.HorizontalAlignment]::Right
    $ui.MapTable.Columns[2].TextAlign = [System.Windows.Forms.HorizontalAlignment]::Right
    $ui.MapKeyGood = New-Label 'Under 1 in' 0 0 10 10 $f.Small $c.Good
    $ui.MapKeyWarn = New-Label 'Under 3 in' 0 0 10 10 $f.Small $c.Warn
    $ui.MapKeyBad = New-Label '3 in or more' 0 0 10 10 $f.Small $c.Bad
    $ui.PlanOpenButton = New-FlatButton 'Draw a plan' 0 0 10 10 $false

    # Drawing a proposed plan: these take the right column's place while it is open.
    $ui.PlanLabel = New-Label 'PROPOSED PLAN' 0 0 10 10 $f.Section $c.Muted
    $ui.PlanDone = New-FlatButton 'Done' 0 0 10 10 $false
    $ui.PlanSub = New-Label 'A sketch, not a recording. Nothing changes on the robot.' 0 0 10 10 $f.Small $c.Muted
    $ui.PlanSub.AutoEllipsis = $false
    $ui.PlanNameLabel = New-Label 'Name' 0 0 10 10 $f.Base $c.Muted
    $ui.PlanNameBox = New-Object System.Windows.Forms.TextBox
    $ui.PlanNameBox.AutoSize = $false
    $ui.PlanNameBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $ui.PlanNameBox.MaxLength = 80
    $ui.PlanNoteLabel = New-Label 'Note, optional' 0 0 10 10 $f.Base $c.Muted
    $ui.PlanNoteBox = New-Object System.Windows.Forms.TextBox
    $ui.PlanNoteBox.Multiline = $true
    $ui.PlanNoteBox.WordWrap = $true
    $ui.PlanNoteBox.AcceptsReturn = $true
    $ui.PlanNoteBox.ScrollBars = [System.Windows.Forms.ScrollBars]::Vertical
    $ui.PlanNoteBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $ui.PlanNoteBox.MaxLength = 2000
    $ui.PlanCount = New-Label '' 0 0 10 10 $f.Small $c.Muted
    $ui.PlanCount.AutoEllipsis = $false
    $ui.PlanActLabel = New-Label 'ACTIONS' 0 0 10 10 $f.Section $c.Muted
    $ui.PlanActList = New-MapListView @('#', 'Action', 'Where') @((Px 30), (Px 150), (Px 132))
    $ui.PlanDetailLabel = New-Label 'Detail' 0 0 10 10 $f.Base $c.Muted
    $ui.PlanDetailBox = New-Object System.Windows.Forms.TextBox
    $ui.PlanDetailBox.AutoSize = $false
    $ui.PlanDetailBox.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $ui.PlanDetailBox.MaxLength = 120
    $ui.PlanRemove = New-FlatButton 'Remove' 0 0 10 10 $false
    $ui.PlanMsg = New-Label '' 0 0 10 10 $f.Small $c.Muted
    $ui.PlanMsg.AutoEllipsis = $false
    $ui.PlanUndo = New-FlatButton 'Undo' 0 0 10 10 $false
    $ui.PlanClear = New-FlatButton 'Clear' 0 0 10 10 $false
    $ui.PlanSend = New-FlatButton 'Send plan' 0 0 10 10 $true
    $ui.PlanSend.Font = $f.Strong

    # The action menu a click on a line opens: the spot, then every action in its group.
    $ui.PlanPicker = New-Object System.Windows.Forms.ContextMenuStrip
    $ui.PlanPicker.ShowImageMargin = $true
    $ui.PlanPicker.ImageScalingSize = New-Object System.Drawing.Size((Px 16), (Px 16))
    $ui.PlanPickTitle = New-Object System.Windows.Forms.ToolStripLabel
    $ui.PlanPickTitle.Font = $f.Strong
    $ui.PlanPickTitle.ForeColor = $c.Text
    [void]$ui.PlanPicker.Items.Add($ui.PlanPickTitle)
    $glyphs = @{}
    $group = ''
    foreach ($t in (Get-PlanActionTypes)) {
        if ($t.Group -ne $group) {
            $group = $t.Group
            [void]$ui.PlanPicker.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
            $head = New-Object System.Windows.Forms.ToolStripLabel
            $head.Text = $group.ToUpperInvariant()
            $head.Font = $f.Section
            $head.ForeColor = $c.Muted
            [void]$ui.PlanPicker.Items.Add($head)
        }
        if (-not $glyphs.ContainsKey($t.Glyph)) { $glyphs[$t.Glyph] = New-PlanGlyphImage $t.Glyph }
        $item = New-Object System.Windows.Forms.ToolStripMenuItem($t.Label)
        $item.Image = $glyphs[$t.Glyph]
        $item.Tag = $t.Type
        $item.Add_Click({ param($s, $e) Invoke-Safe { Add-PlanAction ([string]$s.Tag) } })
        [void]$ui.PlanPicker.Items.Add($item)
    }
    # Closing the menu takes the ring off the map. PickHit stays for a click that is still on its way.
    $ui.PlanPicker.Add_Closed({ Invoke-Safe { $script:Plan.Pick = $null; $script:Ui.MapCanvas.Invalidate() } })

    # Shown in the normal Route Map view, hidden while a plan is being drawn.
    $ui.MapNormalControls = @($ui.MapWholeButton, $ui.PlanOpenButton, $ui.MapSessionsLabel, $ui.MapRefresh, $ui.MapList, $ui.MapLine, $ui.MapRunLabel, $ui.MapRunSummary, $ui.MapTable, $ui.MapKeyGood, $ui.MapKeyWarn, $ui.MapKeyBad)
    $ui.PlanControls = @($ui.PlanLabel, $ui.PlanDone, $ui.PlanSub, $ui.PlanNameLabel, $ui.PlanNameBox, $ui.PlanNoteLabel, $ui.PlanNoteBox, $ui.PlanCount, $ui.PlanActLabel, $ui.PlanActList,
        $ui.PlanDetailLabel, $ui.PlanDetailBox, $ui.PlanRemove, $ui.PlanMsg, $ui.PlanUndo, $ui.PlanClear, $ui.PlanSend)
    $ui.MapControls = @($ui.MapCanvas, $ui.MapRobotNote, $ui.MapWholeButton, $ui.PlanOpenButton, $ui.MapRouteBox, $ui.MapSideL, $ui.MapSideR, $ui.MapCloudNote, $ui.MapSessionsLabel, $ui.MapRefresh, $ui.MapList, $ui.MapRejected,
        $ui.MapLine, $ui.MapRunLabel, $ui.MapRunSummary, $ui.MapTable, $ui.MapKeyGood, $ui.MapKeyWarn, $ui.MapKeyBad) + $ui.PlanControls
    foreach ($ctl in $ui.MapControls) { $ctl.Visible = $false }
    $Form.Controls.AddRange($ui.MapControls)
}

# A small round badge with an action's letter, for the action menu. Same look as the map's markers.
function New-PlanGlyphImage {
    param([string]$Glyph)
    $size = Px 16
    $bmp = New-Object System.Drawing.Bitmap($size, $size)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $brush = New-Object System.Drawing.SolidBrush($script:Colors.Act)
    $fmt = New-Object System.Drawing.StringFormat
    try {
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
        $g.FillEllipse($brush, 0, 0, ($size - 1), ($size - 1))
        $fmt.Alignment = [System.Drawing.StringAlignment]::Center
        $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
        $g.DrawString($Glyph, $script:Fonts.Glyph, [System.Drawing.Brushes]::White, (New-Object System.Drawing.RectangleF(0, 0, $size, $size)), $fmt)
    } finally { $g.Dispose(); $brush.Dispose(); $fmt.Dispose() }
    return $bmp
}

# A segment looks selected (accent fill) or plain (white with a border), the
# same flat style as the other buttons.
function Set-SegmentStyle {
    param($Button, [bool]$On)
    $c = $script:Colors
    if ($On) {
        $Button.BackColor = $c.Accent
        $Button.ForeColor = $c.OnAccent
        $Button.Font = $script:Fonts.Strong
        $Button.FlatAppearance.BorderColor = $c.Accent
        $Button.FlatAppearance.MouseOverBackColor = $c.AccentHover
        $Button.FlatAppearance.MouseDownBackColor = $c.AccentDown
    } else {
        $Button.BackColor = $c.Back
        $Button.ForeColor = $c.Text
        $Button.Font = $script:Fonts.Base
        $Button.FlatAppearance.BorderColor = $c.Border
        $Button.FlatAppearance.MouseOverBackColor = $c.SecHover
        $Button.FlatAppearance.MouseDownBackColor = $c.SecDown
    }
}

function Update-ViewButtons {
    $ui = $script:Ui
    Set-SegmentStyle $ui.SegUpload ($script:View -eq 'upload')
    Set-SegmentStyle $ui.SegMap ($script:View -eq 'map')
    Set-SegmentStyle $ui.MapWholeButton ([bool]$script:Map.Whole)
    # Skills has one fixed start: Left shows as the only side and neither button works. Drawing a plan still picks a side.
    $p = $script:Plan
    $fixed = (((Test-CloudFixedRoute) -and (-not $p.On)) -or ((Get-ViewFieldName) -ceq 'pinnacle'))
    # A routine predicted on one side only shows that side, and the other button stays off.
    $only = Get-CloudOnlySide
    $shown = [string]$script:Cloud.Side
    if ($only) { $shown = $only }
    Set-SegmentStyle $ui.MapSideL ($fixed -or ($shown -eq 'L'))
    Set-SegmentStyle $ui.MapSideR ((-not $fixed) -and ($shown -eq 'R'))
    $sideFree = (-not $fixed) -and (-not ($p.On -and (@($p.Lines).Count -gt 0)))
    $ui.MapSideL.Enabled = $sideFree -and ($only -cne 'R')
    $ui.MapSideR.Enabled = $sideFree -and ($only -cne 'L')
}

# Opens the practice simulator in the browser. It touches nothing here, so it may be opened in the middle of a job.
function Open-Practice {
    try { & $script:OpenAddress $script:PracticeUrl } catch {
        Add-LogText ('Could not open the browser: ' + $_.Exception.Message)
        if (-not $script:Busy) { Set-Status ('Could not open the browser. Open ' + $script:PracticeUrl + ' yourself.') 'error' }
    }
}

# The two view buttons sit in the header, joined edge to edge, with Practice to the right of them at the header's end.
function Set-ViewButtonBounds {
    param([int]$W, [int]$M)
    $ui = $script:Ui
    $segW = Px 88
    $segH = Px 30
    $segY = Px 21
    # Joined when plain; pills side by side with a look on, a little narrower so the title keeps its room.
    $apart = -1
    if ($script:LookOn) { $apart = Px 6; $segW = Px 82 }
    $practiceW = Px 82
    $ui.PracticeButton.SetBounds(($W - $M - $practiceW), $segY, $practiceW, $segH)
    $ui.SegMap.SetBounds(($ui.PracticeButton.Left - (Px 6) - $segW), $segY, $segW, $segH)
    $ui.SegUpload.SetBounds(($ui.SegMap.Left - $apart - $segW), $segY, $segW, $segH)
}

# The three robot buttons, joined edge to edge at the right end of the Robot code heading, the same size
# as the view buttons. Returns their width.
function Set-RobotButtonBounds {
    param([int]$W, [int]$M, [int]$Y)
    $segW = Px 88
    $btns = $script:Ui.RobotButtons
    $total = $btns.Count * $segW - ($btns.Count - 1)
    for ($i = 0; $i -lt $btns.Count; $i++) { $btns[$i].SetBounds(($W - $M - $total + $i * ($segW - 1)), $Y, $segW, (Px 30)) }
    return $total
}

# Off while something goes to or comes from the brain, and for the moment the app checks for and installs its
# own update (it restarts then). On during a download: that is filed under its own robot.
function Test-RobotLocked {
    return ([bool]$script:Recording -or ($script:Busy -and (@('upload', 'check', 'update') -contains $script:BusyKind)))
}

function Update-RobotButtons {
    $free = -not (Test-RobotLocked)
    foreach ($b in $script:Ui.RobotButtons) {
        $on = ([string]$b.Text -ceq $script:Robot)
        if ($b.Enabled -ne $free) { $b.Enabled = $free }
        Set-SegmentStyle $b $on
        if ($script:LookOn) { $b.Invalidate() }
        if ($on) { $b.AccessibleName = [string]$b.Text + ', picked robot' } else { $b.AccessibleName = 'Pick ' + [string]$b.Text }
    }
}

# Robot tests are Meteor's: its tester program and its result files.
function Test-RobotTests { return ($script:Robot -ceq 'Meteor') }

function Test-TesterReady { return ((Test-RobotTests) -and (-not $script:StopText) -and (Test-HaveTester)) }

# Upload is off while the build in use can't go on the picked robot. With no build, Meteor's button stays on
# and says what to do, as it always has; another robot's is off.
function Update-UploadButton {
    $script:Ui.UploadButton.Enabled = (-not $script:Busy) -and (-not $script:StopText) -and (($script:Robot -ceq 'Meteor') -or (Test-HaveCode))
}

# The status line for a robot that was just picked.
function Get-PickStatusText {
    if (Test-HaveCode) { return ('Using ' + (Get-BuildDisplayName $script:SelectedTag) + '. Ready to upload.') }
    if ($script:NoBuilds) { return (Get-NothingPublishedText $script:Robot) }
    return 'Click Get latest code to download a build first.'
}

# Switches the Upload view to another robot and to that robot's own picked build. Downloads nothing.
function Select-Robot {
    param([string]$Robot)
    if ((-not (Get-KnownRobot $Robot)) -or ($Robot -ceq $script:Robot) -or (Test-RobotLocked)) { return }
    $mapWas = Get-MapTag
    $script:Robot = $Robot
    $script:LatestTag = ''
    $script:NoBuilds = $false
    try { Write-RobotName -Path (Get-RobotFile) -Robot $Robot } catch { Add-LogText ('Could not remember the picked robot: ' + $_.Exception.Message) }
    Set-SelectedBuild (Get-RobotPick $Robot) -Save
    Update-BuildInfo
    Update-RobotButtons
    if ((Get-MapTag) -cne $mapWas) { Switch-CloudBuild }
    # A running download keeps the status line until it ends.
    if (-not $script:Busy) { Set-Status (Get-PickStatusText) 'info' }
    # Drawing comes last: by now everything is the new robot's, and nothing that goes wrong here can change that.
    if ($script:LookOn) { Show-Look }
    Start-ReleaseCheck
}

# Lays out the Route Map view and sizes the window to about 880 x 640. On a
# short screen the height shrinks so the window still fits.
function Update-MapLayout {
    $ui = $script:Ui
    $form = $ui.Form
    [void](Reset-FormScroll)
    $W = Px 880
    $H = Px 640
    try {
        $wa = [System.Windows.Forms.Screen]::FromControl($form).WorkingArea
        $maxH = $wa.Height - (Px 48)
        if (($H -gt $maxH) -and ($maxH -gt (Px 440))) { $H = $maxH }
    } catch { }
    # -SelfTest only: lay the view out as a short screen would.
    if ($script:MapMaxHeight -gt 0) { $H = [math]::Min($H, $script:MapMaxHeight) }
    $M = Px 24
    $form.SuspendLayout()

    $ui.Header.SetBounds(0, 0, $W, (Px 72))
    $ui.HeaderTitle.SetBounds($M, (Px 12), ($W - 2 * $M), (Px 30))
    $ui.HeaderSub.SetBounds($M, (Px 42), ($W - 2 * $M), (Px 20))
    $ui.HeaderLine.SetBounds(0, (Px 72), $W, 1)
    Set-ViewButtonBounds $W $M

    $top = Px 88
    $canvasW = Px 480
    # The line takes its height from the field, not from the column on the right, which has none to spare
    # on a short screen.
    $robotNote = Get-MapRobotNote $script:Robot
    $ui.MapRobotNote.Text = $robotNote
    $ui.MapRobotNote.Visible = [bool]$robotNote
    $noteH = 0
    if ($robotNote) { $noteH = Px 26; $ui.MapRobotNote.SetBounds($M, $top, $canvasW, (Px 20)) }
    $ui.MapCanvas.SetBounds($M, ($top + $noteH), $canvasW, ($H - $top - $noteH - $M))

    $x = $M + $canvasW + (Px 16)
    $colW = $W - $M - $x
    $y = $top
    # Route picker, with Left and Right joined edge to edge at its right end.
    $sideW = Px 60
    $ui.MapSideR.SetBounds(($x + $colW - $sideW), $y, $sideW, (Px 30))
    $apart = -1
    if ($script:LookOn) { $apart = Px 6 }
    $ui.MapSideL.SetBounds(($x + $colW - 2 * $sideW - $apart), $y, $sideW, (Px 30))
    $routeW = $colW - 2 * $sideW - (Px 8)
    if ($script:LookOn) { $routeW -= $apart }
    $ui.MapRouteBox.SetBounds($x, ($y + [int]((Px 30) - $ui.MapRouteBox.Height) / 2), $routeW, $ui.MapRouteBox.Height)
    $y += (Px 30) + (Px 8)
    if ($script:Plan.On) {
        foreach ($ctl in $ui.MapNormalControls) { $ctl.Visible = $false }
        $ui.MapCloudNote.Visible = $false
        $ui.MapRejected.Visible = $false
        # Update-PlanLayout hides the parts that have nothing to show.
        foreach ($ctl in $ui.PlanControls) { $ctl.Visible = $true }
        Update-PlanLayout $x $y $colW ($H - $M)
        $size = New-Object System.Drawing.Size($W, $H)
        if ($form.ClientSize -ne $size) { $form.ClientSize = $size }
        $form.ResumeLayout($false)
        return
    }
    foreach ($ctl in $ui.PlanControls) { $ctl.Visible = $false }
    foreach ($ctl in $ui.MapNormalControls) { $ctl.Visible = $true }
    # Whole field and Draw a plan share a row.
    $halfW = [int](($colW - (Px 8)) / 2)
    $ui.MapWholeButton.SetBounds($x, $y, $halfW, (Px 30))
    $ui.PlanOpenButton.SetBounds(($x + $halfW + (Px 8)), $y, ($colW - $halfW - (Px 8)), (Px 30))
    $y += (Px 30) + (Px 12)
    $cloudTop = $y
    $hasNote = [bool]$ui.MapCloudNote.Text
    $ui.MapCloudNote.Visible = $hasNote
    if ($hasNote) {
        Set-WrappedLabel $ui.MapCloudNote $x $y $colW
        if ($ui.MapCloudNote.Height -gt (Px 48)) { $ui.MapCloudNote.Height = Px 48 }
        $y += $ui.MapCloudNote.Height + (Px 6)
    }
    $y += Px 10
    $cloudExtra = $y - $cloudTop - (Px 4)
    $ui.MapSessionsLabel.SetBounds($x, $y, ($colW - (Px 72)), (Px 16))
    $ui.MapRefresh.Location = New-Object System.Drawing.Point(($x + $colW - $ui.MapRefresh.PreferredSize.Width), ($y - (Px 1)))
    $y += Px 24
    # The list gives up height on a short screen so the miss table keeps room.
    $listH = [math]::Min((Px 152), [math]::Max((Px 72), ($H - (Px 488) - (Px 38) - $cloudExtra)))
    $ui.MapList.SetBounds($x, $y, $colW, $listH)
    $y += $listH
    $hasRejected = [bool]$ui.MapRejected.Text
    $ui.MapRejected.Visible = $hasRejected
    if ($hasRejected) {
        $y += Px 8
        Set-WrappedLabel $ui.MapRejected $x $y $colW
        # A long note is cut at about four lines. The full text is in Details.
        if ($ui.MapRejected.Height -gt (Px 56)) { $ui.MapRejected.Height = Px 56 }
        $y += $ui.MapRejected.Height
    }
    $y += Px 16
    $ui.MapLine.SetBounds($x, $y, $colW, 1)
    $y += Px 16
    $ui.MapRunLabel.SetBounds($x, $y, $colW, (Px 16))
    $y += Px 24
    Set-WrappedLabel $ui.MapRunSummary $x $y $colW
    $y += $ui.MapRunSummary.Height + (Px 8)
    $keyH = Px 18
    $keyY = $H - $M - $keyH
    $tableH = [math]::Max(($keyY - (Px 8) - $y), (Px 60))
    $ui.MapTable.SetBounds($x, $y, $colW, $tableH)
    $third = [int]($colW / 3)
    $ui.MapKeyGood.SetBounds($x, $keyY, $third, $keyH)
    $ui.MapKeyWarn.SetBounds(($x + $third), $keyY, $third, $keyH)
    $ui.MapKeyBad.SetBounds(($x + 2 * $third), $keyY, ($colW - 2 * $third), $keyH)

    $size = New-Object System.Drawing.Size($W, $H)
    if ($form.ClientSize -ne $size) { $form.ClientSize = $size }
    $form.ResumeLayout($false)
}

# Switches between the Upload and Route Map views. NoLoad is for -SelfTest, which
# fills the data itself.
function Set-View {
    param([string]$View, [switch]$NoLoad)
    $ui = $script:Ui
    if ($script:View -eq $View) { return }
    $script:View = $View
    $isMap = ($View -eq 'map')
    foreach ($ctl in $ui.UploadControls) { $ctl.Visible = (-not $isMap) }
    foreach ($ctl in $ui.MapControls) { $ctl.Visible = $isMap }
    Update-ViewButtons
    Update-Layout
    # The window changed size, so keep it on the screen in either view.
    Move-FormOnScreen
    if ($isMap -and (-not $NoLoad)) { Start-MapRefresh }
}

function Move-FormOnScreen {
    try {
        $form = $script:Ui.Form
        $wa = [System.Windows.Forms.Screen]::FromControl($form).WorkingArea
        $left = [math]::Max($wa.Left, [math]::Min($form.Left, ($wa.Right - $form.Width)))
        $topPos = [math]::Max($wa.Top, [math]::Min($form.Top, ($wa.Bottom - $form.Height)))
        if (($left -ne $form.Left) -or ($topPos -ne $form.Top)) { $form.Location = New-Object System.Drawing.Point($left, $topPos) }
    } catch { }
}

function Switch-MapWhole {
    $script:Map.Whole = -not $script:Map.Whole
    Update-ViewButtons
    $script:Ui.MapCanvas.Invalidate()
}

function Select-MapSession {
    if ($script:MapFilling) { return }
    $lv = $script:Ui.MapList
    if ($lv.SelectedItems.Count -eq 0) { return }
    $i = [int]$lv.SelectedItems[0].Tag
    $script:Map.Selected = $i
    $script:Map.SelectedFp = [string]$script:Map.Sessions[$i].Fingerprint
    # A recording of a taught route brings that route's prediction up with it.
    $s = $script:Map.Sessions[$i]
    if (($s.Source -eq 'cloud') -and $s.ForSlot -and ($s.ForSlot -ine $script:Cloud.Route) -and (Test-CloudRouteKnown ([string]$s.ForSlot))) {
        $script:Cloud.Route = [string]$s.ForSlot
        Update-CloudControls
    }
    $script:Ui.MapCanvas.Invalidate()
}

# The same folder Record results saves into.
function Get-ResultsFolder {
    return (Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Scourge Robot Data')
}

# Reads the results folder on a background thread, so a big folder never freezes
# the window. The file being recorded right now is left out until it is finished.
function Start-MapLoad {
    if ($script:MapLoading) { $script:MapReload = $true; return }
    $script:MapLoading = $true
    $script:MapReload = $false
    $script:Map.Loading = $true
    $script:Ui.MapCanvas.Invalidate()
    try {
        $skip = @()
        if ($script:Recording -and $script:ResultsPath) { $skip = @($script:ResultsPath) }
        Start-BgJob $MapBody @{ Folder = (Get-ResultsFolder); Skip = $skip; Cache = $script:MapCache } {
            param($r)
            $script:MapLoading = $false
            $script:Map.Loading = $false
            Set-MapData $r
            if ($script:MapReload) { Start-MapLoad }
        }
    } catch {
        # Could not even start: say so, instead of leaving "Reading recordings..." up.
        $script:MapLoading = $false
        $script:Map.Loading = $false
        Set-MapData @{ Status = 'error'; Error = ('Could not start reading the recordings: ' + $_.Exception.Message) }
    }
}

# Takes what Read-ScourgeResults returned (the local results files) and shows it
# together with the cloud recordings.
function Set-MapData {
    param($R)
    $m = $script:Map
    $m.Loaded = $true
    $m.Error = ''
    if ($R.Status -eq 'ok') {
        $m.Local = @($R.Sessions)
        $m.Rejected = @($R.Rejected)
    } else {
        $m.Local = @()
        $m.Rejected = @()
        $m.Error = [string]$R.Error
        if (-not $m.Error) { $m.Error = 'Could not read the recordings.' }
    }
    Update-MapSessions
}

# Local recordings plus cloud recordings (a recording that is in both shows once). Keeps
# the selection if that recording is still there, otherwise picks the last run, or the
# newest recording, and redraws everything that depends on it.
function Update-MapSessions {
    $m = $script:Map
    $m.Sessions = @(Merge-MapSessions $m.Local $script:Cloud.Sessions)
    $script:MirrorCache.Clear()
    $prevFp = [string]$m.SelectedFp
    $sel = -1
    if ($m.SelectedFp) {
        for ($i = 0; $i -lt $m.Sessions.Count; $i++) { if ($m.Sessions[$i].Fingerprint -eq $m.SelectedFp) { $sel = $i } }
    }
    if ($sel -lt 0) {
        for ($i = $m.Sessions.Count - 1; $i -ge 0; $i--) { if (($m.Sessions[$i].Kind -eq 'run') -and (Test-MapSessionShown $m.Sessions[$i])) { $sel = $i; break } }
    }
    if ($sel -lt 0) {
        for ($i = $m.Sessions.Count - 1; $i -ge 0; $i--) { if ($m.Sessions[$i].Kind -eq 'run') { $sel = $i; break } }
    }
    if (($sel -lt 0) -and ($m.Sessions.Count -gt 0)) { $sel = $m.Sessions.Count - 1 }
    $m.Selected = $sel
    if ($sel -ge 0) { $m.SelectedFp = [string]$m.Sessions[$sel].Fingerprint } else { $m.SelectedFp = '' }
    # A newly chosen cloud recording of a taught route brings that route up with it.
    if (($sel -ge 0) -and ($m.SelectedFp -ne $prevFp)) {
        $s = $m.Sessions[$sel]
        if (($s.Source -eq 'cloud') -and $s.ForSlot -and (Test-CloudRouteKnown ([string]$s.ForSlot))) { $script:Cloud.Route = [string]$s.ForSlot }
    }
    Update-MapPanel
}

# The first predicted route under this key, or $null.
function Get-CloudSimRoute {
    param([string]$Key)
    $cl = $script:Cloud
    if (($null -eq $cl.Data) -or ($null -eq $cl.Data.Sim)) { return $null }
    foreach ($r in $cl.Data.Sim.Routes) { if ([string]$r.Key -ieq $Key) { return $r } }
    return $null
}

# Which routine a recorded run belongs to: the taught slot letter (A, B, C), the key of the predicted
# route whose label is the run's label ('oskills', 'backup'), 'Skills', 'RECF' or 'AWP'.
# A taught route wins, then the label of a predicted route, then length (a run past SkillsRunMinSeconds
# cannot be a match auton), then the label the robot recorded. Nothing is stored: this is worked out
# each time the list is drawn.
function Get-RunRoutine {
    param($S)
    $slot = ''
    if ($null -ne $S.ForSlot) { $slot = ([string]$S.ForSlot).Trim() }
    if ($slot) { return $slot }
    $label = ([string]$S.Build).Trim()
    $n = @($S.T).Count
    $long = (($n -ge 2) -and (([double]$S.T[$n - 1] - [double]$S.T[0]) -gt $script:SkillsRunMinSeconds))
    $cl = $script:Cloud
    if ($label -and ($null -ne $cl.Data) -and ($null -ne $cl.Data.Sim)) {
        foreach ($r in $cl.Data.Sim.Routes) {
            # A long run is not filed under a match field route, whose runs stop at 15 s.
            if (($long -and ([string]$r.Field -ceq 'override')) -or (-not [string]$r.Label)) { continue }
            if (([string]$r.Label).Trim() -ieq $label) { return [string]$r.Key }
        }
    }
    if ($label -match '^(?i)taught\s+([abc])$') { return $Matches[1].ToUpper() }
    # Predictions from before routes carried a label: these two Skills routines are found by name. Both run
    # past SkillsRunMinSeconds, so they are checked before the length rule.
    # A driven Pinnacle run (Rec driver's "Rec RECF 92") is long too: it goes under RECF Skills, on the Pinnacle field.
    if (($label -like 'rec recf*') -and ($null -ne (Get-CloudSimRoute 'recfskills'))) { return 'recfskills' }
    if (($label -ieq 'OSkills') -and ($null -ne (Get-CloudSimRoute 'oskills'))) { return 'oskills' }
    if (($label -ieq 'Skills 5+5') -and ($null -ne (Get-CloudSimRoute 'skills55'))) { return 'skills55' }
    if ($long) { return 'Skills' }
    if ($label -ieq 'skills') { return 'Skills' }
    if ($label -like 'RECF*') { return 'RECF' }
    return 'AWP'
}

# Whether the session list shows this recording for the picked route. Only runs under AWP, the
# Skills field routes, the built-in match field routes and RECF are sorted; every other pick (a
# taught route, another fixed-start route) and every recording that is not a run is shown as
# before, so nothing becomes unreachable.
function Test-MapSessionShown {
    param($S)
    if ([string]$S.Kind -ne 'run') { return $true }
    $route = [string]$script:Cloud.Route
    $picked = Get-CloudSimRoute $route
    $want = ''
    if ($route -ieq 'AWP') { $want = 'AWP' }
    elseif ($route -ieq 'skills') { $want = 'Skills' }
    elseif ((Get-CloudRouteField) -ceq 'skills') { $want = $route }
    elseif (($null -ne $picked) -and $picked.Builtin -and ([string]$picked.Field -ceq 'override')) { $want = $route }
    elseif ($route -ieq 'recfskills') { $want = 'recfskills' }
    elseif ($route -like 'recf*') { $want = 'RECF' }
    if (-not $want) { return $true }
    $got = Get-RunRoutine $S
    if ($got -ieq $want) { return $true }
    # A taught run shows under its own route; if that route is not in the picker, AWP keeps it.
    if (($want -eq 'AWP') -and ($got -ine 'Skills') -and ($got -ine 'RECF') -and ($got -ine 'AWP') -and (-not (Test-CloudRouteKnown $got))) { return $true }
    return $false
}

# Two recordings are the same one when kind, side, sample count, and first and last
# sample time agree. The local file reader and the cloud copy can both hold one.
function Get-SessionDedupeKey {
    param($S)
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $n = $S.X.Length
    $first = 0.0
    $last = 0.0
    if ($n -gt 0) { $first = [math]::Round($S.T[0] * 1000.0); $last = [math]::Round($S.T[$n - 1] * 1000.0) }
    return ([string]$S.Kind + '|' + [string]$S.WasSide + '|' + $n + '|' + $first.ToString($inv) + '|' + $last.ToString($inv))
}

# Local recordings first, then any cloud recording that is not already among them,
# oldest to newest. With no cloud recordings the local list is returned untouched.
function Merge-MapSessions {
    param($Local, $Cloud)
    $cloudCount = 0
    if ($null -ne $Cloud) { $cloudCount = @($Cloud).Count }
    if ($cloudCount -eq 0) { return @($Local) }
    $seen = @{}
    $all = New-Object System.Collections.ArrayList
    foreach ($s in @($Local)) { $seen[(Get-SessionDedupeKey $s)] = $true; [void]$all.Add($s) }
    foreach ($s in @($Cloud)) {
        $k = Get-SessionDedupeKey $s
        if ($seen.ContainsKey($k)) { continue }
        $seen[$k] = $true
        [void]$all.Add($s)
    }
    return @($all.ToArray() | Sort-Object { $_.When }, { $_.Order })
}

# Fills the session list, the rejection note, and the last-run table.
function Update-MapPanel {
    $ui = $script:Ui
    $m = $script:Map
    $c = $script:Colors
    $f = $script:Fonts
    $inv = [System.Globalization.CultureInfo]::InvariantCulture

    $script:MapFilling = $true
    try {
        $lv = $ui.MapList
        $lv.BeginUpdate()
        $lv.Items.Clear()
        # Newest first. The item remembers its place in the session list.
        for ($i = $m.Sessions.Count - 1; $i -ge 0; $i--) {
            $s = $m.Sessions[$i]
            if (-not (Test-MapSessionShown $s)) { continue }
            $item = New-Object System.Windows.Forms.ListViewItem((Get-KindLabel ([string]$s.Kind) ([string]$s.WasSide)))
            [void]$item.SubItems.Add((Format-MapWhen ([string]$s.When)))
            [void]$item.SubItems.Add([string]$s.Rows)
            $item.Tag = $i
            [void]$lv.Items.Add($item)
            if ($i -eq $m.Selected) { $item.Selected = $true; $item.EnsureVisible() }
        }
        $lv.EndUpdate()
    } finally { $script:MapFilling = $false }

    # Rejected recordings: say so plainly. Newest three, then a count.
    $lines = New-Object System.Collections.Generic.List[string]
    if ($m.Error) { [void]$lines.Add($m.Error) }
    $n = $m.Rejected.Count
    for ($i = $n - 1; ($i -ge 0) -and ($i -ge ($n - 3)); $i--) { [void]$lines.Add([string]$m.Rejected[$i].Text) }
    if ($n -gt 3) { [void]$lines.Add('and ' + ($n - 3) + ' more rejected recordings.') }
    $ui.MapRejected.Text = ($lines.ToArray() -join "`n")
    # The note on screen is cut short when long, so the whole text also goes to Details (once per change).
    $fullNote = (@($m.Rejected | ForEach-Object { [string]$_.Text }) -join ' ')
    if ($fullNote -ne $script:MapNoteLogged) {
        $script:MapNoteLogged = $fullNote
        if ($fullNote) { Add-LogText ('Route Map: ' + $fullNote) }
    }

    # Last run: the newest recording of kind run.
    $run = $null
    for ($i = $m.Sessions.Count - 1; $i -ge 0; $i--) { if ($m.Sessions[$i].Kind -eq 'run') { $run = $m.Sessions[$i]; break } }
    $tbl = $ui.MapTable
    $tbl.BeginUpdate()
    $tbl.Items.Clear()
    $ui.MapRunSummary.ForeColor = $c.Muted
    if ($null -eq $run) {
        $ui.MapRunSummary.Text = 'No run recorded yet.'
    } else {
        $rows = @(Get-MissRows $run)
        $worst = $null
        $worstStep = 0
        $failed = 0
        foreach ($r in $rows) {
            if (($null -ne $r.Miss) -and (($null -eq $worst) -or ($r.Miss -gt $worst))) { $worst = $r.Miss; $worstStep = $r.Step }
            if ($r.Ok -eq 0) { $failed++ }
            $label = [string]$r.Type
            if ($r.Step -ge 0) { $label = ([string]$r.Step) + ' ' + $label }
            if ($r.Ok -eq 0) { $label += ' (failed)' }
            $item = New-Object System.Windows.Forms.ListViewItem($label)
            $item.UseItemStyleForSubItems = $false
            $missText = '-'
            if ($null -ne $r.Miss) { $missText = $r.Miss.ToString('0.0', $inv) }
            $missCell = $item.SubItems.Add($missText)
            $missCell.Font = $f.Strong
            $missCell.ForeColor = $c.Muted
            if ($r.Band -eq 'good') { $missCell.ForeColor = $c.Good }
            elseif ($r.Band -eq 'warn') { $missCell.ForeColor = $c.Warn }
            elseif ($r.Band -eq 'bad') { $missCell.ForeColor = $c.Bad }
            $turnText = '-'
            if ($null -ne $r.HMiss) { $turnText = $r.HMiss.ToString('0.0', $inv) }
            $turnCell = $item.SubItems.Add($turnText)
            $turnCell.ForeColor = $c.Muted
            [void]$tbl.Items.Add($item)
        }
        $summary = Format-MapWhen ([string]$run.When)
        if ($rows.Count -eq 0) {
            $summary += '. This run has no step results.'
        } else {
            $summary += '. ' + $rows.Count + ' steps.'
            if ($null -ne $worst) {
                $summary += ' Worst miss ' + $worst.ToString('0.0', $inv) + ' in at step ' + $worstStep + '.'
                $band = Get-MissBand $worst
                if ($band -eq 'good') { $ui.MapRunSummary.ForeColor = $c.Good }
                elseif ($band -eq 'bad') { $ui.MapRunSummary.ForeColor = $c.Bad }
                else { $ui.MapRunSummary.ForeColor = $c.Text }
            }
            if ($failed -gt 0) { $summary += ' ' + $failed + ' did not finish.' }
        }
        $ui.MapRunSummary.Text = $summary
    }
    $tbl.EndUpdate()
    Update-CloudControls
    if ($script:View -eq 'map') { Update-MapLayout }
    $ui.MapCanvas.Invalidate()
}

# ---------------------------------------------------------------------------
# Route Map from the team relay (the relay address is $script:RelayBase, and the team password
# saved at startup goes with every request). Opening the tab, Refresh, and a good Send each fetch; the last good
# answer is kept per build in Documents\Scourge Robot Data\map-cloud-<tag>.json and drawn when there is
# no network. Nothing waits on the network: the cache and the fetch are background jobs.
# ---------------------------------------------------------------------------

# The results address ends in /results; the map lives next to it at /map.
function Get-MapCloudUrl {
    param([string]$ResultsUrl)
    if (-not $ResultsUrl) { return '' }
    $u = $ResultsUrl.TrimEnd('/')
    if ($u -match '^(.*)/results$') { return $Matches[1] + '/map' }
    return $u + '/map'
}

# One saved copy per build: the prediction depends on the code, and offline the Route Map should
# show the picked build's own. With no build (or an odd tag) it is the single copy older
# versions of the uploader kept, which is also what a build with no copy of its own falls back to.
function Get-CloudCachePath {
    param([string]$Tag = '')
    if (($Tag -match '^[A-Za-z0-9._-]+$') -and ($Tag -notmatch '^\.+$')) { return (Join-Path (Get-ResultsFolder) ('map-cloud-' + $Tag + '.json')) }
    return (Join-Path (Get-ResultsFolder) 'map-cloud.json')
}

# The relay session token (what login gives back, never the password), kept encrypted for this Windows user (DPAPI) in %APPDATA%.
function Read-TeamCode {
    try {
        if (-not (Test-Path -LiteralPath $script:SettingsPath)) { return '' }
        $d = [System.IO.File]::ReadAllText($script:SettingsPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($null -eq $d.PSObject.Properties['session']) { return '' }
        $enc = [string]$d.session
        if (-not $enc) { return '' }
        $sec = ConvertTo-SecureString -String $enc
        $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) } finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    } catch { return '' }
}

function Save-TeamCode {
    param([string]$Code)
    New-Item -ItemType Directory -Path (Split-Path $script:SettingsPath -Parent) -Force | Out-Null
    $enc = ConvertTo-SecureString -String $Code -AsPlainText -Force | ConvertFrom-SecureString
    # Only the session token is kept (key session). Writing the whole file drops any old team_code value.
    $json = @{ session = $enc } | ConvertTo-Json
    [System.IO.File]::WriteAllText($script:SettingsPath, $json, (New-Object System.Text.UTF8Encoding($false)))
}

# The settings file holds only the code, so clearing it removes the file.
function Clear-TeamCode {
    Remove-Item -LiteralPath $script:SettingsPath -Force -ErrorAction SilentlyContinue
}

function Initialize-Cloud {
    $cl = $script:Cloud
    if ($cl.Inited) { return }
    $cl.Inited = $true
    $cl.Code = Read-TeamCode
}

# ---------------------------------------------------------------------------
# The team password. The relay refuses every request without it, so the app asks for it
# before it checks or downloads anything, keeps it (encrypted, above), and asks again
# whenever the relay says it was not accepted.
# ---------------------------------------------------------------------------

# True while the password window is open, so a second refusal does not open a second one.
$script:AskingPassword = $false
# When a refusal last turned out to be a stale answer for an older password, so the same request is
# not retried again and again.
$script:Last401Retry = [datetime]::MinValue

# The password window. Built here and shown by Request-TeamPassword, so -SelfTest can build it without
# a person. Its controls live in $script:Dlg so the event handlers can reach them. OK checks the
# password with the relay (GET /session) before it closes; a wrong one stays open with a message.
function New-PasswordDialog {
    param([string]$Prompt = 'Enter the team password to use the uploader.', [string]$Note = '', [string]$Action = 'Continue')
    $c = $script:Colors
    $f = $script:Fonts
    $W = Px 400
    $M = Px 22
    $inner = $W - 2 * $M
    $dl = @{ Code = '' }
    $script:Dlg = $dl
    $form = New-AppDialog '40217S Scourge' $W 10
    $dl.Form = $form
    $y = Px 20
    $dl.Prompt = New-Label $Prompt 0 0 10 10 $f.Base $c.Text
    $dl.Prompt.AutoEllipsis = $false
    Set-WrappedLabel $dl.Prompt $M $y $inner
    $y += $dl.Prompt.Height + (Px 12)
    $dl.Box = New-Object System.Windows.Forms.TextBox
    $dl.Box.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $dl.Box.MaxLength = 128
    if ($script:LookOn) { Set-FieldLook $dl.Box }
    $dl.Box.UseSystemPasswordChar = $true
    $dl.Box.SetBounds($M, $y, $inner, $dl.Box.PreferredHeight)
    $y += $dl.Box.Height + (Px 6)
    $dl.Error = New-Label $Note $M $y $inner (Px 36) $f.Small $c.Bad
    $dl.Error.AutoEllipsis = $false
    $y += (Px 36) + (Px 6)
    $bw = Px 104
    $dl.Ok = New-FlatButton $Action ($M + $inner - $bw) $y $bw (Px 32) $false
    Set-PrimaryLook $dl.Ok
    $dl.Cancel = New-FlatButton 'Cancel' ($dl.Ok.Left - (Px 8) - $bw) $y $bw (Px 32) $false
    $dl.Cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $y += (Px 32) + (Px 18)
    $form.ClientSize = New-Object System.Drawing.Size($W, $y)
    $form.Controls.AddRange(@($dl.Prompt, $dl.Box, $dl.Error, $dl.Ok, $dl.Cancel))
    $form.AcceptButton = $dl.Ok
    $form.CancelButton = $dl.Cancel
    $dl.Ok.Add_Click({
        Invoke-Safe {
            $d = $script:Dlg
            $text = $d.Box.Text.Trim()
            if (-not $text) { return }
            if ($text -notmatch '^[\x20-\x7e]{1,128}$') {
                $d.Error.ForeColor = $script:Colors.Bad
                $d.Error.Text = 'Type the password exactly as the programmer gave it.'
                return
            }
            $d.Ok.Enabled = $false
            $d.Cancel.Enabled = $false
            $d.Box.Enabled = $false
            $d.Error.ForeColor = $script:Colors.Muted
            $d.Error.Text = 'Checking...'
            $d.Error.Refresh()
            $d.Form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
            $check = $null
            try { $check = Invoke-TeamLogin -RelayBase $script:RelayBase -Password $text } finally { $d.Form.Cursor = [System.Windows.Forms.Cursors]::Default }
            $text = $null
            $d.Ok.Enabled = $true
            $d.Cancel.Enabled = $true
            $d.Box.Enabled = $true
            if ($check.Status -eq 'ok') {
                $d.Code = [string]$check.Session
                $d.Form.DialogResult = [System.Windows.Forms.DialogResult]::OK
                $d.Form.Close()
                return
            }
            $d.Error.ForeColor = $script:Colors.Bad
            if ($check.Status -eq 'unauthorized') {
                $d.Error.Text = 'That password was not accepted.'
                $d.Box.Clear()
            } elseif ($check.Status -eq 'notsetup') {
                $d.Error.Text = 'The team service isn''t switched on yet. Try again later.'
            } elseif ($check.Status -eq 'ratelimited') {
                $d.Error.Text = Get-RelayBusyText
            } elseif ($check.Status -eq 'offline') {
                $d.Error.Text = 'Could not reach the team service. Check the internet connection and try again.'
            } else {
                $d.Error.Text = 'The team service did not answer properly. Try again in a moment.'
            }
            [void]$d.Box.Focus()
        }
    })
    $form.Add_Shown({ try { [void]$script:Dlg.Box.Focus() } catch { } })
    return $form
}

# Asks for the team password. A password the relay accepts is saved (encrypted) and becomes the one the
# app uses. Returns $true when one was saved, $false when the window was cancelled.
function Request-TeamPassword {
    param([string]$Prompt = 'Enter the team password to use the uploader.', [string]$Note = '', [string]$Action = 'Continue')
    if ($script:AskingPassword) { return $false }
    $script:AskingPassword = $true
    $form = $null
    try {
        $form = New-PasswordDialog -Prompt $Prompt -Note $Note -Action $Action
        $res = $form.ShowDialog($script:Ui.Form)
        $code = [string]$script:Dlg.Code
        if (($res -ne [System.Windows.Forms.DialogResult]::OK) -or (-not $code)) { return $false }
    } finally {
        $script:AskingPassword = $false
        if ($null -ne $form) { $form.Dispose() }
    }
    Initialize-Cloud
    $cl = $script:Cloud
    $cl.Code = $code
    $cl.Unauthorized = $false
    try { Save-TeamCode $code } catch { Add-LogText 'The team password could not be saved on this computer, so it will be asked for again next time.' }
    return $true
}

# The relay said 401 to something. When the saved password really is wrong (the relay says so again), it
# is forgotten and the window asks for the new one; the app closes if that is cancelled. Returns $true when
# the caller should try its request again (a new password was saved, or the refusal was for an older one),
# $false when it should not.
function Resolve-RelayUnauthorized {
    if ($script:AskingPassword) { return $false }
    Initialize-Cloud
    $cur = [string]$script:Cloud.Code
    if ($cur) {
        # Quick check on the UI thread (8 s at most) with a wait cursor. Only a 401 from the relay forgets the password;
        # no answer, a 429 or a 503 keep it, so the app keeps working offline with the builds on disk.
        $t = $null
        $oldCursor = [System.Windows.Forms.Cursor]::Current
        try {
            [System.Windows.Forms.Cursor]::Current = [System.Windows.Forms.Cursors]::WaitCursor
            $t = Test-TeamSession -RelayBase $script:RelayBase -Code $cur -TimeoutSec 8
        } finally { [System.Windows.Forms.Cursor]::Current = $oldCursor }
        if ($t.Status -eq 'ok') {
            if (((Get-Date) - $script:Last401Retry).TotalSeconds -lt 20) { return $false }
            $script:Last401Retry = Get-Date
            return $true
        }
        # Only a refusal from the relay forgets the password; no answer at all does not.
        if ($t.Status -ne 'unauthorized') { return $false }
    }
    try { Clear-TeamCode } catch { }
    $script:Cloud.Code = ''
    if (Request-TeamPassword -Prompt 'The team password was not accepted. Enter it again to keep using the uploader.') { return $true }
    try { $script:Ui.Form.Close() } catch { }
    return $false
}

# The Change team password link: asks for a new password. Cancelling keeps the one in use.
function Switch-TeamPassword {
    if ($script:Busy) { Set-Status 'Wait for the current task to finish, then change the team password.' 'info'; return }
    if (Request-TeamPassword -Prompt 'Enter the new team password.' -Action 'Save') {
        Add-LogText 'The team password was changed.'
        # A recording that went out without reaching the map can be sent again now.
        if ($script:NeedsCodeFile -and (-not $script:SendPath) -and (Test-Path -LiteralPath $script:NeedsCodeFile)) {
            $script:SendPath = $script:NeedsCodeFile
            $script:NeedsCodeFile = ''
            $script:Ui.SendButton.Enabled = (-not $script:Recording) -and (-not $script:Busy) -and (Test-HaveResults)
        }
        Start-CloudFetch
    }
}

function Format-CloudWhen {
    param([string]$Iso)
    if (-not $Iso) { return 'an earlier visit' }
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    try {
        $styles = [System.Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal'
        return [datetime]::Parse($Iso, $inv, $styles).ToLocalTime().ToString('MMM d, h:mm tt', $inv)
    } catch { return $Iso }
}

# "build-70-abc1234" reads as "build 70" in a sentence. A kept build reads as its name with the
# number after it, "Practice auton (Build 70)".
function Get-BuildTagLabel {
    param([string]$Tag)
    if ($Tag -and $script:Kept.ContainsKey($Tag)) { return (Get-BuildDisplayName $Tag) }
    $n = Get-TagNumber $Tag
    if ($n) {
        $program = Get-TagProgramName $Tag
        if ($program) { return ($program + ' (build ' + $n + ')') }
        return 'build ' + $n
    }
    return $Tag
}

# AWP first, then the built-in match field routes (BACKUP) and the Skills field routes (Skills, OSkills, ...),
# each in the prediction's order, then the Pinnacle ones such as RECF, then each taught route found in the
# prediction or the recordings. The list comes from the prediction, so a new routine shows up without a new app.
function Get-CloudRoutes {
    $cl = $script:Cloud
    $list = New-Object System.Collections.ArrayList
    [void]$list.Add(@{ Key = 'AWP'; Label = 'AWP' })
    $keys = @{}
    $builtins = New-Object System.Collections.ArrayList
    $skills = New-Object System.Collections.ArrayList
    $own = @{}
    $pinnacle = @{}
    if ($null -ne $cl.Data) {
        if ($null -ne $cl.Data.Sim) {
            foreach ($r in $cl.Data.Sim.Routes) {
                $label = [string]$r.Name
                $k = [string]$r.Key
                if ([string]$r.Field -ceq 'skills') {
                    if (-not $label) { if ($k -ceq 'skills') { $label = 'Skills' } else { $label = $k } }
                    if (-not $own.ContainsKey($k)) { $own[$k] = $true; [void]$skills.Add(@{ Key = $k; Label = $label }) }
                } elseif ([string]$r.Field -ceq 'pinnacle') {
                    if (-not $label) { $label = $k }
                    $pinnacle[$k] = $label
                } elseif ($k -ine 'AWP') {
                    # A built-in routine's Left and Right are one entry, like AWP's.
                    if ($r.Builtin) {
                        if (-not $label) { $label = $k }
                        if (-not $own.ContainsKey($k)) { $own[$k] = $true; [void]$builtins.Add(@{ Key = $k; Label = $label }) }
                    } else { $keys[$k] = $true }
                }
            }
        }
        foreach ($k in @($own.Keys)) { $keys.Remove($k) }
        if ($null -ne $cl.Data.Recorded) { foreach ($r in $cl.Data.Recorded.Routes) { if (([string]$r.Slot -ine 'AWP') -and ([string]$r.Slot -ine 'skills') -and (-not $own.ContainsKey([string]$r.Slot)) -and (-not $pinnacle.ContainsKey([string]$r.Slot))) { $keys[[string]$r.Slot] = $true } } }
    }
    foreach ($e in $builtins) { [void]$list.Add($e) }
    foreach ($e in $skills) { [void]$list.Add($e) }
    foreach ($k in @($pinnacle.Keys | Sort-Object)) { [void]$list.Add(@{ Key = [string]$k; Label = [string]$pinnacle[$k] }) }
    foreach ($k in @($keys.Keys | Sort-Object)) { [void]$list.Add(@{ Key = [string]$k; Label = ('Taught ' + $k) }) }
    return $list
}

function Test-CloudRouteKnown {
    param([string]$Key)
    foreach ($r in @(Get-CloudRoutes)) { if ([string]$r.Key -ieq $Key) { return $true } }
    return $false
}

# The field a route is on: 'pinnacle' or 'skills' when the prediction says so (and 'skills' for the
# Skills route), otherwise 'override'.
function Get-CloudRouteField {
    $cl = $script:Cloud
    if (($null -ne $cl.Data) -and ($null -ne $cl.Data.Sim)) {
        foreach ($r in $cl.Data.Sim.Routes) {
            if (([string]$r.Key -ieq [string]$cl.Route) -and ([string]$r.Field -ceq 'pinnacle')) { return 'pinnacle' }
            if (([string]$r.Key -ieq [string]$cl.Route) -and ([string]$r.Field -ceq 'skills')) { return 'skills' }
        }
    }
    if ([string]$cl.Route -ieq 'skills') { return 'skills' }
    return 'override'
}

# The field on screen: while a plan has lines it stays on the plan's field, otherwise it follows the picked route.
function Get-ViewFieldName {
    $p = $script:Plan
    # A plan is sent on the Override field even from a Skills view, but the Skills field stays on screen.
    if ($p.On -and (@($p.Lines).Count -gt 0) -and $p.Field) { if ($p.ViewField) { return [string]$p.ViewField }; return [string]$p.Field }
    return (Get-CloudRouteField)
}

# The Skills and Pinnacle field routes run once from a fixed start, so they have no side to pick and are never mirrored.
function Test-CloudFixedRoute {
    return ((Get-CloudRouteField) -cne 'override')
}

# The side the field is drawn from: Left for Skills and Pinnacle, otherwise the picked side.
function Get-CloudViewSide {
    if ((Test-CloudFixedRoute) -or ((Get-ViewFieldName) -ceq 'pinnacle')) { return 'L' }
    $only = Get-CloudOnlySide
    if ($only) { return $only }
    return [string]$script:Cloud.Side
}

# A built-in routine the prediction has on one side only (solo AWP refuses a Left start) is shown from that
# side, so picking it never lands on an empty field. The picked side is left alone, so AWP still opens on it
# afterwards. '' for every other route, and while a plan is being drawn (a plan picks its own side).
function Get-CloudOnlySide {
    $cl = $script:Cloud
    if ($script:Plan.On -or ($null -eq $cl.Data) -or ($null -eq $cl.Data.Sim)) { return '' }
    $hasL = $false; $hasR = $false
    foreach ($r in $cl.Data.Sim.Routes) {
        if (([string]$r.Key -ine [string]$cl.Route) -or (-not $r.Builtin) -or ([string]$r.Field -cne 'override')) { continue }
        if ([string]$r.Side -ceq 'L') { $hasL = $true } elseif ([string]$r.Side -ceq 'R') { $hasR = $true }
    }
    if ($hasL -and (-not $hasR)) { return 'L' }
    if ($hasR -and (-not $hasL)) { return 'R' }
    return ''
}

# The predicted route for the picked route and side, or $null.
function Get-CloudPredicted {
    $cl = $script:Cloud
    if (($null -eq $cl.Data) -or ($null -eq $cl.Data.Sim)) { return $null }
    $wantSide = Get-CloudViewSide
    $fixed = Test-CloudFixedRoute
    foreach ($r in $cl.Data.Sim.Routes) {
        # A fixed route has one entry, so its side does not have to match the picker.
        if (([string]$r.Key -ieq [string]$cl.Route) -and ($fixed -or ([string]$r.Side -ceq $wantSide))) {
            if ($fixed) { return $r }
            # The service sends every route in the LEFT frame, the Right entry equal to the Left one.
            # Recordings are drawn on the Right by mirroring them, so the prediction is mirrored the same way.
            if ($wantSide -eq 'R') { return (Get-MirroredSession $r) }
            return $r
        }
    }
    return $null
}

# The cleaned route of a recorded (taught) route, as points in the picked side's frame, or $null.
function Get-CloudClean {
    $cl = $script:Cloud
    if (($null -eq $cl.Data) -or ($null -eq $cl.Data.Recorded)) { return $null }
    foreach ($r in $cl.Data.Recorded.Routes) {
        if ([string]$r.Slot -ine [string]$cl.Route) { continue }
        $xs = New-Object 'System.Collections.Generic.List[double]'
        $ys = New-Object 'System.Collections.Generic.List[double]'
        if ($r.HasStart) { $xs.Add([double]$r.StartX); $ys.Add([double]$r.StartY) }
        foreach ($w in $r.Wp) { $xs.Add([double]$w.X); $ys.Add([double]$w.Y) }
        if ($xs.Count -lt 1) { return $null }
        $x = $xs.ToArray()
        $y = $ys.ToArray()
        if ((Get-CloudViewSide) -eq 'R') {
            $nx = New-Object 'double[]' $x.Length
            $ny = New-Object 'double[]' $x.Length
            for ($i = 0; $i -lt $x.Length; $i++) { $nx[$i] = 0.0 - $y[$i]; $ny[$i] = 0.0 - $x[$i] }
            $x = $nx; $y = $ny
        }
        return @{ X = $x; Y = $y; Marks = @(); Events = @() }
    }
    return $null
}

# Index in Map.Sessions of the newest cloud teach recording for the picked route, or -1.
function Get-CloudRawIndex {
    $m = $script:Map
    for ($i = $m.Sessions.Count - 1; $i -ge 0; $i--) {
        $s = $m.Sessions[$i]
        if (($s.Source -eq 'cloud') -and ([string]$s.Kind -like 'teach*') -and $s.ForSlot -and ([string]$s.ForSlot -ieq [string]$script:Cloud.Route)) { return $i }
    }
    return -1
}

function Get-PredictedLabel {
    $sim = $script:Cloud.Data.Sim
    if ([int]$sim.Build -gt 0) { return ('Build ' + $sim.Build + ', predicted from the code, not a real run') }
    return 'Predicted from the code, not a real run'
}

# The line under the route picker: where the data came from, or what is missing.
function Get-CloudNote {
    $cl = $script:Cloud
    $mapTag = Get-MapTag
    $have = ($null -ne $cl.Data)
    if (-not $cl.Code) {
        if ($cl.Unauthorized) { return 'The team password was not accepted.' }
        return 'The team password is needed to load the predicted route.'
    }
    $lines = New-Object System.Collections.Generic.List[string]
    if ((-not $have) -and $cl.Pending) { $lines.Add('Looking for the route service...') }
    elseif ((-not $have) -and $cl.Fetching) { $lines.Add('Loading the predicted route...') }
    if ($cl.Offline) {
        if ($have) { $lines.Add('Offline, showing data from ' + (Format-CloudWhen $cl.Fetched)) }
        else { $lines.Add('Offline. No saved route data on this device yet.') }
    } elseif ($cl.Error) {
        $t = 'Could not load routes. ' + $cl.Error
        if ($have) { $t += ' Showing data from ' + (Format-CloudWhen $cl.Fetched) + '.' }
        $lines.Add($t)
    }
    if ($have -and ($null -ne $cl.Data.Sim) -and $cl.Data.Sim.Tag -and $mapTag -and ([string]$cl.Data.Sim.Tag -ne $mapTag)) {
        $lines.Add('The prediction is for ' + (Get-BuildTagLabel ([string]$cl.Data.Sim.Tag)) + ', but ' + (Get-BuildTagLabel $mapTag) + ' is picked.')
    }
    if ($have -and ($null -eq $cl.Data.Sim) -and $mapTag) {
        $lines.Add('There is no prediction for ' + (Get-BuildTagLabel $mapTag) + ' yet.')
    }
    if ($have -and $cl.Data.Note) { $lines.Add([string]$cl.Data.Note) }
    if ((Test-CloudFixedRoute) -and (-not $script:Plan.On)) {
        if ((Get-CloudRouteField) -ceq 'pinnacle') { $lines.Add('This route is on the Pinnacle field and runs once from a fixed start, so it has one side.') }
        else { $lines.Add('Skills runs once from a fixed start, so it has one side.') }
    }
    return ($lines.ToArray() -join "`n")
}

# What the card on an empty field says.
function Get-MapEmptyText {
    $cl = $script:Cloud
    if (-not $cl.Code) { return 'The team password is needed to load the predicted route.' }
    if (($null -eq $cl.Data) -and ($cl.Fetching -or $cl.Pending)) { return 'Loading the predicted route...' }
    $mapTag = Get-MapTag
    if ($mapTag) { return ('No prediction for ' + (Get-BuildTagLabel $mapTag) + ' yet.' + "`n" + 'Try Refresh, or pick another build.') }
    return ('No prediction for this build yet.' + "`n" + 'Get the latest build, then Refresh.')
}

# Route list, side buttons, and the note, from the current cloud state.
function Update-CloudControls {
    $ui = $script:Ui
    $cl = $script:Cloud
    if (-not (Test-CloudRouteKnown ([string]$cl.Route))) { $cl.Route = 'AWP' }
    $routes = @(Get-CloudRoutes)
    $keyText = (@($routes | ForEach-Object { [string]$_.Key }) -join '|')
    $script:CloudFilling = $true
    try {
        if ($keyText -ne $cl.Keys) {
            $cl.Keys = $keyText
            $ui.MapRouteBox.BeginUpdate()
            $ui.MapRouteBox.Items.Clear()
            foreach ($r in $routes) { [void]$ui.MapRouteBox.Items.Add([string]$r.Label) }
            $ui.MapRouteBox.EndUpdate()
        }
        $want = 0
        for ($i = 0; $i -lt $routes.Count; $i++) { if ([string]$routes[$i].Key -ieq [string]$cl.Route) { $want = $i } }
        if ($ui.MapRouteBox.SelectedIndex -ne $want) { $ui.MapRouteBox.SelectedIndex = $want }
    } finally { $script:CloudFilling = $false }
    $note = Get-CloudNote
    $ui.MapCloudNote.Text = $note
    if ($cl.Unauthorized -or $cl.Error) { $ui.MapCloudNote.ForeColor = $script:Colors.Bad } else { $ui.MapCloudNote.ForeColor = $script:Colors.Muted }
    Update-ViewButtons
}

# Redraw after a change that is not a new session list.
function Update-CloudView {
    Update-CloudControls
    if ($script:View -eq 'map') { Update-MapLayout }
    $script:Ui.MapCanvas.Invalidate()
}

function Set-CloudData {
    param($Data, [string]$Fetched)
    $cl = $script:Cloud
    $cl.Data = $Data
    $cl.Fetched = $Fetched
    if (($null -ne $Data) -and ($null -ne $Data.Recorded)) { $cl.Sessions = @($Data.Recorded.Sessions) } else { $cl.Sessions = @() }
}

function Set-CloudResult {
    param($R)
    $cl = $script:Cloud
    $cl.Fetching = $false
    $status = [string]$R.Status
    # The answer is for a build that is no longer the picked one: drop it and ask again for the picked one.
    if ($R.Build -and ([string]$R.Build -cne (Get-MapTag))) {
        if ($cl.Code) { $cl.Again = $false; Start-CloudFetch }
        return
    }
    if ($status -eq 'ok') {
        Set-CloudData $R.Data ([string]$R.Fetched)
        $cl.Fresh = $true; $cl.Offline = $false; $cl.Error = ''; $cl.Unauthorized = $false
        # The copy older uploaders kept is no longer needed once a build has its own.
        if ($R.Build) { Remove-Item -LiteralPath (Get-CloudCachePath) -Force -ErrorAction SilentlyContinue }
        if ($R.CacheError) { Add-LogText ('Route Map: could not save the offline copy: ' + [string]$R.CacheError) }
    } elseif ($status -eq 'unauthorized') {
        # A refused password is forgotten and asked for again (Resolve-RelayUnauthorized), then the map is asked for once more.
        $cl.Unauthorized = $true; $cl.Offline = $false; $cl.Error = ''
        if (Resolve-RelayUnauthorized) { $cl.Unauthorized = $false; $cl.Again = $false; Start-CloudFetch; return }
    } elseif ($status -eq 'offline') {
        $cl.Offline = $true; $cl.Error = ''
        Add-LogText 'Route Map: no network, showing the saved copy.'
    } else {
        $cl.Offline = $false
        $cl.Error = [string]$R.Error
        if (-not $cl.Error) { $cl.Error = 'The route service did not answer properly.' }
        Add-LogText ('Route Map: ' + $cl.Error)
    }
    if ($cl.Again -and $cl.Code) { $cl.Again = $false; Start-CloudFetch }
    Update-MapSessions
}

# Shows the saved copy right away, once, without waiting for the network.
function Start-CloudCacheLoad {
    $cl = $script:Cloud
    if ($cl.CacheLoaded) { return }
    $cl.CacheLoaded = $true
    try {
        $mapTag = Get-MapTag
        Start-BgJob $CloudCacheBody @{ Path = (Get-CloudCachePath $mapTag); LegacyPath = (Get-CloudCachePath); Build = $mapTag } {
            param($r)
            # A different build was picked while this was reading: its copy is not the one to show.
            if ($r.Build -and ([string]$r.Build -cne (Get-MapTag))) { return }
            if (($r.Status -eq 'ok') -and (-not $script:Cloud.Fresh)) {
                Set-CloudData $r.Data ([string]$r.Fetched)
                Update-MapSessions
            }
        }
    } catch { }
}

function Start-CloudFetch {
    Initialize-Cloud
    $cl = $script:Cloud
    Start-CloudCacheLoad
    if (-not $cl.Code) { Update-CloudView; return }
    if ($cl.Fetching) { $cl.Again = $true; return }
    if (-not $script:ResultsUrl) {
        # The address comes with the uploader check, which may still be running.
        $cl.Pending = $true
        Update-CloudView
        return
    }
    $cl.Pending = $false
    $cl.Fetching = $true
    $cl.Again = $false
    Update-CloudView
    try {
        $mapTag = Get-MapTag
        Start-BgJob $CloudBody @{ MapUrl = (Get-MapCloudUrl $script:ResultsUrl); Build = $mapTag; Code = [string]$cl.Code; CachePath = (Get-CloudCachePath $mapTag) } {
            param($r)
            Set-CloudResult $r
        }
    } catch {
        Set-CloudResult @{ Status = 'error'; Error = ('Could not start loading routes: ' + $_.Exception.Message) }
    }
}

# A different build was picked: forget the prediction shown for the old one, show the saved copy of
# the new one right away, and ask the route service for it.
function Switch-CloudBuild {
    $cl = $script:Cloud
    $cl.CacheLoaded = $false
    $cl.Fresh = $false
    $cl.Offline = $false
    $cl.Error = ''
    Set-CloudData $null ''
    Update-MapSessions
    Start-CloudFetch
}

# A build that was removed has no use for its saved prediction. Tags still stored are kept; with no stored
# builds nothing is removed.
function Remove-StaleMapCaches {
    $stored = @(Get-StoredBuilds $InstallDir | ForEach-Object { [string]$_.Tag })
    if ($stored.Count -eq 0) { return }
    try {
        foreach ($f in @(Get-ChildItem -LiteralPath (Get-ResultsFolder) -Filter 'map-cloud-*.json' -File -ErrorAction SilentlyContinue)) {
            $tag = $f.Name.Substring(10, $f.Name.Length - 15)
            if ($stored -notcontains $tag) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
        }
    } catch { }
}

# Called when the uploader check finishes: carry on with a fetch that was waiting for the address.
function Resume-CloudAfterManifest {
    param([bool]$Ok)
    $cl = $script:Cloud
    if (-not $cl.Pending) { return }
    $cl.Pending = $false
    if ($Ok -and $script:ResultsUrl) { Start-CloudFetch; return }
    $cl.Offline = $true
    Update-CloudView
}

function Start-MapRefresh {
    Start-MapLoad
    Start-CloudFetch
}

# Picking a route selects its raw recording when it has one. A recording from another
# taught route is let go, so only this route's lines are drawn.
function Set-CloudRoute {
    param([string]$Key)
    $cl = $script:Cloud
    $m = $script:Map
    $cl.Route = $Key
    $idx = Get-CloudRawIndex
    if ($idx -ge 0) {
        $m.Selected = $idx
        $m.SelectedFp = [string]$m.Sessions[$idx].Fingerprint
    } elseif (($m.Selected -ge 0) -and ($m.Selected -lt $m.Sessions.Count)) {
        $cur = $m.Sessions[$m.Selected]
        if (($cur.Source -eq 'cloud') -and $cur.ForSlot -and ([string]$cur.ForSlot -ine $Key)) { $m.Selected = -1; $m.SelectedFp = '' }
    }
    # A run the new pick does not list (a Skills run after switching to AWP) is let go too.
    if (($m.Selected -ge 0) -and ($m.Selected -lt $m.Sessions.Count) -and (-not (Test-MapSessionShown $m.Sessions[$m.Selected]))) { $m.Selected = -1; $m.SelectedFp = '' }
    Update-MapPanel
}

function Select-CloudRoute {
    if ($script:CloudFilling) { return }
    $i = $script:Ui.MapRouteBox.SelectedIndex
    $routes = @(Get-CloudRoutes)
    if (($i -lt 0) -or ($i -ge $routes.Count)) { return }
    Set-CloudRoute ([string]$routes[$i].Key)
}

function Set-CloudSide {
    param([string]$Side)
    # A plan has one side, so the side holds while its lines are on the field.
    if ($script:Plan.On -and (@($script:Plan.Lines).Count -gt 0)) { return }
    $script:Cloud.Side = $Side
    Update-ViewButtons
    $script:Ui.MapCanvas.Invalidate()
}

# ---------------------------------------------------------------------------
# Proposed plans on the Route Map. Draw a plan swaps the right column for the
# plan's name, note, and actions, and the field for the whole field with the
# prediction under the lines. A drag draws a line, a click on a line picks what
# the robot does there, and Send plan posts it to <relay>/plans with the team
# code. The rules and wording follow the web map (web/map.html).
# ---------------------------------------------------------------------------

# The results address ends in /results; plans go next to it at /plans.
function Get-PlansUrl {
    param([string]$ResultsUrl)
    if (-not $ResultsUrl) { return '' }
    $u = $ResultsUrl.TrimEnd('/')
    if ($u -match '^(.*)/results$') { return $Matches[1] + '/plans' }
    return $u + '/plans'
}

# The line shown for a send's result. Ok is true only when the relay filed it.
function Get-PlanSendMessage {
    param($R)
    $status = [string]$R.Status
    if ($status -eq 'sent') {
        if ([long]$R.Issue -gt 0) { return @{ Ok = $true; Text = ('Sent as a proposed plan (issue #' + $R.Issue + '). No robot code changed.') } }
        return @{ Ok = $true; Text = 'Sent as a proposed plan. No robot code changed.' }
    }
    if ($status -eq 'unauthorized') { return @{ Ok = $false; Text = 'The team password was not accepted. Enter it when asked, then send again.' } }
    if ($status -eq 'offline') { return @{ Ok = $false; Text = "Couldn't reach the internet. Your drawing is still here, send it when you're online." } }
    $detail = [string]$R.Detail
    # A background job that failed outright (see Update-Jobs) gives Error instead of Detail.
    if ((-not $detail) -and $R.Error) {
        $detail = ([string]$R.Error -replace '\s+', ' ').Trim()
        if ($detail.Length -gt 120) { $detail = $detail.Substring(0, 120) }
    }
    if (-not $detail) { $detail = 'something went wrong' }
    return @{ Ok = $false; Text = ("The plan didn't send (" + $detail + '). Your drawing is still here.') }
}

# "2 lines, 84 in total", or how to start when there are none.
function Get-PlanCountText {
    param($Lines, [int]$ActionCount)
    $all = @($Lines)
    $n = $all.Count
    if ($n -eq 0) { return 'Drag on the field to draw a line. Each line runs from its dot to its arrow.' }
    $len = 0.0
    foreach ($l in $all) { $len += Get-PlanLineLength $l }
    $t = $n.ToString() + ' line'
    if ($n -ne 1) { $t += 's' }
    $t += ', ' + $len.ToString('0', [System.Globalization.CultureInfo]::InvariantCulture) + ' in total'
    if ($ActionCount -eq 0) { $t += '. Click a line to add an action.' }
    return $t
}

# Where each action's marker sits, in pixels at 100% from its true point: one marker
# hangs 16 px below it, and markers within 16 px of each other fan out in rows of five,
# so none hides another. K is inches per pixel at 100%. Indexed like Actions.
function Get-PlanMarkerOffsets {
    param($Actions, [double]$K)
    $all = @($Actions)
    $groups = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $all.Count; $i++) {
        $a = $all[$i]
        $found = $null
        foreach ($g in $groups) {
            $dx = $g.X - [double]$a.AtX; $dy = $g.Y - [double]$a.AtY
            if ([math]::Sqrt($dx * $dx + $dy * $dy) -lt (16.0 * $K)) { $found = $g; break }
        }
        if ($null -ne $found) { [void]$found.Items.Add($i) } else { [void]$groups.Add(@{ X = [double]$a.AtX; Y = [double]$a.AtY; Items = (New-Object System.Collections.Generic.List[int]) }); [void]$groups[$groups.Count - 1].Items.Add($i) }
    }
    $out = New-Object 'object[]' $all.Count
    foreach ($g in $groups) {
        for ($j = 0; $j -lt $g.Items.Count; $j++) {
            $row = [math]::Floor($j / 5)
            $cols = [math]::Min(5, ($g.Items.Count - $row * 5))
            $out[$g.Items[$j]] = @{ Dx = ((($j % 5) - ($cols - 1) / 2.0) * 19.0); Dy = (16.0 + $row * 19.0) }
        }
    }
    return ,$out
}

# The field point Len inches back from a line's end, along the line, so the arrow
# follows where the drag was heading and not a hook of jitter where it stopped.
function Get-PlanArrowBack {
    param($L, [double]$Len)
    $n = $L.X.Length
    $zx = $L.X[$n - 1]; $zy = $L.Y[$n - 1]
    $ax = $zx; $ay = $zy
    $acc = 0.0
    for ($i = $n - 2; $i -ge 0; $i--) {
        $px = $L.X[$i]; $py = $L.Y[$i]
        $d = [math]::Sqrt(($ax - $px) * ($ax - $px) + ($ay - $py) * ($ay - $py))
        if (($acc + $d) -ge $Len) {
            $u = 0.0
            if ($d -gt 0) { $u = ($Len - $acc) / $d }
            return @(($ax + ($px - $ax) * $u), ($ay + ($py - $ay) * $u))
        }
        $acc += $d
        $ax = $px; $ay = $py
    }
    return @($L.X[0], $L.Y[0])
}

function Enter-PlanMode {
    $p = $script:Plan
    if ($p.On) { return }
    $p.On = $true
    $p.Msg = ''
    $p.Stroke = $null
    # A plan has one side: coming back to a plan brings its side back with it.
    if ((@($p.Lines).Count -gt 0) -and $p.Side) { $script:Cloud.Side = $p.Side }
    $script:Ui.MapCanvas.Cursor = [System.Windows.Forms.Cursors]::Cross
    Update-PlanPanel
}

function Exit-PlanMode {
    $p = $script:Plan
    if ((-not $p.On) -or $p.Sending) { return }
    $p.On = $false
    $p.Stroke = $null
    $p.Pick = $null
    $p.PickHit = $null
    $p.Hot = -1
    try { $script:Ui.PlanPicker.Close() } catch { }
    $script:Ui.MapCanvas.Cursor = [System.Windows.Forms.Cursors]::Default
    Update-PlanPanel
}

# Every change to the lines or actions is one step Undo can take back, Clear included.
# An action's detail is typed into the action itself, so Undo never brings back an older wording.
function Set-PlanState {
    param($Lines, [string]$Side, $Actions)
    $p = $script:Plan
    [void]$p.Undo.Add(@{ Lines = $p.Lines; Side = $p.Side; Actions = $p.Actions; Field = $p.Field; ViewField = $p.ViewField })
    if ($p.Undo.Count -gt 100) { $p.Undo.RemoveAt(0) }
    $p.Lines = @($Lines)
    if ($p.Lines.Count -gt 0) { $p.Side = $Side } else { $p.Side = ''; $p.Field = ''; $p.ViewField = '' }
    $p.Actions = @($Actions)
    $p.Msg = ''
    $p.Pick = $null
    $p.Hot = -1
    Update-PlanPanel
}

function Undo-PlanStep {
    $p = $script:Plan
    if ($p.Sending -or ($p.Undo.Count -eq 0)) { return }
    $u = $p.Undo[$p.Undo.Count - 1]
    $p.Undo.RemoveAt($p.Undo.Count - 1)
    $p.Lines = @($u.Lines); $p.Side = [string]$u.Side; $p.Actions = @($u.Actions); $p.Field = [string]$u.Field; $p.ViewField = [string]$u.ViewField
    $p.Msg = ''; $p.Pick = $null; $p.Hot = -1
    if ($p.On -and ($p.Lines.Count -gt 0) -and $p.Side) { $script:Cloud.Side = $p.Side }
    Update-PlanPanel
}

function Clear-PlanLines {
    $p = $script:Plan
    if ($p.Sending -or (@($p.Lines).Count -eq 0)) { return }
    Set-PlanState @() '' @()
}

# A screen point on the canvas to field inches, clamped to the wall, or $null when
# it is outside the drawing (above it, or down in the key).
function Get-PlanFieldPoint {
    param([double]$Px, [double]$Py)
    $v = $script:PlanView
    if (($null -eq $v) -or ($Py -lt $v.Top) -or ($Py -gt $v.Bottom)) { return $null }
    $w = [double]$v.Wall
    $x = [math]::Max((0.0 - $w), [math]::Min($w, ($Px - $v.Ox) / $v.Sc)) + 0.0
    $y = [math]::Max((0.0 - $w), [math]::Min($w, ($v.Oy - $Py) / $v.Sc)) + 0.0
    return @{ X = $x; Y = $y }
}

function Start-PlanStroke {
    param([double]$Px, [double]$Py)
    $p = $script:Plan
    if ((-not $p.On) -or $p.Sending) { return }
    $pt = Get-PlanFieldPoint $Px $Py
    if ($null -eq $pt) { return }
    $p.Stroke = @{
        X = (New-Object 'System.Collections.Generic.List[double]'); Y = (New-Object 'System.Collections.Generic.List[double]')
        P = (New-Object 'System.Collections.Generic.List[System.Drawing.PointF]'); Sx = $Px; Sy = $Py
    }
    Add-PlanStrokeRaw $pt $Px $Py
    try { $script:Ui.MapCanvas.Capture = $true } catch { }
    $p.StrokeLost = $false
    $script:Ui.MapCanvas.Invalidate()
}

function Add-PlanStrokeRaw {
    param($Pt, [double]$Px, [double]$Py)
    $s = $script:Plan.Stroke
    $s.X.Add([double]$Pt.X); $s.Y.Add([double]$Pt.Y)
    # The screen copy is drawn while dragging. The field does not move during a drag.
    $v = $script:PlanView
    $s.P.Add([System.Drawing.PointF]::new([single]($v.Ox + $Pt.X * $v.Sc), [single]($v.Oy - $Pt.Y * $v.Sc)))
}

# A drag that lost its mouse: the half-drawn line is thrown away, and nothing is added.
function Stop-PlanStroke {
    $p = $script:Plan
    $p.Stroke = $null
    $p.StrokeLost = $false
    try { $script:Ui.MapCanvas.Capture = $false } catch { }
    $script:Ui.MapCanvas.Invalidate()
}

# Points under 1.5 px apart add nothing, and a stroke stops growing at 20000 points.
function Add-PlanStrokePoint {
    param([double]$Px, [double]$Py)
    $s = $script:Plan.Stroke
    if ($null -eq $s) { return }
    $v = $script:PlanView
    $x = [math]::Max((0.0 - $v.Wall), [math]::Min($v.Wall, ($Px - $v.Ox) / $v.Sc)) + 0.0
    $y = [math]::Max((0.0 - $v.Wall), [math]::Min($v.Wall, ($v.Oy - $Py) / $v.Sc)) + 0.0
    $n = $s.X.Count
    $dx = $x - $s.X[$n - 1]; $dy = $y - $s.Y[$n - 1]
    if (($n -ge 20000) -or ([math]::Sqrt($dx * $dx + $dy * $dy) -lt (1.5 * $script:Scale / $v.Sc))) { return }
    Add-PlanStrokeRaw @{ X = $x; Y = $y } $Px $Py
    $script:Ui.MapCanvas.Invalidate()
}

# The end of a drag. Under 1 in of movement (or 6 px, whichever is more) it is a
# click, which picks a spot on a line and never draws.
function Complete-PlanStroke {
    param([double]$Px, [double]$Py)
    $p = $script:Plan
    $s = $p.Stroke
    if ($null -eq $s) { return }
    Add-PlanStrokePoint $Px $Py
    $p.Stroke = $null
    $p.StrokeLost = $false
    try { $script:Ui.MapCanvas.Capture = $false } catch { }
    $v = $script:PlanView
    $xs = $s.X.ToArray(); $ys = $s.Y.ToArray()
    $moved = 0.0
    for ($i = 1; $i -lt $xs.Length; $i++) { $moved += [math]::Sqrt(($xs[$i] - $xs[$i - 1]) * ($xs[$i] - $xs[$i - 1]) + ($ys[$i] - $ys[$i - 1]) * ($ys[$i] - $ys[$i - 1])) }
    $slop = [math]::Max((Get-PlanLimits).MinLen, (6.0 * $script:Scale / $v.Sc))
    if ($moved -lt $slop) {
        $script:Ui.MapCanvas.Invalidate()
        [void](Invoke-PlanTap $xs[0] $ys[0] $s.Sx $s.Sy)
        return
    }
    $line = ConvertTo-PlanLine $xs $ys
    if ($null -eq $line) { $script:Ui.MapCanvas.Invalidate(); return }
    $r = Add-PlanLine $p.Lines $line
    if ($r.Error) {
        $p.Msg = $r.Error; $p.MsgKind = 'warn'
        Update-PlanPanel
        return
    }
    $side = $p.Side
    $first = (@($p.Lines).Count -eq 0)
    if ($first) { $side = [string]$script:Cloud.Side }
    # A Skills view has no field of its own for plans: they are drawn on the Override match field.
    $fieldNow = Get-CloudRouteField
    if ($fieldNow -ceq 'skills') { $fieldNow = 'override' }
    Set-PlanState $r.Lines $side $p.Actions
    # The first line fixes the plan's field, the way it fixes the side.
    if ($first) { $p.Field = $fieldNow; $p.ViewField = Get-CloudRouteField }
}

# A click near a line opens the action menu beside it; a click near nothing says
# what to do. Reach is 4 in, or 24 px when that is more, so a line is easy to hit.
# Returns the spot, or $null.
function Invoke-PlanTap {
    param([double]$Fx, [double]$Fy, [double]$Px, [double]$Py)
    $p = $script:Plan
    if ($p.Sending -or (@($p.Lines).Count -eq 0)) { return $null }
    $reach = [math]::Max(4.0, (24.0 * $script:Scale / $script:PlanView.Sc))
    $hit = Find-PlanSnap $p.Lines $Fx $Fy $reach
    if ($null -eq $hit) {
        $p.Msg = 'Click on a line to add what the robot does there.'; $p.MsgKind = 'idle'
        Update-PlanPanel
        return $null
    }
    $p.Msg = ''
    $p.Pick = $hit
    $p.PickHit = $hit
    Update-PlanPanel
    $script:Ui.PlanPickTitle.Text = Get-PlanActionPlace $hit $p.Lines
    # The menu opens beside the spot, so the spot stays in view. Not in -SelfTest, where no one can pick.
    if (-not $SelfTest) { $script:Ui.PlanPicker.Show($script:Ui.MapCanvas, (New-Object System.Drawing.Point([int]($Px + (Px 14)), [int]($Py + (Px 10))))) }
    return $hit
}

function Add-PlanAction {
    param([string]$Type)
    $p = $script:Plan
    $hit = $p.PickHit
    $p.PickHit = $null
    $p.Pick = $null
    if (($null -eq $hit) -or $p.Sending -or ($null -eq (Get-PlanActionType $Type))) { $script:Ui.MapCanvas.Invalidate(); return }
    $max = (Get-PlanLimits).Actions
    if (@($p.Actions).Count -ge $max) {
        $p.Msg = 'A plan holds up to ' + $max + ' actions. Remove one to add another.'; $p.MsgKind = 'warn'
        Update-PlanPanel
        return
    }
    $new = @{ Type = $Type; Line = [int]$hit.Line; Along = [double]$hit.Along; AtX = [double]$hit.AtX; AtY = [double]$hit.AtY; Detail = '' }
    $sorted = @(Sort-PlanActions (@($p.Actions) + @($new)))
    Set-PlanState $p.Lines $p.Side $sorted
    # The new action is picked in the list, so its detail can be typed straight away.
    for ($i = 0; $i -lt $sorted.Count; $i++) { if ([object]::ReferenceEquals($sorted[$i], $new)) { $p.Hot = $i } }
    Update-PlanPanel
}

function Remove-PlanAction {
    param([int]$Index)
    $p = $script:Plan
    $all = @($p.Actions)
    if ($p.Sending -or ($Index -lt 0) -or ($Index -ge $all.Count)) { return }
    $keep = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $all.Count; $i++) { if ($i -ne $Index) { [void]$keep.Add($all[$i]) } }
    Set-PlanState $p.Lines $p.Side @($keep.ToArray())
}

function Select-PlanAction {
    $p = $script:Plan
    if ($p.Filling) { return }
    $lv = $script:Ui.PlanActList
    if ($lv.SelectedItems.Count -eq 0) { $p.Hot = -1 } else { $p.Hot = [int]$lv.SelectedItems[0].Tag }
    Update-PlanDetailBox
    $script:Ui.MapCanvas.Invalidate()
}

# The detail box edits the picked action. Typing is not an Undo step.
function Set-PlanDetail {
    $p = $script:Plan
    if ($p.Filling -or $p.Sending) { return }
    $all = @($p.Actions)
    if (($p.Hot -lt 0) -or ($p.Hot -ge $all.Count)) { return }
    $a = $all[$p.Hot]
    $a.Detail = [string]$script:Ui.PlanDetailBox.Text
    $lv = $script:Ui.PlanActList
    foreach ($item in $lv.Items) { if ([int]$item.Tag -eq $p.Hot) { $item.SubItems[1].Text = (Get-PlanActionText $a) } }
}

function Get-PlanActionText {
    param($A)
    $t = Get-PlanActionType ([string]$A.Type)
    $label = [string]$A.Type
    if ($null -ne $t) { $label = $t.Label }
    $d = ([string]$A.Detail).Trim()
    if ($d) { $label += ': ' + $d }
    return $label
}

function Update-PlanDetailBox {
    $p = $script:Plan
    $ui = $script:Ui
    $all = @($p.Actions)
    $has = ($p.Hot -ge 0) -and ($p.Hot -lt $all.Count)
    $p.Filling = $true
    try {
        if ($has) { $want = [string]$all[$p.Hot].Detail } else { $want = '' }
        if ($ui.PlanDetailBox.Text -ne $want) { $ui.PlanDetailBox.Text = $want }
    } finally { $p.Filling = $false }
    $ui.PlanDetailBox.Enabled = $has -and (-not $p.Sending)
    $ui.PlanRemove.Enabled = $has -and (-not $p.Sending)
}

# Typing a name or note only clears an old message and turns Send on or off.
function Update-PlanTyping {
    $p = $script:Plan
    if ($p.Filling) { return }
    if (-not $p.Sending) { $p.Msg = '' }
    Update-PlanPanel
}

# Fills the plan column from the plan: the count, the actions list, the message, and
# which buttons work. Then lays the column out and redraws the field.
function Update-PlanPanel {
    $p = $script:Plan
    $ui = $script:Ui
    $c = $script:Colors
    $lines = @($p.Lines)
    $acts = @($p.Actions)
    $n = $lines.Count
    $busy = [bool]$p.Sending
    $named = $ui.PlanNameBox.Text.Trim().Length -gt 0
    if ($n -gt 0) { $ui.PlanOpenButton.Text = 'Continue plan' } else { $ui.PlanOpenButton.Text = 'Draw a plan' }
    $ui.PlanUndo.Enabled = (-not $busy) -and ($p.Undo.Count -gt 0)
    $ui.PlanClear.Enabled = (-not $busy) -and ($n -gt 0)
    $ui.PlanDone.Enabled = -not $busy
    $ui.PlanSend.Enabled = (-not $busy) -and ($n -gt 0) -and $named
    if ($busy) { $ui.PlanSend.Text = 'Sending...' } else { $ui.PlanSend.Text = 'Send plan' }
    $ui.PlanNameBox.ReadOnly = $busy
    $ui.PlanNoteBox.ReadOnly = $busy
    # The side holds while the plan has lines.
    $sideFree = (-not ($p.On -and ($n -gt 0))) -and ((Get-ViewFieldName) -cne 'pinnacle')
    $only = Get-CloudOnlySide
    $ui.MapSideL.Enabled = $sideFree -and ($only -cne 'R')
    $ui.MapSideR.Enabled = $sideFree -and ($only -cne 'L')
    $ui.PlanCount.Text = Get-PlanCountText $lines $acts.Count

    # The actions list, in route order. Each row keeps its place in the plan in Tag.
    if ($p.Hot -ge $acts.Count) { $p.Hot = -1 }
    $p.Filling = $true
    try {
        $lv = $ui.PlanActList
        $lv.BeginUpdate()
        $lv.Items.Clear()
        for ($i = 0; $i -lt $acts.Count; $i++) {
            $a = $acts[$i]
            $item = New-Object System.Windows.Forms.ListViewItem(([string]($i + 1)))
            [void]$item.SubItems.Add((Get-PlanActionText $a))
            [void]$item.SubItems.Add((Get-PlanActionPlace $a $lines))
            $item.Tag = $i
            [void]$lv.Items.Add($item)
            if ($i -eq $p.Hot) { $item.Selected = $true; $item.EnsureVisible() }
        }
        $lv.EndUpdate()
    } finally { $p.Filling = $false }
    if ($acts.Count -gt 0) { $ui.PlanActLabel.Text = 'ACTIONS (' + $acts.Count + ')' } else { $ui.PlanActLabel.Text = 'ACTIONS' }
    Update-PlanDetailBox

    $msg = [string]$p.Msg
    $kind = [string]$p.MsgKind
    if ((-not $msg) -and ($n -gt 0) -and (-not $named)) { $msg = 'Name the plan to send it.'; $kind = 'idle' }
    $ui.PlanMsg.Text = $msg
    if ($kind -eq 'good') { $ui.PlanMsg.ForeColor = $c.Good }
    elseif ($kind -eq 'warn') { $ui.PlanMsg.ForeColor = $c.Bad }
    else { $ui.PlanMsg.ForeColor = $c.Muted }
    Update-ViewButtons
    if ($script:View -eq 'map') { Update-MapLayout }
    $ui.MapCanvas.Invalidate()
}

# The plan column, from Top down to Bottom: heading and Done, name, note, the count,
# the actions with their detail box, then
# the message, and Undo, Clear, and Send plan along the bottom. On a short window it
# gives up room in steps, so nothing ever overlaps: first the subtitle, then the note
# box's second line, then the ACTIONS heading, then the count line, then the note box,
# and last the actions list itself (the Detail row still edits the newest action).
function Update-PlanLayout {
    param([int]$X, [int]$Top, [int]$W, [int]$Bottom)
    $ui = $script:Ui
    $p = $script:Plan

    # From the bottom up: these always show.
    $btnH = Px 34
    $by = $Bottom - $btnH
    $smallW = Px 72
    $ui.PlanUndo.SetBounds($X, $by, $smallW, $btnH)
    $ui.PlanClear.SetBounds(($X + $smallW + (Px 8)), $by, $smallW, $btnH)
    $sendW = Px 120
    $ui.PlanSend.SetBounds(($X + $W - $sendW), $by, $sendW, $btnH)
    $low = $by - (Px 10)
    $hasMsg = [bool]$ui.PlanMsg.Text
    $ui.PlanMsg.Visible = $hasMsg
    if ($hasMsg) {
        $pref = $ui.PlanMsg.GetPreferredSize((New-Object System.Drawing.Size($W, 0)))
        $mh = [math]::Min($pref.Height, (Px 48))
        $ui.PlanMsg.SetBounds($X, ($low - $mh), $W, $mh)
        $low -= $mh + (Px 8)
    }
    $hasActs = @($p.Actions).Count -gt 0
    $rowY = $low - (Px 26)

    # How much the top part takes at each step, before anything is placed.
    $subH = ($ui.PlanSub.GetPreferredSize((New-Object System.Drawing.Size($W, 0)))).Height
    $countH = ($ui.PlanCount.GetPreferredSize((New-Object System.Drawing.Size($W, 0)))).Height
    $level = 0
    for (; $level -lt 6; $level++) {
        $y = $Top + (Px 4) + (Px 26) + (Px 6)
        if ($level -lt 1) { $y += $subH + (Px 10) }
        $y += (Px 20) + (Px 26) + (Px 8)
        if ($level -lt 5) {
            $y += Px 20
            if ($level -lt 2) { $y += (Px 46) + (Px 10) } else { $y += (Px 26) + (Px 8) }
        }
        if ($level -lt 4) { $y += $countH + (Px 12) }
        if ($hasActs) {
            if ($level -lt 3) { $y += Px 22 }
            $y += (Px 40) + (Px 8)
            if ($y -le $rowY) { break }
        } elseif ($y -le $low) { break }
    }

    $y = $Top + (Px 4)
    $doneW = Px 72
    $ui.PlanDone.SetBounds(($X + $W - $doneW), $y, $doneW, (Px 26))
    $ui.PlanLabel.SetBounds($X, ($y + (Px 5)), ($W - $doneW - (Px 8)), (Px 16))
    $y += (Px 26) + (Px 6)
    $ui.PlanSub.Visible = ($level -lt 1)
    if ($level -lt 1) {
        Set-WrappedLabel $ui.PlanSub $X $y $W
        $y += $ui.PlanSub.Height + (Px 10)
    }
    $ui.PlanNameLabel.SetBounds($X, $y, $W, (Px 18))
    $y += Px 20
    $ui.PlanNameBox.SetBounds($X, $y, $W, (Px 26))
    $y += (Px 26) + (Px 8)
    $ui.PlanNoteLabel.Visible = ($level -lt 5)
    $ui.PlanNoteBox.Visible = ($level -lt 5)
    if ($level -lt 5) {
        $ui.PlanNoteLabel.SetBounds($X, $y, $W, (Px 18))
        $y += Px 20
        if ($level -lt 2) {
            $ui.PlanNoteBox.SetBounds($X, $y, $W, (Px 46))
            $y += (Px 46) + (Px 10)
        } else {
            $ui.PlanNoteBox.SetBounds($X, $y, $W, (Px 26))
            $y += (Px 26) + (Px 8)
        }
    }
    $ui.PlanCount.Visible = ($level -lt 4)
    if ($level -lt 4) {
        Set-WrappedLabel $ui.PlanCount $X $y $W
        $y += $ui.PlanCount.Height + (Px 12)
    }

    # The actions fill what is left between the count and the bottom.
    foreach ($ctl in @($ui.PlanActLabel, $ui.PlanActList, $ui.PlanDetailLabel, $ui.PlanDetailBox, $ui.PlanRemove)) { $ctl.Visible = $hasActs }
    if ($hasActs) {
        $ui.PlanActLabel.Visible = ($level -lt 3)
        if ($level -lt 3) {
            $ui.PlanActLabel.SetBounds($X, $y, $W, (Px 16))
            $y += Px 22
        }
        $labelW = Px 44
        $removeW = Px 72
        $ui.PlanDetailLabel.SetBounds($X, ($rowY + (Px 4)), $labelW, (Px 18))
        $ui.PlanDetailBox.SetBounds(($X + $labelW), $rowY, ($W - $labelW - $removeW - (Px 8)), (Px 26))
        $ui.PlanRemove.SetBounds(($X + $W - $removeW), $rowY, $removeW, (Px 26))
        $listH = $rowY - (Px 8) - $y
        # Under a heading and one row there is no point in a list.
        $ui.PlanActList.Visible = ($listH -ge (Px 40))
        if ($listH -ge (Px 40)) { $ui.PlanActList.SetBounds($X, $y, $W, $listH) }
    }
    $script:PlanLayoutLevel = $level
}

# The plan as it would be sent right now. Build is the tag of the prediction on the
# field, or none when no prediction is showing.
function Get-PlanBodyNow {
    $p = $script:Plan
    $build = ''
    if (($null -ne (Get-CloudPredicted)) -and ($null -ne $script:Cloud.Data) -and ($null -ne $script:Cloud.Data.Sim)) { $build = [string]$script:Cloud.Data.Sim.Tag }
    # Pinnacle plans are in true field coordinates with no side to pick. They say L, because the tools that read plans
    # (autopath.py plans) fold an R plan into the Override left frame, which would move every point.
    $side = $p.Side
    if ([string]$p.Field -ceq 'pinnacle') { $side = 'L' }
    return (New-PlanBody -Name $script:Ui.PlanNameBox.Text -Note $script:Ui.PlanNoteBox.Text -Side $side -Build $build -Lines $p.Lines -Actions $p.Actions -Field ([string]$p.Field))
}

# Send plan. A plan that breaks a limit never goes out, and a failed send never
# touches the drawing. The team code is the one saved for the Route Map.
function Send-PlanFromMap {
    $p = $script:Plan
    if ((-not $p.On) -or $p.Sending) { return }
    $body = Get-PlanBodyNow
    $bad = Test-PlanBody $body
    if ($bad) { $p.Msg = $bad; $p.MsgKind = 'warn'; Update-PlanPanel; return }
    Initialize-Cloud
    $code = [string]$script:Cloud.Code
    if (-not $code) { Complete-PlanSend @{ Status = 'error'; Detail = 'the team password is needed first' }; return }
    $url = Get-PlansUrl $script:ResultsUrl
    if (-not $url) { Complete-PlanSend @{ Status = 'error'; Detail = 'no relay address yet, try again in a moment' }; return }
    # A late 401 clears the saved code only if it is still the code this send used.
    $p.SentCode = $code
    $p.Sending = $true
    $p.Msg = ''
    $p.Pick = $null
    $p.PickHit = $null
    Update-PlanPanel
    try {
        Start-BgJob $PlanSendBody @{ Url = $url; Code = $code; Body = (ConvertTo-PlanJson $body); Client = ('windows-uploader ' + $script:UploaderVersion) } {
            param($r)
            Complete-PlanSend $r
        }
    } catch {
        Complete-PlanSend @{ Status = 'error'; Detail = 'the send could not start' }
    }
}

# The relay's answer. A good send clears the drawing; anything else keeps it. A
# refused code is forgotten the same way the map forgets it, so the code box comes back.
function Complete-PlanSend {
    param($R)
    $p = $script:Plan
    $ui = $script:Ui
    $p.Sending = $false
    $m = Get-PlanSendMessage $R
    $cl = $script:Cloud
    if (([string]$R.Status -eq 'unauthorized') -and ((-not $cl.Code) -or ($cl.Code -ceq [string]$p.SentCode))) {
        # The password is asked for again; the drawing stays, and Send plan works once a new one is saved.
        $cl.Unauthorized = $true; $cl.Offline = $false; $cl.Error = ''
        if (Resolve-RelayUnauthorized) { $cl.Unauthorized = $false }
        Update-CloudControls
    }
    $p.SentCode = ''
    if ($m.Ok) {
        $p.Lines = @(); $p.Actions = @(); $p.Side = ''; $p.Field = ''; $p.ViewField = ''; $p.Undo.Clear(); $p.Hot = -1
        $p.Filling = $true
        try { $ui.PlanNameBox.Text = ''; $ui.PlanNoteBox.Text = '' } finally { $p.Filling = $false }
    }
    $p.Msg = $m.Text
    if ($m.Ok) { $p.MsgKind = 'good' } else { $p.MsgKind = 'warn' }
    Add-LogText ('Route Map: ' + $m.Text)
    Update-PlanPanel
}

# The field with every point reflected for the Right side (the same y = -x reflection
# recordings use). Goals, toggles, and loose objects all map onto the field.
function Get-ViewField {
    param([string]$Side, [string]$Id = 'override')
    # Skills is one fixed start and is never mirrored.
    if ($Id -ceq 'skills') { return (Get-SkillsField) }
    $f = Get-MapField
    if ($Side -ne 'R') { return $f }
    if ($null -ne $script:MapFieldR) { return $script:MapFieldR }
    $goals = New-Object System.Collections.ArrayList
    foreach ($g in $f.Goals) { [void]$goals.Add(@($g[0], (0.0 - $g[2]), (0.0 - $g[1]), $g[3])) }
    $toggles = New-Object System.Collections.ArrayList
    foreach ($t in $f.Toggles) { [void]$toggles.Add(@((0.0 - $t[1]), (0.0 - $t[0]))) }
    # A Pin's long axis turns with the reflection: direction (cos a, sin a) becomes (-sin a, -cos a).
    $objects = New-Object System.Collections.ArrayList
    foreach ($o in $f.Objects) {
        $m = $o.Clone()
        $m.X = 0.0 - $o.Y; $m.Y = 0.0 - $o.X
        $a = [double]$o.Angle * [math]::PI / 180.0
        $m.Angle = ([math]::Atan2((0.0 - [math]::Cos($a)), (0.0 - [math]::Sin($a))) * 180.0 / [math]::PI + 360.0) % 360.0
        [void]$objects.Add($m)
    }
    # Loaders and the Load Zones stay where they are: the field is the same, and only the route is
    # drawn reflected, so the reflection must map the other objects onto their twins and leave these.
    $script:MapFieldR = @{
        Id = 'override'
        Wall = $f.Wall; RobotLength = $f.RobotLength; RobotWidth = $f.RobotWidth; RobotFront = $f.RobotFront; RobotBack = $f.RobotBack
        Goals = @($goals.ToArray()); Toggles = @($toggles.ToArray()); Objects = @($objects.ToArray()); Loaders = $f.Loaders
    }
    return $script:MapFieldR
}

# A recording (always stored in the LEFT frame) as it is drawn on the picked side.
function Get-ViewSession {
    param($S, [string]$Side)
    if ($Side -ne 'R') { return $S }
    $key = [string]$S.Fingerprint
    if ($script:MirrorCache.ContainsKey($key)) { return $script:MirrorCache[$key] }
    $out = Get-MirroredSession $S
    $out.Side = 'R'
    $script:MirrorCache[$key] = $out
    return $out
}

# One box around several boxes (nulls are skipped), or $null.
function Merge-Bounds {
    param($List)
    $out = $null
    foreach ($b in $List) {
        if ($null -eq $b) { continue }
        if ($null -eq $out) {
            $out = @{ MinX = $b.MinX; MaxX = $b.MaxX; MinY = $b.MinY; MaxY = $b.MaxY }
        } else {
            if ($b.MinX -lt $out.MinX) { $out.MinX = $b.MinX }
            if ($b.MaxX -gt $out.MaxX) { $out.MaxX = $b.MaxX }
            if ($b.MinY -lt $out.MinY) { $out.MinY = $b.MinY }
            if ($b.MaxY -gt $out.MaxY) { $out.MaxY = $b.MaxY }
        }
    }
    return $out
}

# Where things are on the field, in the LEFT frame (see include/field.hpp in the
# robot code). Goal spots, toggle spots, and the Cups and Pins are measured from the
# field kit's drawings, not from a real field, so they are approximate. The opponent's
# Goals are ours turned 180 degrees about the center. The layout is the one in the robot
# repo's tools/autopath/field.py (override_objects): the same numbers, so both maps agree.
#   Goals    = (kind, x, y, holds a standing Pin at the start of a match)
#   Objects  = @{ Name; Kind ('cup', 'stack', 'pin_flat'); X; Y; R; Tip ('red', 'blue' or ''); Len; W; Angle }
#   Loaders  = @{ X; Y; Zone = (x0, y0, x1, y1) or $null }  (a red Load Zone sits by the near two)
function Get-MapField {
    if ($null -ne $script:MapField) { return $script:MapField }
    $cupR = 1.58; $gap = 3.16; $pinLen = 6.5; $pinW = 3.02; $off = 4.4
    $objects = New-Object System.Collections.ArrayList
    $newObj = { param($n, $k, $x, $y) @{ Name = $n; Kind = $k; X = [double]$x; Y = [double]$y; R = $cupR; Tip = ''; Len = 0.0; W = 0.0; Angle = 0.0 } }
    # Three touching Cups along a wall, the middle one holding a standing Pin.
    foreach ($wg in @(
            @('OBJ_WALL_NEAR_RIGHT', 23.6, -68.7, $true), @('OBJ_WALL_NEAR_LEFT', -23.6, -68.7, $true),
            @('OBJ_WALL_SIDE', 68.7, -23.6, $false), @('OBJ_WALL_SIDE_UP', 68.7, 23.6, $false),
            @('OBJ_WALL_FAR_RIGHT', 23.6, 68.7, $true), @('OBJ_WALL_FAR_LEFT', -23.6, 68.7, $true),
            @('OBJ_WALL_LEFT_UP', -68.7, 23.6, $false), @('OBJ_WALL_LEFT_DOWN', -68.7, -23.6, $false))) {
        $i = 0
        foreach ($k in @(-1, 0, 1)) {
            $i++
            if ($wg[3]) { $cx = $wg[1] + $k * $gap; $cy = $wg[2] } else { $cx = $wg[1]; $cy = $wg[2] + $k * $gap }
            $kind = 'cup'; if ($k -eq 0) { $kind = 'stack' }
            [void]$objects.Add((& $newObj ($wg[0] + '_' + $i) $kind ([math]::Round($cx, 3)) ([math]::Round($cy, 3))))
        }
    }
    # A Cup with four Pins lying around it, on the Autonomous Line. The colored tips point away from the Cup: red at +x and -y, blue at -x and +y.
    foreach ($cl in @(@('OBJ_CLUSTER_1', -47.2, -47.2), @('OBJ_CLUSTER_2', -23.6, -23.6), @('OBJ_CLUSTER_3', 23.6, 23.6), @('OBJ_CLUSTER_4', 47.2, 47.2))) {
        foreach ($pn in @(@('XP', 1, 0, 0.0, 'red'), @('YN', 0, -1, 270.0, 'red'), @('XN', -1, 0, 180.0, 'blue'), @('YP', 0, 1, 90.0, 'blue'))) {
            $o = & $newObj ($cl[0] + '_PIN_' + $pn[0]) 'pin_flat' ([math]::Round($cl[1] + $pn[1] * $off, 3)) ([math]::Round($cl[2] + $pn[2] * $off, 3))
            $o.Len = $pinLen; $o.W = $pinW; $o.Angle = [double]$pn[3]; $o.Tip = $pn[4]
            [void]$objects.Add($o)
        }
        # The Cup comes after its Pins (as in field.py), so it is drawn on top of them.
        [void]$objects.Add((& $newObj $cl[0] 'cup' $cl[1] $cl[2]))
    }
    # A Cup with a standing Pin; the Midfield ones show a red or blue half up.
    foreach ($st in @(
            @('OBJ_DIAGONAL_SIDE', 47.2, -47.2, ''), @('OBJ_DIAGONAL_INNER', 23.6, -23.6, ''),
            @('OBJ_DIAGONAL_FAR_INNER', -23.6, 23.6, ''), @('OBJ_DIAGONAL_FAR', -47.2, 47.2, ''),
            @('OBJ_MID_NEAR', 0.0, -23.6, 'red'), @('OBJ_MID_SIDE', 23.6, 0.0, 'red'),
            @('OBJ_MID_FAR', 0.0, 23.6, 'blue'), @('OBJ_MID_LEFT', -23.6, 0.0, 'blue'))) {
        $o = & $newObj $st[0] 'stack' $st[1] $st[2]
        $o.Tip = $st[3]
        [void]$objects.Add($o)
    }
    # Loaders sit in the corners. A red Load Zone runs 24.3 in along the wall and 11.5 in out from each near corner.
    $loaders = @(
        @{ X = -58.7; Y = -68.5; Zone = @(-70.1, -70.1, (-70.1 + 24.3), (-70.1 + 11.5)) },
        @{ X = 58.7; Y = -68.5; Zone = @((70.1 - 24.3), -70.1, 70.1, (-70.1 + 11.5)) },
        @{ X = -58.7; Y = 68.5; Zone = $null }, @{ X = 58.7; Y = 68.5; Zone = $null })
    $script:MapField = @{
        Id = 'override'
        Wall = 70.1
        RobotLength = 17.0
        RobotWidth = 16.0
        # The pose is the turning center: 7 in to the claw end, 10 in to the intake end (PIVOT_TO_FRONT / PIVOT_TO_BACK in include/field.hpp).
        RobotFront = 7.0
        RobotBack = 10.0
        Goals = @(
            @('alliance', 23.6, -47.2, $false), @('alliance', 47.2, -23.6, $false),
            @('neutral', -23.6, -47.2, $true), @('neutral', 47.2, 23.6, $true), @('neutral', 0.0, 0.0, $true),
            @('opponent', -23.6, 47.2, $false), @('opponent', -47.2, 23.6, $false),
            @('neutral', 23.6, 47.2, $true), @('neutral', -47.2, -23.6, $true)
        )
        Toggles = @(@(0.0, -70.1), @(70.1, 0.0), @(-70.1, 0.0), @(0.0, 70.1))
        Objects = @($objects.ToArray())
        Loaders = $loaders
    }
    return $script:MapField
}

# The Skills field: the match field with every Goal empty and no other alliance, so the blue Goals
# are ordinary Goals. Everything else is the same.
function Get-SkillsField {
    if ($null -ne $script:SkillsField) { return $script:SkillsField }
    $f = Get-MapField
    $s = $f.Clone()
    $s.Id = 'skills'
    $goals = New-Object System.Collections.ArrayList
    foreach ($g in $f.Goals) {
        $kind = [string]$g[0]
        if ($kind -eq 'opponent') { $kind = 'alliance' }
        [void]$goals.Add(@($kind, $g[1], $g[2], $false))
    }
    $s.Goals = @($goals.ToArray())
    $script:SkillsField = $s
    return $script:SkillsField
}
# The Pinnacle field, in true field coordinates (never mirrored, unlike the Override field).
# Positions are read off the figures in the Pinnacle manual v2.0, so they are good to about
# 1 in. Goals are (kind, x, y); rollers and loaders are (x, y); Pins are (x, y, angle in
# degrees from +X); tape lines are (x1, y1, x2, y2).
function Get-PinnacleField {
    if ($null -ne $script:PinnacleField) { return $script:PinnacleField }
    $goals = New-Object System.Collections.ArrayList
    $rollers = New-Object System.Collections.ArrayList
    $loaders = New-Object System.Collections.ArrayList
    $cups = New-Object System.Collections.ArrayList
    $pins = New-Object System.Collections.ArrayList
    $clusters = New-Object System.Collections.ArrayList
    $tape = New-Object System.Collections.ArrayList
    foreach ($sx in @(-1.0, 1.0)) {
        [void]$goals.Add(@('alliance', ($sx * 23.6), -47.2))
        [void]$goals.Add(@('opponent', ($sx * 23.6), 47.2))
        [void]$goals.Add(@('neutral', ($sx * 47.2), 0.0))
        [void]$rollers.Add(@(0.0, ($sx * 70.1)))
        [void]$rollers.Add(@(($sx * 70.1), 0.0))
        [void]$cups.Add(@(0.0, ($sx * 47.2)))
        [void]$cups.Add(@(($sx * 23.6), 0.0))
        [void]$tape.Add(@(-70.1, ($sx * 23.6), 70.1, ($sx * 23.6)))
        [void]$tape.Add(@(($sx * 23.6), -23.6, ($sx * 23.6), 23.6))
        foreach ($sy in @(-1.0, 1.0)) {
            [void]$loaders.Add(@(($sx * 59.0), ($sy * 68.2)))
            [void]$pins.Add(@(($sx * 47.2), ($sy * 47.2), 0.0))
            # These four lie on the diagonals, pointing at the corners.
            [void]$pins.Add(@(($sx * 23.6), ($sy * 23.6), ([math]::Atan2(($sy * 23.6), ($sx * 23.6)) * 180.0 / [math]::PI)))
            foreach ($cx in @(30.9, 35.0, 39.1)) { [void]$clusters.Add(@(($sx * $cx), ($sy * 68.3))) }
        }
    }
    [void]$goals.Add(@('neutral', 0.0, 0.0))
    $script:PinnacleField = @{
        Wall = 70.1
        RobotLength = 17.0; RobotWidth = 16.0; RobotFront = 7.0; RobotBack = 10.0
        Goals = @($goals.ToArray()); Rollers = @($rollers.ToArray()); Loaders = @($loaders.ToArray())
        Cups = @($cups.ToArray()); Pins = @($pins.ToArray()); Clusters = @($clusters.ToArray()); Tape = @($tape.ToArray())
    }
    return $script:PinnacleField
}

# Paints the Pinnacle field the way the Override one is painted: same floor, wall,
# and Goal symbols; tape lines, rollers on the walls, loaders, and loose objects.
function Show-PinnacleField {
    param($G, $Pal, $Field, [double]$Ox, [double]$Oy, [double]$Sc)
    $wall = [double]$Field.Wall
    $left = $Ox - $wall * $Sc
    $top = $Oy - $wall * $Sc
    $side = 2.0 * $wall * $Sc
    $G.FillRectangle($Pal.BackBrush, [single]$left, [single]$top, [single]$side, [single]$side)
    $tapePen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(130, $script:MapColors.Idle), [single][math]::Max(1, (Px 2)))
    try {
        foreach ($t in $Field.Tape) {
            $G.DrawLine($tapePen, [single]($Ox + $t[0] * $Sc), [single]($Oy - $t[1] * $Sc), [single]($Ox + $t[2] * $Sc), [single]($Oy - $t[3] * $Sc))
        }
    } finally { $tapePen.Dispose() }
    $G.DrawRectangle($Pal.BorderPen, [single]$left, [single]$top, [single]$side, [single]$side)
    # Roller bars sit on the walls, 25.8 in long.
    $half = 12.9 * $Sc
    foreach ($t in $Field.Rollers) {
        $tx = $Ox + $t[0] * $Sc
        $ty = $Oy - $t[1] * $Sc
        if ([math]::Abs($t[1]) -gt [math]::Abs($t[0])) {
            $G.DrawLine($Pal.TogglePen, [single]($tx - $half), [single]$ty, [single]($tx + $half), [single]$ty)
        } else {
            $G.DrawLine($Pal.TogglePen, [single]$tx, [single]($ty - $half), [single]$tx, [single]($ty + $half))
        }
    }
    # Loaders, about 5.2 in wide by 3.9 in deep.
    $lw = [math]::Max((Px 4), 5.2 * $Sc)
    $lh = [math]::Max((Px 3), 3.9 * $Sc)
    foreach ($l in $Field.Loaders) {
        $G.FillRectangle($Pal.ObjBrush, [single]($Ox + $l[0] * $Sc - $lw / 2.0), [single]($Oy - $l[1] * $Sc - $lh / 2.0), [single]$lw, [single]$lh)
        $G.DrawRectangle($Pal.GridPen, [single]($Ox + $l[0] * $Sc - $lw / 2.0), [single]($Oy - $l[1] * $Sc - $lh / 2.0), [single]$lw, [single]$lh)
    }
    # Clusters of three 3.2 in objects against the walls, then single Cups, as small dots.
    $cr = [math]::Max((Px 2), 1.6 * $Sc)
    foreach ($o in $Field.Clusters) {
        $G.FillEllipse($Pal.ObjBrush, [single]($Ox + $o[0] * $Sc - $cr), [single]($Oy - $o[1] * $Sc - $cr), [single](2.0 * $cr), [single](2.0 * $cr))
    }
    $dot = [math]::Max((Px 2), 0.9 * $Sc)
    foreach ($o in $Field.Cups) {
        $G.FillEllipse($Pal.ObjBrush, [single]($Ox + $o[0] * $Sc - $dot), [single]($Oy - $o[1] * $Sc - $dot), [single](2.0 * $dot), [single](2.0 * $dot))
    }
    # Pins lying down, 6.5 in by 3.02 in, turned to their angle.
    $hl = [math]::Max((Px 3), 3.25 * $Sc)
    $hw = [math]::Max((Px 1.5), 1.51 * $Sc)
    foreach ($pn in $Field.Pins) {
        $a = [double]$pn[2] * [math]::PI / 180.0
        $ux = [math]::Cos($a); $uy = -[math]::Sin($a)
        $vx = -$uy; $vy = $ux
        $cx = $Ox + $pn[0] * $Sc
        $cy = $Oy - $pn[1] * $Sc
        $box = [System.Drawing.PointF[]]@(
            [System.Drawing.PointF]::new([single]($cx + $ux * $hl + $vx * $hw), [single]($cy + $uy * $hl + $vy * $hw)),
            [System.Drawing.PointF]::new([single]($cx + $ux * $hl - $vx * $hw), [single]($cy + $uy * $hl - $vy * $hw)),
            [System.Drawing.PointF]::new([single]($cx - $ux * $hl - $vx * $hw), [single]($cy - $uy * $hl - $vy * $hw)),
            [System.Drawing.PointF]::new([single]($cx - $ux * $hl + $vx * $hw), [single]($cy - $uy * $hl + $vy * $hw)))
        $G.FillPolygon($Pal.ObjBrush, $box)
        $G.DrawPolygon($Pal.GridPen, $box)
    }
    # Goals: ours filled, theirs a square, neutral open (the same symbols as the Override field).
    $goalR = [math]::Max((Px 5), 2.4 * $Sc)
    foreach ($gl in $Field.Goals) {
        Show-MapShape $G $Pal ([string]$gl[0]) ($Ox + $gl[1] * $Sc) ($Oy - $gl[2] * $Sc) $goalR
    }
}

# Paints what stands on the Override field (and the Skills field, which is the same layout):
# Load Zones, Loaders, Cups as rings, stacks as a ring and a dot, lying Pins as bars with a
# colored tip, then the Goals. A neutral Goal that starts a match shows its standing Pin.
function Show-OverrideObjects {
    param($G, $Pal, $Field, [double]$Ox, [double]$Oy, [double]$Sc)
    foreach ($l in $Field.Loaders) {
        if ($null -ne $l.Zone) {
            $zx = $Ox + $l.Zone[0] * $Sc; $zy = $Oy - $l.Zone[3] * $Sc
            $G.DrawRectangle($Pal.ZonePen, [single]$zx, [single]$zy, [single](($l.Zone[2] - $l.Zone[0]) * $Sc), [single](($l.Zone[3] - $l.Zone[1]) * $Sc))
        }
        # A diamond, like the web map's Loader mark.
        $lr = [double][math]::Max((Px 4), 2.6 * $Sc)
        $lx = $Ox + $l.X * $Sc; $ly = $Oy - $l.Y * $Sc
        $G.DrawPolygon($Pal.MutedPen, [System.Drawing.PointF[]]@(
            [System.Drawing.PointF]::new([single]$lx, [single]($ly - $lr)), [System.Drawing.PointF]::new([single]($lx + $lr), [single]$ly),
            [System.Drawing.PointF]::new([single]$lx, [single]($ly + $lr)), [System.Drawing.PointF]::new([single]($lx - $lr), [single]$ly)))
    }
    $cr = [double][math]::Max((Px 3), 1.58 * $Sc)
    foreach ($o in $Field.Objects) {
        $cx = $Ox + $o.X * $Sc; $cy = $Oy - $o.Y * $Sc
        if ($o.Kind -eq 'pin_flat') {
            $a = [double]$o.Angle * [math]::PI / 180.0
            $ux = [math]::Cos($a); $uy = -[math]::Sin($a)
            $vx = -$uy; $vy = $ux
            $hl = [math]::Max((Px 3), $o.Len / 2.0 * $Sc); $hw = [math]::Max((Px 1.5), $o.W / 2.0 * $Sc)
            $box = [System.Drawing.PointF[]]@(
                [System.Drawing.PointF]::new([single]($cx + $ux * $hl + $vx * $hw), [single]($cy + $uy * $hl + $vy * $hw)),
                [System.Drawing.PointF]::new([single]($cx + $ux * $hl - $vx * $hw), [single]($cy + $uy * $hl - $vy * $hw)),
                [System.Drawing.PointF]::new([single]($cx - $ux * $hl - $vx * $hw), [single]($cy - $uy * $hl - $vy * $hw)),
                [System.Drawing.PointF]::new([single]($cx - $ux * $hl + $vx * $hw), [single]($cy - $uy * $hl + $vy * $hw)))
            $G.FillPolygon($Pal.ObjBrush, $box)
            if ($o.Tip) {
                # The colored end, 2.4 in long.
                $tl = [math]::Min((2.4 * $Sc), (2.0 * $hl))
                $tip = [System.Drawing.PointF[]]@(
                    [System.Drawing.PointF]::new([single]($cx + $ux * $hl + $vx * $hw), [single]($cy + $uy * $hl + $vy * $hw)),
                    [System.Drawing.PointF]::new([single]($cx + $ux * $hl - $vx * $hw), [single]($cy + $uy * $hl - $vy * $hw)),
                    [System.Drawing.PointF]::new([single]($cx + $ux * ($hl - $tl) - $vx * $hw), [single]($cy + $uy * ($hl - $tl) - $vy * $hw)),
                    [System.Drawing.PointF]::new([single]($cx + $ux * ($hl - $tl) + $vx * $hw), [single]($cy + $uy * ($hl - $tl) + $vy * $hw)))
                if ($o.Tip -eq 'red') { $G.FillPolygon($Pal.TipRed, $tip) } else { $G.FillPolygon($Pal.TipBlue, $tip) }
            }
            $G.DrawPolygon($Pal.GridPen, $box)
        } else {
            $G.DrawEllipse($Pal.ObjPen, [single]($cx - $cr), [single]($cy - $cr), [single](2.0 * $cr), [single](2.0 * $cr))
            if ($o.Kind -eq 'stack') {
                $dr = $cr * 0.45
                $brush = $Pal.ObjDot
                if ($o.Tip -eq 'red') { $brush = $Pal.TipRed } elseif ($o.Tip -eq 'blue') { $brush = $Pal.TipBlue }
                $G.FillEllipse($brush, [single]($cx - $dr), [single]($cy - $dr), [single](2.0 * $dr), [single](2.0 * $dr))
            }
        }
    }
    $goalR = [math]::Max((Px 5), 2.4 * $Sc)
    foreach ($gl in $Field.Goals) {
        $gx = $Ox + $gl[1] * $Sc; $gy = $Oy - $gl[2] * $Sc
        Show-MapShape $G $Pal ([string]$gl[0]) $gx $gy $goalR
        if ($gl[3]) {
            $pr = $goalR * 0.42
            $G.FillEllipse($Pal.ObjDot, [single]($gx - $pr), [single]($gy - $pr), [single](2.0 * $pr), [single](2.0 * $pr))
        }
    }
}

# One small symbol, centered on (X, Y), R pixels from center to edge. Goals use
# alliance, neutral, opponent. Marks use drop, pin, stack, toggle, push.
function Show-MapShape {
    param($G, $Pal, [string]$Kind, [double]$X, [double]$Y, [double]$R)
    $x0 = [single]($X - $R)
    $y0 = [single]($Y - $R)
    $d = [single](2.0 * $R)
    if ($Kind -eq 'alliance') {
        $G.FillEllipse($Pal.AccentTint, $x0, $y0, $d, $d)
        $G.DrawEllipse($Pal.AccentPen, $x0, $y0, $d, $d)
    } elseif ($Kind -eq 'neutral') {
        $G.FillEllipse($Pal.BackBrush, $x0, $y0, $d, $d)
        $G.DrawEllipse($Pal.MutedPen, $x0, $y0, $d, $d)
    } elseif ($Kind -eq 'opponent') {
        $G.FillRectangle($Pal.BadTint, $x0, $y0, $d, $d)
        $G.DrawRectangle($Pal.BadPen, $x0, $y0, $d, $d)
    } elseif ($Kind -eq 'drop') {
        $pts = [System.Drawing.PointF[]]@(
            [System.Drawing.PointF]::new([single]($X - $R), [single]($Y - 0.8 * $R)),
            [System.Drawing.PointF]::new([single]($X + $R), [single]($Y - 0.8 * $R)),
            [System.Drawing.PointF]::new([single]$X, [single]($Y + $R)))
        $G.FillPolygon($Pal.AccentBrush, $pts)
        $G.DrawPolygon($Pal.WhitePen, $pts)
    } elseif ($Kind -eq 'stack') {
        $G.FillRectangle($Pal.AccentBrush, $x0, $y0, $d, $d)
        $G.DrawRectangle($Pal.WhitePen, $x0, $y0, $d, $d)
    } elseif ($Kind -eq 'toggle') {
        $pts = [System.Drawing.PointF[]]@(
            [System.Drawing.PointF]::new([single]$X, [single]($Y - $R)),
            [System.Drawing.PointF]::new([single]($X + $R), [single]$Y),
            [System.Drawing.PointF]::new([single]$X, [single]($Y + $R)),
            [System.Drawing.PointF]::new([single]($X - $R), [single]$Y))
        $G.FillPolygon($Pal.AccentBrush, $pts)
        $G.DrawPolygon($Pal.WhitePen, $pts)
    } elseif ($Kind -eq 'act') {
        # A proposed plan's action, in the key.
        $G.FillEllipse($Pal.ActBrush, $x0, $y0, $d, $d)
        $G.DrawEllipse($Pal.WhitePen, $x0, $y0, $d, $d)
    } elseif ($Kind -eq 'push') {
        $G.DrawLine($Pal.CrossPen, [single]($X - $R), [single]$Y, [single]($X + $R), [single]$Y)
        $G.DrawLine($Pal.CrossPen, [single]$X, [single]($Y - $R), [single]$X, [single]($Y + $R))
    } else {
        # pin, and any mark type this version does not know
        $G.FillEllipse($Pal.AccentBrush, $x0, $y0, $d, $d)
        $G.DrawEllipse($Pal.WhitePen, $x0, $y0, $d, $d)
    }
}

# A recording's path as screen points. Long recordings are thinned to at most
# Max points: the line looks the same and a repaint stays quick.
function Get-ScreenPath {
    param($S, [int]$Max, [double]$Ox, [double]$Oy, [double]$Scale, [bool]$Mirror = $false)
    $n = $S.X.Length
    $list = New-Object 'System.Collections.Generic.List[System.Drawing.PointF]'
    if ($n -lt 1) { return ,$list.ToArray() }
    $stride = 1
    if ($n -gt $Max) { $stride = [int][math]::Ceiling($n / $Max) }
    # Mirror reflects each point across y = -x, so a Left-frame recording can be drawn on the Right side.
    for ($i = 0; $i -lt $n; $i += $stride) {
        $px = $S.X[$i]; $py = $S.Y[$i]
        if ($Mirror) { $px = 0.0 - $S.Y[$i]; $py = 0.0 - $S.X[$i] }
        [void]$list.Add([System.Drawing.PointF]::new([single]($Ox + $px * $Scale), [single]($Oy - $py * $Scale)))
    }
    $last = $n - 1
    if (($last % $stride) -ne 0) {
        $px = $S.X[$last]; $py = $S.Y[$last]
        if ($Mirror) { $px = 0.0 - $S.Y[$last]; $py = 0.0 - $S.X[$last] }
        [void]$list.Add([System.Drawing.PointF]::new([single]($Ox + $px * $Scale), [single]($Oy - $py * $Scale)))
    }
    return ,$list.ToArray()
}

# Paints the field and the selected recording. Field to scale: 1 inch = Scale
# pixels, screen x = Ox + x * Scale, screen y = Oy - y * Scale (field +Y is up).
function Show-RouteMapCanvas {
    param($G, $Size)
    $c = $script:MapColors
    $f = $script:Fonts
    $m = $script:Map
    $vside = Get-CloudViewSide
    # The Pinnacle field is never mirrored; the Override field is drawn from the picked side.
    $fieldName = Get-ViewFieldName
    $pin = ($fieldName -ceq 'pinnacle')
    $skills = ($fieldName -ceq 'skills')
    if ($pin) { $field = Get-PinnacleField } else { $field = Get-ViewField $vside $fieldName }
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $G.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $G.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::ClearTypeGridFit
    $G.Clear($c.HeaderBack)
    $W = [double]$Size.Width
    $H = [double]$Size.Height
    if (($W -lt 100) -or ($H -lt 160)) { return }

    $thin = [double][math]::Max(1, (Px 1))
    $mkPen = { param($col, $w) New-Object System.Drawing.Pen($col, [single]$w) }
    $pal = @{}
    try {
        $pal.BackBrush = New-Object System.Drawing.SolidBrush($c.Back)
        $pal.TintBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(16, $c.Accent))
        $pal.AccentBrush = New-Object System.Drawing.SolidBrush($c.Accent)
        $pal.AccentTint = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(64, $c.Accent))
        $pal.TextBrush = New-Object System.Drawing.SolidBrush($c.Text)
        $pal.MutedBrush = New-Object System.Drawing.SolidBrush($c.Muted)
        $pal.IdleBrush = New-Object System.Drawing.SolidBrush($c.Idle)
        $pal.ObjBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(110, $c.Idle))
        $pal.BadTint = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(40, $c.Bad))
        $pal.GoodBrush = New-Object System.Drawing.SolidBrush($c.Good)
        $pal.WarnBrush = New-Object System.Drawing.SolidBrush($c.Warn)
        $pal.BadBrush = New-Object System.Drawing.SolidBrush($c.Bad)
        $pal.GridPen = & $mkPen $c.Line $thin
        $pal.ObjPen = & $mkPen ([System.Drawing.Color]::FromArgb(190, $c.Muted)) ($thin * 1.5)
        $pal.ObjDot = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(200, $c.Muted))
        $pal.TipRed = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(198, 47, 47))
        $pal.TipBlue = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(47, 98, 201))
        $pal.ZonePen = & $mkPen $c.Border $thin
        $pal.ZonePen.DashStyle = [System.Drawing.Drawing2D.DashStyle]::Dash
        $pal.BorderPen = & $mkPen $c.Border ($thin * 1.5)
        $pal.AutoPen = & $mkPen $c.Warn ($thin * 1.5)
        $pal.AutoPen.DashStyle = [System.Drawing.Drawing2D.DashStyle]::Dash
        $pal.TogglePen = & $mkPen $c.Idle (Px 4)
        $pal.AccentPen = & $mkPen $c.Accent ($thin * 1.5)
        $pal.MutedPen = & $mkPen $c.Muted ($thin * 1.5)
        $pal.BadPen = & $mkPen $c.Bad ($thin * 1.5)
        $pal.WhitePen = & $mkPen ([System.Drawing.Color]::White) ($thin * 1.5)
        $pal.CrossPen = & $mkPen $c.Accent (Px 3)
        $pal.PathPen = & $mkPen $c.Accent (Px 3)
        $pal.PathPen.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
        $pal.PathPen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
        $pal.PathPen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
        $pal.OtherPen = & $mkPen ([System.Drawing.Color]::FromArgb(150, $c.Idle)) (Px 2)
        $pal.OtherPen.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
        # Predicted from the code: dashed gray. Clean route: dark solid.
        $pal.PredPen = & $mkPen $c.Muted (Px 3)
        $pal.PredPen.DashStyle = [System.Drawing.Drawing2D.DashStyle]::Dash
        $pal.PredPen.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
        $pal.CleanPen = & $mkPen $c.Text (Px 2)
        $pal.CleanPen.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
        $pal.RobotPen = & $mkPen $c.Accent (Px 2)
        $pal.RobotFill = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(48, $c.Accent))
        $pal.GoodPen = & $mkPen $c.Good (Px 2)
        $pal.WarnPen = & $mkPen $c.Warn (Px 2)
        $pal.BadLine = & $mkPen $c.Bad (Px 2)
        $pal.LinePen = & $mkPen $c.Line $thin
        $pal.PlanPen = & $mkPen $c.Plan (Px 3)
        $pal.ActBrush = New-Object System.Drawing.SolidBrush($c.Act)

        # What to draw: the selected recording, framed to its path unless Whole field is on.
        # While a plan is drawn: the whole field with only the prediction under the lines,
        # so no recording is mistaken for part of the plan.
        $drawing = [bool]$script:Plan.On
        $sel = $null
        if ((-not $drawing) -and ($m.Selected -ge 0) -and ($m.Selected -lt $m.Sessions.Count)) { $sel = Get-ViewSession $m.Sessions[$m.Selected] $vside }
        $pred = Get-CloudPredicted
        # A prediction from the other field would sit in the wrong place, so it stays hidden.
        if (($null -ne $pred) -and (([string]$pred.Field -ceq 'pinnacle') -ne $pin)) { $pred = $null }
        $clean = $null
        if ((-not $drawing) -and (-not $pin)) { $clean = Get-CloudClean }
        $boxes = New-Object System.Collections.ArrayList
        if ($null -ne $sel) { [void]$boxes.Add((Get-SessionBounds $sel)) }
        if ($null -ne $pred) { [void]$boxes.Add((Get-SessionBounds $pred)) }
        if ($null -ne $clean) { [void]$boxes.Add((Get-SessionBounds $clean)) }
        $bounds = Merge-Bounds $boxes.ToArray()
        # Legend entries for the lines that are on the drawing.
        $lineItems = New-Object System.Collections.ArrayList
        $predLabel = ''
        if ($null -ne $pred) {
            $predLabel = Get-PredictedLabel
            $predText = 'Predicted'
            if ($null -ne $sel) { $predText = $predLabel }
            [void]$lineItems.Add(@('predline', $predText))
        }
        if ($null -ne $sel) {
            $rawText = 'Recorded'
            if ([string]$sel.Kind -like 'teach*') { $rawText = 'Raw' }
            [void]$lineItems.Add(@('rawline', $rawText))
        }
        if ($null -ne $clean) { [void]$lineItems.Add(@('cleanline', 'Clean')) }
        if ($drawing) { [void]$lineItems.Add(@('planline', 'Proposed plan')); [void]$lineItems.Add(@('act', 'Action')) }
        $legendExtra = 0.0
        # While drawing, the key has no row of recording marks, so the line row takes its place.
        if (($lineItems.Count -gt 0) -and (-not $drawing)) { $legendExtra = [double](Px 20) }
        $areaTop = [double](Px 36)
        $areaBottom = $H - (Px 52) - $legendExtra
        $areaH = $areaBottom - $areaTop
        $vp = Get-MapViewport -Width $W -Height $areaH -Pad (Px 22) -Whole (([bool]$m.Whole) -or $drawing) -Bounds $bounds -Wall $field.Wall
        $sc = [double]$vp.Scale
        $ox = $W / 2.0 - $vp.Cx * $sc
        $oy = $areaTop + $areaH / 2.0 + $vp.Cy * $sc
        $script:PlanView = @{ Ox = $ox; Oy = $oy; Sc = $sc; Top = $areaTop; Bottom = $areaBottom; Wall = [double]$field.Wall }

        $wall = [double]$field.Wall
        $left = $ox - $wall * $sc
        $top = $oy - $wall * $sc
        $side = 2.0 * $wall * $sc
        $G.SetClip([System.Drawing.RectangleF]::new(0, [single]$areaTop, [single]$W, [single]$areaH))

        if ($pin) {
            Show-PinnacleField $G $pal $field $ox $oy $sc
        } else {
        # Floor, our side of the Autonomous Line (below y = x, left out in Skills, which has no other side), tile seams, wall.
        $G.FillRectangle($pal.BackBrush, [single]$left, [single]$top, [single]$side, [single]$side)
        $tint = [System.Drawing.PointF[]]@(
            [System.Drawing.PointF]::new([single]$left, [single]($top + $side)),
            [System.Drawing.PointF]::new([single]($left + $side), [single]($top + $side)),
            [System.Drawing.PointF]::new([single]($left + $side), [single]$top))
        if (-not $skills) { $G.FillPolygon($pal.TintBrush, $tint) }
        # Tiles are about 23.6 in, the spacing of the Goals.
        foreach ($k in -2..2) {
            $gx = $ox + 23.6 * $k * $sc
            $gy = $oy - 23.6 * $k * $sc
            $G.DrawLine($pal.GridPen, [single]$gx, [single]$top, [single]$gx, [single]($top + $side))
            $G.DrawLine($pal.GridPen, [single]$left, [single]$gy, [single]($left + $side), [single]$gy)
        }
        $G.DrawRectangle($pal.BorderPen, [single]$left, [single]$top, [single]$side, [single]$side)
        # Autonomous Line, y = x, from the left back corner to the far right corner.
        $G.DrawLine($pal.AutoPen, [single]$left, [single]($top + $side), [single]($left + $side), [single]$top)

        # Toggle bars sit on the walls, about 25.8 in long.
        foreach ($t in $field.Toggles) {
            $tx = $ox + $t[0] * $sc
            $ty = $oy - $t[1] * $sc
            $half = 12.9 * $sc
            if ([math]::Abs($t[1]) -gt [math]::Abs($t[0])) {
                $G.DrawLine($pal.TogglePen, [single]($tx - $half), [single]$ty, [single]($tx + $half), [single]$ty)
            } else {
                $G.DrawLine($pal.TogglePen, [single]$tx, [single]($ty - $half), [single]$tx, [single]($ty + $half))
            }
        }
        # Load Zones, Loaders, then every Cup and Pin, then the Goals on top.
        Show-OverrideObjects $G $pal $field $ox $oy $sc
        }
        # Recordings: the others faint, the selected one strong.
        $drawn = 0
        if ($drawing) { $drawn = 30 }
        for ($i = $m.Sessions.Count - 1; ($i -ge 0) -and ($drawn -lt 30); $i--) {
            if ($i -eq $m.Selected) { continue }
            $pts = Get-ScreenPath $m.Sessions[$i] 160 $ox $oy $sc ($vside -eq 'R')
            if ($pts.Length -ge 2) { $G.DrawLines($pal.OtherPen, $pts); $drawn++ }
        }
        # The prediction, dashed, in the picked side's own frame.
        if ($null -ne $pred) {
            $pts = Get-ScreenPath $pred 500 $ox $oy $sc
            if ($pts.Length -ge 2) { $G.DrawLines($pal.PredPen, $pts) }
            if ($pts.Length -ge 1) {
                $sr = [double](Px 4)
                $G.FillEllipse($pal.BackBrush, [single]($pts[0].X - $sr), [single]($pts[0].Y - $sr), [single](2 * $sr), [single](2 * $sr))
                $G.DrawEllipse($pal.MutedPen, [single]($pts[0].X - $sr), [single]($pts[0].Y - $sr), [single](2 * $sr), [single](2 * $sr))
            }
        }
        # The cleaned route of a taught route: a line through its steps, a dot at each.
        if ($null -ne $clean) {
            $pts = Get-ScreenPath $clean 200 $ox $oy $sc
            if ($pts.Length -ge 2) { $G.DrawLines($pal.CleanPen, $pts) }
            $cr = [double](Px 3)
            foreach ($pt in $pts) { $G.FillEllipse($pal.TextBrush, [single]($pt.X - $cr), [single]($pt.Y - $cr), [single](2 * $cr), [single](2 * $cr)) }
        }
        if ($null -ne $sel) {
            $pts = Get-ScreenPath $sel 500 $ox $oy $sc
            if ($pts.Length -ge 2) { $G.DrawLines($pal.PathPen, $pts) }
            if ($pts.Length -ge 1) {
                $sr = [double](Px 4)
                $G.FillEllipse($pal.BackBrush, [single]($pts[0].X - $sr), [single]($pts[0].Y - $sr), [single](2 * $sr), [single](2 * $sr))
                $G.DrawEllipse($pal.AccentPen, [single]($pts[0].X - $sr), [single]($pts[0].Y - $sr), [single](2 * $sr), [single](2 * $sr))
            }
            # Step results: a line from where the step aimed to where the robot ended, colored by the miss.
            $er = [double](Px 4)
            foreach ($e in $sel.Events) {
                $want = Get-StepTargets ([string]$e.Type)
                if (-not $want.Pos) { continue }
                $ax = $ox + $e.X * $sc; $ay = $oy - $e.Y * $sc
                $bx = $ox + $e.Tx * $sc; $by = $oy - $e.Ty * $sc
                $band = Get-MissBand ([math]::Sqrt(($e.X - $e.Tx) * ($e.X - $e.Tx) + ($e.Y - $e.Ty) * ($e.Y - $e.Ty)))
                $linePen = $pal.GoodPen; $dotBrush = $pal.GoodBrush
                if ($band -eq 'warn') { $linePen = $pal.WarnPen; $dotBrush = $pal.WarnBrush }
                elseif ($band -eq 'bad') { $linePen = $pal.BadLine; $dotBrush = $pal.BadBrush }
                $G.DrawLine($linePen, [single]$bx, [single]$by, [single]$ax, [single]$ay)
                $G.DrawEllipse($pal.MutedPen, [single]($bx - $er), [single]($by - $er), [single](2 * $er), [single](2 * $er))
                $G.FillEllipse($dotBrush, [single]($ax - $er), [single]($ay - $er), [single](2 * $er), [single](2 * $er))
            }
            foreach ($mk in $sel.Marks) {
                Show-MapShape $G $pal ([string]$mk.Type) ($ox + $mk.X * $sc) ($oy - $mk.Y * $sc) (Px 6)
            }
            # Robot box at the last pose. Heading 0 faces +Y and turns clockwise.
            $has = $false
            $rx = 0.0; $ry = 0.0; $rh = 0.0
            $cnt = $sel.X.Length
            if ($cnt -gt 0) { $rx = $sel.X[$cnt - 1]; $ry = $sel.Y[$cnt - 1]; $rh = $sel.H[$cnt - 1]; $has = $true }
            elseif ($sel.Events.Count -gt 0) { $le = $sel.Events[$sel.Events.Count - 1]; $rx = $le.X; $ry = $le.Y; $rh = $le.H; $has = $true }
            if ($has) {
                $rad = $rh * [math]::PI / 180.0
                $fx = [math]::Sin($rad); $fy = [math]::Cos($rad)
                $sx = [math]::Cos($rad); $sy = -[math]::Sin($rad)
                $hf = $field.RobotFront
                $hb = $field.RobotBack
                $hw = $field.RobotWidth / 2.0
                $corner = {
                    param($a, $b)
                    [System.Drawing.PointF]::new([single]($ox + ($rx + $fx * $a + $sx * $b) * $sc), [single]($oy - ($ry + $fy * $a + $sy * $b) * $sc))
                }
                $fr = & $corner $hf $hw
                $fl = & $corner $hf (-$hw)
                $bl = & $corner (-$hb) (-$hw)
                $br = & $corner (-$hb) $hw
                $box = [System.Drawing.PointF[]]@($fr, $fl, $bl, $br)
                $G.FillPolygon($pal.RobotFill, $box)
                $G.DrawPolygon($pal.RobotPen, $box)
                $G.DrawLine($pal.PathPen, $fr, $fl)
            }
        }
        if ($drawing) { Show-PlanLayer $G $ox $oy $sc }
        # Which way is the station? Under the bottom wall when there is room.
        $below = $top + $side + (Px 2)
        if ((($below + (Px 15)) -le $areaBottom) -and ($vside -ne 'R')) {
            $lw = $G.MeasureString('Our station', $f.Small).Width
            $G.DrawString('Our station', $f.Small, $pal.MutedBrush, [single]($ox - $lw / 2.0), [single]$below)
        }
        $G.ResetClip()

        # Caption (top) and legend (bottom).
        $caption = ''
        $note = ''
        if ($drawing) {
            $caption = 'Proposed plan'
            $planSide = [string]$script:Plan.Side
            if (-not $planSide) { $planSide = $vside }
            if ($planSide -eq 'R') { $note = 'Right side' } else { $note = 'Left side' }
        } elseif ($null -ne $sel) {
            $caption = (Get-KindLabel ([string]$sel.Kind) 'L') + '   ' + (Format-MapWhen ([string]$sel.When)) + '   ' + $sel.Rows + ' rows'
            # Recordings from older builds (and cloud ones) carry no sensor or driver count, so their caption stays as it was.
            $sensorRows = 0
            if (($sel -is [System.Collections.IDictionary]) -and $sel.Contains('SensorRows')) { $sensorRows = [int]$sel['SensorRows'] }
            if ($sensorRows -gt 0) { $caption += ' + ' + $sensorRows + ' sensor rows' }
            $driverRows = 0
            if (($sel -is [System.Collections.IDictionary]) -and $sel.Contains('DriverRows')) { $driverRows = [int]$sel['DriverRows'] }
            if ($driverRows -gt 0) { $caption += ' + ' + $driverRows + ' driver rows' }
            if ([string]$sel.WasSide -ne $vside) {
                if ($sel.WasSide -eq 'R') { $note = 'Recorded on the right side, shown mirrored' } else { $note = 'Recorded on the left side, shown mirrored' }
            }
        } elseif ($null -ne $pred) {
            $caption = $predLabel
        } elseif ($m.Loading) {
            $caption = 'Reading recordings...'
        } elseif ($m.Error) {
            $caption = 'Could not read the recordings'
        } elseif ($m.Loaded) {
            $caption = 'No recordings yet'
        }
        if ($caption) { $G.DrawString($caption, $f.Strong, $pal.TextBrush, [single](Px 14), [single](Px 8)) }
        if ($note) {
            $nw = $G.MeasureString($note, $f.Small).Width
            $G.DrawString($note, $f.Small, $pal.MutedBrush, [single]($W - $nw - (Px 14)), [single](Px 11))
        }
        if (($m.Sessions.Count -eq 0) -and $m.Loaded -and (-not $m.Loading) -and ($null -eq $pred) -and (-not $drawing)) {
            $cardW = [double](Px 300)
            $cardH = [double](Px 64)
            $card = [System.Drawing.RectangleF]::new([single]($W / 2.0 - $cardW / 2.0), [single]($areaTop + $areaH / 2.0 - $cardH / 2.0), [single]$cardW, [single]$cardH)
            $G.FillRectangle($pal.BackBrush, $card)
            $G.DrawRectangle($pal.LinePen, $card.X, $card.Y, $card.Width, $card.Height)
            $fmt = New-Object System.Drawing.StringFormat
            try {
                $fmt.Alignment = [System.Drawing.StringAlignment]::Center
                $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
                $inner = [System.Drawing.RectangleF]::new($card.X + (Px 12), $card.Y + (Px 6), $card.Width - (Px 24), $card.Height - (Px 12))
                $G.DrawString((Get-MapEmptyText), $f.Small, $pal.MutedBrush, $inner, $fmt)
            } finally { $fmt.Dispose() }
        }
        $r = [double](Px 5)
        $rows = New-Object System.Collections.ArrayList
        if ($lineItems.Count -gt 0) { [void]$rows.Add($lineItems.ToArray()) }
        if (-not $drawing) { [void]$rows.Add(@(@('drop', 'Drop'), @('pin', 'Pin'), @('stack', 'Stack'), @('toggle', 'Toggle'), @('push', 'Push'))) }
        $goalRow = @(@('alliance', 'Alliance goal'), @('neutral', 'Neutral goal'), @('opponent', 'Opponent goal'))
        # Skills has no other alliance.
        if ($skills) { $goalRow = @(@('alliance', 'Alliance goal'), @('neutral', 'Neutral goal')) }
        # The Autonomous Line is Override's; the Pinnacle field has none.
        if (-not $pin) { $goalRow += ,@('line', 'Autonomous Line') }
        [void]$rows.Add($goalRow)
        $linePens = @{ line = $pal.AutoPen; predline = $pal.PredPen; rawline = $pal.PathPen; cleanline = $pal.CleanPen; planline = $pal.PlanPen }
        $rowY = $H - (Px 44) - $legendExtra
        foreach ($row in $rows) {
            $lx = [double](Px 14)
            foreach ($item in $row) {
                $cy = $rowY + (Px 8)
                if ($linePens.ContainsKey([string]$item[0])) {
                    $lineW = 2.0 * $r + (Px 6)
                    if ($item[0] -ne 'line') { $lineW = [double](Px 24) }
                    $G.DrawLine($linePens[[string]$item[0]], [single]$lx, [single]$cy, [single]($lx + $lineW), [single]$cy)
                    $lx += $lineW
                } else {
                    Show-MapShape $G $pal $item[0] ($lx + $r) $cy $r
                    $lx += 2.0 * $r
                }
                $lx += Px 5
                $G.DrawString($item[1], $f.Small, $pal.MutedBrush, [single]$lx, [single]$rowY)
                $lx += $G.MeasureString($item[1], $f.Small).Width + (Px 8)
            }
            $rowY += Px 20
        }
    } finally {
        foreach ($o in @($pal.Values)) { try { $o.Dispose() } catch { } }
    }
}

# The plan on the field, sized in pixels like the web map's marks: each line with a
# dot where it starts, an arrow where it ends, and its number; each action as a
# lettered badge on a short stem from its true point; the spot the action menu is
# open at; and the line being dragged right now.
function Show-PlanLayer {
    param($G, [double]$Ox, [double]$Oy, [double]$Sc)
    $c = $script:MapColors
    $p = $script:Plan
    $k = [double]$script:Scale
    $res = @{}
    $fmt = New-Object System.Drawing.StringFormat
    try {
        $fmt.Alignment = [System.Drawing.StringAlignment]::Center
        $fmt.LineAlignment = [System.Drawing.StringAlignment]::Center
        $res.Pen = New-Object System.Drawing.Pen($c.Plan, [single](3.0 * $k))
        $res.Draft = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(178, $c.Plan), [single](3.0 * $k))
        foreach ($pen in @($res.Pen, $res.Draft)) {
            $pen.LineJoin = [System.Drawing.Drawing2D.LineJoin]::Round
            $pen.StartCap = [System.Drawing.Drawing2D.LineCap]::Round
            $pen.EndCap = [System.Drawing.Drawing2D.LineCap]::Round
        }
        $res.PlanBrush = New-Object System.Drawing.SolidBrush($c.Plan)
        $res.ActBrush = New-Object System.Drawing.SolidBrush($c.Act)
        $res.Edge = New-Object System.Drawing.Pen([System.Drawing.Color]::White, [single](1.5 * $k))
        $res.Stem = New-Object System.Drawing.Pen($c.Act, [single](1.25 * $k))
        $res.HotPen = New-Object System.Drawing.Pen($c.Text, [single](2.0 * $k))
        $res.PickFill = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(178, [System.Drawing.Color]::White))
        $res.PickPen = New-Object System.Drawing.Pen($c.Act, [single](2.0 * $k))
        $toPt = { param($x, $y) [System.Drawing.PointF]::new([single]($Ox + $x * $Sc), [single]($Oy - $y * $Sc)) }
        $disc = {
            param($Brush, $Pen, [double]$Cx, [double]$Cy, [double]$R)
            $G.FillEllipse($Brush, [single]($Cx - $R), [single]($Cy - $R), [single](2.0 * $R), [single](2.0 * $R))
            if ($null -ne $Pen) { $G.DrawEllipse($Pen, [single]($Cx - $R), [single]($Cy - $R), [single](2.0 * $R), [single](2.0 * $R)) }
        }
        $lines = @($p.Lines)
        foreach ($l in $lines) {
            $pts = New-Object 'System.Drawing.PointF[]' $l.X.Length
            for ($i = 0; $i -lt $l.X.Length; $i++) { $pts[$i] = & $toPt $l.X[$i] $l.Y[$i] }
            if ($pts.Length -ge 2) { $G.DrawLines($res.Pen, $pts) }
        }
        foreach ($l in $lines) {
            $n = $l.X.Length
            $a = & $toPt $l.X[0] $l.Y[0]
            & $disc $res.PlanBrush $res.Edge $a.X $a.Y (4.5 * $k)
            # The arrow points the way the last 14 px of the line runs.
            $z = & $toPt $l.X[$n - 1] $l.Y[$n - 1]
            $bk = Get-PlanArrowBack $l (14.0 * $k / $Sc)
            $b = & $toPt $bk[0] $bk[1]
            $dx = [double]($z.X - $b.X); $dy = [double]($z.Y - $b.Y)
            $dl = [math]::Sqrt($dx * $dx + $dy * $dy)
            if ($dl -lt 0.001) { $dx = 1.0; $dy = 0.0 } else { $dx /= $dl; $dy /= $dl }
            $bx = $z.X - 13.0 * $k * $dx; $by = $z.Y - 13.0 * $k * $dy
            $tri = [System.Drawing.PointF[]]@(
                $z,
                [System.Drawing.PointF]::new([single]($bx - 7.0 * $k * $dy), [single]($by + 7.0 * $k * $dx)),
                [System.Drawing.PointF]::new([single]($bx + 7.0 * $k * $dy), [single]($by - 7.0 * $k * $dx)))
            $G.FillPolygon($res.PlanBrush, $tri)
            $G.DrawPolygon($res.Edge, $tri)
        }
        # Line numbers above and to the right of each start, on top of every line.
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $a = & $toPt $lines[$i].X[0] $lines[$i].Y[0]
            $label = [string]($i + 1)
            $tw = [math]::Max(15.0, $label.Length * 6.6 + 8.0) * $k
            $th = 15.0 * $k
            $tx = $a.X + 12.0 * $k - $tw / 2.0
            $ty = $a.Y - 12.0 * $k - $th / 2.0
            $path = New-Object System.Drawing.Drawing2D.GraphicsPath
            try {
                $rr = 7.0 * $k
                $path.AddArc([single]$tx, [single]$ty, [single]$rr, [single]$rr, 180, 90)
                $path.AddArc([single]($tx + $tw - $rr), [single]$ty, [single]$rr, [single]$rr, 270, 90)
                $path.AddArc([single]($tx + $tw - $rr), [single]($ty + $th - $rr), [single]$rr, [single]$rr, 0, 90)
                $path.AddArc([single]$tx, [single]($ty + $th - $rr), [single]$rr, [single]$rr, 90, 90)
                $path.CloseFigure()
                $G.FillPath($res.PlanBrush, $path)
            } finally { $path.Dispose() }
            $G.DrawString($label, $script:Fonts.PlanTag, [System.Drawing.Brushes]::White, [System.Drawing.RectangleF]::new([single]$tx, [single]$ty, [single]$tw, [single]$th), $fmt)
        }
        # Actions. The stem keeps the true point visible when markers fan out.
        $acts = @($p.Actions)
        if ($acts.Count -gt 0) {
            $offs = Get-PlanMarkerOffsets $acts ($k / $Sc)
            for ($i = 0; $i -lt $acts.Count; $i++) {
                $act = $acts[$i]
                $t = Get-PlanActionType ([string]$act.Type)
                $glyph = '?'
                if ($null -ne $t) { $glyph = $t.Glyph }
                $at = & $toPt ([double]$act.AtX) ([double]$act.AtY)
                $mx = $at.X + $offs[$i].Dx * $k
                $my = $at.Y + $offs[$i].Dy * $k
                $G.DrawLine($res.Stem, $at.X, $at.Y, [single]$mx, [single]($my - 8.0 * $k))
                & $disc $res.ActBrush $null $at.X $at.Y (2.5 * $k)
                $ring = $res.Edge
                if ($i -eq $p.Hot) { $ring = $res.HotPen }
                & $disc $res.ActBrush $ring $mx $my (8.5 * $k)
                $G.DrawString($glyph, $script:Fonts.Glyph, [System.Drawing.Brushes]::White, [System.Drawing.RectangleF]::new([single]($mx - 9.0 * $k), [single]($my - 9.0 * $k), [single](18.0 * $k), [single](18.0 * $k)), $fmt)
            }
        }
        if ($null -ne $p.Pick) {
            $pk = & $toPt ([double]$p.Pick.AtX) ([double]$p.Pick.AtY)
            & $disc $res.PickFill $res.PickPen $pk.X $pk.Y (8.0 * $k)
            & $disc $res.ActBrush $null $pk.X $pk.Y (3.5 * $k)
        }
        $st = $p.Stroke
        if ($null -ne $st) {
            if ($st.P.Count -ge 2) { $G.DrawLines($res.Draft, $st.P.ToArray()) }
            elseif ($st.P.Count -eq 1) { & $disc $res.PlanBrush $res.Edge $st.P[0].X $st.P[0].Y (4.5 * $k) }
        }
    } finally {
        foreach ($o in @($res.Values)) { try { $o.Dispose() } catch { } }
        $fmt.Dispose()
    }
}

# ---------------------------------------------------------------------------
# Screen updates (UI thread only)
# ---------------------------------------------------------------------------
$script:Busy = $false
$script:BusyKind = ''
$script:BusyStarted = Get-Date
$script:BusyMessage = ''
$script:LastElapsed = -1
$script:LsusbRunning = $false
# InstalledTag is the build picked in the drop-down (the one the window shows and uploads).
# StoredTags are the tags in the drop-down, newest first.
$script:InstalledTag = ''
$script:StoredTags = @()
$script:BuildPickerShown = $false
$script:BuildFilling = $false
$script:LatestTag = ''
$script:ProsExe = $null
$script:Jobs = New-Object System.Collections.ArrayList
$script:Pool = $null
# Shared with background threads: Log = lines for the Details box,
# Procs = every pros.exe that is running right now (process id -> Process).
$script:Sync = [hashtable]::Synchronized(@{
    Log   = (New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]')
    Procs = [hashtable]::Synchronized(@{})
    RecordStop = $false
    RecordNote = ''
    Rec = $null
})

# Runs a handler and turns any error into a status message instead of a crash.
function Invoke-Safe {
    param([scriptblock]$Action)
    try {
        & $Action
    } catch {
        try {
            Set-Status ('Something went wrong: ' + $_.Exception.Message) 'error'
            Add-LogText ('Error: ' + ($_ | Out-String))
        } catch { }
    }
}

function Set-Status {
    # -Tick: only the seconds in the line change, so on a window that scrolls nothing has to be placed again.
    param([string]$Text, [string]$Kind = 'info', [switch]$Tick)
    # While the build in use can't go on the picked robot, Upload is off, so the reason stays on screen. An
    # error is still shown in front of it; anything else would only hide why nothing can be uploaded.
    if ($script:StopText -and (-not $script:Busy) -and (-not $script:Recording)) {
        if (($Kind -eq 'error') -and $Text -and ($Text -cne $script:StopText)) { $Text = $Text.TrimEnd() + ' ' + $script:StopText } else { $Text = $script:StopText }
        $Kind = 'error'
    }
    $c = $script:Colors
    $color = $c.Text
    if ($Kind -eq 'success') { $color = $c.Good }
    if ($Kind -eq 'error') { $color = $c.Bad }
    if ($Kind -eq 'working') { $color = $c.Muted }
    $script:StatusKind = $Kind
    $script:Ui.Status.ForeColor = $color
    $label = $script:Ui.Status
    $changed = ($label.Text -ne $Text)
    $had = [bool]$label.Text
    if ($changed) { $label.Text = $Text }
    Update-StatusLook
    if ($changed -and $Tick -and $had -and $script:Ui.Form.AutoScroll) {
        if ($label.GetPreferredSize((New-Object System.Drawing.Size($label.Width, 0))).Height -eq $label.Height) { return }
    }
    if ($changed) { Update-Layout }
}

function Add-LogText {
    param([string]$Text)
    $log = $script:Ui.Log
    if ($log.TextLength -gt 200000) { $log.Text = $log.Text.Substring($log.TextLength - 100000) }
    $clean = $Text -replace "`r?`n", "`r`n"
    if (-not $clean.EndsWith("`r`n")) { $clean += "`r`n" }
    $log.AppendText($clean)
}

function Set-DetailsVisible {
    param([bool]$Show)
    $script:DetailsShown = $Show
    if ($Show) { $script:Ui.DetailsLink.Text = 'Hide details' } else { $script:Ui.DetailsLink.Text = 'Show details' }
    Update-Layout
    # Where the window scrolls, what was just opened is at its foot: show that.
    if ($Show -and $script:Ui.Form.AutoScroll) { $script:Ui.Form.AutoScrollPosition = New-Object System.Drawing.Point(0, $script:UploadLayoutSize.Height) }
}

# The line under the Record button. Tester results keep their wording; an autopath
# recording shows its row count, then whether it arrived whole.
function Get-RecordStatusText {
    param($Rec)
    if ($null -eq $Rec) { return 'Recorded 0 values from 0 tests' }
    if (($Rec.Begun -gt 0) -or $Rec.Orphan) {
        if ($Rec.Open) {
            $openText = 'Recording: ' + $Rec.Seen + ' of ' + $Rec.Expected + ' rows'
            if ($Rec.SensorRows -gt 0) { $openText += ' + ' + $Rec.SensorRows + ' sensor rows' }
            if ($Rec.DriverRows -gt 0) { $openText += ' + ' + $Rec.DriverRows + ' driver rows' }
            return $openText
        }
        if ($Rec.Last -eq 'full') { return 'Got the full recording. Click Send Results.' }
        if ($Rec.Last -eq 'cut') { return 'That recording was cut off. Press X on the controller again.' }
    }
    return ('Recorded ' + $Rec.Values + ' values from ' + $Rec.Tests.Count + ' tests')
}

function Update-RecordingStatus {
    if ($script:ResultsPath) {
        $rec = $script:Sync.Rec
        # A whole autopath recording has arrived: stop by ourselves, so Send can be clicked.
        if ($script:Recording -and ($null -ne $rec) -and ($rec.Last -eq 'full') -and (-not $rec.Open) -and (-not $script:Sync.RecordStop)) { Stop-Recording }
        $newText = Get-RecordStatusText $script:Sync.Rec
        $textChanged = $script:Ui.ResultsStatus.Text -ne $newText
        $script:Ui.ResultsStatus.Text = $newText
        $script:Ui.OpenFolderLink.Visible = $true
        if ($textChanged) { Update-Layout }
        # Over a controller the terminal may need a few tries while the radio switches channel.
        $note = [string]$script:Sync.RecordNote
        if (($note -ne $script:LastRecordNote) -and $script:Recording) {
            $script:LastRecordNote = $note
            if ($note) { Set-Status $note 'working' } else { Set-Status 'Recording. On the controller, press X to send.' 'working' }
        }
    }
}

# Fills the slot list for the picked build: a mode the build lacks reads "Not in this build". Also sets
# the idle line under it. Safe to call before the window exists.
function Update-SlotList {
    $ui = $script:Ui
    if ($null -eq $ui.SlotRows) { return }
    $c = $script:Colors
    $haveCode = Test-HaveCode
    $rows = @(Get-BuildSlots)
    for ($i = 0; $i -lt [math]::Min($ui.SlotRows.Count, $rows.Count); $i++) {
        $r = $ui.SlotRows[$i]
        $m = $rows[$i].Mode
        # A robot with no build yet still shows what will go where.
        $present = [bool]$rows[$i].Present -or ((-not $haveCode) -and ($script:Robot -cne 'Meteor'))
        $r.Slot.Text = 'Slot ' + $m.Slot
        $r.Mode.Text = $m.Label
        if ($present) {
            $r.Name.Text = $m.Name
            $r.Mode.ForeColor = $c.Text
            $r.Name.ForeColor = $c.Text
        } else {
            $r.Name.Text = 'Not in this build'
            $r.Mode.ForeColor = $c.Muted
            $r.Name.ForeColor = $c.Muted
        }
    }
    $showHint = $haveCode -and (-not $script:StopText) -and (-not ($script:Busy -and ($script:BusyKind -eq 'upload')))
    $changed = ($showHint -ne $script:SlotHintShown)
    if ($showHint) {
        $text = Get-IdleUploadText (Get-BuildDisplayName $script:InstalledTag) $rows
        if ($ui.SlotHint.Text -cne $text) { $ui.SlotHint.Text = $text; $changed = $true }
    }
    $script:SlotHintShown = $showHint
    if ($changed) { Update-Layout }
}

# Closing time: kill every pros.exe we started, stop background jobs, and close
# the runspace pool. Each wait is capped so closing never hangs.
function Stop-Background {
    $procs = $script:Sync.Procs
    $ids = @()
    [System.Threading.Monitor]::Enter($procs.SyncRoot)
    try { $ids = @($procs.Keys) } finally { [System.Threading.Monitor]::Exit($procs.SyncRoot) }
    foreach ($id in $ids) {
        $p = $procs[$id]
        if ($null -eq $p) { continue }
        try { if (-not $p.HasExited) { $p.Kill() } } catch { }
        try { [void]$p.WaitForExit(3000) } catch { }
        try { $p.Dispose() } catch { }
        $procs.Remove($id)
    }
    foreach ($job in @($script:Jobs)) {
        try {
            $h = $job.PS.BeginStop($null, $null)
            [void]$h.AsyncWaitHandle.WaitOne(2000)
        } catch { }
        try { $job.PS.Dispose() } catch { }
    }
    $script:Jobs.Clear()
    if ($null -ne $script:Pool) {
        try {
            $h = $script:Pool.BeginClose($null, $null)
            [void]$h.AsyncWaitHandle.WaitOne(3000)
        } catch { }
        try { $script:Pool.Dispose() } catch { }
        $script:Pool = $null
    }
}

function Set-Busy {
    param([bool]$On, [string]$Kind = '', [string]$Message = '')
    $ui = $script:Ui
    $script:Busy = $On
    $script:BusyKind = $Kind
    $script:BusyMessage = $Message
    $script:BusyStarted = Get-Date
    $script:LastElapsed = -1
    foreach ($ctl in @($ui.GetButton, $ui.UploadButton, $ui.TesterButton, $ui.RecordButton, $ui.SendButton, $ui.BuildBox, $ui.KeepLink, $ui.RenameLink, $ui.UnkeepLink)) { $ctl.Enabled = -not $On }
    if ($script:Recording) { $ui.RecordButton.Enabled = $true }
    Update-UploadButton
    Update-RobotButtons
    if (-not $On) {
        $ui.TesterButton.Enabled = Test-TesterReady
        $ui.SendButton.Enabled = (-not $script:Recording) -and (Test-HaveResults)
    }
    if ($On -and ($Kind -eq 'upload')) { $ui.UploadButton.Text = 'Uploading...' } else { $ui.UploadButton.Text = 'Upload to robot' }
    if ($On -and (@('download', 'check') -contains $Kind)) { $ui.GetButton.Text = 'Downloading...' } else { $ui.GetButton.Text = 'Get latest code' }
    Update-SlotList
    if ($On) { Set-Status $Message 'working' }
}

function Set-Connection {
    param([string]$State)
    $c = $script:Colors
    $ui = $script:Ui
    $color = $c.Idle
    $text = 'No brain found'
    if ($State -eq 'brain') { $color = $c.Good; $text = 'Brain connected' }
    elseif ($State -eq 'controller') { $color = $c.Warn; $text = 'Controller connected (uploads go over radio, slower)' }
    elseif ($State -eq 'both') { $color = $c.Warn; $text = 'A brain and a controller are both plugged in' }
    elseif ($State -eq 'multiple') { $color = $c.Warn; $text = 'More than one VEX device plugged in' }
    elseif ($State -eq 'unknown') { $text = 'Connection status unavailable' }
    $script:ConnState = $State
    $ui.Dot.Tag = $color
    $ui.Dot.Invalidate()
    $ui.ConnLabel.Text = $text
    if ($State -eq 'brain') { $ui.ConnLabel.ForeColor = $c.Text } else { $ui.ConnLabel.ForeColor = $c.Muted }
}

# Shows what is downloaded, from version.json.
function Update-BuildInfo {
    $ui = $script:Ui
    $script:StopText = ''
    if (Test-HaveCode) { $script:StopText = Get-VersionStopText -Path $script:VersionFile -Robot $script:Robot }
    Update-UploadButton
    $ui.TesterButton.Enabled = (Test-TesterReady) -and (-not $script:Busy)
    $ui.SendButton.Enabled = (-not $script:Recording) -and $script:SendPath -and (Test-Path $script:SendPath)
    $b = Get-InstalledBuild
    if (($null -eq $b) -or (-not (Test-HaveCode))) {
        $script:InstalledTag = ''
        if ($script:NoBuilds) {
            $ui.BuildTitle.Text = 'No ' + $script:Robot + ' build yet'
            $ui.BuildMeta.Text = ''
        } else {
            $ui.BuildTitle.Text = 'No robot code downloaded yet'
            $ui.BuildMeta.Text = 'Click Get latest code to download it.'
        }
    } else {
        $script:InstalledTag = [string]$b.tag
        # Named in sent results, which are Meteor's.
        if (Test-RobotTests) { $script:TesterBuildTag = if (Test-HaveTester) { $script:InstalledTag } else { '' } }
        $parts = Split-ReleaseNotes ([string]$b.notes)
        $tag = [string]$b.tag
        $isCiBuildTag = ((Get-BuildNumber $tag) -ge 0)
        $title = ''
        if ($isCiBuildTag) { $title = Get-BuildDisplayName $tag }
        if (-not $title) { $title = $parts.Subject }
        if (-not $title) { $title = [string]$b.name }
        if (-not $title) { $title = 'Build ' + $tag }
        $ui.BuildTitle.Text = $title
        $sha = [string]$parts.Sha
        if (-not $sha -and ($tag -match '^(?:(?:chronos|fireball)-)?build-\d+-([0-9a-fA-F]+)$')) {
            $sha = $Matches[1]
            if ($sha.Length -gt 7) { $sha = $sha.Substring(0, 7) }
        }
        $meta = ''
        if ($sha) { $meta = 'Commit ' + $sha }
        if (-not $isCiBuildTag) {
            if ($meta) { $meta += "`n" }
            $meta += 'Build ' + $tag
        }
        # built_at comes from release.json. Older version.json files have published_at.
        $stamp = [string]$b.built_at
        if (-not $stamp) { $stamp = [string]$b.published_at }
        $when = Format-BuildDate $stamp
        if ($when) { $meta += "`n" + 'Built ' + $when }
        $ui.BuildMeta.Text = $meta
    }
    # The Route Map keeps to Meteor's own pick when the build shown here is not that.
    $script:MapTag = $null
    if ((-not (Test-RobotTests)) -or ($script:SelectedTag -and ((Get-FolderRobot $script:ProjectDir) -cne 'Meteor'))) { $script:MapTag = Get-RobotPick 'Meteor' }
    Update-BuildPicker
    Update-SlotList
    Update-Notice
}

function Update-Notice {
    $messages = New-Object System.Collections.Generic.List[string]
    if ($script:UploaderUpdateReady) { [void]$messages.Add('A newer uploader is ready. Click Get latest code to update.') }
    # A newer build that is already on this computer needs no nudge, even if an older one is picked.
    if ($script:LatestTag -and ($script:StoredTags -notcontains $script:LatestTag) -and $script:InstalledTag) { [void]$messages.Add('Newer code is available (' + $script:LatestTag + '). Click Get latest code to download it.') }
    $show = $messages.Count -gt 0
    if ($show) { $script:Ui.Notice.Text = ($messages -join "`n") }
    $script:NoticeShown = $show
    Update-Layout
}

# Fills the build drop-down (Get-PickerEntries) with the picked build showing. It shows once a build
# is picked, because even one build has things to do there: keep it, or open an older one.
# The caller lays out.
function Update-BuildPicker {
    $ui = $script:Ui
    $stored = @(Get-StoredBuilds $InstallDir)
    $script:StoredTags = @($stored | ForEach-Object { [string]$_.Tag })
    $script:PickerEntries = @(Get-PickerEntries -Latest ([string]$script:LatestTag) -FullBuilds $script:FullBuilds -FullKnown $script:FullKnown -Kept $script:Kept -Stored $stored -FullCount $script:FullBuildsToShow -Robot $script:Robot -Facts (Get-BuildFacts -Stored $stored -Published $script:Published) -Picked $script:SelectedTag)
    # "Build 925" fits the usual column. "RED Chronos (Build 874)" needs a wider one.
    $script:PickerTitleW = Px 76
    foreach ($en in $script:PickerEntries) {
        if ($en.Kind -ne 'build') { continue }
        $script:PickerTitleW = [math]::Max($script:PickerTitleW, [math]::Min((Px 190), ([System.Windows.Forms.TextRenderer]::MeasureText([string]$en.Title, $script:Fonts.BaseStrong).Width + (Px 8))))
    }
    $at = Get-PickerIndex $script:SelectedTag
    # A picked build that is not on this computer (its folder was removed by hand) is not shown as in use.
    if (($at -ge 0) -and (-not $script:PickerEntries[$at].Stored)) { $at = -1 }
    $script:BuildFilling = $true
    try {
        $ui.BuildBox.BeginUpdate()
        $ui.BuildBox.Items.Clear()
        # The rows must be in PickerEntries before they are added: adding one asks for its height.
        foreach ($en in $script:PickerEntries) { [void]$ui.BuildBox.Items.Add([string]$en.Text) }
        $listH = 0
        for ($i = 0; $i -lt $script:PickerEntries.Count; $i++) { $listH += Get-PickerRowHeight $i }
        $ui.BuildBox.DropDownHeight = [math]::Max((Px 40), [math]::Min(($listH + 2), (Px 520)))
        if ($at -ge 0) { $ui.BuildBox.SelectedIndex = $at }
        $ui.BuildBox.EndUpdate()
    } finally { $script:BuildFilling = $false }
    $tip = ''
    if (($at -ge 0) -and $script:PickerEntries[$at].Label) { $tip = [string]$script:PickerEntries[$at].Title + (' ' + [char]0x00B7 + ' ') + [string]$script:PickerEntries[$at].Label }
    $ui.BuildTip.SetToolTip($ui.BuildBox, $tip)
    $script:BuildPickerShown = ($at -ge 0)
    $script:KeepLinksShown = ($at -ge 0)
}

# The drop-down row of a build, or -1.
function Get-PickerIndex {
    param([string]$Tag)
    if (-not $Tag) { return -1 }
    for ($i = 0; $i -lt $script:PickerEntries.Count; $i++) {
        $en = $script:PickerEntries[$i]
        if (($en.Kind -eq 'build') -and ([string]$en.Tag -ceq $Tag)) { return $i }
    }
    return -1
}

# Shows the picked build again after a row that does not switch at once (Older build..., a build to download).
function Reset-PickerSelection {
    $script:BuildFilling = $true
    try { $script:Ui.BuildBox.SelectedIndex = Get-PickerIndex $script:SelectedTag } finally { $script:BuildFilling = $false }
}

# Row heights in the open list: a group's first row also holds the group name, and Older build... sits
# below a dividing line.
function Get-PickerRowHeight {
    param([int]$Index)
    $en = $script:PickerEntries[$Index]
    $h = Px 26
    if ($en.Header) { if ($Index -gt 0) { $h += Px 30 } else { $h += Px 22 } }
    elseif ($en.Kind -eq 'older') { $h += Px 9 }
    return $h
}

function Measure-BuildPickerItem {
    param($E)
    if (($E.Index -lt 0) -or ($E.Index -ge $script:PickerEntries.Count)) { return }
    $E.ItemHeight = Get-PickerRowHeight $E.Index
}

# Paints one row of the build drop-down, or its closed box. A row has columns: the build number, its
# build time (or "Not downloaded"), then the label (newest, a full build's note, a kept name), cut with
# "..." when it does not fit. The closed box is narrower and the build time is in the details under it,
# so it shows the number and the label (or the time when there is no label). TextRenderer draws the
# same way the window's labels do; it is given the row's background so its smoothing matches.
function Show-BuildPickerItem {
    param($Box, $E)
    $c = $script:Colors
    $f = $script:Fonts
    $g = $E.Graphics
    $i = $E.Index
    $b = $E.Bounds
    $back = New-Object System.Drawing.SolidBrush($c.PickBack)
    try { $g.FillRectangle($back, $b) } finally { $back.Dispose() }
    if (($i -lt 0) -or ($i -ge $script:PickerEntries.Count)) { return }
    $en = $script:PickerEntries[$i]
    $isEdit = (($E.State -band [System.Windows.Forms.DrawItemState]::ComboBoxEdit) -ne 0)
    $flags = [System.Windows.Forms.TextFormatFlags]'Left, VerticalCenter, SingleLine, NoPrefix, EndEllipsis'
    $row = $b
    $pad = Px 10
    $rowBack = $c.PickBack
    if ($isEdit) {
        $pad = Px 4
        if ($script:LookOn) { $pad = Px 10 }
    } else {
        $sideIn = Px 10
        if ($en.Header) {
            $hh = $b.Height - (Px 26)
            if ($i -gt 0) {
                $pen = New-Object System.Drawing.Pen($c.Line)
                try { $g.DrawLine($pen, ($b.Left + $sideIn), ($b.Top + (Px 6)), ($b.Right - $sideIn), ($b.Top + (Px 6))) } finally { $pen.Dispose() }
            }
            $hr = New-Object System.Drawing.Rectangle(($b.Left + $sideIn), ($b.Top + $hh - (Px 18)), ($b.Width - 2 * $sideIn), (Px 16))
            [System.Windows.Forms.TextRenderer]::DrawText($g, [string]$en.Header, $f.Section, $hr, $c.Muted, $c.PickBack, ([System.Windows.Forms.TextFormatFlags]'Left, Bottom, SingleLine, NoPrefix'))
            $row = New-Object System.Drawing.Rectangle($b.Left, ($b.Top + $hh), $b.Width, ($b.Height - $hh))
        } elseif ($en.Kind -eq 'older') {
            $pen = New-Object System.Drawing.Pen($c.Line)
            try { $g.DrawLine($pen, ($b.Left + $sideIn), ($b.Top + (Px 4)), ($b.Right - $sideIn), ($b.Top + (Px 4))) } finally { $pen.Dispose() }
            $row = New-Object System.Drawing.Rectangle($b.Left, ($b.Top + (Px 9)), $b.Width, ($b.Height - (Px 9)))
        }
        if (($E.State -band [System.Windows.Forms.DrawItemState]::Selected) -ne 0) {
            $rowBack = $c.PickHot
            $hot = New-Object System.Drawing.SolidBrush($rowBack)
            try { $g.FillRectangle($hot, $row) } finally { $hot.Dispose() }
        }
    }
    $enabled = $Box.Enabled
    $textColor = if ($enabled) { $c.Text } else { $c.Muted }
    $mutedColor = if ($enabled) { $c.Muted } else { $c.Idle }
    # Keyboard focus on the closed box shows as the usual dotted outline.
    if ($isEdit -and (($E.State -band [System.Windows.Forms.DrawItemState]::Focus) -ne 0) -and (($E.State -band [System.Windows.Forms.DrawItemState]::NoFocusRect) -eq 0)) {
        [System.Windows.Forms.ControlPaint]::DrawFocusRectangle($g, $b)
    }
    if ($en.Kind -eq 'older') {
        $oc = if ($enabled) { $c.Accent } else { $c.Muted }
        $r = New-Object System.Drawing.Rectangle(($row.Left + $pad), $row.Top, ($row.Width - 2 * $pad), $row.Height)
        [System.Windows.Forms.TextRenderer]::DrawText($g, [string]$en.Title, $f.Base, $r, $oc, $rowBack, $flags)
        return
    }
    $x = $row.Left + $pad
    $right = $row.Right - $pad
    $titleW = $script:PickerTitleW
    $r = New-Object System.Drawing.Rectangle($x, $row.Top, [math]::Min($titleW, [math]::Max(0, $right - $x)), $row.Height)
    [System.Windows.Forms.TextRenderer]::DrawText($g, [string]$en.Title, $f.BaseStrong, $r, $textColor, $rowBack, $flags)
    $x += $titleW
    $columns = @(@{ Text = [string]$en.When; Width = (Px 112); Color = $mutedColor }, @{ Text = [string]$en.Label; Width = 0; Color = $textColor })
    if ($isEdit) {
        if ($en.Label) { $columns = @(@{ Text = [string]$en.Label; Width = 0; Color = $textColor }) } else { $columns = @(@{ Text = [string]$en.When; Width = 0; Color = $mutedColor }) }
    }
    foreach ($col in $columns) {
        if ($x -ge $right) { break }
        $w = $right - $x
        if ($col.Width -gt 0) { $w = [math]::Min($col.Width, $w) }
        if ($col.Text) {
            $r = New-Object System.Drawing.Rectangle($x, $row.Top, $w, $row.Height)
            [System.Windows.Forms.TextRenderer]::DrawText($g, $col.Text, $f.Base, $r, $col.Color, $rowBack, $flags)
        }
        $x += $w
    }
}

# The drop-down changed. A stored build is used right away; Older build... opens the list of every
# build; a listed build that is not here yet is downloaded and then used.
function Select-Build {
    if ($script:BuildFilling) { return }
    $i = $script:Ui.BuildBox.SelectedIndex
    if (($i -lt 0) -or ($i -ge $script:PickerEntries.Count)) { return }
    if ($script:Busy) { Reset-PickerSelection; return }
    $en = $script:PickerEntries[$i]
    if ($en.Kind -eq 'older') { Reset-PickerSelection; Start-OlderBuildList; return }
    $tag = [string]$en.Tag
    if ($tag -ceq $script:SelectedTag) { return }
    if (-not $en.Stored) { Reset-PickerSelection; Start-OneBuildDownload $tag; return }
    Use-Build $tag
}

# Points the title, the upload, the tester, and the Route Map at one stored build, and says so.
function Use-Build {
    param([string]$Tag)
    $mapWas = Get-MapTag
    Set-SelectedBuild $Tag -Save
    Update-BuildInfo
    # Another robot's build changes nothing on the Route Map.
    if (($null -eq $script:MapTag) -or ((Get-MapTag) -cne $mapWas)) { Switch-CloudBuild }
    $label = Get-BuildDisplayName $Tag
    if (Test-HaveCode) {
        Set-Status ('Using ' + $label + '. Ready to upload.') 'info'
    } else {
        Set-Status ($label + ' is missing robot code files. Click Get latest code.') 'error'
    }
}

# Saves a new kept list; the window uses it only once it is on disk. $true when saved.
# While kept.json is damaged, which builds it kept is not known. The new file would read as good, and the
# next Get latest code would remove every build it does not list, so it also keeps every build on this
# computer under its plain name ("Build 308"). The damaged file stays as kept.json.bak.
function Save-KeptList {
    param([hashtable]$Kept)
    $wasDamaged = [bool]$script:KeptDamaged
    if ($wasDamaged) {
        $Kept = $Kept.Clone()
        foreach ($b in @(Get-StoredBuilds $InstallDir)) {
            $t = [string]$b.Tag
            if ($Kept.ContainsKey($t)) { continue }
            $n = Get-BuildNumberOnly $t
            if ($n.Length -gt 40) { $n = $n.Substring(0, 40) }
            $Kept[$t] = $n
        }
    }
    try {
        Write-KeptBuilds -Path (Get-KeptPath) -Kept $Kept
    } catch {
        Set-Status ('Could not save the kept builds. ' + $_.Exception.Message) 'error'
        return $false
    }
    $script:Kept = $Kept
    $script:KeptDamaged = $false
    if ($wasDamaged) { Add-LogText ($script:KeptRescuedText + ' The damaged file was saved as kept.json.bak.') }
    return $true
}

# Keeps a build under a name, or gives a kept build a new name.
function Set-KeptName {
    param([string]$Tag, [string]$Name)
    if (-not $Tag) { return }
    $problem = Get-KeptNameError $Name
    if ($problem) { Set-Status $problem 'error'; return }
    # Start from the file, not this window's copy: another window may have kept or let go of builds since.
    Initialize-KeptBuilds
    $wasKept = $script:Kept.ContainsKey($Tag)
    $wasDamaged = [bool]$script:KeptDamaged
    $new = $script:Kept.Clone()
    $new[$Tag] = $Name.Trim()
    if (-not (Save-KeptList $new)) { return }
    Update-BuildInfo
    if ($wasDamaged) { Set-Status ('Kept ' + (Get-BuildDisplayName $Tag) + '. ' + $script:KeptRescuedText) 'info' }
    elseif ($wasKept) { Set-Status ('Renamed to ' + (Get-BuildDisplayName $Tag) + '.') 'success' }
    else { Set-Status ('Kept ' + (Get-BuildDisplayName $Tag) + '. Get latest code will not remove it.') 'success' }
}

function Remove-KeptBuild {
    param([string]$Tag)
    if ($script:Busy -or (-not $Tag) -or (-not $script:Kept.ContainsKey($Tag))) { return }
    $name = Get-BuildDisplayName $Tag
    # Start from the file, not this window's copy: another window may have kept or let go of builds since.
    # If the file is damaged now, saving would keep every build (Save-KeptList), so change nothing.
    Initialize-KeptBuilds
    if ($script:KeptDamaged) { Update-BuildInfo; Set-Status $script:KeptNote 'error'; return }
    $new = $script:Kept.Clone()
    $new.Remove($Tag)
    if (-not (Save-KeptList $new)) { return }
    Update-BuildInfo
    Set-Status ($name + ' is no longer kept. Get latest code removes it once it is not picked, unless it is the newest or a full build.') 'info'
}

function Invoke-KeepBuild {
    $tag = [string]$script:SelectedTag
    if ($script:Busy -or (-not $tag)) { return }
    $default = Get-BuildNumberOnly $tag
    if ($default.Length -gt 40) { $default = $default.Substring(0, 40) }
    $name = Show-NameDialog -Title 'Keep this build' -Prompt ('Keep ' + (Get-BuildNumberText $tag) + ' on this computer under a name you choose. Get latest code will not remove it.') -Default $default -Action 'Keep'
    if ($null -ne $name) { Set-KeptName $tag $name }
}

function Invoke-RenameBuild {
    $tag = [string]$script:SelectedTag
    if ($script:Busy -or (-not $script:Kept.ContainsKey($tag))) { return }
    $name = Show-NameDialog -Title 'Rename build' -Prompt ('A new name for ' + (Get-BuildNumberText $tag) + '. The build number stays beside it.') -Default ([string]$script:Kept[$tag]) -Action 'Rename'
    if ($null -ne $name) { Set-KeptName $tag $name }
}

# A small dialog in the window's style.
function New-AppDialog {
    param([string]$Title, [int]$Width, [int]$Height)
    $c = $script:Colors
    $d = New-Object System.Windows.Forms.Form
    $d.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
    $d.Text = $Title
    $d.Font = $script:Fonts.Base
    $d.BackColor = $c.Back
    $d.ForeColor = $c.Text
    $d.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $d.MaximizeBox = $false
    $d.MinimizeBox = $false
    $d.ShowInTaskbar = $false
    $d.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterParent
    $d.ClientSize = New-Object System.Drawing.Size($Width, $Height)
    try { if ($null -ne $script:Ui.Form) { $d.Icon = $script:Ui.Form.Icon } } catch { }
    $d.Add_HandleCreated({ param($s, $e) if ($script:LookOn) { Set-DarkFrame $s $true } })
    return $d
}

# The window's primary button look, for a dialog button.
function Set-PrimaryLook {
    param($Button)
    $c = $script:Colors
    $Button.Tag = 'primary'
    $Button.Font = $script:Fonts.BaseStrong
    $Button.ForeColor = $c.OnAccent
    $Button.FlatAppearance.BorderSize = 0
    $Button.FlatAppearance.MouseOverBackColor = $c.AccentHover
    $Button.FlatAppearance.MouseDownBackColor = $c.AccentDown
    Update-ButtonLook $Button
}

# Asks for a kept build's name. Built here and shown by Show-NameDialog, so -SelfTest can build it
# without a person. Its controls live in $script:Dlg so the event handlers can reach them.
function New-NameDialog {
    param([string]$Title, [string]$Prompt, [string]$Default, [string]$Action)
    $c = $script:Colors
    $f = $script:Fonts
    $W = Px 380
    $M = Px 20
    $inner = $W - 2 * $M
    $dl = @{}
    $script:Dlg = $dl
    $form = New-AppDialog $Title $W 10
    $dl.Form = $form
    $y = Px 18
    $dl.Prompt = New-Label $Prompt 0 0 10 10 $f.Base $c.Text
    $dl.Prompt.AutoEllipsis = $false
    Set-WrappedLabel $dl.Prompt $M $y $inner
    $y += $dl.Prompt.Height + (Px 14)
    $dl.NameLabel = New-Label 'Name' $M $y $inner (Px 18) $f.Base $c.Muted
    $y += Px 22
    $dl.Box = New-Object System.Windows.Forms.TextBox
    $dl.Box.BorderStyle = [System.Windows.Forms.BorderStyle]::FixedSingle
    $dl.Box.MaxLength = 40
    if ($script:LookOn) { Set-FieldLook $dl.Box }
    $dl.Box.Text = $Default
    $dl.Box.SetBounds($M, $y, $inner, $dl.Box.PreferredHeight)
    $y += $dl.Box.Height + (Px 4)
    $dl.Error = New-Label '' $M $y $inner (Px 18) $f.Small $c.Bad
    $dl.Hint = New-Label 'Up to 40 characters.' $M $y $inner (Px 18) $f.Small $c.Muted
    $y += (Px 18) + (Px 16)
    $bw = Px 96
    $dl.Ok = New-FlatButton $Action ($M + $inner - $bw) $y $bw (Px 32) $false
    Set-PrimaryLook $dl.Ok
    $dl.Cancel = New-FlatButton 'Cancel' ($dl.Ok.Left - (Px 8) - $bw) $y $bw (Px 32) $false
    $dl.Cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $y += (Px 32) + (Px 18)
    $form.ClientSize = New-Object System.Drawing.Size($W, $y)
    $form.Controls.AddRange(@($dl.Prompt, $dl.NameLabel, $dl.Box, $dl.Error, $dl.Hint, $dl.Ok, $dl.Cancel))
    $form.AcceptButton = $dl.Ok
    $form.CancelButton = $dl.Cancel
    # A problem shows as soon as there is one, in place of the hint, and the button stays off until the name is good.
    $dl.Check = {
        $problem = Get-KeptNameError $script:Dlg.Box.Text
        $script:Dlg.Error.Text = $problem
        $script:Dlg.Error.Visible = [bool]$problem
        $script:Dlg.Hint.Visible = -not $problem
        $script:Dlg.Ok.Enabled = -not $problem
    }
    & $dl.Check
    $dl.Box.Add_TextChanged({ try { & $script:Dlg.Check } catch { } })
    $dl.Ok.Add_Click({
        if (-not (Get-KeptNameError $script:Dlg.Box.Text)) {
            $script:Dlg.Form.DialogResult = [System.Windows.Forms.DialogResult]::OK
            $script:Dlg.Form.Close()
        }
    })
    $form.Add_Shown({ try { $script:Dlg.Box.SelectAll(); [void]$script:Dlg.Box.Focus() } catch { } })
    return $form
}

# The name typed, trimmed, or $null when the dialog was cancelled.
function Show-NameDialog {
    param([string]$Title, [string]$Prompt, [string]$Default, [string]$Action)
    $form = New-NameDialog -Title $Title -Prompt $Prompt -Default $Default -Action $Action
    try {
        $res = $form.ShowDialog($script:Ui.Form)
        if ($res -eq [System.Windows.Forms.DialogResult]::OK) { return $script:Dlg.Box.Text.Trim() }
        return $null
    } finally { $form.Dispose() }
}

# The list of every published build, to pick one to download. Each row says whether that build is
# kept, a full build, or already on this computer.
function New-OlderBuildDialog {
    param($Builds, [string]$Source, [bool]$Partial = $false)
    $c = $script:Colors
    $f = $script:Fonts
    $W = Px 520
    $M = Px 20
    $inner = $W - 2 * $M
    $dl = @{ Tags = @() }
    $script:Dlg = $dl
    $form = New-AppDialog 'Older build' $W 10
    $dl.Form = $form
    $y = Px 18
    $whose = 'Every published build'
    $buildW = Px 84
    # The other robots' builds have names ("RED Chronos (Build 874)"), which need a wider column.
    if ($script:Robot -cne 'Meteor') { $whose = 'Every published ' + $script:Robot + ' build'; $buildW = Px 168 }
    $help = $whose + ', newest first. The one you pick is downloaded, checked, and used. It stays until the next Get latest code unless you keep it.'
    if ($Partial) { $help += ' Not all of the list could be read, so this list may be incomplete. Try again later for the rest.' }
    $dl.Help = New-Label $help 0 0 10 10 $f.Base $c.Muted
    $dl.Help.AutoEllipsis = $false
    Set-WrappedLabel $dl.Help $M $y $inner
    $y += $dl.Help.Height + (Px 12)
    $listH = Px 300
    $dl.List = New-MapListView @('Build', 'Built', 'Note') @($buildW, (Px 128), ($inner - $buildW - (Px 128) - (Px 22)))
    $dl.List.SetBounds($M, $y, $inner, $listH)
    $notes = @{}
    foreach ($fb in @($script:FullBuilds)) { $notes[[string]$fb.Tag] = [string]$fb.Note }
    $here = @(Get-StoredBuilds $InstallDir | ForEach-Object { [string]$_.Tag })
    $tags = New-Object System.Collections.Generic.List[string]
    foreach ($b in @($Builds)) {
        $t = [string]$b.Tag
        $note = ''
        if ($script:Kept.ContainsKey($t)) { $note = [string]$script:Kept[$t] }
        elseif ($notes.ContainsKey($t)) { $note = $notes[$t] }
        if ($here -contains $t) { if ($note) { $note += ' (on this computer)' } else { $note = 'On this computer' } }
        $it = New-Object System.Windows.Forms.ListViewItem((Get-BuildNumberText $t))
        [void]$it.SubItems.Add((Format-BuildShortDate ([string]$b.BuiltAt)))
        [void]$it.SubItems.Add($note)
        [void]$dl.List.Items.Add($it)
        $tags.Add($t)
    }
    $dl.Tags = @($tags.ToArray())
    $y += $listH + (Px 16)
    $bw = Px 128
    $dl.Ok = New-FlatButton 'Use this build' ($M + $inner - $bw) $y $bw (Px 32) $false
    Set-PrimaryLook $dl.Ok
    $dl.Ok.Enabled = $false
    $dl.Cancel = New-FlatButton 'Cancel' ($dl.Ok.Left - (Px 8) - (Px 96)) $y (Px 96) (Px 32) $false
    $dl.Cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $y += (Px 32) + (Px 18)
    $form.ClientSize = New-Object System.Drawing.Size($W, $y)
    $form.Controls.AddRange(@($dl.Help, $dl.List, $dl.Ok, $dl.Cancel))
    $form.CancelButton = $dl.Cancel
    $dl.List.Add_SelectedIndexChanged({ try { $script:Dlg.Ok.Enabled = ($script:Dlg.List.SelectedIndices.Count -gt 0) } catch { } })
    $done = {
        if ($script:Dlg.List.SelectedIndices.Count -gt 0) {
            $script:Dlg.Form.DialogResult = [System.Windows.Forms.DialogResult]::OK
            $script:Dlg.Form.Close()
        }
    }
    $dl.Ok.Add_Click($done)
    $dl.List.Add_DoubleClick($done)
    return $form
}

# The tag picked, or $null.
function Show-OlderBuildDialog {
    param($Builds, [string]$Source, [bool]$Partial = $false)
    $form = New-OlderBuildDialog -Builds $Builds -Source $Source -Partial $Partial
    try {
        $res = $form.ShowDialog($script:Ui.Form)
        if (($res -eq [System.Windows.Forms.DialogResult]::OK) -and ($script:Dlg.List.SelectedIndices.Count -gt 0)) { return [string]$script:Dlg.Tags[$script:Dlg.List.SelectedIndices[0]] }
        return $null
    } finally { $form.Dispose() }
}

# Older build...: asks the team relay for every build, then offers the list.
function Start-OlderBuildList {
    if ($script:Busy) { return }
    Initialize-Cloud
    Set-Busy $true 'list' 'Getting the list of builds...'
    Start-BgJob $OlderListBody @{ RelayBase = $script:RelayBase; Code = [string]$script:Cloud.Code } {
        param($r)
        Set-Busy $false
        if ($r.Status -eq 'unauthorized') {
            if (Resolve-RelayUnauthorized) { Start-OlderBuildList } else { Set-Status 'The team password was not accepted. Click Older build again after entering it.' 'error' }
            return
        }
        if ($r.Status -ne 'ok') {
            Add-LogText ('Build list: ' + [string]$r.Error)
            if ([string]$r.Error -like 'Too many tries*') { Set-Status ([string]$r.Error) 'error' }
            else { Set-Status 'Could not get the list of builds. Check the internet connection and try again.' 'error' }
            return
        }
        if ($r.Partial) { Add-LogText ('Build list: only ' + @($r.Builds).Count + ' builds could be read (' + [string]$r.ApiError + '), so the list may be incomplete.') }
        Set-Published $r.Builds
        # The list holds every robot's builds; only the picked robot's are offered.
        $mine = @(Select-RobotBuilds -Builds $r.Builds -Robot $script:Robot -Facts (Get-WindowFacts))
        if ($mine.Count -eq 0) { Set-Status (Get-NothingPublishedText $script:Robot) 'info'; return }
        Set-Status '' 'info'
        $tag = Show-OlderBuildDialog -Builds $mine -Source ([string]$r.Source) -Partial ([bool]$r.Partial)
        if (-not $tag) { return }
        if (@(Get-StoredBuilds $InstallDir | ForEach-Object { [string]$_.Tag }) -contains $tag) { Use-Build $tag } else { Start-OneBuildDownload $tag }
    }
}

# The status line for a download that ended after another robot was picked.
function Get-DownloadedForText {
    param([string]$Tag, [string]$Robot)
    return ('Downloaded ' + (Get-BuildDisplayName $Tag) + '. Pick ' + $Robot + ' to upload it.')
}

# Downloads one build, checks it against its own release.json, and uses it.
function Start-OneBuildDownload {
    param([string]$Tag)
    if ($script:Busy -or (-not $Tag)) { return }
    $script:DownloadRobot = $script:Robot
    Set-Busy $true 'download' ('Downloading ' + (Get-BuildDisplayName $Tag) + '...')
    Add-LogText ('[' + (Get-Date).ToString('HH:mm:ss') + '] Downloading ' + $Tag)
    Initialize-Cloud
    Start-BgJob $OneBuildBody @{ RelayBase = $script:RelayBase; Code = [string]$script:Cloud.Code; InstallDir = $InstallDir; AssetNames = $script:AssetNames; Tag = $Tag } {
        param($r)
        Set-Busy $false
        $t = [string]$r.Tag
        if ([string]$r.Status -eq 'unauthorized') {
            if (Resolve-RelayUnauthorized) { Start-OneBuildDownload $t } else { Set-Status 'The team password was not accepted. Try the download again after entering it.' 'error' }
            return
        }
        if (@('downloaded', 'current') -contains [string]$r.Status) {
            if ($script:DownloadRobot -ceq $script:Robot) { Use-Build $t } else {
                # Another robot was picked meanwhile: the build waits as its own robot's pick.
                $mapWas = Get-MapTag
                $own = Get-FolderRobot (Get-BuildFolder -InstallDir $InstallDir -Tag $t)
                Save-RobotPick -Robot $own -Tag $t
                Update-BuildInfo
                if ((Get-MapTag) -cne $mapWas) { Switch-CloudBuild }
                Set-Status (Get-DownloadedForText $t $own) 'info'
            }
        } elseif ($r.Status -eq 'offline') {
            Update-BuildInfo
            Set-Status 'No internet connection, so that build could not be downloaded. The builds you have still work.' 'error'
        } else {
            Update-BuildInfo
            Set-Status ('Could not download ' + (Get-BuildDisplayName $t) + '. ' + [string]$r.Error) 'error'
        }
        if ($r.Error) { Add-LogText ('Download ' + $t + ': ' + [string]$r.Error) }
    }
}

# ---------------------------------------------------------------------------
# Background jobs
# ---------------------------------------------------------------------------

# Starts $Body on a background thread. When it finishes, Update-Jobs (on the
# UI thread) calls $OnDone with the result.
function Start-BgJob {
    param([scriptblock]$Body, [hashtable]$JobArgs, [scriptblock]$OnDone)
    if ($null -eq $script:Pool) {
        $script:Pool = [runspacefactory]::CreateRunspacePool(1, 4)
        $script:Pool.Open()
    }
    # Each job gets the shared functions plus its own body, as plain text, so
    # nothing from the UI thread leaks onto the background thread.
    $code = 'param($Sync, $A)' + "`n" + $SharedCode.ToString() + "`n" + $Body.ToString()
    $ps = [powershell]::Create()
    $ps.RunspacePool = $script:Pool
    [void]$ps.AddScript($code).AddArgument($script:Sync).AddArgument($JobArgs)
    $handle = $ps.BeginInvoke()
    [void]$script:Jobs.Add(@{ PS = $ps; Handle = $handle; OnDone = $OnDone })
}

# Called every 100 ms by JobTimer (UI thread).
function Update-Jobs {
    # 0. A plan stroke whose mouse was taken away (see MouseCaptureChanged) and never released here.
    if ($script:Plan.StrokeLost) {
        $script:Plan.StrokeLost = $false
        if ($null -ne $script:Plan.Stroke) { Stop-PlanStroke }
    }
    # 1. Move new log lines from the background queue into the Details box.
    $line = $null
    $sb = New-Object System.Text.StringBuilder
    while ($script:Sync.Log.TryDequeue([ref]$line)) { [void]$sb.AppendLine($line) }
    if ($sb.Length -gt 0) { Add-LogText $sb.ToString() }
    if ($script:Recording) { Update-RecordingStatus }

    # 2. Show elapsed time while busy so it is clear the app is still working.
    if ($script:Busy) {
        $secs = [int]((Get-Date) - $script:BusyStarted).TotalSeconds
        if ($secs -ne $script:LastElapsed) {
            $script:LastElapsed = $secs
            Set-Status ($script:BusyMessage + ' (' + $secs + ' s)') 'working' -Tick
        }
    }

    # 3. Finish any background job that is done.
    foreach ($job in @($script:Jobs)) {
        if (-not $job.Handle.IsCompleted) { continue }
        [void]$script:Jobs.Remove($job)
        $result = $null
        try {
            $out = $job.PS.EndInvoke($job.Handle)
            if ($out.Count -gt 0) { $result = $out[$out.Count - 1] }
            if (($null -eq $result) -and ($job.PS.Streams.Error.Count -gt 0)) {
                $result = @{ Status = 'error'; Error = [string]$job.PS.Streams.Error[0] }
            }
        } catch {
            $result = @{ Status = 'error'; Error = $_.Exception.Message }
        } finally {
            $job.PS.Dispose()
        }
        if ($null -eq $result) { $result = @{ Status = 'error'; Error = 'The background task returned nothing.' } }
        Invoke-Safe { & $job.OnDone $result }
    }
}

# Checks for a plugged-in brain. Only while idle, one check at a time.
function Start-ConnectionCheck {
    if ($script:Busy -or $script:LsusbRunning -or (-not $script:ProsExe)) { return }
    $script:LsusbRunning = $true
    Start-BgJob $LsusbBody @{ ProsExe = $script:ProsExe; WorkDir = $InstallDir } {
        param($r)
        $script:LsusbRunning = $false
        if ($r.StartError -or $r.TimedOut -or $r.Error) { Set-Connection 'unknown'; return }
        Set-Connection (Get-BrainState ([string]$r.Output))
    }
}

# Quietly asks the team relay whether newer code exists (on launch).
function Start-ReleaseCheck {
    Initialize-Cloud
    Start-BgJob $CheckBody @{ RelayBase = $script:RelayBase; Code = [string]$script:Cloud.Code; FullBuildsCache = (Get-FullBuildsCachePath); InstallDir = $InstallDir; Robot = $script:Robot } {
        param($r)
        if ([string]$r.Status -eq 'unauthorized') {
            if (Resolve-RelayUnauthorized) { Start-ReleaseCheck }
            return
        }
        Set-FullBuilds $r
        # Another robot may have been picked since; that one has its own check.
        if ([string]$r.Robot -ceq $script:Robot) {
            if ($r.Status -eq 'ok') { $script:LatestTag = [string]$r.Release.Tag }
            if ($r.Status -eq 'empty') {
                $script:LatestTag = ''
                $script:NoBuilds = $true
                Update-BuildInfo
                if ((-not $script:InstalledTag) -and (-not $script:Busy)) { Set-Status (Get-NothingPublishedText $script:Robot) 'info' }
                return
            }
        }
        Update-BuildPicker
        Update-Notice
    }
}

# Takes the published builds (Read-PublishedRows) a background job read. $null: the list was not read, so
# the one already known stays.
function Set-Published {
    param($Rows)
    if ($null -eq $Rows) { return }
    $script:Published = @($Rows)
    $script:PublishedNames = @{}
    foreach ($p in $script:Published) { if ($p.Name) { $script:PublishedNames[[string]$p.Tag] = [string]$p.Name } }
}

# Takes the full-builds list a background job read (published or saved copy). With no list at all,
# the one already shown stays.
function Set-FullBuilds {
    param($R)
    if ($null -ne $R) { Set-Published $R.Published }
    if (($null -eq $R) -or (@('ok', 'cache') -notcontains [string]$R.FullStatus)) { return }
    $script:FullBuilds = @($R.FullBuilds)
    $script:FullKnown = $true
}

function Start-UploaderCheck {
    param([bool]$ForClick = $false)
    Initialize-Cloud
    Start-BgJob $UploaderCheckBody @{ RelayBase = $script:RelayBase; Code = [string]$script:Cloud.Code; ForClick = [bool]$ForClick } {
        param($r)
        if ([string]$r.Status -eq 'unauthorized') {
            # The password is asked for again; the check then runs once more (a click's check keeps the window busy meanwhile).
            if (Resolve-RelayUnauthorized) { Start-UploaderCheck -ForClick ([bool]$r.ForClick) }
            elseif ($r.ForClick) { Set-Busy $false; Start-Download -SkipUploaderUpdate }
            return
        }
        if ($r.Status -eq 'ok') {
            Resume-CloudAfterManifest $true
            try { $newer = ([version]$r.Version -gt [version]$script:UploaderVersion) } catch { $newer = $false }
            $script:LatestUploaderVersion = [string]$r.Version
            $script:UploaderUpdateReady = $newer
            Update-Notice
            if ($r.ForClick -and $newer) {
                Set-Busy $true 'update' 'Updating the uploader...'
                Start-BgJob { Save-UploaderUpdate -RelayBase $A.RelayBase -Code $A.Code -ScriptPath $A.ScriptPath -ExpectedVersion $A.Version -ExpectedSha256 $A.Sha256 } @{ RelayBase = $script:RelayBase; Code = [string]$script:Cloud.Code; ScriptPath = $script:UploaderScriptPath; Version = $r.Version; Sha256 = $r.Sha256 } {
                    param($u)
                    if ($u.Status -eq 'updated') {
                        $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
                        $relaunchArgs = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $script:UploaderScriptPath + '" -InstallDir "' + $InstallDir + '" -AfterUpdate'
                        try {
                            Start-Process -FilePath $ps -ArgumentList $relaunchArgs -WorkingDirectory $InstallDir -WindowStyle Hidden
                            [System.Windows.Forms.Application]::Exit()
                        } catch {
                            Set-Busy $false
                            Add-LogText ('Uploader relaunch: ' + $_.Exception.Message)
                            Set-Status 'The uploader updated, but could not relaunch. Continuing with the robot code download.' 'error'
                            Start-Download -SkipUploaderUpdate
                        }
                    } else {
                        Set-Busy $false
                        Add-LogText ('Uploader update: ' + [string]$u.Error)
                        Set-Status 'The uploader update could not be installed. Continuing with the robot code download.' 'error'
                        Start-Download -SkipUploaderUpdate
                    }
                }
            } elseif ($r.ForClick) { Set-Busy $false; Start-Download -SkipUploaderUpdate }
        } elseif ($r.ForClick) { Set-Busy $false; Start-Download -SkipUploaderUpdate }
        if ($r.Status -ne 'ok') { Resume-CloudAfterManifest $false }
    }
}

# $Robot is only given when a download that was asked for before is asked for again.
function Start-Download {
    param([switch]$SkipUploaderUpdate, [string]$Robot = $script:Robot)
    if ($script:Busy) { return }
    $script:DownloadRobot = $Robot
    if (-not $SkipUploaderUpdate) {
        # Busy right away so a second click can't start a second check.
        Set-Busy $true 'check' 'Checking for updates...'
        Start-UploaderCheck -ForClick $true
        return
    }
    Set-Busy $true 'download' 'Downloading the latest robot code...'
    Add-LogText ('[' + (Get-Date).ToString('HH:mm:ss') + '] Checking the team relay for the latest robot code')
    Initialize-Cloud
    # What was on this computer before, so the done handler can tell whether the newest build was the one picked.
    $script:BuildsBeforeDownload = @(Get-RobotTags $Robot)
    $picked = $script:SelectedTag
    if ($Robot -cne $script:Robot) { $picked = Get-RobotPick $Robot }
    $jobArgs = @{
        RelayBase       = $script:RelayBase
        Code            = [string]$script:Cloud.Code
        InstallDir      = $InstallDir
        AssetNames      = $script:AssetNames
        SelectedTag     = $picked
        Robot           = $Robot
        FullBuildsCache = (Get-FullBuildsCachePath)
        KeptTags        = @($script:Kept.Keys | ForEach-Object { [string]$_ })
        KeptDamaged     = [bool]$script:KeptDamaged
        FullCount       = $script:FullBuildsToShow
    }
    Start-BgJob $DownloadBody $jobArgs {
        param($r)
        Set-Busy $false
        if ([string]$r.Status -eq 'unauthorized') {
            if (Resolve-RelayUnauthorized) { Start-Download -SkipUploaderUpdate -Robot $script:DownloadRobot } else { Set-Status 'The team password was not accepted. Click Get latest code after entering it.' 'error' }
            return
        }
        Set-FullBuilds $r
        # The robot this was for, which may no longer be the one picked. Then the build is filed under its own
        # robot and what the window shows stays as it is.
        $robot = $script:DownloadRobot
        $here = ($robot -ceq $script:Robot)
        $mapWas = Get-MapTag
        $latest = ''
        if ($r.Release) { $latest = [string]$r.Release.Tag }
        if ($here) {
            if ($latest) {
                $script:LatestTag = $latest
                $script:NoBuilds = $false
                if (Test-RobotTests) { $script:TesterBuildTag = $latest }
            } elseif ([string]$r.Status -eq 'empty') { $script:LatestTag = ''; $script:NoBuilds = $true }
        }
        # Someone on the newest build moves up to the new newest; a build picked on purpose stays picked.
        $facts = Get-WindowFacts
        $after = @(Get-RobotTags $robot)
        $was = $script:SelectedTag
        if (-not $here) { $was = Read-SelectedTag (Get-RobotPickPath $robot) }
        $pick = Get-TagAfterDownload -Before $script:BuildsBeforeDownload -After $after -Selected $was -Robot $robot -Facts $facts -Latest $latest
        $ready = (@('downloaded', 'current') -contains [string]$r.Status)
        if ($here -and $ready -and ((Get-TagRobot $latest $facts) -cne $robot)) {
            # Listed as this robot's, but its own notes say otherwise. Show it, so the stop can say why, and
            # leave both robots' saved picks alone.
            Set-SelectedBuild $latest
        } elseif ($pick -cne $was) {
            if ($here) { Set-SelectedBuild $pick -Save } elseif ($pick) { Save-RobotPick -Robot $robot -Tag $pick }
        }
        Update-BuildInfo
        Remove-StaleMapCaches
        if ((Get-MapTag) -cne $mapWas) { Switch-CloudBuild }
        switch ([string]$r.Status) {
            { @('downloaded', 'current') -contains $_ } {
                if (-not $here) {
                    if ($_ -eq 'downloaded') {
                        $got = $latest
                        if (@($r.Downloaded) -cnotcontains $latest) { $got = [string]@($r.Downloaded)[0] }
                        Set-Status (Get-DownloadedForText $got (Get-TagRobot $got $facts)) 'info'
                    } else { Set-Status ('You already have the latest code for ' + $robot + '.') 'info' }
                    break
                }
                $names = $script:Kept
                $newestName = ''
                if ($robot -cne 'Meteor') {
                    # These builds have names of their own, and their newest is not simply the highest number.
                    $newestName = $latest
                    $names = @{}
                    foreach ($t in @(@($r.Downloaded) + $after)) { $n = Get-TagProgramName $t; if ($n) { $names[$t] = $n } }
                    foreach ($t in @($script:Kept.Keys)) { $names[$t] = $script:Kept[$t] }
                }
                $st = Get-DownloadStatusText -Status ([string]$r.Status) -Downloaded @($r.Downloaded) -After $after -Selected $script:SelectedTag -KeptNames $names -Newest $newestName
                Set-Status $st.Text $st.Kind
            }
            'empty'      {
                if ($here -and $script:InstalledTag) { Set-Status ('No ' + $robot + ' build is published right now. The code you have is still ready to upload.') 'info' }
                else { Set-Status (Get-NothingPublishedText $robot) 'info' }
            }
            'none'       {
                if ($script:InstalledTag) {
                    Set-Status 'Waiting for the next build to be published. The code you have is still ready to upload.' 'info'
                } else {
                    Set-Status 'No robot code published yet. Waiting for the next build, so try Get latest code again later.' 'info'
                }
            }
            'offline'    { Set-Status 'No internet connection. Connect to Wi-Fi and click Get latest code. You can still upload the code you already have.' 'error' }
            default      { Set-Status ('Could not download the code. ' + [string]$r.Error) 'error' }
        }
        if ($r.Error) { Add-LogText ('Download: ' + [string]$r.Error) }
        Start-ConnectionCheck
    }
}

function Start-Upload {
    if ($script:Busy) { return }
    if ($script:Recording) { Set-Status 'Stop recording before uploading. The brain USB port is busy.' 'error'; return }
    if (-not $script:ProsExe) {
        Set-Status 'The PROS uploader is missing. Run the install command again.' 'error'
        return
    }
    if (-not (Test-HaveCode)) {
        if ($script:NoBuilds) { Set-Status (Get-NothingPublishedText $script:Robot) 'info' }
        else { Set-Status 'No robot code downloaded yet. Click Get latest code first.' 'error' }
        return
    }
    # Read again from the build itself: the button was drawn from an earlier look.
    $script:StopText = Get-VersionStopText -Path $script:VersionFile -Robot $script:Robot
    if ($script:StopText) { Update-UploadButton; Update-SlotList; Set-Status $script:StopText 'error'; return }
    $rows = @(Get-BuildSlots)
    $todo = @($rows | Where-Object { $_.Present } | ForEach-Object { $_.Mode })
    if ($todo.Count -eq 0) {
        Set-Status 'The downloaded build is missing its programs. Click Get latest code, then try again.' 'error'
        return
    }
    $skipped = @($rows | Where-Object { -not $_.Present } | ForEach-Object { Get-SkippedSlotText $_.Mode })
    # Remembered now: the picker is locked during the upload, but the messages are built after it.
    $script:UploadRun = @{
        Tag     = $script:InstalledTag
        Build   = (Get-BuildDisplayName $script:InstalledTag)
        Project = $script:ProjectDir
        Robot   = $script:Robot
        Version = $script:VersionFile
        Todo    = $todo
        Skipped = $skipped
        Done    = (New-Object System.Collections.Generic.List[int])
        Index   = 0
        Retried = $false
        Removed = $false
        Retry   = $false
        Deadline = (Get-Date)
    }
    Add-LogText ('[' + (Get-Date).ToString('HH:mm:ss') + '] Uploading ' + $script:InstalledTag + ' to ' + (Format-SlotList @($todo | ForEach-Object { [int]$_.Slot })))
    foreach ($t in $skipped) { Add-LogText $t }
    Start-UploadStep
}

# Uploads the program at the run's current index. Competition goes up as the downloaded folder is; every
# other mode uploads a staging copy with its own hot file swapped in.
function Start-UploadStep {
    try { Start-UploadStepBody } catch { Stop-UploadOnError $_ }
}

# An error inside a run step would leave Busy set with nothing running, so the window stays locked.
# This ends the run as a failure of the current slot, which clears Busy and re-enables the button.
function Stop-UploadOnError {
    param($ErrorRecord)
    $msg = [string]$ErrorRecord.Exception.Message
    try { Add-LogText ('Error: ' + ($ErrorRecord | Out-String)) } catch { }
    $run = $script:UploadRun
    if ($null -eq $run) { return }
    $i = [math]::Min([int]$run.Index, $run.Todo.Count - 1)
    Stop-UploadRun -Failed $run.Todo[$i] -Reason ('Something went wrong: ' + $msg)
}

# The staging copy is this window's own: with one folder for all, a second window on another robot could swap
# the program between the last check and PROS reading it.
function Get-StageDir { return (Join-Path $InstallDir ('project.mode-' + $PID)) }

function Start-UploadStepBody {
    $run = $script:UploadRun
    $mode = $run.Todo[$run.Index]
    $count = $run.Todo.Count
    $uploadDir = $run.Project
    if ($mode.Asset -ne 'hot.package.bin') {
        try {
            $uploadDir = New-ModeProject -ProjectDir $run.Project -ModeAsset $mode.Asset -StageDir (Get-StageDir)
        } catch {
            Stop-UploadRun -Failed $mode -Reason ('Could not prepare the ' + (Get-ModeText $mode) + ' files. ' + $_.Exception.Message)
            return
        }
    }
    if ($run.Retry) {
        Set-Busy $true 'upload' ('Retrying ' + $mode.Name + ' (slot ' + $mode.Slot + ')... Keep the cable plugged in.')
        Add-LogText ('[' + (Get-Date).ToString('HH:mm:ss') + '] Retrying ' + (Get-ModeText $mode) + ' to slot ' + $mode.Slot)
    } else {
        Set-Busy $true 'upload' (Get-UploadProgressText -Build $run.Build -Index ($run.Index + 1) -Count $count -Mode $mode)
        Add-LogText ('[' + (Get-Date).ToString('HH:mm:ss') + '] ' + ($run.Index + 1) + ' of ' + $count + ': ' + (Get-ModeText $mode) + ' to slot ' + $mode.Slot)
    }
    $jobArgs = @{
        ProsExe     = $script:ProsExe
        ProjectDir  = $uploadDir
        Robot       = $run.Robot
        VersionFile = $run.Version
        Slot        = [int]$mode.Slot
        Name        = [string]$mode.Name
        Timeout     = $script:UploadTimeoutSec
    }
    Start-BgJob $UploadBody $jobArgs {
        param($r)
        Complete-UploadStep $r
    }
}

# One slot finished (or failed). Moves on, retries once after a dropped link, or stops the run.
function Complete-UploadStep {
    param($Result)
    try { Complete-UploadStepBody $Result } catch { Stop-UploadOnError $_ }
}

function Complete-UploadStepBody {
    param($Result)
    $run = $script:UploadRun
    $mode = $run.Todo[$run.Index]
    $outcome = Get-UploadOutcome -Run $Result -Slot $mode.Slot
    # Refused before anything was sent: only the reason, not "slot 1 failed, upload again".
    if (($outcome.Kind -eq 'WrongRobot') -and ($run.Done.Count -eq 0)) {
        $script:UploadRun = $null
        Set-Busy $false
        Update-BuildInfo
        Set-Status $outcome.Message 'error'
        return
    }
    # PROS asked to clean up old libraries (we answered yes): say so plainly, once.
    if (([string]$Result.Output -match 'There are too many files on the V5') -and (-not $run.Removed)) {
        $run.Removed = $true
        Add-LogText 'PROS removed old libraries (and programs that used them) to make room.'
    }
    if ($outcome.Ok) {
        $run.Done.Add([int]$mode.Slot)
        $run.Index++
        $run.Retry = $false
        $run.Retried = $false
        if ($run.Index -ge $run.Todo.Count) { Stop-UploadRun; return }
        # Through a controller the radio drops for a few seconds after each upload.
        if ($script:ConnState -ne 'brain') { Start-LinkWait } else { Start-UploadStep }
        return
    }
    # A dropped link is usually the radio still coming back, so wait for it and try this slot once more.
    if ((@('NoLink', 'LinkLost') -contains [string]$outcome.Kind) -and (-not $run.Retried)) {
        $run.Retried = $true
        $run.Retry = $true
        Start-LinkWait
        return
    }
    if ($outcome.Detail -and ($outcome.Kind -eq 'NoPros')) { Add-LogText $outcome.Detail }
    if ($outcome.Kind -eq 'Failed') { Set-DetailsVisible $true }
    Stop-UploadRun -Failed $mode -Reason ([string]$outcome.Message)
}

# Waits up to LinkWaitSec for the brain to answer over the radio before the next slot, then goes on anyway.
function Start-LinkWait {
    $run = $script:UploadRun
    $slot = [int]$run.Todo[$run.Index].Slot
    $run.Deadline = (Get-Date).AddSeconds($script:LinkWaitSec)
    Set-Busy $true 'upload' ("Waiting for the robot's radio to reconnect before slot " + $slot + '...')
    Add-LogText ('[' + (Get-Date).ToString('HH:mm:ss') + '] Waiting for the brain to answer before slot ' + $slot)
    Start-LinkProbe
}

function Start-LinkProbe {
    # Each probe sleeps 1 s and may run up to its timeout, so the timeout is cut to what is left of the
    # wait (10 s at most, as on the Mac) and the whole wait stays near LinkWaitSec.
    $left = [int][math]::Floor(($script:UploadRun.Deadline - (Get-Date)).TotalSeconds) - 1
    $probeSec = [math]::Max(2, [math]::Min(10, $left))
    Start-BgJob $LinkProbeBody @{ ProsExe = $script:ProsExe; WorkDir = $InstallDir; Timeout = $probeSec } {
        param($r)
        try {
            $run = $script:UploadRun
            $slot = [int]$run.Todo[$run.Index].Slot
            $answered = ((-not $r.StartError) -and (-not $r.TimedOut) -and ($r.ExitCode -eq 0) -and ([string]$r.Output -match 'System version:'))
            if ($answered) {
                Add-LogText ('[' + (Get-Date).ToString('HH:mm:ss') + '] Brain answered')
                Start-UploadStep
            } elseif ((Get-Date) -lt $run.Deadline) {
                Start-LinkProbe
            } else {
                Add-LogText ('[' + (Get-Date).ToString('HH:mm:ss') + '] No answer from the brain after ' + $script:LinkWaitSec + ' s. Trying slot ' + $slot + ' anyway.')
                Start-UploadStep
            }
        } catch { Stop-UploadOnError $_ }
    }
}

# Ends the run: all slots done, or the first failure.
function Stop-UploadRun {
    param($Failed = $null, [string]$Reason = '')
    $run = $script:UploadRun
    $script:UploadRun = $null
    Set-Busy $false
    try { Remove-Item -LiteralPath (Get-StageDir) -Recurse -Force -ErrorAction Stop } catch { }
    if ($null -eq $Failed) {
        $text = Get-UploadSuccessText -Build $run.Build -Done $run.Done.ToArray() -Skipped $run.Skipped -RemovedLibraries $run.Removed
        # Full success only when every slot got this build.
        $kind = 'success'
        if (@($run.Skipped).Count -gt 0) { $kind = 'info' }
        Set-Status $text $kind
    } else {
        $notUploaded = @()
        for ($i = $run.Index + 1; $i -lt $run.Todo.Count; $i++) { $notUploaded += [int]$run.Todo[$i].Slot }
        $text = Get-UploadFailureText -Done $run.Done.ToArray() -Failed ([int]$Failed.Slot) -Reason $Reason -NotUploaded $notUploaded -Skipped $run.Skipped
        if ($run.Removed) { $text += ' PROS removed old libraries (and programs that used them) to make room.' }
        Set-Status $text 'error'
    }
    Start-ConnectionCheck
}

function Start-TesterUpload {
    if ($script:Busy) { return }
    if ($script:Recording) { Set-Status 'Stop recording before uploading. The brain USB port is busy.' 'error'; return }
    if (-not $script:ProsExe) { Set-Status 'The PROS uploader is missing. Run the install command again.' 'error'; return }
    if (-not (Test-RobotTests)) { Set-Status $script:TestsElsewhereText 'error'; return }
    if (-not (Test-HaveTester)) { Set-Status 'The Scourge Tester is not in the latest release yet. Click Get latest code.' 'error'; return }
    $stop = Get-VersionStopText -Path $script:VersionFile -Robot 'Meteor'
    if ($stop) { Set-Status $stop 'error'; return }
    Set-Busy $true 'upload' 'Uploading the Scourge Tester to slot 8. Keep the cable plugged in.'
    Add-LogText ('[' + (Get-Date).ToString('HH:mm:ss') + '] Uploading tester to slot 8')
    Start-BgJob $UploadBody @{ ProsExe = $script:ProsExe; ProjectDir = (Join-Path $script:ProjectDir 'tester'); Robot = 'Meteor'; VersionFile = $script:VersionFile; Slot = 8; Name = 'Scourge Tester'; Timeout = $script:UploadTimeoutSec } {
        param($r)
        Set-Busy $false
        $outcome = Get-UploadOutcome -Run $r -Slot 8
        if ($outcome.Ok) { Set-Status 'Uploaded Scourge Tester to slot 8. Run it from the brain screen.' 'success' } else { Set-Status $outcome.Message 'error'; if ($outcome.Kind -eq 'Failed') { Set-DetailsVisible $true } }
        Start-ConnectionCheck
    }
}

function Start-Recording {
    if ($script:Busy) { return }
    if (-not (Test-RobotTests)) { Set-Status $script:TestsElsewhereText 'error'; return }
    if (-not $script:ProsExe) { Set-Status 'The PROS uploader is missing. Run the install command again.' 'error'; return }
    # A brain and a controller on two cables fight over the same radio and port.
    if ($script:ConnState -eq 'both') { Set-Status 'Unplug one cable: use the controller or the brain, not both.' 'error'; return }
    $folder = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Scourge Robot Data'
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    $script:ResultsPath = Join-Path $folder ('results-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.csv')
    $script:Sync.RecordStop = $false
    $script:Sync.RecordNote = ''
    $script:Sync.Rec = New-RecordState
    $script:LastRecordNote = ''
    $script:Recording = $true
    Update-RobotButtons
    $script:Ui.RecordButton.Text = 'Stop recording'
    $script:Ui.SendButton.Enabled = $false
    Set-Status 'Recording. On the controller, press X to send.' 'working'
    # Over a controller the PROS terminal can take several seconds to attach, so it is launched again for up to 30 s.
    $viaController = ($script:ConnState -eq 'controller')
    $script:RecordedViaController = $viaController
    Start-BgJob $RecordBody @{ ProsExe = $script:ProsExe; WorkDir = $InstallDir; FilePath = $script:ResultsPath; Retry = $viaController; ScriptPath = $script:UploaderScriptPath } {
        param($r)
        $script:Recording = $false
        Update-RobotButtons
        $script:Ui.RecordButton.Text = 'Record results'
        # Decide which file Send uses before anything reads the Send button.
        $newHas = Test-HaveResults $script:ResultsPath
        $outcome = Get-RecordOutcome -Rec $script:Sync.Rec -PrevSendPath $script:SendPath -NewPath $script:ResultsPath -NewHasContent $newHas
        if ($outcome.UseNew) { $script:SendPath = $script:ResultsPath; $script:NeedsCodeFile = '' }
        $script:Ui.SendButton.Enabled = Test-HaveResults
        Update-RecordingStatus
        # The new file is complete now, so the Route Map can read it.
        if ($script:View -eq 'map') { Start-MapLoad }
        if ($r.Status -eq 'error') {
            Add-LogText ('Recording stderr: ' + [string]$r.Error)
            Set-DetailsVisible $true
            $errText = 'Recording stopped: ' + [string]$r.Error
            if ((-not $outcome.UseNew) -and $script:SendPath) { $errText += ' Send will use the earlier file (' + (Split-Path $script:SendPath -Leaf) + ').' }
            Set-Status $errText 'error'
        } else {
            $saved = $outcome.Message
            if ([string]$r.StopMode -eq 'clean') {
                Add-LogText 'Recording: the PROS terminal closed after Ctrl+C.'
            } elseif ([string]$r.StopMode -eq 'forced') {
                Add-LogText 'Recording: the PROS terminal did not close in 3 s and was ended.'
            }
            # Ctrl+C does not put a controller's radio back, so say what to do about it.
            if ($script:RecordedViaController) { $saved += ' If driving feels laggy, turn the controller off and on.' }
            Set-Status $saved $outcome.Kind
        }
    }
}

function Stop-Recording {
    $script:Sync.RecordStop = $true
    Set-Status 'Stopping recording...' 'working'
}

# True when the results file has at least one line after the CSV header.
function Test-HaveResults {
    param([string]$Path = $script:SendPath)
    if (-not $Path -or -not (Test-Path $Path)) { return $false }
    $lines = @(Get-Content -Path $Path -TotalCount 2 -ErrorAction SilentlyContinue)
    return $lines.Count -gt 1
}

# What a finished recording means for Send, and what to tell the person. A recording is
# worth sending when it holds a whole autopath recording or any tester values. Anything
# else (empty, or only a cut-off copy) does not replace an earlier file that Send can still use.
# Returns @{ UseNew; Message; Kind } where Kind is success or error.
function Get-RecordOutcome {
    param($Rec, [string]$PrevSendPath, [string]$NewPath, [bool]$NewHasContent)
    $good = ($null -ne $Rec) -and (($Rec.Full -gt 0) -or ($Rec.Values -gt 0))
    $cut = ($null -ne $Rec) -and (($Rec.Begun -gt 0) -or $Rec.Orphan) -and ($Rec.Last -eq 'cut')
    $hasPrev = [bool]$PrevSendPath -and (Test-Path -LiteralPath $PrevSendPath)
    $useNew = $good -or ($NewHasContent -and (-not $hasPrev))
    $kind = 'success'
    if ($cut) {
        $kind = 'error'
        $msg = 'That recording was cut off. Press X on the controller again.'
    } elseif (($null -ne $Rec) -and ($Rec.Last -eq 'full')) {
        $msg = 'Got the full recording. Click Send Results. Saved to ' + $NewPath
    } elseif (-not $NewHasContent) {
        $kind = 'error'
        $msg = 'Nothing was recorded.'
    } else {
        $msg = 'Results saved to ' + $NewPath
    }
    if ((-not $useNew) -and $hasPrev) { $msg += ' Send will use the earlier file (' + (Split-Path $PrevSendPath -Leaf) + ').' }
    return @{ UseNew = $useNew; Message = $msg; Kind = $kind }
}

# The status line after a good send. AutoState is from Get-AutopathFileState; OnMap is $true,
# $false, or $null (the service did not say). Returns @{ Text; Kind }.
function Get-SendDoneMessage {
    param([string]$AutoState, $OnMap, [string]$Issues)
    if ($AutoState -eq 'complete') {
        if ($OnMap -eq $false) { return @{ Text = "Sent, but it won't show on the Route Map. Click Change team password, enter it again, then send again."; Kind = 'error' } }
        return @{ Text = 'Sent. It shows on the Route Map in about a minute.'; Kind = 'success' }
    }
    if ($AutoState -eq 'cutoff') {
        return @{ Text = 'Sent, but that recording was cut off. Press X on the controller and record again.'; Kind = 'error' }
    }
    return @{ Text = ('Results sent to the programmer (issue ' + $Issues + ').'); Kind = 'success' }
}

# Reads the text of a results file: 'none' (no autopath recording in it), 'complete' (at
# least one whole recording), or 'cutoff' (an autopath recording started but none arrived whole).
function Get-AutopathFileState {
    param([string]$Text)
    if ($Text.IndexOf('SCOURGE,BEGIN,autopath,', [System.StringComparison]::Ordinal) -lt 0) { return 'none' }
    if ((ConvertFrom-ScourgeWire $Text).Sessions.Count -gt 0) { return 'complete' }
    return 'cutoff'
}

function Open-ResultsFolder {
    $folder = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'Scourge Robot Data'
    if ($script:ResultsPath) { $folder = Split-Path $script:ResultsPath -Parent }
    New-Item -ItemType Directory -Path $folder -Force | Out-Null
    Start-Process explorer.exe -ArgumentList ('"' + $folder + '"')
}

# The old way: open a new-issue page in the browser (needs a GitHub login with access to the repo).
function Open-ResultsIssuePage {
    param([string]$Title, [string]$Body, [string]$Prefix)
    $newIssue = 'https://github.com/Whyater/40217S-Robot-Data/issues/new?title=' + [uri]::EscapeDataString($Title)
    # GitHub cuts an issue body at 65536 characters, so a longer paste would silently lose rows.
    if ($Body.Length -gt 60000) {
        Set-Status ('Could not send the results, and they are too long for the issue page, so nothing was opened. They are saved at ' + $script:SendPath + '. Ask the programmer.') 'error'
        return
    }
    # EscapeDataString throws on very long text, so check the raw length first.
    $url = ''
    if ($Body.Length -le 5000) { $url = $newIssue + '&body=' + [uri]::EscapeDataString($Body) }
    if ((-not $url) -or ($url.Length -gt 7000)) {
        Set-Clipboard -Value $Body
        Start-Process $newIssue
        Set-Status ($Prefix + 'Paste the results into the box (Ctrl+V), then click Submit new issue. Saved at ' + $script:SendPath) 'info'
    } else {
        Start-Process $url
        Set-Status ($Prefix + 'New issue page opened. Saved at ' + $script:SendPath) 'info'
    }
}

# Sends the results through the team relay, which files them as an issue with no GitHub login.
# Falls back to the browser page (Robot-Data issue form) if the relay cannot be reached or fails.
function Send-Results {
    if ($script:Busy) { return }
    if ($script:Recording) { Set-Status 'Stop recording before sending results.' 'error'; return }
    if (-not (Test-RobotTests)) { Set-Status $script:TestsElsewhereText 'error'; return }
    if (-not $script:SendPath -or -not (Test-Path $script:SendPath)) { Set-Status 'No results yet.' 'error'; return }
    $lines = Get-Content -Path $script:SendPath -ErrorAction SilentlyContinue
    if ($lines.Count -le 1) { Set-Status 'No results yet.' 'error'; return }
    $date = (Get-Date).ToString('yyyy-MM-dd')
    $tag = if ($script:TesterBuildTag) { $script:TesterBuildTag } else { 'unknown' }
    $body = 'Uploader ' + $script:UploaderVersion + ', tester build ' + $tag + ', UTC ' + [DateTime]::UtcNow.ToString('o') + "`r`n`r`n" + (($lines | Select-Object -Skip 1) -join "`r`n")
    $title = 'Robot data ' + $date
    if (-not $script:ResultsUrl) {
        Open-ResultsIssuePage -Title $title -Body $body -Prefix ''
        return
    }
    # The job finishes later on the UI timer, outside this function, so keep what the fallback needs.
    # A route recording counts as sent only if a whole one is in the file.
    $autoState = Get-AutopathFileState (($lines | Select-Object -Skip 1) -join "`n")
    $script:PendingResults = @{ Title = $title; Body = $body; AutoState = $autoState; Path = $script:SendPath }
    Initialize-Cloud
    # The relay takes up to 600000 characters (it splits them into issues itself). A longer
    # file is never cut: it is kept on disk and the person is told.
    if ($body.Length -gt 600000) {
        $script:PendingResults = $null
        Set-Status ('This file is too long to send in one go (' + $body.Length + ' characters, the limit is 600000). It is saved at ' + $script:SendPath + '. Ask the programmer.') 'error'
        return
    }
    Set-Busy $true 'send' 'Sending results...'
    Start-BgJob $SendBody @{ ResultsUrl = $script:ResultsUrl; Title = $title; Body = $body; Version = $script:UploaderVersion; Code = [string]$script:Cloud.Code } {
        param($r)
        $pending = $script:PendingResults
        $script:PendingResults = $null
        # A good send uses the file up: Send stays off until there is a new recording.
        if ($r.Status -eq 'success') { $script:SendPath = '' }
        Set-Busy $false
        if ($r.Status -eq 'unauthorized') {
            # The password is asked for again. The file is kept, so Send works once it is saved.
            Add-LogText 'Results were not sent: the team password was not accepted.'
            if (Resolve-RelayUnauthorized) { Set-Status 'Password saved. Click Send results again.' 'info' }
            else { Set-Status ('The team password was not accepted, so the results were not sent. They are saved at ' + $script:SendPath + '.') 'error' }
            return
        }
        if ($r.Status -eq 'success') {
            $issues = '#' + (@($r.Issues) -join ', #')
            Add-LogText ('Results sent as issue ' + $issues + '.')
            $done = Get-SendDoneMessage -AutoState ([string]$pending.AutoState) -OnMap $r.OnMap -Issues $issues
            Set-Status $done.Text $done.Kind
            # Not on the map for want of a team code: remember the file so Change team password can offer it again.
            if (($pending.AutoState -eq 'complete') -and ($r.OnMap -eq $false)) { $script:NeedsCodeFile = [string]$pending.Path }
            # Ask for the map now; the new recording appears once the service has filed it.
            Start-CloudFetch
        } else {
            Add-LogText ('Could not send results directly: ' + [string]$r.Error)
            Open-ResultsIssuePage -Title $pending.Title -Body $pending.Body -Prefix 'Could not send directly, so the issue page opened instead. '
        }
    }
}

# Runs once, right after the window appears.
function Start-App {
    # The team password comes first: nothing is checked or downloaded without it. Cancelling closes the app.
    Initialize-Cloud
    if (-not $script:Cloud.Code) {
        if (-not (Request-TeamPassword)) {
            try { $script:Ui.Form.Close() } catch { }
            return
        }
    }
    $script:ProsExe = Find-ProsExe
    Update-BuildInfo
    if ($script:KeptNote) { Add-LogText $script:KeptNote }
    $script:Ui.JobTimer.Start()
    $script:Ui.PollTimer.Start()
    if (-not $script:ProsExe) {
        Set-Connection 'unknown'
        Set-Status 'The PROS uploader is missing. Run the install command again.' 'error'
    } else {
        Start-ConnectionCheck
    }
    if (-not (Test-HaveCode) -and (-not $AfterUpdate) -and ($script:Robot -ceq 'Meteor')) {
        # First launch: grab the code automatically. Only for Meteor; looking at another robot downloads nothing.
        Start-Download -SkipUploaderUpdate
    } elseif (-not (Test-HaveCode) -and (-not $AfterUpdate)) {
        Set-Status (Get-PickStatusText) 'info'
        Start-ReleaseCheck
    } elseif (-not $AfterUpdate) {
        Set-Status 'Ready. Plug USB into the controller, or the brain as a backup, then click Upload to robot.' 'info'
        Start-ReleaseCheck
    }
    Start-UploaderCheck -ForClick:$false
    if ($AfterUpdate) { Start-Download -SkipUploaderUpdate }
}

# ---------------------------------------------------------------------------
# Start up
# ---------------------------------------------------------------------------
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# Sharp text on high-DPI screens. Without this, Windows stretches a blurry
# 96 DPI picture of the window.
try {
    if (-not ('Scourge.NativeMethods' -as [type])) {
        Add-Type -Namespace Scourge -Name NativeMethods -MemberDefinition '[System.Runtime.InteropServices.DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
[System.Runtime.InteropServices.DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(System.IntPtr window, int attribute, ref int value, int size);
[System.Runtime.InteropServices.DllImport("uxtheme.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)] public static extern int SetWindowTheme(System.IntPtr window, string app, string ids);'
    }
    [void][Scourge.NativeMethods]::SetProcessDPIAware()
} catch { }
[System.Windows.Forms.Application]::EnableVisualStyles()
try { [System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false) } catch { }

Initialize-Theme

# If the app was closed in the middle of swapping in new code, finish the job:
# a leftover project.old is either the only copy (put it back) or junk (delete it).
function Repair-ProjectFolder {
    $old = Join-Path $InstallDir 'project.old'
    if (-not (Test-Path $old)) { return }
    try {
        if (Test-Path $script:ProjectDir) {
            Remove-Item -Path $old -Recurse -Force
        } else {
            Move-Item -Path $old -Destination $script:ProjectDir
        }
    } catch { }
}
Repair-ProjectFolder
# Then bring a single-build install forward and pick the build to show.
# -SelfTest never touches the real builds folder; its checks make their own.
if (-not $SelfTest) { Initialize-Builds; Remove-StaleMapCaches }

if ($SelfTest) {
    # No window is shown here. Each check adds to $failures if it goes wrong.
    $failures = New-Object System.Collections.Generic.List[string]
    Write-Host ('Scourge Uploader self-test (install dir: ' + $InstallDir + ')')

    # Builds recording text the way the robot sends it: BEGIN, rows numbered from 0,
    # END. Path = points in inches, 10 samples between points at 20 Hz. Marks and
    # Steps carry At = the path point they happen at. Used for the Route Map checks.
    function New-SampleWire {
        param([string]$Kind, [string]$Side, $Path, $Marks, $Steps)
        $q = { param($v) [string][int][math]::Round([double]$v * 100.0) }
        $rows = New-Object System.Collections.Generic.List[string]
        $t = 0
        $heading = 0.0
        $last = $Path[0]
        for ($k = 0; $k -lt $Path.Count; $k++) {
            $p = $Path[$k]
            if ($k -eq 0) {
                $rows.Add('SCOURGE,AP,' + $rows.Count + ',0;' + (& $q $p[0]) + ';' + (& $q $p[1]) + ';0;0;0;0;0;0,')
            } else {
                $dx = $p[0] - $last[0]
                $dy = $p[1] - $last[1]
                $heading = [math]::Atan2($dx, $dy) * 180.0 / [math]::PI
                for ($i = 1; $i -le 10; $i++) {
                    $t += 50
                    $rows.Add('SCOURGE,AP,' + $rows.Count + ',' + $t + ';' + (& $q ($last[0] + $dx * $i / 10.0)) + ';' + (& $q ($last[1] + $dy * $i / 10.0)) + ';' + (& $q $heading) + ';0;0;0;0;0,')
                }
            }
            $last = $p
            foreach ($mk in $Marks) {
                if ($mk.At -eq $k) { $rows.Add('SCOURGE,AM,' + $rows.Count + ',' + $t + ';' + $mk.Type + ';' + (& $q $mk.X) + ';' + (& $q $mk.Y) + ';' + (& $q $heading) + ';300;0;0,') }
            }
            foreach ($st in $Steps) {
                if ($st.At -eq $k) {
                    $rows.Add('SCOURGE,AS,' + $rows.Count + ',' + $t + ';' + $st.Step + ';' + $st.Type + ';' + (& $q $st.Target[0]) + ';' + (& $q $st.Target[1]) + ';' + (& $q $st.Target[2]) + ';' + (& $q $st.Actual[0]) + ';' + (& $q $st.Actual[1]) + ';' + (& $q $st.Actual[2]) + ';' + $st.Ok + ',')
                }
            }
        }
        $n = $rows.Count
        return ('SCOURGE,BEGIN,autopath,1;' + $Kind + ';' + $Side + ';' + $n + ';selftest,' + "`n" + ($rows.ToArray() -join "`n") + "`n" + 'SCOURGE,END,autopath,' + $n + ',' + "`n")
    }

    # 0. Route Map reader and math, against numbers worked out by hand.
    $mapFails = New-Object System.Collections.Generic.List[string]
    $near = { param($a, $b) ([math]::Abs([double]$a - [double]$b) -lt 0.000001) }
    $expect = { param($ok, $what) if (-not $ok) { [void]$mapFails.Add($what) } }
    try {
        $header = 'kind,test,key,value,unit'
        $fixA = (@($header,
            'SCOURGE,BEGIN,autopath,1;teach_open;L;4;build-1,',
            'SCOURGE,AP,0,0;800;-6160;0;0;0;0;0;0,',
            'SCOURGE,AP,1,50;900;-5500;1000;0;0;0;0;0,',
            'SCOURGE,AM,2,100;drop;1000;-5000;4500;300;0;0,',
            'SCOURGE,AP,3,150;1100;-4800;4500;0;0;0;0;0,',
            'SCOURGE,END,autopath,4,') -join "`n") + "`n"
        # Rows 0 and 2 arrive, row 1 never does.
        $fixGap = (@('SCOURGE,BEGIN,autopath,1;run;L;3;build-1,',
            'SCOURGE,AP,0,0;0;0;0;0;0;0;0;0,',
            'SCOURGE,AP,2,100;100;100;0;0;0;0;0;0,',
            'SCOURGE,END,autopath,3,') -join "`n") + "`n"
        $fixCut = (@('SCOURGE,BEGIN,autopath,1;push;L;2;build-1,',
            'SCOURGE,AP,0,0;0;0;0;0;0;0;0;0,',
            'SCOURGE,AP,1,50;0;100;0;0;0;0;0;0,') -join "`n") + "`n"
        # Right side. Raw (x 10, y 20, heading 30) must become (-20, -10, 240).
        $fixR = (@('SCOURGE,BEGIN,autopath,1;run;R;4;build-1,',
            'SCOURGE,AP,0,0;1000;2000;3000;0;0;0;0;0,',
            'SCOURGE,AP,1,100;-500;0;30000;0;0;0;0;0,',
            'SCOURGE,AS,2,200;3;drive;1000;2000;0;1300;2400;0;1,',
            'SCOURGE,AS,3,300;4;turn;0;0;1000;0;0;35000;1,',
            'SCOURGE,END,autopath,4,') -join "`n") + "`n"

        # Complete recording: hundredths become inches and degrees, text before SCOURGE is dropped.
        $noisy = (($fixA -split "`n" | ForEach-Object { if ($_ -like 'SCOURGE,*') { '[12:00:01] pros: ' + $_ } else { $_ } }) -join "`r`n")
        foreach ($variant in @($fixA, $noisy)) {
            $p = ConvertFrom-ScourgeWire $variant
            & $expect ($p.Sessions.Count -eq 1) 'complete recording was not accepted'
            if ($p.Sessions.Count -eq 1) {
                $s = $p.Sessions[0]
                & $expect ($s.Kind -eq 'teach_open' -and $s.Side -eq 'L' -and $s.Rows -eq 4) 'BEGIN fields wrong'
                & $expect ($s.X.Length -eq 3 -and $s.Marks.Count -eq 1 -and $s.Events.Count -eq 0) 'row counts wrong'
                & $expect ((& $near $s.X[0] 8.0) -and (& $near $s.Y[0] -61.6) -and (& $near $s.H[1] 10.0) -and (& $near $s.X[2] 11.0) -and (& $near $s.T[2] 0.15)) 'hundredths and milliseconds wrong'
                & $expect ($s.Marks[0].Type -eq 'drop' -and (& $near $s.Marks[0].X 10.0) -and (& $near $s.Marks[0].Y -50.0) -and (& $near $s.Marks[0].H 45.0) -and $s.Marks[0].Lift -eq 300) 'mark fields wrong'
            }
        }
        # A gap is rejected, with the missing row named. A cut-off send is rejected too.
        $p = ConvertFrom-ScourgeWire $fixGap
        & $expect (($p.Sessions.Count -eq 0) -and ($p.Rejected.Count -eq 1)) 'gap was not rejected'
        if ($p.Rejected.Count -eq 1) {
            $rj = $p.Rejected[0]
            & $expect ($rj.Got -eq 2 -and $rj.Expected -eq 3 -and $rj.MissingCount -eq 1 -and $rj.Missing[0] -eq 1) 'gap numbers wrong'
            & $expect ($rj.Text -like '*received 2 of 3 rows with gaps*' -and $rj.Text -like '*Missing row numbers: 1.*') 'gap message wrong'
        }
        $p = ConvertFrom-ScourgeWire $fixCut
        & $expect (($p.Sessions.Count -eq 0) -and ($p.Rejected.Count -eq 1) -and ($p.Rejected[0].Text -like '*no END*')) 'cut-off send was not rejected'
        # A whole recording sent twice is kept once. A bad copy before a good one still shows as rejected.
        $p = ConvertFrom-ScourgeWire ($fixA + $fixA)
        & $expect ($p.Sessions.Count -eq 1) 'repeat was not kept once'
        $p = ConvertFrom-ScourgeWire ($fixGap + $fixA)
        & $expect (($p.Sessions.Count -eq 1) -and ($p.Rejected.Count -eq 1)) 'bad copy then good copy wrong'

        # AL rows (wall sensor log) are counted apart: the recording, its fingerprint and its rows are unchanged.
        $alOne = 'SCOURGE,AL,0,600;12;S;-41;7;120;95;UR-?;2;4;312;9999;845;1020;18000;18010;18022;18035,'
        $alTwo = 'SCOURGE,AL,1,650;16;A;-40;8;110;90;UR-?;1;4;310;9999;840;1020;2147483647;-5;0;7,'
        $alBad = 'SCOURGE,AL,2,700;20;S;-41;7;120;95;UR-X;2;4;312;9999;845;1020;18000;18010;18022;18035,'
        $alMix = $fixA.Replace('SCOURGE,END,autopath,4,', ($alOne + "`n" + $alTwo + "`n" + $alOne + "`n" + $alBad + "`n" + 'SCOURGE,END,autopath,4,'))
        $p = ConvertFrom-ScourgeWire $alMix
        & $expect (($p.Sessions.Count -eq 1) -and ($p.Rejected.Count -eq 0)) 'AL rows broke a whole recording'
        if ($p.Sessions.Count -eq 1) {
            $alS = $p.Sessions[0]
            & $expect ($alS.SensorRows -eq 2 -and $alS.Rows -eq 4 -and $alS.X.Length -eq 3 -and $alS.Marks.Count -eq 1) 'saved file: AL rows must count once each and leave the rows alone'
            & $expect ($alS.Fingerprint -eq (ConvertFrom-ScourgeWire $fixA).Sessions[0].Fingerprint) 'saved file: AL rows must not change the fingerprint'
        }
        $p = ConvertFrom-ScourgeWire $fixA
        & $expect ($p.Sessions[0].SensorRows -eq 0) 'saved file: an old recording has no sensor rows'
        $p = ConvertFrom-ScourgeWire ($alOne + "`n" + $fixA + $alTwo + "`n")
        & $expect (($p.Sessions.Count -eq 1) -and ($p.Rejected.Count -eq 0) -and ($p.Sessions[0].SensorRows -eq 0)) 'saved file: AL rows outside a recording must be ignored'
        & $expect ((Get-AutopathFileState $alMix) -eq 'complete') 'saved file: AL rows must not change the file state'
        # AD rows (a driver recording's controller log) follow the AL rule with their own count, with or without AL rows.
        $adOne = 'SCOURGE,AD,0,1500;30;127;-12;64;0;2049;127;64;600;-580;2400;2380;-9050;-1;1;127,'
        $adTwo = 'SCOURGE,AD,1,1550;31;-127;127;-127;127;4095;-127;127;-2147483648;2147483647;0;0;0;-1;0;-127,'
        $adBad = 'SCOURGE,AD,2,1600;32;127;-12;64;0;2049;127;64;600;-580;2400;2380;-9050;-1;1,'
        $adNeg = 'SCOURGE,AD,3,1650;-1;127;-12;64;0;2049;127;64;600;-580;2400;2380;-9050;-1;1;127,'
        $adMix = $fixA.Replace('SCOURGE,END,autopath,4,', ($alOne + "`n" + $alTwo + "`n" + $adOne + "`n" + $adTwo + "`n" + $adOne + "`n" + $adBad + "`n" + $adNeg + "`n" + 'SCOURGE,END,autopath,4,'))
        $p = ConvertFrom-ScourgeWire $adMix
        & $expect (($p.Sessions.Count -eq 1) -and ($p.Rejected.Count -eq 0)) 'AD rows broke a whole recording'
        if ($p.Sessions.Count -eq 1) {
            $adS = $p.Sessions[0]
            & $expect ($adS.DriverRows -eq 2 -and $adS.SensorRows -eq 2 -and $adS.Rows -eq 4 -and $adS.X.Length -eq 3 -and $adS.Marks.Count -eq 1) 'saved file: AD rows must count once each and leave the rows alone'
            & $expect ($adS.Fingerprint -eq (ConvertFrom-ScourgeWire $fixA).Sessions[0].Fingerprint) 'saved file: AD rows must not change the fingerprint'
        }
        $adOnly = $fixA.Replace('SCOURGE,END,autopath,4,', ($adOne + "`n" + $adTwo + "`n" + 'SCOURGE,END,autopath,4,'))
        $p = ConvertFrom-ScourgeWire $adOnly
        & $expect (($p.Sessions.Count -eq 1) -and ($p.Sessions[0].DriverRows -eq 2) -and ($p.Sessions[0].SensorRows -eq 0)) 'saved file: AD rows with no AL rows must work'
        & $expect ((ConvertFrom-ScourgeWire $fixA).Sessions[0].DriverRows -eq 0) 'saved file: an old recording has no driver rows'
        $p = ConvertFrom-ScourgeWire ($adOne + "`n" + $fixA + $adTwo + "`n")
        & $expect (($p.Sessions.Count -eq 1) -and ($p.Rejected.Count -eq 0) -and ($p.Sessions[0].DriverRows -eq 0)) 'saved file: AD rows outside a recording must be ignored'
        & $expect ((Get-AutopathFileState $adMix) -eq 'complete') 'saved file: AD rows must not change the file state'
        # A 60 s driver recording (1200 AP, 300 AL and 1200 AD rows, every number as wide as it gets) reads
        # whole and stays under the relay's 600000 character limit, so Send takes it in one go.
        $long = New-Object System.Text.StringBuilder
        [void]$long.Append("SCOURGE,BEGIN,autopath,1;driver;L;1200;Rec driver,`r`n")
        for ($i = 0; $i -lt 1200; $i++) { [void]$long.Append('SCOURGE,AP,' + $i + ',' + (59999 - $i) + ";-14399;-14399;-35999;-2147483647;-999999;-999999;-1999;9999,`r`n") }
        for ($i = 0; $i -lt 300; $i++) { [void]$long.Append('SCOURGE,AL,' + $i + ',59999;' + ($i * 4) + ";S;-1999;-1999;-1999;-1999;URLS;20;20;9999;9999;9999;9999;-2147483647;-2147483647;-2147483647;-2147483647,`r`n") }
        for ($i = 0; $i -lt 1200; $i++) { [void]$long.Append('SCOURGE,AD,' + $i + ',59999;' + $i + ";-127;-127;-127;-127;4095;-127;-127;-600;-600;-10000;-10000;-2147483647;-1999;1;-127,`r`n") }
        [void]$long.Append("SCOURGE,END,autopath,1200,`r`n")
        $longText = $long.ToString()
        $p = ConvertFrom-ScourgeWire $longText
        & $expect (($p.Sessions.Count -eq 1) -and ($p.Sessions[0].Rows -eq 1200) -and ($p.Sessions[0].SensorRows -eq 300) -and ($p.Sessions[0].DriverRows -eq 1200)) 'saved file: a 60 s driver recording must read whole'
        & $expect ($longText.Length -lt 600000) ('saved file: a 60 s driver recording is ' + $longText.Length + ' characters, over the relay limit')

        # Right side to left frame: (x, y) -> (-y, -x), heading -> 270 - heading.
        $p = ConvertFrom-ScourgeWire $fixR
        $raw = $p.Sessions[0]
        & $expect ($raw.Side -eq 'R' -and (& $near $raw.X[0] 10.0) -and (& $near $raw.Y[0] 20.0) -and (& $near $raw.H[0] 30.0)) 'right-side raw values wrong'
        $left = ConvertTo-LeftFrame $raw
        & $expect ($left.Side -eq 'L' -and $left.WasSide -eq 'R') 'mirror did not set the side'
        & $expect ((& $near $left.X[0] -20.0) -and (& $near $left.Y[0] -10.0) -and (& $near $left.H[0] 240.0)) 'mirror of (10, 20, 30) should be (-20, -10, 240)'
        & $expect ((& $near $left.X[1] 0.0) -and (& $near $left.Y[1] 5.0) -and (& $near $left.H[1] -30.0)) 'mirror of (-5, 0, 300) should be (0, 5, -30)'
        & $expect ((& $near $left.Events[0].Tx -20.0) -and (& $near $left.Events[0].Ty -10.0) -and (& $near $left.Events[0].Th 270.0) -and (& $near $left.Events[0].X -24.0) -and (& $near $left.Events[0].Y -13.0)) 'mirror of step target and actual wrong'
        $zero = ConvertTo-LeftFrame (ConvertFrom-ScourgeWire ((@('SCOURGE,BEGIN,autopath,1;run;R;1;b,', 'SCOURGE,AP,0,0;0;0;0;0;0;0;0;0,', 'SCOURGE,END,autopath,1,') -join "`n") + "`n")).Sessions[0]
        & $expect (([string]$zero.X[0] -eq '0') -and ([string]$zero.Y[0] -eq '0')) 'a zero must stay 0, not -0'

        # Miss: target (10, 20) to final (13, 24) is a 3-4-5 triangle, so 5.00 in.
        foreach ($sess in @($raw, $left)) {
            $mr = @(Get-MissRows $sess)
            & $expect ($mr.Count -eq 2) 'miss table should have 2 rows'
            if ($mr.Count -eq 2) {
                & $expect ($mr[0].Step -eq 3 -and $mr[0].Type -eq 'drive' -and ([math]::Round($mr[0].Miss, 2) -eq 5.00) -and $mr[0].Band -eq 'bad' -and ($null -eq $mr[0].HMiss)) 'drive miss should be 5.00 in'
                & $expect ($null -eq $mr[1].Miss -and (& $near $mr[1].HMiss 20.0) -and $mr[1].Band -eq 'none') 'turn: heading 350 vs 10 should be 20 deg and no distance'
            }
        }
        $openRow = @(Get-MissRows @{ Events = @(@{ Step = -1; Type = 'opening'; Tx = 0.0; Ty = 0.0; Th = 0.0; X = 5.0; Y = 5.0; H = 0.0; Ok = 1 }) })
        & $expect ($openRow.Count -eq 1 -and $null -eq $openRow[0].Miss -and $null -eq $openRow[0].HMiss) 'the opening has no target to miss'
        & $expect ((Get-MissBand 0.99) -eq 'good' -and (Get-MissBand 1.0) -eq 'warn' -and (Get-MissBand 2.99) -eq 'warn' -and (Get-MissBand 3.0) -eq 'bad') 'miss color bands wrong'

        # Framing: whole field, 701 px for 140.2 in is 5 px per inch. Fit: a 40 x 20 in path plus
        # 12 in each side is 64 x 60 in, so 640 x 600 px gives 10 px per inch around (20, 10).
        $vp = Get-MapViewport -Width 701 -Height 701 -Pad 0 -Whole $true -Bounds $null
        & $expect ((& $near $vp.Scale 5.0) -and (& $near $vp.Cx 0.0) -and (& $near $vp.Cy 0.0)) 'whole field framing wrong'
        $vp = Get-MapViewport -Width 640 -Height 600 -Pad 0 -Whole $false -Bounds @{ MinX = 0.0; MaxX = 40.0; MinY = 0.0; MaxY = 20.0 }
        & $expect ((& $near $vp.Scale 10.0) -and (& $near $vp.Cx 20.0) -and (& $near $vp.Cy 10.0)) 'fit-to-path framing wrong'
        # The pose is the turning center: the box reaches 7 in toward the claw and 10 in toward the intake (17 in long), on both sides of the field.
        foreach ($fs in @('L', 'R')) {
            $mf = Get-ViewField $fs
            & $expect ((& $near $mf.RobotFront 7.0) -and (& $near $mf.RobotBack 10.0) -and (& $near ($mf.RobotFront + $mf.RobotBack) $mf.RobotLength)) ('robot box front and back wrong, side ' + $fs)
        }
        $bx = Get-SessionBounds (ConvertFrom-ScourgeWire $fixA).Sessions[0]
        & $expect ((& $near $bx.MinX 8.0) -and (& $near $bx.MaxX 11.0) -and (& $near $bx.MinY -61.6) -and (& $near $bx.MaxY -48.0)) 'path bounds wrong'
        & $expect ((Format-MapWhen '2026-10-30 10:15') -eq 'Oct 30, 10:15 AM') 'time text wrong'

        # The folder reader, on real files: a repeat across two files, a gap, a file still being written.
        $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('scourge-map-test-' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $tmp -Force | Out-Null
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        $writer = $null
        try {
            [System.IO.File]::WriteAllText((Join-Path $tmp 'results-20261030-101500.csv'), ($header + "`n" + $fixA + $fixGap), $utf8)
            [System.IO.File]::WriteAllText((Join-Path $tmp 'results-20261030-103000.csv'), ($header + "`n" + $fixR), $utf8)
            [System.IO.File]::WriteAllText((Join-Path $tmp 'results-20261030-104500.csv'), ($header + "`n" + $fixA), $utf8)
            [System.IO.File]::WriteAllText((Join-Path $tmp 'notes.csv'), 'not a results file', $utf8)
            $cache = [hashtable]::Synchronized(@{})
            $res = Read-ScourgeResults -Folder $tmp -Cache $cache
            & $expect ($res.Status -eq 'ok' -and $res.Files -eq 3 -and $res.Sessions.Count -eq 2) 'folder: expected 3 files and 2 sessions'
            & $expect ($res.Rejected.Count -eq 1 -and $res.Rejected[0].Text -like 'results-20261030-101500.csv: *') 'folder: the gap should show once, with its file name'
            if ($res.Sessions.Count -eq 2) {
                & $expect ($res.Sessions[0].WasSide -eq 'R' -and $res.Sessions[0].Side -eq 'L' -and (& $near $res.Sessions[0].X[0] -20.0)) 'folder: right-side session should arrive mirrored'
                & $expect ($res.Sessions[1].Source -eq 'results-20261030-104500.csv' -and $res.Sessions[1].When -eq '2026-10-30 10:45') 'folder: the last copy of the repeat should win'
            }
            $again = Read-ScourgeResults -Folder $tmp -Cache $cache
            & $expect ($cache.Count -eq 3 -and $again.Sessions.Count -eq 2) 'folder: cached read gave a different answer'
            $skipped = Read-ScourgeResults -Folder $tmp -Skip @((Join-Path $tmp 'results-20261030-103000.csv'))
            & $expect ($skipped.Files -eq 2 -and $skipped.Sessions.Count -eq 1) 'folder: Skip should leave a file out'
            $writer = New-Object System.IO.StreamWriter((Join-Path $tmp 'results-20261030-110000.csv'), $false, $utf8)
            $writer.WriteLine($header)
            $writer.WriteLine('SCOURGE,BEGIN,autopath,1;run;L;5;build-1,')
            $writer.Flush()
            $open = Read-ScourgeResults -Folder $tmp
            & $expect ($open.Unreadable -eq 0 -and $open.Files -eq 4) 'folder: a file that is still open should be readable'
            $bigPath = Join-Path $tmp 'results-20261030-120000.csv'
            $bigStream = [System.IO.File]::Create($bigPath)
            try { $bigStream.SetLength(51MB) } finally { $bigStream.Dispose() }
            $big = Read-ScourgeResults -Folder $tmp
            & $expect ($big.Unreadable -eq 1 -and (@($big.Rejected | Where-Object { $_.Text -like 'results-20261030-120000.csv: skipped*50 MB*' }).Count -eq 1)) 'folder: a file over 50 MB should be skipped and reported'
            $nothing = Read-ScourgeResults -Folder (Join-Path $tmp 'missing')
            & $expect ($nothing.Status -eq 'ok' -and $nothing.Sessions.Count -eq 0) 'folder: a missing folder should read as empty'
        } finally {
            if ($null -ne $writer) { $writer.Dispose() }
            Remove-Item -Path $tmp -Recurse -Force -ErrorAction SilentlyContinue
        }
    } catch {
        [void]$mapFails.Add('route map check threw: ' + $_.Exception.Message)
    }
    if ($mapFails.Count -eq 0) {
        Write-Host '  Route Map reader and math: OK'
    } else {
        foreach ($mf in $mapFails) { $failures.Add('route map: ' + $mf) }
        Write-Host ('  Route Map reader and math: FAIL (' + ($mapFails -join '; ') + ')')
    }

    # 0b. Route Map cloud data, recording counts, and the clean stop. No real network is used:
    #     the round trip talks to a small listener on this computer's loopback address.
    $cloudFails = New-Object System.Collections.Generic.List[string]
    $expectC = { param($ok, $what) if (-not $ok) { [void]$cloudFails.Add($what) } }
    $savedCloud = $script:Cloud.Clone()
    $savedSettings = $script:SettingsPath
    $cloudJson = (@(
        '{"ok":true,',
        '"sim":{"schema":1,"tag":"build-70-abc1234","build":70,"commit":"abc1234","generated":"2026-10-30T23:00:00Z","assumptions":"sample","routes":[',
        '{"id":"awp-L","slot":null,"name":"AWP","side":"L","total_ms":2000,"samples":[{"t":0,"x":8,"y":-61.6,"h":0},{"t":1000,"x":10.5,"y":-35,"h":4.3},{"t":2000,"x":20.4,"y":-38.3,"h":146}],"events":[]},',
        '{"id":"awp-R","slot":null,"name":"AWP","side":"R","total_ms":2000,"samples":[{"t":0,"x":8,"y":-61.6,"h":0},{"t":1000,"x":10.5,"y":-35,"h":4.3},{"t":2000,"x":20.4,"y":-38.3,"h":146}],"events":[]},',
        '{"id":"taught-A-L","slot":"A","name":"Taught A","side":"L","total_ms":1000,"samples":[{"t":0,"x":8,"y":-61.6,"h":0},{"t":1000,"x":30,"y":-52,"h":45}],"events":[]}]},',
        '"sim_is_latest":false,',
        '"recorded":{"time_unit":"ms","field":{},',
        '"routes":[{"slot":"A","start":{"kind":"pose","x":8,"y":-61.6,"theta":0},"steps":[],"checks":{},"waypoints":[{"x":10,"y":-35,"heading":4.3,"step":1},{"x":20.4,"y":-38.3,"heading":146,"step":5}]}],',
        '"sessions":[',
        '{"id":"results-20261029-163000","kind":"teach_open","side":"L","when":"2026-10-29 16:30","build":"build-70","for_slot":"A","samples":[{"t":0,"x":8,"y":-61.6,"h":0},{"t":50,"x":9,"y":-55,"h":10},{"t":150,"x":11,"y":-48,"h":45}],"marks":[{"t":100,"type":"drop","x":10,"y":-50,"h":45,"lift":300}],"events":[]},',
        '{"id":"results-20261030-101500","kind":"run","side":"R","when":"2026-10-30 10:15","build":"build-70-A","for_slot":"A","samples":[{"t":0,"x":0,"y":0,"h":0},{"t":1200,"x":-5,"y":10,"h":90}],"marks":[],"events":[{"t":900,"step":0,"type":"drive","tx":10,"ty":20,"th":0,"x":13,"y":24,"h":5,"ok":true},{"t":1100,"step":1,"type":"turn","tx":0,"ty":0,"th":10,"x":0,"y":0,"h":350,"ok":false}]}]},',
        '"recorded_updated":"2026-10-30T23:01:00Z"}') -join '')
    try {
        # Parsing: numbers, sides, keys, rows, and the ok flag.
        $cp = ConvertFrom-CloudMap $cloudJson
        & $expectC ($cp.Status -eq 'ok') 'cloud: a good answer was not accepted'
        if ($cp.Status -eq 'ok') {
            & $expectC (($null -ne $cp.Sim) -and $cp.Sim.Build -eq 70 -and $cp.Sim.Tag -eq 'build-70-abc1234' -and $cp.Sim.Routes.Count -eq 3 -and (-not $cp.SimIsLatest)) 'cloud: sim header wrong'
            if ($cp.Sim.Routes.Count -eq 3) {
                $r0 = $cp.Sim.Routes[0]
                & $expectC ($r0.Key -eq 'AWP' -and $r0.Side -eq 'L' -and $r0.T.Length -eq 3) 'cloud: AWP left route wrong'
                & $expectC ((& $near $r0.X[0] 8.0) -and (& $near $r0.Y[0] -61.6) -and (& $near $r0.T[1] 1.0) -and (& $near $r0.H[2] 146.0) -and (& $near $r0.Y[1] -35.0)) 'cloud: sim numbers wrong (milliseconds should become seconds)'
                & $expectC ($cp.Sim.Routes[1].Side -eq 'R' -and (& $near $cp.Sim.Routes[1].X[0] 8.0) -and (& $near $cp.Sim.Routes[1].Y[0] -61.6)) 'cloud: AWP right route should arrive in the left frame, equal to the left one'
                & $expectC ($cp.Sim.Routes[2].Key -eq 'A') 'cloud: taught route key should be its slot'
            }
            & $expectC (($null -ne $cp.Recorded) -and $cp.Recorded.Routes.Count -eq 1 -and $cp.Recorded.Sessions.Count -eq 2) 'cloud: recorded counts wrong'
            if ($null -ne $cp.Recorded -and $cp.Recorded.Routes.Count -eq 1) {
                $rr0 = $cp.Recorded.Routes[0]
                & $expectC ($rr0.Slot -eq 'A' -and $rr0.HasStart -and (& $near $rr0.StartX 8.0) -and $rr0.Wp.Count -eq 2 -and $rr0.Wp[1].Step -eq 5 -and (& $near $rr0.Wp[0].H 4.3)) 'cloud: recorded route wrong'
            }
            if ($null -ne $cp.Recorded -and $cp.Recorded.Sessions.Count -eq 2) {
                $c0 = $cp.Recorded.Sessions[0]
                $c1 = $cp.Recorded.Sessions[1]
                & $expectC ($c0.Kind -eq 'teach_open' -and $c0.WasSide -eq 'L' -and $c0.Rows -eq 4 -and $c0.ForSlot -eq 'A' -and $c0.Source -eq 'cloud' -and $c0.T.Length -eq 3) 'cloud: teach session fields wrong'
                & $expectC ((& $near $c0.T[2] 0.15) -and (& $near $c0.X[1] 9.0) -and $c0.Marks.Count -eq 1 -and $c0.Marks[0].Type -eq 'drop' -and $c0.Marks[0].Lift -eq 300 -and (& $near $c0.Marks[0].T 0.1)) 'cloud: teach numbers wrong'
                & $expectC ($c1.WasSide -eq 'R' -and $c1.Side -eq 'L' -and $c1.Events.Count -eq 2 -and $c1.Events[0].Ok -eq 1 -and $c1.Events[1].Ok -eq 0 -and $c1.Events[0].Step -eq 0 -and $c1.Events[1].Step -eq 1) 'cloud: run events wrong (ok true/false should be 1/0)'
                & $expectC ($c0.Fingerprint -ne $c1.Fingerprint) 'cloud: two sessions share a fingerprint'
                $mrow = @(Get-MissRows $c1)
                & $expectC ($mrow.Count -eq 2 -and ([math]::Round($mrow[0].Miss, 2) -eq 5.00)) 'cloud: a cloud run should give the same 3-4-5 miss as a local one'
            }
        }
        $cn = ConvertFrom-CloudMap '{"ok":true,"sim":null,"recorded":null}'
        & $expectC ($cn.Status -eq 'ok' -and $null -eq $cn.Sim -and $null -eq $cn.Recorded) 'cloud: null sim and recorded should read as none'
        & $expectC ((ConvertFrom-CloudMap 'not json').Status -eq 'error') 'cloud: bad JSON should be an error'
        & $expectC ((ConvertFrom-CloudMap '{"ok":false,"error":"wrong team code"}').Status -eq 'error') 'cloud: ok false should be an error'
        & $expectC ((ConvertFrom-CloudMap '[1,2]').Status -eq 'error') 'cloud: a list should be an error'
        $guess = ConvertFrom-CloudMap '{"ok":true,"recorded":{"routes":[],"sessions":[{"id":"a","kind":"run","side":"L","samples":[{"t":0,"x":0,"y":0,"h":0},{"t":1500,"x":1,"y":1,"h":0}]},{"id":"b","kind":"run","side":"L","samples":[{"t":0,"x":0,"y":0,"h":0},{"t":2,"x":1,"y":1,"h":0}]}]}}'
        & $expectC ($guess.Status -eq 'ok' -and (& $near $guess.Recorded.Sessions[0].T[1] 1.5) -and (& $near $guess.Recorded.Sessions[1].T[1] 2.0)) 'cloud: times without a unit: 1500 is ms, 2 is seconds'
        & $expectC ((Get-MapCloudUrl 'https://x.example.workers.dev/results') -eq 'https://x.example.workers.dev/map' -and (Get-MapCloudUrl 'https://x.example.workers.dev/results/') -eq 'https://x.example.workers.dev/map' -and (Get-MapCloudUrl 'https://x.example.workers.dev') -eq 'https://x.example.workers.dev/map' -and (Get-MapCloudUrl '') -eq '') 'cloud: relay base from results_url wrong'

        # The same recording from a results file and from the cloud shows once.
        $loc = ConvertTo-LeftFrame (ConvertFrom-ScourgeWire $fixA).Sessions[0]
        $loc.Source = 'x.csv'; $loc.When = '2026-10-29 16:30'; $loc.Order = 'x.csv#000'
        if ($cp.Status -eq 'ok' -and $cp.Recorded.Sessions.Count -eq 2) {
            & $expectC ((Get-SessionDedupeKey $loc) -eq (Get-SessionDedupeKey $cp.Recorded.Sessions[0])) 'cloud: the same recording should have the same dedupe key'
            & $expectC ((Get-SessionDedupeKey $loc) -ne (Get-SessionDedupeKey $cp.Recorded.Sessions[1])) 'cloud: different recordings should not share a dedupe key'
            $merged = @(Merge-MapSessions @($loc) $cp.Recorded.Sessions)
            & $expectC ($merged.Count -eq 2 -and @($merged | Where-Object { $_.Source -eq 'x.csv' }).Count -eq 1 -and @($merged | Where-Object { $_.Kind -eq 'run' }).Count -eq 1) 'cloud: merge should drop the duplicate and keep the local copy'
            & $expectC (@(Merge-MapSessions @($loc) @()).Count -eq 1) 'cloud: merge with no cloud sessions should return the local ones'
        }

        # Team code: saved encrypted, read back, cleared.
        $codeFile = Join-Path ([System.IO.Path]::GetTempPath()) ('scourge-settings-' + [Guid]::NewGuid().ToString('N') + '\settings.json')
        $script:SettingsPath = $codeFile
        try {
            & $expectC ((Read-TeamCode) -eq '') 'team code: none saved should read as empty'
            Save-TeamCode 'sample-code-123'
            & $expectC ((Read-TeamCode) -eq 'sample-code-123') 'team code: did not read back'
            [System.IO.File]::WriteAllText($codeFile, '{"team_code":"oldvalue","session":"x"}', (New-Object System.Text.UTF8Encoding($false)))
            Save-TeamCode 'sample-code-123'
            & $expectC ((-not ([System.IO.File]::ReadAllText($codeFile) -match 'team_code')) -and ((Read-TeamCode) -eq 'sample-code-123')) 'session token: saving must drop an old team_code value and keep the session'
            & $expectC ((Test-Path -LiteralPath $codeFile) -and -not ([System.IO.File]::ReadAllText($codeFile).Contains('sample-code-123'))) 'team code: the file must not hold the code in plain text'
            Clear-TeamCode
            & $expectC ((Read-TeamCode) -eq '') 'team code: clearing did not work'
        } finally {
            $script:SettingsPath = $savedSettings
            Remove-Item -LiteralPath (Split-Path $codeFile -Parent) -Recurse -Force -ErrorAction SilentlyContinue
        }

        # Notes under the picker, for each state.
        $script:Cloud.Code = ''; $script:Cloud.Unauthorized = $false; $script:Cloud.Data = $null
        & $expectC ((Get-CloudNote) -like 'The team password is needed*') 'note: no code should ask for it'
        $script:Cloud.Unauthorized = $true
        & $expectC ((Get-CloudNote) -like 'The team password was not accepted*') 'note: a refused code should say so'
        $script:Cloud.Unauthorized = $false; $script:Cloud.Code = 'x'; $script:Cloud.Offline = $true
        & $expectC ((Get-CloudNote) -like 'Offline. No saved route data*') 'note: offline with no copy'
        Set-CloudData $cp '2026-10-30T23:05:00Z'
        & $expectC ((Get-CloudNote) -like 'Offline, showing data from *') 'note: offline with a saved copy'
        $script:Cloud.Offline = $false
        & $expectC ((Get-MapEmptyText) -like 'No prediction for this build yet.*Get the latest build, then Refresh.') 'note: empty-field text'
        & $expectC ((Get-PredictedLabel) -eq 'Build 70, predicted from the code, not a real run') 'note: predicted label'

        # Counting while recording: rows are rows, not tests.
        $rec = New-RecordState
        & $expectC ((Get-RecordStatusText $rec) -eq 'Recorded 0 values from 0 tests') 'record: empty status'
        Add-RecordLine $rec 'SCOURGE,BEGIN,autopath,1;teach_open;L;4;b,'
        & $expectC ($rec.Open -and $rec.Expected -eq 4 -and (Get-RecordStatusText $rec) -eq 'Recording: 0 of 4 rows') 'record: BEGIN should open a 4-row recording'
        Add-RecordLine $rec 'SCOURGE,AP,0,0;800;-6160;0;0;0;0;0;0,'
        Add-RecordLine $rec 'SCOURGE,AP,1,50;900;-5500;1000;0;0;0;0;0,'
        Add-RecordLine $rec 'SCOURGE,AP,1,50;900;-5500;1000;0;0;0;0;0,'
        Add-RecordLine $rec 'SCOURGE,AM,2,100;drop;1000;-5000;4500;300;0;0,'
        & $expectC ((Get-RecordStatusText $rec) -eq 'Recording: 3 of 4 rows' -and $rec.Values -eq 0 -and $rec.Tests.Count -eq 0) 'record: a repeated row is not counted twice, and rows are not tests'
        Add-RecordLine $rec 'SCOURGE,AP,3,150;1100;-4800;4500;0;0;0;0;0'
        & $expectC ($rec.Seen -eq 3) 'record: a row cut short (no trailing comma) must not count'
        Add-RecordLine $rec 'SCOURGE,AP,3,150;1100;-4800;4500;0;0;0;0;0,'
        Add-RecordLine $rec 'SCOURGE,END,autopath,4,'
        & $expectC ((-not $rec.Open) -and $rec.Full -eq 1 -and (Get-RecordStatusText $rec) -eq 'Got the full recording. Click Send Results.') 'record: a whole recording'
        # AL rows: counted once per number as sensor rows, never as values, tests or recording rows.
        $rec = New-RecordState
        Add-RecordLine $rec 'SCOURGE,AL,0,600;12;S;-41;7;120;95;UR-?;2;4;312;9999;845;1020;18000;18010;18022;18035,'
        & $expectC (($rec.SensorRows -eq 0) -and ($rec.Values -eq 0) -and (-not $rec.Orphan) -and ($rec.Begun -eq 0)) 'record: an AL row with no recording open is ignored'
        Add-RecordLine $rec 'SCOURGE,BEGIN,autopath,1;run;L;2;b,'
        Add-RecordLine $rec 'SCOURGE,AP,0,0;0;0;0;0;0;0;0;0,'
        & $expectC ((Get-RecordStatusText $rec) -eq 'Recording: 1 of 2 rows') 'record: with no sensor rows the status wording is unchanged'
        Add-RecordLine $rec 'SCOURGE,AL,0,600;12;S;-41;7;120;95;UR-?;2;4;312;9999;845;1020;18000;18010;18022;18035,'
        Add-RecordLine $rec 'SCOURGE,AL,0,999;12;S;-41;7;120;95;UR-?;2;4;312;9999;845;1020;18000;18010;18022;18035,'
        Add-RecordLine $rec 'SCOURGE,AL,1,650;16;A;-40;8;110;90;UR-?;1;4;310;9999;840;1020;2147483647;-5;0;7,'
        Add-RecordLine $rec 'SCOURGE,AL,2,700;20;S;-41;7;120;95;UR-X;2;4;312;9999;845;1020;18000;18010;18022;18035,'
        Add-RecordLine $rec 'SCOURGE,AL,3,700;20;Q;-41;7;120;95;UR-?;2;4;312;9999;845;1020;18000;18010;18022;18035,'
        Add-RecordLine $rec 'SCOURGE,AL,4,700;20;S;-41;7;120;95;UR-?;2;4;312;9999;845;1020,'
        Add-RecordLine $rec 'SCOURGE,AL,5,700;-1;S;-41;7;120;95;UR-?;2;4;312;9999;845;1020;18000;18010;18022;18035,'
        Add-RecordLine $rec 'SCOURGE,AL,6,700;20;S;-41;7;120;95;UR-?;2;4;312;9999;845;1020;18000;18010;18022;18035'
        & $expectC (($rec.SensorRows -eq 2) -and ($rec.Seen -eq 1) -and ($rec.Values -eq 0) -and ($rec.Tests.Count -eq 0) -and (-not $rec.Orphan)) 'record: AL rows count once per number, malformed ones are ignored, and they are not values or tests'
        & $expectC ((Get-RecordStatusText $rec) -eq 'Recording: 1 of 2 rows + 2 sensor rows') 'record: sensor rows are appended to the live status'
        Add-RecordLine $rec 'SCOURGE,AP,1,50;0;0;0;0;0;0;0;0,'
        Add-RecordLine $rec 'SCOURGE,END,autopath,2,'
        & $expectC ($rec.Full -eq 1 -and $rec.Cut -eq 0 -and $rec.Values -eq 0 -and $rec.SensorRows -eq 2 -and (Get-RecordStatusText $rec) -eq 'Got the full recording. Click Send Results.') 'record: AL rows must not change whether the recording is whole'
        Add-RecordLine $rec 'SCOURGE,AL,9,700;20;S;-41;7;120;95;UR-?;2;4;312;9999;845;1020;18000;18010;18022;18035,'
        & $expectC ($rec.SensorRows -eq 2) 'record: an AL row after END is ignored and the last recording is still described'
        Add-RecordLine $rec 'SCOURGE,BEGIN,autopath,1;run;L;2;b,'
        & $expectC ($rec.SensorRows -eq 0) 'record: a new BEGIN resets the sensor row count'
        # AD rows: counted once per number as driver rows, never as values, tests or recording rows.
        $adRow = '1500;30;127;-12;64;0;2049;127;64;600;-580;2400;2380;-9050;-1;1;127'
        $rec = New-RecordState
        Add-RecordLine $rec ('SCOURGE,AD,0,' + $adRow + ',')
        & $expectC (($rec.DriverRows -eq 0) -and ($rec.Values -eq 0) -and (-not $rec.Orphan) -and ($rec.Begun -eq 0)) 'record: an AD row with no recording open is ignored'
        Add-RecordLine $rec 'SCOURGE,BEGIN,autopath,1;driver;L;2;Rec driver,'
        Add-RecordLine $rec 'SCOURGE,AP,0,0;0;0;0;0;0;0;0;0,'
        Add-RecordLine $rec 'SCOURGE,AD,0,1500;30;127;-12;64;0;2049;127;64;600;-580;2400;2380;-9050;-1;1;127,'
        Add-RecordLine $rec 'SCOURGE,AD,0,9999;30;127;-12;64;0;2049;127;64;600;-580;2400;2380;-9050;-1;1;127,'
        & $expectC ((Get-RecordStatusText $rec) -eq 'Recording: 1 of 2 rows + 1 driver rows') 'record: driver rows with no sensor rows read naturally'
        Add-RecordLine $rec 'SCOURGE,AL,0,600;12;S;-41;7;120;95;UR-?;2;4;312;9999;845;1020;18000;18010;18022;18035,'
        Add-RecordLine $rec 'SCOURGE,AD,1,1550;31;-127;127;-127;127;4095;-127;127;-2147483648;2147483647;0;0;0;-1;0;-127,'
        Add-RecordLine $rec 'SCOURGE,AD,2,1600;32;127;-12;64;0;2049;127;64;600;-580;2400;2380;-9050;-1;1,'
        Add-RecordLine $rec 'SCOURGE,AD,3,1600;32;127;-12;64;0;2049;127;64;600;-580;2400;2380;-9050;-1;1;127;5,'
        Add-RecordLine $rec 'SCOURGE,AD,4,1650;-1;127;-12;64;0;2049;127;64;600;-580;2400;2380;-9050;-1;1;127,'
        Add-RecordLine $rec 'SCOURGE,AD,5,1700;33;127;-12;64;0;x;127;64;600;-580;2400;2380;-9050;-1;1;127,'
        Add-RecordLine $rec 'SCOURGE,AD,6,1750;34;127;-12;64;0;2147483649;127;64;600;-580;2400;2380;-9050;-1;1;127,'
        Add-RecordLine $rec 'SCOURGE,AD,-1,1800;35;127;-12;64;0;2049;127;64;600;-580;2400;2380;-9050;-1;1;127,'
        Add-RecordLine $rec 'SCOURGE,AD,7,1850;36;127;-12;64;0;2049;127;64;600;-580;2400;2380;-9050;-1;1;127'
        & $expectC (($rec.DriverRows -eq 2) -and ($rec.SensorRows -eq 1) -and ($rec.Seen -eq 1) -and ($rec.Values -eq 0) -and ($rec.Tests.Count -eq 0) -and (-not $rec.Orphan)) 'record: AD rows count once per number, malformed ones are ignored, and they are not values or tests'
        & $expectC ((Get-RecordStatusText $rec) -eq 'Recording: 1 of 2 rows + 1 sensor rows + 2 driver rows') 'record: sensor rows, then driver rows, are appended to the live status'
        Add-RecordLine $rec 'SCOURGE,AP,1,50;0;0;0;0;0;0;0;0,'
        Add-RecordLine $rec 'SCOURGE,END,autopath,2,'
        & $expectC ($rec.Full -eq 1 -and $rec.Cut -eq 0 -and $rec.Values -eq 0 -and $rec.DriverRows -eq 2 -and (Get-RecordStatusText $rec) -eq 'Got the full recording. Click Send Results.') 'record: AD rows must not change whether the recording is whole'
        Add-RecordLine $rec ('SCOURGE,AD,9,' + $adRow + ',')
        & $expectC ($rec.DriverRows -eq 2) 'record: an AD row after END is ignored'
        Add-RecordLine $rec 'SCOURGE,BEGIN,autopath,1;driver;L;2;Rec driver,'
        & $expectC (($rec.DriverRows -eq 0) -and ($rec.SensorRows -eq 0)) 'record: a new BEGIN resets the driver row count'
        $rec = New-RecordState
        Add-RecordLine $rec 'SCOURGE,BEGIN,autopath,1;run;L;4;b,'
        Add-RecordLine $rec 'SCOURGE,AP,0,0;0;0;0;0;0;0;0;0,'
        Add-RecordLine $rec 'SCOURGE,AP,1,50;0;0;0;0;0;0;0;0,'
        Add-RecordLine $rec 'SCOURGE,END,autopath,4,'
        & $expectC ($rec.Cut -eq 1 -and $rec.Full -eq 0 -and (Get-RecordStatusText $rec) -eq 'That recording was cut off. Press X on the controller again.') 'record: END that arrives short is cut off'
        $rec = New-RecordState
        Add-RecordLine $rec 'SCOURGE,BEGIN,autopath,1;run;L;4;b,'
        Add-RecordLine $rec 'SCOURGE,AP,0,0;0;0;0;0;0;0;0;0,'
        Close-RecordState $rec
        & $expectC ($rec.Cut -eq 1 -and (-not $rec.Open) -and (Get-RecordStatusText $rec) -like 'That recording was cut off*') 'record: Stop between BEGIN and END is cut off'
        $rec = New-RecordState
        Add-RecordLine $rec 'SCOURGE,BEGIN,autopath,1;run;L;2;b,'
        Add-RecordLine $rec 'SCOURGE,AP,0,0;0;0;0;0;0;0;0;0,'
        Add-RecordLine $rec 'SCOURGE,BEGIN,autopath,1;run;L;2;b,'
        & $expectC ($rec.Cut -eq 1 -and $rec.Open -and $rec.Seen -eq 0 -and $rec.Begun -eq 2) 'record: a new BEGIN with the last one still open cuts the last one off'
        $rec = New-RecordState
        Add-RecordLine $rec 'SCOURGE,drive,speed,1.5,in,'
        Add-RecordLine $rec 'SCOURGE,drive,accel,2.5,in,'
        Add-RecordLine $rec 'SCOURGE,lift,range,3,in,'
        Add-RecordLine $rec 'SCOURGE,HELLO,x,y,'
        & $expectC ((Get-RecordStatusText $rec) -eq 'Recorded 3 values from 2 tests') 'record: tester wording must not change'

        # Plugged-in devices, from sample "pros lsusb" output.
        $hdr = "VEX EDR V5 System Ports:`n"
        $brainLine = "COM3 - VEX Robotics V5 Brain - 1234 (COM3)`n"
        $ctrlLine = "COM4 - VEX Robotics V5 Controller - 5678 (COM4)`n"
        $tail = 'There are no connected VEX EDR V5 User Ports'
        & $expectC ((Get-BrainState ($hdr + $brainLine + $tail)) -eq 'brain') 'usb: a brain alone'
        & $expectC ((Get-BrainState ($hdr + $ctrlLine + $tail)) -eq 'controller') 'usb: a controller alone'
        & $expectC ((Get-BrainState ($hdr + $brainLine + $ctrlLine + $tail)) -eq 'both') 'usb: a brain and a controller together'
        & $expectC ((Get-BrainState ($hdr + $brainLine + $brainLine + $tail)) -eq 'multiple') 'usb: two brains'
        & $expectC ((Get-BrainState $tail) -eq 'none') 'usb: nothing plugged in'

        # A whole route recording, a cut-off one, and tester text, as they sit in a results file.
        & $expectC ((Get-AutopathFileState $fixA) -eq 'complete') 'file state: a whole recording'
        & $expectC ((Get-AutopathFileState $fixCut) -eq 'cutoff') 'file state: only a cut-off copy'
        & $expectC ((Get-AutopathFileState ($fixCut + $fixA)) -eq 'complete') 'file state: a cut-off copy and a whole one'
        & $expectC ((Get-AutopathFileState "SCOURGE,drive,speed,1.5,in,`n") -eq 'none') 'file state: tester results only'

        # What Send says after a good send, for each answer the service can give.
        & $expectC ((Get-SendDoneMessage 'complete' $true '#5').Text -eq 'Sent. It shows on the Route Map in about a minute.') 'send message: on the map'
        & $expectC ((Get-SendDoneMessage 'complete' $null '#5').Text -eq 'Sent. It shows on the Route Map in about a minute.') 'send message: an older service says nothing about the map'
        $noCode = Get-SendDoneMessage 'complete' $false '#5'
        & $expectC ($noCode.Text -eq "Sent, but it won't show on the Route Map. Click Change team password, enter it again, then send again." -and $noCode.Kind -eq 'error') 'send message: a whole recording that is not on the map'
        & $expectC ((Get-SendDoneMessage 'none' $false '#5').Text -eq 'Results sent to the programmer (issue #5).') 'send message: tester results do not mention the map'
        & $expectC ((Get-SendDoneMessage 'cutoff' $false '#5').Text -like 'Sent, but that recording was cut off*') 'send message: a cut-off recording'

        # Which file Send uses after a recording finishes.
        $outDir = Join-Path ([System.IO.Path]::GetTempPath()) ('scourge-outcome-' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $outDir -Force | Out-Null
        try {
            $earlier = Join-Path $outDir 'results-20261030-090000.csv'
            [System.IO.File]::WriteAllText($earlier, "kind,test,key,value,unit`nSCOURGE,drive,speed,1.5,in,`n")
            $newPath = Join-Path $outDir 'results-20261030-100000.csv'
            $goodRec = New-RecordState
            Add-RecordLine $goodRec 'SCOURGE,BEGIN,autopath,1;run;L;1;b,'
            Add-RecordLine $goodRec 'SCOURGE,AP,0,0;0;0;0;0;0;0;0;0,'
            Add-RecordLine $goodRec 'SCOURGE,END,autopath,1,'
            $cutRec = New-RecordState
            Add-RecordLine $cutRec 'SCOURGE,BEGIN,autopath,1;run;L;3;b,'
            Add-RecordLine $cutRec 'SCOURGE,AP,0,0;0;0;0;0;0;0;0;0,'
            Close-RecordState $cutRec
            $emptyRec = New-RecordState
            $orphanRec = New-RecordState
            Add-RecordLine $orphanRec 'SCOURGE,AP,3,0;0;0;0;0;0;0;0;0,'
            Add-RecordLine $orphanRec 'SCOURGE,END,autopath,4,'
            $o = Get-RecordOutcome -Rec $orphanRec -PrevSendPath $earlier -NewPath $newPath -NewHasContent $true
            & $expectC ((-not $o.UseNew) -and $o.Kind -eq 'error' -and $o.Message -like 'That recording was cut off.*results-20261030-090000.csv*') 'outcome: a file of rows with no BEGIN must not replace a good earlier file'
            $o = Get-RecordOutcome -Rec $goodRec -PrevSendPath $earlier -NewPath $newPath -NewHasContent $true
            & $expectC ($o.UseNew -and $o.Kind -eq 'success' -and $o.Message -like 'Got the full recording. Click Send Results.*') 'outcome: a whole recording becomes the file Send uses'
            $o = Get-RecordOutcome -Rec $cutRec -PrevSendPath $earlier -NewPath $newPath -NewHasContent $true
            & $expectC ((-not $o.UseNew) -and $o.Kind -eq 'error' -and $o.Message -like 'That recording was cut off. Press X on the controller again.*results-20261030-090000.csv*') 'outcome: a cut-off recording keeps the earlier file and names it'
            $o = Get-RecordOutcome -Rec $emptyRec -PrevSendPath $earlier -NewPath $newPath -NewHasContent $false
            & $expectC ((-not $o.UseNew) -and $o.Kind -eq 'error' -and $o.Message -like 'Nothing was recorded.*results-20261030-090000.csv*') 'outcome: an empty recording keeps the earlier file and names it'
            $o = Get-RecordOutcome -Rec $cutRec -PrevSendPath '' -NewPath $newPath -NewHasContent $true
            & $expectC ($o.UseNew -and $o.Kind -eq 'error' -and $o.Message -eq 'That recording was cut off. Press X on the controller again.') 'outcome: with no earlier file, the cut-off one is all there is'
            $tester = New-RecordState
            Add-RecordLine $tester 'SCOURGE,drive,speed,1.5,in,'
            $o = Get-RecordOutcome -Rec $tester -PrevSendPath $earlier -NewPath $newPath -NewHasContent $true
            & $expectC ($o.UseNew -and $o.Kind -eq 'success' -and $o.Message -eq ('Results saved to ' + $newPath)) 'outcome: tester results are saved and used'
        } finally {
            Remove-Item -LiteralPath $outDir -Recurse -Force -ErrorAction SilentlyContinue
        }

        # Rows or an END with no BEGIN (the radio attached late) are a cut-off recording.
        $rec = New-RecordState
        Add-RecordLine $rec 'SCOURGE,AP,5,0;0;0;0;0;0;0;0;0,'
        Add-RecordLine $rec 'SCOURGE,AP,6,50;0;0;0;0;0;0;0;0,'
        & $expectC ($rec.Orphan -and $rec.Last -eq 'cut' -and $rec.Seen -eq 0 -and (Get-RecordStatusText $rec) -eq 'That recording was cut off. Press X on the controller again.') 'record: rows with no BEGIN are a cut-off recording'
        $rec = New-RecordState
        Add-RecordLine $rec 'SCOURGE,END,autopath,4,'
        & $expectC ($rec.Orphan -and $rec.Last -eq 'cut' -and (Get-RecordStatusText $rec) -like 'That recording was cut off*') 'record: an END with no BEGIN is a cut-off recording'
        $rec = New-RecordState
        Add-RecordLine $rec 'SCOURGE,AP,5,0;0;0;0;0;0;0;0;0,'
        Add-RecordLine $rec 'SCOURGE,BEGIN,autopath,1;run;L;1;b,'
        Add-RecordLine $rec 'SCOURGE,AP,0,0;0;0;0;0;0;0;0;0,'
        Add-RecordLine $rec 'SCOURGE,END,autopath,1,'
        Add-RecordLine $rec 'SCOURGE,AP,9,0;0;0;0;0;0;0;0;0,'
        & $expectC ($rec.Full -eq 1 -and $rec.Last -eq 'full') 'record: a whole recording stays whole when a stray row comes before or after it'

        # Recording through a stand-in for pros.exe (a .cmd file that prints lines), no robot needed.
        $fake = Join-Path ([System.IO.Path]::GetTempPath()) ('scourge-fake-pros-' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $fake -Force | Out-Null
        try {
            $dataLines = @('pros starting up', 'SCOURGE,BEGIN,autopath,1;teach_open;L;2;b,', 'SCOURGE,AP,0,0;0;0;0;0;0;0;0;0,', 'SCOURGE,AP,1,50;100;0;0;0;0;0;0;0,', 'SCOURGE,END,autopath,2,')
            [System.IO.File]::WriteAllLines((Join-Path $fake 'data.txt'), $dataLines)
            [System.IO.File]::WriteAllLines((Join-Path $fake 'ok.cmd'), @('@echo off', 'type "%~dp0data.txt"', 'exit /b 0'))
            [System.IO.File]::WriteAllLines((Join-Path $fake 'late.cmd'), @('@echo off', 'if exist "%~dp0ran.flag" goto second', 'echo x> "%~dp0ran.flag"', 'exit /b 1', ':second', 'type "%~dp0data.txt"', 'exit /b 0'))
            [System.IO.File]::WriteAllLines((Join-Path $fake 'bad.cmd'), @('@echo off', 'echo no brain 1>&2', 'exit /b 1'))
            $newSync = { [hashtable]::Synchronized(@{ Log = (New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'); Procs = [hashtable]::Synchronized(@{}); RecordStop = $false; RecordNote = ''; Rec = (New-RecordState) }) }
            $ts = & $newSync
            $out1 = Join-Path $fake 'out1.csv'
            $rr = Invoke-ProsRecording -ProsExe (Join-Path $fake 'ok.cmd') -WorkDir $fake -FilePath $out1 -Sync $ts -ScriptPath $PSCommandPath
            $got = @([System.IO.File]::ReadAllLines($out1))
            & $expectC ($rr.Status -eq 'stopped' -and $got.Count -eq 5 -and $got[0] -eq 'kind,test,key,value,unit' -and $got[1] -like 'SCOURGE,BEGIN,autopath*' -and $got[4] -eq 'SCOURGE,END,autopath,2,') 'recording: lines were not written to the file as expected'
            & $expectC ($ts.Rec.Full -eq 1 -and $ts.Rec.Last -eq 'full') 'recording: the stand-in terminal sent a whole recording'
            $ts = & $newSync
            $out2 = Join-Path $fake 'out2.csv'
            $rr = Invoke-ProsRecording -ProsExe (Join-Path $fake 'late.cmd') -WorkDir $fake -FilePath $out2 -Sync $ts -Retry $true -RetrySec 20 -ScriptPath $PSCommandPath
            & $expectC ($rr.Status -eq 'stopped' -and $rr.Attempts -eq 2 -and $ts.Rec.Full -eq 1 -and $ts.RecordNote -eq '') 'recording: a controller terminal that quits early should be launched again once'
            $ts = & $newSync
            $rr = Invoke-ProsRecording -ProsExe (Join-Path $fake 'bad.cmd') -WorkDir $fake -FilePath (Join-Path $fake 'out3.csv') -Sync $ts
            & $expectC ($rr.Status -eq 'error' -and $rr.Attempts -eq 1 -and $rr.Error -like '*no brain*') 'recording: without Retry a failing terminal is reported once'
        } finally {
            Remove-Item -LiteralPath $fake -Recurse -Force -ErrorAction SilentlyContinue
        }

        # The real network code, against a listener on this computer.
        $listener = $null
        $netDir = Join-Path ([System.IO.Path]::GetTempPath()) ('scourge-net-' + [Guid]::NewGuid().ToString('N'))
        try {
            $port = Get-Random -Minimum 49200 -Maximum 64900
            $prefix = 'http://127.0.0.1:' + $port + '/'
            try {
                $listener = New-Object System.Net.HttpListener
                $listener.Prefixes.Add($prefix)
                $listener.Start()
            } catch { $listener = $null }
            if ($null -eq $listener) {
                Write-Host '  (map round trip skipped: a listener could not start here)'
            } else {
                $cachePath = Join-Path $netDir 'map-cloud.json'
                $oneCall = {
                    param([string]$Build, [string]$Code, [int]$Status, [string]$Body)
                    $ps = [powershell]::Create()
                    [void]$ps.AddScript('param($U, $B, $C, $P)' + "`n" + $SharedCode.ToString() + "`n" + 'Get-CloudMap -MapUrl $U -Build $B -Code $C -CachePath $P').AddArgument($prefix + 'map').AddArgument($Build).AddArgument($Code).AddArgument($cachePath)
                    $h = $ps.BeginInvoke()
                    $seen = @{ Code = ''; Query = ''; Got = $false }
                    $ar = $listener.BeginGetContext($null, $null)
                    if ($ar.AsyncWaitHandle.WaitOne(30000)) {
                        $ctx = $listener.EndGetContext($ar)
                        $seen.Got = $true
                        $seen.Code = [string]$ctx.Request.Headers['X-Scourge-Session']
                        $seen.Query = [string]$ctx.Request.Url.Query
                        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
                        $ctx.Response.StatusCode = $Status
                        $ctx.Response.ContentType = 'application/json'
                        $ctx.Response.ContentLength64 = $bytes.Length
                        $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
                        $ctx.Response.Close()
                    }
                    $res = $null
                    if ($h.AsyncWaitHandle.WaitOne(30000)) { $o = $ps.EndInvoke($h); if ($o.Count -gt 0) { $res = $o[$o.Count - 1] } } else { $ps.Stop() }
                    $ps.Dispose()
                    return @{ Result = $res; Seen = $seen }
                }
                $c1 = & $oneCall 'build-70-abc1234' 'sample-code-123' 200 $cloudJson
                & $expectC ($c1.Seen.Got -and $c1.Seen.Code -eq 'sample-code-123' -and $c1.Seen.Query -eq '?build=build-70-abc1234') 'network: the team code header and build query were not sent'
                & $expectC (($null -ne $c1.Result) -and $c1.Result.Status -eq 'ok' -and $c1.Result.Data.Sim.Build -eq 70 -and $c1.Result.Data.Recorded.Sessions.Count -eq 2) 'network: a good answer did not parse'
                $fromCache = Read-CloudCache -Path $cachePath
                & $expectC ($fromCache.Status -eq 'ok' -and $fromCache.Data.Sim.Build -eq 70 -and $fromCache.Fetched) 'network: the answer was not cached for offline use'
                $c2 = & $oneCall '' 'wrong' 401 '{"ok":false,"error":"wrong team code"}'
                & $expectC (($null -ne $c2.Result) -and $c2.Result.Status -eq 'unauthorized' -and $c2.Seen.Query -eq '') 'network: HTTP 401 should be reported as unauthorized (and no build query when none)'
                & $expectC ((Read-CloudCache -Path $cachePath).Status -eq 'ok') 'network: a refused code must not erase the saved copy'
                $c3 = & $oneCall 'b' 'x' 500 '{"ok":false}'
                & $expectC (($null -ne $c3.Result) -and $c3.Result.Status -eq 'error' -and $c3.Result.Error -like '*HTTP 500*') 'network: HTTP 500 should be an error'
                # Send: the session token goes in X-Scourge-Session when there is one, and on_map comes back.
                $sendCall = {
                    param([string]$Code)
                    $ps = [powershell]::Create()
                    [void]$ps.AddScript('param($Sync, $A)' + "`n" + $SharedCode.ToString() + "`n" + $SendBody.ToString()).AddArgument($null).AddArgument(@{ ResultsUrl = ($prefix + 'results'); Title = 'Robot data 2026-10-30'; Body = "Uploader x`r`n`r`nSCOURGE,drive,speed,1.5,in,"; Version = 'selftest'; Code = $Code })
                    $h = $ps.BeginInvoke()
                    $seen = @{ Code = ''; Got = $false }
                    $ar = $listener.BeginGetContext($null, $null)
                    if ($ar.AsyncWaitHandle.WaitOne(30000)) {
                        $ctx = $listener.EndGetContext($ar)
                        $seen.Got = $true
                        $seen.Code = [string]$ctx.Request.Headers['X-Scourge-Session']
                        $bytes = [System.Text.Encoding]::UTF8.GetBytes('{"ok":true,"issues":[7],"on_map":false}')
                        $ctx.Response.StatusCode = 201
                        $ctx.Response.ContentType = 'application/json'
                        $ctx.Response.ContentLength64 = $bytes.Length
                        $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
                        $ctx.Response.Close()
                    }
                    $res = $null
                    if ($h.AsyncWaitHandle.WaitOne(30000)) { $o = $ps.EndInvoke($h); if ($o.Count -gt 0) { $res = $o[$o.Count - 1] } } else { $ps.Stop() }
                    $ps.Dispose()
                    return @{ Result = $res; Seen = $seen }
                }
                $sw = & $sendCall 'sample-code-123'
                & $expectC ($sw.Seen.Got -and $sw.Seen.Code -eq 'sample-code-123') 'send: the session token was not sent in X-Scourge-Session'
                & $expectC (($null -ne $sw.Result) -and $sw.Result.Status -eq 'success' -and $sw.Result.OnMap -eq $false -and $sw.Result.Issues[0] -eq '7') 'send: on_map false was not read from the answer'
                $sn = & $sendCall ''
                & $expectC ($sn.Seen.Got -and $sn.Seen.Code -eq '') 'send: with no code the header must be left out (the relay then answers 401)'
                $listener.Stop()
                $listener = $null
                $off = Get-CloudMap -MapUrl ($prefix + 'map') -Build 'b' -Code 'x' -CachePath $cachePath
                & $expectC ($off.Status -eq 'offline') 'network: nothing listening should read as offline'
            }
        } finally {
            if ($null -ne $listener) { try { $listener.Stop() } catch { } }
            Remove-Item -LiteralPath $netDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        & $expectC ((Get-CloudMap -MapUrl 'http://example.com/map' -Build '' -Code 'x' -CachePath '').Status -eq 'error') 'network: a plain http address must be refused'

        # Clean stop. Information only: a console child that is sent Ctrl+C should close itself. The
        # real PROS terminal has not been tried; this shows whether the method works on this machine.
        $stopNote = 'not run'
        $child = $null
        try {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $psi.Arguments = '-NoProfile -Command "Write-Output ready; Start-Sleep -Seconds 60"'
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true
            $child = [System.Diagnostics.Process]::Start($psi)
            $ready = $child.StandardOutput.ReadLineAsync()
            if ($ready.Wait(30000) -and ($ready.Result -eq 'ready')) {
                $clock = [System.Diagnostics.Stopwatch]::StartNew()
                $mode = Stop-ProsProcess -Proc $child -ScriptPath $PSCommandPath
                $stopNote = $mode + ' in ' + [math]::Round($clock.Elapsed.TotalSeconds, 1) + ' s'
            } else {
                $stopNote = 'the test process did not start'
            }
        } catch {
            $stopNote = 'could not run: ' + $_.Exception.Message
        } finally {
            if (($null -ne $child) -and (-not $child.HasExited)) { try { $child.Kill() } catch { } }
        }
        Write-Host ('  Clean stop (Ctrl+C to a hidden console child): ' + $stopNote)
    } catch {
        [void]$cloudFails.Add('cloud check threw: ' + $_.Exception.Message)
    }
    $script:Cloud = $savedCloud
    $script:SettingsPath = $savedSettings
    if ($cloudFails.Count -eq 0) {
        Write-Host '  Route Map cloud data: OK'
    } else {
        foreach ($cf in $cloudFails) { $failures.Add('route map cloud: ' + $cf) }
        Write-Host ('  Route Map cloud data: FAIL (' + ($cloudFails -join '; ') + ')')
    }

    # 0c. Route Map plans: the draw tool's rules and the plan body. The expected answers
    #     are what web/map.html's own functions give for the same input, so the relay gets
    #     the same plan from either. The send talks to a listener on the loopback address.
    $planFails = New-Object System.Collections.Generic.List[string]
    $expectP = { param($ok, $what) if (-not $ok) { [void]$planFails.Add($what) } }
    $newLine = { param($Pts) $xs = New-Object 'double[]' $Pts.Count; $ys = New-Object 'double[]' $Pts.Count; for ($i = 0; $i -lt $Pts.Count; $i++) { $xs[$i] = $Pts[$i][0]; $ys[$i] = $Pts[$i][1] }; @{ X = $xs; Y = $ys } }
    $lineText = { param($L) (@(for ($i = 0; $i -lt $L.X.Length; $i++) { '[' + $L.X[$i] + ',' + $L.Y[$i] + ']' }) -join ',') }
    try {
        # Rounding: halves go up (21.125 is exact in binary), and there is no -0.
        & $expectP (((Get-PlanRound 21.125) -eq 21.13) -and ((Get-PlanRound -2.125) -eq -2.12) -and ((Get-PlanRound -52.125) -eq -52.12) -and ((Get-PlanRound 5.555) -eq 5.56)) 'rounding should match JavaScript Math.round'
        & $expectP ([BitConverter]::DoubleToInt64Bits((Get-PlanRound -0.004)) -eq 0) 'rounding: -0.004 should become 0, not -0'

        # A drag: a nearly straight run, then a right-angle turn, simplifies to its three corners.
        $sx = New-Object 'System.Collections.Generic.List[double]'
        $sy = New-Object 'System.Collections.Generic.List[double]'
        for ($i = 0; $i -lt 50; $i++) { $sx.Add($i * 0.5); $sy.Add(0.0001 * $i) }
        for ($i = 1; $i -le 40; $i++) { $sx.Add(24.5); $sy.Add($i * 0.5) }
        $drag = ConvertTo-PlanLine $sx.ToArray() $sy.ToArray()
        & $expectP (($null -ne $drag) -and ((& $lineText $drag) -eq '[0,0],[24.5,0],[24.5,20]')) ('stroke: expected [0,0],[24.5,0],[24.5,20], got ' + $(if ($null -ne $drag) { & $lineText $drag } else { 'nothing' }))
        & $expectP ($null -eq (ConvertTo-PlanLine ([double[]]@(0, 0.5)) ([double[]]@(0, 0.5)))) 'stroke: a drag under 1 in should draw nothing'

        # The limits, with the page's sentences.
        $two = & $newLine @(@(0, 0), @(10, 0))
        $r1 = Add-PlanLine @() $two
        & $expectP ((-not $r1.Error) -and ($r1.Lines.Count -eq 1)) 'add line: the first line was not added'
        $fifty = @(for ($i = 0; $i -lt 50; $i++) { $two })
        $r50 = Add-PlanLine $fifty $two
        & $expectP (($r50.Error -eq 'A plan holds up to 50 lines. Undo or clear a line to draw another.') -and ($r50.Lines.Count -eq 50)) 'add line: the 51st line should be refused'
        $bigPts = @(for ($i = 0; $i -lt 501; $i++) { ,@(($i * 0.1), 0) })
        $big = & $newLine $bigPts
        & $expectP ((Add-PlanLine @() $big).Error -eq 'That line has too many bends to keep (over 500 points). Draw it with fewer turns.') 'add line: a 501-point line should be refused'
        $five = & $newLine @(for ($i = 0; $i -lt 500; $i++) { ,@(($i * 0.1), 0) })
        $full = @(for ($i = 0; $i -lt 6; $i++) { $five })
        & $expectP ((Add-PlanLine $full $two).Error -eq 'This plan has reached its limit of 3000 points. Undo or clear a line to draw more.') 'add line: more than 3000 points should be refused'

        # Clicking near a line: the spot, the snap to an end within 3 in, and nothing far away.
        $seg = @(& $newLine @(@(0, 0), @(20, 0)))
        $h1 = Find-PlanSnap $seg 10 1 4
        & $expectP (($null -ne $h1) -and ($h1.Line -eq 1) -and ($h1.Along -eq 10) -and ($h1.AtX -eq 10) -and ($h1.AtY -eq 0) -and (-not $h1.AtEnd)) 'snap: (10, 1) should land on line 1, 10 in along'
        $h2 = Find-PlanSnap $seg 18.5 0.5 4
        & $expectP (($null -ne $h2) -and ($h2.Along -eq 20) -and ($h2.AtX -eq 20) -and $h2.AtEnd) 'snap: 1.5 in from the end should snap to the end'
        $h3 = Find-PlanSnap $seg 2 0 4
        & $expectP (($null -ne $h3) -and ($h3.Along -eq 0) -and ($h3.AtX -eq 0) -and (-not $h3.AtEnd)) 'snap: 2 in from the start should snap to the start'
        & $expectP ($null -eq (Find-PlanSnap $seg 10 10 4)) 'snap: a click 10 in away should find nothing'

        # Route order, then the words for where an action is.
        $order = @(Sort-PlanActions @(@{ Line = 2; Along = 5.0; I = 0 }, @{ Line = 1; Along = 10.0; I = 1 }, @{ Line = 1; Along = 10.0; I = 2 }, @{ Line = 1; Along = 0.0; I = 3 }))
        & $expectP ((@($order | ForEach-Object { $_.I }) -join ',') -eq '3,1,2,0') 'sort: actions should go by line, then inches, then the order placed'
        $places = @((Get-PlanActionPlace @{ Line = 1; Along = 0.0 } $seg), (Get-PlanActionPlace @{ Line = 1; Along = 20.0 } $seg), (Get-PlanActionPlace @{ Line = 1; Along = 7.2 } $seg), (Get-PlanActionPlace @{ Line = 1; Along = 14.5 } $seg)) -join '|'
        & $expectP ($places -eq 'Line 1, at the start|Line 1, at the end|Line 1, 7.2 in along|Line 1, 15 in along') ('place words wrong: ' + $places)
        $offs = Get-PlanMarkerOffsets @(@{ AtX = 0.0; AtY = 0.0 }, @{ AtX = 0.0; AtY = 0.0 }, @{ AtX = 30.0; AtY = 30.0 }) 0.2
        & $expectP (($offs[0].Dx -eq -9.5) -and ($offs[1].Dx -eq 9.5) -and ($offs[1].Dy -eq 16) -and ($offs[2].Dx -eq 0)) 'markers: two actions on one spot should fan out side by side'

        # The plan body: the exact JSON web/map.html's buildPlan writes for this input.
        $bodyLines = @((& $newLine @(@(-52.125, 18.004), @(-30.25, -18), @(0.001, -0.004))), (& $newLine @(@(10, 10), @(20, 10.5))))
        $bodyActs = @(Sort-PlanActions @(
            @{ Type = 'score'; Line = 2; Along = 5.555; AtX = 15.005; AtY = 10.25; Detail = ('  second "Pin"' + "`n ") },
            @{ Type = 'grab_stack'; Line = 1; Along = 0.0; AtX = -52.125; AtY = 18.004; Detail = '' }))
        $body = New-PlanBody -Name '  Left 2 goal ' -Note (' Grab the stack, then score' + "`n") -Side 'L' -Build 'build-70-abc1234' -Lines $bodyLines -Actions $bodyActs
        $want = '{"schema":1,"kind":"proposed-auto-plan","name":"Left 2 goal","side":"L","note":"Grab the stack, then score","build":"build-70-abc1234","lines":[{"points":[[-52.12,18],[-30.25,-18],[0,0]]},{"points":[[10,10],[20,10.5]]}],"actions":[{"type":"grab_stack","line":1,"along":0,"at":[-52.12,18],"detail":""},{"type":"score","line":2,"along":5.56,"at":[15.01,10.25],"detail":"second \"Pin\""}]}'
        $got = ConvertTo-PlanJson $body
        & $expectP ($got -ceq $want) ('body JSON differs from the web map''s: ' + $got)
        & $expectP ($null -eq (Test-PlanBody $body)) ('body: a good plan was refused: ' + (Test-PlanBody $body))
        $bodyR = New-PlanBody -Name 'R plan' -Note '' -Side 'R' -Build '' -Lines @(& $newLine @(@(0, 0), @(1.5, 0))) -Actions @()
        & $expectP ((ConvertTo-PlanJson $bodyR) -ceq '{"schema":1,"kind":"proposed-auto-plan","name":"R plan","side":"R","note":"","build":null,"lines":[{"points":[[0,0],[1.5,0]]}]}') ('body: no actions and no build: ' + (ConvertTo-PlanJson $bodyR))
        $bodyP = New-PlanBody -Name 'P plan' -Note '' -Side 'L' -Build '' -Lines @(& $newLine @(@(0, 0), @(1.5, 0))) -Actions @() -Field 'pinnacle'
        & $expectP ((ConvertTo-PlanJson $bodyP) -ceq '{"schema":1,"kind":"proposed-auto-plan","name":"P plan","side":"L","note":"","build":null,"lines":[{"points":[[0,0],[1.5,0]]}],"field":"pinnacle"}') ('body: a Pinnacle plan names its field last: ' + (ConvertTo-PlanJson $bodyP))
        & $expectP ($null -eq (Test-PlanBody $bodyP)) 'body: a Pinnacle plan was refused'
        $bodyO = New-PlanBody -Name 'O plan' -Note '' -Side 'L' -Build '' -Lines @(& $newLine @(@(0, 0), @(1.5, 0))) -Actions @() -Field 'override'
        & $expectP ((ConvertTo-PlanJson $bodyO) -cnotmatch 'field') 'body: an Override plan should leave the field out'
        $bodyX = New-PlanBody -Name 'X plan' -Note '' -Side 'L' -Build '' -Lines @(& $newLine @(@(0, 0), @(1.5, 0))) -Actions @()
        $bodyX['field'] = 'other'
        & $expectP ((Test-PlanBody $bodyX) -eq 'The plan names a field this app does not know.') 'body: an unknown field should be refused'
        # Past plain ASCII is escaped, and reads back as the same text.
        $uName = 'Caf' + [char]0x00E9 + ' ' + [char]0x2192 + ' goal\'
        $uJson = ConvertTo-PlanJson (New-PlanBody -Name $uName -Note ('line 1' + "`r`n" + 'line 2') -Side 'L' -Build '' -Lines @($two) -Actions @())
        Add-Type -AssemblyName System.Web.Extensions
        $uBack = (New-Object System.Web.Script.Serialization.JavaScriptSerializer).DeserializeObject($uJson)
        & $expectP (($uJson -match '^[\x20-\x7e]+$') -and ($uBack['name'] -ceq $uName) -and ($uBack['note'] -ceq ('line 1' + "`r`n" + 'line 2'))) ('body: escaping did not read back: ' + $uJson)

        # Every limit, with the page's sentence.
        $okLines = @($two, $two)
        $okAct = { param($o) $a = @{ Type = 'score'; Line = 1; Along = 5.0; AtX = 5.0; AtY = 0.0; Detail = '' }; foreach ($key in $o.Keys) { $a[$key] = $o[$key] }; $a }
        $cases = @(
            @{ Want = 'Give the plan a name before sending it.'; Body = (New-PlanBody -Name '   ' -Note '' -Side 'L' -Build '' -Lines $okLines -Actions @()) },
            @{ Want = 'The name can be up to 80 characters.'; Body = (New-PlanBody -Name ('n' * 81) -Note '' -Side 'L' -Build '' -Lines $okLines -Actions @()) },
            @{ Want = 'The note can be up to 2000 characters.'; Body = (New-PlanBody -Name 'p' -Note ('n' * 2001) -Side 'L' -Build '' -Lines $okLines -Actions @()) },
            @{ Want = 'Draw at least one line before sending.'; Body = (New-PlanBody -Name 'p' -Note '' -Side 'L' -Build '' -Lines @() -Actions @()) },
            @{ Want = 'A plan holds up to 50 lines.'; Body = (New-PlanBody -Name 'p' -Note '' -Side 'L' -Build '' -Lines @($fifty + @($two)) -Actions @()) },
            @{ Want = 'A point is outside the field.'; Body = (New-PlanBody -Name 'p' -Note '' -Side 'L' -Build '' -Lines @(& $newLine @(@(0, 0), @(100.5, 0))) -Actions @()) },
            @{ Want = 'A plan holds up to 3000 points in all.'; Body = (New-PlanBody -Name 'p' -Note '' -Side 'L' -Build '' -Lines @($full + @($two)) -Actions @()) },
            @{ Want = 'An action has no usable type.'; Body = (New-PlanBody -Name 'p' -Note '' -Side 'L' -Build '' -Lines $okLines -Actions @(& $okAct @{ Type = 'Score' })) },
            @{ Want = 'An action points at a line that is not in the plan.'; Body = (New-PlanBody -Name 'p' -Note '' -Side 'L' -Build '' -Lines $okLines -Actions @(& $okAct @{ Line = 3 })) },
            @{ Want = 'An action sits off the end of its line.'; Body = (New-PlanBody -Name 'p' -Note '' -Side 'L' -Build '' -Lines $okLines -Actions @(& $okAct @{ Along = 11.5 })) },
            @{ Want = 'An action is outside the field.'; Body = (New-PlanBody -Name 'p' -Note '' -Side 'L' -Build '' -Lines $okLines -Actions @(& $okAct @{ AtX = -101.0 })) },
            @{ Want = 'An action detail can be up to 120 characters.'; Body = (New-PlanBody -Name 'p' -Note '' -Side 'L' -Build '' -Lines $okLines -Actions @(& $okAct @{ Detail = ('d' * 121) })) },
            @{ Want = 'A plan holds up to 200 actions.'; Body = (New-PlanBody -Name 'p' -Note '' -Side 'L' -Build '' -Lines $okLines -Actions @(for ($i = 0; $i -lt 201; $i++) { & $okAct @{} })) }
        )
        foreach ($cs in $cases) {
            $said = Test-PlanBody $cs.Body
            & $expectP ($said -ceq $cs.Want) ('limit: expected "' + $cs.Want + '", got "' + $said + '"')
        }
        & $expectP ($null -eq (Test-PlanBody (New-PlanBody -Name ('n' * 80) -Note ('n' * 2000) -Side 'R' -Build ('b' * 100) -Lines $okLines -Actions @(& $okAct @{ Along = 11.0; Detail = ('d' * 120) })))) 'limit: a plan right at every limit should be accepted'

        # The relay's answers, and the words for each.
        $a1 = ConvertFrom-PlanReply 201 '{"ok":true,"issue":12}'
        & $expectP (($a1.Status -eq 'sent') -and ($a1.Issue -eq 12)) 'reply: 201 with an issue number should be sent'
        & $expectP ((ConvertFrom-PlanReply 401 '{"ok":false,"error":"wrong team code"}').Status -eq 'unauthorized') 'reply: 401 should be unauthorized'
        $a3 = ConvertFrom-PlanReply 400 '{"ok":false,"error":"invalid plan"}'
        & $expectP (($a3.Status -eq 'error') -and ($a3.Detail -eq 'invalid plan')) 'reply: the relay''s own error text should be the detail'
        & $expectP ((ConvertFrom-PlanReply 502 '<html>bad gateway</html>').Detail -eq 'the relay answered 502') 'reply: a page that is not JSON should give the status'
        & $expectP ((ConvertFrom-PlanReply 201 'nope').Detail -eq 'the relay gave an unexpected answer') 'reply: a good status with a strange body is not a send'
        & $expectP ((Get-PlanSendMessage $a1).Text -eq 'Sent as a proposed plan (issue #12). No robot code changed.' -and (Get-PlanSendMessage $a1).Ok) 'message: sent'
        & $expectP ((Get-PlanSendMessage @{ Status = 'unauthorized' }).Text -eq 'The team password was not accepted. Enter it when asked, then send again.') 'message: wrong code'
        & $expectP ((Get-PlanSendMessage @{ Status = 'offline' }).Text -eq "Couldn't reach the internet. Your drawing is still here, send it when you're online.") 'message: offline'
        & $expectP ((Get-PlanSendMessage $a3).Text -eq "The plan didn't send (invalid plan). Your drawing is still here." -and (-not (Get-PlanSendMessage $a3).Ok)) 'message: refused'
        & $expectP (((Get-PlansUrl 'https://x.example.workers.dev/results') -eq 'https://x.example.workers.dev/plans') -and ((Get-PlansUrl 'https://x.example.workers.dev/results/') -eq 'https://x.example.workers.dev/plans') -and ((Get-PlansUrl '') -eq '')) 'plans address from results_url wrong'
        & $expectP ((Send-ProposedPlan -Url 'http://example.com/plans' -Code 'x' -Body '{}' -Client 'selftest').Status -eq 'error') 'send: a plain http address must be refused'
        & $expectP ((Send-ProposedPlan -Url 'https://x.example/plans' -Code '' -Body '{}' -Client 'selftest').Detail -eq 'the team password is needed first') 'send: no code should send nothing'

        # The real send code against a listener on this computer.
        $listener = $null
        try {
            $port = Get-Random -Minimum 49200 -Maximum 64900
            $prefix = 'http://127.0.0.1:' + $port + '/'
            try {
                $listener = New-Object System.Net.HttpListener
                $listener.Prefixes.Add($prefix)
                $listener.Start()
            } catch { $listener = $null }
            if ($null -eq $listener) {
                Write-Host '  (plan send round trip skipped: a listener could not start here)'
            } else {
                $planCall = {
                    param([string]$Code, [int]$Status, [string]$Answer)
                    $ps = [powershell]::Create()
                    [void]$ps.AddScript('param($Sync, $A)' + "`n" + $SharedCode.ToString() + "`n" + $PlanSendBody.ToString()).AddArgument($null).AddArgument(@{ Url = ($prefix + 'plans'); Code = $Code; Body = $got; Client = 'windows-uploader selftest' })
                    $h = $ps.BeginInvoke()
                    $seen = @{ Got = $false }
                    $ar = $listener.BeginGetContext($null, $null)
                    if ($ar.AsyncWaitHandle.WaitOne(30000)) {
                        $ctx = $listener.EndGetContext($ar)
                        $seen.Got = $true
                        $seen.Method = $ctx.Request.HttpMethod
                        $seen.Path = $ctx.Request.Url.AbsolutePath
                        $seen.Code = [string]$ctx.Request.Headers['X-Scourge-Session']
                        $seen.Client = [string]$ctx.Request.Headers['X-Scourge-Client']
                        $seen.Type = [string]$ctx.Request.ContentType
                        $rd = New-Object System.IO.StreamReader($ctx.Request.InputStream, [System.Text.Encoding]::UTF8)
                        try { $seen.Body = $rd.ReadToEnd() } finally { $rd.Dispose() }
                        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Answer)
                        $ctx.Response.StatusCode = $Status
                        $ctx.Response.ContentType = 'application/json'
                        $ctx.Response.ContentLength64 = $bytes.Length
                        $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
                        $ctx.Response.Close()
                    }
                    $res = $null
                    if ($h.AsyncWaitHandle.WaitOne(30000)) { $o = $ps.EndInvoke($h); if ($o.Count -gt 0) { $res = $o[$o.Count - 1] } } else { $ps.Stop() }
                    $ps.Dispose()
                    return @{ Result = $res; Seen = $seen }
                }
                $p1 = & $planCall 'sample-code-123' 201 '{"ok":true,"issue":42}'
                & $expectP ($p1.Seen.Got -and ($p1.Seen.Method -eq 'POST') -and ($p1.Seen.Path -eq '/plans')) 'round trip: the plan should be a POST to /plans'
                & $expectP (($p1.Seen.Code -eq 'sample-code-123') -and ($p1.Seen.Client -eq 'windows-uploader selftest') -and ($p1.Seen.Type -like 'application/json*')) 'round trip: the team code, client, and content type headers were not sent'
                & $expectP ($p1.Seen.Body -ceq $got) 'round trip: the body on the wire is not the plan JSON'
                & $expectP (($null -ne $p1.Result) -and ($p1.Result.Status -eq 'sent') -and ($p1.Result.Issue -eq 42)) 'round trip: 201 should come back as sent, issue 42'
                $p2 = & $planCall 'wrong' 401 '{"ok":false,"error":"wrong team code"}'
                & $expectP (($null -ne $p2.Result) -and ($p2.Result.Status -eq 'unauthorized')) 'round trip: 401 should come back as unauthorized'
                $p3 = & $planCall 'sample-code-123' 413 '{"ok":false,"error":"plan too long for one issue, use fewer points or actions, or shorter details"}'
                & $expectP (($null -ne $p3.Result) -and ($p3.Result.Status -eq 'error') -and ($p3.Result.Detail -like 'plan too long for one issue*')) 'round trip: the relay''s 413 text should be the detail'
                $listener.Stop()
                $listener = $null
                $off = Send-ProposedPlan -Url ($prefix + 'plans') -Code 'x' -Body $got -Client 'selftest' -TimeoutMs 5000
                & $expectP ($off.Status -eq 'offline') ('round trip: nothing listening should read as offline, got ' + $off.Status)
            }
        } finally {
            if ($null -ne $listener) { try { $listener.Stop() } catch { } }
        }
    } catch {
        [void]$planFails.Add('plan check threw: ' + $_.Exception.Message + ' at line ' + $_.InvocationInfo.ScriptLineNumber)
    }
    if ($planFails.Count -eq 0) {
        Write-Host '  Route Map plans: OK'
    } else {
        foreach ($pf in $planFails) { $failures.Add('route map plans: ' + $pf) }
        Write-Host ('  Route Map plans: FAIL (' + ($planFails -join '; ') + ')')
    }

    # 0c2. A build's program name ("Chronos") comes from its release notes, and only a plain name counts.
    #      A Scourge build has no name and keeps the old "Build N" and the brain name "Scourge".
    $progFails = New-Object System.Collections.Generic.List[string]
    $expectG = { param($ok, $what) if (-not $ok) { [void]$progFails.Add($what) } }
    $savedInstallDirG = $InstallDir
    $progRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('scourge-prog-' + [Guid]::NewGuid().ToString('N'))
    try {
        & $expectG (((Get-ProgramName 'Built from 427398c: Chronos') -ceq 'Chronos') -and ((Get-ProgramName "Built from 427398c: Chronos`nmore text") -ceq 'Chronos')) 'program name: "Built from 427398c: Chronos" should give Chronos'
        & $expectG (((Get-ProgramName 'Built from 2808722: Build 308') -ceq '') -and ((Get-ProgramName 'Built from 2808722: build 12') -ceq '') -and ((Get-ProgramName '') -ceq '') -and ((Get-ProgramName 'Built from 2808722:') -ceq '')) 'program name: a Scourge-style subject, an empty one or no notes should give no name'
        & $expectG (((Get-ProgramName 'Built from abc1234: <script>') -ceq '') -and ((Get-ProgramName 'Built from abc1234: ThisNameIsFarTooLongToUse') -ceq '') -and ((Get-ProgramName 'Built from abc1234: -Chronos') -ceq '')) 'program name: junk should give no name'
        $builds = Join-Path $progRoot 'builds'
        foreach ($pair in @(@('build-601-427398c', 'Built from 427398c: Chronos'), @('build-313-3c15a66', 'Built from 3c15a66: Build 313'))) {
            $d = Join-Path $builds $pair[0]
            New-Item -ItemType Directory -Path $d -Force | Out-Null
            $v = @{ tag = $pair[0]; name = $pair[0]; notes = $pair[1] }
            [System.IO.File]::WriteAllText((Join-Path $d 'version.json'), ($v | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
        }
        $InstallDir = $progRoot
        $savedKeptG = $script:Kept
        $script:Kept = @{}
        & $expectG (((Get-BuildDisplayName 'build-601-427398c') -ceq 'Chronos (Build 601)') -and ((Get-BuildDisplayName 'build-313-3c15a66') -ceq 'Build 313') -and ((Get-BuildDisplayName 'build-999-0000000') -ceq 'Build 999')) 'program name: Chronos should read "Chronos (Build 601)", Scourge "Build 313", an unknown build "Build 999"'
        $script:Kept = @{ 'build-601-427398c' = 'Pit robot' }
        & $expectG ((Get-BuildDisplayName 'build-601-427398c') -ceq 'Pit robot (Build 601)') 'program name: a kept name should still win'
        $script:Kept = $savedKeptG
        $slotOne = $script:Modes[0]
        & $expectG (((Get-UploadName $slotOne (Join-Path $builds 'build-601-427398c')) -ceq 'Chronos') -and ((Get-UploadName $slotOne (Join-Path $builds 'build-313-3c15a66')) -ceq 'Scourge') -and ((Get-UploadName $script:Modes[1] (Join-Path $builds 'build-601-427398c')) -ceq 'Chronos 2')) 'program name: slot 1 of Chronos uploads as Chronos, slot 2 as Chronos 2 when the notes do not name it, and Scourge keeps its names'
        $s2 = "Built from abc1234: RED Chronos`n`nSlot 2: BLUE Chronos`nother text"
        & $expectG (((Get-Slot2Name $s2) -ceq 'BLUE Chronos') -and ((Get-Slot2Name ($s2 -replace "`n", "`r`n")) -ceq 'BLUE Chronos')) 'program name: "Slot 2: BLUE Chronos" under a Chronos subject should give BLUE Chronos for slot 2'
        & $expectG (((Get-Slot2Name 'Built from abc1234: RED Chronos') -ceq '') -and ((Get-Slot2Name '') -ceq '')) 'program name: no Slot 2 line should give no slot 2 name'
        & $expectG (((Get-Slot2Name "Built from abc1234: Build 878`n`nSlot 2: X") -ceq '') -and ((Get-Slot2Name "Slot 2: X`nBuilt from abc1234: RED Chronos") -ceq '')) 'program name: a Scourge subject with a Slot 2 line should give the default (no name)'
        & $expectG (((Get-Slot2Name "Built from abc1234: RED Chronos`nSlot 2: <script>") -ceq '') -and ((Get-Slot2Name "Built from abc1234: RED Chronos`nSlot 2: Build 5") -ceq '')) 'program name: a junk Slot 2 name should give no name'
        $s2dir = Join-Path $builds 'build-602-abc1234'
        New-Item -ItemType Directory -Path $s2dir -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $s2dir 'version.json'), (@{ notes = $s2 } | ConvertTo-Json), [System.Text.Encoding]::UTF8)
        & $expectG (((Get-UploadName $script:Modes[1] $s2dir) -ceq 'BLUE Chronos') -and ((Get-UploadName $slotOne $s2dir) -ceq 'RED Chronos') -and ((Get-UploadName $script:Modes[1] (Join-Path $builds 'build-313-3c15a66')) -ceq 'Scourge Auton Test')) 'program name: slot 2 of a build with a Slot 2 line uploads as BLUE Chronos, other builds keep Scourge Auton Test'
    } catch {
        [void]$progFails.Add('program name check threw: ' + $_.Exception.Message + ' at line ' + $_.InvocationInfo.ScriptLineNumber)
    } finally {
        $InstallDir = $savedInstallDirG
        Remove-Item -LiteralPath $progRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($progFails.Count -eq 0) {
        Write-Host '  Program names: OK'
    } else {
        foreach ($pf in $progFails) { $failures.Add('program names: ' + $pf) }
        Write-Host ('  Program names: FAIL (' + ($progFails -join '; ') + ')')
    }

    # 0d. Builds on this computer: the newest build, the full builds, kept builds, picking one, and
    #     uploading the picked one. Everything here runs on files in a temp folder and a listener on
    #     this computer standing in for GitHub, so it needs no internet and no robot.
    $buildFails = New-Object System.Collections.Generic.List[string]
    $script:BuildChecks = 0
    $expectB = { param($ok, $what) $script:BuildChecks++; if (-not $ok) { [void]$buildFails.Add($what) } }
    $savedInstallDir = $InstallDir
    $savedSelectedFile = $script:SelectedFile
    $savedResultsFn = ${function:Get-ResultsFolder}
    $savedCloudB = $script:Cloud
    $savedInstalledTagB = $script:InstalledTag
    $savedSelectedTagB = $script:SelectedTag
    $buildRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('scourge-builds-' + [Guid]::NewGuid().ToString('N'))
    $hostState = $null
    $hostListener = $null
    $hostPs = $null
    try {
        New-Item -ItemType Directory -Path $buildRoot -Force | Out-Null
        $sha = { param([string]$p) (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLowerInvariant() }
        # A stored build with its own bytes in every file, so a mix-up between builds shows as a hash mismatch.
        $mkBuild = {
            param([string]$Root, [string]$Tag, [string]$BuiltAt)
            $dir = Join-Path (Join-Path $Root 'builds') $Tag
            foreach ($n in ($script:AssetNames + $script:TesterAssetNames + @('auton-test-hot.package.bin', 'drive-test-hot.package.bin', 'autopath-hot.package.bin'))) {
                $p = Get-ReleaseAssetPath -Root $dir -AssetName $n
                New-Item -ItemType Directory -Path (Split-Path $p -Parent) -Force | Out-Null
                [System.IO.File]::WriteAllText($p, ($Tag + '|' + $n), (New-Object System.Text.UTF8Encoding($false)))
            }
            $ver = @{ tag = $Tag; name = ('Build ' + $Tag); notes = 'Built from abc1234: Build 1'; built_at = $BuiltAt; downloaded_at = '2026-11-09T00:00:00Z' }
            [System.IO.File]::WriteAllText((Join-Path $dir 'version.json'), ($ver | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
            return $dir
        }

        & $expectB ((Get-BuildNumber 'build-313-3c15a66') -eq 313 -and (Get-BuildNumber 'mac-uploader-1.8.1') -eq -1 -and (Get-BuildNumber 'build-9-zzz') -eq -1) 'build number: only build-N-hex tags have one'

        # Order and eviction. What stays is exactly the protected set (newest, full builds shown, kept,
        # picked), newest first by number, not date: 308 is given the latest date on purpose.
        $five = @(
            @{ Tag = 'build-294-aaa1111'; BuiltAt = '2026-11-01T00:00:00Z' }, @{ Tag = 'build-313-3c15a66'; BuiltAt = '2026-11-02T00:00:00Z' },
            @{ Tag = 'build-304-497d4f7'; BuiltAt = '2026-11-03T00:00:00Z' }, @{ Tag = 'build-308-2808722'; BuiltAt = '2026-11-09T00:00:00Z' },
            @{ Tag = 'build-301-ac5e41e'; BuiltAt = '2026-11-04T00:00:00Z' })
        $keepPlan = Select-BuildsToKeep -Builds $five -Protect @('build-294-aaa1111', 'build-313-3c15a66', 'build-304-497d4f7', '')
        & $expectB ((@($keepPlan.Keep) -join ',') -eq 'build-313-3c15a66,build-304-497d4f7,build-294-aaa1111') ('eviction: kept ' + (@($keepPlan.Keep) -join ',') + ', expected 313, 304, 294 in that order')
        & $expectB ((@($keepPlan.Evict) -join ',') -eq 'build-308-2808722,build-301-ac5e41e') ('eviction: dropped ' + (@($keepPlan.Evict) -join ','))
        $keepPlan = Select-BuildsToKeep -Builds @($five + @(@{ Tag = 'old-style-tag'; BuiltAt = '2026-12-01T00:00:00Z' })) -Protect @('old-style-tag')
        & $expectB ((@($keepPlan.Keep) -join ',') -eq 'old-style-tag') 'eviction: a protected tag with no build number stays'
        & $expectB ((Select-BuildsToKeep -Builds @() -Protect @('x')).Keep.Count -eq 0) 'eviction: no builds at all should not fail'

        # full-builds.json: bad tags and repeats are left out, the file's order does not matter, newest first.
        $fbText = '{"version":1,"builds":[{"tag":"build-283-5c76fff","note":"AWP: 2nd cup"},{"tag":"build-313-3c15a66","note":"RECF"},' +
            '{"tag":"build-294-3321f7c","note":"LEDs\non "},{"tag":"build-300-ABCDEF1","note":"upper-case hex"},{"tag":"build-301-abc123","note":"six hex"},' +
            '{"tag":"build-302-abc12345","note":"eight hex"},{"tag":"mac-uploader-1.8.1","note":"not a build"},{"tag":"build-313-3c15a66","note":"repeat"},' +
            '{"note":"no tag"},"just text",{"tag":"build-x-1234567"},{"tag":" build-305-1234567"}]}'
        $fb = Read-FullBuilds $fbText
        & $expectB ($fb.Ok -and ((@($fb.Builds | ForEach-Object { $_.Tag }) -join ',') -eq 'build-313-3c15a66,build-294-3321f7c,build-283-5c76fff')) ('full builds: expected 313, 294, 283, got ' + (@($fb.Builds | ForEach-Object { $_.Tag }) -join ','))
        & $expectB (($fb.Builds[0].Note -ceq 'RECF') -and ($fb.Builds[1].Note -ceq 'LEDs on')) ('full builds: the first copy of a tag wins and a note is one trimmed line, got ' + $fb.Builds[0].Note + ' / ' + $fb.Builds[1].Note)
        foreach ($badText in @('', '{ "builds": [', '[1,2]', '{"version":1}', '"text"', 'null')) {
            & $expectB (-not (Read-FullBuilds $badText).Ok) ('full builds: ' + $badText + ' is not a full-builds file')
        }
        & $expectB ((@($fb.Skipped).Count -eq 8) -and (@($fb.Skipped) -contains 'build-300-ABCDEF1')) ('full builds: the 8 bad entries among good ones should be reported, got ' + (@($fb.Skipped) -join ', '))
        # A file that would leave no full builds is damaged, not empty: taking it as good would let the next
        # cleanup remove every full build.
        foreach ($badText in @('{"version":1,"builds":[]}', '{"version":2,"builds":[{"tag":"build-313-3c15a66","note":"a"}]}',
                '{"version":"banana","builds":[{"tag":"build-313-3c15a66","note":"a"}]}', '{"version":"1","builds":[{"tag":"build-313-3c15a66","note":"a"}]}',
                '{"builds":[{"tag":"build-313-3c15a66","note":"a"}]}', '{"version":1,"builds":null}', '{"version":1,"builds":{"tag":"build-313-3c15a66","note":"a"}}',
                '{"version":1,"builds":[{"tag":"build-313-3C15A66"},{"note":"no tag"},"text",{"tag":"build-x-1234567"}]}')) {
            $fbBad = Read-FullBuilds $badText
            & $expectB ((-not $fbBad.Ok) -and $fbBad.Error) ('full builds: ' + $badText + ' should not be a good file')
        }
        & $expectB ((Test-FullBuildTag 'build-313-3c15a66') -and (-not (Test-FullBuildTag 'build-313-3C15A66')) -and (-not (Test-FullBuildTag 'build-313-3c15a66x'))) 'full builds: tags are build-N-<7 lowercase hex>'
        # The file at the root of this repo, when this copy runs from a checkout: every entry must be a good one.
        $repoFull = Join-Path $PSScriptRoot 'full-builds.json'
        if (Test-Path -LiteralPath $repoFull) {
            $repoText = [System.IO.File]::ReadAllText($repoFull, [System.Text.Encoding]::UTF8)
            $repoParsed = Read-FullBuilds $repoText
            $repoRaw = @(($repoText | ConvertFrom-Json).builds).Count
            & $expectB ($repoParsed.Ok -and (@($repoParsed.Builds).Count -eq $repoRaw) -and ($repoRaw -gt 0)) ('full builds: the repo''s full-builds.json has ' + $repoRaw + ' entries but ' + @($repoParsed.Builds).Count + ' good ones')
        }
        # The drop-down and the disk show the 3 highest-numbered; one that is the newest is not shown twice, and no fourth fills in.
        $fbFour = @(@{ Tag = 'build-270-1111111'; Note = 'a' }, @{ Tag = 'build-313-3c15a66'; Note = 'b' }, @{ Tag = 'build-283-5c76fff'; Note = 'c' }, @{ Tag = 'build-294-3321f7c'; Note = 'd' })
        & $expectB ((@(Select-ShownFullBuilds -FullBuilds $fbFour -Newest 'build-320-9999999' -Count 3 | ForEach-Object { $_.Tag }) -join ',') -eq 'build-313-3c15a66,build-294-3321f7c,build-283-5c76fff') 'full builds: the three highest-numbered are shown'
        & $expectB ((@(Select-ShownFullBuilds -FullBuilds $fbFour -Newest 'build-313-3c15a66' -Count 3 | ForEach-Object { $_.Tag }) -join ',') -eq 'build-294-3321f7c,build-283-5c76fff') 'full builds: the newest is not shown again among the full builds'
        & $expectB (@(Select-ShownFullBuilds -FullBuilds @() -Newest 'x' -Count 3).Count -eq 0) 'full builds: an empty list shows none'

        # kept.json: names, the round trip through the file, and a damaged file.
        $keptDir = Join-Path $buildRoot 'keptfile'
        New-Item -ItemType Directory -Path $keptDir -Force | Out-Null
        $kp = Join-Path $keptDir 'kept.json'
        $k0 = Read-KeptBuilds $kp
        & $expectB ((-not $k0.Damaged) -and ($k0.Kept.Count -eq 0)) 'kept: no file is an empty list, not damaged'
        Write-KeptBuilds -Path $kp -Kept @{ 'build-308-2808722' = '  Practice auton  '; 'build-294-3321f7c' = 'Skills run' }
        $k1 = Read-KeptBuilds $kp
        & $expectB ((-not $k1.Damaged) -and ($k1.Kept.Count -eq 2) -and ($k1.Kept['build-308-2808722'] -ceq 'Practice auton')) 'kept: a written list reads back, names trimmed'
        & $expectB ((([System.IO.File]::ReadAllText($kp)) -match '"version":\s*1') -and (-not (Test-Path ($kp + '.bak'))) -and (-not (Test-Path ($kp + '.tmp')))) 'kept: the file says version 1, and a good file being replaced leaves no .bak or .tmp'
        $k1.Kept.Remove('build-294-3321f7c')
        Write-KeptBuilds -Path $kp -Kept $k1.Kept
        & $expectB (((Read-KeptBuilds $kp).Kept.Keys -join ',') -eq 'build-308-2808722') 'kept: stop keeping one leaves the other'
        Write-KeptBuilds -Path $kp -Kept @{}
        $kEmpty = Read-KeptBuilds $kp
        & $expectB ((-not $kEmpty.Damaged) -and ($kEmpty.Kept.Count -eq 0)) 'kept: an empty list writes and reads back as empty, not damaged'
        $longName = 'x' * 41
        [System.IO.File]::WriteAllText($kp, ('{"version":1,"kept":{"build-308-2808722":{"name":"ok"},"..":{"name":"dots"},"build-1-a":{"name":"  "},"build-2-b":{"name":"' + $longName + '"},"build-3-c":"text","a\\b":{"name":"path"}}}'), (New-Object System.Text.UTF8Encoding($false)))
        $k2 = Read-KeptBuilds $kp
        # A hand edit can leave a name that is blank, too long, or not a name at all. The build stays kept (a dropped
        # entry would let Get latest code remove it) under a name made good; a tag that cannot be a folder is left out.
        & $expectB ((-not $k2.Damaged) -and ($k2.Kept.Count -eq 4) -and ($k2.Kept['build-308-2808722'] -ceq 'ok') -and ($k2.Kept['build-1-a'] -ceq 'Build 1') -and ($k2.Kept['build-2-b'] -ceq ('x' * 40)) -and ($k2.Kept['build-3-c'] -ceq 'Build 3')) ('kept: an entry with a bad name should stay kept under a good name, got ' + (@($k2.Kept.Keys | Sort-Object | ForEach-Object { $_ + '=' + $k2.Kept[$_] }) -join ', '))
        $damagedText = '{ "version": 1, "kept": { "build-308'
        [System.IO.File]::WriteAllText($kp, $damagedText, (New-Object System.Text.UTF8Encoding($false)))
        $k3 = Read-KeptBuilds $kp
        & $expectB ($k3.Damaged -and ($k3.Kept.Count -eq 0) -and $k3.Error) 'kept: a cut-off file is damaged and reads as an empty list'
        & $expectB (([System.IO.File]::ReadAllText($kp)) -ceq $damagedText) 'kept: reading a damaged file must not change it'
        foreach ($shape in @('[1]', '{"version":1}', '{"kept":[]}', '{"kept":"x"}', 'null')) {
            [System.IO.File]::WriteAllText($kp, $shape, (New-Object System.Text.UTF8Encoding($false)))
            & $expectB ((Read-KeptBuilds $kp).Damaged) ('kept: ' + $shape + ' should read as damaged')
        }
        [System.IO.File]::WriteAllText($kp, $damagedText, (New-Object System.Text.UTF8Encoding($false)))
        Write-KeptBuilds -Path $kp -Kept @{ 'build-320-9999999' = 'New' }
        & $expectB ((Test-Path ($kp + '.bak')) -and (([System.IO.File]::ReadAllText($kp + '.bak')) -ceq $damagedText) -and ((Read-KeptBuilds $kp).Kept['build-320-9999999'] -eq 'New')) 'kept: replacing a damaged file saves it as kept.json.bak first'
        Write-KeptBuilds -Path $kp -Kept @{ 'build-320-9999999' = 'Newer' }
        & $expectB (([System.IO.File]::ReadAllText($kp + '.bak')) -ceq $damagedText) 'kept: a later save of a good file must not overwrite the .bak of the damaged one'
        # A save that cannot replace kept.json (another program has it open) must fail loudly and leave the old file whole.
        $held = [System.IO.File]::Open($kp, 'Open', 'Read', 'Read')
        $heldErr = ''
        try { Write-KeptBuilds -Path $kp -Kept @{ 'build-1-a' = 'Lost' } } catch { $heldErr = $_.Exception.Message } finally { $held.Dispose() }
        $kHeld = Read-KeptBuilds $kp
        & $expectB ($heldErr -and (-not $kHeld.Damaged) -and ((@($kHeld.Kept.Keys) -join ',') -eq 'build-320-9999999') -and ($kHeld.Kept['build-320-9999999'] -ceq 'Newer')) ('kept: a save that cannot replace the file should report it and leave the old list, got error "' + $heldErr + '" and ' + (@($kHeld.Kept.Keys) -join ','))
        # While kept.json is saved there is never a moment without it: a second window starting then would read "nothing kept".
        $gapState = [hashtable]::Synchronized(@{ Stop = $false; Polls = 0; Missing = 0 })
        $gapPs = [PowerShell]::Create().AddScript({
            param($P, $S)
            while (-not $S.Stop) { $S.Polls++; if (-not [System.IO.File]::Exists($P)) { $S.Missing++ } }
        }).AddArgument($kp).AddArgument($gapState)
        $gapHandle = $gapPs.BeginInvoke()
        try {
            # A save can be refused while the other thread is looking at the file (the old file stays); try that one again.
            for ($gi = 0; $gi -lt 200; $gi++) {
                for ($try = 0; $try -lt 20; $try++) { try { Write-KeptBuilds -Path $kp -Kept @{ 'build-320-9999999' = ('Save ' + $gi) }; break } catch { Start-Sleep -Milliseconds 5 } }
            }
        } finally { $gapState.Stop = $true; [void]$gapPs.EndInvoke($gapHandle); $gapPs.Dispose() }
        & $expectB (($gapState.Missing -eq 0) -and ($gapState.Polls -gt 0) -and ((Read-KeptBuilds $kp).Kept['build-320-9999999'] -ceq 'Save 199')) ('kept: kept.json should never be missing while it is saved, missing in ' + $gapState.Missing + ' of ' + $gapState.Polls + ' looks')
        & $expectB (((Get-KeptNameError '') -ne '') -and ((Get-KeptNameError '   ') -ne '') -and ((Get-KeptNameError ('a' * 40)) -eq '') -and ((Get-KeptNameError ('a' * 41)) -ne '') -and ((Get-KeptNameError ("a`tb")) -ne '') -and ((Get-KeptNameError '  Practice auton (v2) #3  ') -eq '')) 'kept: names are 1 to 40 characters of one-line text after trimming'

        # The drop-down rows: NEWEST, FULL BUILDS, KEPT, ON THIS COMPUTER, then Older build..., each build once.
        $pFull = @(@{ Tag = 'build-313-3c15a66'; Note = 'RECF: right Goal + roller' }, @{ Tag = 'build-294-3321f7c'; Note = 'AWP: 2nd cup and pin lowered onto the 1st, LEDs on' },
            @{ Tag = 'build-283-5c76fff'; Note = 'AWP: faster first Pin, driver heading hold fix' }, @{ Tag = 'build-270-1111111'; Note = 'too old to show' })
        $pStored = @(@{ Tag = 'build-320-9999999'; BuiltAt = '2026-11-08T16:00:00Z' }, @{ Tag = 'build-313-3c15a66'; BuiltAt = '2026-11-07T17:36:00Z' },
            @{ Tag = 'build-294-3321f7c'; BuiltAt = '2026-11-07T11:41:00Z' }, @{ Tag = 'build-308-2808722'; BuiltAt = '2026-11-07T17:01:00Z' },
            @{ Tag = 'build-304-497d4f7'; BuiltAt = '2026-11-07T14:48:00Z' })
        $pKept = @{ 'build-308-2808722' = 'Practice auton'; 'build-294-3321f7c' = 'Skills run'; 'build-200-2222222' = 'Gone' }
        $rows = @(Get-PickerEntries -Latest 'build-320-9999999' -FullBuilds $pFull -FullKnown $true -Kept $pKept -Stored $pStored -FullCount 3)
        $rowTags = @($rows | ForEach-Object { if ($_.Kind -eq 'older') { 'older' } else { $_.Tag } }) -join ','
        & $expectB ($rowTags -eq 'build-320-9999999,build-313-3c15a66,build-294-3321f7c,build-283-5c76fff,build-308-2808722,build-200-2222222,build-304-497d4f7,older') ('picker: row order was ' + $rowTags)
        & $expectB ((@($rows | ForEach-Object { $_.Group }) -join ',') -eq 'newest,full,full,full,kept,kept,other,older') ('picker: groups were ' + (@($rows | ForEach-Object { $_.Group }) -join ','))
        & $expectB ((@($rows | ForEach-Object { $_.Header }) -join '|') -eq 'NEWEST|FULL BUILDS|||KEPT||ON THIS COMPUTER|') ('picker: group names were ' + (@($rows | ForEach-Object { $_.Header }) -join '|'))
        $dotB = ' ' + [char]0x00B7 + ' '
        & $expectB (($rows[0].Label -ceq 'newest, test build') -and ($rows[1].Label -ceq 'RECF: right Goal + roller') -and ($rows[2].Label -ceq ('Skills run' + $dotB + 'AWP: 2nd cup and pin lowered onto the 1st, LEDs on')) -and ($rows[4].Label -ceq 'Practice auton') -and ($rows[6].Label -ceq '')) ('picker: labels were ' + (@($rows | ForEach-Object { $_.Label }) -join ' | '))
        & $expectB (($rows[0].Title -ceq 'Build 320') -and ($rows[0].When -match '^[A-Z][a-z]{2} \d{1,2}, \d{1,2}:\d{2} [AP]M$') -and ($rows[0].Text -like 'Build 320   * newest, test build')) ('picker: a row shows number, build time, label, got ' + $rows[0].Text)
        & $expectB ((-not $rows[3].Stored) -and ($rows[3].When -eq 'Not downloaded') -and (-not $rows[5].Stored) -and $rows[1].Stored) 'picker: a listed build that is not here says Not downloaded'
        & $expectB (($rows[7].Kind -eq 'older') -and ($rows[7].Text -eq 'Older build...')) 'picker: the last row is Older build...'
        $rows2 = @(Get-PickerEntries -Latest 'build-313-3c15a66' -FullBuilds $pFull -FullKnown $true -Kept @{} -Stored @($pStored[1], $pStored[2]) -FullCount 3)
        & $expectB (((@($rows2 | ForEach-Object { [string]$_.Tag }) -join ',') -eq 'build-313-3c15a66,build-294-3321f7c,build-283-5c76fff,') -and ($rows2[0].Label -ceq 'newest')) ('picker: a newest full build is just newest and is not repeated, got ' + (@($rows2 | ForEach-Object { $_.Text }) -join ' | '))
        $rows3 = @(Get-PickerEntries -Latest 'build-320-9999999' -FullBuilds @() -FullKnown $false -Kept @{} -Stored @($pStored[0]))
        & $expectB (($rows3.Count -eq 2) -and ($rows3[0].Label -ceq 'newest')) 'picker: with no full-builds list at all, the newest is not called a test build'
        $rows4 = @(Get-PickerEntries -Latest '' -FullBuilds $pFull -FullKnown $true -Kept @{} -Stored @($pStored[3], $pStored[1]))
        & $expectB (($rows4[0].Tag -eq 'build-313-3c15a66') -and ($rows4[0].Group -eq 'newest') -and ($rows4[1].Tag -eq 'build-294-3321f7c') -and ($rows4[3].Tag -eq 'build-308-2808722') -and ($rows4[3].Group -eq 'other')) ('picker: before GitHub answers, the newest build here is the newest, got ' + (@($rows4 | ForEach-Object { [string]$_.Tag + '/' + $_.Group }) -join ','))
        $rows5 = @(Get-PickerEntries -Latest '' -FullBuilds @() -FullKnown $false -Kept @{} -Stored @())
        & $expectB (($rows5.Count -eq 1) -and ($rows5[0].Kind -eq 'older')) 'picker: with no builds at all only Older build... is listed'

        # The status line names kept builds by name, with the number.
        $msgK = Get-DownloadStatusText -Status 'current' -Downloaded @() -After @('build-320-9999999', 'build-308-2808722') -Selected 'build-308-2808722' -KeptNames @{ 'build-308-2808722' = 'Practice auton' }
        & $expectB ($msgK.Text -eq 'You already have the latest code. Still using Practice auton (Build 308) (you picked it). Pick build 320 in the drop-down to use it.') ('status: a kept build should be named, got: ' + $msgK.Text)

        # On disk: five builds, the oldest one picked.
        $inst = Join-Path $buildRoot 'evict'
        $stamp = @{ 'build-313-3c15a66' = '2026-11-07T11:36:00Z'; 'build-308-2808722' = '2026-11-07T11:01:00Z'; 'build-304-497d4f7' = '2026-11-07T08:48:00Z'; 'build-301-ac5e41e' = '2026-11-07T07:19:00Z'; 'build-294-3321f7c' = '2026-11-07T05:41:00Z' }
        foreach ($t in $stamp.Keys) { [void](& $mkBuild $inst $t $stamp[$t]) }
        $stored = @(Get-StoredBuilds $inst)
        & $expectB (($stored.Count -eq 5) -and ($stored[0].Tag -eq 'build-313-3c15a66') -and ($stored[4].Tag -eq 'build-294-3321f7c')) 'stored builds: five folders should list newest first'
        New-Item -ItemType Directory -Path (Join-Path $inst 'builds\build-320-fff0000.download\bin') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $inst 'builds\build-299-eee0000\bin') -Force | Out-Null
        & $expectB (@(Get-StoredBuilds $inst).Count -eq 5) 'stored builds: a .download folder and a folder with no files are not builds'
        $gone = @(Remove-OldBuilds -InstallDir $inst -Protect @('build-313-3c15a66', 'build-308-2808722', 'build-304-497d4f7', 'build-294-3321f7c'))
        $left = @(Get-StoredBuilds $inst | ForEach-Object { $_.Tag })
        & $expectB ((($left -join ',') -eq 'build-313-3c15a66,build-308-2808722,build-304-497d4f7,build-294-3321f7c') -and ($gone -join ',') -eq 'build-301-ac5e41e') ('eviction on disk: left ' + ($left -join ','))

        # The pointer: written whole, and a damaged or hostile one falls back to the newest stored build.
        $ptr = Join-Path $inst 'selected.json'
        Write-SelectedTag -Path $ptr -Tag 'build-304-497d4f7'
        & $expectB ((Read-SelectedTag $ptr) -eq 'build-304-497d4f7') 'pointer: a written tag should read back'
        [System.IO.File]::WriteAllText($ptr, '{ "tag": "build-3', (New-Object System.Text.UTF8Encoding($false)))
        & $expectB ((Read-SelectedTag $ptr) -eq '') 'pointer: a cut-off file should read as no pick'
        [System.IO.File]::WriteAllText($ptr, '{ "tag": "..\\..\\Windows" }', (New-Object System.Text.UTF8Encoding($false)))
        & $expectB ((Read-SelectedTag $ptr) -eq '') 'pointer: a tag that is a path should read as no pick'
        [System.IO.File]::WriteAllText($ptr, '[1,2,3]', (New-Object System.Text.UTF8Encoding($false)))
        & $expectB ((Read-SelectedTag $ptr) -eq '') 'pointer: the wrong shape should read as no pick'
        & $expectB ((Resolve-SelectedTag -Wanted '' -Stored $left) -eq 'build-313-3c15a66') 'pointer: no pick should mean the newest build'
        & $expectB ((Resolve-SelectedTag -Wanted 'build-999-bad0000' -Stored $left) -eq 'build-313-3c15a66') 'pointer: a pick that is not stored should mean the newest build'
        & $expectB ((Resolve-SelectedTag -Wanted 'build-304-497d4f7' -Stored $left) -eq 'build-304-497d4f7') 'pointer: a stored pick should stay'
        & $expectB ((Resolve-SelectedTag -Wanted 'x' -Stored @()) -eq '') 'pointer: no builds should mean no pick'

        # After Get latest code: the newest-build user moves up, the one who picked an older build stays.
        $before = @('build-308-2808722', 'build-304-497d4f7', 'build-301-ac5e41e')
        $after = @('build-313-3c15a66', 'build-308-2808722', 'build-304-497d4f7')
        & $expectB ((Get-TagAfterDownload -Before $before -After $after -Selected 'build-308-2808722') -eq 'build-313-3c15a66') 'after download: the user on the newest build should move to the new newest'
        & $expectB ((Get-TagAfterDownload -Before $before -After $after -Selected 'build-304-497d4f7') -eq 'build-304-497d4f7') 'after download: a build picked on purpose should stay picked'
        & $expectB ((Get-TagAfterDownload -Before @() -After $after -Selected '') -eq 'build-313-3c15a66') 'after download: a first download should pick the newest'
        & $expectB ((Get-TagAfterDownload -Before $before -After $after -Selected 'build-301-ac5e41e') -eq 'build-313-3c15a66') 'after download: a pick that was removed should move to the newest'

        # The status line after Get latest code: a build picked on purpose is not silently left in use.
        $newer = @('build-320-9999999', 'build-313-3c15a66', 'build-308-2808722')
        $msg = Get-DownloadStatusText -Status 'downloaded' -Downloaded @('build-320-9999999') -After $newer -Selected 'build-308-2808722'
        & $expectB (($msg.Text -eq 'Downloaded build 320. Still using build 308 (you picked it). Pick build 320 in the drop-down to use it.') -and ($msg.Kind -eq 'info')) ('status: an older pick should be named, got: ' + $msg.Text)
        $msg = Get-DownloadStatusText -Status 'current' -Downloaded @() -After $newer -Selected 'build-308-2808722'
        & $expectB ($msg.Text -eq 'You already have the latest code. Still using build 308 (you picked it). Pick build 320 in the drop-down to use it.') ('status: an older pick should be named when nothing was fetched, got: ' + $msg.Text)
        $msg = Get-DownloadStatusText -Status 'downloaded' -Downloaded @('build-320-9999999') -After $newer -Selected 'build-320-9999999'
        & $expectB (($msg.Text -eq 'Downloaded build 320. Ready to upload.') -and ($msg.Kind -eq 'success')) ('status: the newest pick should say ready, got: ' + $msg.Text)
        $msg = Get-DownloadStatusText -Status 'current' -Downloaded @() -After $newer -Selected 'build-320-9999999'
        & $expectB ($msg.Text -eq 'You already have the latest code.') ('status: current on the newest should keep its old text, got: ' + $msg.Text)
        $msg = Get-DownloadStatusText -Status 'downloaded' -Downloaded @('build-308-2808722', 'build-304-497d4f7') -After $newer -Selected 'build-320-9999999'
        & $expectB (($msg.Text -eq 'Downloaded 2 builds (build 308, build 304). Using build 320.') -and ($msg.Kind -eq 'info')) ('status: older builds fetched while another is in use should name the one in use, got: ' + $msg.Text)

        # Moving a single-build install forward: project\ and version.json become builds\<tag>.
        $legacy = Join-Path $buildRoot 'legacy'
        $old = & $mkBuild $legacy 'build-290-0a0a0a0' '2026-11-06T00:00:00Z'
        Move-Item -LiteralPath $old -Destination (Join-Path $legacy 'project')
        Move-Item -LiteralPath (Join-Path $legacy 'project\version.json') -Destination (Join-Path $legacy 'version.json')
        Remove-Item -LiteralPath (Join-Path $legacy 'builds') -Recurse -Force
        $heldHash = & $sha (Join-Path $legacy 'project\bin\hot.package.bin')
        $InstallDir = $legacy
        $script:SelectedFile = Join-Path $legacy 'selected.json'
        try {
            Initialize-Builds
            & $expectB ((Test-BuildComplete (Join-Path $legacy 'builds\build-290-0a0a0a0')) -and (-not (Test-Path (Join-Path $legacy 'project'))) -and (-not (Test-Path (Join-Path $legacy 'version.json')))) 'legacy: project and version.json should have moved into builds\<tag>'
            & $expectB (($script:SelectedTag -eq 'build-290-0a0a0a0') -and ((Read-SelectedTag $script:SelectedFile) -eq 'build-290-0a0a0a0')) 'legacy: the moved build should be the picked one, and the pick saved'
            & $expectB (($script:ProjectDir -eq (Join-Path $legacy 'builds\build-290-0a0a0a0')) -and ((& $sha (Join-Path $script:BinDir 'hot.package.bin')) -eq $heldHash)) 'legacy: the moved build should be the one the paths point at, bytes unchanged'
            Initialize-Builds
            & $expectB (@(Get-StoredBuilds $legacy).Count -eq 1) 'legacy: running the move twice should change nothing'
        } finally { $InstallDir = $savedInstallDir; $script:SelectedFile = $savedSelectedFile }
        # A version.json that cannot be read leaves the old folder alone.
        $bad = Join-Path $buildRoot 'badlegacy'
        New-Item -ItemType Directory -Path (Join-Path $bad 'project\bin') -Force | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $bad 'version.json'), '{ not json', (New-Object System.Text.UTF8Encoding($false)))
        & $expectB (((Move-LegacyProject -InstallDir $bad) -eq '') -and (Test-Path (Join-Path $bad 'project\bin')) -and (Test-Path (Join-Path $bad 'version.json'))) 'legacy: a damaged version.json should leave project\ where it is'

        # A cut right after the rename (the new folder in place, nothing else done) still leaves a whole build.
        $cut = Join-Path $buildRoot 'cutlegacy'
        $cutOld = & $mkBuild $cut 'build-291-0b0b0b0' '2026-11-06T00:00:00Z'
        Move-Item -LiteralPath $cutOld -Destination (Join-Path $cut 'project')
        Move-Item -LiteralPath (Join-Path $cut 'project\version.json') -Destination (Join-Path $cut 'version.json')
        Remove-Item -LiteralPath (Join-Path $cut 'builds') -Recurse -Force
        $script:CutMoves = 0
        function Move-Item { param([string]$LiteralPath, [string]$Destination) $script:CutMoves++; if ($script:CutMoves -eq 1) { Microsoft.PowerShell.Management\Move-Item -LiteralPath $LiteralPath -Destination $Destination; throw 'cut' } }
        try { [void](Move-LegacyProject -InstallDir $cut) } finally { Remove-Item function:Move-Item -ErrorAction SilentlyContinue }
        & $expectB (Test-BuildComplete (Join-Path $cut 'builds\build-291-0b0b0b0')) 'legacy: a cut right after the rename should leave a whole build'
        # If the move cannot be done, the window keeps reading the old layout, and a folder that is no longer
        # a whole build (a delete that hit a locked file) is cleared at the next start.
        $InstallDir = $bad
        $script:SelectedFile = Join-Path $bad 'selected.json'
        try {
            New-Item -ItemType Directory -Path (Join-Path $bad 'builds\build-111-aaaaaaa\bin') -Force | Out-Null
            Initialize-Builds
            & $expectB (($script:SelectedTag -eq '') -and ($script:VersionFile -eq (Join-Path $bad 'version.json')) -and ($script:ProjectDir -eq (Join-Path $bad 'project'))) 'legacy: when the move fails the paths should stay on the old layout'
            & $expectB (-not (Test-Path (Join-Path $bad 'builds\build-111-aaaaaaa'))) 'leftovers: a folder that is not a whole build should be cleared at start'
        } finally { $InstallDir = $savedInstallDir; $script:SelectedFile = $savedSelectedFile; Set-SelectedBuild '' }

        # Picking a build changes the folder an upload uses. Two builds with different bytes, a stand-in for pros.exe
        # that writes down the folder it ran in and the hash of the hot file it was given.
        $pick = Join-Path $buildRoot 'pick'
        $d313 = & $mkBuild $pick 'build-313-3c15a66' '2026-11-07T11:36:00Z'
        $d308 = & $mkBuild $pick 'build-308-2808722' '2026-11-07T11:01:00Z'
        $fakePros = Join-Path $buildRoot 'fakepros'
        New-Item -ItemType Directory -Path $fakePros -Force | Out-Null
        [System.IO.File]::WriteAllLines((Join-Path $fakePros 'pros.cmd'), @('@echo off', 'echo %CD%> "%~dp0cwd.txt"', 'certutil -hashfile "bin\hot.package.bin" SHA256 | findstr /v ":" > "%~dp0hash.txt"', 'echo Finished uploading', 'exit /b 0'))
        $seenHash = { ((Get-Content -LiteralPath (Join-Path $fakePros 'hash.txt') -ErrorAction SilentlyContinue | Select-Object -First 1) -replace '\s', '').ToLowerInvariant() }
        $InstallDir = $pick
        $script:SelectedFile = Join-Path $pick 'selected.json'
        try {
            Set-SelectedBuild 'build-308-2808722' -Save
            & $expectB (($script:ProjectDir -eq $d308) -and ($script:BinDir -eq (Join-Path $d308 'bin')) -and ((Read-SelectedTag $script:SelectedFile) -eq 'build-308-2808722')) 'pick: choosing 308 should point the project, bin, and version paths at 308 and save the pick'
            & $expectB ((Test-HaveCode) -and ((Get-InstalledBuild).tag -eq 'build-308-2808722')) 'pick: the build information should be 308''s'
            $run = Invoke-RobotUpload -ProsExe (Join-Path $fakePros 'pros.cmd') -ProjectDir $script:ProjectDir -Slot 1 -Name 'Scourge' -TimeoutSec 60
            & $expectB (((& $seenHash) -eq (& $sha (Join-Path $d308 'bin\hot.package.bin'))) -and ((& $seenHash) -ne (& $sha (Join-Path $d313 'bin\hot.package.bin')))) 'pick: uploading with 308 picked should hand PROS 308''s hot file, not 313''s'
            & $expectB ((Get-UploadOutcome -Run $run -Slot 1).Ok) 'pick: the stand-in upload should read as a success'
            Set-SelectedBuild 'build-313-3c15a66' -Save
            $run = Invoke-RobotUpload -ProsExe (Join-Path $fakePros 'pros.cmd') -ProjectDir $script:ProjectDir -Slot 1 -Name 'Scourge' -TimeoutSec 60
            & $expectB (((& $seenHash) -eq (& $sha (Join-Path $d313 'bin\hot.package.bin'))) -and ((Get-Content -LiteralPath (Join-Path $fakePros 'cwd.txt') -Raw).Trim() -like ('*' + 'build-313-3c15a66'))) 'pick: picking 313 again should hand PROS 313''s hot file'
            # A test mode builds its staging folder from the picked build's own mode file.
            $mode = $script:Modes[1]
            $stageDir = New-ModeProject -ProjectDir $script:ProjectDir -ModeAsset $mode.Asset -StageDir (Join-Path $pick 'project.mode')
            [void](Invoke-RobotUpload -ProsExe (Join-Path $fakePros 'pros.cmd') -ProjectDir $stageDir -Slot 2 -Name 'Scourge Auton Test' -TimeoutSec 60)
            & $expectB ((& $seenHash) -eq (& $sha (Join-Path $d313 'modes\auton-test-hot.package.bin'))) 'pick: the Auton Test staging folder should carry 313''s auton-test hot file as bin\hot.package.bin'
            Set-SelectedBuild 'build-308-2808722'
            $stageDir = New-ModeProject -ProjectDir $script:ProjectDir -ModeAsset $mode.Asset -StageDir (Join-Path $pick 'project.mode')
            & $expectB ((& $sha (Join-Path $stageDir 'bin\hot.package.bin')) -eq (& $sha (Join-Path $d308 'modes\auton-test-hot.package.bin'))) 'pick: after picking 308 the staged hot file should be 308''s'
            & $expectB ((Test-HaveTester) -and ((Get-ReleaseAssetPath -Root $script:ProjectDir -AssetName 'tester-hot.package.bin') -eq (Join-Path $d308 'tester\bin\hot.package.bin'))) 'pick: the tester files should come from the picked build'
        } finally { $InstallDir = $savedInstallDir; $script:SelectedFile = $savedSelectedFile }

        # A stand-in for the team relay on this computer, served from a background thread. It keeps a list of every address asked for.
        # The relay's build routes answer 401 unless the request carries the session token 'selftest-session'.
        # POST /login answers with that token for the password 'selftest-code' and 401 for any other.
        $port = Get-Random -Minimum 49200 -Maximum 64900
        $base = 'http://127.0.0.1:' + $port
        try {
            $hostListener = New-Object System.Net.HttpListener
            $hostListener.Prefixes.Add($base + '/')
            $hostListener.Start()
        } catch { $hostListener = $null }
        if ($null -eq $hostListener) {
            Write-Host '  (builds download checks skipped: a listener could not start here)'
        } else {
            $hostState = [hashtable]::Synchronized(@{ Routes = [hashtable]::Synchronized(@{}); Hits = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList)); Stop = $false })
            $hostPs = [powershell]::Create()
            [void]$hostPs.AddScript({
                param($L, $S)
                while (-not $S.Stop) {
                    $ar = $L.BeginGetContext($null, $null)
                    while (-not $ar.AsyncWaitHandle.WaitOne(100)) { if ($S.Stop) { return } }
                    $ctx = $L.EndGetContext($ar)
                    [void]$S.Hits.Add($ctx.Request.Url.AbsolutePath + $ctx.Request.Url.Query)
                    $gated = (@('/asset', '/builds', '/manifest', '/download', '/session') -contains $ctx.Request.Url.AbsolutePath)
                    $codeSent = [string]$ctx.Request.Headers['X-Scourge-Session']
                    if (($ctx.Request.Url.AbsolutePath -eq '/login') -and ($ctx.Request.HttpMethod -eq 'POST')) {
                        $sr = New-Object System.IO.StreamReader($ctx.Request.InputStream, [System.Text.Encoding]::UTF8)
                        $loginBody = $sr.ReadToEnd()
                        $sr.Dispose()
                        if ($loginBody -like '*"selftest-code"*') {
                            $loginBytes = [System.Text.Encoding]::UTF8.GetBytes('{"ok":true,"session":"selftest-session","expires":1900000000}')
                            $ctx.Response.StatusCode = 200
                            $ctx.Response.ContentLength64 = $loginBytes.Length
                            $ctx.Response.OutputStream.Write($loginBytes, 0, $loginBytes.Length)
                        } else {
                            $ctx.Response.StatusCode = 401
                        }
                        $ctx.Response.Close()
                        continue
                    }
                    # A route with its query wins over the plain path.
                    $bytes = $S.Routes[$ctx.Request.Url.AbsolutePath + $ctx.Request.Url.Query]
                    if ($null -eq $bytes) { $bytes = $S.Routes[$ctx.Request.Url.AbsolutePath] }
                    if ($gated -and ($codeSent -ne 'selftest-session')) {
                        $ctx.Response.StatusCode = 401
                    } elseif ($null -eq $bytes) {
                        $ctx.Response.StatusCode = 404
                    } else {
                        $ctx.Response.StatusCode = 200
                        $ctx.Response.ContentLength64 = $bytes.Length
                        $ctx.Response.OutputStream.Write($bytes, 0, $bytes.Length)
                    }
                    $ctx.Response.Close()
                }
            }).AddArgument($hostListener).AddArgument($hostState)
            $hostHandle = $hostPs.BeginInvoke()

            $utf8 = New-Object System.Text.UTF8Encoding($false)
            $relUrl = $base
            $allFiles = @($script:AssetNames + $script:TesterAssetNames + @('auton-test-hot.package.bin', 'drive-test-hot.package.bin', 'autopath-hot.package.bin'))
            $sha256Of = { param([byte[]]$b) $h = [System.Security.Cryptography.SHA256]::Create(); try { ([BitConverter]::ToString($h.ComputeHash($b))).Replace('-', '').ToLowerInvariant() } finally { $h.Dispose() } }
            # The relay's /builds answer: the published builds, the one marked Latest, and full-builds.json as full_builds.
            $bState = @{ Tags = (New-Object System.Collections.ArrayList); When = @{}; Latest = ''; Full = $null }
            $pushBuilds = {
                $rels = @($bState.Tags | ForEach-Object { @{ tag = [string]$_; name = [string]$_; published_at = [string]$bState.When[[string]$_] } })
                $lat = $null
                if ($bState.Latest) { $lat = [string]$bState.Latest }
                $doc = @{ ok = $true; latest = $lat; releases = $rels; full_builds = $bState.Full }
                $hostState.Routes['/builds'] = $utf8.GetBytes(($doc | ConvertTo-Json -Depth 8 -Compress))
            }
            # Puts one build on the stand-in. Damage names a file whose served bytes differ from its fingerprint.
            $publish = {
                param([string]$Tag, [string]$BuiltAt, [string]$Damage = '')
                $fp = @{}
                foreach ($f in $allFiles) {
                    $good = $utf8.GetBytes($Tag + '|' + $f)
                    $fp[$f] = & $sha256Of $good
                    $served = $good
                    if ($f -eq $Damage) { $served = $utf8.GetBytes('damaged ' + $Tag + '|' + $f) }
                    $hostState.Routes['/asset?tag=' + $Tag + '&name=' + $f] = $served
                }
                $json = @{ tag = $Tag; title = ('Build ' + $Tag); notes = 'Built from abc1234: Build 1'; built_at = $BuiltAt; sha256 = $fp } | ConvertTo-Json -Depth 4
                $hostState.Routes['/asset?tag=' + $Tag + '&name=release.json'] = $utf8.GetBytes($json)
                if (-not $bState.When.ContainsKey($Tag)) { [void]$bState.Tags.Add($Tag) }
                $bState.When[$Tag] = $BuiltAt
                & $pushBuilds
                return $json
            }
            $setLatest = {
                param([string]$Json)
                $hostState.Routes['/asset?tag=latest&name=release.json'] = $utf8.GetBytes($Json)
                $bState.Latest = [string](($Json | ConvertFrom-Json).tag)
                & $pushBuilds
            }
            $fileHits = { @($hostState.Hits | Where-Object { $_ -match '^/asset\?tag=build-.*&name=.*\.(bin|pros)$' }).Count }
            $newSync = { @{ Log = (New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]') } }
            $syncLines = { param($S) $o = New-Object System.Collections.Generic.List[string]; $l = $null; while ($S.Log.TryDequeue([ref]$l)) { $o.Add($l) }; ($o.ToArray() -join "`n") }
            # full-builds.json on the stand-in (full_builds in /builds): the tags given, each with a note. $null takes the file away.
            $setFull = {
                param($Tags)
                if ($null -eq $Tags) { $bState.Full = $null } else { $bState.Full = @{ version = 1; builds = @(@($Tags) | ForEach-Object { @{ tag = [string]$_; note = ('note ' + $_) } }) } }
                & $pushBuilds
            }
            # Get latest code the way the window runs it, with this install's own saved full-builds list.
            $getLatest = {
                param([string]$Inst, [string]$Selected = '', [string[]]$KeptTags = @(), $SyncObj = $null)
                New-Item -ItemType Directory -Path $Inst -Force | Out-Null
                Save-LatestRelease -RelayBase $relUrl -Code 'selftest-session' -InstallDir $Inst -AssetNames $script:AssetNames -SelectedTag $Selected -FullBuildsCache (Join-Path $Inst 'full-builds.json') -KeptTags $KeptTags -FullCount 3 -Sync $SyncObj
            }
            $storedTags = { param([string]$Inst) (@(Get-StoredBuilds $Inst | ForEach-Object { $_.Tag }) -join ',') }

            # A work session makes several builds; only its last one is a full build. Get latest code brings
            # the newest build and the last three full builds, never the test builds in between.
            $inst1 = Join-Path $buildRoot 'dl1'
            $t313 = 'build-313-3c15a66'; $t308 = 'build-308-2808722'; $t304 = 'build-304-497d4f7'; $t301 = 'build-301-ac5e41e'
            $t309 = 'build-309-0909090'; $t310 = 'build-310-1010101'
            foreach ($pt in @(@($t301, '2026-11-07T07:19:00Z'), @($t304, '2026-11-07T08:48:00Z'), @($t308, '2026-11-07T11:01:00Z'), @($t309, '2026-11-07T11:10:00Z'), @($t310, '2026-11-07T11:20:00Z'))) { [void](& $publish $pt[0] $pt[1]) }
            & $setLatest (& $publish $t313 '2026-11-07T11:36:00Z')
            & $setFull @($t308, $t304, $t301)
            $s1 = & $newSync
            $r1 = & $getLatest $inst1 '' @() $s1
            & $expectB (($r1.Status -eq 'downloaded') -and (@($r1.Downloaded).Count -eq 4) -and ((& $storedTags $inst1) -eq ($t313 + ',' + $t308 + ',' + $t304 + ',' + $t301)) -and ($r1.FullStatus -eq 'ok')) ('download: first run should store the newest 313 and full builds 308, 304, 301, got ' + $r1.Status + ' ' + (& $storedTags $inst1) + ' ' + $r1.Error + ' ' + (& $syncLines $s1))
            & $expectB ((-not (Test-Path (Join-Path $inst1 ('builds\' + $t310)))) -and (-not (Test-Path (Join-Path $inst1 ('builds\' + $t309))))) 'download: test builds between full builds are not downloaded'
            & $expectB (@(@($hostState.Hits) | Where-Object { $_ -eq '/builds' }).Count -ge 1) 'download: the full-builds list is asked for from the relay''s /builds'
            & $expectB (@(@($hostState.Hits) | Where-Object { $_ -like '*github*' }).Count -eq 0) 'download: nothing is asked of GitHub'
            & $expectB (((Read-FullBuildsCache (Join-Path $inst1 'full-builds.json')).Builds | ForEach-Object { $_.Tag }) -join ',' -eq ($t308 + ',' + $t304 + ',' + $t301)) 'download: the full-builds list is saved next to selected.json'
            & $expectB ((Test-Path (Join-Path $inst1 ('builds\' + $t313 + '\tester\bin\hot.package.bin'))) -and (Test-Path (Get-ReleaseAssetPath -Root (Join-Path $inst1 ('builds\' + $t308)) -AssetName 'autopath-hot.package.bin')) -and (Test-Path (Get-ReleaseAssetPath -Root (Join-Path $inst1 ('builds\' + $t308)) -AssetName 'drive-test-hot.package.bin'))) 'download: tester and mode files should be stored per build'
            & $expectB (-not (@(Get-ChildItem (Join-Path $inst1 'builds') -Directory | Where-Object { $_.Name -match '\.(download|old)$' }).Count)) 'download: no .download folder should be left behind'
            & $expectB (((& $sha (Join-Path $inst1 ('builds\' + $t308 + '\bin\hot.package.bin'))) -eq (& $sha256Of ($utf8.GetBytes($t308 + '|hot.package.bin')))) -and ((Get-StoredBuilds $inst1)[1].BuiltAt -eq '2026-11-07T11:01:00Z')) 'download: a stored build should hold its own bytes and its own build time'
            $hitsBefore = & $fileHits
            $r2 = & $getLatest $inst1 $t313
            & $expectB (($r2.Status -eq 'current') -and (@($r2.Downloaded).Count -eq 0) -and ((& $fileHits) -eq $hitsBefore)) ('download: a second run should fetch no file, got ' + $r2.Status + ' with ' + ((& $fileHits) - $hitsBefore) + ' file requests')

            # Slot 4 resolves per release: Cascade Only when the release lists it, else Auto Pathing, else none.
            # Both listed means Cascade Only, and the Auto Pathing file is not even asked for.
            $instSlot4 = Join-Path $buildRoot 'dl-slot4'
            New-Item -ItemType Directory -Path $instSlot4 -Force | Out-Null
            $slot4Cases = @(
                @{ Tag = 'build-330-3030303'; Lists = @('cascade-hot.package.bin'); Want = 'Cascade Only' },
                @{ Tag = 'build-331-3131313'; Lists = @('cascade-hot.package.bin', 'autopath-hot.package.bin'); Want = 'Cascade Only' },
                @{ Tag = 'build-332-3232323'; Lists = @('autopath-hot.package.bin'); Want = 'Auto Pathing' },
                @{ Tag = 'build-333-3333333'; Lists = @(); Want = '' })
            foreach ($case in $slot4Cases) {
                $tg = $case.Tag
                $fpS = @{}
                foreach ($f in @($script:AssetNames + @('auton-test-hot.package.bin', 'drive-test-hot.package.bin', 'cascade-hot.package.bin', 'autopath-hot.package.bin'))) {
                    $good = $utf8.GetBytes($tg + '|' + $f)
                    $hostState.Routes['/asset?tag=' + $tg + '&name=' + $f] = $good
                    if (($script:AssetNames -contains $f) -or ($f -like '*-test-hot.package.bin') -or ($case.Lists -contains $f)) { $fpS[$f] = & $sha256Of $good }
                }
                $relS = @{ Tag = $tg; Name = $tg; Notes = 'Built from abc1234: Build 1'; BuiltAt = '2026-11-12T00:00:00Z'; Sha256 = $fpS }
                $gotRes = Save-ReleaseBuild -Release $relS -RelayBase $relUrl -Code 'selftest-session' -InstallDir $instSlot4 -AssetNames $script:AssetNames
                $dirS = Join-Path $instSlot4 ('builds\' + $tg)
                $hasC = Test-Path (Get-ReleaseAssetPath -Root $dirS -AssetName 'cascade-hot.package.bin')
                $hasA = Test-Path (Get-ReleaseAssetPath -Root $dirS -AssetName 'autopath-hot.package.bin')
                $resolved = Resolve-SlotFour -Names @($fpS.Keys | ForEach-Object { [string]$_ }) -Tag $tg
                $gotLabel = ''
                if ($null -ne $resolved) { $gotLabel = [string]$resolved.Label }
                $slotsS = @(Get-BuildSlots -Root $dirS)
                $diskLabel = ''
                if ($slotsS[3].Present) { $diskLabel = [string]$slotsS[3].Mode.Label }
                & $expectB (($gotRes.Status -eq 'downloaded') -and ($gotLabel -eq $case.Want) -and ($diskLabel -eq $case.Want)) ('slot 4 ' + $tg + ': expected "' + $case.Want + '", release says "' + $gotLabel + '", folder says "' + $diskLabel + '" (' + $gotRes.Status + ' ' + $gotRes.Error + ')')
                $wantC = ($case.Lists -contains 'cascade-hot.package.bin')
                $wantA = (($case.Lists -contains 'autopath-hot.package.bin') -and (-not $wantC))
                & $expectB (($hasC -eq $wantC) -and ($hasA -eq $wantA)) ('slot 4 ' + $tg + ': cascade stored ' + $hasC + ' (want ' + $wantC + '), autopath stored ' + $hasA + ' (want ' + $wantA + ')')
                if ($wantC) { & $expectB ((Test-Path (Join-Path $dirS 'modes\cascade-hot.package.bin')) -and (-not (Test-Path (Join-Path $dirS 'bin\cascade-hot.package.bin')))) ('slot 4 ' + $tg + ': the Cascade Only file belongs in modes, not bin') }
            }
            & $expectB (@(@($hostState.Hits) | Where-Object { $_ -like '*tag=build-331-3131313&name=autopath-hot.package.bin*' }).Count -eq 0) 'slot 4: a release that lists Cascade Only should not download the Auto Pathing file'
            & $expectB (($null -eq (Resolve-SlotFour)) -and ($null -eq (Resolve-SlotFour -Names @() -Tag 'build-500-5050505'))) 'slot 4: a release with no slot 4 file has none'
            # Build 437 onward ships the Cascade Only program under the old autopath file name.
            $r436 = Resolve-SlotFour -Names @('autopath-hot.package.bin') -Tag 'build-436-4364364'
            $r437 = Resolve-SlotFour -Names @('autopath-hot.package.bin') -Tag 'build-437-a4bd37d'
            $r437c = Resolve-SlotFour -Names @('autopath-hot.package.bin', 'cascade-hot.package.bin') -Tag 'build-437-a4bd37d'
            $rOdd = Resolve-SlotFour -Names @('autopath-hot.package.bin') -Tag 'not-a-build-tag'
            & $expectB (($r436.Label -ceq 'Auto Pathing') -and ($r436.Name -ceq 'Scourge Auto Pathing') -and ($r436.Asset -ceq 'autopath-hot.package.bin')) 'slot 4: build 436 with the autopath file is the real Auto Pathing'
            & $expectB (($r437.Label -ceq 'Cascade Only') -and ($r437.Name -ceq 'Scourge Cascade') -and ($r437.Asset -ceq 'autopath-hot.package.bin')) 'slot 4: build 437 with the autopath file is Cascade Only, using that file'
            & $expectB (($r437c.Label -ceq 'Cascade Only') -and ($r437c.Asset -ceq 'cascade-hot.package.bin')) 'slot 4: the Cascade Only file wins when both are there'
            & $expectB ($rOdd.Label -ceq 'Auto Pathing') 'slot 4: a tag with no build number keeps Auto Pathing'
            # Download and folder slots go through the same rule: build 437 stores the autopath file and shows Cascade Only.
            $t437 = 'build-437-a4bd37d'
            $fp437 = @{}
            foreach ($f in @($script:AssetNames + @('auton-test-hot.package.bin', 'drive-test-hot.package.bin', 'autopath-hot.package.bin'))) {
                $good = $utf8.GetBytes($t437 + '|' + $f)
                $hostState.Routes['/asset?tag=' + $t437 + '&name=' + $f] = $good
                $fp437[$f] = & $sha256Of $good
            }
            $rel437 = @{ Tag = $t437; Name = $t437; Notes = 'Built from abc1234: Build 1'; BuiltAt = '2026-11-12T00:00:00Z'; Sha256 = $fp437 }
            $got437 = Save-ReleaseBuild -Release $rel437 -RelayBase $relUrl -Code 'selftest-session' -InstallDir $instSlot4 -AssetNames $script:AssetNames
            $slots437 = @(Get-BuildSlots -Root (Join-Path $instSlot4 ('builds\' + $t437)))
            & $expectB (($got437.Status -eq 'downloaded') -and $slots437[3].Present -and ($slots437[3].Mode.Label -ceq 'Cascade Only') -and ($slots437[3].Mode.Asset -ceq 'autopath-hot.package.bin')) ('slot 4: build 437 should download the autopath file as Cascade Only, got ' + $got437.Status + ' / ' + $slots437[3].Mode.Label)

            # Four more pushes in one session (320 to 323); the session's last build, 323, is not listed yet.
            # Only the newest comes down. A build left from 2.7.0 (299) that nothing lists goes; the picked one stays.
            $t320 = 'build-320-2020202'; $t321 = 'build-321-2121212'; $t322 = 'build-322-2222222'; $t323 = 'build-323-2323232'; $t299 = 'build-299-9999999'
            foreach ($pt in @(@($t320, '2026-11-08T09:00:00Z'), @($t321, '2026-11-08T09:10:00Z'), @($t322, '2026-11-08T09:20:00Z'))) { [void](& $publish $pt[0] $pt[1]) }
            & $setLatest (& $publish $t323 '2026-11-08T09:30:00Z')
            [void](& $mkBuild $inst1 $t299 '2026-11-06T00:00:00Z')
            $hitsBefore = & $fileHits
            $r3 = & $getLatest $inst1 $t313
            & $expectB (($r3.Status -eq 'downloaded') -and (($r3.Downloaded -join ',') -eq $t323) -and ((& $storedTags $inst1) -eq ($t323 + ',' + $t313 + ',' + $t308 + ',' + $t304 + ',' + $t301)) -and (($r3.Evicted -join ',') -eq $t299)) ('download: the newest test build comes down, the picked 313 stays, 299 goes, got ' + (& $storedTags $inst1) + ', evicted ' + ($r3.Evicted -join ','))
            & $expectB (((& $fileHits) - $hitsBefore) -eq $allFiles.Count) ('download: only the new build''s ' + $allFiles.Count + ' files should be fetched, got ' + ((& $fileHits) - $hitsBefore))
            # A kept build stays when it is neither picked, newest, nor full.
            $r4 = & $getLatest $inst1 $t323 @($t313)
            & $expectB (((& $storedTags $inst1) -eq ($t323 + ',' + $t313 + ',' + $t308 + ',' + $t304 + ',' + $t301)) -and (@($r4.Evicted).Count -eq 0)) ('download: a kept build must stay, got ' + (& $storedTags $inst1))
            # Once it is let go, it goes on the next run.
            $r5 = & $getLatest $inst1 $t323
            & $expectB (((& $storedTags $inst1) -eq ($t323 + ',' + $t308 + ',' + $t304 + ',' + $t301)) -and (($r5.Evicted -join ',') -eq $t313)) ('download: an unkept, unpicked old build goes, got ' + (& $storedTags $inst1))
            # The session ends: 323 is listed as a full build. The last three full builds are now 323, 308, 304,
            # so 301 goes; 323 is the newest and is not counted twice.
            & $setFull @($t301, $t323, $t304, $t308)
            $r6 = & $getLatest $inst1 $t323
            & $expectB (((& $storedTags $inst1) -eq ($t323 + ',' + $t308 + ',' + $t304)) -and (($r6.Evicted -join ',') -eq $t301)) ('download: the last three full builds are what stays, got ' + (& $storedTags $inst1))
            # A full build that is not here yet (an older one listed later) is fetched on the next run.
            & $setFull @($t323, $t308, $t310, $t304)
            $r7 = & $getLatest $inst1 $t323
            & $expectB ((($r7.Downloaded -join ',') -eq $t310) -and ((& $storedTags $inst1) -eq ($t323 + ',' + $t310 + ',' + $t308)) -and (($r7.Evicted -join ',') -eq $t304)) ('download: a newly listed full build should come down and the fourth go, got ' + (& $storedTags $inst1))

            # The published list cannot be read: the saved copy is used. A damaged published copy is not saved over it.
            [System.IO.File]::WriteAllText((Join-Path $inst1 'full-builds.json'), ('{"version":1,"builds":[{"tag":"' + $t323 + '","note":"a"},{"tag":"' + $t308 + '","note":"b"},{"tag":"' + $t310 + '","note":"c"}]}'), $utf8)
            $bState.Full = @{ builds = 'broken' }
            & $pushBuilds
            $s5 = & $newSync
            $r8 = & $getLatest $inst1 $t323 @() $s5
            & $expectB (($r8.Status -eq 'current') -and ($r8.FullStatus -eq 'cache') -and ((& $storedTags $inst1) -eq ($t323 + ',' + $t310 + ',' + $t308)) -and ((& $syncLines $s5) -like '*saved list*')) ('download: a damaged published list should fall back to the saved copy, got ' + $r8.FullStatus + ' ' + (& $storedTags $inst1))
            & $expectB (((Read-FullBuildsCache (Join-Path $inst1 'full-builds.json')).Builds.Count -eq 3)) 'download: a damaged published list must not replace the saved copy'
            & $setFull $null
            $r9 = & $getLatest $inst1 $t323
            & $expectB (($r9.Status -eq 'current') -and ($r9.FullStatus -eq 'cache')) 'download: a missing published list should fall back to the saved copy'
            # A published list that is readable JSON but names no full builds (emptied, or a version this app does
            # not know) is damaged too: the saved copy stays, and the full builds it names stay on disk.
            foreach ($emptyish in @('{"version":1,"builds":[]}', ('{"version":2,"builds":[{"tag":"' + $t323 + '","note":"a"}]}'))) {
                $bState.Full = ($emptyish | ConvertFrom-Json)
                & $pushBuilds
                $rE = & $getLatest $inst1 $t323
                & $expectB (($rE.FullStatus -eq 'cache') -and (@($rE.Evicted).Count -eq 0) -and ((& $storedTags $inst1) -eq ($t323 + ',' + $t310 + ',' + $t308)) -and ((Read-FullBuildsCache (Join-Path $inst1 'full-builds.json')).Builds.Count -eq 3)) ('download: the published list ' + $emptyish + ' must not replace the saved copy or remove full builds, got ' + $rE.FullStatus + ' ' + (& $storedTags $inst1))
            }
            & $setFull $null
            # No published list and no saved copy: the newest still comes down, nothing is removed, and Details says why.
            $inst4 = Join-Path $buildRoot 'dl4'
            [void](& $mkBuild $inst4 $t299 '2026-11-06T00:00:00Z')
            $s4 = & $newSync
            $r10 = & $getLatest $inst4 '' @() $s4
            $log4 = & $syncLines $s4
            & $expectB (($r10.Status -eq 'downloaded') -and ($r10.FullStatus -eq 'none') -and ((& $storedTags $inst4) -eq ($t323 + ',' + $t299)) -and ($log4 -like '*Full builds unavailable*') -and ($log4 -like '*No old builds were removed*')) ('download: with no full-builds list only the newest should come down and nothing go, got ' + (& $storedTags $inst4) + ' / ' + $log4)
            # A damaged kept.json: which builds were kept is unknown, so Get latest code removes nothing and Details
            # says why. This runs the download job's own body with the arguments the window builds from kept.json.
            $inst6 = Join-Path $buildRoot 'dl6'
            [void](& $mkBuild $inst6 $t299 '2026-11-06T00:00:00Z')
            [System.IO.File]::WriteAllText((Join-Path $inst6 'kept.json'), ('{ "version": 1, "kept": { "' + $t299 + '": { "name": "Old sk'), $utf8)
            & $setFull @($t323, $t308)
            $k6 = Read-KeptBuilds (Join-Path $inst6 'kept.json')
            $s6 = & $newSync
            $runDownload = { param($JobArgs, $SyncObj) $A = $JobArgs; $Sync = $SyncObj; & $DownloadBody }
            $r16 = & $runDownload @{ RelayBase = $relUrl; Code = 'selftest-session'; InstallDir = $inst6; AssetNames = $script:AssetNames; SelectedTag = ''
                FullBuildsCache = (Join-Path $inst6 'full-builds.json'); KeptTags = @($k6.Kept.Keys); KeptDamaged = [bool]$k6.Damaged; FullCount = 3 } $s6
            $log6 = & $syncLines $s6
            & $expectB (($r16.Status -eq 'downloaded') -and (@($r16.Evicted).Count -eq 0) -and ((& $storedTags $inst6) -eq ($t323 + ',' + $t308 + ',' + $t299)) -and ($log6 -like '*No old builds were removed*kept.json*')) ('download: with a damaged kept.json nothing should be removed and Details should say why, got ' + (& $storedTags $inst6) + ' / ' + $log6)
            & $setFull $null

            # One damaged file fails only its own build.
            $inst2 = Join-Path $buildRoot 'dl2'
            $t340 = 'build-340-aaaaaaa'; $t335 = 'build-335-bbbbbbb'; $t330 = 'build-330-ccccccc'
            [void](& $publish $t330 '2026-11-09T01:00:00Z')
            [void](& $publish $t335 '2026-11-09T02:00:00Z' 'cold.package.bin')
            & $setLatest (& $publish $t340 '2026-11-09T03:00:00Z')
            & $setFull @($t340, $t335, $t330)
            $s2 = & $newSync
            $r11 = & $getLatest $inst2 '' @() $s2
            & $expectB (($r11.Status -eq 'downloaded') -and ((& $storedTags $inst2) -eq ($t340 + ',' + $t330)) -and $r11.Failed.ContainsKey($t335) -and ($r11.Failed[$t335] -like '*SHA-256*')) ('download: a damaged full build should fail alone, got ' + (& $storedTags $inst2) + ' ' + ($r11.Failed.Keys -join ','))
            & $expectB (-not (Test-Path (Join-Path $inst2 ('builds\' + $t335 + '*')))) 'download: the damaged build should leave no folder behind'
            & $expectB ((& $syncLines $s2) -like ('*' + $t335 + '*')) 'download: the Details log should name the build that failed'
            # The next run, with the file fixed, fetches just that build.
            [void](& $publish $t335 '2026-11-09T02:00:00Z')
            $hitsBefore = & $fileHits
            $r12 = & $getLatest $inst2
            & $expectB (((@(Get-StoredBuilds $inst2).Count) -eq 3) -and (($r12.Downloaded -join ',') -eq $t335) -and (((& $fileHits) - $hitsBefore) -eq $allFiles.Count)) 'download: after the fix only the failed build should be fetched'
            # A damaged newest build is an error, and the builds already stored are left alone.
            $inst3 = Join-Path $buildRoot 'dl3'
            [void](& $mkBuild $inst3 $t330 '2026-11-09T01:00:00Z')
            [void](& $mkBuild $inst3 $t299 '2026-11-06T00:00:00Z')
            & $setLatest (& $publish $t340 '2026-11-09T03:00:00Z' 'hot.package.bin')
            $r13 = & $getLatest $inst3
            & $expectB (($r13.Status -eq 'error') -and ($r13.Error -like '*SHA-256*') -and (@($r13.Evicted).Count -eq 0) -and ((& $storedTags $inst3) -eq ($t335 + ',' + $t330 + ',' + $t299))) ('download: a damaged newest build should be an error that removes nothing (the full builds still come down), got ' + (& $storedTags $inst3))
            [void](& $publish $t340 '2026-11-09T03:00:00Z')
            & $setLatest (& $publish $t340 '2026-11-09T03:00:00Z')
            # A full build whose release.json is missing is skipped, not fatal.
            $inst5 = Join-Path $buildRoot 'dl5'
            $hostState.Routes.Remove('/asset?tag=' + $t335 + '&name=release.json')
            $r14 = & $getLatest $inst5
            & $expectB (($r14.Status -eq 'downloaded') -and ((& $storedTags $inst5) -eq ($t340 + ',' + $t330)) -and $r14.Failed.ContainsKey($t335)) 'download: a full build with no release.json should be skipped'

            # One build by tag (Older build..., or a listed build not here yet): checked against its own release.json, nothing removed.
            $one = Save-OneBuild -RelayBase $relUrl -Code 'selftest-session' -InstallDir $inst5 -AssetNames $script:AssetNames -Tag $t309
            & $expectB ((@('downloaded') -contains $one.Status) -and ($one.Tag -eq $t309) -and ((& $storedTags $inst5) -eq ($t340 + ',' + $t330 + ',' + $t309)) -and ((& $sha (Join-Path $inst5 ('builds\' + $t309 + '\bin\cold.package.bin'))) -eq (& $sha256Of ($utf8.GetBytes($t309 + '|cold.package.bin'))))) ('one build: 309 should be stored and checked, got ' + $one.Status + ' ' + $one.Error + ' ' + (& $storedTags $inst5))
            [void](& $publish $t321 '2026-11-08T09:10:00Z' 'project.pros')
            $one = Save-OneBuild -RelayBase $relUrl -Code 'selftest-session' -InstallDir $inst5 -AssetNames $script:AssetNames -Tag $t321
            & $expectB (($one.Status -eq 'error') -and ($one.Error -like '*SHA-256*') -and (-not (Test-Path (Join-Path $inst5 ('builds\' + $t321 + '*'))))) 'one build: a damaged older build is refused and leaves no folder'
            $one = Save-OneBuild -RelayBase $relUrl -Code 'selftest-session' -InstallDir $inst5 -AssetNames $script:AssetNames -Tag $t335
            & $expectB (($one.Status -eq 'error') -and ($one.Tag -eq $t335) -and ($one.Error -like '*no release information*')) 'one build: a build with no release.json cannot be checked, so it is refused'
            $one = Save-OneBuild -RelayBase $relUrl -Code 'selftest-session' -InstallDir $inst5 -AssetNames $script:AssetNames -Tag '..\x'
            & $expectB ($one.Status -eq 'error') 'one build: a tag that is a path is refused'
            # A picked older build stays until the next Get latest code, which removes it unless it is picked or kept.
            $r15 = & $getLatest $inst5
            & $expectB ((& $storedTags $inst5) -eq ($t340 + ',' + $t330)) ('one build: the next Get latest code removes an older build nobody picked or kept, got ' + (& $storedTags $inst5))

            # The Older build list: the relay's /builds answer, builds only, newest first.
            $lst = Get-ReleaseBuildList -RelayBase $relUrl -Code 'selftest-session'
            & $expectB (($lst.Status -eq 'ok') -and ($lst.Source -eq 'relay') -and ($lst.Builds[0].Tag -eq $t340) -and (@($lst.Builds | Where-Object { $_.Tag -eq $t308 })[0].BuiltAt -eq '2026-11-07T11:01:00Z')) ('older list: the published builds should come newest first with their dates, got ' + $lst.Status + ' ' + $lst.Error + ' ' + (@($lst.Builds | ForEach-Object { $_.Tag }) -join ','))
            $hostState.Routes['/builds'] = $utf8.GetBytes('{"ok":true,"latest":null,"releases":[{"tag":"build-313-3c15a66","name":"x","published_at":"2026-11-07T17:36:00Z"},{"tag":"mac-uploader-1.8.1","name":"x","published_at":"2026-11-07T10:00:00Z"},{"tag":"build-320-2020202","name":"x","published_at":"2026-11-08T09:00:00Z"},{"tag":"build-308-2808722","name":"x","published_at":"2026-11-07T17:01:00Z"},{"tag":"build-313-3c15a66","name":"x","published_at":"2026-11-07T17:36:00Z"}],"full_builds":null}')
            $lst = Get-ReleaseBuildList -RelayBase $relUrl -Code 'selftest-session'
            & $expectB (($lst.Status -eq 'ok') -and ((@($lst.Builds | ForEach-Object { $_.Tag }) -join ',') -eq 'build-320-2020202,build-313-3c15a66,build-308-2808722') -and ($lst.Builds[1].BuiltAt -like '2026-11-07*')) ('older list: 320, 313, 308 with dates, no Mac release and no repeat, got ' + (@($lst.Builds | ForEach-Object { $_.Tag }) -join ','))
            $hostState.Routes['/builds'] = $utf8.GetBytes('{"ok":false,"error":"nope"}')
            $lst = Get-ReleaseBuildList -RelayBase $relUrl -Code 'selftest-session'
            & $expectB (($lst.Status -eq 'error') -and $lst.Error) 'older list: an answer that is not a list of builds is an error'
            $hostState.Routes['/builds'] = $utf8.GetBytes('{"ok":true,"latest":null,"releases":[],"full_builds":null}')
            $lst = Get-ReleaseBuildList -RelayBase $relUrl -Code 'selftest-session'
            & $expectB (($lst.Status -eq 'error') -and $lst.Error) 'older list: a list with no builds is an error'
            $hostState.Routes.Remove('/builds')
            $lst = Get-ReleaseBuildList -RelayBase $relUrl -Code 'selftest-session'
            & $expectB (($lst.Status -eq 'error') -and $lst.Error) 'older list: no /builds answer at all is an error'
            & $pushBuilds
            # The team password: a wrong one is refused with 401 by every gated route, and the answers say so.
            $lst = Get-ReleaseBuildList -RelayBase $relUrl -Code 'wrong'
            & $expectB ($lst.Status -eq 'unauthorized') 'password: the build list with a wrong password should be unauthorized'
            & $expectB ((Get-LatestRelease -RelayBase $relUrl -Code 'wrong').Status -eq 'unauthorized') 'password: release.json with a wrong password should be unauthorized'
            & $expectB ((Get-LatestRelease -RelayBase $relUrl -Code '').Status -eq 'unauthorized') 'password: release.json with no password should be unauthorized'
            $noPass = Save-OneBuild -RelayBase $relUrl -Code 'wrong' -InstallDir (Join-Path $buildRoot 'dl-nopass') -AssetNames $script:AssetNames -Tag $t340
            & $expectB (($noPass.Status -eq 'unauthorized') -and (-not (Test-Path (Join-Path $buildRoot 'dl-nopass\builds')))) 'password: a build download with a wrong password should be unauthorized and store nothing'
            $hostState.Routes['/session'] = $utf8.GetBytes('{"ok":true}')
            & $expectB (((Test-TeamSession -RelayBase $relUrl -Code 'selftest-session').Status -eq 'ok') -and ((Test-TeamSession -RelayBase $relUrl -Code 'wrong').Status -eq 'unauthorized')) 'password: /session should accept the session token and refuse a wrong one'
            $lg = Invoke-TeamLogin -RelayBase $relUrl -Password 'selftest-code'
            & $expectB (($lg.Status -eq 'ok') -and ($lg.Session -eq 'selftest-session') -and ($lg.Expires -gt 0) -and ((Invoke-TeamLogin -RelayBase $relUrl -Password 'wrong').Status -eq 'unauthorized')) 'password: POST /login should give back the session token for the right password and refuse a wrong one'
            & $expectB (@(@($hostState.Hits) | Where-Object { $_ -eq '/login' }).Count -ge 2) 'password: the password goes only to /login'
            & $expectB ((Invoke-TeamLogin -RelayBase 'http://relay.example.invalid' -Password 'x').Status -eq 'error') 'password: a relay address that is not https is never used'
            $hostState.Routes['/manifest?app=windows'] = $utf8.GetBytes('{"ok":true,"version":"9.9.9","sha256":"' + ('ab' * 32) + '","download":"/download?app=windows"}')
            $mf = Get-RemoteUploaderManifest -RelayBase $relUrl -Code 'selftest-session'
            & $expectB (($mf.Status -eq 'ok') -and ($mf.Version -eq '9.9.9') -and ($mf.Sha256 -eq ('ab' * 32)) -and ((Get-RemoteUploaderManifest -RelayBase $relUrl -Code 'wrong').Status -eq 'unauthorized')) 'password: the uploader manifest should come from /manifest and need the password'
            $selfBytes = $utf8.GetBytes("# stand-in uploader script`n")
            $hostState.Routes['/download?app=windows'] = $selfBytes
            $selfCopy = Join-Path $buildRoot 'self-update.ps1'
            [System.IO.File]::WriteAllText($selfCopy, 'old', $utf8)
            $up = Save-UploaderUpdate -RelayBase $relUrl -Code 'selftest-session' -ScriptPath $selfCopy -ExpectedVersion '9.9.9' -ExpectedSha256 (& $sha256Of $selfBytes)
            & $expectB (($up.Status -eq 'updated') -and ((& $sha $selfCopy) -eq (& $sha256Of $selfBytes)) -and (Test-Path ($selfCopy + '.bak'))) ('self-update: the script should be replaced and the old one kept as .bak, got ' + $up.Status + ' ' + $up.Error)
            $up = Save-UploaderUpdate -RelayBase $relUrl -Code 'selftest-session' -ScriptPath $selfCopy -ExpectedVersion '9.9.9' -ExpectedSha256 ('cd' * 32)
            & $expectB (($up.Status -eq 'error') -and ($up.Error -like '*SHA-256*')) 'self-update: a download that does not match the manifest fingerprint should be refused'
            & $expectB ((Save-UploaderUpdate -RelayBase $relUrl -Code 'wrong' -ScriptPath $selfCopy -ExpectedVersion '9.9.9' -ExpectedSha256 (& $sha256Of $selfBytes)).Status -eq 'unauthorized') 'self-update: a wrong password should be unauthorized'

            # The Route Map asks for the picked build's prediction and keeps a copy per build.
            $mapFolder = Join-Path $buildRoot 'docs'
            ${function:Get-ResultsFolder} = { return $mapFolder }.GetNewClosure()
            $mapBody = '{"ok":true,"sim":{"build":313,"tag":"build-313-3c15a66","routes":[]},"recorded":null,"recorded_updated":null,"sim_is_latest":false}'
            $hostState.Routes['/map'] = $utf8.GetBytes($mapBody)
            $hitsBefore = $hostState.Hits.Count
            $m1 = Get-CloudMap -MapUrl ($base + '/map') -Build $t308 -Code 'sample' -CachePath (Get-CloudCachePath $t308)
            $mapHit = @($hostState.Hits | Select-Object -Skip $hitsBefore)
            & $expectB (($mapHit.Count -eq 1) -and ($mapHit[0] -eq ('/map?build=' + $t308))) ('map: the request should carry ?build=<picked tag>, got ' + ($mapHit -join ' '))
            & $expectB (($m1.Status -eq 'ok') -and (Test-Path (Join-Path $mapFolder ('map-cloud-' + $t308 + '.json'))) -and (-not (Test-Path (Join-Path $mapFolder ('map-cloud-' + $t313 + '.json')))) -and (-not (Test-Path (Join-Path $mapFolder 'map-cloud.json')))) 'map: the answer should be saved under the picked build''s own name only'
            $m2 = Get-CloudMap -MapUrl ($base + '/map') -Build $t313 -Code 'sample' -CachePath (Get-CloudCachePath $t313)
            & $expectB ((Test-Path (Join-Path $mapFolder ('map-cloud-' + $t313 + '.json'))) -and ($hostState.Hits[$hostState.Hits.Count - 1] -eq ('/map?build=' + $t313))) 'map: picking 313 should ask for 313 and save its own copy'
            # Offline reading: the picked build's copy, else the old single copy once, else nothing.
            # The body reads its inputs from $A, so it runs inside a scriptblock that has its own.
            $readCache = { param($Args2) $A = $Args2; & $CloudCacheBody }
            $c1 = & $readCache @{ Path = (Get-CloudCachePath $t308); LegacyPath = (Get-CloudCachePath); Build = $t308 }
            & $expectB (($c1.Status -eq 'ok') -and ($c1.Build -eq $t308)) 'map cache: the picked build''s own copy should load'
            $c2 = & $readCache @{ Path = (Get-CloudCachePath 'build-999-0000000'); LegacyPath = (Get-CloudCachePath); Build = 'build-999-0000000' }
            & $expectB ($c2.Status -eq 'none') 'map cache: a build with no copy and no old copy should load nothing'
            Copy-Item -LiteralPath (Join-Path $mapFolder ('map-cloud-' + $t308 + '.json')) -Destination (Join-Path $mapFolder 'map-cloud.json')
            $c3 = & $readCache @{ Path = (Get-CloudCachePath 'build-998-0000000'); LegacyPath = (Get-CloudCachePath); Build = $t313 }
            & $expectB (($c3.Status -eq 'ok') -and ($c3.Build -eq $t313)) 'map cache: the old single copy should be the fallback for the build it predicts'
            $c4 = & $readCache @{ Path = (Get-CloudCachePath 'build-999-0000000'); LegacyPath = (Get-CloudCachePath); Build = 'build-999-0000000' }
            & $expectB ($c4.Status -eq 'none') 'map cache: the old single copy must not be shown for a different build'
            # A removed build's saved prediction goes; stored builds keep theirs (dl1 now holds 323, 310, 308; 313 went).
            $InstallDir = $inst1
            try { Remove-StaleMapCaches } finally { $InstallDir = $savedInstallDir }
            & $expectB ((-not (Test-Path (Join-Path $mapFolder ('map-cloud-' + $t313 + '.json')))) -and (Test-Path (Join-Path $mapFolder ('map-cloud-' + $t308 + '.json')))) 'map cache: a removed build''s copy should be pruned and a stored build''s kept'
            & $expectB ((Get-CloudCachePath 'build-308-2808722') -eq (Join-Path $mapFolder 'map-cloud-build-308-2808722.json') -and (Get-CloudCachePath '..\x') -eq (Join-Path $mapFolder 'map-cloud.json')) 'map cache: a tag that is a path must not become a file name'
        }

        # No prediction for the picked build: the note and the empty field name that build.
        $script:Cloud = @{ Inited = $true; Code = 'x'; Fetching = $false; Again = $false; Pending = $false; CacheLoaded = $true; Fresh = $true; Offline = $false; Unauthorized = $false; Error = ''
            Data = @{ Sim = $null; Recorded = $null; Note = ''; RecordedUpdated = '' }; Sessions = @(); Fetched = ''; Route = 'AWP'; Side = 'L'; Keys = '' }
        $script:InstalledTag = 'build-308-2808722'
        & $expectB ((Get-CloudNote) -like '*no prediction for build 308*') ('map: the note should name build 308, got: ' + (Get-CloudNote))
        & $expectB ((Get-MapEmptyText) -like 'No prediction for build 308 yet.*') ('map: the empty field should name build 308, got: ' + (Get-MapEmptyText))
        $script:InstalledTag = ''
        & $expectB ((Get-MapEmptyText) -like 'No prediction for this build yet.*') 'map: with no build the empty field keeps its old wording'
    } catch {
        [void]$buildFails.Add('threw: ' + $_.Exception.Message + ' at line ' + $_.InvocationInfo.ScriptLineNumber)
    } finally {
        $InstallDir = $savedInstallDir
        $script:SelectedFile = $savedSelectedFile
        ${function:Get-ResultsFolder} = $savedResultsFn
        $script:Cloud = $savedCloudB
        $script:InstalledTag = $savedInstalledTagB
        Set-SelectedBuild $savedSelectedTagB
        if ($null -ne $hostState) { $hostState.Stop = $true }
        if ($null -ne $hostPs) { try { [void]$hostPs.BeginStop($null, $null) } catch { }; try { $hostPs.Dispose() } catch { } }
        if ($null -ne $hostListener) { try { $hostListener.Close() } catch { } }
        Remove-Item -LiteralPath $buildRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($buildFails.Count -eq 0) {
        Write-Host ('  Builds on this computer: OK (' + $script:BuildChecks + ' checks)')
    } else {
        foreach ($bf in $buildFails) { $failures.Add('builds: ' + $bf) }
        Write-Host ('  Builds on this computer: FAIL (' + ($buildFails -join '; ') + ')')
    }

    # 0e. Robots: which robot a build is for, and what each robot's list, newest build, pick and cleanup hold.
    #     Files in a temp folder and stand-ins for the relay's answers only. The window's half follows the
    #     drop-down checks below, and "Robot picker: OK" is printed after both.
    $robotFails = New-Object System.Collections.Generic.List[string]
    $script:RobotChecks = 0
    $expectR = { param($ok, $what) $script:RobotChecks++; if (-not $ok) { [void]$robotFails.Add($what) } }
    $savedInstR = $InstallDir; $savedSelR = $script:SelectedFile; $savedTagR = $script:SelectedTag; $savedRobotR = $script:Robot
    $savedKeptR = $script:Kept; $savedKeptDamagedR = $script:KeptDamaged; $savedFullR = $script:FullBuilds; $savedFullKnownR = $script:FullKnown
    $savedPublishedR = @($script:Published); $savedLatestFnR = ${function:Get-LatestRelease}; $savedTextFnR = ${function:Get-RelayText}; $savedSaveFnR = ${function:Save-ReleaseBuild}
    $robotRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('scourge-robots-' + [Guid]::NewGuid().ToString('N'))
    try {
        $utf8R = New-Object System.Text.UTF8Encoding($false)
        # The cases every uploader and the relay share. The installed copy has no repo beside it, so CI's checkout is looked in too.
        $casesPath = ''
        foreach ($rootR in @($PSScriptRoot, $env:GITHUB_WORKSPACE)) {
            if ((-not $casesPath) -and $rootR -and (Test-Path -LiteralPath (Join-Path $rootR 'web\test\fixtures\robots.json'))) { $casesPath = Join-Path $rootR 'web\test\fixtures\robots.json' }
        }
        if ($casesPath) {
            # Two steps: Windows PowerShell hands a JSON list on as one object, and only a stored one is unrolled.
            $casesR = [System.IO.File]::ReadAllText($casesPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            foreach ($cs in $casesR) {
                $gotR = Get-BuildRobot -Tag ([string]$cs.tag) -Notes ([string]$cs.notes) -Title ([string]$cs.title)
                & $expectR ($gotR -ceq [string]$cs.robot) ('shared case "' + $cs.case + '" (' + $cs.tag + '): expected "' + $cs.robot + '", got "' + $gotR + '"')
            }
            & $expectR (@($casesR).Count -ge 25) ('shared cases: only ' + @($casesR).Count + ' were read')
            Write-Host ('  Robot rule: ' + @($casesR).Count + ' shared cases read')
        } else {
            & $expectR (-not $env:GITHUB_WORKSPACE) 'shared cases: web\test\fixtures\robots.json was not found in the checkout'
            Write-Host '  Robot rule: shared cases skipped (no checkout beside this copy)'
        }
        & $expectR ((@(Get-RobotNames) -join ',') -ceq 'Meteor,Chronos,Fireball') 'there should be three robots, Meteor first'
        & $expectR (((Get-ListedRobot -Tag 'build-930-abc1234' -Notes 'Built from abc1234: Practice arm') -ceq 'Meteor') -and ((Get-ListedRobot -Tag 'fireball-build-12-abc1234' -Notes 'Built from abc1234: Build 12') -ceq 'Fireball') -and ((Get-ListedRobot -Tag 'build-601-427398c' -Title 'Chronos (Build 601)') -ceq 'Chronos')) 'a build that does not say is listed by its tag, Meteor for a plain one'
        foreach ($tagR in @('build-1-abcdef0', 'fireball-build-3-abcdef0', 'chronos-build-930-abcdef0')) { & $expectR ((Test-BuildTag $tagR) -and (Test-FullBuildTag $tagR) -and ((Get-BuildNumber $tagR) -ge 1)) ($tagR + ' should be a build tag') }
        foreach ($tagR in @('nova-build-3-abcdef0', 'meteor-build-3-abcdef0', 'build-3-ABCDEF0', 'build-3-abcdef', 'fireball-3-abcdef0', 'mac-uploader-1.12.2', 'xfireball-build-3-abcdef0', '', "build-3-abcdef0`n")) { & $expectR (-not (Test-BuildTag $tagR)) ('"' + $tagR + '" should not be a build tag') }
        & $expectR (((Get-BuildNumber 'fireball-build-12-abc1234') -eq 12) -and ((Get-BuildNumber 'nova-build-12-abc1234') -eq -1) -and ((Get-BuildNumberOnly 'fireball-build-12-abc1234') -ceq 'Build 12') -and ((Get-BuildTagLabel 'chronos-build-930-abc1234') -ceq 'build 930')) 'a tag with a robot in front should read as its build number'

        # The stop's words.
        $c877n = 'Built from eb0aff9: Chronos'
        & $expectR ((Get-UploadStopText -Tag 'build-877-eb0aff9' -Notes $c877n -Robot 'Chronos') -ceq '') 'a Chronos build should go on Chronos'
        & $expectR ((Get-UploadStopText -Tag 'build-877-eb0aff9' -Notes $c877n -Robot 'Meteor') -ceq 'Build 877 is for Chronos, but Meteor is picked. Pick Chronos to upload it.') ('the stop read: ' + (Get-UploadStopText -Tag 'build-877-eb0aff9' -Notes $c877n -Robot 'Meteor'))
        & $expectR ((Get-UploadStopText -Tag 'build-930-abc1234' -Notes 'Built from abc1234: Practice arm' -Robot 'Meteor') -ceq "Build 930 doesn't say which robot it is for, so it can't be uploaded.") 'a build that names no robot should be stopped with that reason'
        & $expectR (((Get-UploadStopText -Tag '' -Robot 'Meteor') -ne '') -and ((Get-UploadStopText -Tag 'build-877-eb0aff9' -Notes $c877n -Robot '') -ne '')) 'no build and no robot should both be stopped'
        & $expectR ((Get-MapRobotNote 'Fireball') -ceq "These routes are Meteor's. Fireball has none here yet.") 'the Route Map line for Fireball'
        & $expectR ((Get-MapRobotNote 'Meteor') -ceq '') 'the Route Map has no line for Meteor'

        # Real releases. Chronos 874 was published after 875 and 877, so numbers do not order Chronos.
        $relR = @(
            @{ tag = 'fireball-build-12-abc1234'; name = 'Fireball (Build 12)'; published_at = '2027-01-05T00:00:00Z'; robot = 'Fireball'; notes = "Built from abc1234: Fireball`n`nRobot: Fireball`nSlot 2: Fireball Skills`n`nx" },
            @{ tag = 'fireball-build-13-abc1235'; name = 'Fireball (Build 13)'; published_at = '2027-01-06T00:00:00Z'; robot = 'Fireball'; notes = "Built from abc1235: Fireball`n`nRobot: Fireball" },
            @{ tag = 'build-925-ad50dc5'; name = 'Build 925 (ad50dc5)'; published_at = '2026-12-16T20:51:43Z'; robot = 'Meteor'; notes = 'Built from ad50dc5: Build 925' },
            @{ tag = 'build-923-1234567'; name = 'Build 923 (1234567)'; published_at = '2026-12-16T18:00:00Z'; robot = 'Meteor'; notes = 'Built from 1234567: Build 923' },
            @{ tag = 'build-877-eb0aff9'; name = 'Chronos (Build 877)'; published_at = '2026-12-12T20:56:58Z'; robot = 'Chronos'; notes = $c877n },
            @{ tag = 'build-875-d155c04'; name = 'Chronos FWD (Build 875)'; published_at = '2026-12-12T21:01:46Z'; robot = 'Chronos'; notes = 'Built from d155c04: Chronos FWD' },
            @{ tag = 'build-874-762d86a'; name = 'RED Chronos (Build 874)'; published_at = '2026-12-12T21:26:38Z'; robot = 'Chronos'; notes = "Built from 762d86a: RED Chronos`n`nSlot 2: BLUE Chronos" },
            @{ tag = 'build-601-427398c'; name = 'Chronos (Build 601)'; published_at = '2026-12-05T23:59:12Z'; robot = 'Chronos'; notes = 'Built from 427398c: Chronos' },
            @{ tag = 'build-437-a4bd37d'; name = 'Build 437 (a4bd37d)'; published_at = '2026-11-18T15:54:02Z'; robot = 'Meteor'; notes = 'Built from a4bd37d: Build 437' },
            @{ tag = 'build-300-aaaaaaa'; name = 'Build 300 (aaaaaaa)'; published_at = '2026-11-06T00:00:00Z'; robot = 'Meteor'; notes = 'Built from aaaaaaa: Build 300' })
        $buildsText = {
            param($Rels, [switch]$NoRobots, $Full, [string]$Latest = 'build-925-ad50dc5')
            $out = @($Rels | ForEach-Object { $o = @{ tag = $_.tag; name = $_.name; published_at = $_.published_at }; if (-not $NoRobots) { $o.robot = $_.robot }; $o })
            @{ ok = $true; latest = $Latest; releases = $out; full_builds = @{ version = 1; builds = @($Full | ForEach-Object { @{ tag = $_; note = ('note ' + $_) } }) } } | ConvertTo-Json -Depth 8
        }
        $fullMeteor = @('build-925-ad50dc5', 'build-437-a4bd37d')
        $tagsOf = { param($Rows) (@($Rows | ForEach-Object { [string]$_.Tag }) -join ',') }
        $script:RelayAnswer = @{ Status = 'ok'; Http = 200; Text = (& $buildsText $relR -Full $fullMeteor); Error = '' }
        ${function:Get-RelayText} = { param([string]$Uri, [string]$Code, [int]$TimeoutSec = 20) return $script:RelayAnswer }
        $gotFull = Get-FullBuilds -RelayBase 'https://x.example' -Code 'x' -CachePath ''
        $pub = @($gotFull.Published)
        & $expectR (($gotFull.Status -eq 'ok') -and ($pub.Count -eq $relR.Count)) ('the build list should come with the full builds, got ' + $pub.Count)
        $facts = Get-BuildFacts -Stored @() -Published $pub
        & $expectR ((& $tagsOf (Select-RobotBuilds -Builds $pub -Robot 'Chronos' -Facts $facts)) -ceq 'build-874-762d86a,build-875-d155c04,build-877-eb0aff9,build-601-427398c') ('Chronos goes by time, got ' + (& $tagsOf (Select-RobotBuilds -Builds $pub -Robot 'Chronos' -Facts $facts)))
        & $expectR ((& $tagsOf (Select-RobotBuilds -Builds $pub -Robot 'Meteor' -Facts $facts)) -ceq 'build-925-ad50dc5,build-923-1234567,build-437-a4bd37d,build-300-aaaaaaa') 'Meteor goes by number and holds no Chronos build'
        & $expectR ((& $tagsOf (Select-RobotBuilds -Builds $pub -Robot 'Fireball' -Facts $facts)) -ceq 'fireball-build-13-abc1235,fireball-build-12-abc1234') 'Fireball has its own two builds'
        $newestOf = { param([string]$R, [string]$Lat = 'build-925-ad50dc5', $Full = $gotFull.Builds, $Rows = $pub) Get-NewestFor -Robot $R -Latest $Lat -Published $Rows -FullBuilds $Full -Facts (Get-BuildFacts -Stored @() -Published $Rows) }
        & $expectR ((& $newestOf 'Meteor') -ceq 'build-925-ad50dc5') 'Meteor''s newest is the one marked Latest'
        & $expectR ((& $newestOf 'Meteor' 'build-437-a4bd37d') -ceq 'build-437-a4bd37d') 'the Latest mark decides for Meteor, even on an older number'
        & $expectR ((& $newestOf 'Meteor' 'build-874-762d86a') -ceq 'build-925-ad50dc5') 'a Chronos build marked Latest by mistake must not become Meteor''s newest'
        & $expectR ((& $newestOf 'Meteor' '') -ceq '') 'no Latest means no newest for Meteor'
        & $expectR ((& $newestOf 'Chronos') -ceq 'build-874-762d86a') ('Chronos''s newest should be 874, not 877, got ' + (& $newestOf 'Chronos'))
        & $expectR ((& $newestOf 'Fireball') -ceq 'fireball-build-13-abc1235') 'Fireball''s newest is its last published build'
        & $expectR ((& $newestOf 'Fireball' '' (@($gotFull.Builds) + @(@{ Tag = 'fireball-build-12-abc1234'; Note = 'x'; BuiltAt = '' }))) -ceq 'fireball-build-12-abc1234') 'a full build beats a newer push'
        $noFireball = @($pub | Where-Object { $_.Tag -notlike 'fireball-*' })
        & $expectR ((& $newestOf 'Fireball' '' $gotFull.Builds $noFireball) -ceq '') 'a robot with no builds has no newest'
        # A relay from before the picker names no robots: the titles still sort them.
        $script:RelayAnswer = @{ Status = 'ok'; Http = 200; Text = (& $buildsText $relR -NoRobots -Full $fullMeteor); Error = '' }
        $oldPub = @((Get-FullBuilds -RelayBase 'https://x.example' -Code 'x' -CachePath '').Published)
        & $expectR ((& $newestOf 'Chronos' '' @() $oldPub) -ceq 'build-874-762d86a') 'without robots in the list the titles should name them'
        $listR = Get-ReleaseBuildList -RelayBase 'https://x.example' -Code 'x'
        & $expectR (($listR.Status -eq 'ok') -and (@($listR.Builds).Count -eq $relR.Count)) 'the Older build list should carry every robot''s builds'

        # The drop-down: one robot at a time.
        $storedR = @($relR | ForEach-Object { @{ Tag = $_.tag; BuiltAt = $_.published_at; Robot = (Get-ListedRobot -Tag $_.tag -Notes $_.notes); Name = $_.name } })
        $factsS = Get-BuildFacts -Stored $storedR -Published $pub
        $keptR = @{ 'build-877-eb0aff9' = 'First Chronos'; 'build-437-a4bd37d' = 'Old one' }
        $rowsOf = { param([string]$R, [string]$Lat, $St = $storedR, [string]$Picked = '') @(Get-PickerEntries -Latest $Lat -FullBuilds $gotFull.Builds -FullKnown $true -Kept $keptR -Stored $St -FullCount 3 -Robot $R -Facts $factsS -Picked $Picked) }
        $textOf = { param($Rows) (@($Rows | ForEach-Object { if ($_.Kind -eq 'older') { 'older' } else { $_.Group + ':' + $_.Tag + ':' + $_.Label } }) -join ' ') }
        $rc = & $rowsOf 'Chronos' 'build-874-762d86a'
        & $expectR ((& $textOf $rc) -ceq 'newest:build-874-762d86a:newest kept:build-877-eb0aff9:First Chronos other:build-875-d155c04: other:build-601-427398c: older') ('Chronos''s list was ' + (& $textOf $rc))
        $rm = & $rowsOf 'Meteor' 'build-925-ad50dc5'
        & $expectR ((& $textOf $rm) -ceq ('newest:build-925-ad50dc5:newest full:build-437-a4bd37d:Old one ' + [char]0x00B7 + ' note build-437-a4bd37d other:build-923-1234567: other:build-300-aaaaaaa: older')) ('Meteor''s list was ' + (& $textOf $rm))
        $rt = & $rowsOf 'Fireball' '' @()
        & $expectR ((& $textOf $rt) -ceq 'older') ('Fireball with nothing stored should list no build, got ' + (& $textOf $rt))
        & $expectR (((& $textOf (& $rowsOf 'Meteor' 'fireball-build-930-abc1234')) -notlike '*930*') -and ((& $textOf (& $rowsOf 'Chronos' 'build-925-ad50dc5')) -notlike '*925*')) 'a wrong newest must not put another robot''s build in the list'
        $rw = & $rowsOf 'Meteor' 'build-925-ad50dc5' $storedR 'build-877-eb0aff9'
        & $expectR (($rw[0].Tag -ceq 'build-877-eb0aff9') -and ($rw[0].Group -ceq 'picked') -and $rw[0].Stored -and ($rw[1].Tag -ceq 'build-925-ad50dc5')) 'a picked build of another robot should show as itself on top, not as the first row'

        # Builds on disk, with their own notes in version.json.
        $putR = {
            param([string]$Root, $Rel, [string[]]$More = @('auton-test-hot.package.bin'))
            $dir = Join-Path (Join-Path $Root 'builds') $Rel.tag
            foreach ($n in (@($script:AssetNames) + $More)) {
                $p = Get-ReleaseAssetPath -Root $dir -AssetName $n
                New-Item -ItemType Directory -Path (Split-Path $p -Parent) -Force | Out-Null
                [System.IO.File]::WriteAllText($p, ($Rel.tag + '|' + $n), $utf8R)
            }
            [System.IO.File]::WriteAllText((Join-Path $dir 'version.json'), (@{ tag = $Rel.tag; name = $Rel.name; notes = $Rel.notes; built_at = $Rel.published_at } | ConvertTo-Json), $utf8R)
            return $dir
        }
        $byNo = @{}; foreach ($rel in $relR) { $byNo[[string](Get-BuildNumber $rel.tag)] = $rel }
        $diskR = Join-Path $robotRoot 'disk'
        foreach ($rel in $relR) { [void](& $putR $diskR $rel) }
        $InstallDir = $diskR
        $script:SelectedFile = Join-Path $diskR 'selected.json'
        $script:Kept = @{}; $script:Published = @()
        $slotsR = { param([string]$No, [string]$R) (@(Get-BuildSlots -Root (Join-Path $diskR ('builds\' + $byNo[$No].tag)) -Robot $R | ForEach-Object { [string]$_.Mode.Slot + '/' + $_.Mode.Label + '/' + $_.Mode.Name + '/' + $_.Present }) -join ' ') }
        & $expectR ((& $slotsR '874' 'Chronos') -ceq '1//RED Chronos/True 2//BLUE Chronos/True') ('874''s slots were ' + (& $slotsR '874' 'Chronos'))
        & $expectR ((& $slotsR '875' 'Chronos') -ceq '1//Chronos FWD/True 2//Chronos FWD 2/True') ('875''s slots were ' + (& $slotsR '875' 'Chronos'))
        & $expectR ((& $slotsR '12' 'Fireball') -ceq '1/Competition/Fireball/True 2/Skills/Fireball Skills/True') ('Fireball''s slots were ' + (& $slotsR '12' 'Fireball'))
        & $expectR ((& $slotsR '925' 'Meteor') -ceq '1/Competition/Scourge/True 2/Auton Test/Scourge Auton Test/True 3/Drive Test/Scourge Drive Test/False 4/Cascade Only/Scourge Cascade/False') ('Meteor''s slots were ' + (& $slotsR '925' 'Meteor'))
        & $expectR ((@(Get-BuildSlots -Root (Join-Path $diskR 'nothing') -Robot 'Fireball' | ForEach-Object { $_.Mode.Name }) -join '|') -ceq 'Fireball|Fireball Skills') 'with no build Fireball''s slots still say what goes where'
        & $expectR ((Get-SkippedSlotText @{ Label = ''; Slot = 2; Name = 'Chronos 2' }) -ceq 'Slot 2 skipped: this build has no slot 2 program, so slot 2 still has its old program.') 'a slot with no label is named by its number'
        & $expectR (((Get-BuildDisplayName 'build-874-762d86a') -ceq 'RED Chronos (Build 874)') -and ((Get-BuildDisplayName 'fireball-build-12-abc1234') -ceq 'Fireball (Build 12)')) 'builds should carry their program names'

        # Each robot keeps its own pick. The old single file stays Meteor's.
        Initialize-Builds
        & $expectR (($script:Robot -ceq 'Meteor') -and ($script:SelectedTag -ceq 'build-925-ad50dc5')) 'the first start is Meteor on its newest build'
        Set-SelectedBuild 'build-437-a4bd37d' -Save
        $script:Robot = 'Chronos'; Set-SelectedBuild 'build-875-d155c04' -Save
        $script:Robot = 'Fireball'; Set-SelectedBuild 'fireball-build-12-abc1234' -Save
        & $expectR (((Read-SelectedTag (Join-Path $diskR 'selected.json')) -ceq 'build-437-a4bd37d') -and ((Read-SelectedTag (Join-Path $diskR 'selected-chronos.json')) -ceq 'build-875-d155c04') -and ((Read-SelectedTag (Join-Path $diskR 'selected-fireball.json')) -ceq 'fireball-build-12-abc1234')) 'each robot should have its own pick file'
        & $expectR (((Get-RobotPick 'Meteor') -ceq 'build-437-a4bd37d') -and ((Get-RobotPick 'Chronos') -ceq 'build-875-d155c04') -and ((Get-RobotPick 'Fireball') -ceq 'fireball-build-12-abc1234')) 'each robot''s pick should come back'
        Write-RobotName -Path (Join-Path $diskR 'robot.json') -Robot 'Chronos'
        Initialize-Builds
        & $expectR (($script:Robot -ceq 'Chronos') -and ($script:SelectedTag -ceq 'build-875-d155c04')) ('the robot and its pick should be remembered, got ' + $script:Robot + ' ' + $script:SelectedTag)
        foreach ($junk in @('{"robot":"Nova"}', '{"robot', '[1]')) { [System.IO.File]::WriteAllText((Join-Path $diskR 'robot.json'), $junk, $utf8R); & $expectR ((Read-RobotName (Join-Path $diskR 'robot.json')) -ceq 'Meteor') ('robot.json ' + $junk + ' should read as Meteor') }
        Write-SelectedTag -Path (Join-Path $diskR 'selected.json') -Tag 'build-874-762d86a'
        Remove-Item -LiteralPath (Join-Path $diskR 'selected-chronos.json') -Force
        Initialize-Builds
        & $expectR (($script:Robot -ceq 'Meteor') -and ($script:SelectedTag -ceq 'build-925-ad50dc5')) ('an old pick file holding a Chronos build should open Meteor on its own newest, got ' + $script:SelectedTag)
        & $expectR ((Get-RobotPick 'Chronos') -ceq 'build-874-762d86a') ('with no saved pick Chronos opens on 874, built last, got ' + (Get-RobotPick 'Chronos'))
        # The one pick from before the robot picker, on a Chronos build that is not its newest.
        Write-SelectedTag -Path (Join-Path $diskR 'selected.json') -Tag 'build-877-eb0aff9'
        Remove-Item -LiteralPath (Join-Path $diskR 'selected-chronos.json') -Force -ErrorAction SilentlyContinue
        foreach ($n in @('999999', [string]$PID)) { [void](New-Item -ItemType Directory -Path (Join-Path $diskR ('project.mode-' + $n)) -Force) }
        Initialize-Builds
        & $expectR (($script:SelectedTag -ceq 'build-925-ad50dc5') -and ((Get-RobotPick 'Chronos') -ceq 'build-877-eb0aff9')) ('an old pick on Chronos 877 should become the Chronos pick, got ' + (Get-RobotPick 'Chronos'))
        & $expectR ((-not (Test-Path -LiteralPath (Join-Path $diskR 'project.mode-999999'))) -and (Test-Path -LiteralPath (Join-Path $diskR ('project.mode-' + $PID)))) 'only the staging copy of a closed window should go at start'
        $savedInstS = $InstallDir; $InstallDir = $diskR
        & $expectR ((Get-StageDir) -ceq (Join-Path $diskR ('project.mode-' + $PID))) 'each window should stage its uploads in its own folder'
        $InstallDir = $savedInstS
        Write-SelectedTag -Path (Join-Path $diskR 'selected-chronos.json') -Tag 'build-875-d155c04'
        Write-SelectedTag -Path (Join-Path $diskR 'selected.json') -Tag 'build-877-eb0aff9'
        Initialize-Builds
        & $expectR ((Get-RobotPick 'Chronos') -ceq 'build-875-d155c04') 'an old pick should not replace a Chronos pick made since'
        $script:Robot = 'Meteor'; Set-SelectedBuild 'build-877-eb0aff9' -Save
        & $expectR (((Read-SelectedTag (Join-Path $diskR 'selected.json')) -ceq 'build-925-ad50dc5') -and ((Read-SelectedTag (Join-Path $diskR 'selected-chronos.json')) -ceq 'build-877-eb0aff9')) 'a Chronos build shown under Meteor must not be saved as Meteor''s pick'

        # After Get latest code: who moves up, and the line that says so.
        $chAll = @('build-874-762d86a', 'build-875-d155c04', 'build-877-eb0aff9')
        & $expectR ((Get-TagAfterDownload -Before @('build-875-d155c04', 'build-877-eb0aff9') -After $chAll -Selected 'build-875-d155c04' -Robot 'Chronos' -Facts $facts) -ceq 'build-874-762d86a') 'someone on Chronos''s newest (875 over 877) should move up to 874'
        & $expectR ((Get-TagAfterDownload -Before @('build-875-d155c04', 'build-877-eb0aff9') -After $chAll -Selected 'build-877-eb0aff9' -Robot 'Chronos' -Facts $facts) -ceq 'build-877-eb0aff9') 'a Chronos build picked on purpose should stay'
        & $expectR ((Get-TagAfterDownload -Before @() -After @('fireball-build-12-abc1234', 'fireball-build-13-abc1235') -Selected '' -Robot 'Fireball' -Facts $facts -Latest 'fireball-build-12-abc1234') -ceq 'fireball-build-12-abc1234') 'a first Fireball download should pick the build Get latest code fetched'
        $msgR = Get-DownloadStatusText -Status 'downloaded' -Downloaded @('build-874-762d86a') -After $chAll -Selected 'build-874-762d86a' -KeptNames @{ 'build-874-762d86a' = 'RED Chronos' } -Newest 'build-874-762d86a'
        & $expectR (($msgR.Text -ceq 'Downloaded RED Chronos (Build 874). Ready to upload.') -and ($msgR.Kind -eq 'success')) ('the Chronos download line was: ' + $msgR.Text)

        # Get latest code per robot, on the job's own code with the network replaced: what is asked for, and what goes.
        ${function:Get-LatestRelease} = {
            param([string]$RelayBase, [string]$Code = '', [string]$Tag = '')
            [void]$script:AskedR.Add($(if ($Tag) { $Tag } else { 'latest' }))
            $want = $Tag; if (-not $want) { $want = $script:LatestR }
            $hit = @($relR | Where-Object { $_.tag -ceq $want })
            if ($hit.Count -eq 0) { return @{ Status = 'none' } }
            return @{ Status = 'ok'; Release = @{ Tag = $hit[0].tag; Name = $hit[0].name; Notes = $hit[0].notes; BuiltAt = $hit[0].published_at; Sha256 = $null } }
        }
        ${function:Save-ReleaseBuild} = {
            param($Release, [string]$RelayBase, [string]$Code, [string]$InstallDir, [string[]]$AssetNames, $Sync = $null)
            if (Test-BuildComplete (Get-BuildFolder -InstallDir $InstallDir -Tag $Release.Tag)) { return @{ Status = 'current'; Release = $Release } }
            [void](& $putR $InstallDir @{ tag = $Release.Tag; name = $Release.Name; notes = $Release.Notes; published_at = $Release.BuiltAt })
            return @{ Status = 'downloaded'; Release = $Release }
        }
        $script:LatestR = 'build-925-ad50dc5'
        $getR = {
            param([string]$Inst, [string]$R, [string[]]$Have, [string[]]$Full = $fullMeteor, $Rels = $relR, [string]$Selected = '')
            foreach ($no in $Have) { [void](& $putR $Inst $byNo[$no]) }
            $script:RelayAnswer = @{ Status = 'ok'; Http = 200; Text = (& $buildsText $Rels -Full $Full); Error = '' }
            $script:AskedR = New-Object System.Collections.ArrayList
            Save-LatestRelease -RelayBase 'https://x.example' -Code 'x' -InstallDir $Inst -AssetNames $script:AssetNames -SelectedTag $Selected -FullBuildsCache '' -FullCount 3 -Robot $R
        }
        $here = { param([string]$Inst) (@(Get-StoredBuilds $Inst | ForEach-Object { [string](Get-BuildNumber $_.Tag) } | Sort-Object { [int]$_ }) -join ',') }
        $i1 = Join-Path $robotRoot 'get1'
        New-Item -ItemType Directory -Path $i1 -Force | Out-Null
        Write-SelectedTag -Path (Join-Path $i1 'selected-fireball.json') -Tag 'fireball-build-12-abc1234'
        $g1 = & $getR $i1 'Meteor' @('300', '601', '877', '12')
        & $expectR (($g1.Status -eq 'downloaded') -and ((& $here $i1) -ceq '12,437,601,877,925') -and ((@($g1.Evicted) -join ',') -ceq 'build-300-aaaaaaa') -and ($script:AskedR[0] -ceq 'latest')) ('Meteor''s cleanup should remove only 300, left ' + (& $here $i1))
        $g2 = & $getR $i1 'Chronos' @('300')
        & $expectR (($g2.Status -eq 'downloaded') -and ($g2.Release.Tag -ceq 'build-874-762d86a') -and ((& $here $i1) -ceq '12,300,437,601,874,877,925') -and (@($g2.Evicted).Count -eq 0) -and ($script:AskedR -notcontains 'latest')) ('Chronos should get 874, never ask for latest, and remove nothing with no Chronos full builds listed, got ' + $g2.Status + ' ' + (& $here $i1) + ' asked ' + ($script:AskedR -join ','))
        $g3 = & $getR $i1 'Chronos' @() @('build-925-ad50dc5', 'build-874-762d86a', 'build-875-d155c04')
        & $expectR (((@($g3.Evicted | Sort-Object) -join ',') -ceq 'build-601-427398c,build-877-eb0aff9') -and ((& $here $i1) -ceq '12,300,437,874,875,925')) ('with Chronos full builds listed only old Chronos builds go, left ' + (& $here $i1))
        $g4 = & $getR $i1 'Fireball' @() $fullMeteor @($relR | Where-Object { $_.robot -ne 'Fireball' })
        & $expectR (($g4.Status -eq 'empty') -and ($script:AskedR.Count -eq 0) -and ((& $here $i1) -ceq '12,300,437,874,875,925')) ('Fireball with nothing published should say so and change nothing, got ' + $g4.Status)
        $script:LatestR = 'build-874-762d86a'
        $g5 = & $getR (Join-Path $robotRoot 'get5') 'Meteor' @()
        & $expectR (($g5.Release.Tag -ceq 'build-925-ad50dc5')) ('a Chronos build marked Latest must not come down for Meteor, got ' + $g5.Release.Tag)
        $script:LatestR = 'build-925-ad50dc5'
        # The list calls Meteor's 923 a Chronos build: it is stored, and neither robot's builds are cleaned up on that word.
        $lied = @($relR | Where-Object { $_.robot -ne 'Chronos' } | ForEach-Object { $x = $_.Clone(); if ($x.tag -like 'build-923-*') { $x.robot = 'Chronos' }; $x })
        $g6 = & $getR (Join-Path $robotRoot 'get6') 'Chronos' @('300', '601') @('build-925-ad50dc5', 'build-923-1234567') $lied
        & $expectR (($g6.Release.Tag -ceq 'build-923-1234567') -and (@($g6.Evicted).Count -eq 0) -and ((& $here (Join-Path $robotRoot 'get6')) -ceq '300,601,923')) ('a build listed under the wrong robot should remove nothing, left ' + (& $here (Join-Path $robotRoot 'get6')))
        foreach ($down in @(@{ Status = 'unauthorized'; Want = 'unauthorized' }, @{ Status = 'offline'; Want = 'offline' }, @{ Status = 'error'; Want = 'error' })) {
            $script:RelayAnswer = @{ Status = $down.Status; Http = 0; Text = ''; Error = 'x' }
            $g7 = Save-LatestRelease -RelayBase 'https://x.example' -Code 'x' -InstallDir $i1 -AssetNames $script:AssetNames -Robot 'Fireball'
            & $expectR ($g7.Status -eq $down.Want) ('an unread list is not an empty one: ' + $down.Status + ' came back as ' + $g7.Status)
        }

        # The last step before anything is sent reads the build's own notes. A missing robot or file is refused too.
        $script:SentR = 0
        $savedSendR = ${function:Invoke-RobotUpload}
        ${function:Invoke-RobotUpload} = { param([string]$ProsExe, [string]$ProjectDir, [int]$Slot, [string]$Name, [int]$TimeoutSec = 600, $Sync = $null) $script:SentR++; return @{ ExitCode = 0; Output = 'Finished uploading'; TimedOut = $false; StartError = '' } }
        try {
            $sendR = { param($JobArgs) $A = $JobArgs; $Sync = $null; & $UploadBody }
            $f877 = Join-Path $diskR 'builds\build-877-eb0aff9'
            $v877 = Join-Path $f877 'version.json'
            $base = @{ ProsExe = 'x'; ProjectDir = $f877; Slot = 1; Name = 'x'; Timeout = 5 }
            foreach ($bad in @(@{ Robot = 'Meteor'; VersionFile = $v877 }, @{ Robot = 'Fireball'; VersionFile = $v877 }, @{ VersionFile = $v877 }, @{ Robot = 'Chronos' }, @{ Robot = 'Chronos'; VersionFile = (Join-Path $diskR 'gone.json') })) {
                $argsR = $base.Clone(); foreach ($k in $bad.Keys) { $argsR[$k] = $bad[$k] }
                $ranR = & $sendR $argsR
                $outR = Get-UploadOutcome -Run $ranR -Slot 1
                & $expectR (($script:SentR -eq 0) -and (-not $outR.Ok) -and ($outR.Kind -eq 'WrongRobot') -and $outR.Message) ('nothing should be sent for ' + ($bad.Keys -join '+') + ' ' + $bad.Robot + ', got ' + $outR.Kind)
            }
            $argsR = $base.Clone(); $argsR.Robot = 'Chronos'; $argsR.VersionFile = $v877
            & $expectR ((Get-UploadOutcome -Run (& $sendR $argsR) -Slot 1).Ok -and ($script:SentR -eq 1)) 'a Chronos build with Chronos picked should be sent'
        } finally { ${function:Invoke-RobotUpload} = $savedSendR }
    } catch {
        [void]$robotFails.Add('threw: ' + $_.Exception.Message + ' at line ' + $_.InvocationInfo.ScriptLineNumber)
    } finally {
        ${function:Get-LatestRelease} = $savedLatestFnR; ${function:Get-RelayText} = $savedTextFnR; ${function:Save-ReleaseBuild} = $savedSaveFnR
        $InstallDir = $savedInstR; $script:SelectedFile = $savedSelR; $script:Robot = $savedRobotR
        $script:Kept = $savedKeptR; $script:KeptDamaged = $savedKeptDamagedR; $script:FullBuilds = $savedFullR; $script:FullKnown = $savedFullKnownR
        $script:Published = $savedPublishedR
        Set-SelectedBuild $savedTagR
        Remove-Item -LiteralPath $robotRoot -Recurse -Force -ErrorAction SilentlyContinue
    }

    # 1. Build the whole window (catches WinForms mistakes) and fill it in.
    try {
        $testForm = New-MainForm
        Update-BuildInfo
        Set-Connection 'none'
        Set-Status 'Self-test' 'info'
        Set-DetailsVisible $true
        # CI only: save a picture of the window so its layout can be checked without a Windows PC.
        if ($env:SCOURGE_SCREENSHOT) {
            # Child controls only paint once the window has really been shown.
            $testForm.Show()
            [System.Windows.Forms.Application]::DoEvents()
            $testForm.Refresh()
            $bmp = New-Object System.Drawing.Bitmap $testForm.Width, $testForm.Height
            $testForm.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle 0, 0, $testForm.Width, $testForm.Height))
            $bmp.Save($env:SCOURGE_SCREENSHOT, [System.Drawing.Imaging.ImageFormat]::Png)
            $bmp.Dispose()
            Write-Host ('  Screenshot saved: ' + $env:SCOURGE_SCREENSHOT)
            $testForm.Hide()
        }
        # The Route Map's lists with a few rows, as a picture. Taken now, before any look was ever on, for the check below.
        $listShot = {
            $script:MapFilling = $true
            Set-View 'map' -NoLoad
            foreach ($lv in @($script:Ui.MapList, $script:Ui.MapTable)) {
                $lv.Items.Clear()
                foreach ($words in @(@('AWP left', 'Dec 16, 1:51 PM', '412'), @('Skills, a long name here', 'Dec 12, 9:26 PM', '1880'), @('second Pin on the Goal', '2.4', '11'))) {
                    $it = New-Object System.Windows.Forms.ListViewItem($words[0])
                    $it.UseItemStyleForSubItems = $false
                    [void]$it.SubItems.Add($words[1]); [void]$it.SubItems.Add($words[2])
                    $it.SubItems[1].ForeColor = $script:Colors.Bad
                    [void]$lv.Items.Add($it)
                }
                $lv.Items[0].Selected = $true
            }
            # The same words around the lists each time, so they get the same places.
            $words = @($script:Ui.MapCloudNote.Text, $script:Ui.MapRunSummary.Text, $script:Ui.MapRejected.Text)
            $script:Ui.MapCloudNote.Text = ''; $script:Ui.MapRunSummary.Text = 'No run recorded yet.'; $script:Ui.MapRejected.Text = ''
            $script:CloudFilling = $true
            $route = $script:Ui.MapRouteBox.SelectedIndex
            $script:Ui.MapRouteBox.SelectedIndex = -1
            Update-MapLayout
            $testForm.Show(); [System.Windows.Forms.Application]::DoEvents(); $testForm.Refresh()
            $b = New-Object System.Drawing.Bitmap $testForm.Width, $testForm.Height
            $testForm.DrawToBitmap($b, (New-Object System.Drawing.Rectangle 0, 0, $testForm.Width, $testForm.Height))
            $testForm.Hide()
            foreach ($lv in @($script:Ui.MapList, $script:Ui.MapTable)) { $lv.Items.Clear() }
            $script:Ui.MapCloudNote.Text = $words[0]; $script:Ui.MapRunSummary.Text = $words[1]; $script:Ui.MapRejected.Text = $words[2]
            $script:Ui.MapRouteBox.SelectedIndex = $route
            $script:CloudFilling = $false
            Set-View 'upload'
            $script:MapFilling = $false
            return $b
        }
        $listsBefore = $null
        if ($env:SCOURGE_SCREENSHOT) { $listsBefore = & $listShot }
        # The build drop-down: NEWEST, FULL BUILDS, KEPT and ON THIS COMPUTER rows, then Older build.... A pick
        # moves the title, the upload folder, and the saved pick to that build; keep, rename, and stop keeping
        # go through kept.json. The Route Map reload, the name dialog, and the downloads are replaced by
        # stand-ins here; the real downloads are checked against a stand-in service above.
        $pickUi = New-Object System.Collections.Generic.List[string]
        $script:PickChecks = 0
        $expectP = { param($ok, $what) $script:PickChecks++; if (-not $ok) { $pickUi.Add($what) } }
        $savedInstUi = $InstallDir; $savedSelUi = $script:SelectedFile; $savedLatestUi = $script:LatestTag
        $savedTagUi = $script:SelectedTag; $savedInstalledUi = $script:InstalledTag; $savedSwitchUi = ${function:Switch-CloudBuild}
        $savedKeptUi = $script:Kept; $savedKeptDamagedUi = $script:KeptDamaged; $savedFullUi = $script:FullBuilds; $savedFullKnownUi = $script:FullKnown
        $savedNameDlg = ${function:Show-NameDialog}; $savedOlderFn = ${function:Start-OlderBuildList}; $savedOneFn = ${function:Start-OneBuildDownload}
        $uiRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('scourge-picker-' + [Guid]::NewGuid().ToString('N'))
        try {
            $ui = $script:Ui
            # Control.Visible is false for every control while the window itself is hidden, so ask for the control's own flag.
            $ownVisible = {
                param($Ctl)
                $m = [System.Windows.Forms.Control].GetMethod('GetState', [System.Reflection.BindingFlags]'Instance,NonPublic', $null, [type[]]@([int]), $null)
                if ($null -eq $m) { return [bool]$Ctl.Visible }
                return [bool]$m.Invoke($Ctl, @(2))
            }
            $uiMake = {
                param([string]$Tag, [string]$BuiltAt)
                $dir = Join-Path (Join-Path $uiRoot 'builds') $Tag
                foreach ($n in ($script:AssetNames + $script:TesterAssetNames + @('auton-test-hot.package.bin'))) {
                    $p = Get-ReleaseAssetPath -Root $dir -AssetName $n
                    New-Item -ItemType Directory -Path (Split-Path $p -Parent) -Force | Out-Null
                    [System.IO.File]::WriteAllText($p, ($Tag + '|' + $n), (New-Object System.Text.UTF8Encoding($false)))
                }
                $ver = @{ tag = $Tag; name = $Tag; notes = ('Built from ' + $Tag.Substring($Tag.Length - 7) + ': Build 1'); built_at = $BuiltAt; downloaded_at = '2026-11-09T00:00:00Z' }
                [System.IO.File]::WriteAllText((Join-Path $dir 'version.json'), ($ver | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
            }
            & $uiMake 'build-320-2020202' '2026-11-08T16:00:00Z'
            & $uiMake 'build-313-3c15a66' '2026-11-07T17:36:00Z'
            & $uiMake 'build-308-2808722' '2026-11-07T17:01:00Z'
            & $uiMake 'build-304-497d4f7' '2026-11-07T14:48:00Z'
            & $uiMake 'build-294-3321f7c' '2026-11-07T11:41:00Z'
            $utf8Ui = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText((Join-Path $uiRoot 'full-builds.json'), '{"version":1,"builds":[{"tag":"build-294-3321f7c","note":"AWP: 2nd cup and pin lowered onto the 1st, LEDs on"},{"tag":"build-313-3c15a66","note":"RECF: right Goal + roller, preload aimed 0.6 in left"},{"tag":"build-283-5c76fff","note":"AWP: faster first Pin, driver heading hold fix"}]}', $utf8Ui)
            [System.IO.File]::WriteAllText((Join-Path $uiRoot 'kept.json'), '{"version":1,"kept":{"build-308-2808722":{"name":"Practice auton"}}}', $utf8Ui)
            $InstallDir = $uiRoot
            $script:SelectedFile = Join-Path $uiRoot 'selected.json'
            $script:SwitchCalls = 0
            ${function:Switch-CloudBuild} = { $script:SwitchCalls++ }
            Initialize-Builds
            $script:LatestTag = 'build-320-2020202'
            Update-BuildInfo
            & $expectP ($script:SelectedTag -eq 'build-320-2020202') ('with no saved pick the newest build should be picked, got ' + $script:SelectedTag)
            & $expectP (($ui.BuildBox.Items.Count -eq 7) -and (& $ownVisible $ui.BuildBox) -and (-not (& $ownVisible $ui.BuildTitle))) ('five stored builds, one listed full build not here, and Older build... should make 7 rows in the drop-down, got ' + $ui.BuildBox.Items.Count)
            if ($ui.BuildBox.Items.Count -eq 7) {
                & $expectP (($ui.BuildBox.Items[0] -like 'Build 320   * newest, test build') -and ($ui.BuildBox.Items[1] -like 'Build 313   *RECF: right Goal*') -and ($ui.BuildBox.Items[3] -like 'Build 283   Not downloaded   AWP*') -and ($ui.BuildBox.Items[4] -like 'Build 308   *Practice auton') -and ($ui.BuildBox.Items[5] -like 'Build 304   *') -and ($ui.BuildBox.Items[6] -eq 'Older build...')) ('drop-down rows were: ' + (@($ui.BuildBox.Items) -join ' | '))
                & $expectP ((@($script:PickerEntries | ForEach-Object { $_.Header }) -join '|') -eq 'NEWEST|FULL BUILDS|||KEPT|ON THIS COMPUTER|') 'each group should be named above its first row'
            }
            & $expectP ($ui.BuildBox.SelectedIndex -eq 0) 'the picked build should show selected'
            # Same left edge as the slot list below, and clear of the Get latest code button.
            & $expectP (($ui.BuildBox.Left -eq $ui.SlotRows[0].Slot.Left) -and ($ui.BuildBox.Right -le $ui.GetButton.Left)) ('drop-down box ' + $ui.BuildBox.Bounds + ' should line up with the slot list ' + $ui.SlotRows[0].Slot.Bounds + ' and stop before the button ' + $ui.GetButton.Bounds)
            & $expectP ((& $ownVisible $ui.KeepLink) -and (-not (& $ownVisible $ui.RenameLink)) -and (-not (& $ownVisible $ui.UnkeepLink))) 'a build that is not kept should offer Keep this build... only'
            & $expectP (($ui.KeepLink.Top -ge $ui.BuildMeta.Bottom) -and ($ui.KeepLink.Bottom -le $ui.MidLine.Top)) ('the keep link ' + $ui.KeepLink.Bounds + ' should sit under the details ' + $ui.BuildMeta.Bounds + ' and above the line ' + $ui.MidLine.Bounds)
            & $expectP (-not $script:NoticeShown) 'the newest build is here, so there should be no newer-code notice'
            # Pick 313.
            $ui.BuildBox.SelectedIndex = 1
            & $expectP ($script:InstalledTag -eq 'build-313-3c15a66') ('picking 313 left the picked build at ' + $script:InstalledTag)
            & $expectP (($script:ProjectDir -eq (Join-Path $uiRoot 'builds\build-313-3c15a66')) -and ((Read-SelectedTag $script:SelectedFile) -eq 'build-313-3c15a66')) 'picking 313 should move the project folder and save the pick'
            & $expectP (($script:SwitchCalls -eq 1) -and ($ui.Status.Text -eq 'Using Build 313. Ready to upload.')) ('picking 313 should reload the Route Map once and say so, got ' + $script:SwitchCalls + ' and: ' + $ui.Status.Text)
            & $expectP ($ui.BuildMeta.Text -like '*Commit 3c15a66*') ('the details under the drop-down should be 313''s, got: ' + $ui.BuildMeta.Text)
            # The closed box cuts a long note short, so hovering it shows the whole row.
            & $expectP (($null -ne $ui.BuildTip) -and ($ui.BuildTip.GetToolTip($ui.BuildBox) -like 'Build 313*RECF: right Goal + roller, preload aimed 0.6 in left')) ('hovering the drop-down should show 313''s whole note, got: ' + $(if ($null -ne $ui.BuildTip) { $ui.BuildTip.GetToolTip($ui.BuildBox) }))
            & $expectP ($script:TesterBuildTag -eq 'build-313-3c15a66') ('the tester build named in sent results should follow the picked build, got: ' + $script:TesterBuildTag)
            $ui.BuildBox.SelectedIndex = 1
            & $expectP ($script:SwitchCalls -eq 1) 'picking the build that is already picked should not reload anything'
            # The mouse wheel over the closed drop-down must not pick another build. A plain drop-down shows that this
            # wheel turn is a real one: Windows moves that to the next row.
            $wheelDown = {
                param($Box)
                $turn = New-Object 'object[]' 1
                $turn[0] = [System.Windows.Forms.Message]::Create($Box.Handle, 0x20A, [IntPtr](-7864320), [IntPtr]::Zero)
                [void][System.Windows.Forms.ComboBox].GetMethod('WndProc', [System.Reflection.BindingFlags]'Instance,NonPublic').Invoke($Box, $turn)
            }
            $plainBox = New-Object System.Windows.Forms.ComboBox
            $plainBox.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
            foreach ($word in 'one', 'two', 'three') { [void]$plainBox.Items.Add($word) }
            $testForm.Controls.Add($plainBox)
            $plainBox.SelectedIndex = 0
            & $wheelDown $plainBox
            & $expectP ($plainBox.SelectedIndex -eq 1) ('the wheel turn of this test should move a plain drop-down to its next row, it is at ' + $plainBox.SelectedIndex)
            $testForm.Controls.Remove($plainBox)
            $plainBox.Dispose()
            & $wheelDown $ui.BuildBox
            & $expectP (($ui.BuildBox.SelectedIndex -eq 1) -and ($script:SelectedTag -eq 'build-313-3c15a66') -and ($script:SwitchCalls -eq 1)) ('the mouse wheel must not pick another build, it went to ' + $script:SelectedTag)
            # Pick the kept build: its name shows everywhere, with the number.
            $ui.BuildBox.SelectedIndex = 4
            & $expectP (($script:SelectedTag -eq 'build-308-2808722') -and ($ui.Status.Text -eq 'Using Practice auton (Build 308). Ready to upload.')) ('picking the kept build should name it, got: ' + $ui.Status.Text)
            & $expectP ((& $ownVisible $ui.RenameLink) -and (& $ownVisible $ui.UnkeepLink) -and (-not (& $ownVisible $ui.KeepLink))) 'a kept build should offer Rename... and Stop keeping'
            & $expectP (($null -ne $ui.BuildTip) -and ($ui.BuildTip.GetToolTip($ui.BuildBox) -like 'Build 308*Practice auton')) 'hovering the drop-down should show the kept build''s whole name'
            # A name like "R&D auton" must show its "&", not underline the next letter as a keyboard shortcut.
            & $expectP ((-not $ui.BuildTitle.UseMnemonic) -and (-not $ui.Status.UseMnemonic) -and (-not $ui.BuildMeta.UseMnemonic) -and (-not $ui.ResultsStatus.UseMnemonic) -and (-not $ui.MapCloudNote.UseMnemonic)) 'labels that can show a kept name should show "&" as it is'
            & $expectP (($ui.BuildTitle.Text -eq 'Practice auton (Build 308)') -and ((Get-BuildTagLabel 'build-308-2808722') -eq 'Practice auton (Build 308)') -and ((Get-BuildTagLabel 'build-313-3c15a66') -eq 'build 313')) ('a kept build''s title and sentence name should be its name with the number, got ' + $ui.BuildTitle.Text)
            $savedCloudUi = $script:Cloud
            $script:Cloud = @{ Inited = $true; Code = 'x'; Fetching = $false; Again = $false; Pending = $false; CacheLoaded = $true; Fresh = $true; Offline = $false; Unauthorized = $false; Error = ''
                Data = @{ Sim = $null; Recorded = $null; Note = ''; RecordedUpdated = '' }; Sessions = @(); Fetched = ''; Route = 'AWP'; Side = 'L'; Keys = '' }
            try {
                & $expectP (((Get-MapEmptyText) -like 'No prediction for Practice auton (Build 308) yet.*') -and ((Get-CloudNote) -like '*no prediction for Practice auton (Build 308)*')) ('the Route Map should name the kept build, got: ' + (Get-MapEmptyText) + ' / ' + (Get-CloudNote))
            } finally { $script:Cloud = $savedCloudUi }
            & $expectP ($ui.UnkeepLink.Left -gt $ui.RenameLink.Right) 'Stop keeping should sit to the right of Rename...'
            & $expectP (((Get-BuildDisplayName 'build-308-2808722') -eq 'Practice auton (Build 308)') -and ((Get-BuildDisplayName 'build-313-3c15a66') -eq 'Build 313')) 'the upload messages should name the build, a kept one by its name and number'
            # Rename, with the dialog replaced by an answer.
            $script:NameAsk = $null
            ${function:Show-NameDialog} = { param([string]$Title, [string]$Prompt, [string]$Default, [string]$Action) $script:NameAsk = @{ Title = $Title; Default = $Default; Action = $Action }; return 'Auton v2' }
            Invoke-RenameBuild
            & $expectP (($script:NameAsk.Default -eq 'Practice auton') -and ($script:NameAsk.Action -eq 'Rename')) 'Rename... should start from the current name'
            & $expectP (((Read-KeptBuilds (Join-Path $uiRoot 'kept.json')).Kept['build-308-2808722'] -ceq 'Auton v2') -and ($ui.Status.Text -eq 'Renamed to Auton v2 (Build 308).') -and ($ui.BuildBox.Items[4] -like '*Auton v2')) ('rename should save and show the new name, got: ' + $ui.Status.Text)
            ${function:Show-NameDialog} = { param([string]$Title, [string]$Prompt, [string]$Default, [string]$Action) return $null }
            Invoke-RenameBuild
            & $expectP ((Read-KeptBuilds (Join-Path $uiRoot 'kept.json')).Kept['build-308-2808722'] -ceq 'Auton v2') 'cancelling Rename... should change nothing'
            Set-KeptName 'build-308-2808722' ('y' * 41)
            & $expectP (($ui.Status.Text -eq 'Use 40 characters or fewer.') -and ($script:Kept['build-308-2808722'] -ceq 'Auton v2')) ('a name over 40 characters should be refused, got: ' + $ui.Status.Text)
            # Stop keeping: the build stays while it is picked, and moves to ON THIS COMPUTER.
            Remove-KeptBuild 'build-308-2808722'
            $at308 = Get-PickerIndex 'build-308-2808722'
            & $expectP ((-not (Read-KeptBuilds (Join-Path $uiRoot 'kept.json')).Kept.ContainsKey('build-308-2808722')) -and ($ui.Status.Text -like 'Auton v2 (Build 308) is no longer kept.*') -and ($script:SelectedTag -eq 'build-308-2808722') -and ($at308 -ge 0) -and ($script:PickerEntries[$at308].Group -eq 'other') -and (& $ownVisible $ui.KeepLink)) ('stop keeping should save, keep the build picked, and offer Keep again, got: ' + $ui.Status.Text)
            # Keep it again: the name offered is "Build 308", and what comes back is trimmed.
            ${function:Show-NameDialog} = { param([string]$Title, [string]$Prompt, [string]$Default, [string]$Action) $script:NameAsk = @{ Title = $Title; Default = $Default; Action = $Action }; return '  Practice auton  ' }
            Invoke-KeepBuild
            & $expectP (($script:NameAsk.Default -eq 'Build 308') -and ($script:NameAsk.Title -eq 'Keep this build')) ('Keep this build... should offer "Build 308", got ' + $script:NameAsk.Default)
            & $expectP (((Read-KeptBuilds (Join-Path $uiRoot 'kept.json')).Kept['build-308-2808722'] -ceq 'Practice auton') -and ($ui.Status.Text -eq 'Kept Practice auton (Build 308). Get latest code will not remove it.') -and ($script:PickerEntries[(Get-PickerIndex 'build-308-2808722')].Group -eq 'kept')) ('keep should save the trimmed name and move the row to KEPT, got: ' + $ui.Status.Text)
            Write-Host ('  Upload view height: ' + $script:UploadLayoutSize.Height + ' with the drop-down and keep links (Details open, ' + $script:Scale + 'x scale)')

            # Pictures: the window, the open list, and both dialogs.
            if ($env:SCOURGE_SCREENSHOT) {
                $shotDirP = Split-Path $env:SCOURGE_SCREENSHOT -Parent
                $testForm.Show()
                [System.Windows.Forms.Application]::DoEvents()
                $testForm.Refresh()
                $formBmp = New-Object System.Drawing.Bitmap $testForm.Width, $testForm.Height
                $testForm.DrawToBitmap($formBmp, (New-Object System.Drawing.Rectangle 0, 0, $testForm.Width, $testForm.Height))
                $formBmp.Save((Join-Path $shotDirP 'uploader-window-builds.png'), [System.Drawing.Imaging.ImageFormat]::Png)
                Write-Host ('  Build drop-down screenshot saved: ' + (Join-Path $shotDirP 'uploader-window-builds.png'))
                # The open list drawn by the same code that paints the real one, under the box, as Windows shows it.
                # This needs no screen (CI and a service session have none to copy the real pop-up from).
                # DrawToBitmap leaves every drop-down's closed box empty, so the build box's is painted the way
                # WinForms asks for it: DrawItem with the ComboBoxEdit state, inside the frame and left of the arrow.
                try {
                    $box = $ui.BuildBox
                    $origin = $testForm.PointToScreen((New-Object System.Drawing.Point(0, 0)))
                    $ox = $origin.X - $testForm.Left
                    $oy = $origin.Y - $testForm.Top
                    $x0 = $ox + $box.Left
                    $y0 = $oy + $box.Bottom
                    $listW = $box.DropDownWidth
                    $listH = 2
                    for ($ri = 0; $ri -lt $script:PickerEntries.Count; $ri++) { $listH += Get-PickerRowHeight $ri }
                    # 24-bit, so GDI text draws as it does on screen.
                    $canvas = New-Object System.Drawing.Bitmap ([math]::Max($testForm.Width, $x0 + $listW + 8)), ([math]::Max($testForm.Height, $y0 + $listH + 8)), ([System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
                    $cg = [System.Drawing.Graphics]::FromImage($canvas)
                    $cg.Clear($script:Colors.Back)
                    $cg.DrawImage($formBmp, 0, 0)
                    $editRect = New-Object System.Drawing.Rectangle(($ox + $box.Left + 3), ($oy + $box.Top + 3), ($box.Width - 6 - [System.Windows.Forms.SystemInformation]::VerticalScrollBarWidth), ($box.Height - 6))
                    $ea = New-Object System.Windows.Forms.DrawItemEventArgs($cg, $box.Font, $editRect, $box.SelectedIndex, ([System.Windows.Forms.DrawItemState]::ComboBoxEdit))
                    Show-BuildPickerItem $box $ea
                    $shadow = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(40, 0, 0, 0))
                    $cg.FillRectangle($shadow, ($x0 + 3), ($y0 + 3), $listW, $listH)
                    $shadow.Dispose()
                    $white = New-Object System.Drawing.SolidBrush $script:Colors.Back
                    $cg.FillRectangle($white, $x0, $y0, $listW, $listH)
                    $white.Dispose()
                    $ry = $y0 + 1
                    $hotAt = Get-PickerIndex $script:SelectedTag
                    for ($ri = 0; $ri -lt $script:PickerEntries.Count; $ri++) {
                        $rh = Get-PickerRowHeight $ri
                        $state = [System.Windows.Forms.DrawItemState]::None
                        if ($ri -eq $hotAt) { $state = [System.Windows.Forms.DrawItemState]::Selected }
                        $ea = New-Object System.Windows.Forms.DrawItemEventArgs($cg, $box.Font, (New-Object System.Drawing.Rectangle(($x0 + 1), $ry, ($listW - 2), $rh)), $ri, $state)
                        Show-BuildPickerItem $box $ea
                        $ry += $rh
                    }
                    $edge = New-Object System.Drawing.Pen $script:Colors.Border
                    $cg.DrawRectangle($edge, $x0, $y0, ($listW - 1), ($listH - 1))
                    $edge.Dispose()
                    $cg.Dispose()
                    $pickerShot = Join-Path $shotDirP 'uploader-picker.png'
                    $canvas.Save($pickerShot, [System.Drawing.Imaging.ImageFormat]::Png)
                    $canvas.Dispose()
                    Write-Host ('  Build drop-down (open) picture saved: ' + $pickerShot)
                } catch {
                    $pickUi.Add('the open drop-down picture threw: ' + $_.Exception.Message)
                }
                $formBmp.Dispose()
                $testForm.Hide()
                foreach ($dlgShot in @(
                        @{ File = 'uploader-keep-dialog.png'; Make = { New-NameDialog -Title 'Keep this build' -Prompt ('Keep Build 308 on this computer under a name you choose. Get latest code will not remove it.') -Default 'Build 308' -Action 'Keep' } },
                        @{ File = 'uploader-older-dialog.png'; Make = { New-OlderBuildDialog -Builds @(@{ Tag = 'build-323-2323232'; BuiltAt = '2026-11-08T15:30:00Z' }, @{ Tag = 'build-320-2020202'; BuiltAt = '2026-11-08T15:00:00Z' }, @{ Tag = 'build-313-3c15a66'; BuiltAt = '2026-11-07T17:36:00Z' }, @{ Tag = 'build-310-1010101'; BuiltAt = '2026-11-07T17:20:00Z' }, @{ Tag = 'build-308-2808722'; BuiltAt = '2026-11-07T17:01:00Z' }, @{ Tag = 'build-301-ac5e41e'; BuiltAt = '2026-11-07T13:19:00Z' }) -Source 'api' } })) {
                    $dForm = & $dlgShot.Make
                    try {
                        $dForm.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
                        $dForm.Location = New-Object System.Drawing.Point(40, 40)
                        $dForm.Show()
                        [System.Windows.Forms.Application]::DoEvents()
                        $dForm.Refresh()
                        $db = New-Object System.Drawing.Bitmap $dForm.Width, $dForm.Height
                        $dForm.DrawToBitmap($db, (New-Object System.Drawing.Rectangle 0, 0, $dForm.Width, $dForm.Height))
                        $db.Save((Join-Path $shotDirP $dlgShot.File), [System.Drawing.Imaging.ImageFormat]::Png)
                        $db.Dispose()
                        Write-Host ('  Dialog picture saved: ' + (Join-Path $shotDirP $dlgShot.File))
                    } finally { $dForm.Close(); $dForm.Dispose() }
                }
            }

            # The name dialog: the button is off until the name is good, and the problem shows.
            $nd = New-NameDialog -Title 'Keep this build' -Prompt 'x' -Default '' -Action 'Keep'
            try {
                & $expectP ((-not $script:Dlg.Ok.Enabled) -and ($script:Dlg.Error.Text -eq 'Enter a name.') -and ($script:Dlg.Box.MaxLength -eq 40)) 'the name dialog should refuse an empty name and allow 40 characters'
                $script:Dlg.Box.Text = '  Build 308 '
                & $expectP ($script:Dlg.Ok.Enabled -and (-not $script:Dlg.Error.Text)) 'the name dialog should accept a good name'
                & $expectP (($script:Dlg.Ok.Right -le $nd.ClientSize.Width) -and ($script:Dlg.Cancel.Right -lt $script:Dlg.Ok.Left) -and ($script:Dlg.Ok.Bottom -lt $nd.ClientSize.Height)) 'the name dialog buttons should sit inside it, Cancel left of the main button'
            } finally { $nd.Dispose() }
            # The password window: titled 40217S Scourge, what is typed is masked, and the buttons sit inside it.
            $pd = New-PasswordDialog
            try {
                & $expectP (($pd.Text -eq '40217S Scourge') -and $script:Dlg.Box.UseSystemPasswordChar -and ($script:Dlg.Prompt.Text -eq 'Enter the team password to use the uploader.') -and ($script:Dlg.Ok.Right -le $pd.ClientSize.Width) -and ($script:Dlg.Cancel.Right -lt $script:Dlg.Ok.Left) -and ($script:Dlg.Ok.Bottom -lt $pd.ClientSize.Height)) 'the password dialog should be titled 40217S Scourge, mask what is typed, and keep its buttons inside'
            } finally { $pd.Dispose() }
            $od = New-OlderBuildDialog -Builds @(@{ Tag = 'build-320-2020202'; BuiltAt = '2026-11-08T16:00:00Z' }, @{ Tag = 'build-310-1010101'; BuiltAt = '' }, @{ Tag = 'build-308-2808722'; BuiltAt = '2026-11-07T17:01:00Z' }) -Source 'relay' -Partial $true
            try {
                & $expectP (($script:Dlg.List.Items.Count -eq 3) -and ($script:Dlg.List.Items[0].SubItems[2].Text -eq 'On this computer') -and ($script:Dlg.List.Items[2].SubItems[2].Text -eq 'Practice auton (on this computer)') -and ($script:Dlg.List.Items[1].SubItems[2].Text -eq '') -and ($script:Dlg.Help.Text -like '*may be incomplete*') -and (-not $script:Dlg.Ok.Enabled)) 'the older list should mark builds here and kept, say when it may be incomplete, and wait for a pick'
                # Selection events need the list's window, which a dialog not yet shown does not have.
                [void]$od.Handle
                [void]$script:Dlg.List.Handle
                $script:Dlg.List.Items[1].Selected = $true
                & $expectP (($script:Dlg.Ok.Enabled) -and ($script:Dlg.Tags[$script:Dlg.List.SelectedIndices[0]] -eq 'build-310-1010101')) 'picking a row in the older list should allow Use this build for that tag'
            } finally { $od.Dispose() }
            $od = New-OlderBuildDialog -Builds @(@{ Tag = 'build-320-2020202'; BuiltAt = '2026-11-08T16:00:00Z' }) -Source 'api' -Partial $true
            try { & $expectP ($script:Dlg.Help.Text -like '*may be incomplete*') 'the older list should say when only some of the list came back' } finally { $od.Dispose() }

            # Older build... and a listed build that is not here: neither switches at once; the list or the download starts.
            $script:OlderCalls = 0
            ${function:Start-OlderBuildList} = { $script:OlderCalls++ }
            $ui.BuildBox.SelectedIndex = $ui.BuildBox.Items.Count - 1
            & $expectP (($script:OlderCalls -eq 1) -and ($script:SelectedTag -eq 'build-308-2808722') -and ($ui.BuildBox.SelectedIndex -eq (Get-PickerIndex 'build-308-2808722'))) 'Older build... should open the list and leave the picked build showing'
            $script:OneAsked = ''
            ${function:Start-OneBuildDownload} = { param([string]$Tag) $script:OneAsked = $Tag }
            $ui.BuildBox.SelectedIndex = Get-PickerIndex 'build-283-5c76fff'
            & $expectP (($script:OneAsked -eq 'build-283-5c76fff') -and ($script:SelectedTag -eq 'build-308-2808722') -and ($ui.BuildBox.SelectedIndex -eq (Get-PickerIndex 'build-308-2808722'))) ('a listed build that is not here should be downloaded, not picked yet, got ' + $script:OneAsked)
            # Busy: the drop-down and the links lock like the Mode box, and a pick is undone.
            Set-Busy $true 'download' 'x'
            & $expectP ((-not $ui.BuildBox.Enabled) -and (-not $ui.RenameLink.Enabled) -and (-not $ui.KeepLink.Enabled)) 'the drop-down and keep links should be locked while busy'
            $ui.BuildBox.SelectedIndex = 0
            & $expectP (($script:SelectedTag -eq 'build-308-2808722') -and ($ui.BuildBox.SelectedIndex -eq (Get-PickerIndex 'build-308-2808722'))) 'a pick while busy should be undone'
            Set-Busy $false
            & $expectP ($ui.BuildBox.Enabled -and $ui.RenameLink.Enabled) 'the drop-down should unlock after busy'
            # A build without a mode lists that slot as not in the build, and the idle line names only the slots it has.
            Remove-Item -LiteralPath (Join-Path $uiRoot 'builds\build-304-497d4f7\modes') -Recurse -Force
            $ui.BuildBox.SelectedIndex = Get-PickerIndex 'build-304-497d4f7'
            & $expectP ($ui.Status.Text -eq 'Using Build 304. Ready to upload.') ('picking a build should say it is ready, got: ' + $ui.Status.Text)
            & $expectP (($ui.SlotRows[1].Name.Text -eq 'Not in this build') -and ($ui.SlotRows[2].Name.Text -eq 'Not in this build') -and ($ui.SlotRows[3].Name.Text -eq 'Not in this build') -and ($ui.SlotRows[0].Name.Text -eq 'Scourge')) ('a build with only Competition should show the other slots as not in this build, got: ' + (@($ui.SlotRows | ForEach-Object { $_.Name.Text }) -join ' | '))
            & $expectP ($ui.SlotHint.Text -eq 'Ready to upload Build 304 to slot 1.') ('the idle line should name only slot 1, got: ' + $ui.SlotHint.Text)
            # The slot list and the upload-everything run. Four stored builds: slot 4 as Cascade Only, as Auto Pathing,
            # and a Competition-only one. Start-BgJob is replaced by a queue, so each step can be answered by hand.
            $slotMake = {
                param([string]$Tag, [string[]]$Assets)
                $dir = Join-Path (Join-Path $uiRoot 'builds') $Tag
                foreach ($n in (@($script:AssetNames) + $Assets)) {
                    $p = Get-ReleaseAssetPath -Root $dir -AssetName $n
                    New-Item -ItemType Directory -Path (Split-Path $p -Parent) -Force | Out-Null
                    [System.IO.File]::WriteAllText($p, ($Tag + '|' + $n), $utf8Ui)
                }
                $ver = @{ tag = $Tag; name = $Tag; notes = 'Built from abc1234: Build 1'; built_at = '2026-11-12T00:00:00Z'; downloaded_at = '2026-11-12T00:00:00Z' }
                [System.IO.File]::WriteAllText((Join-Path $dir 'version.json'), ($ver | ConvertTo-Json), $utf8Ui)
            }
            $tNew = 'build-340-4040404'; $tOld = 'build-341-4141414'; $tOne = 'build-342-4242424'
            & $slotMake $tNew @('auton-test-hot.package.bin', 'drive-test-hot.package.bin', 'cascade-hot.package.bin')
            & $slotMake $tOld @('auton-test-hot.package.bin', 'drive-test-hot.package.bin', 'autopath-hot.package.bin')
            & $slotMake $tOne @()
            $rowText = { (@($ui.SlotRows | ForEach-Object { $_.Slot.Text + ' ' + $_.Mode.Text + ' ' + $_.Name.Text }) -join ' | ') }
            $savedSelSlot = $script:SelectedTag
            $savedBgSlot = ${function:Start-BgJob}; $savedConnChk = ${function:Start-ConnectionCheck}
            $savedProsSlot = $script:ProsExe; $savedConnSlot = $script:ConnState; $savedWaitSlot = $script:LinkWaitSec
            try {
                $script:ProsExe = 'selftest-pros.exe'
                ${function:Start-ConnectionCheck} = { }
                # New release: Slot 1 to 3 as always, slot 4 is Cascade Only.
                Set-SelectedBuild $tNew; Update-BuildInfo
                & $expectP ((& $rowText) -ceq 'Slot 1 Competition Scourge | Slot 2 Auton Test Scourge Auton Test | Slot 3 Drive Test Scourge Drive Test | Slot 4 Cascade Only Scourge Cascade') ('slot list for a new build was: ' + (& $rowText))
                & $expectP (($ui.SlotHint.Text -ceq 'Ready to upload Build 340 to slots 1, 2, 3, and 4.') -and (& $ownVisible $ui.SlotHint)) ('idle line for a full build was: ' + $ui.SlotHint.Text)
                # Old release: slot 4 is Auto Pathing, as it really is there.
                Set-SelectedBuild $tOld; Update-BuildInfo
                & $expectP ((& $rowText) -ceq 'Slot 1 Competition Scourge | Slot 2 Auton Test Scourge Auton Test | Slot 3 Drive Test Scourge Drive Test | Slot 4 Auto Pathing Scourge Auto Pathing') ('slot list for an old build was: ' + (& $rowText))
                # Neither: slot 4 reads as not in this build.
                Set-SelectedBuild $tOne; Update-BuildInfo
                & $expectP ((& $rowText) -ceq 'Slot 1 Competition Scourge | Slot 2 Auton Test Not in this build | Slot 3 Drive Test Not in this build | Slot 4 Cascade Only Not in this build') ('slot list for a Competition-only build was: ' + (& $rowText))
                & $expectP (($ui.SlotRows[2].Name.ForeColor -eq $script:Colors.Muted) -and ($ui.SlotRows[0].Name.ForeColor -eq $script:Colors.Text)) 'a mode the build lacks should be greyed out'
                # The form is gone: no mode, slot, or program name controls, and the list sits inside the window above the button.
                & $expectP (-not (($ui.ContainsKey('ModeBox')) -or ($ui.ContainsKey('SlotBox')) -or ($ui.ContainsKey('NameBox')))) 'the Mode, Slot, and Program name controls should be gone'
                & $expectP (($ui.SlotRows[0].Slot.Top -ge $ui.UploadLabel.Bottom) -and ($ui.SlotRows[3].Name.Bottom -le $ui.SlotHint.Top) -and ($ui.SlotHint.Bottom -le $ui.UploadButton.Top) -and ($ui.SlotRows[3].Name.Right -le $testForm.ClientSize.Width) -and ($ui.UploadButton.Bottom -lt $ui.TestsLine.Top)) ('the slot list should sit between the Upload heading and the button: rows ' + $ui.SlotRows[0].Slot.Bounds + ' to ' + $ui.SlotRows[3].Name.Bounds + ', hint ' + $ui.SlotHint.Bounds + ', button ' + $ui.UploadButton.Bounds)

                # Message wording.
                & $expectP (((Format-SlotList @(1)) -ceq 'slot 1') -and ((Format-SlotList @(1, 2)) -ceq 'slots 1 and 2') -and ((Format-SlotList @(1, 2, 3)) -ceq 'slots 1, 2, and 3') -and ((Format-SlotList @(1, 2, 3, 4)) -ceq 'slots 1, 2, 3, and 4')) 'slot lists should read "slot 1", "slots 1 and 2", "slots 1, 2, and 3"'
                & $expectP ((Get-SkippedSlotText $script:Modes[3]) -ceq 'Slot 4 skipped: this build has no Cascade Only version, so slot 4 still has its old program.') ('the skipped-slot line was: ' + (Get-SkippedSlotText $script:Modes[3]))
                & $expectP ((Get-UploadProgressText -Build 'Build 340' -Index 2 -Count 4 -Mode $script:Modes[1]) -ceq 'Uploading Build 340, 2 of 4: Scourge Auton Test (slot 2)... Keep the cable plugged in.') ('the progress line was: ' + (Get-UploadProgressText -Build 'Build 340' -Index 2 -Count 4 -Mode $script:Modes[1]))
                & $expectP ((Get-UploadFailureText -Done @(1) -Failed 2 -Reason 'Upload failed. PROS said: boom' -NotUploaded @(3, 4) -Skipped @()) -ceq 'Slot 1 done. Slot 2 failed: PROS said: boom. Slots 3 and 4 not uploaded. Upload again to finish.') ('the failure line was: ' + (Get-UploadFailureText -Done @(1) -Failed 2 -Reason 'Upload failed. PROS said: boom' -NotUploaded @(3, 4) -Skipped @()))
                & $expectP ((Get-UploadFailureText -Done @() -Failed 1 -Reason 'No brain found.' -NotUploaded @() -Skipped @('Slot 4 skipped: x.')) -ceq 'Slot 1 failed: No brain found. Slot 4 skipped: x. Upload again to finish.') 'a first-slot failure should skip the done and not-uploaded parts'

                # A fake PROS answer for each kind of step.
                $okRun = { param([string]$Extra = '') @{ ExitCode = 0; Output = ($Extra + "`nFinished uploading"); TimedOut = $false; StartError = '' } }
                $badRun = { param([string]$Text) @{ ExitCode = 1; Output = $Text; TimedOut = $false; StartError = '' } }
                $heard = @{ ExitCode = 0; Output = 'System version: 1.1.4'; TimedOut = $false; StartError = '' }
                $silent = @{ ExitCode = 1; Output = 'no answer'; TimedOut = $false; StartError = '' }
                ${function:Start-BgJob} = {
                    param([scriptblock]$Body, [hashtable]$JobArgs, [scriptblock]$OnDone)
                    $kind = 'other'
                    if ([object]::ReferenceEquals($Body, $UploadBody)) { $kind = 'upload' } elseif ([object]::ReferenceEquals($Body, $LinkProbeBody)) { $kind = 'probe' }
                    $hot = ''
                    if ($kind -eq 'upload') { try { $hot = [System.IO.File]::ReadAllText((Join-Path $JobArgs.ProjectDir 'bin\hot.package.bin')) } catch { $hot = '(unreadable)' } }
                    [void]$script:FakeJobs.Add(@{ Kind = $kind; Args = $JobArgs; OnDone = $OnDone; Status = $script:Ui.Status.Text; Hot = $hot; Busy = $script:Busy })
                }
                # Starts an upload and answers every queued job with $Answer (a script block taking the job). Returns a summary.
                $runUpload = {
                    param([scriptblock]$Answer)
                    $script:FakeJobs = New-Object System.Collections.ArrayList
                    $steps = New-Object System.Collections.Generic.List[object]
                    $script:Busy = $false
                    Start-Upload
                    $guard = 0
                    while (($script:FakeJobs.Count -gt 0) -and ($guard++ -lt 40)) {
                        $j = $script:FakeJobs[0]; $script:FakeJobs.RemoveAt(0)
                        $steps.Add($j)
                        $res = & $Answer $j $steps.Count
                        & $j.OnDone $res
                    }
                    return @{ Steps = $steps.ToArray(); Status = $ui.Status.Text; Busy = $script:Busy; Kinds = ((@($steps | ForEach-Object { $_.Kind })) -join ' ') }
                }
                $script:LinkWaitSec = 30

                # Through a controller, new release: every slot in order, with the radio wait before each next one.
                $script:ConnState = 'controller'
                Set-SelectedBuild $tNew; Update-BuildInfo
                $r = & $runUpload { param($j, $n) if ($j.Kind -eq 'probe') { $heard } else { & $okRun } }
                & $expectP ($r.Kinds -ceq 'upload probe upload probe upload probe upload') ('a controller upload should wait for the radio before each next slot, steps were: ' + $r.Kinds)
                & $expectP (($r.Steps[0].Status -ceq 'Uploading Build 340, 1 of 4: Scourge (slot 1)... Keep the cable plugged in.') -and ($r.Steps[2].Status -ceq 'Uploading Build 340, 2 of 4: Scourge Auton Test (slot 2)... Keep the cable plugged in.') -and ($r.Steps[6].Status -ceq 'Uploading Build 340, 4 of 4: Scourge Cascade (slot 4)... Keep the cable plugged in.')) ('progress lines were: ' + (@($r.Steps | ForEach-Object { $_.Status }) -join ' / '))
                & $expectP (($r.Steps[1].Status -ceq "Waiting for the robot's radio to reconnect before slot 2...") -and ($r.Steps[5].Status -ceq "Waiting for the robot's radio to reconnect before slot 4...")) ('wait lines were: ' + $r.Steps[1].Status + ' / ' + $r.Steps[5].Status)
                & $expectP (((@($r.Steps | Where-Object { $_.Kind -eq 'upload' } | ForEach-Object { $_.Args.Slot }) -join ',') -eq '1,2,3,4') -and ((@($r.Steps | Where-Object { $_.Kind -eq 'upload' } | ForEach-Object { $_.Args.Name }) -join '|') -ceq 'Scourge|Scourge Auton Test|Scourge Drive Test|Scourge Cascade')) 'slots and names go up in slot order'
                & $expectP (((@($r.Steps | Where-Object { $_.Kind -eq 'upload' } | ForEach-Object { $_.Hot }) -join '|') -ceq ($tNew + '|hot.package.bin|' + $tNew + '|auton-test-hot.package.bin|' + $tNew + '|drive-test-hot.package.bin|' + $tNew + '|cascade-hot.package.bin'))) ('each slot should upload its own hot file, got: ' + (@($r.Steps | Where-Object { $_.Kind -eq 'upload' } | ForEach-Object { $_.Hot }) -join ' / '))
                & $expectP (($r.Status -ceq 'Uploaded Build 340 to slots 1, 2, 3, and 4. Run them from the brain screen.') -and (-not $r.Busy) -and ($null -eq $script:UploadRun)) ('the success line was: ' + $r.Status)
                & $expectP ($ui.UploadButton.Enabled -and (& $ownVisible $ui.SlotHint)) 'after an upload the button and the idle line should be back'

                # Straight into the brain: no radio wait. Old release: slot 4 is Auto Pathing. PROS made room: said once.
                $script:ConnState = 'brain'
                Set-SelectedBuild $tOld; Update-BuildInfo
                $r = & $runUpload { param($j, $n) if ($n -eq 1) { & $okRun 'There are too many files on the V5' } else { & $okRun } }
                & $expectP ($r.Kinds -ceq 'upload upload upload upload') ('a brain upload should not wait, steps were: ' + $r.Kinds)
                & $expectP (($r.Steps[3].Args.Name -ceq 'Scourge Auto Pathing') -and ($r.Steps[3].Hot -ceq ($tOld + '|autopath-hot.package.bin')) -and ($r.Steps[3].Status -ceq 'Uploading Build 341, 4 of 4: Scourge Auto Pathing (slot 4)... Keep the cable plugged in.')) ('an old build should upload Auto Pathing to slot 4, got: ' + $r.Steps[3].Args.Name + ' / ' + $r.Steps[3].Status)
                & $expectP ($r.Status -ceq 'Uploaded Build 341 to slots 1, 2, 3, and 4. Run them from the brain screen. PROS removed old libraries (and programs that used them) to make room.') ('the made-room note was: ' + $r.Status)

                # A build with only Competition: one slot goes up, the rest are named as skipped.
                Set-SelectedBuild $tOne; Update-BuildInfo
                $r = & $runUpload { param($j, $n) & $okRun }
                & $expectP (($r.Kinds -ceq 'upload') -and ($r.Steps[0].Status -ceq 'Uploading Build 342, 1 of 1: Scourge (slot 1)... Keep the cable plugged in.')) ('a Competition-only build should upload one slot, steps: ' + $r.Kinds + ' / ' + $r.Steps[0].Status)
                $want = 'Uploaded Build 342 to slot 1. Run them from the brain screen. Slot 2 skipped: this build has no Auton Test version, so slot 2 still has its old program. Slot 3 skipped: this build has no Drive Test version, so slot 3 still has its old program. Slot 4 skipped: this build has no Cascade Only version, so slot 4 still has its old program.'
                & $expectP ($r.Status -ceq $want) ('the skipped lines were: ' + $r.Status)

                # First failure stops the run: slot 1 done, slot 2 failed, 3 and 4 not uploaded.
                $script:ConnState = 'controller'
                Set-SelectedBuild $tNew; Update-BuildInfo
                $r = & $runUpload { param($j, $n) if ($j.Kind -eq 'probe') { $heard } elseif ($j.Args.Slot -eq 2) { & $badRun "starting`nboom" } else { & $okRun } }
                & $expectP ($r.Kinds -ceq 'upload probe upload') ('a failure should stop the run, steps: ' + $r.Kinds)
                & $expectP (($r.Status -ceq 'Slot 1 done. Slot 2 failed: PROS said: boom. Slots 3 and 4 not uploaded. Upload again to finish.') -and (-not $r.Busy) -and ($null -eq $script:UploadRun)) ('the failure line was: ' + $r.Status)
                Set-DetailsVisible $false

                # A dropped link: wait, try the slot once more, and carry on when it works.
                $dropped = "Error: This controller doesn't appear to be connected to a V5 Brain"
                $seenDrop = @{ Done = $false }
                $r = & $runUpload { param($j, $n)
                    if ($j.Kind -eq 'probe') { $heard }
                    elseif (($j.Args.Slot -eq 2) -and (-not $seenDrop.Done)) { $seenDrop.Done = $true; & $badRun $dropped }
                    else { & $okRun } }
                & $expectP ($r.Kinds -ceq 'upload probe upload probe upload probe upload probe upload') ('a dropped link should wait and retry that slot once, steps: ' + $r.Kinds)
                & $expectP (($r.Steps[3].Status -ceq "Waiting for the robot's radio to reconnect before slot 2...") -and ($r.Steps[4].Status -ceq 'Retrying Scourge Auton Test (slot 2)... Keep the cable plugged in.')) ('the wait and retry lines were: ' + $r.Steps[3].Status + ' / ' + $r.Steps[4].Status)
                & $expectP ($r.Status -ceq 'Uploaded Build 340 to slots 1, 2, 3, and 4. Run them from the brain screen.') ('after a retry the run should finish, got: ' + $r.Status)
                # The same slot dropping twice is a failure.
                $r = & $runUpload { param($j, $n) if ($j.Kind -eq 'probe') { $heard } elseif ($j.Args.Slot -eq 2) { & $badRun $dropped } else { & $okRun } }
                & $expectP ($r.Kinds -ceq 'upload probe upload probe upload') ('a second drop should not retry again, steps: ' + $r.Kinds)
                & $expectP ($r.Status -ceq 'Slot 1 done. Slot 2 failed: The controller is plugged in but is not linked to the brain. Plug the cable into the brain instead. Slots 3 and 4 not uploaded. Upload again to finish.') ('the second-drop line was: ' + $r.Status)
                # A link that never comes back: waits out the time limit, then tries the slot anyway.
                $script:LinkWaitSec = 0
                $r = & $runUpload { param($j, $n) if ($j.Kind -eq 'probe') { $silent } else { & $okRun } }
                & $expectP (($r.Kinds -ceq 'upload probe upload probe upload probe upload') -and ($r.Status -ceq 'Uploaded Build 340 to slots 1, 2, 3, and 4. Run them from the brain screen.')) ('with no answer the next slot should be tried anyway, steps: ' + $r.Kinds + ' / ' + $r.Status)
                $script:LinkWaitSec = 30
                # An error inside a step must not leave the window locked: the run ends as a failure and Busy clears.
                $savedOutcome = ${function:Get-UploadOutcome}; $savedProgress = ${function:Get-UploadProgressText}; $savedLog = ${function:Add-LogText}
                try {
                    $script:ConnState = 'brain'
                    Set-SelectedBuild $tNew; Update-BuildInfo
                    ${function:Get-UploadOutcome} = { throw 'injected outcome error' }
                    $r = & $runUpload { param($j, $n) & $okRun }
                    & $expectP ((-not $r.Busy) -and ($null -eq $script:UploadRun) -and $ui.UploadButton.Enabled -and ($r.Status -like 'Slot 1 failed: Something went wrong: injected outcome error*')) ('a throw while finishing a step should clear Busy, status: ' + $r.Status + ' busy ' + $r.Busy)
                    ${function:Get-UploadOutcome} = $savedOutcome
                    ${function:Get-UploadProgressText} = { throw 'injected progress error' }
                    $r = & $runUpload { param($j, $n) & $okRun }
                    & $expectP ((-not $r.Busy) -and ($null -eq $script:UploadRun) -and $ui.UploadButton.Enabled -and ($r.Status -like '*injected progress error*')) ('a throw while starting a step should clear Busy, status: ' + $r.Status + ' busy ' + $r.Busy)
                    ${function:Get-UploadProgressText} = $savedProgress
                    $script:ConnState = 'controller'
                    ${function:Add-LogText} = { param([string]$Text) if ($Text -like '*Brain answered*') { throw 'injected probe error' } }
                    $r = & $runUpload { param($j, $n) if ($j.Kind -eq 'probe') { $heard } else { & $okRun } }
                    & $expectP ((-not $r.Busy) -and ($null -eq $script:UploadRun) -and $ui.UploadButton.Enabled -and ($r.Status -like 'Slot 1 done. Slot 2 failed: Something went wrong: injected probe error*')) ('a throw in the link probe callback should clear Busy, status: ' + $r.Status + ' busy ' + $r.Busy)
                } finally {
                    ${function:Get-UploadOutcome} = $savedOutcome; ${function:Get-UploadProgressText} = $savedProgress; ${function:Add-LogText} = $savedLog
                }
                # The link probe never waits past what is left of the wait, and never longer than the Mac's 10 s.
                $script:FakeJobs = New-Object System.Collections.ArrayList
                $script:ConnState = 'controller'
                Set-SelectedBuild $tNew; Update-BuildInfo
                $script:Busy = $false
                Start-Upload
                & $script:FakeJobs[0].OnDone (& $okRun)
                $probeJob = $script:FakeJobs[1]
                & $expectP (($probeJob.Kind -eq 'probe') -and ($probeJob.Args.Timeout -le 10) -and ($probeJob.Args.Timeout -ge 2)) ('the first probe should have a timeout of 10 s at most, got ' + $probeJob.Args.Timeout)
                $script:UploadRun.Deadline = (Get-Date).AddSeconds(4)
                $script:FakeJobs = New-Object System.Collections.ArrayList
                Start-LinkProbe
                & $expectP ($script:FakeJobs[0].Args.Timeout -le 3) ('a probe near the deadline should be cut short, got ' + $script:FakeJobs[0].Args.Timeout)
                $script:UploadRun = $null; $script:Busy = $false; $script:FakeJobs = New-Object System.Collections.ArrayList
                $script:ConnState = 'controller'
                # A slot that dropped partway through PROS is read as a lost link too.
                & $expectP ((Get-UploadOutcome -Run (& $badRun "Couldn't find the response header") -Slot 2).Kind -eq 'LinkLost') 'a missing response header should read as a lost link'
                # Closing during any step still asks first.
                $script:FakeJobs = New-Object System.Collections.ArrayList
                $script:Busy = $false
                Start-Upload
                & $expectP ($script:Busy -and ($script:BusyKind -eq 'upload')) 'the upload should count as running, so closing the window asks first'
                $script:FakeJobs.Clear(); $script:UploadRun = $null; Set-Busy $false
            } finally {
                ${function:Start-BgJob} = $savedBgSlot; ${function:Start-ConnectionCheck} = $savedConnChk
                $script:ProsExe = $savedProsSlot; $script:ConnState = $savedConnSlot; $script:LinkWaitSec = $savedWaitSlot
                $script:UploadRun = $null; Set-Busy $false
                Set-SelectedBuild $savedSelSlot
                foreach ($t in @($tNew, $tOld, $tOne)) { Remove-Item -LiteralPath (Join-Path $uiRoot ('builds\' + $t)) -Recurse -Force -ErrorAction SilentlyContinue }
                Update-BuildInfo
            }
            # A damaged kept.json: no crash, no kept builds, left alone, noted for Details, and saved as .bak on the next change.
            $badKept = '{ "version": 1, "kept": { "build-308-2808722": { "name": "Practice'
            [System.IO.File]::WriteAllText((Join-Path $uiRoot 'kept.json'), $badKept, $utf8Ui)
            Initialize-KeptBuilds
            Update-BuildInfo
            & $expectP (($script:Kept.Count -eq 0) -and $script:KeptDamaged -and ($script:KeptNote -like 'kept.json could not be read*') -and (([System.IO.File]::ReadAllText((Join-Path $uiRoot 'kept.json'))) -ceq $badKept)) 'a damaged kept.json should read as no kept builds, be noted, and be left alone'
            & $expectP ($script:PickerEntries[(Get-PickerIndex 'build-308-2808722')].Group -eq 'other') 'with a damaged kept.json the once-kept build shows as an ordinary build'
            # Get latest code must hear that kept.json is damaged, so it removes nothing (checked on disk above).
            $script:BgArgs = $null
            $savedBgJob = ${function:Start-BgJob}
            ${function:Start-BgJob} = { param([scriptblock]$Body, [hashtable]$JobArgs, [scriptblock]$OnDone) $script:BgArgs = $JobArgs }
            try { Start-Download -SkipUploaderUpdate } finally { ${function:Start-BgJob} = $savedBgJob; Set-Busy $false }
            & $expectP (($null -ne $script:BgArgs) -and ($script:BgArgs.KeptDamaged -eq $true)) 'Get latest code should be told that kept.json is damaged'
            # Rename... and Stop keeping act only on a build shown as kept, and none is while the file is damaged.
            ${function:Show-NameDialog} = { param([string]$Title, [string]$Prompt, [string]$Default, [string]$Action) return 'Renamed' }
            Invoke-RenameBuild
            Remove-KeptBuild 'build-308-2808722'
            & $expectP ((([System.IO.File]::ReadAllText((Join-Path $uiRoot 'kept.json'))) -ceq $badKept) -and $script:KeptDamaged -and (-not (Test-Path (Join-Path $uiRoot 'kept.json.bak')))) 'Rename... and Stop keeping should change nothing while kept.json is damaged'
            ${function:Show-NameDialog} = { param([string]$Title, [string]$Prompt, [string]$Default, [string]$Action) return 'Old one' }
            Invoke-KeepBuild
            & $expectP ((([System.IO.File]::ReadAllText((Join-Path $uiRoot 'kept.json.bak'))) -ceq $badKept) -and ((Read-KeptBuilds (Join-Path $uiRoot 'kept.json')).Kept['build-304-497d4f7'] -ceq 'Old one') -and (-not $script:KeptDamaged)) 'keeping a build should save the damaged kept.json as .bak and write a good one'
            & $expectP (($ui.Status.Text -like 'Kept Old one (Build 304). *kept.json*could not be read*every build on this computer is now kept*Stop keeping the ones you do not want.') -and ($ui.Log.Text -like '*kept.json.bak*')) ('the status should say every build is now kept and Details should name kept.json.bak, got: ' + $ui.Status.Text)
            & $expectP ((Read-KeptBuilds (Join-Path $uiRoot 'kept.json')).Kept['build-308-2808722'] -ceq 'Build 308') 'a build kept only by the damaged file should be kept as "Build 308"'
            # The damaged file had kept 308. After that one Keep the file is good again, so the next Get latest code
            # cleans up. Run the download job's own body on the arguments the window now builds, with only the network
            # stubbed (the newest is 320 and is already here), and check no build that was here goes.
            $script:BgArgs = $null
            ${function:Start-BgJob} = { param([scriptblock]$Body, [hashtable]$JobArgs, [scriptblock]$OnDone) $script:BgArgs = $JobArgs }
            $savedRelFn = ${function:Get-LatestRelease}; $savedFullFn = ${function:Get-FullBuilds}; $savedSaveFn = ${function:Save-ReleaseBuild}
            ${function:Get-LatestRelease} = { param([string]$RelayBase, [string]$Code = '', [string]$Tag = '') $t = 'build-320-2020202'; if ($Tag) { $t = $Tag }; @{ Status = 'ok'; Release = @{ Tag = $t } } }
            ${function:Get-FullBuilds} = { param([string]$RelayBase, [string]$Code = '', [string]$CachePath) $c = Read-FullBuildsCache $CachePath; @{ Status = 'cache'; Builds = $c.Builds; Skipped = @(); Error = 'offline' } }
            ${function:Save-ReleaseBuild} = { param($Release, [string]$RelayBase, [string]$Code, [string]$InstallDir, [string[]]$AssetNames, $Sync = $null) @{ Status = 'current' } }
            try {
                Start-Download -SkipUploaderUpdate
                $rKeep = & { param($JobArgs) $A = $JobArgs; $Sync = $null; & $DownloadBody } $script:BgArgs
            } finally {
                ${function:Start-BgJob} = $savedBgJob; Set-Busy $false
                ${function:Get-LatestRelease} = $savedRelFn; ${function:Get-FullBuilds} = $savedFullFn; ${function:Save-ReleaseBuild} = $savedSaveFn
            }
            $leftUi = @(Get-StoredBuilds $uiRoot | ForEach-Object { [string]$_.Tag }) -join ','
            & $expectP (($leftUi -eq 'build-320-2020202,build-313-3c15a66,build-308-2808722,build-304-497d4f7,build-294-3321f7c') -and (@($rKeep.Evicted).Count -eq 0)) ('keeping a build while kept.json is damaged must not let Get latest code remove the builds kept before, left: ' + $leftUi)
            # Two windows open at once: another window keeps, renames, lets go of, or picks builds after this one
            # read kept.json at start. A save here starts from the file, and Get latest code protects what the file
            # says when it runs, not this window's older copy.
            $kpUi = Join-Path $uiRoot 'kept.json'
            $tagBeforeTwo = $script:SelectedTag; $keptBeforeTwo = [System.IO.File]::ReadAllText($kpUi)
            Set-SelectedBuild 'build-320-2020202' -Save
            Write-KeptBuilds -Path $kpUi -Kept @{ 'build-308-2808722' = 'Mine' }
            Initialize-KeptBuilds
            Write-KeptBuilds -Path $kpUi -Kept @{ 'build-308-2808722' = 'Mine'; 'build-304-497d4f7' = 'Theirs' }
            Set-KeptName 'build-313-3c15a66' 'Three'
            $kTwo = (Read-KeptBuilds $kpUi).Kept
            & $expectP (((@($kTwo.Keys | Sort-Object) -join ',') -eq 'build-304-497d4f7,build-308-2808722,build-313-3c15a66') -and ($kTwo['build-304-497d4f7'] -ceq 'Theirs') -and ($script:Kept.Count -eq 3) -and ($script:PickerEntries[(Get-PickerIndex 'build-304-497d4f7')].Group -eq 'kept')) ('keeping a build should not drop one another window kept since, file has: ' + (@($kTwo.Keys | Sort-Object) -join ','))
            Write-KeptBuilds -Path $kpUi -Kept @{ 'build-308-2808722' = 'Mine'; 'build-304-497d4f7' = 'Theirs'; 'build-294-3321f7c' = 'Also theirs' }
            Remove-KeptBuild 'build-308-2808722'
            $kTwo = (Read-KeptBuilds $kpUi).Kept
            & $expectP (((@($kTwo.Keys | Sort-Object) -join ',') -eq 'build-294-3321f7c,build-304-497d4f7') -and ($script:Kept.Count -eq 2) -and ($ui.Status.Text -like 'Mine (Build 308) is no longer kept.*')) ('stop keeping should start from the file: keep what another window kept, not bring back what it let go, file has: ' + (@($kTwo.Keys | Sort-Object) -join ',') + ' / ' + $ui.Status.Text)
            # This window starts with nothing kept; another window then keeps 304. Get latest code must keep 304.
            Write-KeptBuilds -Path $kpUi -Kept @{}
            Initialize-KeptBuilds
            Write-KeptBuilds -Path $kpUi -Kept @{ 'build-304-497d4f7' = 'Theirs' }
            $runStubbed = {
                $script:BgArgs = $null
                ${function:Start-BgJob} = { param([scriptblock]$Body, [hashtable]$JobArgs, [scriptblock]$OnDone) $script:BgArgs = $JobArgs }
                ${function:Get-LatestRelease} = { param([string]$RelayBase, [string]$Code = '', [string]$Tag = '') $t = 'build-320-2020202'; if ($Tag) { $t = $Tag }; @{ Status = 'ok'; Release = @{ Tag = $t } } }
                ${function:Get-FullBuilds} = { param([string]$RelayBase, [string]$Code = '', [string]$CachePath) $c = Read-FullBuildsCache $CachePath; @{ Status = 'cache'; Builds = $c.Builds; Skipped = @(); Error = 'offline' } }
                ${function:Save-ReleaseBuild} = { param($Release, [string]$RelayBase, [string]$Code, [string]$InstallDir, [string[]]$AssetNames, $Sync = $null) @{ Status = 'current' } }
                try {
                    Start-Download -SkipUploaderUpdate | Out-Null
                    & { param($JobArgs) $A = $JobArgs; $Sync = $null; & $DownloadBody } $script:BgArgs
                } finally {
                    ${function:Start-BgJob} = $savedBgJob; Set-Busy $false
                    ${function:Get-LatestRelease} = $savedRelFn; ${function:Get-FullBuilds} = $savedFullFn; ${function:Save-ReleaseBuild} = $savedSaveFn
                }
            }
            $rTwo = . $runStubbed
            $leftTwo = @(Get-StoredBuilds $uiRoot | ForEach-Object { [string]$_.Tag }) -join ','
            & $expectP (($leftTwo -eq 'build-320-2020202,build-313-3c15a66,build-304-497d4f7,build-294-3321f7c') -and ((@($rTwo.Evicted) -join ',') -eq 'build-308-2808722')) ('Get latest code should keep a build another window kept after this one started, left: ' + $leftTwo)
            # Another window picks 308 (this one still has 320 picked). Get latest code must not remove it.
            if (-not (Test-Path (Join-Path $uiRoot 'builds\build-308-2808722'))) { & $uiMake 'build-308-2808722' '2026-11-07T17:01:00Z' }
            if (-not (Test-Path (Join-Path $uiRoot 'builds\build-304-497d4f7'))) { & $uiMake 'build-304-497d4f7' '2026-11-07T14:48:00Z' }
            Write-SelectedTag -Path $script:SelectedFile -Tag 'build-308-2808722'
            $rTwo = . $runStubbed
            $leftTwo = @(Get-StoredBuilds $uiRoot | ForEach-Object { [string]$_.Tag }) -join ','
            & $expectP (($leftTwo -eq 'build-320-2020202,build-313-3c15a66,build-308-2808722,build-304-497d4f7,build-294-3321f7c') -and (@($rTwo.Evicted).Count -eq 0) -and ($script:SelectedTag -eq 'build-320-2020202')) ('Get latest code should keep the build another window has picked, left: ' + $leftTwo)
            # kept.json damaged by the time Get latest code runs (this window read it as keeping 304): nothing is removed.
            Initialize-KeptBuilds
            [System.IO.File]::WriteAllText($kpUi, $badKept, $utf8Ui)
            Write-SelectedTag -Path $script:SelectedFile -Tag 'build-320-2020202'
            $rTwo = . $runStubbed
            $leftTwo = @(Get-StoredBuilds $uiRoot | ForEach-Object { [string]$_.Tag }) -join ','
            & $expectP (($leftTwo -eq 'build-320-2020202,build-313-3c15a66,build-308-2808722,build-304-497d4f7,build-294-3321f7c') -and (@($rTwo.Evicted).Count -eq 0)) ('Get latest code should remove nothing when kept.json is damaged by the time it runs, left: ' + $leftTwo)
            # This window still shows 304 as kept, but the file is damaged now: Stop keeping changes nothing and says why.
            Remove-KeptBuild 'build-304-497d4f7'
            & $expectP ((([System.IO.File]::ReadAllText($kpUi)) -ceq $badKept) -and $script:KeptDamaged -and ($ui.Status.Text -like 'kept.json could not be read*')) ('Stop keeping should change nothing once kept.json is damaged, got: ' + $ui.Status.Text)
            foreach ($mk in @(@('build-308-2808722', '2026-11-07T17:01:00Z'), @('build-304-497d4f7', '2026-11-07T14:48:00Z'))) { if (-not (Test-Path (Join-Path $uiRoot ('builds\' + $mk[0])))) { & $uiMake $mk[0] $mk[1] } }
            [System.IO.File]::WriteAllText($kpUi, $keptBeforeTwo, $utf8Ui)
            Initialize-KeptBuilds
            Set-SelectedBuild $tagBeforeTwo -Save
            # A newer build on GitHub that is not here yet: the notice, and it leads the list as not downloaded.
            $script:LatestTag = 'build-330-3303303'
            Update-BuildInfo
            & $expectP ($script:NoticeShown -and ($ui.Notice.Text -like '*build-330-3303303*')) 'a newer build that is not downloaded should raise the notice'
            & $expectP ($ui.BuildBox.Items[0] -like 'Build 330   Not downloaded   newest, test build') ('the newest row should be the build not yet here, got ' + $ui.BuildBox.Items[0])
            $script:LatestTag = 'build-320-2020202'
            # One build is still a choice (keep it, or open an older one); no builds at all shows the title.
            foreach ($t in @('build-320-2020202', 'build-313-3c15a66', 'build-308-2808722', 'build-294-3321f7c')) { Remove-Item -LiteralPath (Join-Path $uiRoot ('builds\' + $t)) -Recurse -Force }
            Update-BuildInfo
            & $expectP ((& $ownVisible $ui.BuildBox) -and (-not (& $ownVisible $ui.BuildTitle))) 'one build should still show the drop-down'
            Remove-Item -LiteralPath (Join-Path $uiRoot 'builds\build-304-497d4f7') -Recurse -Force
            Update-BuildInfo
            & $expectP ((-not (& $ownVisible $ui.BuildBox)) -and (& $ownVisible $ui.BuildTitle) -and ($ui.BuildTitle.Text -eq 'No robot code downloaded yet') -and (-not (& $ownVisible $ui.KeepLink)) -and (-not (& $ownVisible $ui.RenameLink))) 'with no builds the title should show and the drop-down and links hide'
        } catch {
            $pickUi.Add('threw: ' + $_.Exception.Message + ' at line ' + $_.InvocationInfo.ScriptLineNumber)
        } finally {
            $InstallDir = $savedInstUi; $script:SelectedFile = $savedSelUi; $script:LatestTag = $savedLatestUi
            ${function:Switch-CloudBuild} = $savedSwitchUi
            ${function:Show-NameDialog} = $savedNameDlg; ${function:Start-OlderBuildList} = $savedOlderFn; ${function:Start-OneBuildDownload} = $savedOneFn
            $script:Kept = $savedKeptUi; $script:KeptDamaged = $savedKeptDamagedUi; $script:FullBuilds = $savedFullUi; $script:FullKnown = $savedFullKnownUi
            Set-SelectedBuild $savedTagUi
            $script:InstalledTag = $savedInstalledUi
            Update-BuildInfo
            Remove-Item -LiteralPath $uiRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
        if ($pickUi.Count -eq 0) { Write-Host ('  Build drop-down: OK (' + $script:PickChecks + ' checks)') } else {
            foreach ($pu in $pickUi) { $failures.Add('build drop-down: ' + $pu) }
            Write-Host ('  Build drop-down: FAIL (' + ($pickUi -join '; ') + ')')
        }
        # The robot buttons: what each robot shows, the stop at each step, downloads that end after a switch, and
        # the Route Map keeping to Meteor. Jobs go into a list and are answered by hand; nothing leaves this computer.
        $savedInstB = $InstallDir; $savedSelB = $script:SelectedFile; $savedTagB = $script:SelectedTag; $savedRobotB = $script:Robot
        $savedLatestB = $script:LatestTag; $savedKeptB = $script:Kept; $savedKeptDamagedB = $script:KeptDamaged; $savedFullB = $script:FullBuilds; $savedFullKnownB = $script:FullKnown
        $savedPubB = @($script:Published); $savedProsB = $script:ProsExe; $savedConnB = $script:ConnState; $savedSendB = $script:SendPath; $savedTesterB = $script:TesterBuildTag
        $savedDetailsB = $script:DetailsShown; $savedScaleB = $script:Scale; $savedCloudR = $script:Cloud; $savedInstalledB = $script:InstalledTag
        $savedFnsB = @{}
        foreach ($fn in @('Start-BgJob', 'Switch-CloudBuild', 'Start-ConnectionCheck', 'Initialize-Cloud', 'Remove-StaleMapCaches', 'Invoke-RobotUpload')) { $savedFnsB[$fn] = (Get-Item ('function:' + $fn)).ScriptBlock }
        $botRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('scourge-botui-' + [Guid]::NewGuid().ToString('N'))
        try {
            $ui = $script:Ui
            $utf8B = New-Object System.Text.UTF8Encoding($false)
            $botMake = {
                param([string]$Tag, [string]$Title, [string]$Notes, [string]$At, [string[]]$More = @('auton-test-hot.package.bin'))
                $dir = Join-Path (Join-Path $botRoot 'builds') $Tag
                foreach ($n in (@($script:AssetNames) + $More)) {
                    $p = Get-ReleaseAssetPath -Root $dir -AssetName $n
                    New-Item -ItemType Directory -Path (Split-Path $p -Parent) -Force | Out-Null
                    [System.IO.File]::WriteAllText($p, ($Tag + '|' + $n), $utf8B)
                }
                [System.IO.File]::WriteAllText((Join-Path $dir 'version.json'), (@{ tag = $Tag; name = $Title; notes = $Notes; built_at = $At } | ConvertTo-Json), $utf8B)
            }
            $b925 = 'build-925-ad50dc5'; $b923 = 'build-923-1234567'; $b874 = 'build-874-762d86a'; $b875 = 'build-875-d155c04'; $b877 = 'build-877-eb0aff9'; $bOdd = 'build-900-abc1234'
            $n874 = "Built from 762d86a: RED Chronos`n`nSlot 2: BLUE Chronos"
            $n877 = 'Built from eb0aff9: Chronos'
            & $botMake $b925 'Build 925 (ad50dc5)' 'Built from ad50dc5: Build 925' '2026-12-16T20:51:43Z' (@($script:TesterAssetNames) + @('auton-test-hot.package.bin', 'drive-test-hot.package.bin', 'cascade-hot.package.bin'))
            & $botMake $b923 'Build 923 (1234567)' 'Built from 1234567: Build 923' '2026-12-16T18:00:00Z'
            & $botMake $b875 'Chronos FWD (Build 875)' 'Built from d155c04: Chronos FWD' '2026-12-12T21:01:46Z'
            & $botMake $b877 'Chronos (Build 877)' $n877 '2026-12-12T20:56:58Z' (@($script:TesterAssetNames) + @('auton-test-hot.package.bin'))
            & $botMake $bOdd 'Build 900 (abc1234)' 'Built from abc1234: Practice arm' '2026-12-01T00:00:00Z'
            [System.IO.File]::WriteAllText((Join-Path $botRoot 'full-builds.json'), ('{"version":1,"builds":[{"tag":"' + $b925 + '","note":"RECF pts"}]}'), $utf8B)
            $InstallDir = $botRoot
            $script:SelectedFile = Join-Path $botRoot 'selected.json'
            Write-SelectedTag -Path $script:SelectedFile -Tag $b925
            $script:BotJobs = New-Object System.Collections.ArrayList
            $script:BotSwitch = 0
            ${function:Start-BgJob} = {
                param([scriptblock]$Body, [hashtable]$JobArgs, [scriptblock]$OnDone)
                $kind = 'other'
                if ([object]::ReferenceEquals($Body, $UploadBody)) { $kind = 'upload' } elseif ([object]::ReferenceEquals($Body, $CheckBody)) { $kind = 'check' }
                elseif ([object]::ReferenceEquals($Body, $DownloadBody)) { $kind = 'download' } elseif ([object]::ReferenceEquals($Body, $OneBuildBody)) { $kind = 'one' }
                elseif ([object]::ReferenceEquals($Body, $RecordBody)) { $kind = 'record' } elseif ([object]::ReferenceEquals($Body, $UploaderCheckBody)) { $kind = 'self' }
                [void]$script:BotJobs.Add(@{ Kind = $kind; Args = $JobArgs; OnDone = $OnDone })
            }
            ${function:Switch-CloudBuild} = { $script:BotSwitch++ }
            ${function:Start-ConnectionCheck} = { }
            ${function:Initialize-Cloud} = { }
            ${function:Remove-StaleMapCaches} = { }
            $script:BotSent = 0
            ${function:Invoke-RobotUpload} = { param([string]$ProsExe, [string]$ProjectDir, [int]$Slot, [string]$Name, [int]$TimeoutSec = 600, $Sync = $null) $script:BotSent++; return @{ ExitCode = 0; Output = 'Finished uploading'; TimedOut = $false; StartError = '' } }
            $script:ProsExe = 'selftest-pros.exe'; $script:ConnState = 'brain'; $script:LatestTag = ''; $script:Published = @(); $script:PublishedNames = @{}
            $script:Busy = $false; $script:NoBuilds = $false
            # Takes the oldest waiting job of a kind, or $null.
            $take = { param([string]$Kind) $j = $null; foreach ($q in @($script:BotJobs)) { if ($q.Kind -eq $Kind) { $j = $q; $script:BotJobs.Remove($q); break } }; $j }
            # Runs an upload job's own body, the way the background thread does.
            $runBody = { param($Job) & { param($JobArgs) $A = $JobArgs; $Sync = $null; & $UploadBody } $Job.Args }
            # The window is hidden here and PerformClick does nothing on a hidden button, so its click event is raised directly.
            $onClick = [System.Windows.Forms.Control].GetMethod('OnClick', [System.Reflection.BindingFlags]'Instance,NonPublic', $null, [type[]]@([System.EventArgs]), $null)
            $press = { param([string]$Name) foreach ($b in $ui.RobotButtons) { if ($b.Text -ceq $Name) { [void]$onClick.Invoke($b, @([System.EventArgs]::Empty)) } } }
            $rowText = { (@($ui.SlotRows | Where-Object { & $ownVisible $_.Slot } | ForEach-Object { $_.Slot.Text + ' ' + $_.Mode.Text + ' ' + $_.Name.Text }) -join ' | ') }
            $rowTags = { (@($script:PickerEntries | ForEach-Object { if ($_.Kind -eq 'older') { 'older' } else { $_.Tag } }) -join ',') }
            $stop877 = 'Build 877 is for Chronos, but Meteor is picked. Pick Chronos to upload it.'

            # First start: Meteor, with everything where it was.
            Initialize-Builds
            Update-BuildInfo
            Update-RobotButtons
            Set-Status 'x' 'info'
            & $expectR ((@($ui.RobotButtons | ForEach-Object { $_.Text }) -join ',') -ceq 'Meteor,Chronos,Fireball') 'the window should have the three robot buttons in order'
            & $expectR (($script:Robot -ceq 'Meteor') -and ($script:SelectedTag -ceq $b925) -and (& $ownVisible $ui.TesterButton) -and $ui.TesterButton.Enabled -and $ui.UploadButton.Enabled) 'the first start should be Meteor with its tests and upload on'
            & $expectR ((& $rowText) -ceq 'Slot 1 Competition Scourge | Slot 2 Auton Test Scourge Auton Test | Slot 3 Drive Test Scourge Drive Test | Slot 4 Cascade Only Scourge Cascade') ('Meteor''s slot list was: ' + (& $rowText))
            & $expectR ((& $rowTags) -ceq ($b925 + ',' + $b923 + ',' + $bOdd + ',older')) ('Meteor''s drop-down was: ' + (& $rowTags))
            # The buttons: on the heading's row, joined, clear of everything else, and before the drop-down in tab order. At every scale.
            foreach ($sc in @(1.0, 1.25, 1.5, 2.0)) {
                $script:Scale = $sc
                Update-Layout
                $rbs = $ui.RobotButtons
                & $expectR (($rbs[0].Top -ge $ui.HeaderLine.Bottom) -and ($rbs[0].Left -ge $ui.CodeLabel.Right) -and ($rbs[2].Right -eq $ui.GetButton.Right) -and ($rbs[2].Bottom -lt $ui.GetButton.Top) -and ($rbs[2].Bottom -lt $ui.BuildBox.Top)) ('at ' + $sc + 'x the robot buttons sit wrong: ' + $rbs[0].Bounds + ' to ' + $rbs[2].Bounds + ', button ' + $ui.GetButton.Bounds)
                & $expectR (($rbs[1].Left -eq ($rbs[0].Right - 1)) -and ($rbs[2].Left -eq ($rbs[1].Right - 1)) -and ($rbs[0].Size -eq $ui.SegUpload.Size)) ('at ' + $sc + 'x the robot buttons should be joined and as big as the view buttons')
                & $expectR (($ui.PracticeButton.Right -eq $ui.UploadButton.Right) -and (($ui.PracticeButton.Left - $ui.SegMap.Right) -eq (Px 6)) -and ($ui.PracticeButton.Top -eq $ui.SegMap.Top) -and ($ui.PracticeButton.Height -eq $ui.SegMap.Height)) ('plain' + ' at ' + $sc + 'x: Practice should stand right of Route Map, at the end of the header')
                $titleW = [System.Windows.Forms.TextRenderer]::MeasureText($ui.HeaderTitle.Text, $script:Fonts.Title).Width * $sc / $savedScaleB
                & $expectR (($ui.HeaderTitle.Left + $titleW) -le $ui.SegUpload.Left) ('plain' + ' at ' + $sc + 'x: the title runs into the Upload button')
                foreach ($pbn in @($ui.SegUpload, $ui.SegMap, $ui.PracticeButton)) { $need = [System.Windows.Forms.TextRenderer]::MeasureText($pbn.Text, $script:Fonts.Strong).Width * $sc / $savedScaleB; & $expectR ($need -le $pbn.Width) ('plain' + ' at ' + $sc + 'x: the words on ' + $pbn.Text + ' need ' + $need + ' of ' + $pbn.Width) }
            }
            # Practice opens the browser at the web uploader's own tab, with no token in the address, also in the middle of a job.
            $openWas = $script:OpenAddress
            $busyWas = $script:Busy
            $viewWas = $script:View
            try {
                $script:Opened = @()
                $script:OpenAddress = { param($Address) $script:Opened += $Address }
                $script:Busy = $true
                Open-Practice
                & $expectR ((($script:Opened -join '|') -ceq 'https://scourge-results.scourge.workers.dev/?tab=practice') -and ($script:View -ceq $viewWas)) ('Practice opened: ' + ($script:Opened -join '|'))
                $script:Busy = $false
                $script:OpenAddress = { param($Address) throw 'no browser' }
                Open-Practice
                & $expectR ($ui.Status.Text -like 'Could not open the browser. Open https://*') ('with no browser Practice should say so, got: ' + $ui.Status.Text)
            } finally { $script:OpenAddress = $openWas; $script:Busy = $busyWas }
            Set-Status 'x' 'info'
            $script:Scale = $savedScaleB
            Update-Layout
            & $expectR (($ui.RobotButtons[0].TabStop) -and ($ui.RobotButtons[2].TabIndex -lt $ui.BuildBox.TabIndex) -and ($ui.RobotButtons[0].TabIndex -lt $ui.RobotButtons[1].TabIndex)) 'the robot buttons should be reached with Tab, before the drop-down'
            & $expectR (($ui.RobotButtons[0].BackColor -eq $script:Colors.Accent) -and ($ui.RobotButtons[1].BackColor -eq $script:Colors.Back) -and ($ui.RobotButtons[0].AccessibleName -ceq 'Meteor, picked robot') -and ($ui.RobotButtons[1].AccessibleName -ceq 'Pick Chronos')) 'only the picked robot should be filled in, and be said to be picked'

            # Chronos: its own builds, two slots by name, no tests, and nothing downloaded.
            & $press 'Chronos'
            & $expectR (($script:Robot -ceq 'Chronos') -and ((Read-RobotName (Join-Path $botRoot 'robot.json')) -ceq 'Chronos') -and ($ui.RobotButtons[1].BackColor -eq $script:Colors.Accent) -and ($ui.RobotButtons[0].BackColor -eq $script:Colors.Back)) 'pressing Chronos should pick it, show it, and remember it'
            & $expectR (($script:SelectedTag -ceq $b875) -and ((& $rowTags) -ceq ($b875 + ',' + $b877 + ',older'))) ('Chronos should open on 875, built after 877, got ' + $script:SelectedTag + ' in ' + (& $rowTags))
            & $expectR ($ui.Status.Text -ceq 'Using Chronos FWD (Build 875). Ready to upload.') ('the status for Chronos was: ' + $ui.Status.Text)
            & $expectR ((& $rowText) -ceq 'Slot 1  Chronos FWD | Slot 2  Chronos FWD 2') ('Chronos''s slot list was: ' + (& $rowText))
            & $expectR ((-not (& $ownVisible $ui.SlotRows[0].Mode)) -and ($ui.SlotRows[0].Name.Left -eq $ui.SlotRows[0].Mode.Left) -and ($ui.SlotHint.Text -ceq 'Ready to upload Chronos FWD (Build 875) to slots 1 and 2.')) ('Chronos''s names should sit next to the slot, idle line: ' + $ui.SlotHint.Text)
            & $expectR (@($ui.TestControls | Where-Object { & $ownVisible $_ }).Count -eq 0) 'robot tests should be hidden for Chronos'
            & $expectR (($ui.SlotHint.Bottom -le $ui.UploadButton.Top) -and ($ui.ConnLabel.Top -ge $ui.UploadButton.Bottom) -and ($ui.ConnLabel.Top -le ($ui.UploadButton.Bottom + (Px 20)))) 'with the tests hidden the connection line should follow the upload button'
            $jobC = & $take 'check'
            & $expectR (($null -ne $jobC) -and ($jobC.Args.Robot -ceq 'Chronos') -and ($script:BotJobs.Count -eq 0)) 'picking a robot should only look for newer code, for that robot'
            & $expectR (((Get-MapTag) -ceq $b925) -and ($script:BotSwitch -eq 0)) ('the Route Map should stay on Meteor''s 925, got ' + (Get-MapTag))

            # Fireball: no builds. Until the list was read the words stay as they are offline.
            & $press 'Fireball'
            & $expectR (($script:SelectedTag -ceq '') -and ($ui.BuildTitle.Text -ceq 'No robot code downloaded yet') -and (-not $ui.UploadButton.Enabled) -and $ui.GetButton.Enabled -and (-not (& $ownVisible $ui.KeepLink))) 'Fireball with nothing here should have Upload and Keep off and Get latest code on'
            & $expectR ((& $rowText) -ceq 'Slot 1 Competition Fireball | Slot 2 Skills Fireball Skills') ('Fireball''s slot list was: ' + (& $rowText))
            $jobT = & $take 'check'
            & $jobC.OnDone @{ Status = 'ok'; Robot = 'Chronos'; Release = @{ Tag = $b874 }; FullStatus = 'none'; Published = $null }
            & $expectR (($script:LatestTag -ceq '') -and (-not $script:NoticeShown)) 'an answer about Chronos must not reach Fireball''s screen'
            & $jobT.OnDone @{ Status = 'offline'; Robot = 'Fireball'; Error = 'x'; FullStatus = 'none'; Published = $null }
            & $expectR ($ui.BuildTitle.Text -ceq 'No robot code downloaded yet') 'offline must not read as "no Fireball build yet"'
            $rowsB = @(@{ Tag = $b925; BuiltAt = '2026-12-16T20:51:43Z'; Robot = 'Meteor'; Name = '' }, @{ Tag = $b874; BuiltAt = '2026-12-12T21:26:38Z'; Robot = 'Chronos'; Name = 'RED Chronos' }, @{ Tag = $b875; BuiltAt = '2026-12-12T21:01:46Z'; Robot = 'Chronos'; Name = 'Chronos FWD' }, @{ Tag = $b877; BuiltAt = '2026-12-12T20:56:58Z'; Robot = 'Chronos'; Name = 'Chronos' })
            & $jobT.OnDone @{ Status = 'empty'; Robot = 'Fireball'; FullStatus = 'none'; Published = $rowsB }
            & $expectR (($ui.BuildTitle.Text -ceq 'No Fireball build yet') -and ($ui.Status.Text -ceq 'No Fireball build is published yet, so there is nothing to upload.') -and (-not $ui.UploadButton.Enabled) -and $ui.GetButton.Enabled) ('with no Fireball build published it should say so, got: ' + $ui.BuildTitle.Text + ' / ' + $ui.Status.Text)
            Start-Upload
            & $expectR (($script:BotJobs.Count -eq 0) -and ($null -eq $script:UploadRun)) 'an upload with no Fireball build should not start'

            # Get latest code for Chronos, and a switch to Fireball before it ends: filed under Chronos, Fireball stays on screen.
            & $press 'Chronos'
            [void](& $take 'check')
            Start-Download
            & $expectR ((-not $ui.RobotButtons[0].Enabled) -and ($ui.GetButton.Text -ceq 'Downloading...')) 'the robot buttons should wait while the app checks for its own update'
            $jobS = & $take 'self'
            & $jobS.OnDone @{ Status = 'offline'; ForClick = $true; Error = 'x' }
            $jobD = & $take 'download'
            & $expectR (($null -ne $jobD) -and ($jobD.Args.Robot -ceq 'Chronos') -and ($jobD.Args.SelectedTag -ceq $b875) -and $ui.RobotButtons[0].Enabled -and (-not $ui.UploadButton.Enabled)) 'the download should be for Chronos, and the robot buttons on while it runs'
            & $press 'Fireball'
            [void](& $take 'check')
            & $expectR (($script:Robot -ceq 'Fireball') -and $script:Busy -and (-not $ui.UploadButton.Enabled) -and ($ui.GetButton.Text -ceq 'Downloading...')) 'the robot can change during a download, which goes on'
            & $botMake $b874 'RED Chronos (Build 874)' $n874 '2026-12-12T21:26:38Z'
            & $jobD.OnDone @{ Status = 'downloaded'; Release = @{ Tag = $b874; Notes = $n874; Name = 'RED Chronos (Build 874)' }; Downloaded = @($b874); Failed = @{}; Evicted = @(); FullStatus = 'none'; Published = $rowsB }
            & $expectR ($ui.Status.Text -ceq 'Downloaded RED Chronos (Build 874). Pick Chronos to upload it.') ('a download that ended after a switch said: ' + $ui.Status.Text)
            & $expectR (($script:Robot -ceq 'Fireball') -and ($script:SelectedTag -ceq '') -and ((Read-SelectedTag (Join-Path $botRoot 'selected-chronos.json')) -ceq $b874) -and ((Read-SelectedTag $script:SelectedFile) -ceq $b925)) 'the screen should stay on Fireball, with the build waiting as Chronos''s pick'
            & $press 'Chronos'
            [void](& $take 'check')
            & $expectR (($script:SelectedTag -ceq $b874) -and ((& $rowText) -ceq 'Slot 1  RED Chronos | Slot 2  BLUE Chronos')) ('Chronos should come back on 874, got ' + $script:SelectedTag + ' / ' + (& $rowText))
            # The same for one build picked from the list.
            Start-OneBuildDownload $b877
            $jobO = & $take 'one'
            & $press 'Meteor'
            [void](& $take 'check')
            & $jobO.OnDone @{ Status = 'downloaded'; Tag = $b877 }
            & $expectR (($ui.Status.Text -ceq 'Downloaded Chronos (Build 877). Pick Chronos to upload it.') -and ($script:SelectedTag -ceq $b925) -and ((Read-SelectedTag (Join-Path $botRoot 'selected-chronos.json')) -ceq $b877)) ('one build that ended after a switch: ' + $ui.Status.Text)
            & $expectR ((& $ownVisible $ui.TesterButton) -and $ui.UploadButton.Enabled -and ($script:TesterBuildTag -ceq $b925) -and ($script:BotSwitch -eq 0)) 'back on Meteor its tests, upload and Route Map should be as they were'

            # The stop, drawn: a Chronos build in use while Meteor is picked.
            Use-Build $b877
            & $expectR (($ui.Status.Text -ceq $stop877) -and (-not $ui.UploadButton.Enabled) -and (-not $ui.TesterButton.Enabled) -and (-not (& $ownVisible $ui.SlotHint)) -and ($ui.Status.ForeColor -eq $script:Colors.Bad)) ('a Chronos build under Meteor should turn Upload off and say why, got: ' + $ui.Status.Text)
            & $expectR (($script:PickerEntries[0].Tag -ceq $b877) -and ($ui.BuildBox.SelectedIndex -eq 0) -and (& $ownVisible $ui.BuildBox)) 'the box should show the build in use, so another can be picked'
            & $expectR (((Read-SelectedTag $script:SelectedFile) -ceq $b925) -and ((Get-MapTag) -ceq $b925)) 'Meteor''s saved pick and the Route Map should stay on 925'
            Set-Status 'Something else' 'info'
            & $expectR ($ui.Status.Text -ceq $stop877) 'another message must not hide why Upload is off'
            Set-Status 'No network.' 'error'
            & $expectR ($ui.Status.Text -ceq ('No network. ' + $stop877)) ('an error should show with the reason, got: ' + $ui.Status.Text)
            Set-KeptName $b877 'Kept one'
            & $expectR ((-not $ui.UploadButton.Enabled) -and ($ui.Status.Text -ceq $stop877)) 'keeping the build must not open the way'
            Set-Busy $true 'send' 'x'; Set-Busy $false
            & $expectR ((-not $ui.UploadButton.Enabled) -and (-not $ui.TesterButton.Enabled)) 'the end of another task must not turn Upload back on'
            # Pressed: the button was drawn from an old look.
            $script:StopText = ''; $ui.UploadButton.Enabled = $true
            Start-Upload
            & $expectR (($script:BotJobs.Count -eq 0) -and ($null -eq $script:UploadRun) -and (-not $script:Busy) -and ($ui.Status.Text -ceq $stop877) -and (-not $ui.UploadButton.Enabled)) ('pressing Upload should look at the build again, got: ' + $ui.Status.Text)
            $script:StopText = ''
            Start-TesterUpload
            & $expectR (($script:BotJobs.Count -eq 0) -and ($ui.Status.Text -ceq $stop877)) 'the tester of a Chronos build should not go up under Meteor'
            # A build that doesn't say.
            Use-Build $bOdd
            & $expectR (($ui.Status.Text -ceq "Build 900 doesn't say which robot it is for, so it can't be uploaded.") -and (-not $ui.UploadButton.Enabled)) ('a build that names no robot should be stopped, got: ' + $ui.Status.Text)
            # The first step that sends: the build changed after the button was pressed.
            Use-Build $b923
            & $expectR (($ui.Status.Text -ceq 'Using Build 923. Ready to upload.') -and $ui.UploadButton.Enabled) ('a Meteor build should be ready again, got: ' + $ui.Status.Text)
            $mapSwitches = $script:BotSwitch
            Start-Upload
            $jobU = & $take 'upload'
            & $expectR (($null -ne $jobU) -and ($jobU.Args.Robot -ceq 'Meteor') -and (-not $ui.RobotButtons[1].Enabled)) 'the robot buttons should be off during an upload'
            & $press 'Chronos'
            & $expectR ($script:Robot -ceq 'Meteor') 'a robot pick during an upload should do nothing'
            $v923 = Join-Path $botRoot ('builds\' + $b923 + '\version.json')
            $text923 = [System.IO.File]::ReadAllText($v923)
            [System.IO.File]::WriteAllText($v923, (@{ tag = $b923; name = 'x'; notes = 'Built from 1234567: Chronos'; built_at = '' } | ConvertTo-Json), $utf8B)
            & $jobU.OnDone (& $runBody $jobU)
            & $expectR (($script:BotSent -eq 0) -and (-not $script:Busy) -and ($null -eq $script:UploadRun) -and ($ui.Status.Text -ceq 'Build 923 is for Chronos, but Meteor is picked. Pick Chronos to upload it.') -and $ui.RobotButtons[1].Enabled) ('the last step before sending should refuse, sent ' + $script:BotSent + ', status: ' + $ui.Status.Text)
            [System.IO.File]::WriteAllText($v923, $text923, $utf8B)
            Use-Build $b925

            # Chronos on Chronos goes up, both slots, under its own names.
            & $press 'Chronos'
            [void](& $take 'check')
            Use-Build $b874
            Start-Upload
            $names = New-Object System.Collections.Generic.List[string]
            for ($g = 0; $g -lt 5; $g++) { $jobU = & $take 'upload'; if ($null -eq $jobU) { break }; $names.Add([string]$jobU.Args.Slot + ' ' + $jobU.Args.Name); & $jobU.OnDone (& $runBody $jobU) }
            & $expectR ((($names.ToArray() -join '|') -ceq '1 RED Chronos|2 BLUE Chronos') -and ($script:BotSent -eq 2) -and ($ui.Status.Text -ceq 'Uploaded RED Chronos (Build 874) to slots 1 and 2. Run them from the brain screen.')) ('a Chronos upload was: ' + ($names.ToArray() -join '|') + ' / ' + $ui.Status.Text)
            # Robot tests are Meteor's, whatever calls them. A recording holds the robot buttons.
            $script:SendPath = Join-Path $botRoot 'full-builds.json'
            foreach ($go in @('Start-TesterUpload', 'Start-Recording', 'Send-Results')) {
                Set-Status 'x' 'info'
                & $go
                & $expectR (($script:BotJobs.Count -eq 0) -and (-not $script:Recording) -and (-not $script:Busy) -and ($ui.Status.Text -ceq 'Robot tests are for Meteor. Pick Meteor to use them.')) ($go + ' with Chronos picked should do nothing, got: ' + $ui.Status.Text)
            }
            $script:Recording = $true
            Update-RobotButtons
            & $press 'Meteor'
            & $expectR (($script:Robot -ceq 'Chronos') -and (-not $ui.RobotButtons[0].Enabled)) 'the robot buttons should be off during a recording'
            $script:Recording = $false
            Update-RobotButtons
            & $expectR ($script:SendPath -ceq (Join-Path $botRoot 'full-builds.json')) 'results that were not sent should wait'

            # A list that was wrong: what comes down as Chronos's newest is Meteor's. Shown and stopped, and no pick is moved.
            Start-Download -SkipUploaderUpdate
            $jobD = & $take 'download'
            & $jobD.OnDone @{ Status = 'current'; Release = @{ Tag = $b923 }; Downloaded = @(); Failed = @{}; Evicted = @(); FullStatus = 'none'; Published = $null }
            & $expectR (($ui.Status.Text -ceq 'Build 923 is for Meteor, but Chronos is picked. Pick Meteor to upload it.') -and (-not $ui.UploadButton.Enabled) -and ((Read-SelectedTag $script:SelectedFile) -ceq $b925) -and ((Read-SelectedTag (Join-Path $botRoot 'selected-chronos.json')) -ceq $b874)) ('a build listed under the wrong robot: ' + $ui.Status.Text)
            Use-Build $b874
            & $expectR ($ui.Status.Text -ceq 'Using RED Chronos (Build 874). Ready to upload.') ('and its own build is ready again: ' + $ui.Status.Text)

            # The Older build list offers the picked robot's builds only.
            $od = New-OlderBuildDialog -Builds @(Select-RobotBuilds -Builds $rowsB -Robot 'Chronos' -Facts (Get-WindowFacts)) -Source 'relay'
            try { & $expectR (($script:Dlg.List.Items.Count -eq 3) -and ($script:Dlg.List.Items[0].Text -ceq 'RED Chronos (Build 874)') -and ($script:Dlg.Help.Text -like 'Every published Chronos build, newest first.*')) 'the older list for Chronos should hold its three builds, newest first by time' } finally { $od.Dispose() }

            # A picture of the window. DrawToBitmap leaves the closed drop-down empty, so its text is painted on, as above.
            $shootR = {
                param([string]$File, [string]$Who)
                if (-not $env:SCOURGE_SCREENSHOT) { return }
                $botShot = Join-Path (Split-Path $env:SCOURGE_SCREENSHOT -Parent) $File
                $testForm.Show()
                [System.Windows.Forms.Application]::DoEvents()
                $testForm.Refresh()
                $bmp = New-Object System.Drawing.Bitmap $testForm.Width, $testForm.Height
                $testForm.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle 0, 0, $testForm.Width, $testForm.Height))
                if (& $ownVisible $ui.BuildBox) {
                    $bg = [System.Drawing.Graphics]::FromImage($bmp)
                    $origin = $testForm.PointToScreen((New-Object System.Drawing.Point(0, 0)))
                    $box = $ui.BuildBox
                    $editRect = New-Object System.Drawing.Rectangle(($origin.X - $testForm.Left + $box.Left + 3), ($origin.Y - $testForm.Top + $box.Top + 3), ($box.Width - 6 - [System.Windows.Forms.SystemInformation]::VerticalScrollBarWidth), ($box.Height - 6))
                    Show-BuildPickerItem $box (New-Object System.Windows.Forms.DrawItemEventArgs($bg, $box.Font, $editRect, $box.SelectedIndex, ([System.Windows.Forms.DrawItemState]::ComboBoxEdit)))
                    $bg.Dispose()
                }
                $bmp.Save($botShot, [System.Drawing.Imaging.ImageFormat]::Png)
                $bmp.Dispose()
                Write-Host ('  ' + $Who + ' screenshot saved: ' + $botShot)
                $testForm.Hide()
            }
            Set-DetailsVisible $false
            & $shootR 'uploader-window-chronos.png' 'Chronos'
            # The same window with its build in the robot's look; it must say and allow the same.
            $saidR = $ui.Status.Text + '|' + $ui.UploadButton.Enabled + '|' + $ui.BuildBox.SelectedIndex + '|' + (& $rowText)
            Set-Look $true
            & $shootR 'uploader-look-build.png' 'Chronos theme with a build'
            & $expectR (($ui.Status.Text + '|' + $ui.UploadButton.Enabled + '|' + $ui.BuildBox.SelectedIndex + '|' + (& $rowText)) -ceq $saidR) 'a look should change nothing the window says or allows'
            # Another robot picked while a look is on takes that robot's look along.
            & $press 'Fireball'; [void](& $take 'check')
            & $expectR (($script:Robot -ceq 'Fireball') -and ($script:Colors.Fill -eq (Get-LookColors 'Fireball').Fill)) 'picking Fireball should bring its look'
            & $press 'Chronos'; [void](& $take 'check')
            # Drawing that fails: the robot, its build and what the window says change all the same, and the next pick works.
            $realLook = ${function:Set-Look}
            try {
                ${function:Set-Look} = { param([bool]$On, [switch]$Save) throw 'no drawing today' }
                & $press 'Fireball'; [void](& $take 'check')
                & $expectR (($script:Robot -ceq 'Fireball') -and (-not $script:SelectedTag) -and ((& $rowText) -like '*Fireball Skills*') -and ($ui.RobotButtons[2].AccessibleName -ceq 'Fireball, picked robot') -and (-not $script:LookOn)) ('a look that cannot be drawn should not stop a pick: ' + $script:Robot + ', build ' + $script:SelectedTag + ', ' + (& $rowText))
                & $press 'Chronos'; [void](& $take 'check')
                & $expectR (($script:Robot -ceq 'Chronos') -and ($script:SelectedTag -ceq $b874)) ('the pick after that should work, got ' + $script:Robot + ' on ' + $script:SelectedTag)
            } finally { ${function:Set-Look} = $realLook }
            Set-Look $false

            # The longest robot name, with nothing published: no name cut short, and a picture of it.
            & $press 'Fireball'
            $jobF = & $take 'check'
            & $jobF.OnDone @{ Status = 'empty'; Robot = 'Fireball'; FullStatus = 'none'; Published = $rowsB }
            & $expectR ((& $ownVisible $ui.BuildTitle) -and (-not (& $ownVisible $ui.BuildBox))) 'with no Fireball build the line that says so should show, not an empty drop-down'
            $wideR = { param($Ctl) [System.Windows.Forms.TextRenderer]::MeasureText([string]$Ctl.Text, $Ctl.Font).Width }
            foreach ($rb in $ui.RobotButtons) { & $expectR ((& $wideR $rb) -le $rb.Width) ($rb.Text + ' is ' + (& $wideR $rb) + ' px wide in a ' + $rb.Width + ' px button') }
            foreach ($row in @($ui.SlotRows | Where-Object { & $ownVisible $_.Slot })) { & $expectR ((& $wideR $row.Name) -le $row.Name.Width) ($row.Name.Text + ' is ' + (& $wideR $row.Name) + ' px wide in a ' + $row.Name.Width + ' px label') }
            & $shootR 'uploader-window-fireball.png' 'Fireball'
            & $press 'Chronos'
            [void](& $take 'check')
            & $expectR (($script:SelectedTag -ceq $b874) -and ($script:BotJobs.Count -eq 0)) ('going back to Chronos should bring its build back, got ' + $script:SelectedTag)

            # The Route Map with another robot picked: one line over the field, which gives up the room for it.
            Set-View 'map' -NoLoad
            & $expectR ((& $ownVisible $ui.MapRobotNote) -and ($ui.MapRobotNote.Text -ceq "These routes are Meteor's. Chronos has none here yet.") -and (-not (& $ownVisible $ui.RobotButtons[0]))) ('the Route Map line was: ' + $ui.MapRobotNote.Text)
            foreach ($short in @(0, 560, 500, 440)) {
                $script:MapMaxHeight = Px $short
                Update-MapLayout
                & $expectR (($ui.MapRobotNote.Bottom -le $ui.MapCanvas.Top) -and ($ui.MapCanvas.Height -ge (Px 280)) -and ($ui.MapCanvas.Bottom -le $testForm.ClientSize.Height) -and ($ui.MapRobotNote.Right -lt $ui.MapRouteBox.Left)) ('at ' + $short + ' px the line and the field sit wrong: ' + $ui.MapRobotNote.Bounds + ' ' + $ui.MapCanvas.Bounds)
            }
            $script:MapMaxHeight = 0
            # What the map asks the route service for, and which answers it takes, go by Meteor's build too.
            $script:Cloud = @{ Inited = $true; Code = 'x'; Fetching = $false; Again = $false; Pending = $false; CacheLoaded = $false; Fresh = $false; Offline = $false; Unauthorized = $false; Error = ''
                Data = @{ Sim = $null; Recorded = $null; Note = ''; RecordedUpdated = '' }; Sessions = @(); Fetched = ''; Route = 'AWP'; Side = 'L'; Keys = '' }
            Start-CloudFetch
            $jobM = @(& $take 'other'; & $take 'other')
            & $expectR (($jobM.Count -eq 2) -and ($jobM[0].Args.Build -ceq $b925) -and ($jobM[1].Args.Build -ceq $b925) -and ($jobM[1].Args.CachePath -like ('*map-cloud-' + $b925 + '.json'))) ('with Chronos picked the map should ask for Meteor''s 925, got ' + (@($jobM | ForEach-Object { $_.Args.Build }) -join ','))
            & $expectR ((Get-CloudNote) -like '*no prediction for build 925 yet*') ('the note under the route list should name Meteor''s build, got: ' + (Get-CloudNote))
            Set-CloudResult @{ Status = 'offline'; Build = $b925 }
            & $expectR ($script:Cloud.Offline -and ($script:BotJobs.Count -eq 0)) 'an answer for Meteor''s build should be taken, not asked for again'
            Set-View 'upload'
            & $expectR ((& $ownVisible $ui.RobotButtons[0]) -and (@($ui.TestControls | Where-Object { & $ownVisible $_ }).Count -eq 0) -and (-not (& $ownVisible $ui.SlotRows[2].Slot))) 'back from the Route Map, Chronos''s view should still leave out the tests and slots 3 and 4'
            & $press 'Meteor'
            Set-View 'map' -NoLoad
            & $expectR (-not (& $ownVisible $ui.MapRobotNote)) 'with Meteor picked the Route Map has no such line'
            Set-View 'upload'
            & $expectR (($script:SelectedTag -ceq $b925) -and ($ui.TestControls.Count -eq @($ui.TestControls | Where-Object { & $ownVisible $_ }).Count)) 'back on Meteor everything should be there again'
            # The next start opens on the remembered robot and that robot's build.
            & $press 'Chronos'
            $script:Robot = 'Meteor'
            Initialize-Builds
            & $expectR (($script:Robot -ceq 'Chronos') -and ($script:SelectedTag -ceq $b874)) ('the next start should be Chronos on 874, got ' + $script:Robot + ' ' + $script:SelectedTag)
        } catch {
            [void]$robotFails.Add('window threw: ' + $_.Exception.Message + ' at line ' + $_.InvocationInfo.ScriptLineNumber)
        } finally {
            foreach ($fn in @($savedFnsB.Keys)) { Set-Item ('function:' + $fn) $savedFnsB[$fn] }
            $InstallDir = $savedInstB; $script:SelectedFile = $savedSelB; $script:Robot = $savedRobotB; $script:Scale = $savedScaleB; $script:MapMaxHeight = 0
            $script:LatestTag = $savedLatestB; $script:Kept = $savedKeptB; $script:KeptDamaged = $savedKeptDamagedB; $script:FullBuilds = $savedFullB; $script:FullKnown = $savedFullKnownB
            $script:Published = @(); $script:PublishedNames = @{}; Set-Published $savedPubB
            $script:ProsExe = $savedProsB; $script:ConnState = $savedConnB; $script:SendPath = $savedSendB; $script:Cloud = $savedCloudR
            $script:Recording = $false; $script:UploadRun = $null; $script:NoBuilds = $false; $script:StopText = ''
            Set-Busy $false
            Set-View 'upload'
            Set-SelectedBuild $savedTagB
            $script:InstalledTag = $savedInstalledB
            Update-BuildInfo
            $script:TesterBuildTag = $savedTesterB
            Update-RobotButtons
            Set-DetailsVisible $savedDetailsB
            Remove-Item -LiteralPath $botRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
        if ($robotFails.Count -eq 0) { Write-Host ('  Robot picker: OK (' + $script:RobotChecks + ' checks)') } else {
            foreach ($rf in $robotFails) { $failures.Add('robot picker: ' + $rf) }
            Write-Host ('  Robot picker: FAIL (' + ($robotFails -join '; ') + ')')
        }
        # The robots' looks: three themes and off. Off has to be today's window: every color, size and, where a
        # window can be shown (CI), every pixel.
        $lookFails = New-Object System.Collections.Generic.List[string]
        $script:LookChecks = 0
        $expectL = { param($ok, $what) $script:LookChecks++; if (-not $ok) { [void]$lookFails.Add($what) } }
        $savedRobotL = $script:Robot; $savedSelL = $script:SelectedFile; $savedDetailsL = $script:DetailsShown; $savedScaleL = $script:Scale
        $savedStatusL = $ui.Status.Text; $savedKindL = $script:StatusKind; $savedPickerL = $script:BuildPickerShown; $savedTagL = $script:SelectedTag
        $lookRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('scourge-look-' + [Guid]::NewGuid().ToString('N'))
        try {
            [void][System.IO.Directory]::CreateDirectory($lookRoot)
            $script:SelectedFile = Join-Path $lookRoot 'selected.json'
            $lum = { param($Color) $v = foreach ($n in @($Color.R, $Color.G, $Color.B)) { $x = $n / 255.0; if ($x -le 0.04045) { $x / 12.92 } else { [math]::Pow(($x + 0.055) / 1.055, 2.4) } }; 0.2126 * $v[0] + 0.7152 * $v[1] + 0.0722 * $v[2] }
            $contrast = { param($A, $B) $la = & $lum $A; $lb = & $lum $B; ([math]::Max($la, $lb) + 0.05) / ([math]::Min($la, $lb) + 0.05) }
            # Everything a person could see of every control, as text.
            $facts = {
                $list = New-Object System.Collections.Generic.List[string]
                $walk = {
                    param($Ctl, $Name)
                    $line = $Name + ' ' + $Ctl.GetType().Name + ' ' + $Ctl.Bounds + ' ' + $Ctl.BackColor.ToArgb() + ' ' + $Ctl.ForeColor.ToArgb() + ' ' + $Ctl.Padding + ' ' + $Ctl.Text
                    if ($Ctl -is [System.Windows.Forms.LinkLabel]) { $line += ' ' + $Ctl.LinkColor.ToArgb() + ' ' + $Ctl.ActiveLinkColor.ToArgb() + ' ' + $Ctl.DisabledLinkColor.ToArgb() }
                    if ($Ctl -is [System.Windows.Forms.Button]) { $line += ' ' + $Ctl.FlatAppearance.BorderColor.ToArgb() + ' ' + $Ctl.FlatAppearance.MouseOverBackColor.ToArgb() + ' ' + $Ctl.FlatAppearance.MouseDownBackColor.ToArgb() }
                    if ($Ctl -is [System.Windows.Forms.ComboBox]) { $line += ' ' + $Ctl.FlatStyle + ' ' + $Ctl.DrawMode + ' ' + $Ctl.ItemHeight + ' ' + ($null -eq $Ctl.Region) }
                    if ($Ctl -is [System.Windows.Forms.ListView]) { $line += ' ' + $Ctl.OwnerDraw }
                    $list.Add($line)
                    $i = 0
                    foreach ($child in $Ctl.Controls) { & $walk $child ($Name + '.' + $i); $i++ }
                }
                & $walk $testForm 'form'
                return ($list.ToArray() -join "`n")
            }
            $bitmap = {
                $testForm.Show()
                [System.Windows.Forms.Application]::DoEvents()
                $testForm.Refresh()
                $b = New-Object System.Drawing.Bitmap $testForm.Width, $testForm.Height
                $testForm.DrawToBitmap($b, (New-Object System.Drawing.Rectangle 0, 0, $testForm.Width, $testForm.Height))
                $testForm.Hide()
                return $b
            }
            $pixels = {
                param($Bmp)
                $ms = New-Object System.IO.MemoryStream
                $Bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Bmp)
                $h = [System.Security.Cryptography.SHA256]::Create()
                try { return [BitConverter]::ToString($h.ComputeHash($ms.ToArray())) } finally { $h.Dispose(); $ms.Dispose() }
            }
            $script:Robot = 'Meteor'
            Update-RobotButtons
            Set-DetailsVisible $true
            Set-Status 'Ready to upload.' 'success'
            Update-Layout
            # The hidden map view keeps the last places it was given, so it is laid out the same way before both looks.
            Set-View 'map' -NoLoad; Set-View 'upload'
            & $expectL ((-not $script:LookOn) -and ($script:Colors.Back.ToArgb() -eq [System.Drawing.Color]::White.ToArgb())) 'the window should be built plain'
            & $expectL ((& $ownVisible $ui.LookSwitch) -and ($ui.LookSwitch.Text -ceq 'Robot Themes') -and ($ui.LookSwitch.Top -ge $ui.DetailsLink.Bottom) -and ($ui.LookSwitch.Bottom -le $ui.Log.Top)) 'the switch should be in Details, above the log'
            $plainFacts = & $facts
            $plainSize = $script:UploadLayoutSize
            $plainPixels = ''
            if ($env:SCOURGE_SCREENSHOT) { $plainShot = & $bitmap; $plainPixels = & $pixels $plainShot }
            Set-DetailsVisible $false
            & $expectL (-not (& $ownVisible $ui.LookSwitch)) 'with Details closed the switch should not show'
            $closedSize = $script:UploadLayoutSize

            foreach ($who in @(Get-RobotNames)) {
                $script:Robot = $who
                Set-Look $true
                Update-RobotButtons
                $c = $script:Colors
                foreach ($pair in @('Text Back', 'Text HeaderBack', 'Text Control', 'Text SegOn', 'Text PickHot', 'Muted Back', 'Muted HeaderBack', 'Muted PickHot', 'Accent Back', 'Accent PickBack', 'OnFill Fill', 'OnFill FillTop', 'OnFill FillLow', 'Good Back', 'Warn Back', 'Bad Back', 'DisabledText Disabled')) {
                    $n = $pair.Split(' ')
                    $k = & $contrast $c[$n[0]] $c[$n[1]]
                    & $expectL ($k -ge 4.45) ($who + ': ' + $n[0] + ' on ' + $n[1] + ' is only ' + $k.ToString('0.00') + ' to 1')
                }
                foreach ($same in 'Good', 'Warn', 'Bad') { & $expectL ($c[$same].ToArgb() -eq (Get-LookColors 'Meteor')[$same].ToArgb()) ($who + ' changes what ' + $same + ' looks like') }
                # The ground picture is dim enough for the small grey text anywhere on it.
                foreach ($pic in @($who, ($who + 'Ground'))) { & $expectL ($null -ne (Get-LookPicture $pic)) ($pic + ' picture did not load') }
                $gp = Get-LookPicture ($who + 'Ground')
                if ($null -ne $gp) {
                    $worst = 99.0
                    for ($gx = 0; $gx -lt $gp.Width; $gx += 23) { for ($gy = 0; $gy -lt $gp.Height; $gy += 11) { $k = & $contrast $c.Muted $gp.GetPixel($gx, $gy); if ($k -lt $worst) { $worst = $k } } }
                    & $expectL ($worst -ge 4.45) ($who + ': grey text on the ground picture is only ' + $worst.ToString('0.00') + ' to 1')
                }
                & $expectL (($testForm.BackColor -eq $c.Back) -and ($ui.CodeLabel.ForeColor -eq $c.Muted) -and ($ui.BuildTitle.ForeColor -eq $c.Text) -and ($ui.DetailsLink.LinkColor -eq $c.Accent) -and ($ui.Log.BackColor -eq $c.LogBack) -and ($ui.Status.ForeColor -eq $c.Good) -and ($ui.MapKeyWarn.ForeColor -eq $c.Warn)) ($who + ': some colors were not changed')
                & $expectL ($ui.MapCanvas.BackColor -eq $script:MapColors.HeaderBack) ($who + ': the map drawing should have its own colors')
                foreach ($sc in @(1.0, 1.25, 1.5, 2.0)) {
                    $script:Scale = $sc
                    Update-Layout
                    $rbs = $ui.RobotButtons
                    $gap1 = $rbs[1].Left - $rbs[0].Right; $gap2 = $rbs[2].Left - $rbs[1].Right
                    & $expectL (($rbs[0].Width -eq $rbs[1].Width) -and ($rbs[1].Width -eq $rbs[2].Width) -and ($gap1 -eq $gap2) -and ($gap1 -ge (Px 5))) ($who + ' at ' + $sc + 'x: the robot buttons should be one width with one gap, got ' + $rbs[0].Bounds + $rbs[1].Bounds + $rbs[2].Bounds)
                    & $expectL (($rbs[0].Left -eq $ui.UploadButton.Left) -and ($rbs[2].Right -eq $ui.UploadButton.Right)) ($who + ' at ' + $sc + 'x: the robot buttons should line up with the upload button')
                    & $expectL (($ui.SegMap.Left - $ui.SegUpload.Right) -eq (Px 6)) ($who + ' at ' + $sc + 'x: Upload and Route Map should stand apart')
                    & $expectL (($ui.PracticeButton.Right -eq $ui.UploadButton.Right) -and (($ui.PracticeButton.Left - $ui.SegMap.Right) -eq (Px 6)) -and ($ui.PracticeButton.Top -eq $ui.SegMap.Top) -and ($ui.PracticeButton.Height -eq $ui.SegMap.Height)) ($who + ' at ' + $sc + 'x: Practice should stand right of Route Map, at the end of the header')
                    $titleW = [System.Windows.Forms.TextRenderer]::MeasureText($ui.HeaderTitle.Text, $script:Fonts.Title).Width * $sc / $savedScaleL
                    & $expectL (($ui.HeaderTitle.Left + $titleW) -le $ui.SegUpload.Left) ($who + ' at ' + $sc + 'x: the title runs into the Upload button')
                    foreach ($pbn in @($ui.SegUpload, $ui.SegMap, $ui.PracticeButton)) { $need = [System.Windows.Forms.TextRenderer]::MeasureText($pbn.Text, $script:Fonts.Strong).Width * $sc / $savedScaleL; & $expectL ($need -le $pbn.Width) ($who + ' at ' + $sc + 'x: the words on ' + $pbn.Text + ' need ' + $need + ' of ' + $pbn.Width) }
                    & $expectL (($rbs[0].Top -ge $ui.HeaderLine.Bottom) -and ($rbs[0].Bottom -lt $ui.GetButton.Top) -and ($rbs[0].Bottom -lt $ui.BuildTitle.Top)) ($who + ' at ' + $sc + 'x: the banners touch what is around them')
                }
                $script:Scale = $savedScaleL
                Update-Layout
                foreach ($rb in $ui.RobotButtons) { & $expectL ([System.Windows.Forms.TextRenderer]::MeasureText([string]$rb.Text, $script:Fonts.Strong).Width -le ($rb.Width - (Px 14))) ($rb.Text + ' does not fit its banner') }
            }
            $script:Robot = 'Meteor'
            Set-Look $true
            & $expectL ($script:UploadLayoutSize.Height -le $closedSize.Height) ('the window should not get taller with a theme: ' + $script:UploadLayoutSize.Height + ' against ' + $closedSize.Height)

            # An error is on a red plate, and nothing of the plate stays behind.
            Set-Status 'Build 877 is for Chronos, but Meteor is picked. Pick Chronos to upload it.' 'error'
            & $expectL (($ui.Status.BackColor.R -gt 40) -and ($ui.Status.Padding.Left -gt 0) -and ((& $contrast $ui.Status.ForeColor $ui.Status.BackColor) -gt 7)) 'an error should stand on its red plate'
            Set-Status 'Ready to upload.' 'success'
            & $expectL (($ui.Status.BackColor.A -eq 0) -and ($ui.Status.Padding.Left -eq 0) -and ($ui.Status.ForeColor -eq $script:Colors.Good)) 'the red plate should go with the error'

            # Every painter runs without an error, off screen.
            $pb = New-Object System.Drawing.Bitmap (Px 480), (Px 700)
            $pg = [System.Drawing.Graphics]::FromImage($pb)
            try {
                Show-LookGround $pg (New-Object System.Drawing.Size((Px 480), (Px 700)))
                & $expectL ($pb.GetPixel((Px 240), (Px 600)).A -eq 255) 'the ground picture was not drawn'
                foreach ($btn in (@($ui.RobotButtons) + @($ui.UploadButton, $ui.GetButton, $ui.SegUpload, $ui.SegMap, $ui.SendButton))) { Show-ButtonFace $btn $pg }
            } catch { [void]$lookFails.Add('painting threw: ' + $_.Exception.Message + ' at line ' + $_.InvocationInfo.ScriptLineNumber) } finally { $pg.Dispose(); $pb.Dispose() }

            # Pictures of all three, an error, the map and a dialog.
            if ($env:SCOURGE_SCREENSHOT) {
                $script:BuildPickerShown = $true
                foreach ($who in @('Chronos', 'Fireball', 'Meteor')) {
                    $script:Robot = $who
                    Set-Look $true
                    Update-SlotList
                    Update-RobotButtons
                    Update-Layout
                    & $shootR ('uploader-look-' + $who.ToLowerInvariant() + '.png') ($who + ' theme')
                }
                Set-DetailsVisible $true
                & $shootR 'uploader-look-details.png' 'Theme, Details open'
                Set-DetailsVisible $false
                $script:Robot = 'Fireball'
                Set-Look $true
                Update-SlotList
                Update-RobotButtons
                $ui.UploadButton.Enabled = $false
                Set-Status 'Build 877 is for Chronos, but Fireball is picked. Pick Chronos to upload it.' 'error'
                & $shootR 'uploader-look-error.png' 'Theme, error'
                Set-Status 'Ready to upload.' 'success'
                $ui.UploadButton.Enabled = $true
                Set-View 'map' -NoLoad
                & $shootR 'uploader-look-map.png' 'Theme, Route Map'
                Set-View 'upload'
                $nd = New-NameDialog -Title 'Keep this build' -Prompt 'Give this build a name.' -Default 'Practice auton' -Action 'Keep'
                try {
                    $nd.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
                    $nd.Show(); [System.Windows.Forms.Application]::DoEvents(); $nd.Refresh()
                    $b = New-Object System.Drawing.Bitmap $nd.Width, $nd.Height
                    $nd.DrawToBitmap($b, (New-Object System.Drawing.Rectangle 0, 0, $nd.Width, $nd.Height))
                    $b.Save((Join-Path (Split-Path $env:SCOURGE_SCREENSHOT -Parent) 'uploader-look-dialog.png'), [System.Drawing.Imaging.ImageFormat]::Png)
                    $b.Dispose()
                } finally { $nd.Dispose() }
                $script:BuildPickerShown = $savedPickerL
            }

            # Off again: exactly the window from before.
            $script:Robot = 'Meteor'
            Set-Look $false -Save
            Update-SlotList
            Update-RobotButtons
            Set-Status 'Ready to upload.' 'success'
            Set-DetailsVisible $true
            Set-View 'map' -NoLoad; Set-View 'upload'
            foreach ($k in @($script:PlainColors.Keys)) { & $expectL ($script:Colors[$k] -eq $script:PlainColors[$k]) ('switched off, ' + $k + ' is not the plain color') }
            $offFacts = & $facts
            if ($offFacts -cne $plainFacts) {
                $pa = $plainFacts.Split("`n"); $oa = $offFacts.Split("`n")
                for ($i = 0; $i -lt [math]::Max($pa.Length, $oa.Length); $i++) { if ($pa[$i] -cne $oa[$i]) { [void]$lookFails.Add('switched off, a control differs: was ' + $pa[$i] + ' now ' + $oa[$i]); break } }
            }
            $script:LookChecks++
            & $expectL ($script:UploadLayoutSize -eq $plainSize) 'switched off, the window has another size'
            if ($env:SCOURGE_SCREENSHOT) {
                $b = & $bitmap
                $where = ''
                if ((& $pixels $b) -cne $plainPixels) {
                    $x0 = 99999; $y0 = 99999; $x1 = -1; $y1 = -1
                    for ($py = 0; $py -lt [math]::Min($b.Height, $plainShot.Height); $py++) { for ($px = 0; $px -lt [math]::Min($b.Width, $plainShot.Width); $px++) {
                        if ($b.GetPixel($px, $py) -ne $plainShot.GetPixel($px, $py)) { if ($px -lt $x0) { $x0 = $px }; if ($px -gt $x1) { $x1 = $px }; if ($py -lt $y0) { $y0 = $py }; if ($py -gt $y1) { $y1 = $py } }
                    } }
                    $where = '' + $b.Size + ' against ' + $plainShot.Size + ', from ' + $x0 + ',' + $y0 + ' to ' + $x1 + ',' + $y1
                }
                & $expectL (-not $where) ('switched off, the window does not look the same as before: ' + $where)
                $plainShot.Save((Join-Path (Split-Path $env:SCOURGE_SCREENSHOT -Parent) 'uploader-look-before.png'), [System.Drawing.Imaging.ImageFormat]::Png)
                $plainShot.Dispose()
                $b.Save((Join-Path (Split-Path $env:SCOURGE_SCREENSHOT -Parent) 'uploader-look-off.png'), [System.Drawing.Imaging.ImageFormat]::Png)
                $b.Dispose()
            }

            # The Route Map view with rows in its lists, against the same picture from before any look.
            if ($null -ne $listsBefore) {
                $listsAfter = & $listShot
                $dirName = Split-Path $env:SCOURGE_SCREENSHOT -Parent
                $listsBefore.Save((Join-Path $dirName 'uploader-look-lists-before.png'), [System.Drawing.Imaging.ImageFormat]::Png)
                $listsAfter.Save((Join-Path $dirName 'uploader-look-lists-off.png'), [System.Drawing.Imaging.ImageFormat]::Png)
                # To the pixel, but for one: a list that started afresh may draw the last pixel of its frame beside its
                # column heads differently. Anything wider or anywhere else is a difference.
                $edges = @(foreach ($lv in @($ui.MapList, $ui.MapTable)) { $lv.Right + $testForm.PointToScreen((New-Object System.Drawing.Point(0, 0))).X - $testForm.Left - 1 })
                $other = 0; $atX = ''
                for ($py = 0; $py -lt $listsAfter.Height; $py++) { for ($px = 0; $px -lt $listsAfter.Width; $px++) {
                    if (($listsAfter.GetPixel($px, $py) -ne $listsBefore.GetPixel($px, $py)) -and ($edges -notcontains $px)) { $other++; $atX = '' + $px + ',' + $py }
                } }
                & $expectL ($other -eq 0) ('switched off, the Route Map view does not look the same as before: ' + $other + ' pixels, the last at ' + $atX)
                $listsAfter.Dispose()
            }

            # Short screens: a laptop of 768 pixels, and 1080 at 125 and 150 percent. Meteor, a build with its links, Details
            # open, plain and with the look: the switch has to be in view, and the top a scroll away.
            if ($env:SCOURGE_SCREENSHOT) {
                $savedLinksL = $script:KeepLinksShown
                # What a start with a build really says: two lines of status, and the line that names the slots.
                Set-Status 'Ready. Plug USB into the controller, or the brain as a backup, then click Upload to robot.' 'info'
                $savedHintL = $script:SlotHintShown; $savedHintTextL = $ui.SlotHint.Text; $savedMetaL = $ui.BuildMeta.Text
                $script:SlotHintShown = $true; $ui.SlotHint.Text = 'Ready to upload Build 925 to slots 1, 2, 3, and 4.'
                $ui.BuildMeta.Text = "Commit ad50dc5`r`nBuilt Dec 16, 2026 1:51 PM"
                $testForm.Show()
                foreach ($screen in @(@(768, 1.0), @(1080, 1.25), @(1080, 1.5))) {
                    foreach ($themed in @($false, $true)) {
                        $script:Scale = $screen[1]
                        $script:Robot = 'Meteor'
                        $script:BuildPickerShown = $true; $script:KeepLinksShown = $true
                        # Less the taskbar and the title bar.
                        $room = $screen[0] - (Px 48) - (Px 39)
                        $script:WindowRoom = 0
                        Set-DetailsVisible $false
                        Set-Look $themed
                        $name = '' + $screen[0] + ' px at ' + $screen[1] + 'x, ' + $(if ($themed) { 'theme' } else { 'plain' })
                        if (-not $themed) {
                            $cut = @(foreach ($pair in @(@('Upload', $ui.UploadButton), @('Robot tests', $ui.RecordButton), @('Send results', $ui.SendButton), @('brain line', $ui.ConnLabel), @('status', $ui.Status), @('Show details', $ui.DetailsLink))) { if ($pair[1].Bottom -gt $room) { $pair[0] } })
                            $cutText = 'nothing'
                            if ($cut.Count -gt 0) { $cutText = $cut -join ', ' }
                            Write-Host ('  ' + $name + ': room ' + $room + ', the window wants ' + $script:UploadLayoutSize.Height + ' with Details closed. Below the edge without scrolling: ' + $cutText)
                        }
                        $script:WindowRoom = $room
                        Set-DetailsVisible $true
                        [System.Windows.Forms.Application]::DoEvents()
                        $edge = [math]::Min($room, $testForm.ClientSize.Height)
                        & $expectL (($ui.LookSwitch.Top -ge 0) -and ($ui.LookSwitch.Bottom -le $edge)) ($name + ': the switch is at ' + $ui.LookSwitch.Bounds + ' in a window that shows ' + $edge)
                        & $expectL ($ui.LookSwitch.Bottom -le $ui.Log.Top) ($name + ': the switch should be above the log')
                        $testForm.AutoScrollPosition = New-Object System.Drawing.Point(0, 0)
                        & $expectL (($ui.Header.Top -eq 0) -and ($ui.Header.Width -le $testForm.ClientSize.Width) -and (-not $testForm.HorizontalScroll.Visible)) ($name + ': the top should be a scroll away, and nothing to the side')
                        # A new status line must not throw the reader back to the top.
                        Set-DetailsVisible $true
                        $was = $ui.LookSwitch.Top
                        Update-Layout
                        & $expectL ($ui.LookSwitch.Top -eq $was) ($name + ': laying out again moved the page from ' + $was + ' to ' + $ui.LookSwitch.Top)
                        # The seconds of a running upload: nothing on the page moves, not even there and back.
                        $savedStatusL = $ui.Status.Text
                        Set-Status 'Uploading (5 s)' 'working'
                        $script:Moves = 0
                        $moved = { $script:Moves++ }
                        $ui.UploadButton.add_LocationChanged($moved)
                        Set-Status 'Uploading (6 s)' 'working' -Tick
                        $ui.UploadButton.remove_LocationChanged($moved)
                        & $expectL (($script:Moves -eq 0) -and ($ui.Status.Text -ceq 'Uploading (6 s)')) ($name + ': a second going by moved the page ' + $script:Moves + ' times')
                        Set-Status $savedStatusL 'info'
                        # The wheel over the build drop-down scrolls the window.
                        $testForm.AutoScrollPosition = New-Object System.Drawing.Point(0, 0)
                        & $wheelDown $ui.BuildBox
                        & $expectL ($testForm.AutoScrollPosition.Y -lt 0) ($name + ': the wheel over the build drop-down should scroll the window')
                        Set-View 'map' -NoLoad
                        & $expectL (-not $testForm.AutoScroll) ($name + ': the Route Map should not scroll')
                        Set-View 'upload'
                    }
                }
                $script:Scale = $savedScaleL; $script:WindowRoom = 0
                $script:BuildPickerShown = $savedPickerL; $script:KeepLinksShown = $savedLinksL
                $script:SlotHintShown = $savedHintL; $ui.SlotHint.Text = $savedHintTextL; $ui.BuildMeta.Text = $savedMetaL
                Set-Status 'Ready to upload.' 'success'
                Set-Look $true
                # The ground is drawn again when the window changes its height.
                $script:Redrawn = 0
                $count = { $script:Redrawn++ }
                $testForm.add_Invalidated($count)
                Set-DetailsVisible $false
                $testForm.remove_Invalidated($count)
                & $expectL ($script:Redrawn -gt 0) 'closing Details should draw the ground picture again'
                Set-DetailsVisible $true
                Set-Look $false
                & $expectL (-not $testForm.AutoScroll) 'with room for everything the window should not scroll'
                $testForm.Hide()
            }

            # The switch: at once, remembered, and on where nothing or nonsense is stored.
            & $expectL (-not (Read-LookPick)) 'off should be remembered'
            $ui.LookSwitch.Checked = $true
            & $expectL ($script:LookOn -and (Read-LookPick)) 'the switch should work at once and be remembered'
            $ui.LookSwitch.Checked = $false
            & $expectL ((-not $script:LookOn) -and (-not (Read-LookPick))) 'the switch should work back too'
            [System.IO.File]::WriteAllText((Get-LookFile), '{ broken')
            & $expectL (Read-LookPick) 'a damaged look.json should mean on'
            Remove-Item -LiteralPath (Get-LookFile) -Force
            & $expectL (Read-LookPick) 'a new computer should start with the themes on'
            # Broken pictures: the look still goes on, and off again.
            $savedPics = $script:LookPictures; $savedImgs = $script:LookImages
            try {
                $script:LookPictures = @{ Meteor = 'not a picture'; MeteorGround = '' }; $script:LookImages = @{}
                Start-Look
                & $expectL ($script:LookOn -and ($null -eq (Get-LookPicture 'Meteor'))) 'without pictures the theme should still go on'
                Set-Look $false
            } finally { $script:LookPictures = $savedPics; $script:LookImages = $savedImgs }
        } catch {
            [void]$lookFails.Add('threw: ' + $_.Exception.Message + ' at line ' + $_.InvocationInfo.ScriptLineNumber)
        } finally {
            $script:Scale = $savedScaleL; $script:BuildPickerShown = $savedPickerL
            try { Set-Look $false } catch { }
            $script:Robot = $savedRobotL; $script:SelectedFile = $savedSelL
            Update-SlotList
            Update-RobotButtons
            Set-Status $savedStatusL $savedKindL
            Set-DetailsVisible $savedDetailsL
            Remove-Item -LiteralPath $lookRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
        if ($lookFails.Count -eq 0) { Write-Host ('  Robot themes: OK (' + $script:LookChecks + ' checks)') } else {
            foreach ($lf in $lookFails) { $failures.Add('robot themes: ' + $lf) }
            Write-Host ('  Robot themes: FAIL (' + ($lookFails -join '; ') + ')')
        }
        # If starting the read throws, the tab must not stay on "Reading recordings...".
        $realFolderFn = ${function:Get-ResultsFolder}
        try {
            ${function:Get-ResultsFolder} = { throw 'no folder' }
            Start-MapLoad
        } finally { ${function:Get-ResultsFolder} = $realFolderFn }
        if ($script:MapLoading -or $script:Map.Loading -or (-not $script:Map.Error)) { $failures.Add('Route Map stayed on Reading recordings after a failed start') }
        # Route Map tab: sample recordings go through the same file reader the app uses.
        # Compare the size the layout asks for. The window itself is cut to the screen by Windows
        # (the CI screen is shorter than the Upload view with Details open), and only while shown.
        $uploadSize = $script:UploadLayoutSize
        $uploadActual = $testForm.ClientSize
        $mapDir = Join-Path ([System.IO.Path]::GetTempPath()) ('scourge-map-shot-' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $mapDir -Force | Out-Null
        try {
            $utf8 = New-Object System.Text.UTF8Encoding($false)
            $sampleMarks = @(
                @{ At = 0; Type = 'toggle'; X = 10.0; Y = -60.0 },
                @{ At = 1; Type = 'drop'; X = 30.0; Y = -52.0 },
                @{ At = 2; Type = 'pin'; X = 42.0; Y = -30.0 },
                @{ At = 3; Type = 'stack'; X = 20.0; Y = -18.0 },
                @{ At = 4; Type = 'push'; X = -8.0; Y = -30.0 })
            $samplePath = @(@(10, -60), @(30, -52), @(42, -30), @(20, -18), @(-8, -30))
            $sampleSteps = @(
                @{ At = 0; Step = -1; Type = 'opening'; Target = @(10, -60, 0); Actual = @(10, -60, 0); Ok = 1 },
                @{ At = 1; Step = 0; Type = 'drive'; Target = @(30, -52, 45); Actual = @(30.3, -52.4, 44); Ok = 1 },
                @{ At = 2; Step = 1; Type = 'grab_stack'; Target = @(42, -30, 30); Actual = @(43.4, -28.6, 34); Ok = 1 },
                @{ At = 3; Step = 2; Type = 'drop'; Target = @(20, -18, 300); Actual = @(22.5, -16.3, 296); Ok = 1 },
                @{ At = 4; Step = 3; Type = 'drive'; Target = @(-8, -30, 240); Actual = @(-8.4, -30.3, 241); Ok = 1 })
            [System.IO.File]::WriteAllText((Join-Path $mapDir 'results-20261029-163000.csv'), ('kind,test,key,value,unit' + "`n" + (New-SampleWire 'teach_open' 'L' $samplePath $sampleMarks @())), $utf8)
            [System.IO.File]::WriteAllText((Join-Path $mapDir 'results-20261030-091500.csv'), ('kind,test,key,value,unit' + "`n" + (New-SampleWire 'push' 'R' @(@(58, -16), @(46, -36), @(24, -46)) @() @())), $utf8)
            [System.IO.File]::WriteAllText((Join-Path $mapDir 'results-20261030-101500.csv'), ('kind,test,key,value,unit' + "`n" + (New-SampleWire 'run' 'L' $samplePath @() $sampleSteps)), $utf8)
            $res = Read-ScourgeResults -Folder $mapDir
            if (($res.Sessions.Count -ne 3) -or ($res.Rejected.Count -ne 0)) { throw ('sample recordings: expected 3 sessions and no rejections, got ' + $res.Sessions.Count + ' and ' + $res.Rejected.Count) }
            Set-MapData $res
            Set-View 'map' -NoLoad
            if ($testForm.ClientSize.Width -ne (Px 880)) { $failures.Add('Route Map width is ' + $testForm.ClientSize.Width + ', expected ' + (Px 880)) }
            if ($script:Ui.MapList.Items.Count -ne 3) { $failures.Add('Route Map session list has ' + $script:Ui.MapList.Items.Count + ' rows, expected 3') }
            if ($script:Ui.MapTable.Items.Count -ne 5) { $failures.Add('Route Map miss table has ' + $script:Ui.MapTable.Items.Count + ' rows, expected 5') }
            if ($env:SCOURGE_SCREENSHOT) {
                $mapShot = Join-Path (Split-Path $env:SCOURGE_SCREENSHOT -Parent) 'uploader-route-map.png'
                $testForm.Show()
                [System.Windows.Forms.Application]::DoEvents()
                $testForm.Refresh()
                $bmp = New-Object System.Drawing.Bitmap $testForm.Width, $testForm.Height
                $testForm.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle 0, 0, $testForm.Width, $testForm.Height))
                $bmp.Save($mapShot, [System.Drawing.Imaging.ImageFormat]::Png)
                $bmp.Dispose()
                Write-Host ('  Route Map screenshot saved: ' + $mapShot)
                $testForm.Hide()
            }
            # Cloud data on the tab. First only the prediction (no recordings anywhere), then the
            # programmer's recordings together with the local ones. The canvas is painted into a
            # bitmap too, so a drawing error fails here even when no window is shown.
            $shotDir = ''
            if ($env:SCOURGE_SCREENSHOT) { $shotDir = Split-Path $env:SCOURGE_SCREENSHOT -Parent }
            $paintCanvas = {
                param([string]$ShotName)
                $cv = New-Object System.Drawing.Bitmap 480, 520
                $cg = [System.Drawing.Graphics]::FromImage($cv)
                try { Show-RouteMapCanvas $cg (New-Object System.Drawing.Size 480, 520) } finally { $cg.Dispose() }
                if ($shotDir -and $ShotName) { $cv.Save((Join-Path $shotDir $ShotName), [System.Drawing.Imaging.ImageFormat]::Png) }
                $cv.Dispose()
            }
            $script:Cloud.Inited = $true
            $script:Cloud.Code = ''
            $script:Cloud.Route = 'AWP'
            $script:Cloud.Side = 'L'
            $simOnly = ConvertFrom-CloudMap $cloudJson
            $simOnly.Recorded = $null
            Set-MapData @{ Status = 'ok'; Sessions = @(); Rejected = @() }
            Set-CloudData $simOnly '2026-10-30T23:05:00Z'
            Update-MapSessions
            $predL = Get-CloudPredicted
            if (($null -eq $predL) -or ($predL.X.Length -ne 3)) { $failures.Add('Route Map cloud: no predicted route for AWP on the left') }
            if ($script:Ui.MapRouteBox.Items.Count -ne 2) { $failures.Add('Route Map cloud: route picker has ' + $script:Ui.MapRouteBox.Items.Count + ' entries, expected 2 (AWP and Taught A)') }
            if ($script:Ui.MapList.Items.Count -ne 0) { $failures.Add('Route Map cloud: with no recordings the session list should be empty') }
            if ($null -ne (Get-CloudClean)) { $failures.Add('Route Map cloud: a clean line appeared with no recording') }
            if ($script:Ui.MapCloudNote.Text -notlike 'The team password is needed*') { $failures.Add('Route Map cloud: no code should ask for it, got: ' + $script:Ui.MapCloudNote.Text) }
            & $paintCanvas 'uploader-route-map-predicted.png'
            Set-CloudSide 'R'
            $predR = Get-CloudPredicted
            if (($null -eq $predR) -or ($predR.Side -ne 'R') -or (-not (& $near $predR.X[0] 61.6)) -or (-not (& $near $predR.Y[0] -8.0)) -or (-not (& $near $predR.H[0] 270.0)) -or (-not (& $near $predR.Y[2] -20.4))) { $failures.Add('Route Map cloud: the Right prediction should start at (61.6, -8) heading 270, the Left one mirrored') }
            & $paintCanvas ''
            Set-CloudSide 'L'
            $predBack = Get-CloudPredicted
            if (($null -eq $predBack) -or (-not (& $near $predBack.X[0] 8.0)) -or (-not (& $near $predBack.Y[0] -61.6))) { $failures.Add('Route Map cloud: the Left prediction changed after viewing the Right') }

            # Which routine a recorded run belongs to: taught first, then length, then label.
            $mkRun = { param($b, $len, $slot) @{ Kind = 'run'; Build = $b; ForSlot = $slot; T = [double[]]@(0.6, (0.6 + $len)) } }
            $runCases = @(@('AWP mirror', 14.5, '', 'AWP'), @('Skills', 44.4, '', 'Skills'), @('AWP mirror', 45.0, '', 'Skills'), @('Skills', 6.0, '', 'Skills'), @('RECF right', 12.0, '', 'RECF'), @('Taught A', 30.0, '', 'A'), @('Solo AWP', 14.0, 'B', 'B'))
            foreach ($rc in $runCases) {
                $gotRt = Get-RunRoutine (& $mkRun $rc[0] $rc[1] $rc[2])
                if ($gotRt -cne $rc[3]) { $failures.Add('Route Map runs: ' + $rc[0] + ' at ' + $rc[1] + ' s should be ' + $rc[3] + ', got ' + $gotRt) }
            }

            # Skills: one fixed start, listed after AWP, never mirrored, and the side buttons stand down.
            $skillsJson = $cloudJson.Replace('{"id":"taught-A-L"', '{"id":"skills","slot":"skills","name":"Skills","side":"R","total_ms":60000,"samples":[{"t":0,"x":-60,"y":-30,"h":90},{"t":30000,"x":-20,"y":-10,"h":0},{"t":60000,"x":-40,"y":20,"h":180}],"events":[]},{"id":"taught-A-L"')
            $skillsOnly = ConvertFrom-CloudMap $skillsJson
            $skillsOnly.Recorded = $null
            Set-CloudData $skillsOnly '2026-10-30T23:06:00Z'
            $skRoutes = @(Get-CloudRoutes)
            if (($skRoutes.Count -ne 3) -or ($skRoutes[1].Key -ne 'skills') -or ($skRoutes[1].Label -ne 'Skills') -or ($skRoutes[2].Key -ne 'A')) { $failures.Add('Route Map cloud: the picker should list AWP, Skills, Taught A') }
            if (($skillsOnly.Sim.Routes | Where-Object { $_.Key -eq 'skills' }).Side -ne 'L') { $failures.Add('Route Map cloud: a skills entry should always parse as the Left frame') }
            Set-CloudSide 'R'
            Set-CloudRoute 'skills'
            $skPred = Get-CloudPredicted
            if (($null -eq $skPred) -or ($skPred.Side -ne 'L') -or (-not (& $near $skPred.X[0] -60.0)) -or (-not (& $near $skPred.Y[0] -30.0)) -or (-not (& $near $skPred.T[2] 60.0))) { $failures.Add('Route Map cloud: Skills must be drawn unmirrored even with Right picked, and run 60 s') }
            if ($script:Ui.MapSideL.Enabled -or $script:Ui.MapSideR.Enabled) { $failures.Add('Route Map cloud: both side buttons should be off for Skills') }
            & $paintCanvas ''
            Set-CloudRoute 'AWP'
            if ((-not $script:Ui.MapSideL.Enabled) -or (-not $script:Ui.MapSideR.Enabled)) { $failures.Add('Route Map cloud: side buttons should come back for AWP') }
            Set-CloudSide 'L'
            Set-CloudData $simOnly '2026-10-30T23:05:00Z'
            # Older data carries no label and no builtin, and a run named OSkills with no OSkills route is still Skills.
            if (@($skillsOnly.Sim.Routes | Where-Object { ($_.Label -ne '') -or $_.Builtin }).Count -ne 0) { $failures.Add('Route Map cloud: older data should read with no label and no built-in route') }
            Set-CloudData $skillsOnly '2026-10-30T23:06:00Z'
            if ((Get-RunRoutine (& $mkRun 'OSkills' 50.0 '')) -cne 'Skills') { $failures.Add('Route Map runs: OSkills with no OSkills route should be Skills') }

            # Every route the prediction has gets its own entry: built-in match field routes after AWP, then every
            # Skills field route in the file's order with its own name, even one this app has never heard of.
            $simRt = { param($id, $more, $sd) '{"id":"' + $id + '",' + $more + ',"side":"' + $sd + '","total_ms":2000,"samples":[{"t":0,"x":-50,"y":-20,"h":90},{"t":2000,"x":-30,"y":-10,"h":0}],"events":[]},' }
            $manyJson = $skillsJson.Replace('{"id":"taught-A-L"', ((& $simRt 'backup-L' '"slot":"backup","name":"BACKUP","label":"BACKUP","builtin":true' 'L') +
                (& $simRt 'backup-R' '"slot":"backup","name":"BACKUP","label":"BACKUP","builtin":true' 'R') +
                (& $simRt 'oskills' '"slot":"oskills","name":"OSkills","field":"skills"' 'L') +
                (& $simRt 'skills55' '"slot":"skills55","name":"Skills 5+5","field":"skills"' 'R') +
                (& $simRt 'zskills' '"slot":"zskills","name":"ZSkills","field":"skills","label":"ZSkills"' 'L') + '{"id":"taught-A-L"'))
            $many = ConvertFrom-CloudMap $manyJson
            $many.Recorded = $null
            Set-CloudData $many '2026-10-30T23:06:00Z'
            $mnList = (@(Get-CloudRoutes) | ForEach-Object { [string]$_.Key + '=' + [string]$_.Label }) -join ' | '
            if ($mnList -cne 'AWP=AWP | backup=BACKUP | skills=Skills | oskills=OSkills | skills55=Skills 5+5 | zskills=ZSkills | A=Taught A') { $failures.Add('Route Map cloud: the picker should list every route in order, got ' + $mnList) }
            if (@($many.Sim.Routes | Where-Object { $_.Field -eq 'skills' -and $_.Side -ne 'L' }).Count -ne 0) { $failures.Add('Route Map cloud: every Skills field route should parse as the Left frame') }
            foreach ($skKey in @('oskills', 'skills55', 'zskills')) {
                Set-CloudSide 'R'
                Set-CloudRoute $skKey
                $mnPred = Get-CloudPredicted
                if (($script:Cloud.Route -cne $skKey) -or ((Get-ViewFieldName) -cne 'skills') -or (-not (Test-CloudFixedRoute)) -or ($null -eq $mnPred) -or ([string]$mnPred.Key -cne $skKey) -or (-not (& $near $mnPred.X[0] -50.0)) -or $script:Ui.MapSideL.Enabled -or $script:Ui.MapSideR.Enabled) { $failures.Add('Route Map cloud: ' + $skKey + ' should show on the Skills field, unmirrored, with no side to pick') }
                & $paintCanvas ''
            }
            if ($script:Ui.MapRouteBox.Items.Count -ne 7) { $failures.Add('Route Map cloud: the route box should have 7 entries, got ' + $script:Ui.MapRouteBox.Items.Count) }
            Set-CloudRoute 'backup'
            $bkPred = Get-CloudPredicted
            if ((Test-CloudFixedRoute) -or ((Get-ViewFieldName) -cne 'override') -or ($null -eq $bkPred) -or ($bkPred.Side -ne 'R') -or (-not (& $near $bkPred.X[0] 20.0)) -or (-not $script:Ui.MapSideL.Enabled)) { $failures.Add('Route Map cloud: BACKUP should be on the match field with both sides, the Right one mirrored') }
            & $paintCanvas ''
            Set-CloudSide 'L'
            # Runs are filed by the label the routes carry, then by name for OSkills and Skills 5+5, then as before.
            $mnRuns = @(@('OSkills', 50.0, 'oskills'), @('Skills 5+5', 58.0, 'skills55'), @('zskills', 40.0, 'zskills'), @('BACKUP', 12.0, 'backup'), @('BACKUP', 45.0, 'Skills'), @('Skills', 44.4, 'Skills'), @('AWP mirror', 14.5, 'AWP'), @('Taught A', 30.0, 'A'))
            foreach ($rc in $mnRuns) {
                $gotRt = Get-RunRoutine (& $mkRun $rc[0] $rc[1] '')
                if ($gotRt -cne $rc[2]) { $failures.Add('Route Map runs: ' + $rc[0] + ' at ' + $rc[1] + ' s should be ' + $rc[2] + ', got ' + $gotRt) }
            }
            # Which runs each pick lists: route key, then run label, length, and whether it shows.
            $mnShown = @(@('zskills', 'zskills', 40.0, $true), @('zskills', 'Skills', 44.4, $false), @('zskills', 'AWP mirror', 14.5, $false),
                @('skills', 'Skills', 44.4, $true), @('skills', 'OSkills', 50.0, $false), @('oskills', 'OSkills', 50.0, $true),
                @('backup', 'BACKUP', 12.0, $true), @('backup', 'AWP mirror', 14.5, $false), @('AWP', 'BACKUP', 12.0, $false), @('AWP', 'AWP mirror', 14.5, $true))
            foreach ($sc in $mnShown) {
                Set-CloudRoute $sc[0]
                if ((Test-MapSessionShown (& $mkRun $sc[1] $sc[2] '')) -ne $sc[3]) { $failures.Add('Route Map runs: under ' + $sc[0] + ' a ' + $sc[1] + ' run should be shown: ' + $sc[3]) }
            }
            Set-CloudRoute 'AWP'

            # Solo AWP is predicted from the Right start only: picking it with Left chosen shows the Right run,
            # mirrored like any Right run, with the Left button off. BACKUP has both sides and follows the pick,
            # and AWP opens on the side that was picked before.
            $soloJson = $manyJson.Replace('{"id":"taught-A-L"', ((& $simRt 'solo-R' '"slot":"solo","name":"Solo AWP","label":"Solo AWP","builtin":true' 'R') + '{"id":"taught-A-L"'))
            $soloData = ConvertFrom-CloudMap $soloJson
            $soloData.Recorded = $null
            Set-CloudData $soloData '2026-10-30T23:06:00Z'
            Set-CloudSide 'L'
            Set-CloudRoute 'solo'
            $soPred = Get-CloudPredicted
            if (($null -eq $soPred) -or ($soPred.Side -ne 'R') -or (-not (& $near $soPred.X[0] 20.0)) -or (-not (& $near $soPred.Y[0] 50.0)) -or ((Get-CloudViewSide) -ne 'R')) { $failures.Add('Route Map cloud: Solo AWP should show its Right run, mirrored, with Left picked') }
            if ($script:Ui.MapSideL.Enabled -or (-not $script:Ui.MapSideR.Enabled) -or ($script:Ui.MapSideR.BackColor -ne $script:Colors.Accent) -or ($script:Ui.MapSideL.BackColor -eq $script:Colors.Accent)) { $failures.Add('Route Map cloud: for Solo AWP the Right button should be on and the Left one off') }
            Update-PlanPanel
            if ($script:Ui.MapSideL.Enabled) { $failures.Add('Route Map cloud: the plan panel should keep the Left button off for Solo AWP') }
            & $paintCanvas ''
            Set-CloudRoute 'backup'
            $bkL = Get-CloudPredicted
            Set-CloudSide 'R'
            $bkR = Get-CloudPredicted
            if (($null -eq $bkL) -or ($bkL.Side -ne 'L') -or ($null -eq $bkR) -or ($bkR.Side -ne 'R') -or (-not $script:Ui.MapSideL.Enabled) -or (-not $script:Ui.MapSideR.Enabled)) { $failures.Add('Route Map cloud: BACKUP should follow the picked side, Left then Right') }
            Set-CloudSide 'L'
            Set-CloudRoute 'solo'
            Set-CloudRoute 'AWP'
            if (($script:Cloud.Side -ne 'L') -or ((Get-CloudViewSide) -ne 'L') -or (-not $script:Ui.MapSideL.Enabled) -or ([string](Get-CloudPredicted).Side -ne 'L')) { $failures.Add('Route Map cloud: AWP should open on Left again after Solo AWP') }

            # Labels the way the export writes them. The label match gives the lower case key, and a long run is never
            # filed under a match field routine whatever its label.
            $lblJson = $skillsJson.Replace('"name":"AWP",', '"name":"AWP","label":"AWP mirror",').Replace('"name":"Skills",', '"name":"Skills","label":"Skills",').Replace('{"id":"taught-A-L"', ((& $simRt 'oskills' '"slot":"oskills","name":"OSkills","field":"skills","label":"OSkills"' 'L') +
                (& $simRt 'recf' '"slot":"recf","name":"RECF: right Goal + roller","field":"pinnacle","label":"RECF right"' 'L') + '{"id":"taught-A-L"'))
            $lblData = ConvertFrom-CloudMap $lblJson
            $lblData.Recorded = $null
            if (@($lblData.Sim.Routes | Where-Object { $_.Label }).Count -ne 5) { $failures.Add('Route Map cloud: the labeled sample should have 5 labeled routes') }
            Set-CloudData $lblData '2026-10-30T23:06:00Z'
            $lblShown = @(@('skills', 'Skills', 44.0, $true), @('oskills', 'Skills', 44.0, $false), @('recf', 'RECF right', 12.0, $true), @('AWP', 'RECF right', 12.0, $false),
                @('skills', 'AWP mirror', 45.0, $true), @('AWP', 'AWP mirror', 45.0, $false), @('AWP', 'AWP mirror', 14.0, $true), @('skills', 'AWP mirror', 14.0, $false))
            foreach ($sc in $lblShown) {
                Set-CloudRoute $sc[0]
                if ((Test-MapSessionShown (& $mkRun $sc[1] $sc[2] '')) -ne $sc[3]) { $failures.Add('Route Map runs (labeled): under ' + $sc[0] + ' a ' + $sc[2] + ' s ' + $sc[1] + ' run should be shown: ' + $sc[3]) }
            }
            Set-CloudRoute 'AWP'
            Set-CloudData $simOnly '2026-10-30T23:05:00Z'

            # The Override layout: every Cup, Pin and stack, against the list the robot repo's field.py gives (name, kind, x, y, tip, angle).
            $fieldPyRows = @'
OBJ_WALL_NEAR_RIGHT_1,cup,20.44,-68.7,,0.0
OBJ_WALL_NEAR_RIGHT_2,stack,23.6,-68.7,,0.0
OBJ_WALL_NEAR_RIGHT_3,cup,26.76,-68.7,,0.0
OBJ_WALL_NEAR_LEFT_1,cup,-26.76,-68.7,,0.0
OBJ_WALL_NEAR_LEFT_2,stack,-23.6,-68.7,,0.0
OBJ_WALL_NEAR_LEFT_3,cup,-20.44,-68.7,,0.0
OBJ_WALL_SIDE_1,cup,68.7,-26.76,,0.0
OBJ_WALL_SIDE_2,stack,68.7,-23.6,,0.0
OBJ_WALL_SIDE_3,cup,68.7,-20.44,,0.0
OBJ_WALL_SIDE_UP_1,cup,68.7,20.44,,0.0
OBJ_WALL_SIDE_UP_2,stack,68.7,23.6,,0.0
OBJ_WALL_SIDE_UP_3,cup,68.7,26.76,,0.0
OBJ_WALL_FAR_RIGHT_1,cup,20.44,68.7,,0.0
OBJ_WALL_FAR_RIGHT_2,stack,23.6,68.7,,0.0
OBJ_WALL_FAR_RIGHT_3,cup,26.76,68.7,,0.0
OBJ_WALL_FAR_LEFT_1,cup,-26.76,68.7,,0.0
OBJ_WALL_FAR_LEFT_2,stack,-23.6,68.7,,0.0
OBJ_WALL_FAR_LEFT_3,cup,-20.44,68.7,,0.0
OBJ_WALL_LEFT_UP_1,cup,-68.7,20.44,,0.0
OBJ_WALL_LEFT_UP_2,stack,-68.7,23.6,,0.0
OBJ_WALL_LEFT_UP_3,cup,-68.7,26.76,,0.0
OBJ_WALL_LEFT_DOWN_1,cup,-68.7,-26.76,,0.0
OBJ_WALL_LEFT_DOWN_2,stack,-68.7,-23.6,,0.0
OBJ_WALL_LEFT_DOWN_3,cup,-68.7,-20.44,,0.0
OBJ_CLUSTER_1_PIN_XP,pin_flat,-42.8,-47.2,red,0.0
OBJ_CLUSTER_1_PIN_YN,pin_flat,-47.2,-51.6,red,270.0
OBJ_CLUSTER_1_PIN_XN,pin_flat,-51.6,-47.2,blue,180.0
OBJ_CLUSTER_1_PIN_YP,pin_flat,-47.2,-42.8,blue,90.0
OBJ_CLUSTER_1,cup,-47.2,-47.2,,0.0
OBJ_CLUSTER_2_PIN_XP,pin_flat,-19.2,-23.6,red,0.0
OBJ_CLUSTER_2_PIN_YN,pin_flat,-23.6,-28.0,red,270.0
OBJ_CLUSTER_2_PIN_XN,pin_flat,-28.0,-23.6,blue,180.0
OBJ_CLUSTER_2_PIN_YP,pin_flat,-23.6,-19.2,blue,90.0
OBJ_CLUSTER_2,cup,-23.6,-23.6,,0.0
OBJ_CLUSTER_3_PIN_XP,pin_flat,28.0,23.6,red,0.0
OBJ_CLUSTER_3_PIN_YN,pin_flat,23.6,19.2,red,270.0
OBJ_CLUSTER_3_PIN_XN,pin_flat,19.2,23.6,blue,180.0
OBJ_CLUSTER_3_PIN_YP,pin_flat,23.6,28.0,blue,90.0
OBJ_CLUSTER_3,cup,23.6,23.6,,0.0
OBJ_CLUSTER_4_PIN_XP,pin_flat,51.6,47.2,red,0.0
OBJ_CLUSTER_4_PIN_YN,pin_flat,47.2,42.8,red,270.0
OBJ_CLUSTER_4_PIN_XN,pin_flat,42.8,47.2,blue,180.0
OBJ_CLUSTER_4_PIN_YP,pin_flat,47.2,51.6,blue,90.0
OBJ_CLUSTER_4,cup,47.2,47.2,,0.0
OBJ_DIAGONAL_SIDE,stack,47.2,-47.2,,0.0
OBJ_DIAGONAL_INNER,stack,23.6,-23.6,,0.0
OBJ_DIAGONAL_FAR_INNER,stack,-23.6,23.6,,0.0
OBJ_DIAGONAL_FAR,stack,-47.2,47.2,,0.0
OBJ_MID_NEAR,stack,0.0,-23.6,red,0.0
OBJ_MID_SIDE,stack,23.6,0.0,red,0.0
OBJ_MID_FAR,stack,0.0,23.6,blue,0.0
OBJ_MID_LEFT,stack,-23.6,0.0,blue,0.0
'@
            $oRows = @($fieldPyRows -split "`r?`n" | Where-Object { $_ })
            $mfo = Get-MapField
            $kindCount = @{}
            foreach ($mo in $mfo.Objects) { $kindCount[[string]$mo.Kind] = 1 + [int]$kindCount[[string]$mo.Kind] }
            if (($mfo.Objects.Count -ne 52) -or ($kindCount['cup'] -ne 20) -or ($kindCount['stack'] -ne 16) -or ($kindCount['pin_flat'] -ne 16)) { $failures.Add('Route Map field: expected 20 cups, 16 stacks and 16 flat pins (52), got ' + $mfo.Objects.Count + ' ' + (($kindCount.Keys | Sort-Object | ForEach-Object { $_ + '=' + $kindCount[$_] }) -join ' ')) }
            $oBad = 0
            for ($oi = 0; $oi -lt $oRows.Count; $oi++) {
                $cols = $oRows[$oi].Split(',')
                $mo = $mfo.Objects[$oi]
                if (($mo.Name -cne $cols[0]) -or ($mo.Kind -cne $cols[1]) -or (-not (& $near $mo.X ([double]::Parse($cols[2], [System.Globalization.CultureInfo]::InvariantCulture)))) -or (-not (& $near $mo.Y ([double]::Parse($cols[3], [System.Globalization.CultureInfo]::InvariantCulture)))) -or ($mo.Tip -cne $cols[4]) -or (($mo.Kind -ceq 'pin_flat') -and (-not (& $near $mo.Angle ([double]::Parse($cols[5], [System.Globalization.CultureInfo]::InvariantCulture)))))) { $oBad++ }
            }
            if (($oRows.Count -ne 52) -or ($oBad -ne 0)) { $failures.Add('Route Map field: ' + $oBad + ' of ' + $oRows.Count + ' objects differ from field.py') }
            $mfr = Get-ViewField 'R'
            $xp = @($mfr.Objects | Where-Object { $_.Name -ceq 'OBJ_CLUSTER_1_PIN_XP' })[0]
            if (($mfr.Objects.Count -ne 52) -or (-not (& $near $xp.X 47.2)) -or (-not (& $near $xp.Y 42.8)) -or (-not (& $near $xp.Angle 270.0)) -or ($xp.Tip -cne 'red')) { $failures.Add('Route Map field: the Right side should reflect objects across y = -x and turn their Pins with them') }
            # The Right side keeps the Loaders and Load Zones where they are; every Goal and object has an identical twin.
            $ldL = $mfo.Loaders; $ldR = $mfr.Loaders; $ldSame = ($ldL.Count -eq $ldR.Count)
            for ($li = 0; $ldSame -and ($li -lt $ldL.Count); $li++) {
                if (($ldL[$li].X -ne $ldR[$li].X) -or ($ldL[$li].Y -ne $ldR[$li].Y) -or (($null -eq $ldL[$li].Zone) -ne ($null -eq $ldR[$li].Zone)) -or (($null -ne $ldL[$li].Zone) -and ((@($ldL[$li].Zone) -join ',') -ne (@($ldR[$li].Zone) -join ',')))) { $ldSame = $false }
            }
            if (-not $ldSame) { $failures.Add('Route Map field: the Right side should keep the Loaders and Load Zones where they are') }
            # Skills is the match field with every Goal empty and no other alliance.
            $sf = Get-SkillsField
            $holdM = @($mfo.Goals | Where-Object { $_[3] }).Count
            $holdS = @($sf.Goals | Where-Object { $_[3] }).Count
            $allyS = @($sf.Goals | Where-Object { $_[0] -eq 'alliance' }).Count
            $oppS = @($sf.Goals | Where-Object { $_[0] -eq 'opponent' }).Count
            $sameGoals = $true
            for ($gi = 0; $gi -lt 9; $gi++) { if (($sf.Goals[$gi][1] -ne $mfo.Goals[$gi][1]) -or ($sf.Goals[$gi][2] -ne $mfo.Goals[$gi][2])) { $sameGoals = $false } }
            if (($sf.Goals.Count -ne 9) -or ($holdM -ne 5) -or ($holdS -ne 0) -or ($allyS -ne 4) -or ($oppS -ne 0) -or (-not $sameGoals)) { $failures.Add('Route Map field: Skills should be the match Goals with the five Pins out and the blue Goals ordinary (hold ' + $holdM + ' to ' + $holdS + ', alliance ' + $allyS + ', opponent ' + $oppS + ')') }
            if ((-not [object]::ReferenceEquals($sf.Objects, $mfo.Objects)) -or (-not [object]::ReferenceEquals($sf.Toggles, $mfo.Toggles)) -or (-not [object]::ReferenceEquals($sf.Loaders, $mfo.Loaders)) -or ($sf.Id -ne 'skills') -or ($mfo.Id -ne 'override')) { $failures.Add('Route Map field: Skills should share the match field''s objects, toggles and loaders') }
            if ((Get-ViewField 'R' 'skills').Id -ne 'skills') { $failures.Add('Route Map field: Skills is never mirrored') }
            # Which field a prediction selects: a skills route by its tag, by its slot, or by both; AWP the match field.
            $skTagOnly = ConvertFrom-CloudMap ($skillsJson.Replace('{"id":"skills","slot":"skills"', '{"id":"s1","field":"skills"'))
            $skTagSlot = ConvertFrom-CloudMap ($skillsJson.Replace('"slot":"skills"', '"slot":"skills","field":"skills"'))
            foreach ($skCase in @(@('tag only', $skTagOnly), @('slot only (older data)', $skillsOnly), @('tag and slot', $skTagSlot))) {
                $skData = $skCase[1]
                $skData.Recorded = $null
                $skR = @($skData.Sim.Routes | Where-Object { $_.Key -eq 'skills' })
                if (($skR.Count -ne 1) -or ($skR[0].Field -ne 'skills') -or ($skR[0].Side -ne 'L')) { $failures.Add('Route Map field: a Skills route (' + $skCase[0] + ') should parse onto the skills field, Left frame') }
                Set-CloudData $skData '2026-10-30T23:06:00Z'
                Set-CloudSide 'R'
                Set-CloudRoute 'skills'
                if (((Get-ViewFieldName) -ne 'skills') -or ((Get-ViewField (Get-CloudViewSide) (Get-ViewFieldName)).Id -ne 'skills')) { $failures.Add('Route Map field: the Skills route (' + $skCase[0] + ') should show the Skills field') }
                Set-CloudRoute 'AWP'
                if ((Get-ViewFieldName) -ne 'override') { $failures.Add('Route Map field: AWP should show the match field after Skills (' + $skCase[0] + ')') }
                Set-CloudSide 'L'
            }
            if (($skTagOnly.Sim.Routes | Where-Object { $_.Field -eq 'pinnacle' }).Count -ne 0) { $failures.Add('Route Map field: a Skills route is not a Pinnacle route') }
            # A plan drawn from the Skills pick is sent on the Override field but the Skills field stays on screen.
            Set-CloudData $skTagOnly '2026-10-30T23:06:00Z'
            Set-CloudRoute 'skills'
            Enter-PlanMode
            $pcs = $script:Ui.MapCanvas.ClientSize
            $pcb = New-Object System.Drawing.Bitmap $pcs.Width, $pcs.Height
            $pcg = [System.Drawing.Graphics]::FromImage($pcb)
            try { Show-RouteMapCanvas $pcg $pcs } finally { $pcg.Dispose(); $pcb.Dispose() }
            $pv = $script:PlanView
            Start-PlanStroke ($pv.Ox - 30.0 * $pv.Sc) ($pv.Oy + 30.0 * $pv.Sc)
            Add-PlanStrokePoint ($pv.Ox - 10.0 * $pv.Sc) ($pv.Oy + 10.0 * $pv.Sc)
            Complete-PlanStroke ($pv.Ox + 10.0 * $pv.Sc) ($pv.Oy - 10.0 * $pv.Sc)
            $planBodySk = Get-PlanBodyNow
            if ((@($script:Plan.Lines).Count -ne 1) -or ((Get-ViewFieldName) -ne 'skills') -or ($planBodySk['field'] -ne $null -and $planBodySk['field'] -ne 'override') -or ($script:Plan.Field -ne 'override')) { $failures.Add('Route Map field: a plan drawn from the Skills pick should stay on the Skills field and be sent on Override, got view ' + (Get-ViewFieldName) + ', field ' + $script:Plan.Field + ', lines ' + @($script:Plan.Lines).Count) }
            Exit-PlanMode
            Clear-PlanLines
            Set-CloudRoute 'AWP'
            # Pictures: the whole field for Skills and for AWP (the RECF one is saved below).
            $wasWhole0 = $script:Map.Whole
            $script:Map.Whole = $true
            Set-CloudData $skTagOnly '2026-10-30T23:06:00Z'
            Set-CloudRoute 'skills'
            & $paintCanvas 'uploader-route-map-skills.png'
            Set-CloudRoute 'AWP'
            & $paintCanvas 'uploader-route-map-awp.png'
            Set-CloudSide 'R'
            & $paintCanvas 'uploader-route-map-awp-right.png'
            Set-CloudSide 'L'
            $script:Map.Whole = $wasWhole0
            if ($script:MapPaintError) { $failures.Add('Route Map drawing failed on the Skills or match field: ' + $script:Ui.Log.Text) }
            Set-CloudData $simOnly '2026-10-30T23:05:00Z'

            # RECF: a fixed-start route on the Pinnacle field, listed after Skills, never mirrored, and a plan drawn on it says so.
            $recfJson = $skillsJson.Replace('{"id":"taught-A-L"', '{"id":"recf","slot":"recf","name":"RECF: right Goal + roller","side":"R","field":"pinnacle","total_ms":30000,"samples":[{"t":0,"x":40,"y":-62,"h":0},{"t":15000,"x":23,"y":-35,"h":0},{"t":30000,"x":10,"y":-55,"h":90}],"events":[]},{"id":"taught-A-L"')
            $recfOnly = ConvertFrom-CloudMap $recfJson
            $recfOnly.Recorded = $null
            Set-CloudData $recfOnly '2026-10-30T23:07:00Z'
            $rcRoutes = @(Get-CloudRoutes)
            if (($rcRoutes.Count -ne 4) -or ($rcRoutes[1].Key -ne 'skills') -or ($rcRoutes[2].Key -ne 'recf') -or ($rcRoutes[2].Label -ne 'RECF: right Goal + roller') -or ($rcRoutes[3].Key -ne 'A')) { $failures.Add('Route Map cloud: the picker should list AWP, Skills, RECF, Taught A') }
            $rcParsed = $recfOnly.Sim.Routes | Where-Object { $_.Key -eq 'recf' }
            if (($rcParsed.Field -ne 'pinnacle') -or ($rcParsed.Side -ne 'R') -or (@($recfOnly.Sim.Routes | Where-Object { $_.Field -eq 'pinnacle' }).Count -ne 1)) { $failures.Add('Route Map cloud: only the RECF entry should be on the Pinnacle field, with its own side kept') }
            foreach ($rcSide in @('L', 'R')) {
                Set-CloudSide $rcSide
                Set-CloudRoute 'recf'
                $rcPred = Get-CloudPredicted
                if (($null -eq $rcPred) -or (-not (& $near $rcPred.X[0] 40.0)) -or (-not (& $near $rcPred.Y[0] -62.0)) -or (-not (& $near $rcPred.T[2] 30.0))) { $failures.Add('Route Map cloud: RECF must be drawn unmirrored with ' + $rcSide + ' picked') }
            }
            if (((Get-ViewFieldName) -ne 'pinnacle') -or ((Get-CloudViewSide) -ne 'L') -or $script:Ui.MapSideL.Enabled -or $script:Ui.MapSideR.Enabled) { $failures.Add('Route Map cloud: RECF should show the Pinnacle field with both side buttons off') }
            $pf = Get-PinnacleField
            if (($pf.Goals.Count -ne 7) -or ($pf.Rollers.Count -ne 4) -or ($pf.Loaders.Count -ne 4) -or ($pf.Cups.Count -ne 4) -or ($pf.Pins.Count -ne 8) -or ($pf.Clusters.Count -ne 12) -or ($pf.Tape.Count -ne 4)) { $failures.Add('Route Map cloud: the Pinnacle field has the wrong element counts') }
            $pfDiag = @($pf.Pins | Where-Object { [math]::Abs([double]$_[0]) -lt 30 })
            $pfSE = @($pfDiag | Where-Object { ($_[0] -gt 0) -and ($_[1] -lt 0) })
            $pfNW = @($pfDiag | Where-Object { ($_[0] -lt 0) -and ($_[1] -gt 0) })
            if (($pfDiag.Count -ne 4) -or ($pfSE.Count -ne 1) -or ($pfNW.Count -ne 1) -or (-not (& $near $pfSE[0][2] -45.0)) -or (-not (& $near $pfNW[0][2] 135.0))) { $failures.Add('Route Map cloud: the diagonal Pins should point at the corners') }
            $wasWhole = $script:Map.Whole
            $script:Map.Whole = $true
            & $paintCanvas 'uploader-route-map-pinnacle.png'
            $script:Map.Whole = $wasWhole
            if ($script:MapPaintError) { $failures.Add('Route Map drawing failed on the Pinnacle field: ' + $script:Ui.Log.Text) }
            $savedNameText = $script:Ui.PlanNameBox.Text
            try {
                Enter-PlanMode
                $script:Ui.PlanNameBox.Text = 'RECF test'
                $pcs = $script:Ui.MapCanvas.ClientSize
                $pcb = New-Object System.Drawing.Bitmap $pcs.Width, $pcs.Height
                $pcg = [System.Drawing.Graphics]::FromImage($pcb)
                try { Show-RouteMapCanvas $pcg $pcs } finally { $pcg.Dispose(); $pcb.Dispose() }
                $pv = $script:PlanView
                $pp = @(@(40.0, -62.0), @(31.0, -48.0), @(23.0, -35.0))
                Start-PlanStroke ($pv.Ox + $pp[0][0] * $pv.Sc) ($pv.Oy - $pp[0][1] * $pv.Sc)
                for ($j = 1; $j -lt $pp.Count; $j++) { Add-PlanStrokePoint ($pv.Ox + $pp[$j][0] * $pv.Sc) ($pv.Oy - $pp[$j][1] * $pv.Sc) }
                Complete-PlanStroke ($pv.Ox + $pp[2][0] * $pv.Sc) ($pv.Oy - $pp[2][1] * $pv.Sc)
                if (@($script:Plan.Lines).Count -ne 1) { $failures.Add('Route Map plan: the line drawn on the Pinnacle field was not kept') }
                if ($script:Plan.Field -ne 'pinnacle') { $failures.Add('Route Map plan: a plan started on RECF should be on the Pinnacle field, got "' + $script:Plan.Field + '"') }
                $pinBody = Get-PlanBodyNow
                if (($pinBody['field'] -ne 'pinnacle') -or ($pinBody['side'] -ne 'L') -or ($null -ne (Test-PlanBody $pinBody)) -or ((ConvertTo-PlanJson $pinBody) -notmatch '"field":"pinnacle"\}$')) { $failures.Add('Route Map plan: a Pinnacle plan body should carry field pinnacle, side L, and pass the checks: ' + (ConvertTo-PlanJson $pinBody)) }
                # The field holds while the plan has lines, whatever route is picked.
                Set-CloudRoute 'AWP'
                if ((Get-ViewFieldName) -ne 'pinnacle') { $failures.Add('Route Map plan: the field should hold on Pinnacle while the plan has lines') }
                Undo-PlanStep
                if ($script:Plan.Field -ne '') { $failures.Add('Route Map plan: undoing the only line should free the field') }
                if ((Get-ViewFieldName) -ne 'override') { $failures.Add('Route Map plan: with no lines the field should follow the AWP route back to Override') }
            } finally {
                $script:Plan.Undo.Clear()
                Exit-PlanMode
                $script:Ui.PlanNameBox.Text = $savedNameText
            }
            Set-CloudRoute 'AWP'
            Set-CloudSide 'L'
            Set-CloudData $simOnly '2026-10-30T23:05:00Z'

            $script:Cloud.Code = 'sample'
            $script:Cloud.Offline = $true
            $full = ConvertFrom-CloudMap $cloudJson
            Set-MapData $res
            Set-CloudData $full '2026-10-30T23:05:00Z'
            Update-MapSessions
            if ($script:Map.Sessions.Count -ne 5) { $failures.Add('Route Map cloud: expected 3 local and 2 cloud sessions, got ' + $script:Map.Sessions.Count) }
            # AWP is picked here: the Taught A recording lists under route A, not under AWP.
            if ($script:Ui.MapList.Items.Count -ne 4) { $failures.Add('Route Map cloud: session list has ' + $script:Ui.MapList.Items.Count + ' rows under AWP, expected 4') }
            Set-CloudRoute 'A'
            if ($script:Ui.MapList.Items.Count -ne 5) { $failures.Add('Route Map cloud: session list has ' + $script:Ui.MapList.Items.Count + ' rows under Taught A, expected 5') }
            Set-CloudRoute 'AWP'
            Set-CloudRoute 'A'
            $pickedIdx = $script:Map.Selected
            if (($pickedIdx -lt 0) -or ($script:Map.Sessions[$pickedIdx].Source -ne 'cloud') -or ($script:Map.Sessions[$pickedIdx].ForSlot -ne 'A') -or ($script:Map.Sessions[$pickedIdx].Kind -ne 'teach_open')) { $failures.Add('Route Map cloud: picking Taught A should select its raw recording') }
            $cleanA = Get-CloudClean
            if (($null -eq $cleanA) -or ($cleanA.X.Length -ne 3)) { $failures.Add('Route Map cloud: Taught A should have a clean line of 3 points (start and 2 steps)') }
            if ($script:Ui.MapCloudNote.Text -notlike 'Offline, showing data from *') { $failures.Add('Route Map cloud: offline note missing, got: ' + $script:Ui.MapCloudNote.Text) }
            & $paintCanvas ''
            if ($env:SCOURGE_SCREENSHOT) {
                $cloudShot = Join-Path $shotDir 'uploader-route-map-cloud.png'
                $testForm.Show()
                [System.Windows.Forms.Application]::DoEvents()
                $testForm.Refresh()
                $bmp = New-Object System.Drawing.Bitmap $testForm.Width, $testForm.Height
                $testForm.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle 0, 0, $testForm.Width, $testForm.Height))
                $bmp.Save($cloudShot, [System.Drawing.Imaging.ImageFormat]::Png)
                $bmp.Dispose()
                Write-Host ('  Route Map cloud screenshot saved: ' + $cloudShot)
                $testForm.Hide()
            }
            Set-CloudSide 'R'
            & $paintCanvas ''
            Set-CloudSide 'L'
            Set-CloudRoute 'AWP'
            if ($script:Map.Selected -ne -1) { $failures.Add('Route Map cloud: switching to AWP should let go of the Taught A recording') }
            & $paintCanvas ''
            if ($script:MapPaintError) { $failures.Add('Route Map drawing failed: ' + $script:Ui.Log.Text) }

            # Plan mode: two lines drawn through the same mouse handlers a person uses, an action
            # added with a click on a line, then the send results. The code file is a temporary one,
            # so the refused-code case cannot touch this computer's saved code.
            $savedSettingsP = $script:SettingsPath
            $script:SettingsPath = Join-Path ([System.IO.Path]::GetTempPath()) ('scourge-settings-' + [Guid]::NewGuid().ToString('N') + '\settings.json')
            $planUi = New-Object System.Collections.Generic.List[string]
            try {
                $ui = $script:Ui
                Enter-PlanMode
                if (-not $script:Plan.On) { $planUi.Add('Draw a plan did not open plan mode') }
                if ($ui.PlanSend.Bottom -gt $testForm.ClientSize.Height) { $planUi.Add('Send plan is below the window: bottom ' + $ui.PlanSend.Bottom + ', window ' + $testForm.ClientSize.Height) }
                if (($ui.PlanNoteBox.Bottom -gt $ui.PlanCount.Top) -or ($ui.PlanCount.Bottom -gt $ui.PlanUndo.Top)) { $planUi.Add('plan column controls overlap') }
                # Paint at the canvas's own size, so the mouse maps onto the field the way it does on screen.
                $cs = $ui.MapCanvas.ClientSize
                $cvb = New-Object System.Drawing.Bitmap $cs.Width, $cs.Height
                $cvg = [System.Drawing.Graphics]::FromImage($cvb)
                try { Show-RouteMapCanvas $cvg $cs } finally { $cvg.Dispose(); $cvb.Dispose() }
                $v = $script:PlanView
                $toPx = { param([double]$x, [double]$y) @(($v.Ox + $x * $v.Sc), ($v.Oy - $y * $v.Sc)) }
                $dragThrough = {
                    param($Pts)
                    $a = & $toPx $Pts[0][0] $Pts[0][1]
                    Start-PlanStroke $a[0] $a[1]
                    for ($j = 1; $j -lt $Pts.Count; $j++) {
                        for ($s = 1; $s -le 12; $s++) {
                            $fx = $Pts[$j - 1][0] + ($Pts[$j][0] - $Pts[$j - 1][0]) * $s / 12.0
                            $fy = $Pts[$j - 1][1] + ($Pts[$j][1] - $Pts[$j - 1][1]) * $s / 12.0
                            $b = & $toPx $fx $fy
                            Add-PlanStrokePoint $b[0] $b[1]
                        }
                    }
                    $z = & $toPx $Pts[$Pts.Count - 1][0] $Pts[$Pts.Count - 1][1]
                    Complete-PlanStroke $z[0] $z[1]
                }
                & $dragThrough @(@(8, -60), @(30, -52), @(44, -30))
                & $dragThrough @(@(44, -30), @(20, -18), @(-8, -30))
                if (@($script:Plan.Lines).Count -ne 2) { $planUi.Add('two drags should draw 2 lines, got ' + @($script:Plan.Lines).Count) }
                if ($script:Plan.Side -ne 'L') { $planUi.Add('the plan should take the Left side it was drawn on') }
                # A drag whose button comes up somewhere else is thrown away, never drawn: once through a
                # mouse move with no button held, once through the mouse being taken away.
                $onMove = [System.Windows.Forms.Control].GetMethod('OnMouseMove', [System.Reflection.BindingFlags]'Instance,NonPublic')
                foreach ($way in @('move', 'capture')) {
                    $a = & $toPx -40 -40
                    Start-PlanStroke $a[0] $a[1]
                    $b = & $toPx -20 -40
                    Add-PlanStrokePoint $b[0] $b[1]
                    if ($way -eq 'move') {
                        $c2 = & $toPx -10 -40
                        $mea = [System.Windows.Forms.MouseEventArgs]::new([System.Windows.Forms.MouseButtons]::None, 0, [int]$c2[0], [int]$c2[1], 0)
                        $moveArgs = New-Object 'object[]' 1
                        $moveArgs[0] = $mea
                        [void]$onMove.Invoke($ui.MapCanvas, $moveArgs)
                    } else {
                        $script:Plan.StrokeLost = $true
                        Update-Jobs
                    }
                    if (($null -ne $script:Plan.Stroke) -or (@($script:Plan.Lines).Count -ne 2)) { $planUi.Add('a drag that lost its button (' + $way + ') should be thrown away') }
                }
                if (@($script:Plan.Lines).Count -ge 1) {
                    $l1 = @($script:Plan.Lines)[0]
                    if (($l1.X.Length -ne 3) -or ([math]::Abs($l1.X[0] - 8) -gt 0.6) -or ([math]::Abs($l1.Y[2] + 30) -gt 0.6)) { $planUi.Add('line 1 should keep its 3 corners near (8, -60) and (44, -30), got ' + $l1.X.Length + ' points') }
                }
                # A click partway along line 1 picks that spot; a click in open field says what to do.
                $tap = & $toPx 19 -56
                Start-PlanStroke $tap[0] $tap[1]
                Complete-PlanStroke $tap[0] $tap[1]
                if (($null -eq $script:Plan.PickHit) -or ($script:Plan.PickHit.Line -ne 1)) { $planUi.Add('a click on line 1 did not pick a spot on it') }
                Add-PlanAction 'score'
                if ((@($script:Plan.Actions).Count -ne 1) -or ($ui.PlanActList.Items.Count -ne 1) -or ($script:Plan.Hot -ne 0)) { $planUi.Add('the action was not added and picked in the list') }
                $ui.PlanDetailBox.Text = 'second Pin'
                if (@($script:Plan.Actions).Count -eq 1 -and ([string]@($script:Plan.Actions)[0].Detail -ne 'second Pin')) { $planUi.Add('the detail box did not change the action') }
                $endTap = & $toPx -7 -29.5
                Start-PlanStroke $endTap[0] $endTap[1]
                Complete-PlanStroke $endTap[0] $endTap[1]
                Add-PlanAction 'grab_stack'
                $far = & $toPx -50 50
                Start-PlanStroke $far[0] $far[1]
                Complete-PlanStroke $far[0] $far[1]
                if ($ui.PlanMsg.Text -ne 'Click on a line to add what the robot does there.') { $planUi.Add('a click on open field should say to click a line, got: ' + $ui.PlanMsg.Text) }
                $acts = @($script:Plan.Actions)
                if (($acts.Count -ne 2) -or ($acts[1].Type -ne 'grab_stack') -or ($acts[1].Line -ne 2) -or (-not $script:Plan.Undo.Count)) { $planUi.Add('the second action should sit at the end of line 2, in route order') }
                Set-CloudSide 'R'
                if ($script:Cloud.Side -ne 'L') { $planUi.Add('the side should hold while the plan has lines') }
                if ($ui.PlanSend.Enabled) { $planUi.Add('Send plan should wait for a name') }
                $ui.PlanNameBox.Text = 'Left 2 goal'
                $ui.PlanNoteBox.Text = 'Score the alliance Goal, then grab the stack.'
                if (-not $ui.PlanSend.Enabled) { $planUi.Add('Send plan should be on once the plan has a name') }
                $nowBody = Get-PlanBodyNow
                $bad = Test-PlanBody $nowBody
                if ($bad) { $planUi.Add('the drawn plan was refused: ' + $bad) }
                if ([string]$nowBody['build'] -ne 'build-70-abc1234') { $planUi.Add('the plan should name the build of the prediction on the field') }
                $nowJson = ConvertTo-PlanJson $nowBody
                $nowBack = (New-Object System.Web.Script.Serialization.JavaScriptSerializer).DeserializeObject($nowJson)
                $backActs = @($nowBack['actions'])
                if (($nowBack['name'] -ne 'Left 2 goal') -or ($nowBack['side'] -ne 'L') -or (@($nowBack['lines']).Count -ne 2) -or ($backActs.Count -ne 2) -or ($backActs[0]['type'] -ne 'score') -or ($backActs[0]['line'] -ne 1) -or ($backActs[0]['detail'] -ne 'second Pin') -or ($backActs[1]['type'] -ne 'grab_stack') -or ($backActs[1]['line'] -ne 2)) { $planUi.Add('the drawn plan body is not the expected shape: ' + $nowJson) }
                & $paintCanvas 'uploader-route-map-plan-field.png'
                if ($env:SCOURGE_SCREENSHOT) {
                    $planShot = Join-Path $shotDir 'uploader-route-map-plan.png'
                    $testForm.Show()
                    [System.Windows.Forms.Application]::DoEvents()
                    $testForm.Refresh()
                    $bmp = New-Object System.Drawing.Bitmap $testForm.Width, $testForm.Height
                    $testForm.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle 0, 0, $testForm.Width, $testForm.Height))
                    $bmp.Save($planShot, [System.Drawing.Imaging.ImageFormat]::Png)
                    $bmp.Dispose()
                    Write-Host ('  Route Map plan screenshot saved: ' + $planShot)
                    $testForm.Hide()
                }
                # Undo takes back the last action, then the line before it. Undo again is a no-op past the start.
                Undo-PlanStep
                if (@($script:Plan.Actions).Count -ne 1) { $planUi.Add('Undo should take back the last action') }
                # No code: nothing goes out and the drawing stays. Then the relay's answers.
                $script:Cloud.Code = ''
                Send-PlanFromMap
                if ($script:Plan.Sending -or ($ui.PlanMsg.Text -ne "The plan didn't send (the team password is needed first). Your drawing is still here.") -or (@($script:Plan.Lines).Count -ne 2)) { $planUi.Add('with no code the plan should stay and say why, got: ' + $ui.PlanMsg.Text) }
                # Short screens, with an action and a two-line message all showing: the
                # column gives up room instead of overlapping. Shown, so Visible means what it says.
                $testForm.Show()
                [System.Windows.Forms.Application]::DoEvents()
                foreach ($short in @(560, 500, 440)) {
                    $script:MapMaxHeight = Px $short
                    Update-MapLayout
                    [System.Windows.Forms.Application]::DoEvents()
                    $col = @(@($ui.PlanControls) + @($ui.MapRouteBox) | Where-Object { $_.Visible })
                    for ($i = 0; $i -lt $col.Count; $i++) {
                        if ($col[$i].Bottom -gt $testForm.ClientSize.Height) { $planUi.Add('at ' + $short + ' px ' + $col[$i].Text + ' is below the window') }
                        for ($j = $i + 1; $j -lt $col.Count; $j++) {
                            if ($col[$i].Bounds.IntersectsWith($col[$j].Bounds)) { $planUi.Add('at ' + $short + ' px two plan controls overlap: ' + $col[$i].GetType().Name + ' "' + $col[$i].Text + '" and ' + $col[$j].GetType().Name + ' "' + $col[$j].Text + '"') }
                        }
                    }
                    Write-Host ('  Plan column at ' + $short + ' px tall: room-saving step ' + $script:PlanLayoutLevel)
                    if (($short -eq 500) -and $env:SCOURGE_SCREENSHOT) {
                        $testForm.Refresh()
                        $bmp = New-Object System.Drawing.Bitmap $testForm.Width, $testForm.Height
                        $testForm.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle 0, 0, $testForm.Width, $testForm.Height))
                        $shortShot = Join-Path $shotDir 'uploader-route-map-plan-short.png'
                        $bmp.Save($shortShot, [System.Drawing.Imaging.ImageFormat]::Png)
                        $bmp.Dispose()
                        Write-Host ('  Route Map plan short-screen screenshot saved: ' + $shortShot)
                    }
                }
                $script:MapMaxHeight = 0
                Update-MapLayout
                $testForm.Hide()
                $script:Cloud.Code = 'sample'
                Save-TeamCode 'sample'
                # A late 401 from a send made with an older code leaves a newer code alone.
                $script:Plan.SentCode = 'older'
                Complete-PlanSend @{ Status = 'unauthorized' }
                if (($script:Cloud.Code -ne 'sample') -or ((Read-TeamCode) -ne 'sample')) { $planUi.Add('a late 401 for an older code cleared the code entered since') }
                # A background job that failed outright reports Error, not Detail.
                $jobFail = Get-PlanSendMessage @{ Status = 'error'; Error = "The pipeline was stopped.`r`n" }
                if ($jobFail.Text -ne "The plan didn't send (The pipeline was stopped.). Your drawing is still here.") { $planUi.Add('a failed job should say why, got: ' + $jobFail.Text) }
                $script:Plan.SentCode = 'sample'
                # The real Resolve-RelayUnauthorized asks the relay and opens the password window; here it only forgets the code, as it does for a wrong one.
                $savedResolveFn = ${function:Resolve-RelayUnauthorized}
                ${function:Resolve-RelayUnauthorized} = { try { Clear-TeamCode } catch { }; $script:Cloud.Code = ''; return $false }
                try { Complete-PlanSend @{ Status = 'unauthorized' } } finally { ${function:Resolve-RelayUnauthorized} = $savedResolveFn }
                if ($script:Cloud.Code -or (-not $script:Cloud.Unauthorized) -or ((Read-TeamCode) -ne '') -or (@($script:Plan.Lines).Count -ne 2)) { $planUi.Add('a refused code should be forgotten and the drawing kept') }
                if ($ui.PlanMsg.Text -ne 'The team password was not accepted. Enter it when asked, then send again.') { $planUi.Add('wrong-code text was: ' + $ui.PlanMsg.Text) }
                $script:Cloud.Code = 'sample'; $script:Cloud.Unauthorized = $false
                Complete-PlanSend @{ Status = 'sent'; Issue = 42 }
                if ((@($script:Plan.Lines).Count -ne 0) -or (@($script:Plan.Actions).Count -ne 0) -or $ui.PlanNameBox.Text -or $ui.PlanNoteBox.Text) { $planUi.Add('a good send should clear the drawing, name, and note') }
                if (($ui.PlanMsg.Text -ne 'Sent as a proposed plan (issue #42). No robot code changed.') -or ($ui.PlanMsg.ForeColor -ne $script:Colors.Good)) { $planUi.Add('sent text was: ' + $ui.PlanMsg.Text) }
                Exit-PlanMode
                if ($script:Plan.On) { $planUi.Add('Done did not leave plan mode') }
                Set-CloudSide 'R'
                if ($script:Cloud.Side -ne 'R') { $planUi.Add('the side should be free again after Done') }
                Set-CloudSide 'L'
                & $paintCanvas ''
                if ($script:MapPaintError) { $planUi.Add('drawing failed: ' + $script:Ui.Log.Text) }
            } catch {
                $planUi.Add('threw: ' + $_.Exception.Message + ' at line ' + $_.InvocationInfo.ScriptLineNumber)
            } finally {
                Remove-Item -LiteralPath (Split-Path $script:SettingsPath -Parent) -Recurse -Force -ErrorAction SilentlyContinue
                $script:SettingsPath = $savedSettingsP
            }
            if ($planUi.Count -eq 0) { Write-Host '  Route Map plan mode: OK' } else {
                foreach ($pu in $planUi) { $failures.Add('Route Map plan mode: ' + $pu) }
                Write-Host ('  Route Map plan mode: FAIL (' + ($planUi -join '; ') + ')')
            }
            Set-View 'upload'
            Write-Host ('  Upload view size: layout ' + $uploadSize + ' before and ' + $script:UploadLayoutSize + ' after, window ' + $uploadActual + ' before and ' + $testForm.ClientSize + ' after')
            if ($script:UploadLayoutSize -ne $uploadSize) { $failures.Add('Upload view size changed after visiting Route Map: ' + $uploadSize + ' became ' + $script:UploadLayoutSize) }
            Write-Host '  Route Map tab: OK'
        } finally {
            Remove-Item -Path $mapDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        # A whole route recording stops the recording by itself; two cables are refused before anything starts.
        $savedRec = $script:Recording; $savedPath = $script:ResultsPath; $savedStop = $script:Sync.RecordStop; $savedRecState = $script:Sync.Rec
        try {
            $autoRec = New-RecordState
            Add-RecordLine $autoRec 'SCOURGE,BEGIN,autopath,1;run;L;1;b,'
            Add-RecordLine $autoRec 'SCOURGE,AP,0,0;0;0;0;0;0;0;0;0,'
            $script:Recording = $true; $script:ResultsPath = 'selftest.csv'; $script:Sync.RecordStop = $false; $script:Sync.Rec = $autoRec
            Update-RecordingStatus
            if ($script:Sync.RecordStop) { $failures.Add('recording stopped before the recording was whole') }
            Add-RecordLine $autoRec 'SCOURGE,END,autopath,1,'
            Update-RecordingStatus
            if (-not $script:Sync.RecordStop) { $failures.Add('a whole route recording did not stop the recording') }
            if ($script:Ui.ResultsStatus.Text -ne 'Got the full recording. Click Send Results.') { $failures.Add('whole recording text was: ' + $script:Ui.ResultsStatus.Text) }
        } finally {
            $script:Recording = $savedRec; $script:ResultsPath = $savedPath; $script:Sync.RecordStop = $savedStop; $script:Sync.Rec = $savedRecState
        }
        $savedProsExe = $script:ProsExe; $savedConn = $script:ConnState
        try {
            $script:ProsExe = 'selftest-pros.exe'; $script:ConnState = 'both'
            Start-Recording
            if ($script:Recording) { $failures.Add('recording started with a brain and a controller both plugged in') }
            if ($script:Ui.Status.Text -ne 'Unplug one cable: use the controller or the brain, not both.') { $failures.Add('two-cable text was: ' + $script:Ui.Status.Text) }
        } finally {
            $script:ProsExe = $savedProsExe; $script:ConnState = $savedConn; $script:Recording = $false
        }
        Set-DetailsVisible $false
        $testForm.Dispose()
        Write-Host '  Window build: OK'
    } catch {
        $failures.Add('window build failed: ' + $_.Exception.Message + ' (line ' + $_.InvocationInfo.ScriptLineNumber + ')')
        Write-Host ('  Window build: FAIL (' + $_.Exception.Message + ')')
    }

    # 2. PROS runs and reports its version.
    $exe = Find-ProsExe
    if (-not $exe) {
        $failures.Add('pros.exe not found under ' + $script:ProsDir)
        Write-Host '  pros --version: FAIL (pros.exe not found)'
    } else {
        $v = Invoke-Pros -ProsExe $exe -Arguments '--version' -WorkDir $InstallDir -TimeoutSec 120
        if (($v.ExitCode -eq 0) -and ($v.Output -match 'version')) {
            Write-Host ('  pros --version: OK (' + ($v.Output -split "`n" | Where-Object { $_ -match 'version' } | Select-Object -First 1) + ')')
        } else {
            $failures.Add('pros --version failed (exit ' + $v.ExitCode + '): ' + $v.StartError + ' ' + $v.Output)
            Write-Host ('  pros --version: FAIL (exit ' + $v.ExitCode + ')')
        }

        # 3. USB scan (information only, CI has no robot).
        $ls = Invoke-Pros -ProsExe $exe -Arguments 'lsusb --target v5 --no-analytics --no-sentry' -WorkDir $InstallDir -TimeoutSec 120
        Write-Host ('  pros lsusb: exit ' + $ls.ExitCode + ', brain state = ' + (Get-BrainState $ls.Output))

        # 3b. CI only: download the latest release the same way a first launch does (needs SCOURGE_SELFTEST_CODE, the team password).
        if ($env:SCOURGE_SELFTEST_DOWNLOAD -eq '1') {
            # Log in with the team password (the CI secret) and use the session token it gives back, like the app does.
            $ciLogin = Invoke-TeamLogin -RelayBase $script:RelayBase -Password ([string]$env:SCOURGE_SELFTEST_CODE)
            if ($ciLogin.Status -ne 'ok') { $failures.Add('download: login failed (' + $ciLogin.Status + ': ' + $ciLogin.Error + ')') }
            $dl = Save-LatestRelease -RelayBase $script:RelayBase -Code ([string]$ciLogin.Session) -InstallDir $InstallDir -AssetNames $script:AssetNames -SelectedTag $script:SelectedTag -FullBuildsCache (Join-Path $InstallDir 'full-builds.json') -FullCount $script:FullBuildsToShow
            if (@('downloaded', 'current') -contains [string]$dl.Status) {
                # The window does this when a download finishes: the newest build becomes the picked one.
                Set-SelectedBuild (Get-NewestTag @(Get-StoredBuilds $InstallDir | ForEach-Object { [string]$_.Tag })) -Save
                Write-Host ('  Download: OK (' + $dl.Release.Tag + ', ' + $dl.Status + ', ' + @($dl.Downloaded).Count + ' fetched, ' + @(Get-StoredBuilds $InstallDir).Count + ' builds on disk)')
            } else {
                $failures.Add('download status ' + $dl.Status + ': ' + $dl.Error)
                Write-Host ('  Download: FAIL (' + $dl.Status + ': ' + $dl.Error + ')')
            }
        }

        # 4. Real upload, if code has been downloaded. "No brain found" is a
        #    pass here because it proves PROS read the project and looked for a brain.
        if (Test-Path (Join-Path $script:BinDir 'hot.package.bin')) {
            $run = Invoke-RobotUpload -ProsExe $exe -ProjectDir $script:ProjectDir -Slot 1 -Name 'Scourge' -TimeoutSec $script:UploadTimeoutSec -Sync $script:Sync
            $outcome = Get-UploadOutcome -Run $run -Slot 1
            if ($outcome.Ok -or ($outcome.Kind -eq 'NoBrain')) {
                Write-Host ('  Upload: PASS (' + $outcome.Kind + ': ' + $outcome.Message + ')')
            } else {
                $failures.Add('upload outcome ' + $outcome.Kind + ': ' + $outcome.Message)
                Write-Host ('  Upload: FAIL (' + $outcome.Kind + ': ' + $outcome.Message + ')')
                Write-Host '  PROS output:'
                foreach ($l in ($run.Output -split "`n")) { Write-Host ('    ' + $l) }
            }
        } else {
            Write-Host '  Upload: skipped (no build downloaded)'
        }
    }

    if ($failures.Count -eq 0) {
        Write-Host 'SELFTEST PASS'
        exit 0
    }
    Write-Host ('SELFTEST FAIL: ' + ($failures -join '; '))
    exit 1
}

# Normal mode: show the window and run until it is closed.
# The shortcut starts PowerShell hidden, so if anything breaks here nobody would
# see an error. Show a message box instead and save the details to a file.
try {
    $mainForm = New-MainForm
    Start-Look
    [System.Windows.Forms.Application]::Run($mainForm)
} catch {
    $errText = ($_ | Out-String)
    $errMsg = $_.Exception.Message
    try {
        New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
        $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        [System.IO.File]::WriteAllText((Join-Path $InstallDir 'last-error.txt'), ($stamp + "`r`n" + $errText))
    } catch { }
    try {
        [void][System.Windows.Forms.MessageBox]::Show(
            ('Scourge Uploader could not start. Try running the install command again. If it keeps happening, send this to the programmer:' + "`r`n`r`n" + $errMsg),
            'Scourge Uploader',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error)
    } catch { }
}
# FormClosing already cleaned up; running it again is harmless and covers any
# other way the window might have closed.
Stop-Background
# End the process right away so no background thread keeps it alive.
[Environment]::Exit(0)
