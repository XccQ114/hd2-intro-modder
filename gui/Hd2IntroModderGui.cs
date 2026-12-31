// Hd2IntroModderGui.cs - WinForms front-end for build-mod.ps1 (hd2-intro-modder).
// Compiled into a single .EXE with the .NET Framework csc.exe (no SDK, no extra runtime).
//
// Design notes (all three points were verified experimentally before writing this):
//  1. This GUI does NOT reimplement the pipeline. It runs the already game-tested
//     build-mod.ps1 and streams its console output into the log pane. Keeping one
//     implementation means the GUI can never drift from the script.
//  2. PowerShell 5.1 writes to a redirected pipe using the system ANSI code page
//     (measured: GBK/936 on a Chinese Windows). StandardOutputEncoding must be set
//     to that same code page, otherwise every Chinese line becomes mojibake.
//  3. build-mod.ps1 pauses with Read-Host at every exit point. Closing the child's
//     stdin right after start makes Read-Host return immediately instead of hanging
//     the GUI forever waiting for a keypress nobody can give.
//
// The dependency panel follows the same rule as (1): tools\deps.ps1 owns the whole
// detection / mirror-probing / download logic, this window only drives it and renders
// the result. deps.ps1 is kept pure ASCII (Windows PowerShell parses BOM-less scripts
// with the ANSI code page), so every Chinese string shown here is keyed by dependency id.

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;

// Version stamped into the EXE so a downloaded file can be identified from Windows Explorer
// (right-click -> Properties -> Details). Keep it in step with the GitHub release tag and the
// README "Current version" line; csc writes 0.0.0.0 when no assembly attributes are given.
// Global attributes must sit after the using directives and before the namespace.
[assembly: System.Reflection.AssemblyTitle("hd2-intro-modder")]
[assembly: System.Reflection.AssemblyProduct("hd2-intro-modder")]
[assembly: System.Reflection.AssemblyVersion("1.4.2.0")]
[assembly: System.Reflection.AssemblyFileVersion("1.4.2.0")]

namespace Hd2IntroModder
{
    // Layout coordinates are 96-DPI pixels. System fonts already use the process
    // DPI, so scale geometry once and leave point sizes alone.
    internal static class DpiLayout
    {
        internal static void Apply(Form form)
        {
            using (Graphics screen = Graphics.FromHwnd(IntPtr.Zero))
                Fit(form, screen.DpiX / 96f, Screen.PrimaryScreen.WorkingArea.Size);
        }

        internal static void Fit(Form form, float scale, Size workArea)
        {
            Size design = form.ClientSize;
            if (scale != 1f)
            {
                form.Scale(new SizeF(scale, scale));
                // DataGridView columns are not child controls.
                foreach (Control child in form.Controls)
                {
                    DataGridView grid = child as DataGridView;
                    if (grid == null) continue;
                    grid.ColumnHeadersHeightSizeMode = DataGridViewColumnHeadersHeightSizeMode.AutoSize;
                    foreach (DataGridViewColumn column in grid.Columns)
                    {
                        if (column.AutoSizeMode == DataGridViewAutoSizeColumnMode.Fill)
                            column.MinimumWidth = (int)Math.Round(column.MinimumWidth * scale);
                        else
                            column.Width = (int)Math.Round(column.Width * scale);
                    }
                }
            }

            // Windows may already have capped the form to the screen during Scale.
            Size content = new Size((int)Math.Round(design.Width * scale),
                                    (int)Math.Round(design.Height * scale));
            Size frame = form.Size - form.ClientSize;
            Size target = content + frame;
            if (target.Width <= workArea.Width && target.Height <= workArea.Height) return;

            // Keep even the widest action fully visible when scrolled into view.
            int maxButton = workArea.Width - frame.Width - SystemInformation.VerticalScrollBarWidth;
            foreach (Control child in form.Controls)
                if (child is Button && maxButton > 0 && child.Width > maxButton)
                    child.Width = maxButton;
            form.AutoScrollMinSize = content;
            form.MinimumSize = new Size(Math.Min(form.MinimumSize.Width, workArea.Width),
                                        Math.Min(form.MinimumSize.Height, workArea.Height));
            form.Size = new Size(Math.Min(target.Width, workArea.Width),
                                 Math.Min(target.Height, workArea.Height));
        }
    }

    public class MainForm : Form
    {
        private TextBox txtVideo;
        private TextBox txtWem;
        private NumericUpDown numPatch;
        private CheckBox chkZip;
        private CheckBox chkForceRebuild;
        private Button btnStart;
        private Button btnOpenOut;
        private Button btnDeps;
        private RichTextBox txtLog;
        private Label lblStatus;
        private Label lblHint;
        private Label lblCacheL1;
        private Label lblCacheL2;
        private Label lblCacheUsage;
        private Button btnCache;
        private Button btnDeployment;
        private readonly Button btnDiagnostics = new Button();
        private string radStatus = "", spaceStatus = "";

        private string rootDir = "";
        private string scriptPath = "";
        private string cacheScriptPath = "";
        private Process proc;
        private bool cacheBusy;
        private int checkGeneration;
        private bool radAdvisory;
        private string dependencyStatus = "就绪";
        private volatile bool skippedVideoCheck;

        private const int MaxLogChars = 400000;   // keep the RichTextBox responsive

        [DllImport("user32.dll")]
        private static extern bool SetProcessDPIAware();

        [STAThread]
        public static void Main()
        {
            try { SetProcessDPIAware(); } catch { }
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            Application.Run(new MainForm());
        }

        public MainForm()
        {
            Text = "hd2-intro-modder 1.4.2 - HD2 intro mod generator";
            ClientSize = new Size(860, 640);
            MinimumSize = new Size(720, 500);
            StartPosition = FormStartPosition.CenterScreen;
            Font = SystemFonts.MessageBoxFont;
            AllowDrop = true;

            // ---------- source video ----------
            Label l1 = new Label();
            l1.Text = "源视频 (MP4)  -  也可以直接把文件拖进本窗口";
            l1.Location = new Point(14, 14);
            l1.AutoSize = true;
            Controls.Add(l1);

            txtVideo = new TextBox();
            txtVideo.Location = new Point(14, 36);
            txtVideo.Width = 700;
            txtVideo.Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right;
            Controls.Add(txtVideo);

            Button btnVideo = new Button();
            btnVideo.Text = "浏览...";
            btnVideo.Location = new Point(722, 34);
            btnVideo.Size = new Size(124, 26);
            btnVideo.Anchor = AnchorStyles.Top | AnchorStyles.Right;
            btnVideo.Click += delegate { BrowseInto(txtVideo, "MP4 视频 (*.mp4)|*.mp4|所有文件 (*.*)|*.*"); };
            Controls.Add(btnVideo);

            // ---------- options ----------
            Label l2 = new Label();
            l2.Text = "Patch 编号";
            l2.Location = new Point(14, 78);
            l2.AutoSize = true;
            Controls.Add(l2);

            numPatch = new NumericUpDown();
            numPatch.Location = new Point(90, 75);
            numPatch.Width = 64;
            numPatch.Minimum = 0;
            numPatch.Maximum = 999;
            numPatch.Value = 0;
            Controls.Add(numPatch);

            Label l3 = new Label();
            l3.Text = "（用 HD2MM 等管理器安装时保持 0 即可，管理器会自行重排编号）";
            l3.Location = new Point(164, 78);
            l3.AutoSize = true;
            l3.ForeColor = SystemColors.GrayText;
            Controls.Add(l3);

            chkZip = new CheckBox();
            chkZip.Text = "额外打包成 zip";
            chkZip.Location = new Point(14, 106);
            chkZip.AutoSize = true;
            Controls.Add(chkZip);

            chkForceRebuild = new CheckBox();
            chkForceRebuild.Text = "本次强制重编（忽略现有缓存，成功后更新缓存）";
            chkForceRebuild.Location = new Point(170, 106);
            chkForceRebuild.AutoSize = true;
            Controls.Add(chkForceRebuild);

            Label l4 = new Label();
            l4.Text = "现成 wem 音频 (可选，留空则用 Wwise 从视频音轨转换)";
            l4.Location = new Point(14, 138);
            l4.AutoSize = true;
            Controls.Add(l4);

            txtWem = new TextBox();
            txtWem.Location = new Point(14, 160);
            txtWem.Width = 700;
            txtWem.Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right;
            Controls.Add(txtWem);

            Button btnWem = new Button();
            btnWem.Text = "浏览...";
            btnWem.Location = new Point(722, 158);
            btnWem.Size = new Size(124, 26);
            btnWem.Anchor = AnchorStyles.Top | AnchorStyles.Right;
            btnWem.Click += delegate { BrowseInto(txtWem, "Wwise 音频 (*.wem)|*.wem|所有文件 (*.*)|*.*"); };
            Controls.Add(btnWem);

            // ---------- action row ----------
            btnStart = new Button();
            btnStart.Text = "开始生成";
            btnStart.Location = new Point(14, 200);
            btnStart.Size = new Size(150, 34);
            btnStart.Click += delegate { StartBuild(); };
            Controls.Add(btnStart);

            btnOpenOut = new Button();
            btnOpenOut.Text = "打开输出目录";
            btnOpenOut.Location = new Point(176, 200);
            btnOpenOut.Size = new Size(150, 34);
            btnOpenOut.Click += delegate { OpenOutputDir(); };
            Controls.Add(btnOpenOut);

            btnDeps = new Button();
            btnDeps.Text = "依赖检查";
            btnDeps.Location = new Point(338, 200);
            btnDeps.Size = new Size(150, 34);
            btnDeps.Click += delegate { OpenDeps(); };
            Controls.Add(btnDeps);

            lblStatus = new Label();
            lblStatus.Text = dependencyStatus;
            lblStatus.Location = new Point(502, 210);
            lblStatus.AutoSize = true;
            lblStatus.Font = new Font(SystemFonts.MessageBoxFont, FontStyle.Bold);
            Controls.Add(lblStatus);

            lblHint = new Label();
            lblHint.Text = "";
            lblHint.Location = new Point(14, 240);
            lblHint.AutoSize = true;
            lblHint.ForeColor = SystemColors.GrayText;
            Controls.Add(lblHint);

            lblCacheL1 = new Label();
            lblCacheL1.Location = new Point(14, 267);
            lblCacheL1.AutoSize = true;
            Controls.Add(lblCacheL1);

            lblCacheL2 = new Label();
            lblCacheL2.Location = new Point(230, 267);
            lblCacheL2.AutoSize = true;
            Controls.Add(lblCacheL2);

            btnDeployment = new Button();
            btnDeployment.Text = "部署检查 / Deployment";
            btnDeployment.Location = new Point(642, 262);
            btnDeployment.Size = new Size(204, 28);
            btnDeployment.Anchor = AnchorStyles.Top | AnchorStyles.Right;
            btnDeployment.Click += delegate
            {
                using (var dialog = new DeploymentForm(Path.Combine(rootDir, "tools", "check-deployment.ps1")))
                    dialog.ShowDialog(this);
            };
            Controls.Add(btnDeployment);
            ApplyCacheEvent("L1", "尚无记录");
            ApplyCacheEvent("L2", "尚无记录");

            lblCacheUsage = new Label();
            lblCacheUsage.Text = "缓存占用：待查询";
            lblCacheUsage.Location = new Point(14, 292);
            lblCacheUsage.AutoSize = true;
            Controls.Add(lblCacheUsage);

            btnCache = new Button();
            btnCache.Text = "管理缓存…";
            btnCache.Location = new Point(722, 292);
            btnCache.Size = new Size(124, 28);
            btnCache.Anchor = AnchorStyles.Top | AnchorStyles.Right;
            btnCache.Click += delegate { OpenCache(); };
            Controls.Add(btnCache);

            btnDiagnostics.Text = "导出脱敏报告 / Export diagnostics";
            btnDiagnostics.SetBounds(14, 324, 276, 30);
            btnDiagnostics.Click += delegate { ExportDiagnostics(); };
            Controls.Add(btnDiagnostics);
            Controls.Add(new Label { Text = "仅保存在本机 / Saved locally in output\\diagnostics",
                AutoSize = true, Location = new Point(298, 330) });

            // ---------- log ----------
            txtLog = new RichTextBox();
            txtLog.Location = new Point(14, 360);
            txtLog.Size = new Size(832, 264);
            txtLog.Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right;
            txtLog.ReadOnly = true;
            txtLog.BackColor = Color.FromArgb(20, 20, 20);
            txtLog.ForeColor = Color.Gainsboro;
            txtLog.Font = new Font("Consolas", 9F);
            txtLog.WordWrap = false;
            txtLog.ScrollBars = RichTextBoxScrollBars.Both;
            txtLog.DetectUrls = false;
            Controls.Add(txtLog);

            DragEnter += OnDragEnter;
            DragDrop += OnDragDrop;
            FormClosing += OnFormClosing;
            Shown += delegate { RefreshCacheUsage(); };

            DpiLayout.Apply(this);
            LocateScript();
        }

        private void OnDragEnter(object sender, DragEventArgs e)
        {
            if (e.Data.GetDataPresent(DataFormats.FileDrop)) e.Effect = DragDropEffects.Copy;
        }

        private void OnDragDrop(object sender, DragEventArgs e)
        {
            string[] files = e.Data.GetData(DataFormats.FileDrop) as string[];
            if (files != null && files.Length > 0) txtVideo.Text = files[0];
        }

        private void OnFormClosing(object sender, FormClosingEventArgs e)
        {
            if (proc == null || proc.HasExited) return;
            DialogResult r = MessageBox.Show(this,
                "生成任务仍在运行。强行关闭会中断编码（可能留下临时文件）。确定关闭吗？",
                "任务进行中", MessageBoxButtons.YesNo, MessageBoxIcon.Warning);
            if (r != DialogResult.Yes) { e.Cancel = true; return; }
            try { proc.Kill(); } catch { }
        }

        // ------------------------------------------------------------------
        private void LocateScript()
        {
            string exeDir = Path.GetDirectoryName(Application.ExecutablePath);
            string[] candidates = new string[]
            {
                Path.Combine(exeDir, "build-mod.ps1"),
                Path.Combine(Path.Combine(exeDir, ".."), "build-mod.ps1"),
                Path.Combine(Path.Combine(Path.Combine(exeDir, ".."), ".."), "build-mod.ps1")
            };
            foreach (string c in candidates)
            {
                string full = Path.GetFullPath(c);
                if (File.Exists(full))
                {
                    scriptPath = full;
                    rootDir = Path.GetDirectoryName(full);
                    break;
                }
            }
            if (scriptPath == "")
            {
                lblStatus.Text = "未找到 build-mod.ps1";
                lblHint.Text = "请把本 EXE 放在 hd2-intro-modder 项目目录（与 build-mod.ps1 同级）后重新运行。";
                btnStart.Enabled = false;
                btnDeps.Enabled = false;
                chkForceRebuild.Enabled = false;
                btnCache.Enabled = false;
                btnDeployment.Enabled = btnDiagnostics.Enabled = false;
                AppendLog("[ERROR] build-mod.ps1 not found next to the EXE.");
                AppendLog("        exe dir: " + exeDir);
            }
            else
            {
                cacheScriptPath = Path.Combine(rootDir, "tools", "cache-control.ps1");
                AppendLog("hd2-intro-modder GUI");
                AppendLog("  脚本: " + scriptPath);
                AppendLog("  输出目录: " + Path.Combine(rootDir, "output"));
                AppendLog("");
                AppendLog("先选一个 MP4，然后点「开始生成」。编码期间 radvideo64 会弹出它自己的窗口，属正常现象。");
                AppendLog("");
                CheckDepsQuietly();
            }
        }

        /// <summary>Runs the dependency check off the UI thread and reports any gap.</summary>
        private void CheckDepsQuietly()
        {
            string depsScript = Path.Combine(Path.Combine(rootDir, "tools"), "deps.ps1");
            int generation = ++checkGeneration;
            System.Threading.ThreadPool.QueueUserWorkItem(delegate
            {
                List<DepInfo> list = DepsForm.QueryDeps(depsScript);
                try
                {
                    BeginInvoke(new Action(delegate
                    {
                        if (generation == checkGeneration) ShowDependencySummary(list);
                    }));
                }
                catch (InvalidOperationException) { }
            });
        }

        private void ShowDependencySummary(List<DepInfo> list)
        {
            int missing = list == null ? 0 : list.FindAll(d => !d.Installed).Count;
            DepInfo rad = list == null ? null : list.Find(d => d.Id == "radvideo64");
            bool warning = rad != null && rad.Installed && rad.RadStatus != "VERIFIED";
            radAdvisory = warning && missing == 0 && radStatus.Length == 0;
            bool incompatible = radAdvisory && rad.RadStatus == "INCOMPATIBLE";
            string state = "已安装";
            if (list == null) state = "检测失败";
            else if (missing != 0) state = missing + " 项缺失";
            else if (radAdvisory) state = incompatible ? "RAD 不兼容"
                : rad.RadStatus == "EXTENDED" ? "RAD 扩展格式" : "RAD 待预检";
            btnDeps.Text = "依赖检查 (" + state + ")";
            btnDeps.ForeColor = list == null || missing != 0 || incompatible
                ? Color.Firebrick : radAdvisory ? Color.SaddleBrown : SystemColors.ControlText;

            // A delayed startup check must never overwrite the current build or its preflight.
            if (proc != null || !btnDeps.Enabled || radStatus.Length != 0 || lblStatus.Text != dependencyStatus) return;
            dependencyStatus = list == null ? "依赖检测失败"
                : missing != 0 ? "缺少 " + missing + " 项依赖"
                : warning ? state : "已找到全部依赖";
            lblStatus.Text = dependencyStatus;
            lblHint.Text = list == null ? "依赖检测失败，请打开「依赖检查」重试。"
                : warning && rad.RadStatus == "EXTENDED" && list.Exists(d => d.Id == "binkdll" && !d.Installed)
                    ? "未找到游戏的 bink2w64.dll，请检查游戏路径。RAD 扩展格式即使自备 WEM 也须逐帧验证。"
                : missing != 0 && !warning ? "请点「依赖检查」查看缺少的依赖和获取方式。"
                : DepsForm.RadSummary(rad);
        }

        private void OpenDeps()
        {
            string depsScript = Path.Combine(Path.Combine(rootDir, "tools"), "deps.ps1");
            ++checkGeneration;
            if (!File.Exists(depsScript))
            {
                ShowDependencySummary(null);
                MessageBox.Show(this, "找不到 tools\\deps.ps1。\r\n请确认使用的是完整发布包。", "缺少文件",
                    MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }
            using (DepsForm f = new DepsForm(depsScript, rootDir))
            {
                f.ShowDialog(this);
            }
            btnDeps.ForeColor = SystemColors.ControlText;
            btnDeps.Text = "依赖检查";
            CheckDepsQuietly();
        }

        private void BrowseInto(TextBox target, string filter)
        {
            using (OpenFileDialog dlg = new OpenFileDialog())
            {
                dlg.Filter = filter;
                dlg.Title = "选择文件";
                string cur = target.Text.Trim();
                if (cur != "" && File.Exists(cur))
                {
                    dlg.InitialDirectory = Path.GetDirectoryName(cur);
                    dlg.FileName = Path.GetFileName(cur);
                }
                if (dlg.ShowDialog(this) == DialogResult.OK) target.Text = dlg.FileName;
            }
        }

        private void OpenOutputDir()
        {
            string dir = rootDir == "" ? "" : Path.Combine(rootDir, "output");
            if (dir == "" || !Directory.Exists(dir)) dir = rootDir;
            if (dir == "" || !Directory.Exists(dir))
            {
                MessageBox.Show(this, "还没有输出目录。", "提示", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return;
            }
            try { Process.Start("explorer.exe", "\"" + dir + "\""); }
            catch (Exception ex) { MessageBox.Show(this, ex.Message, "无法打开目录"); }
        }

        internal static Encoding ConsoleEncoding()
        {
            // PowerShell 5.1 writes redirected output in the system ANSI code page.
            try
            {
                int cp = CultureInfo.CurrentCulture.TextInfo.ANSICodePage;
                return Encoding.GetEncoding(cp);
            }
            catch { return Encoding.Default; }
        }

        /// <summary>Returns an error message, or null when the given inputs are usable.</summary>
        private string ValidateInputs(out string video, out string wem)
        {
            video = txtVideo.Text.Trim();
            wem = txtWem.Text.Trim();
            if (video == "") return "请先选择源视频（MP4）。";
            if (!File.Exists(video)) return "找不到这个文件：\r\n" + video;
            if (wem != "" && !File.Exists(wem)) return "找不到这个 wem 文件：\r\n" + wem;
            return null;
        }

        /// <summary>Builds the PowerShell command line that runs build-mod.ps1.</summary>
        private string BuildArguments(string video, string wem)
        {
            StringBuilder a = new StringBuilder();
            a.Append("-NoProfile -ExecutionPolicy Bypass -File \"");
            a.Append(scriptPath);
            a.Append("\" -Video \"");
            a.Append(video);
            a.Append("\"");
            if (numPatch.Value > 0) a.Append(" -Num " + ((int)numPatch.Value).ToString(CultureInfo.InvariantCulture));
            if (chkZip.Checked) a.Append(" -Zip");
            if (chkForceRebuild.Checked) a.Append(" -ForceRebuild");
            if (wem != "") a.Append(" -Wem \"" + wem + "\"");
            return a.ToString();
        }

        private void StartBuild()
        {
            if (proc != null || cacheBusy) return;

            string video, wem;
            string problem = ValidateInputs(out video, out wem);
            if (problem != null)
            {
                MessageBox.Show(this, problem, "输入有误", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }

            string arguments = BuildArguments(video, wem);
            ApplyCacheEvent("L1", "等待");
            ApplyCacheEvent("L2", "等待");
            skippedVideoCheck = false;
            radStatus = spaceStatus = "";
            txtLog.Clear();
            AppendLog("$ powershell.exe " + arguments);
            AppendLog("");

            Process child = new Process();
            bool started = false;
            try
            {
                child.StartInfo = CacheControl.PowerShellStartInfo(arguments);
                child.OutputDataReceived += OnProcessOutput;
                child.ErrorDataReceived += OnProcessOutput;
                if (!child.Start()) throw new InvalidOperationException("PowerShell 未启动。");
                started = true;
                proc = child;
                chkForceRebuild.Checked = false;
                // Read-Host in build-mod.ps1 must not block: give it EOF immediately.
                child.StandardInput.Close();
                child.BeginOutputReadLine();
                child.BeginErrorReadLine();

                UpdateCacheControls();
                btnStart.Text = "生成中...";
                lblStatus.Text = "运行中";
                lblHint.Text = "正在处理视频，编码完成后会自动校验并打包。";
                System.Threading.ThreadPool.QueueUserWorkItem(delegate
                {
                    int code = -1;
                    try
                    {
                        // WaitForExit also drains redirected lines before the final status.
                        child.WaitForExit();
                        code = child.ExitCode;
                    }
                    catch (InvalidOperationException) { }
                    try { BeginInvoke(new Action<int>(BuildFinished), code); }
                    catch (InvalidOperationException) { child.Dispose(); }
                });
            }
            catch (Exception ex)
            {
                if (started) { try { if (!child.HasExited) child.Kill(); } catch { } }
                child.Dispose();
                proc = null;
                AppendLog("[ERROR] 无法启动 PowerShell: " + ex.Message);
                lblStatus.Text = "启动失败";
                FinishCacheStatuses();
                UpdateCacheControls();
                btnStart.Text = "开始生成";
            }
        }

        /// <summary>Streams one line of the child process output into the log pane.</summary>
        private void OnProcessOutput(object sender, DataReceivedEventArgs e)
        {
            if (e.Data == null) return;
            if (e.Data.TrimStart().StartsWith("[SKIP] no bink2w64.dll", StringComparison.Ordinal))
                skippedVideoCheck = true;
            string stage, status;
            if (TryParseCacheEvent(e.Data, out stage, out status))
            {
                try { BeginInvoke(new Action<string, string>(ApplyCacheEvent), stage, status); }
                catch (InvalidOperationException) { }
            }
            if (e.Data.StartsWith("HD2_PREFLIGHT|", StringComparison.Ordinal) ||
                e.Data.StartsWith("HD2_SPACE|", StringComparison.Ordinal))
            {
                try { BeginInvoke(new Action<string>(ApplyPreflight), e.Data); }
                catch (InvalidOperationException) { }
            }
            AppendLog(e.Data);
        }

        private void ApplyPreflight(string line)
        {
            var rad = System.Text.RegularExpressions.Regex.Match(line,
                @"\AHD2_PREFLIGHT\|RAD\|(RUN|HIT|PASS|HEADER_ONLY|FAIL)\z");
            if (rad.Success)
            {
                radStatus = rad.Groups[1].Value;
                if (radAdvisory)
                {
                    radAdvisory = false;
                    btnDeps.Text = "依赖检查 (已安装)";
                    btnDeps.ForeColor = SystemColors.ControlText;
                }
                switch (radStatus)
                {
                    case "RUN": lblHint.Text = "正在测试 RAD 编码兼容性 / Testing RAD encoding…"; break;
                    case "FAIL": lblHint.Text = "RAD 预检失败，请检查编码器和游戏的 bink2w64.dll / RAD preflight failed. Check the log."; break;
                    case "HEADER_ONLY": lblHint.Text = "RAD 仅验证文件头 / RAD header only. Decoder unavailable."; break;
                    default: lblHint.Text = "RAD 预检通过 / RAD preflight passed"; break;
                }
            }
            var space = System.Text.RegularExpressions.Regex.Match(line,
                @"\AHD2_SPACE\|(PLAN|PACK|ZIP)\|(OK|LOW|INSUFFICIENT|UNKNOWN)\|[0-9]+\|[0-9]+\z");
            if (space.Success)
            {
                spaceStatus = space.Groups[2].Value;
                if (spaceStatus == "INSUFFICIENT")
                    lblHint.Text = "磁盘空间不足，请释放空间后重试 / Insufficient disk space. Free space and retry.";
                else if (spaceStatus == "LOW")
                    lblHint.Text = "磁盘剩余空间较少 / Low disk space";
                else if (spaceStatus == "UNKNOWN")
                    lblHint.Text = "无法核对磁盘空间 / Free space unknown";
            }
        }

        private void BuildFinished(int exitCode)
        {
            if (proc != null) proc.Dispose();
            proc = null;
            btnStart.Text = "开始生成";
            FinishCacheStatuses();
            if (exitCode == 0 && skippedVideoCheck)
            {
                lblStatus.Text = "已生成，未验证视频";
                lblHint.Text = "未找到游戏的 bink2w64.dll，跳过了全帧校验。请检查游戏路径后重新生成。";
            }
            else if (exitCode == 0 && radStatus == "HEADER_ONLY")
            {
                lblStatus.Text = "已生成，预检仅验证文件头";
                lblHint.Text = "RAD 预检缺少解码器 / RAD preflight checked the header only.";
            }
            else if (exitCode == 0)
            {
                lblStatus.Text = "完成 (exit 0)";
                lblHint.Text = "产物在 output\\ 下的以视频名命名的子目录里，可直接复制进游戏的 'Helldivers 2\\data\\'。";
            }
            else
            {
                lblStatus.Text = "失败 (exit " + exitCode + ")";
                if (radStatus != "FAIL" && spaceStatus != "INSUFFICIENT")
                    lblHint.Text = "生成失败，请查看下方日志或导出脱敏报告。 / Check the log or export diagnostics.";
            }
            RefreshCacheUsage();
        }

        internal static bool TryParseCacheEvent(string line, out string stage, out string status)
        {
            stage = status = null;
            if (line == null || !line.StartsWith("HD2_CACHE|", StringComparison.Ordinal)) return false;
            string[] fields = line.Split('|');
            if (fields.Length != 3 || (fields[1] != "L1" && fields[1] != "L2")) return false;
            switch (fields[2])
            {
                case "HIT": case "MISS": case "SKIP": case "FORCE": case "OFF": case "REJECT":
                    stage = fields[1];
                    status = fields[2];
                    return true;
                default: return false;
            }
        }

        private void ApplyCacheEvent(string stage, string status)
        {
            switch (status)
            {
                case "HIT": status = "命中"; break;
                case "MISS": status = "未命中"; break;
                case "SKIP": status = "跳过"; break;
                case "FORCE": status = "强制重编"; break;
                case "OFF": status = "关闭"; break;
                case "REJECT": status = "已拒绝复用"; break;
            }
            if (stage == "L1") lblCacheL1.Text = "FFmpeg 缓存：" + status;
            else if (stage == "L2") lblCacheL2.Text = "BK2 缓存：" + status;
        }

        private void FinishCacheStatuses()
        {
            if (lblCacheL1.Text.EndsWith("等待", StringComparison.Ordinal)) ApplyCacheEvent("L1", "未运行");
            if (lblCacheL2.Text.EndsWith("等待", StringComparison.Ordinal)) ApplyCacheEvent("L2", "未运行");
        }

        private void UpdateCacheControls()
        {
            bool idle = proc == null && !cacheBusy;
            btnStart.Enabled = idle && scriptPath.Length != 0;
            chkForceRebuild.Enabled = btnStart.Enabled;
            btnCache.Enabled = idle && cacheScriptPath.Length != 0 && File.Exists(cacheScriptPath);
            btnDeployment.Enabled = idle && rootDir.Length != 0;
            btnDiagnostics.Enabled = idle && rootDir.Length != 0 &&
                File.Exists(Path.Combine(rootDir, "tools", "export-diagnostics.ps1"));
        }

        private void ExportDiagnostics()
        {
            if (proc != null || cacheBusy) return;
            cacheBusy = true;
            UpdateCacheControls();
            btnDeps.Enabled = false;
            lblHint.Text = Diagnostics.Progress;
            Diagnostics.Export(this, Path.Combine(rootDir, "tools"), "", "", radStatus, spaceStatus,
                delegate(bool ok, string message)
                {
                    lblHint.Text = ok ? "已导出到输出目录 / Saved in output\\diagnostics" : message;
                    AppendLog(message);
                    cacheBusy = false;
                    btnDeps.Enabled = true;
                    UpdateCacheControls();
                });
        }

        private void RefreshCacheUsage()
        {
            if (cacheBusy || proc != null) return;
            if (!File.Exists(cacheScriptPath))
            {
                lblCacheUsage.Text = "缓存占用：管理脚本不可用";
                UpdateCacheControls();
                return;
            }
            cacheBusy = true;
            lblCacheUsage.Text = "缓存占用：正在查询…";
            UpdateCacheControls();
            CacheControl.RunAsync(this, cacheScriptPath, "Stats", delegate(CacheStats stats, string error)
            {
                cacheBusy = false;
                lblCacheUsage.Text = stats == null ? "缓存占用：查询失败" : "缓存占用：" +
                    CacheStats.FormatBytes((decimal)stats.FfmpegBytes + stats.Bk2Bytes) +
                    " / " + (stats.LimitGiB == 0 ? "不限" : stats.LimitGiB + " GiB");
                if (stats != null && stats.SkippedCount != 0)
                    lblCacheUsage.Text += "（跳过 " + stats.SkippedCount + " 项）";
                if (error != null) AppendLog("[缓存] " + error);
                UpdateCacheControls();
            });
        }

        private void OpenCache()
        {
            if (cacheBusy || proc != null || !File.Exists(cacheScriptPath)) return;
            cacheBusy = true;
            UpdateCacheControls();
            try
            {
                using (CacheForm form = new CacheForm(cacheScriptPath)) form.ShowDialog(this);
            }
            finally
            {
                cacheBusy = false;
                RefreshCacheUsage();
            }
        }

        private void AppendLog(string line)
        {
            if (txtLog.InvokeRequired)
            {
                try { txtLog.BeginInvoke(new Action<string>(AppendLog), line); } catch { }
                return;
            }
            if (txtLog.TextLength > MaxLogChars)
            {
                txtLog.Select(0, MaxLogChars / 4);
                txtLog.SelectedText = "";
            }
            txtLog.AppendText(line + "\r\n");
            txtLog.SelectionStart = txtLog.TextLength;
            txtLog.ScrollToCaret();
        }
    }

    internal static class Diagnostics
    {
        internal const string Progress = "正在导出，仅保存在本机… / Saving locally…";

        internal static void Export(Control owner, string tools, string folder, string locale,
            string radStatus, string spaceStatus, Action<bool, string> finished)
        {
            System.Threading.ThreadPool.QueueUserWorkItem(delegate
            {
                bool ok = false;
                string message = "导出失败，请检查工具目录和写入权限 / Check tool folder and write access.";
                try
                {
                    string script = Path.Combine(tools, "export-diagnostics.ps1");
                    string args = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + script + "\"";
                    if (folder.Length != 0) args += " -GameDir \"" + DeploymentForm.GameRoot(folder) + "\"";
                    if (locale.Length != 0) args += " -Language " + locale;
                    if (radStatus.Length != 0) args += " -RadStatus " + radStatus;
                    if (spaceStatus.Length != 0) args += " -SpaceStatus " + spaceStatus;
                    var start = CacheControl.PowerShellStartInfo(args);
                    start.FileName = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
                    int code;
                    string output = DeploymentForm.RunCaptured(start, out code).TrimEnd('\r', '\n');
                    var match = System.Text.RegularExpressions.Regex.Match(output,
                        @"\AHD2_DIAGNOSTICS\|(hd2-diagnostics-[0-9a-f]{32}\.json)\z");
                    if (code == 0 && match.Success)
                    {
                        string file = Path.Combine(Path.GetDirectoryName(tools), "output", "diagnostics", match.Groups[1].Value);
                        if (File.Exists(file) && new FileInfo(file).Length > 0)
                        {
                            ok = true;
                            message = "脱敏报告仅保存在本机 / Diagnostics saved locally\r\n" + file;
                        }
                    }
                }
                catch (Exception) { } // Never display raw helper errors as a report.
                try { owner.BeginInvoke(finished, ok, message); }
                catch (InvalidOperationException) { }
            });
        }
    }

    // The checker owns discovery and all deployment logic. A completed check
    // can still report conflicts, or a manager state that could not be read.
    internal sealed class DeploymentForm : Form
    {
        private readonly string script;
        private readonly TextBox game = new TextBox();
        private readonly Button browse = new Button();
        private readonly Button check = new Button();
        private readonly Label counts = new Label();
        private readonly Label status = new Label();
        private readonly TextBox report = new TextBox();
        private readonly Button subtitles = new Button();
        private bool busy;

        public DeploymentForm(string scriptPath)
        {
            script = scriptPath;
            Text = "部署检查 / Deployment check";
            ClientSize = new Size(800, 475);
            MinimumSize = Size;
            StartPosition = FormStartPosition.CenterParent;
            Font = SystemFonts.MessageBoxFont;
            ShowInTaskbar = false;
            Controls.Add(new Label { AutoSize = true, Location = new Point(14, 14),
                Text = "只读，不会更改游戏文件或管理器设置。 / Read only. No changes to game files or manager settings." });
            Controls.Add(new Label { AutoSize = true, Location = new Point(14, 43),
                Text = "游戏根目录（留空自动查找） / Game folder (leave blank to auto-detect)" });
            game.SetBounds(14, 67, 486, 24);
            game.Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right;
            game.AccessibleName = "游戏根目录 / Game folder";
            game.TextChanged += delegate { counts.Text = status.Text = report.Text = ""; };
            browse.SetBounds(510, 63, 132, 30);
            browse.Text = "浏览 / Browse…";
            browse.Anchor = AnchorStyles.Top | AnchorStyles.Right;
            browse.Click += delegate
            {
                using (var folder = new FolderBrowserDialog())
                {
                    folder.Description = "选择 Helldivers 2 游戏根目录 / Select the Helldivers 2 game folder";
                    folder.ShowNewFolderButton = false;
                    if (folder.ShowDialog(this) == DialogResult.OK)
                    {
                        game.Text = folder.SelectedPath;
                        CheckNow();
                    }
                }
            };
            check.SetBounds(650, 63, 136, 30);
            check.Text = "检查 / Check";
            check.Anchor = AnchorStyles.Top | AnchorStyles.Right;
            check.Click += delegate { CheckNow(); };
            AcceptButton = check;
            counts.AutoSize = status.AutoSize = true;
            counts.Location = new Point(14, 108);
            status.Location = new Point(14, 134);
            Controls.Add(new Label { AutoSize = true, Location = new Point(14, 163),
                Text = "管理器勾选与实际部署可能不同。下方为英文详情。 / Checked entries may differ from files on disk." });
            report.SetBounds(14, 187, 772, 234);
            report.Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right | AnchorStyles.Bottom;
            report.Multiline = report.ReadOnly = true;
            report.ScrollBars = ScrollBars.Vertical;
            report.BackColor = SystemColors.Window;
            report.AccessibleName = "检查详情 / Check details";
            subtitles.Text = "实验性字幕补丁… / Experimental subtitle patch…";
            subtitles.Anchor = AnchorStyles.Bottom | AnchorStyles.Left;
            subtitles.SetBounds(14, 432, 395, 30);
            subtitles.Click += delegate
            {
                using (var dialog = new SubtitleForm(Path.GetDirectoryName(script), game.Text.Trim()))
                    dialog.ShowDialog(this);
            };
            var close = new Button { Text = "关闭 / Close", DialogResult = DialogResult.Cancel,
                Anchor = AnchorStyles.Bottom | AnchorStyles.Right };
            close.SetBounds(650, 432, 136, 30);
            CancelButton = close;
            Controls.AddRange(new Control[] { game, browse, check, counts, status, report, subtitles, close });
            DpiLayout.Apply(this);
            Shown += delegate { CheckNow(); };
        }

        private void CheckNow()
        {
            if (busy) return;
            busy = true;
            check.Enabled = game.Enabled = browse.Enabled = subtitles.Enabled = false;
            counts.Text = report.Text = "";
            status.ForeColor = SystemColors.ControlText;
            status.Text = "正在检查… / Checking…";
            string folder = game.Text.Trim();
            System.Threading.ThreadPool.QueueUserWorkItem(delegate
            {
                int code = -1;
                string output;
                try { output = RunChecker(folder, out code); }
                catch (Exception ex) { output = ex.Message; }
                try { BeginInvoke(new Action<int, string>(ShowResult), code, output); }
                catch (InvalidOperationException) { } // The read-only dialog was closed.
            });
        }

        internal static string GameRoot(string folder)
        {
            if (!System.Text.RegularExpressions.Regex.IsMatch(folder, @"\A[A-Za-z]:[\\/]") ||
                folder.IndexOf('"') >= 0 || !Directory.Exists(folder))
                throw new ArgumentException("请选择现有的游戏根目录。 / Select an existing game folder.");
            string path = Path.GetFullPath(folder).TrimEnd('\\');
            // Keep a drive root absolute without a trailing slash before the closing quote.
            return path.Length == 2 ? path + @"\." : path;
        }

        private string RunChecker(string folder, out int code)
        {
            code = -1;
            if (!File.Exists(script)) return "缺少检查脚本 / Missing script: " + script;
            string args = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + script + "\"";
            if (folder.Length != 0) args += " -GameDir \"" + GameRoot(folder) + "\"";
            var start = CacheControl.PowerShellStartInfo(args);
            start.FileName = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            // The deployment report explicitly writes UTF-8, including HD2MM titles.
            start.StandardOutputEncoding = Encoding.UTF8;
            return RunCaptured(start, out code);
        }

        internal static string RunCaptured(ProcessStartInfo start, out int code)
        {
            using (var child = new Process { StartInfo = start })
            {
                var errors = new StringBuilder();
                child.ErrorDataReceived += delegate(object sender, DataReceivedEventArgs e)
                {
                    if (e.Data != null) errors.AppendLine(e.Data);
                };
                child.Start();
                child.StandardInput.Close();
                child.BeginErrorReadLine();
                string output = child.StandardOutput.ReadToEnd();
                child.WaitForExit();
                code = child.ExitCode;
                if (errors.Length > 0) output += Environment.NewLine + errors;
                return output;
            }
        }

        private void ShowResult(int code, string output)
        {
            busy = false;
            check.Enabled = game.Enabled = browse.Enabled = subtitles.Enabled = true;
            string[] lines = output.Split(new char[] { '\n' }, 2);
            var summary = System.Text.RegularExpressions.Regex.Match(lines[0].TrimEnd('\r'),
                @"\AHD2_DEPLOYMENT\|checked=([0-9]+|unknown)\|deployed=([0-9]+)\|conflict=([01])\|unknown=([01])\z");
            if (code != 0 || !summary.Success)
            {
                counts.Text = "";
                status.ForeColor = Color.Firebrick;
                status.Text = "无法完成检查 / Check unavailable";
                report.Text = output.Trim();
                return;
            }
            string selected = summary.Groups[1].Value;
            bool conflict = summary.Groups[3].Value == "1";
            bool unknown = summary.Groups[4].Value == "1" || selected == "unknown";
            counts.Text = "已勾选开场 / Checked: " + (selected == "unknown" ? "未知 / unknown" : selected)
                + "       已部署完整补丁对 / Deployed pairs: " + summary.Groups[2].Value;
            status.ForeColor = conflict ? Color.Firebrick : unknown ? Color.DarkGoldenrod : SystemColors.ControlText;
            status.Text = conflict ? "发现冲突 / Conflict detected" :
                unknown ? "无法确认冲突 / Conflict status unknown" : "未发现冲突 / No conflict detected";
            if (conflict && unknown) status.Text += "    部分信息未知 / Incomplete data";
            report.Text = lines.Length == 2 ? lines[1].Trim() : "";
        }
    }

    // Kept separate from both the read-only inspection and normal video builds.
    internal sealed class SubtitleForm : Form
    {
        private sealed class SubtitleLanguage
        {
            internal readonly string Code;
            private readonly string label;

            internal SubtitleLanguage(string code, string name)
            {
                Code = code;
                label = name + " (" + code + ")";
            }

            public override string ToString() { return label; }
        }

        private const string PatchName = "9ba626afa44a3aa3.patch_1";
        private readonly string tools;
        private readonly TextBox game = new TextBox();
        private readonly ComboBox language = new ComboBox();
        private readonly Button browse = new Button();
        private readonly Button generate = new Button();
        private readonly Button diagnose = new Button();
        private readonly TextBox result = new TextBox();
        private bool busy;

        public SubtitleForm(string toolsDir, string selectedGame)
        {
            tools = toolsDir;
            Text = "实验性征兵字幕补丁 / Experimental intro subtitle patch";
            ClientSize = new Size(794, 420);
            MinimumSize = Size;
            Font = SystemFonts.MessageBoxFont;
            StartPosition = FormStartPosition.CenterParent;
            ShowInTaskbar = false;
            var warning = new Label { AutoSize = true, Location = new Point(14, 14),
                Text = "仅隐藏所选语言的开场征兵字幕。工具只生成文件，不安装，也不修改游戏目录。\r\n" +
                       "Hides recruitment subtitles in one language. Generates a file only, without installing it.\r\n" +
                       "独立 .patch_1 仅适用于开场 .patch_0 旁。先备份其他文本模组，同一语言表的修改会冲突。\r\n" +
                       "Use .patch_1 only beside the intro .patch_0. Back up text mods first. Edits to the same table conflict." };
            var gameLabel = new Label { AutoSize = true, Location = new Point(14, 116),
                Text = "游戏根目录（必填） / Game folder (required)" };
            game.Text = selectedGame;
            game.SetBounds(14, 143, 620, 25);
            game.AccessibleName = gameLabel.Text;
            game.Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right;
            browse.SetBounds(644, 139, 136, 30);
            browse.Anchor = AnchorStyles.Top | AnchorStyles.Right;
            browse.Text = "浏览 / Browse…";
            browse.Click += delegate
            {
                using (var picker = new FolderBrowserDialog())
                {
                    picker.Description = "选择 Helldivers 2 游戏根目录 / Select the Helldivers 2 game folder";
                    picker.ShowNewFolderButton = false;
                    if (picker.ShowDialog(this) == DialogResult.OK) game.Text = picker.SelectedPath;
                }
            };
            var languageLabel = new Label { AutoSize = true, Location = new Point(14, 186),
                Text = "游戏字幕语言 / Subtitle language" };
            language.AccessibleName = languageLabel.Text;
            language.DropDownStyle = ComboBoxStyle.DropDownList;
            language.Items.AddRange(new SubtitleLanguage[] {
                new SubtitleLanguage("zh-CN", "简体中文 / Simplified Chinese"),
                new SubtitleLanguage("en-US", "美式英语 / US English"),
                new SubtitleLanguage("zh-TW", "繁体中文 / Traditional Chinese"),
                new SubtitleLanguage("en-GB", "英式英语 / UK English"),
                new SubtitleLanguage("fr-FR", "法语 / French"),
                new SubtitleLanguage("it-IT", "意大利语 / Italian"),
                new SubtitleLanguage("de-DE", "德语 / German"),
                new SubtitleLanguage("es-ES", "西班牙语（西班牙） / Spanish (Spain)"),
                new SubtitleLanguage("es-419", "西班牙语（拉美） / Spanish (Latin America)"),
                new SubtitleLanguage("pt-PT", "葡萄牙语（葡萄牙） / Portuguese (Portugal)"),
                new SubtitleLanguage("pt-BR", "葡萄牙语（巴西） / Portuguese (Brazil)"),
                new SubtitleLanguage("ja-JP", "日语 / Japanese"),
                new SubtitleLanguage("ko-KR", "韩语 / Korean"),
                new SubtitleLanguage("pl-PL", "波兰语 / Polish"),
                new SubtitleLanguage("ru-RU", "俄语 / Russian")
            });
            language.SetBounds(14, 211, 475, 28);
            language.Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right;
            generate.Text = "生成独立文件 / Generate patch";
            generate.SetBounds(505, 207, 275, 32);
            generate.Anchor = AnchorStyles.Top | AnchorStyles.Right;
            generate.Click += delegate { Generate(); };
            result.ReadOnly = result.Multiline = true;
            result.BackColor = SystemColors.Window;
            result.ScrollBars = ScrollBars.Vertical;
            result.AccessibleName = "生成结果 / Result";
            result.SetBounds(14, 254, 766, 108);
            result.Anchor = AnchorStyles.Left | AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Right;
            var close = new Button { Text = "关闭 / Close", DialogResult = DialogResult.Cancel,
                Anchor = AnchorStyles.Bottom | AnchorStyles.Right };
            diagnose.Text = "导出脱敏报告 / Export diagnostics";
            diagnose.SetBounds(14, 376, 276, 30);
            diagnose.Anchor = AnchorStyles.Bottom | AnchorStyles.Left;
            diagnose.Click += delegate { Diagnose(); };
            Controls.Add(diagnose);
            close.SetBounds(644, 376, 136, 30);
            CancelButton = close;
            Controls.AddRange(new Control[] { warning, gameLabel, game, browse, languageLabel, language, generate, result, close });
            game.TextChanged += delegate { result.Clear(); UpdateActions(); };
            language.SelectedIndexChanged += delegate { result.Clear(); UpdateActions(); };
            FormClosing += delegate(object sender, FormClosingEventArgs e) { if (busy) e.Cancel = true; };
            UpdateActions();
            DpiLayout.Apply(this);
        }

        private void UpdateActions()
        {
            game.Enabled = language.Enabled = browse.Enabled = ((Button)CancelButton).Enabled = !busy;
            generate.Enabled = !busy && game.Text.Trim().Length != 0 && language.SelectedIndex >= 0;
            diagnose.Enabled = generate.Enabled && File.Exists(Path.Combine(tools, "export-diagnostics.ps1"));
        }

        private void Diagnose()
        {
            if (!diagnose.Enabled || busy) return;
            busy = true;
            UpdateActions();
            result.Text = Diagnostics.Progress;
            Diagnostics.Export(this, tools, game.Text.Trim(), ((SubtitleLanguage)language.SelectedItem).Code, "", "",
                delegate(bool ok, string message)
                {
                    result.Text = message;
                    busy = false;
                    UpdateActions();
                });
        }

        private void Generate()
        {
            if (!generate.Enabled || busy) return;
            string folder = game.Text.Trim();
            string locale = ((SubtitleLanguage)language.SelectedItem).Code;
            busy = true;
            UpdateActions();
            result.Text = "读取原版语言表并生成补丁… / Reading the original text bank…";
            System.Threading.ThreadPool.QueueUserWorkItem(delegate
            {
                string message;
                try
                {
                    string path = GenerateFile(DeploymentForm.GameRoot(folder), locale);
                    message = "已生成，未安装。 / Generated, not installed.\r\n" + path;
                }
                catch (Exception ex) { message = "生成失败 / Generation failed\r\n" + ex.Message; }
                try
                {
                    BeginInvoke(new Action(delegate
                    {
                        result.Text = message;
                        busy = false;
                        UpdateActions();
                    }));
                }
                catch (InvalidOperationException) { }
            });
        }

        internal static string FailureHint(string response)
        {
            var match = System.Text.RegularExpressions.Regex.Match(response, @"\AERROR: \[([A-Z_]+)\]");
            switch (match.Groups[1].Value)
            {
                case "GAME_DATA": return "请确认游戏根目录 / Check game folder.";
                case "INDEX_CHANGED": return "资源索引已变化 / Resource index changed.";
                case "ARCHIVE_INVALID": return "游戏资源异常 / Invalid game archive.";
                case "TABLE_MISSING": return "找不到语言表 / Language table missing.";
                case "TABLE_CHANGED": return "语言表已变化 / Language table changed.";
                case "CUE_CHANGED": return "开场字幕行已变化 / Opening subtitle changed.";
                case "CONFLICT": return "字幕补丁冲突 / Subtitle patch conflict.";
                case "PATCH_INVALID": return "补丁校验失败 / Patch verification failed.";
                case "OUTPUT_ERROR": return "无法写入补丁 / Cannot write patch.";
                default: return "";
            }
        }

        private string GenerateFile(string folder, string locale)
        {
            string script = Path.Combine(tools, "intro-subtitles.py");
            if (!File.Exists(script)) throw new FileNotFoundException("缺少脚本 / Missing script: " + script);
            string output = Path.Combine(Path.GetDirectoryName(tools), "output");
            if (output.StartsWith(folder + "\\", StringComparison.OrdinalIgnoreCase) ||
                output.Equals(folder, StringComparison.OrdinalIgnoreCase))
                throw new IOException("请将工具移出游戏目录。 / Move the tool outside the game folder.");
            for (var d = new DirectoryInfo(output); d != null; d = d.Parent)
                if (d.Exists && (d.Attributes & FileAttributes.ReparsePoint) != 0)
                    throw new IOException("输出路径包含目录链接。 / Linked output folder is not supported.");
            string target = Path.Combine(output, "intro-subtitles-" + locale + "-" + Guid.NewGuid().ToString("N"));
            List<DepInfo> deps = DepsForm.QueryDeps(Path.Combine(tools, "deps.ps1"));
            DepInfo python = deps == null ? null : deps.Find(delegate(DepInfo d) { return d.Id == "python" && d.Installed; });
            if (python == null || !File.Exists(python.Path))
                throw new IOException("未找到 Python 3.8+，请打开依赖检查。 / Python 3.8+ unavailable. Check dependencies.");
            string args = "-B \"" + script + "\" --game-dir \"" + folder + "\" --language " + locale + " --out-dir \"" + target + "\"";
            var start = new ProcessStartInfo(python.Path, args) {
                UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true,
                RedirectStandardOutput = true, RedirectStandardError = true,
                StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8
            };
            start.EnvironmentVariables["PYTHONIOENCODING"] = "utf-8";
            int code;
            string response = DeploymentForm.RunCaptured(start, out code).Trim();
            string hint = FailureHint(response);
            if (code != 0 && hint.Length != 0) throw new IOException(hint + "\r\n" + response);
            string path = Path.Combine(target, PatchName);
            if (code != 0 || response != "HD2_INTRO_SUBTITLES|OK|" + locale + "|" + PatchName ||
                !File.Exists(path) || new FileInfo(path).Length == 0)
                throw new IOException("无法确认补丁 / Patch not confirmed (exit " + code + ")\r\n" + response);
            return path;
        }
    }

    internal sealed class CacheStats
    {
        internal long FfmpegCount, FfmpegBytes, Bk2Count, Bk2Bytes, LimitGiB, RemovedCount, RemovedBytes, SkippedCount;

        internal static bool TryParse(string line, out CacheStats stats)
        {
            stats = null;
            if (line == null) return false;
            string[] fields = line.TrimEnd('\r', '\n').Split('|');
            if (fields.Length != 9 || fields[0] != "HD2_CACHE_STATS") return false;
            long[] values = new long[8];
            for (int i = 0; i < values.Length; i++)
            {
                string field = fields[i + 1];
                foreach (char digit in field)
                    if (digit < '0' || digit > '9') return false;
                if (!long.TryParse(field, NumberStyles.None, CultureInfo.InvariantCulture, out values[i]))
                    return false;
            }
            if (values[4] > 1024) return false;
            stats = new CacheStats
            {
                FfmpegCount = values[0], FfmpegBytes = values[1], Bk2Count = values[2], Bk2Bytes = values[3],
                LimitGiB = values[4], RemovedCount = values[5], RemovedBytes = values[6], SkippedCount = values[7]
            };
            return true;
        }

        internal static string FormatBytes(decimal bytes)
        {
            string[] units = { "B", "KiB", "MiB", "GiB", "TiB" };
            int i = 0;
            while (bytes >= 1024 && i < units.Length - 1)
            {
                bytes /= 1024;
                i++;
            }
            return bytes.ToString(i == 0 ? "0" : "0.##", CultureInfo.CurrentCulture) + " " + units[i];
        }
    }

    internal static class CacheControl
    {
        internal static ProcessStartInfo PowerShellStartInfo(string arguments)
        {
            Encoding encoding = MainForm.ConsoleEncoding();
            return new ProcessStartInfo("powershell.exe", arguments)
            {
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
                StandardOutputEncoding = encoding, StandardErrorEncoding = encoding
            };
        }

        internal static void RunAsync(Control owner, string path, string command, Action<CacheStats, string> finished)
        {
            System.Threading.ThreadPool.QueueUserWorkItem(delegate
            {
                CacheStats stats = null;
                string error = null;
                try
                {
                    string arguments = "-NoProfile -ExecutionPolicy Bypass -File \"" + path + "\" -Action " + command;
                    using (Process child = new Process())
                    {
                        child.StartInfo = PowerShellStartInfo(arguments);
                        StringBuilder stderr = new StringBuilder();
                        child.ErrorDataReceived += delegate(object sender, DataReceivedEventArgs e)
                        {
                            if (e.Data != null) stderr.AppendLine(e.Data);
                        };
                        if (!child.Start()) throw new InvalidOperationException("PowerShell 未启动。");
                        child.StandardInput.Close();
                        child.BeginErrorReadLine();
                        string output = child.StandardOutput.ReadToEnd();
                        child.WaitForExit();
                        if (child.ExitCode != 0)
                        {
                            error = "缓存命令退出码 " + child.ExitCode + "。";
                            string detail = stderr.ToString().Trim();
                            if (detail.Length != 0) error += "\r\n" + detail;
                        }
                        else if (!CacheStats.TryParse(output, out stats)) error = "缓存命令返回的统计格式无效。";
                    }
                }
                catch (Exception ex) { error = ex.Message; }
                try { owner.BeginInvoke(new Action(delegate { finished(stats, error); })); }
                catch (InvalidOperationException) { }
            });
        }
    }

    internal sealed class CacheForm : Form
    {
        private readonly string scriptPath;
        private readonly Label lblFfmpeg;
        private readonly Label lblBk2;
        private readonly Label lblResult;
        private readonly NumericUpDown numLimit;
        private readonly Button btnRefresh;
        private readonly Button btnSaveLimit;
        private readonly Button btnClearFfmpeg;
        private readonly Button btnClearBk2;
        private readonly Button btnClearAll;
        private CacheStats stats;
        private bool busy;

        internal CacheForm(string cacheScriptPath)
        {
            scriptPath = cacheScriptPath;
            Text = "管理视频缓存";
            Font = SystemFonts.MessageBoxFont;
            StartPosition = FormStartPosition.CenterParent;
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = MinimizeBox = false;
            ShowInTaskbar = false;
            ClientSize = new Size(520, 245);

            lblFfmpeg = AddLabel("FFmpeg 缓存：待查询", 14, 17);
            lblBk2 = AddLabel("BK2 缓存：待查询", 14, 52);
            btnClearFfmpeg = AddButton("清理 FFmpeg", 392, 11, delegate { Clear("FFmpeg"); });
            btnClearBk2 = AddButton("清理 BK2", 392, 46, delegate { Clear("BK2"); });
            AddLabel("总容量上限（GiB，0 为不限）", 14, 98);
            numLimit = new NumericUpDown();
            numLimit.Location = new Point(224, 95);
            numLimit.Width = 76;
            numLimit.Maximum = 1024;
            Controls.Add(numLimit);
            btnSaveLimit = AddButton("保存上限", 392, 90, ApplyLimit);
            AddLabel("超出上限时，按写入时间优先删除较旧的缓存条目。", 14, 130);
            lblResult = AddLabel("", 14, 161);
            btnRefresh = AddButton("刷新", 14, 199, delegate { Run("Stats"); });
            btnClearAll = AddButton("清理全部", 140, 199, delegate { Clear("All"); });
            Button close = AddButton("关闭", 392, 199, Close);
            CancelButton = close;
            FormClosing += delegate(object sender, FormClosingEventArgs e) { if (busy) e.Cancel = true; };
            DpiLayout.Apply(this);
            Shown += delegate { Run("Stats"); };
            UpdateButtons();
        }

        private Label AddLabel(string text, int x, int y)
        {
            Label label = new Label { Text = text, Location = new Point(x, y), AutoSize = true };
            Controls.Add(label);
            return label;
        }

        private Button AddButton(string text, int x, int y, Action clicked)
        {
            Button button = new Button { Text = text, Location = new Point(x, y), Size = new Size(114, 30) };
            button.Click += delegate { clicked(); };
            Controls.Add(button);
            return button;
        }

        private void UpdateButtons()
        {
            bool ready = !busy && stats != null;
            btnRefresh.Enabled = !busy;
            btnSaveLimit.Enabled = numLimit.Enabled = ready;
            btnClearFfmpeg.Enabled = ready && stats.FfmpegCount != 0;
            btnClearBk2.Enabled = ready && stats.Bk2Count != 0;
            btnClearAll.Enabled = btnClearFfmpeg.Enabled || btnClearBk2.Enabled;
        }

        private static string Describe(decimal count, decimal bytes)
        {
            return count + " 项，" + CacheStats.FormatBytes(bytes);
        }

        private void Clear(string stage)
        {
            if (busy || stats == null) return;
            decimal count = 0, bytes = 0;
            if (stage != "BK2") { count += stats.FfmpegCount; bytes += stats.FfmpegBytes; }
            if (stage != "FFmpeg") { count += stats.Bk2Count; bytes += stats.Bk2Bytes; }
            string scope = stage == "All" ? "全部视频缓存" : stage + " 缓存";
            if (Confirm("清理" + scope + "？当前统计为 " + Describe(count, bytes) + "。"))
                Run("Clear -Stage " + stage);
        }

        private void ApplyLimit()
        {
            if (busy || stats == null || numLimit.Value == stats.LimitGiB) return;
            int limit = (int)numLimit.Value;
            if (limit > 0 && (stats.LimitGiB == 0 || limit < stats.LimitGiB) &&
                !Confirm("将总容量上限设为 " + limit + " GiB？当前占用 " +
                    CacheStats.FormatBytes((decimal)stats.FfmpegBytes + stats.Bk2Bytes) +
                    "。超出上限时会按写入时间优先删除较旧条目。")) return;
            Run("SetLimit -LimitGiB " + limit.ToString(CultureInfo.InvariantCulture));
        }

        private bool Confirm(string message)
        {
            return MessageBox.Show(this, message, "确认缓存操作", MessageBoxButtons.YesNo,
                MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) == DialogResult.Yes;
        }

        private void Run(string command)
        {
            if (busy) return;
            busy = true;
            lblResult.Text = "正在处理缓存…";
            UpdateButtons();
            CacheControl.RunAsync(this, scriptPath, command, delegate(CacheStats result, string error)
            {
                busy = false;
                stats = result;
                UpdateButtons();
                if (result == null)
                {
                    lblFfmpeg.Text = "FFmpeg 缓存：未知";
                    lblBk2.Text = "BK2 缓存：未知";
                    lblResult.Text = "操作失败，请刷新确认当前状态。";
                    MessageBox.Show(this, error ?? lblResult.Text, "缓存操作失败", MessageBoxButtons.OK, MessageBoxIcon.Error);
                    return;
                }
                lblFfmpeg.Text = "FFmpeg 缓存：" + Describe(result.FfmpegCount, result.FfmpegBytes);
                lblBk2.Text = "BK2 缓存：" + Describe(result.Bk2Count, result.Bk2Bytes);
                numLimit.Value = result.LimitGiB;
                lblResult.Text = command == "Stats" ? "统计已刷新。" :
                    (command.StartsWith("SetLimit ", StringComparison.Ordinal) ? "容量上限已保存。" : "") +
                    "已删除 " + Describe(result.RemovedCount, result.RemovedBytes) + "。";
                if (result.SkippedCount != 0) lblResult.Text += "跳过 " + result.SkippedCount + " 项。";
            });
        }
    }

    /// <summary>One dependency as reported by tools\deps.ps1.</summary>
    public class DepInfo
    {
        public string Id = "";
        public string Name = "";
        public bool Installed;
        public bool Auto;
        public string Condition = "";
        public string Note = "";
        public string Url = "";
        public string Path = "";
        public string[] Sources = new string[0];
        public string RadVersion = "unknown";
        public string RadStatus = "UNTESTED";
    }

    /// <summary>
    /// Dependency panel. Detection, mirror probing and downloading are all performed by
    /// tools\deps.ps1; this window only renders the result and asks the user before any
    /// download happens.
    /// </summary>
    public class DepsForm : Form
    {
        private DataGridView grid;
        private TextBox txtLog;
        private Button btnTest;
        private Button btnDownload;
        private Button btnRefresh;
        private Button btnClose;
        private Label lblRoot;
        private Label lblDetail;

        private readonly string depsScript;
        private readonly string projectRoot;
        private Process proc;
        private List<DepInfo> deps = new List<DepInfo>();
        private string depsRoot = "";
        private const int CheckTimeoutMs = 30000;
        private readonly CancellationTokenSource checks = new CancellationTokenSource();
        private bool busy;

        public DepsForm(string depsScriptPath, string projectRootDir)
        {
            depsScript = depsScriptPath;
            projectRoot = projectRootDir;

            Text = "依赖检查 - hd2-intro-modder";
            ClientSize = new Size(880, 640);
            MinimumSize = new Size(760, 520);
            StartPosition = FormStartPosition.CenterParent;
            Font = SystemFonts.MessageBoxFont;
            ShowInTaskbar = false;

            Label l1 = new Label();
            l1.Text = "下载 RAD 前请保留可用版本。兼容性以生成时的实际预检为准。\r\n"
                + "勾选可代下载的依赖并确认后，程序会下载到下方目录，解压前校验 SHA256。";
            l1.Location = new Point(14, 12);
            l1.Size = new Size(852, 40);
            l1.Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right;
            Controls.Add(l1);

            lblRoot = new Label();
            lblRoot.Text = "下载目录：检测中...";
            lblRoot.Location = new Point(14, 52);
            lblRoot.Size = new Size(852, 22);
            lblRoot.Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right;
            lblRoot.AutoEllipsis = true;
            lblRoot.UseMnemonic = false;
            lblRoot.ForeColor = SystemColors.GrayText;
            Controls.Add(lblRoot);

            grid = new DataGridView();
            grid.Location = new Point(14, 76);
            grid.Size = new Size(852, 230);
            grid.Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right;
            grid.AllowUserToAddRows = false;
            grid.AllowUserToDeleteRows = false;
            grid.AllowUserToResizeRows = false;
            grid.RowHeadersVisible = false;
            grid.SelectionMode = DataGridViewSelectionMode.FullRowSelect;
            grid.MultiSelect = false;
            grid.BackgroundColor = SystemColors.Window;
            grid.EditMode = DataGridViewEditMode.EditOnKeystrokeOrF2;
            // Cell text used to be clipped to "4304..." (a full URL, or "官网 可达 000 · 4304ms").
            // Wrap it and let the row grow taller instead of truncating, and let the address
            // column absorb horizontal resizing so the table tracks the window width.
            grid.AutoSizeRowsMode = DataGridViewAutoSizeRowsMode.AllCells;
            grid.DefaultCellStyle.WrapMode = DataGridViewTriState.True;
            grid.ShowCellToolTips = true;
            grid.SelectionChanged += delegate { ShowDetail(); };

            DataGridViewTextBoxColumn cName = new DataGridViewTextBoxColumn();
            cName.Name = "name";
            cName.HeaderText = "依赖";
            cName.Width = 190;
            cName.ReadOnly = true;
            grid.Columns.Add(cName);

            DataGridViewTextBoxColumn cState = new DataGridViewTextBoxColumn();
            cState.Name = "state";
            cState.HeaderText = "状态";
            cState.Width = 104;
            cState.ReadOnly = true;
            grid.Columns.Add(cState);

            DataGridViewCheckBoxColumn cPick = new DataGridViewCheckBoxColumn();
            cPick.Name = "pick";
            cPick.HeaderText = "下载";
            cPick.Width = 45;
            grid.Columns.Add(cPick);

            DataGridViewTextBoxColumn cUrl = new DataGridViewTextBoxColumn();
            cUrl.Name = "url";
            cUrl.HeaderText = "首选下载地址（从清单选择）";
            // Fill so this column takes (or gives back) every pixel the window gains or loses;
            // the other columns keep fixed widths.
            cUrl.AutoSizeMode = DataGridViewAutoSizeColumnMode.Fill;
            cUrl.FillWeight = 100;
            cUrl.MinimumWidth = 180;
            grid.Columns.Add(cUrl);

            DataGridViewTextBoxColumn cReach = new DataGridViewTextBoxColumn();
            cReach.Name = "reach";
            cReach.HeaderText = "源可达性";
            cReach.Width = 140;
            cReach.ReadOnly = true;
            grid.Columns.Add(cReach);

            Controls.Add(grid);

            btnTest = new Button();
            btnTest.Text = "检测下载源";
            btnTest.Location = new Point(14, 314);
            btnTest.Size = new Size(120, 30);
            btnTest.Click += delegate { RunTestSources(); };
            Controls.Add(btnTest);

            btnDownload = new Button();
            btnDownload.Text = "下载所选...";
            btnDownload.Location = new Point(144, 314);
            btnDownload.Size = new Size(120, 30);
            btnDownload.Click += delegate { RunDownload(); };
            Controls.Add(btnDownload);

            btnRefresh = new Button();
            btnRefresh.Text = "刷新";
            btnRefresh.Location = new Point(274, 314);
            btnRefresh.Size = new Size(90, 30);
            btnRefresh.Click += delegate { RunCheck(); };
            Controls.Add(btnRefresh);

            btnClose = new Button();
            btnClose.Text = "关闭";
            btnClose.Location = new Point(776, 314);
            btnClose.Size = new Size(90, 30);
            btnClose.Anchor = AnchorStyles.Top | AnchorStyles.Right;
            btnClose.Click += delegate { Close(); };
            Controls.Add(btnClose);

            // The detail text length varies a lot (a long Wwise sentence plus a full install
            // path), so its height is computed from the wrapped text and the log pane below
            // follows it - see ReflowDetail().
            lblDetail = new Label();
            lblDetail.Location = new Point(14, 352);
            lblDetail.Size = new Size(852, 34);
            lblDetail.Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right;
            lblDetail.ForeColor = SystemColors.GrayText;
            lblDetail.Text = "";
            lblDetail.UseMnemonic = false;
            Controls.Add(lblDetail);

            txtLog = new TextBox();
            txtLog.Location = new Point(14, 394);
            txtLog.Size = new Size(852, 232);
            // Height is driven by ReflowDetail(), so no Bottom anchor here.
            txtLog.Anchor = AnchorStyles.Top | AnchorStyles.Left | AnchorStyles.Right;
            txtLog.Multiline = true;
            txtLog.ReadOnly = true;
            txtLog.ScrollBars = ScrollBars.Both;
            txtLog.WordWrap = false;
            txtLog.BackColor = Color.FromArgb(20, 20, 20);
            txtLog.ForeColor = Color.Gainsboro;
            txtLog.Font = new Font("Consolas", 9F);
            Controls.Add(txtLog);

            FormClosing += OnFormClosing;
            DpiLayout.Apply(this);
            Resize += delegate { ReflowDetail(); };
            Load += delegate { RunCheck(); };
            // Only stop the download once closing is final. Dispose may also run directly.
            FormClosed += delegate { StopHelpers(); };
            Disposed += delegate { StopHelpers(); checks.Dispose(); };
        }

        /// <summary>
        /// Sizes the detail label to the wrapped height of its text and pushes the log pane
        /// down accordingly. Long entries (Wwise + a deep install path) used to be clipped.
        /// </summary>
        private void ReflowDetail()
        {
            string t = lblDetail.Text;
            if (t == null) t = "";
            int w = Math.Max(160, lblDetail.Width);
            int want;
            if (t.Length == 0)
            {
                want = 32;
            }
            else
            {
                // Measure without NoPadding: Label rendering needs at least the padded
                // height, and under-measuring here is exactly what clipped the Wwise text.
                Size sz = TextRenderer.MeasureText(t, lblDetail.Font, new Size(w, 4000),
                    TextFormatFlags.WordBreak);
                want = Math.Max(32, sz.Height + 8);
            }
            if (want != lblDetail.Height) lblDetail.Height = want;

            int logTop = lblDetail.Bottom + 8;
            int logHeight = Math.Max(ClientSize.Height, AutoScrollMinSize.Height) - logTop - 14;
            if (logHeight < 70) logHeight = 70;
            txtLog.Location = new Point(txtLog.Left, logTop);
            txtLog.Size = new Size(txtLog.Width, logHeight);
        }

        private void OnFormClosing(object sender, FormClosingEventArgs e)
        {
            if (proc == null || proc.HasExited) return;
            DialogResult r = MessageBox.Show(this,
                "依赖下载仍在进行。强行关闭会中断下载，可能需要重试。确定关闭吗？",
                "下载进行中", MessageBoxButtons.YesNo, MessageBoxIcon.Warning);
            if (r != DialogResult.Yes) e.Cancel = true;
        }

        private void StopHelpers()
        {
            if (!checks.IsCancellationRequested) checks.Cancel();
            StopDownload();
        }

        private void StopDownload()
        {
            Process child = proc;
            if (child == null) return;
            proc = null;
            StopProcess(child);
            child.Dispose();
        }

        // ------------------------------------------------------------ ps helpers

        private static string PsArguments(string script, string tail)
        {
            return "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + script + "\" " + tail;
        }

        // Called only on worker threads. Bound the process AND pipe drain: a descendant
        // can hold an inherited handle open after PowerShell itself exits.
        private static string[] RunSync(string script, string tail, int timeoutMs, CancellationToken cancel)
        {
            cancel.ThrowIfCancellationRequested();
            var start = CacheControl.PowerShellStartInfo(PsArguments(script, tail));
            start.FileName = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            using (var child = new Process { StartInfo = start })
            {
                child.Start();
                try
                {
                    using (cancel.Register(() => StopProcess(child)))
                    {
                        cancel.ThrowIfCancellationRequested();
                        var timer = Stopwatch.StartNew();
                        child.StandardInput.Close();
                        var output = child.StandardOutput.ReadToEndAsync();
                        var errors = child.StandardError.ReadToEndAsync();
                        if (!child.WaitForExit(timeoutMs) || !Task.WaitAll(new Task[] { output, errors },
                            Math.Max(0, timeoutMs - (int)timer.ElapsedMilliseconds), cancel))
                            throw new TimeoutException("检测超时 / Check timed out");
                        cancel.ThrowIfCancellationRequested();
                        if (child.ExitCode != 0)
                        {
                            string detail = errors.Result.Trim();
                            if (detail.Length > 500) detail = detail.Substring(0, 500) + "...";
                            throw new IOException("PowerShell exit " + child.ExitCode + " " + detail);
                        }
                        return output.Result.Split(new char[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
                    }
                }
                finally { StopProcess(child); }
            }
        }

        private static void StopProcess(Process child)
        {
            try { if (!child.HasExited) child.Kill(); }
            catch (InvalidOperationException) { }
            catch (System.ComponentModel.Win32Exception) { } // Exited between HasExited and Kill.
        }

        private static List<DepInfo> ReadCheck(string script, string[] roots, int timeoutMs, CancellationToken cancel)
        {
            return ParseDeps(RunSync(script, "-Check -Lines", timeoutMs, cancel), roots);
        }

        public static List<DepInfo> QueryDeps(string depsScriptPath)
        {
            try { return ReadCheck(depsScriptPath, new string[2], CheckTimeoutMs, CancellationToken.None); }
            catch (Exception) { return null; }
        }

        private static Dictionary<string, string> ParseFields(string line)
        {
            Dictionary<string, string> d = new Dictionary<string, string>();
            string[] parts = line.Split('|');
            for (int i = 1; i < parts.Length; i++)
            {
                int eq = parts[i].IndexOf('=');
                if (eq > 0) d[parts[i].Substring(0, eq)] = parts[i].Substring(eq + 1);
            }
            return d;
        }

        private static string Field(Dictionary<string, string> f, string key)
        {
            return f.ContainsKey(key) ? f[key] : null;
        }

        // Redirected Windows PowerShell text can lose characters outside the code page.
        // Only fall back to legacy text when the helper omitted the encoded field.
        private static string ReadPath(Dictionary<string, string> fields, string key)
        {
            string encoded = Field(fields, key + "64");
            if (encoded == null) return Field(fields, key) ?? "";
            try { return new UTF8Encoding(false, true).GetString(Convert.FromBase64String(encoded)); }
            catch (FormatException) { return ""; }
            catch (DecoderFallbackException) { return ""; }
        }

        /// <summary>Maps one DEP| line onto a DepInfo. Absent fields keep their defaults.</summary>
        private static DepInfo ParseDepLine(string line)
        {
            Dictionary<string, string> f = ParseFields(line);
            if (Field(f, "installed") != "0" && Field(f, "installed") != "1")
                throw new InvalidDataException("依赖状态无效 / Invalid dependency status");
            DepInfo d = new DepInfo();
            d.Id = Field(f, "id") ?? "";
            d.Name = Field(f, "name") ?? "";
            d.Installed = Field(f, "installed") == "1";
            d.Auto = Field(f, "auto") == "1";
            d.Condition = Field(f, "condition") ?? "";
            d.Note = Field(f, "note") ?? "";
            d.Url = Field(f, "url") ?? "";
            d.Path = ReadPath(f, "path");
            if (f.ContainsKey("path64") && d.Path.Length == 0) d.Installed = false;
            if (d.Id == "radvideo64" && d.Installed)
            {
                string version = Field(f, "radVersion") ?? "";
                if (System.Text.RegularExpressions.Regex.IsMatch(version,
                    @"\A[0-9]{4}\.(?:0[1-9]|1[0-2])(?:\.[0-9]{1,5}){0,2}\z"))
                {
                    d.RadVersion = version;
                    string status = Field(f, "radStatus");
                    if (status == "VERIFIED" || status == "EXTENDED" || status == "INCOMPATIBLE") d.RadStatus = status;
                }
            }
            string sources = Field(f, "sources");
            if (sources != null && sources.Length > 0) d.Sources = sources.Split(';');
            return d;
        }

        /// <summary>Fills the CHECK| line's root/game-dir slots.</summary>
        private static void ParseCheckLine(string line, string[] rootOut)
        {
            Dictionary<string, string> f = ParseFields(line);
            string gameDir = Field(f, "gameDir");
            rootOut[0] = ReadPath(f, "depsRoot");
            if (gameDir != null && rootOut.Length > 1) rootOut[1] = gameDir;
        }

        private static List<DepInfo> ParseDeps(string[] lines, string[] rootOut)
        {
            // Require the whole checklist before publishing any row or download path.
            var expected = new HashSet<string> { "radvideo64", "python", "ffmpeg", "wwise", "binkdll" };
            var list = new List<DepInfo>();
            if (lines.Length != expected.Count + 1 || !lines[0].StartsWith("CHECK|", StringComparison.Ordinal))
                throw new InvalidDataException("依赖清单不完整 / Incomplete dependency list");
            ParseCheckLine(lines[0], rootOut);
            for (int i = 1; i < lines.Length; ++i)
            {
                DepInfo d = ParseDepLine(lines[i]);
                if (!lines[i].StartsWith("DEP|", StringComparison.Ordinal) || !expected.Remove(d.Id)
                    || (d.Installed && String.IsNullOrWhiteSpace(d.Path)))
                    throw new InvalidDataException("依赖清单无效 / Invalid dependency list");
                list.Add(d);
            }
            return list;
        }

        // ------------------------------------------------------------ localized text
        // deps.ps1 is pure ASCII on purpose; the Chinese wording lives here, keyed by id.

        private static string ZhName(string id)
        {
            switch (id)
            {
                case "radvideo64": return "RAD Video Tools（编码器）";
                case "python": return "Python 3.8+（打包）";
                case "ffmpeg": return "ffmpeg + ffprobe（分辨率）";
                case "wwise": return "Wwise（音频转 wem）";
                case "binkdll": return "bink2w64.dll（游戏自带）";
            }
            return id;
        }

        private static string ZhCondition(string id)
        {
            switch (id)
            {
                case "python": return "必需：使用 Python 3.8+ 打包 patch 容器。免安装版即可，本项目脚本只用标准库。";
                case "ffmpeg": return "必需，用于读取视频信息、调整画面比例和帧率，并从源文件提取音轨。";
                case "wwise": return "必需：把视频音轨转成游戏读取的 .wem。若你已有现成 wem，可用「现成 wem」栏跳过。";
                case "binkdll": return "打包前用于逐帧验证视频。RAD 扩展格式必须使用此 DLL，自备 WEM 也不能跳过验证。";
            }
            return "";
        }

        private static string ZhNote(string id, string installedPath)
        {
            switch (id)
            {
                case "radvideo64":
                    return "请保留可用版本。需手动安装，安装后点「刷新」。";
                case "python":
                    return "可代下载：官方免安装版（约 11 MB），解压即用，不写注册表。";
                case "ffmpeg":
                    return "可代下载：官方发行包（约 80~150 MB），解压后用它的 bin 目录，不装进系统。";
                case "wwise":
                    return "需要注册 Audiokinetic 账号后经 Wwise Launcher 安装，无法代下载。";
                case "binkdll":
                    return "商业 DLL，本项目不分发。脚本会自动读取你的《绝地潜兵 2》安装目录。";
            }
            return "";
        }

        private static string ZhState(DepInfo d)
        {
            if (d.Id == "radvideo64" && d.Installed)
            {
                if (d.RadStatus == "INCOMPATIBLE") return "已测不兼容";
                if (d.RadStatus == "VERIFIED") return "已测兼容";
                if (d.RadStatus == "EXTENDED") return "扩展格式";
                return "待预检";
            }
            if (d.Installed) return "已安装";
            return d.Auto ? "缺失" : "缺失(需手动)";
        }

        internal static string RadSummary(DepInfo rad)
        {
            if (rad == null || !rad.Installed) return "未找到 RAD 编码器。安装后仍需预检。";
            string version = rad.RadVersion == "unknown" ? "版本未知" : rad.RadVersion;
            string summary = "RAD " + version + " · " + ZhState(rad) + "。";
            if (rad.RadStatus == "EXTENDED")
                summary += "须用游戏的 bink2w64.dll 逐帧验证，自备 WEM 也不例外。";
            return summary + "生成时以实际预检为准。";
        }

        // ------------------------------------------------------------ actions

        private void SetBusy(bool value)
        {
            busy = value;
            btnRefresh.Enabled = !busy;
            btnTest.Enabled = !busy && deps.Count != 0;
            btnDownload.Enabled = !busy && depsRoot.Length != 0;
            grid.Enabled = !busy;
        }

        private void ResetCheck(string message)
        {
            deps.Clear();
            depsRoot = "";
            grid.Rows.Clear();
            lblDetail.Text = "";
            ReflowDetail();
            lblRoot.Text = message;
        }

        private void RunCheck()
        {
            RunQuery(false, CheckTimeoutMs);
        }

        private void RunQuery(bool probe, int timeoutMs)
        {
            if (busy) return;
            SetBusy(true);
            if (probe)
            {
                foreach (DataGridViewRow row in grid.Rows) row.Cells["reach"].Value = "";
                LogLine("$ deps.ps1 -TestSources -Lines （每个地址最多等待 25 秒）");
            }
            else
            {
                ResetCheck("正在检测依赖…");
                LogLine("$ deps.ps1 -Check -Lines");
            }

            CancellationToken cancel = checks.Token;
            System.Threading.ThreadPool.QueueUserWorkItem(delegate
            {
                Action apply;
                try
                {
                    if (probe)
                    {
                        string[] lines = RunSync(depsScript, "-TestSources -Lines", timeoutMs, cancel);
                        apply = delegate { ShowProbes(lines); };
                    }
                    else
                    {
                        var roots = new string[2];
                        var list = ReadCheck(depsScript, roots, timeoutMs, cancel);
                        apply = delegate { ShowCheck(list, roots); };
                    }
                }
                catch (Exception ex) { apply = delegate { ReportFailure(probe, ex); }; }
                if (cancel.IsCancellationRequested) return;
                try
                {
                    BeginInvoke(new Action(delegate
                    {
                        if (IsDisposed || cancel.IsCancellationRequested) return;
                        try { apply(); }
                        catch (Exception ex) { ReportFailure(probe, ex); }
                        finally { SetBusy(false); }
                    }));
                }
                catch (InvalidOperationException) { } // Closed before the query finished.
            });
        }

        private void ReportFailure(bool probe, Exception ex)
        {
            if (!probe) ResetCheck("依赖检测失败，请刷新重试。 / Dependency check failed.");
            LogLine((probe ? "[ERROR] 下载源检测失败 / Probe failed: " : "[ERROR] 依赖检测失败 / Check failed: ") + ex.Message);
        }

        private void ShowCheck(List<DepInfo> list, string[] roots)
        {
            deps = list;
            depsRoot = ValidateDownloadRoot(roots[0]);
            lblRoot.Text = depsRoot.Length == 0 ? "下载目录不可用，请刷新依赖检查。 / Refresh the dependency check."
                : "下载目录：" + depsRoot + (String.IsNullOrEmpty(roots[1]) ? "" : "    （已定位游戏：" + roots[1] + "）");
            FillGrid();
            int missing = deps.FindAll(d => !d.Installed).Count;
            string summary = missing == 0 ? "已找到全部依赖。" : ("有 " + missing + " 项依赖缺失。");
            LogLine(summary + " " + RadSummary(deps.Find(d => d.Id == "radvideo64")));
        }

        private void FillGrid()
        {
            grid.Rows.Clear();
            foreach (DepInfo d in deps)
            {
                int idx = grid.Rows.Add();
                DataGridViewRow row = grid.Rows[idx];
                bool rad = d.Id == "radvideo64";
                string version = d.RadVersion == "unknown" ? "未知" : d.RadVersion;
                row.Cells["name"].Value = ZhName(d.Id) + (rad && d.Installed ? "\r\n文件版本 " + version : "");
                row.Cells["state"].Value = (rad && d.Installed ? "已安装\r\n" : "") + ZhState(d);
                row.Cells["state"].Style.ForeColor = !d.Installed || d.RadStatus == "INCOMPATIBLE" ? Color.Firebrick
                    : rad && d.RadStatus != "VERIFIED" ? Color.SaddleBrown : Color.ForestGreen;
                row.Cells["pick"].Value = false;
                row.Cells["pick"].ReadOnly = !d.Auto || d.Installed;
                string url = d.Url;
                if (d.Auto && d.Sources.Length > 0)
                {
                    var choices = new DataGridViewComboBoxCell();
                    choices.Items.AddRange(d.Sources);
                    row.Cells["url"] = choices;
                    url = d.Sources[0];
                }
                row.Cells["url"].Value = url.Length > 0 ? url : "（来自游戏本体，无需下载）";
                row.Cells["url"].ReadOnly = !d.Auto || d.Sources.Length < 2;
                row.Cells["reach"].Value = "";
                row.Tag = d;
            }
            if (grid.Rows.Count > 0) grid.Rows[0].Selected = true;
            ShowDetail();
        }

        private void ShowDetail()
        {
            if (grid.SelectedRows.Count == 0) { lblDetail.Text = ""; return; }
            DepInfo d = grid.SelectedRows[0].Tag as DepInfo;
            if (d == null) { lblDetail.Text = ""; return; }
            string s = d.Id == "radvideo64" ? RadSummary(d) : ZhCondition(d.Id);
            if (d.RadStatus == "INCOMPATIBLE")
                s += " 可改用来源可信、已测兼容的 2025.05 或 2026.06 构建。";
            if (d.Installed && d.Path.Length > 0) s = s + "\r\n已找到：" + d.Path;
            lblDetail.Text = s + "\r\n" + ZhNote(d.Id, d.Path);
            ReflowDetail();
        }

        /// <summary>Logs one SRC| probe line and records it under its dependency id.</summary>
        private void ReportProbe(string line, Dictionary<string, List<string>> byId,
                                 ref int ok, ref int fail)
        {
            Dictionary<string, string> f = ParseFields(line);
            string id = Field(f, "id") ?? "";
            bool isOk = Field(f, "ok") == "1";
            bool isDownload = Field(f, "kind") == "download";
            string txt = (isOk ? "可达 " : "不可达 ") + (Field(f, "http") ?? "?")
                + " · " + (Field(f, "ms") ?? "?") + "ms";
            if (isOk) ok++; else fail++;
            LogLine("  [" + id + "] " + (isDownload ? "下载源 " : "官网   ") + txt
                + "  " + (Field(f, "url") ?? ""));
            if (!byId.ContainsKey(id)) byId[id] = new List<string>();
            byId[id].Add((isDownload ? "" : "官网 ") + txt);
        }

        /// <summary>Paints the reachability column from the recorded probe results.</summary>
        private void ApplyReachability(Dictionary<string, List<string>> byId)
        {
            foreach (DataGridViewRow row in grid.Rows)
            {
                DepInfo d = row.Tag as DepInfo;
                if (d == null || !byId.ContainsKey(d.Id)) continue;
                row.Cells["reach"].Value = string.Join("\r\n", byId[d.Id].ToArray());
                row.Cells["reach"].Style.ForeColor = byId[d.Id].Exists(IsReachable) ? Color.ForestGreen : Color.Firebrick;
            }
        }

        private List<string> ProbeTargets()
        {
            var targets = new List<string>();
            foreach (DepInfo d in deps)
            {
                if (d.Auto && d.Sources.Length != 0)
                    foreach (string url in d.Sources) targets.Add(d.Id + "|download|" + url);
                else if (d.Url.Length != 0) targets.Add(d.Id + "|info|" + d.Url);
            }
            return targets;
        }

        private void RunTestSources()
        {
            // deps.ps1 probes each URL serially, with a 25-second curl deadline.
            RunQuery(true, CheckTimeoutMs + 25000 * ProbeTargets().Count);
        }

        private void ShowProbes(string[] lines)
        {
            var expected = ProbeTargets();
            if (expected.Count == 0 || lines.Length != expected.Count)
                throw new InvalidDataException("探测结果不完整 / Incomplete probe results");
            foreach (string line in lines)
            {
                var f = ParseFields(line);
                string key = Field(f, "id") + "|" + Field(f, "kind") + "|" + Field(f, "url");
                if (!line.StartsWith("SRC|", StringComparison.Ordinal) || !expected.Remove(key)
                    || (Field(f, "ok") != "1" && Field(f, "ok") != "0"))
                    throw new InvalidDataException("探测结果无效 / Invalid probe results");
            }
            int ok = 0, fail = 0;
            Dictionary<string, List<string>> byId = new Dictionary<string, List<string>>();
            foreach (string line in lines)
            {
                ReportProbe(line, byId, ref ok, ref fail);
            }
            ApplyReachability(byId);
            LogLine("探测完成：可达 " + ok + " 个，不可达 " + fail + " 个。");
            if (ok == 0 && fail > 0)
                LogLine("清单中的下载源均不可达，请检查网络或稍后重试。");
        }

        private string ValidateDownloadRoot(string value)
        {
            // Only accept the two destinations that a GUI check can return. A first
            // install may create the leaf directory, but its parent must exist.
            if (String.IsNullOrEmpty(value) || !System.Text.RegularExpressions.Regex.IsMatch(value, @"\A[A-Za-z]:\\"))
                return "";
            try
            {
                string path = value.TrimEnd('\\');
                string project = Path.Combine(projectRoot, "deps");
                string shared = Path.Combine(path.Substring(0, 3), "hd2-intro-modder-deps");
                if (!path.Equals(project, StringComparison.OrdinalIgnoreCase) &&
                    !path.Equals(shared, StringComparison.OrdinalIgnoreCase)) return "";
                var leaf = new DirectoryInfo(path);
                if (leaf.Parent == null || !leaf.Parent.Exists) return "";
                for (var part = leaf; part != null; part = part.Parent)
                {
                    FileAttributes attributes;
                    try { attributes = File.GetAttributes(part.FullName); }
                    catch (FileNotFoundException) { if (part == leaf) continue; return ""; }
                    catch (DirectoryNotFoundException) { if (part == leaf) continue; return ""; }
                    if ((attributes & (FileAttributes.ReparsePoint | FileAttributes.Directory)) != FileAttributes.Directory)
                        return "";
                }
                return path;
            }
            catch (Exception) { return ""; }
        }

        private static string DownloadArguments(string root, string which, string sources)
        {
            return "-Download -Which " + which + " -Source \"" + sources + "\" -DepsRoot \"" + root + "\"";
        }

        private void RunDownload()
        {
            string confirmedRoot = ValidateDownloadRoot(depsRoot);
            if (confirmedRoot.Length == 0)
            {
                MessageBox.Show(this, "下载目录未知或不可用，请先刷新依赖检查。\r\nRefresh the dependency check before downloading.",
                    "无法下载 / Download unavailable", MessageBoxButtons.OK, MessageBoxIcon.Warning);
                return;
            }
            List<DepInfo> picked = new List<DepInfo>();
            List<string> urls = new List<string>();
            foreach (DataGridViewRow row in grid.Rows)
            {
                DepInfo d = row.Tag as DepInfo;
                if (d == null || !d.Auto || d.Installed) continue;
                object v = row.Cells["pick"].Value;
                if (v is bool && (bool)v)
                {
                    picked.Add(d);
                    object u = row.Cells["url"].Value;
                    urls.Add(u == null ? "" : u.ToString().Trim());
                }
            }
            if (picked.Count == 0)
            {
                MessageBox.Show(this, "请先勾选要下载的依赖。\r\n只有「缺失」且可代下载的项才能勾选。",
                    "未选择", MessageBoxButtons.OK, MessageBoxIcon.Information);
                return;
            }

            StringBuilder list = new StringBuilder();
            StringBuilder srcMap = new StringBuilder();   // "id=url;id=url" - never json; see deps.ps1
            for (int i = 0; i < picked.Count; i++)
            {
                string u = urls[i];
                if (u.Length == 0) u = picked[i].Url;
                list.Append("  - " + ZhName(picked[i].Id) + "\r\n      " + u + "\r\n");
                if (i > 0) srcMap.Append(";");
                srcMap.Append(picked[i].Id + "=" + u);
            }

            string msg = "即将下载以下依赖：\r\n\r\n" + list.ToString()
                + "\r\n保存位置：" + confirmedRoot + "\r\n\r\n"
                + "首选地址失败时会尝试清单内的其他来源。下载指定版本，校验 SHA256 后解压，不改注册表。\r\n\r\n"
                + "确认开始下载吗？";
            if (MessageBox.Show(this, msg, "确认下载依赖", MessageBoxButtons.YesNo, MessageBoxIcon.Question)
                != DialogResult.Yes) return;

            StringBuilder which = new StringBuilder();
            for (int i = 0; i < picked.Count; i++)
            {
                if (i > 0) which.Append(",");
                which.Append(picked[i].Id);
            }

            // -Source carries "id=url;id=url" (no inner quotes), which survives the
            // Windows command line intact.
            StartStream(DownloadArguments(confirmedRoot, which.ToString(), srcMap.ToString()));
        }

        private void StartStream(string tail)
        {
            if (proc != null) return;
            string arguments = PsArguments(depsScript, tail);
            ProcessStartInfo psi = new ProcessStartInfo("powershell.exe", arguments);
            psi.UseShellExecute = false;
            psi.CreateNoWindow = true;
            psi.RedirectStandardInput = true;
            psi.RedirectStandardOutput = true;
            psi.RedirectStandardError = true;
            Encoding enc = MainForm.ConsoleEncoding();
            psi.StandardOutputEncoding = enc;
            psi.StandardErrorEncoding = enc;

            LogLine("");
            LogLine("$ " + arguments);
            LogLine("");

            try
            {
                Process child = new Process();
                proc = child;
                child.StartInfo = psi;
                child.EnableRaisingEvents = true;
                int streams = 2;
                var drained = new TaskCompletionSource<bool>();
                DataReceivedEventHandler received = delegate(object s, DataReceivedEventArgs e)
                {
                    if (e.Data != null) PostDownload(child, delegate { LogLine(e.Data); });
                    else if (Interlocked.Decrement(ref streams) == 0) drained.TrySetResult(true);
                };
                child.OutputDataReceived += received;
                child.ErrorDataReceived += received;
                child.Exited += async delegate
                {
                    // Queue both streams' final lines before the result, but don't hang
                    // if a descendant inherited a pipe. HasExited can fire on the UI thread.
                    await Task.WhenAny(drained.Task, Task.Delay(2000)).ConfigureAwait(false);
                    PostDownload(child, delegate
                    {
                        int code = -1;
                        try { code = child.ExitCode; }
                        catch (InvalidOperationException) { }
                        catch (System.ComponentModel.Win32Exception) { }
                        StopDownload();
                        SetBusy(false);
                        LogLine("");
                        LogLine(code == 0 ? "下载流程结束，正在重新检测依赖。" : ("下载结束，退出码 " + code + "。"));
                        RunCheck();
                    });
                };
                child.Start();
                try { child.StandardInput.Close(); } catch { }
                child.BeginOutputReadLine();
                child.BeginErrorReadLine();
                SetBusy(true);
            }
            catch (Exception ex)
            {
                LogLine("[ERROR] 无法启动 PowerShell: " + ex.Message);
                StopDownload();
                SetBusy(false);
            }
        }

        // The form can close both before posting and while a callback is queued.
        // Only the UI thread owns proc and can decide whether this child is still current.
        private void PostDownload(Process child, Action update)
        {
            try
            {
                BeginInvoke(new Action(delegate
                {
                    if (Disposing || IsDisposed || proc != child) return;
                    update();
                }));
            }
            catch (InvalidOperationException) { } // Window handle already gone.
        }

        /// <summary>
        /// True when a probe line reports a reachable source. Kept as its own method because
        /// "不可达" contains "可达" as a substring, so the negative case must be excluded
        /// explicitly - and inlining that test pushed RunTestSources past the complexity gate.
        /// </summary>
        private static bool IsReachable(string text)
        {
            return text.IndexOf("可达") >= 0 && text.IndexOf("不可达") < 0;
        }

        private void LogLine(string line)
        {
            txtLog.AppendText(line + "\r\n");
            txtLog.SelectionStart = txtLog.TextLength;
            txtLog.ScrollToCaret();
        }
    }
}
