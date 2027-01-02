<#
.SYNOPSIS
    PABL-FB 自动化伪回锁一键脚本（Windows 原生 PowerShell + .NET，零 Python 依赖）
    原作者: coolapk@WASD_Destroy (https://github.com/WASDDestroy/post-abl-fastboot)
    二改及封装自动化脚本: coolapk@許憶 (https://github.com/xuyi726/pabl-fb-auto-relock)
    合作者: coolapk@小鑫不会玩机呀 (https://github.com/xiaoxin-creator)
    本脚本完全免费开源，严禁使用此脚本给他人使用或收费代刷！
#>

[CmdletBinding()]
param(
    [switch]$Menu,
    [switch]$Restore,
    [switch]$FlashAblXbl,
    [switch]$DryRun,
    [string]$MirrorPrefix = "",
    [string]$Serial = "",
    [string]$LocalPablImg = ""
)

$ErrorActionPreference = "Stop"

# ==============================================================================
# 0. 基础编码、TLS 1.2
# ==============================================================================
$WindowTitleText = "原作者coolapk@WASD_Destroy 二改及封装自动化脚本coolapk@許憶 合作者:coolapk@小鑫不会玩机呀 此脚本已在github开源"
$RepoUrl         = "https://github.com/xuyi726/pabl-fb-auto-relock"
$UpstreamRepoUrl = "https://github.com/WASDDestroy/post-abl-fastboot"
$UpdateJsonUrl   = "https://raw.githubusercontent.com/WASDDestroy/post-abl-fastboot/main/update.json"
$NightlyBaseUrl  = "https://github.com/WASDDestroy/post-abl-fastboot/releases/download/nightly"
$NightlySumsUrl  = "$NightlyBaseUrl/SHA256SUMS.txt"

try {
    [Console]::InputEncoding  = [System.Text.UTF8Encoding]::new($false)
    [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $OutputEncoding           = [System.Text.UTF8Encoding]::new($false)
} catch {}

# Windows 10 PowerShell 5.1 默认可能禁用 TLS 1.2，必须显式开启
try {
    $proto = [Net.SecurityProtocolType]::Tls12
    if ([Enum]::GetNames([Net.SecurityProtocolType]) -contains "Tls13") {
        $proto = $proto -bor [Net.SecurityProtocolType]::Tls13
    }
    [Net.ServicePointManager]::SecurityProtocol = $proto
    [Net.ServicePointManager]::DefaultConnectionLimit = 16
} catch {}

function Set-ScriptWindowTitle {
    param([string]$Title)
    try { $Host.UI.RawUI.WindowTitle = $Title } catch {}
    try { [Console]::Title = $Title } catch {}
    try {
        $esc = [char]27
        $bel = [char]7
        [Console]::Write("$esc]0;$Title$bel")
    } catch {}
}

Set-ScriptWindowTitle -Title $WindowTitleText

$ScriptDir    = Split-Path -Parent $MyInvocation.MyCommand.Path
$RootDir      = Split-Path -Parent $ScriptDir
$ToolsDir     = Join-Path $RootDir "platform-tools"
$DownloadDir  = Join-Path $RootDir "downloads"
$BackupsRoot  = Join-Path $RootDir "backups"
$OldAblXblDir = Join-Path $RootDir "old_abl_xbl"

New-Item -ItemType Directory -Force -Path $DownloadDir | Out-Null
New-Item -ItemType Directory -Force -Path $BackupsRoot | Out-Null

$script:LogFile = $null
$script:DeviceModified = $false
$script:CurrentBackupDir = $null
$script:CurrentSlot = $null
$script:CurrentSerial = $null
$script:CurrentDeviceSpec = $null

function Write-LogLine {
    param([string]$Message)
    if ($script:LogFile) {
        try {
            $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
            Add-Content -Path $script:LogFile -Value "[$ts] $Message" -Encoding UTF8
        } catch {}
    }
}

function Write-Info {
    param([string]$Message)
    Write-Host "[*] $Message" -ForegroundColor Cyan
    Write-LogLine "INFO: $Message"
}

function Write-Ok {
    param([string]$Message)
    Write-Host "[+] $Message" -ForegroundColor Green
    Write-LogLine "OK: $Message"
}

function Write-Warn {
    param([string]$Message)
    Write-Host "[!] $Message" -ForegroundColor Yellow
    Write-LogLine "WARN: $Message"
}

function Write-Err {
    param([string]$Message)
    Write-Host "[X] $Message" -ForegroundColor Red
    Write-LogLine "ERROR: $Message"
}

# ==============================================================================
# 1. 内嵌 .NET (C# 5.0 兼容) 二进制核心引擎：
#    - IEEE CRC32 / SHA-256
#    - LUN4 GPT4 解析、完整校验、零空洞更名(noavb-rename)、无损还原(restore)、
#      备表生成、45056B Fastboot 双端 GPT 生成（与上游 gpt_tool.py 字节级对齐）
#    - BootImg v0-v4 解析、PABL-FB UEFI 镜像校验（含 ARMd/_FVH 与 pabl_fb.device=）
#    - 无损尾随内核 PABT 打包与字节级回溯重建校验（与上游 trailing_boot_host.c 对齐）
# ==============================================================================
$PablCSharpCode = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Net;
using System.Security.Cryptography;
using System.Text;

namespace PablAutoRelock
{
    public static class CryptoHelper
    {
        private static readonly uint[] CrcTable = BuildCrcTable();

        private static uint[] BuildCrcTable()
        {
            uint[] t = new uint[256];
            for (uint i = 0; i < 256; i++)
            {
                uint c = i;
                for (int j = 0; j < 8; j++)
                {
                    if ((c & 1u) != 0)
                        c = 0xEDB88320u ^ (c >> 1);
                    else
                        c >>= 1;
                }
                t[i] = c;
            }
            return t;
        }

        public static uint Crc32Update(uint crc, byte[] data, int offset, int count)
        {
            uint c = ~crc;
            for (int i = 0; i < count; i++)
            {
                c = CrcTable[(c ^ data[offset + i]) & 0xFF] ^ (c >> 8);
            }
            return ~c;
        }

        public static uint Crc32Bytes(byte[] data)
        {
            return Crc32Update(0u, data, 0, data.Length);
        }

        public static string Sha256Bytes(byte[] data)
        {
            using (SHA256 sha = SHA256.Create())
            {
                return BytesToHex(sha.ComputeHash(data));
            }
        }

        public static string Sha256File(string path)
        {
            using (SHA256 sha = SHA256.Create())
            using (FileStream fs = File.OpenRead(path))
            {
                return BytesToHex(sha.ComputeHash(fs));
            }
        }

        public static string BytesToHex(byte[] data)
        {
            StringBuilder sb = new StringBuilder(data.Length * 2);
            for (int i = 0; i < data.Length; i++)
            {
                sb.Append(data[i].ToString("x2"));
            }
            return sb.ToString();
        }

        public static byte[] HexToBytes(string hex)
        {
            byte[] res = new byte[hex.Length / 2];
            for (int i = 0; i < res.Length; i++)
            {
                res[i] = Convert.ToByte(hex.Substring(i * 2, 2), 16);
            }
            return res;
        }

        public static bool BytesEqual(byte[] a, byte[] b)
        {
            if (a == null || b == null || a.Length != b.Length) return false;
            for (int i = 0; i < a.Length; i++)
                if (a[i] != b[i]) return false;
            return true;
        }

        public static bool IsAllZero(byte[] buf, int offset, int count)
        {
            for (int i = 0; i < count; i++)
                if (buf[offset + i] != 0) return false;
            return true;
        }

        public static bool RawDeflateFileToFile(string srcPath, string dstPath, out string err)
        {
            err = "";
            try
            {
                using (FileStream fsIn = File.OpenRead(srcPath))
                using (DeflateStream ds = new DeflateStream(fsIn, CompressionMode.Decompress))
                using (FileStream fsOut = File.Create(dstPath))
                {
                    byte[] buf = new byte[65536];
                    int n;
                    while ((n = ds.Read(buf, 0, buf.Length)) > 0)
                    {
                        fsOut.Write(buf, 0, n);
                    }
                }
                return true;
            }
            catch (Exception ex)
            {
                err = ex.Message;
                return false;
            }
        }

        public static int DownloadFileWithProgress(string url, string outFile, int connectTimeoutMs, int stallTimeoutMs, long rangeStart, long rangeEnd, int minSpeedKbps, out string err)
        {
            err = "";
            string curUrl = url;
            HttpWebResponse resp = null;
            try
            {
                for (int hop = 0; hop < 6; hop++)
                {
                    HttpWebRequest req = (HttpWebRequest)WebRequest.Create(curUrl);
                    req.Method = "GET";
                    req.UserAgent = "pabl-fb-auto-relock/3.0.6";
                    req.Timeout = connectTimeoutMs;
                    req.ReadWriteTimeout = stallTimeoutMs;
                    req.AllowAutoRedirect = false;
                    req.AutomaticDecompression = DecompressionMethods.None;
                    if (rangeStart >= 0 && rangeEnd >= rangeStart)
                    {
                        req.AddRange(rangeStart, rangeEnd);
                    }

                    HttpWebResponse r;
                    try
                    {
                        r = (HttpWebResponse)req.GetResponse();
                    }
                    catch (WebException wex)
                    {
                        if (wex.Response is HttpWebResponse)
                        {
                            r = (HttpWebResponse)wex.Response;
                            int sc = (int)r.StatusCode;
                            if (sc >= 300 && sc < 400)
                            {
                                string loc = r.Headers["Location"];
                                r.Close();
                                if (string.IsNullOrEmpty(loc)) { err = "HTTP " + sc + " 缺少重定向地址"; return sc; }
                                curUrl = new Uri(new Uri(curUrl), loc).AbsoluteUri;
                                continue;
                            }
                            r.Close();
                            err = "HTTP " + sc + " " + wex.Message;
                            return sc;
                        }
                        err = wex.Message;
                        return -1;
                    }

                    int code = (int)r.StatusCode;
                    if (code >= 300 && code < 400)
                    {
                        string loc = r.Headers["Location"];
                        r.Close();
                        if (string.IsNullOrEmpty(loc)) { err = "HTTP " + code + " 缺少重定向地址"; return code; }
                        curUrl = new Uri(new Uri(curUrl), loc).AbsoluteUri;
                        continue;
                    }
                    resp = r;
                    break;
                }

                if (resp == null)
                {
                    err = "重定向次数过多";
                    return -1;
                }

                int finalCode = (int)resp.StatusCode;
                if (finalCode != 200 && finalCode != 206)
                {
                    err = "HTTP " + finalCode;
                    return finalCode;
                }

                long total = resp.ContentLength;
                if (total <= 0 && rangeStart >= 0 && rangeEnd >= rangeStart && finalCode == 206)
                {
                    total = rangeEnd - rangeStart + 1;
                }

                Stopwatch sw = Stopwatch.StartNew();
                long lastPrintMs = -1000;
                long received = 0;
                bool printedProgress = false;

                using (Stream rs = resp.GetResponseStream())
                using (FileStream fs = File.Create(outFile))
                {
                    byte[] buf = new byte[65536];
                    int n;
                    while ((n = rs.Read(buf, 0, buf.Length)) > 0)
                    {
                        fs.Write(buf, 0, n);
                        received += n;
                        long ms = sw.ElapsedMilliseconds;
                        if (ms - lastPrintMs >= 300)
                        {
                            double sec = Math.Max(0.1, ms / 1000.0);
                            double mbps = (received / 1048576.0) / sec;
                            if (total > 0)
                            {
                                double pct = Math.Min(100.0, received * 100.0 / total);
                                Console.Write(string.Format("\r  [下载进度] {0:F2} / {1:F2} MiB ({2:F1}%) - {3:F2} MB/s   ",
                                    received / 1048576.0, total / 1048576.0, pct, mbps));
                            }
                            else
                            {
                                Console.Write(string.Format("\r  [下载进度] {0:F2} MiB - {1:F2} MB/s   ",
                                    received / 1048576.0, mbps));
                            }
                            printedProgress = true;
                            lastPrintMs = ms;
                        }
                        if (minSpeedKbps > 0 && ms > 10000 && received < (long)(ms * minSpeedKbps))
                        {
                            if (printedProgress) Console.WriteLine();
                            err = "当前节点下载过慢 (<" + minSpeedKbps + " KB/s)，自动切换下一节点";
                            return -2;
                        }
                    }
                }
                if (printedProgress)
                {
                    double sec = Math.Max(0.05, sw.ElapsedMilliseconds / 1000.0);
                    double mbps = (received / 1048576.0) / sec;
                    Console.WriteLine(string.Format("\r  [下载进度] {0:F2} MiB (100.0%) - {1:F2} MB/s      ",
                        received / 1048576.0, mbps));
                }
                return finalCode;
            }
            catch (Exception ex)
            {
                err = ex.Message;
                return -1;
            }
            finally
            {
                if (resp != null) resp.Close();
            }
        }

        public static uint ReadLe32(byte[] b, int off)
        {
            return (uint)b[off]
                 | ((uint)b[off + 1] << 8)
                 | ((uint)b[off + 2] << 16)
                 | ((uint)b[off + 3] << 24);
        }

        public static ulong ReadLe64(byte[] b, int off)
        {
            return (ulong)ReadLe32(b, off) | ((ulong)ReadLe32(b, off + 4) << 32);
        }

        public static uint ReadBe32(byte[] b, int off)
        {
            return ((uint)b[off] << 24)
                 | ((uint)b[off + 1] << 16)
                 | ((uint)b[off + 2] << 8)
                 | (uint)b[off + 3];
        }

        public static ulong ReadBe64(byte[] b, int off)
        {
            return ((ulong)ReadBe32(b, off) << 32) | (ulong)ReadBe32(b, off + 4);
        }

        public static void WriteLe16(byte[] b, int off, ushort v)
        {
            b[off] = (byte)(v & 0xFF);
            b[off + 1] = (byte)((v >> 8) & 0xFF);
        }

        public static void WriteLe32(byte[] b, int off, uint v)
        {
            b[off] = (byte)(v & 0xFF);
            b[off + 1] = (byte)((v >> 8) & 0xFF);
            b[off + 2] = (byte)((v >> 16) & 0xFF);
            b[off + 3] = (byte)((v >> 24) & 0xFF);
        }

        public static void WriteLe64(byte[] b, int off, ulong v)
        {
            WriteLe32(b, off, (uint)(v & 0xFFFFFFFFUL));
            WriteLe32(b, off + 4, (uint)(v >> 32));
        }

        public static void WriteBe64(byte[] b, int off, ulong v)
        {
            b[off]     = (byte)(v >> 56);
            b[off + 1] = (byte)(v >> 48);
            b[off + 2] = (byte)(v >> 40);
            b[off + 3] = (byte)(v >> 32);
            b[off + 4] = (byte)(v >> 24);
            b[off + 5] = (byte)(v >> 16);
            b[off + 6] = (byte)(v >> 8);
            b[off + 7] = (byte)(v);
        }

        public static ulong AlignUp(ulong val, ulong align)
        {
            return (val + align - 1UL) & ~(align - 1UL);
        }
    }

    public class GptEntry
    {
        public int Index;
        public byte[] TypeGuid;
        public byte[] UniqueGuid;
        public ulong FirstLba;
        public ulong LastLba;
        public ulong Attrs;
        public byte[] NameRaw;
        public byte[] Extra;

        public string Name
        {
            get
            {
                string s = Encoding.Unicode.GetString(NameRaw);
                int idx = s.IndexOf('\0');
                return idx >= 0 ? s.Substring(0, idx) : s;
            }
        }

        public bool IsEmpty
        {
            get
            {
                return CryptoHelper.IsAllZero(TypeGuid, 0, 16) && string.IsNullOrEmpty(Name);
            }
        }

        public void Rename(string newName)
        {
            byte[] raw = Encoding.Unicode.GetBytes(newName);
            if (raw.Length > 72)
                throw new ArgumentException("GPT partition name exceeds 36 UTF-16 chars: " + newName);
            byte[] padded = new byte[72];
            Buffer.BlockCopy(raw, 0, padded, 0, raw.Length);
            NameRaw = padded;
        }

        public GptEntry Clone()
        {
            GptEntry c = new GptEntry();
            c.Index = Index;
            c.TypeGuid = (byte[])TypeGuid.Clone();
            c.UniqueGuid = (byte[])UniqueGuid.Clone();
            c.FirstLba = FirstLba;
            c.LastLba = LastLba;
            c.Attrs = Attrs;
            c.NameRaw = (byte[])NameRaw.Clone();
            c.Extra = (byte[])Extra.Clone();
            return c;
        }

        public byte[] ToBytes(int entrySize)
        {
            byte[] buf = new byte[entrySize];
            Buffer.BlockCopy(TypeGuid, 0, buf, 0, 16);
            Buffer.BlockCopy(UniqueGuid, 0, buf, 16, 16);
            CryptoHelper.WriteLe64(buf, 32, FirstLba);
            CryptoHelper.WriteLe64(buf, 40, LastLba);
            CryptoHelper.WriteLe64(buf, 48, Attrs);
            Buffer.BlockCopy(NameRaw, 0, buf, 56, 72);
            if (entrySize > 128 && Extra != null && Extra.Length > 0)
            {
                int cp = Math.Min(entrySize - 128, Extra.Length);
                Buffer.BlockCopy(Extra, 0, buf, 128, cp);
            }
            return buf;
        }
    }

    public class GptVerifyResult
    {
        public bool Ok;
        public string Kind;
        public int SectorSize;
        public string Layout;
        public string ActiveSlot;
        public string ActiveSlotSource;
        public int PartCount;
        public bool HeaderCrcOk;
        public bool ArrayCrcOk;
        public List<string> Errors = new List<string>();
        public List<string> Warnings = new List<string>();
    }

    public class GptImage
    {
        public string Kind; // "main" or "backup"
        public int SectorSize;
        public byte[] PmbrSector;
        public byte[] Signature;
        public uint Revision;
        public uint HeaderSize;
        public uint HeaderCrc32;
        public uint Reserved;
        public ulong CurrentLba;
        public ulong BackupLba;
        public ulong FirstUsableLba;
        public ulong LastUsableLba;
        public byte[] DiskGuid;
        public ulong PartEntryLba;
        public uint NumPartEntries;
        public uint PartEntrySize;
        public uint PartArrayCrc32;
        public byte[] HeaderTail;
        public List<GptEntry> Entries = new List<GptEntry>();
        public byte[] ArrayTrailingPadding;

        public GptImage Clone()
        {
            GptImage g = new GptImage();
            g.Kind = Kind;
            g.SectorSize = SectorSize;
            g.PmbrSector = (byte[])PmbrSector.Clone();
            g.Signature = (byte[])Signature.Clone();
            g.Revision = Revision;
            g.HeaderSize = HeaderSize;
            g.HeaderCrc32 = HeaderCrc32;
            g.Reserved = Reserved;
            g.CurrentLba = CurrentLba;
            g.BackupLba = BackupLba;
            g.FirstUsableLba = FirstUsableLba;
            g.LastUsableLba = LastUsableLba;
            g.DiskGuid = (byte[])DiskGuid.Clone();
            g.PartEntryLba = PartEntryLba;
            g.NumPartEntries = NumPartEntries;
            g.PartEntrySize = PartEntrySize;
            g.PartArrayCrc32 = PartArrayCrc32;
            g.HeaderTail = (byte[])HeaderTail.Clone();
            foreach (GptEntry e in Entries) g.Entries.Add(e.Clone());
            g.ArrayTrailingPadding = (byte[])ArrayTrailingPadding.Clone();
            return g;
        }

        public GptEntry FindEntry(string name)
        {
            for (int i = 0; i < Entries.Count; i++)
            {
                if (!Entries[i].IsEmpty && Entries[i].Name == name)
                    return Entries[i];
            }
            return null;
        }

        public byte[] PackEntries()
        {
            int esz = (int)PartEntrySize;
            byte[] res = new byte[Entries.Count * esz];
            for (int i = 0; i < Entries.Count; i++)
            {
                byte[] eb = Entries[i].ToBytes(esz);
                Buffer.BlockCopy(eb, 0, res, i * esz, esz);
            }
            return res;
        }

        public uint CalcPartArrayCrc32()
        {
            return CryptoHelper.Crc32Bytes(PackEntries());
        }

        public byte[] PackHeader(uint? crcOverride)
        {
            uint crc = crcOverride.HasValue ? crcOverride.Value : HeaderCrc32;
            byte[] full = new byte[HeaderSize];
            Buffer.BlockCopy(Signature, 0, full, 0, 8);
            CryptoHelper.WriteLe32(full, 8, Revision);
            CryptoHelper.WriteLe32(full, 12, HeaderSize);
            CryptoHelper.WriteLe32(full, 16, crc);
            CryptoHelper.WriteLe32(full, 20, Reserved);
            CryptoHelper.WriteLe64(full, 24, CurrentLba);
            CryptoHelper.WriteLe64(full, 32, BackupLba);
            CryptoHelper.WriteLe64(full, 40, FirstUsableLba);
            CryptoHelper.WriteLe64(full, 48, LastUsableLba);
            Buffer.BlockCopy(DiskGuid, 0, full, 56, 16);
            CryptoHelper.WriteLe64(full, 72, PartEntryLba);
            CryptoHelper.WriteLe32(full, 80, NumPartEntries);
            CryptoHelper.WriteLe32(full, 84, PartEntrySize);
            CryptoHelper.WriteLe32(full, 88, PartArrayCrc32);
            if (HeaderTail != null && HeaderTail.Length > 0)
            {
                int cp = Math.Min((int)HeaderSize - 92, HeaderTail.Length);
                if (cp > 0) Buffer.BlockCopy(HeaderTail, 0, full, 92, cp);
            }
            return full;
        }

        public uint CalcHeaderCrc32()
        {
            return CryptoHelper.Crc32Bytes(PackHeader(0u));
        }

        public void RecomputeCrcs()
        {
            PartArrayCrc32 = CalcPartArrayCrc32();
            HeaderCrc32 = CalcHeaderCrc32();
        }

        public byte[] Serialize()
        {
            byte[] hdrSec = new byte[SectorSize];
            byte[] hdr = PackHeader(null);
            Buffer.BlockCopy(hdr, 0, hdrSec, 0, Math.Min(hdr.Length, SectorSize));
            byte[] arr = PackEntries();
            int arrTotal = arr.Length + ArrayTrailingPadding.Length;

            if (Kind == "main")
            {
                byte[] res = new byte[SectorSize * 2 + arrTotal];
                Buffer.BlockCopy(PmbrSector, 0, res, 0, Math.Min(PmbrSector.Length, SectorSize));
                Buffer.BlockCopy(hdrSec, 0, res, SectorSize, SectorSize);
                Buffer.BlockCopy(arr, 0, res, SectorSize * 2, arr.Length);
                if (ArrayTrailingPadding.Length > 0)
                    Buffer.BlockCopy(ArrayTrailingPadding, 0, res, SectorSize * 2 + arr.Length, ArrayTrailingPadding.Length);
                return res;
            }
            else
            {
                byte[] res = new byte[arrTotal + SectorSize];
                Buffer.BlockCopy(arr, 0, res, 0, arr.Length);
                if (ArrayTrailingPadding.Length > 0)
                    Buffer.BlockCopy(ArrayTrailingPadding, 0, res, arr.Length, ArrayTrailingPadding.Length);
                Buffer.BlockCopy(hdrSec, 0, res, arrTotal, SectorSize);
                return res;
            }
        }

        public GptImage BuildBackupImage()
        {
            if (Kind == "backup")
            {
                GptImage bc = Clone();
                bc.RecomputeCrcs();
                return bc;
            }
            ulong arrBytesLen = (ulong)NumPartEntries * (ulong)PartEntrySize;
            ulong arrSectors;
            if (BackupLba > LastUsableLba + 1UL)
                arrSectors = BackupLba - LastUsableLba - 1UL;
            else
                arrSectors = (arrBytesLen + (ulong)SectorSize - 1UL) / (ulong)SectorSize;

            ulong totalArrBytes = arrSectors * (ulong)SectorSize;
            int trailingLen = totalArrBytes > arrBytesLen ? (int)(totalArrBytes - arrBytesLen) : 0;

            GptImage bak = Clone();
            bak.Kind = "backup";
            bak.PmbrSector = new byte[0];
            bak.CurrentLba = BackupLba;
            bak.BackupLba = CurrentLba;
            bak.PartEntryLba = BackupLba - arrSectors;
            bak.ArrayTrailingPadding = new byte[trailingLen];
            bak.RecomputeCrcs();
            return bak;
        }
    }

    public class GptPatchPlanResult
    {
        public bool Ok;
        public string Error;
        public string LiveLayout;
        public string TargetLayout;
        public string ActiveSlot;
        public string ActiveSlotSource;
        public int SectorSize;
        public int PartCount;
        public bool Changed;
        public string RenamedSummary;
        public ulong BackupPartEntryLba;
        public ulong BackupHeaderLba;
        public string PrimaryTargetPath;
        public string BackupTargetPath;
        public string PrimaryTargetSha256;
        public string BackupTargetSha256;
        public string FastbootBothTargetPath;
        public string FastbootBothStockPath;
    }

    public static class GptEngine
    {
        private static readonly byte[] GptSig = Encoding.ASCII.GetBytes("EFI PART");
        private static readonly byte[] InactiveTypeGuid = CryptoHelper.HexToBytes("d46c0377d503bb428ed137e5a88baa34");
        private static readonly byte[] VbmetaActiveTypeGuid = CryptoHelper.HexToBytes("d6157a4b2c32ac42811088b7da0c5d77");

        private const ulong PART_ATT_ACTIVE_MASK = 1UL << 50;

        public static GptImage Parse(byte[] data)
        {
            string kind = null;
            int sec = 0;
            int[] secCandidates = new int[] { 4096, 512 };
            for (int i = 0; i < secCandidates.Length; i++)
            {
                int s = secCandidates[i];
                if (data.Length >= s * 3 && MatchSig(data, s))
                {
                    kind = "main";
                    sec = s;
                    break;
                }
            }
            if (kind == null)
            {
                for (int i = 0; i < secCandidates.Length; i++)
                {
                    int s = secCandidates[i];
                    if (data.Length >= s * 2 && MatchSig(data, data.Length - s))
                    {
                        kind = "backup";
                        sec = s;
                        break;
                    }
                }
            }
            if (kind == null)
                throw new InvalidDataException("无法在 GPT 镜像中找到 'EFI PART' 签名（仅支持 4096B / 512B 扇区）。");

            int hdrOff, arrOff, arrEnd;
            byte[] pmbr;
            if (kind == "main")
            {
                pmbr = new byte[sec];
                Buffer.BlockCopy(data, 0, pmbr, 0, sec);
                hdrOff = sec;
                arrOff = sec * 2;
                arrEnd = data.Length;
            }
            else
            {
                pmbr = new byte[0];
                hdrOff = data.Length - sec;
                arrOff = 0;
                arrEnd = hdrOff;
            }

            GptImage g = new GptImage();
            g.Kind = kind;
            g.SectorSize = sec;
            g.PmbrSector = pmbr;
            g.Signature = new byte[8];
            Buffer.BlockCopy(data, hdrOff, g.Signature, 0, 8);
            g.Revision = CryptoHelper.ReadLe32(data, hdrOff + 8);
            g.HeaderSize = CryptoHelper.ReadLe32(data, hdrOff + 12);
            g.HeaderCrc32 = CryptoHelper.ReadLe32(data, hdrOff + 16);
            g.Reserved = CryptoHelper.ReadLe32(data, hdrOff + 20);
            g.CurrentLba = CryptoHelper.ReadLe64(data, hdrOff + 24);
            g.BackupLba = CryptoHelper.ReadLe64(data, hdrOff + 32);
            g.FirstUsableLba = CryptoHelper.ReadLe64(data, hdrOff + 40);
            g.LastUsableLba = CryptoHelper.ReadLe64(data, hdrOff + 48);
            g.DiskGuid = new byte[16];
            Buffer.BlockCopy(data, hdrOff + 56, g.DiskGuid, 0, 16);
            g.PartEntryLba = CryptoHelper.ReadLe64(data, hdrOff + 72);
            g.NumPartEntries = CryptoHelper.ReadLe32(data, hdrOff + 80);
            g.PartEntrySize = CryptoHelper.ReadLe32(data, hdrOff + 84);
            g.PartArrayCrc32 = CryptoHelper.ReadLe32(data, hdrOff + 88);

            if (g.HeaderSize < 92 || g.HeaderSize > sec)
                throw new InvalidDataException("无效 GPT HeaderSize: " + g.HeaderSize);
            if (g.PartEntrySize < 128 || g.PartEntrySize > 4096)
                throw new InvalidDataException("无效 GPT PartEntrySize: " + g.PartEntrySize);

            long arrLen = (long)g.NumPartEntries * (long)g.PartEntrySize;
            if (arrOff + arrLen > arrEnd)
                throw new InvalidDataException("GPT 分区表数组被截断。");

            int tailLen = (int)g.HeaderSize - 92;
            g.HeaderTail = new byte[tailLen];
            if (tailLen > 0)
                Buffer.BlockCopy(data, hdrOff + 92, g.HeaderTail, 0, tailLen);

            int padLen = arrEnd - (arrOff + (int)arrLen);
            g.ArrayTrailingPadding = new byte[padLen];
            if (padLen > 0)
                Buffer.BlockCopy(data, arrOff + (int)arrLen, g.ArrayTrailingPadding, 0, padLen);

            int esz = (int)g.PartEntrySize;
            for (int i = 0; i < (int)g.NumPartEntries; i++)
            {
                int pos = arrOff + i * esz;
                GptEntry e = new GptEntry();
                e.Index = i;
                e.TypeGuid = new byte[16];
                e.UniqueGuid = new byte[16];
                e.NameRaw = new byte[72];
                e.Extra = new byte[esz - 128];
                Buffer.BlockCopy(data, pos, e.TypeGuid, 0, 16);
                Buffer.BlockCopy(data, pos + 16, e.UniqueGuid, 0, 16);
                e.FirstLba = CryptoHelper.ReadLe64(data, pos + 32);
                e.LastLba = CryptoHelper.ReadLe64(data, pos + 40);
                e.Attrs = CryptoHelper.ReadLe64(data, pos + 48);
                Buffer.BlockCopy(data, pos + 56, e.NameRaw, 0, 72);
                if (esz > 128) Buffer.BlockCopy(data, pos + 128, e.Extra, 0, esz - 128);
                g.Entries.Add(e);
            }
            return g;
        }

        private static bool MatchSig(byte[] data, int off)
        {
            if (off < 0 || off + 8 > data.Length) return false;
            for (int i = 0; i < 8; i++)
                if (data[off + i] != GptSig[i]) return false;
            return true;
        }

        public static void DetectActiveSlot(GptImage gpt, out string slot, out string source)
        {
            GptEntry ba = gpt.FindEntry("boot_a");
            GptEntry bb = gpt.FindEntry("boot_b");
            bool aAct = (ba != null) && ((ba.Attrs & PART_ATT_ACTIVE_MASK) != 0);
            bool bAct = (bb != null) && ((bb.Attrs & PART_ATT_ACTIVE_MASK) != 0);
            if (aAct && bAct) { slot = "both"; source = "attributes"; return; }
            if (aAct) { slot = "a"; source = "attributes"; return; }
            if (bAct) { slot = "b"; source = "attributes"; return; }

            bool aGuid = (ba != null) && !CryptoHelper.BytesEqual(ba.TypeGuid, InactiveTypeGuid);
            bool bGuid = (bb != null) && !CryptoHelper.BytesEqual(bb.TypeGuid, InactiveTypeGuid);
            if (aGuid && !bGuid) { slot = "a"; source = "type_guid"; return; }
            if (bGuid && !aGuid) { slot = "b"; source = "type_guid"; return; }
            if (aGuid && bGuid) { slot = "both"; source = "type_guid"; return; }
            slot = "none"; source = "none";
        }

        public static string ClassifyLayout(GptImage gpt)
        {
            HashSet<string> names = new HashSet<string>();
            for (int i = 0; i < gpt.Entries.Count; i++)
            {
                if (!gpt.Entries[i].IsEmpty) names.Add(gpt.Entries[i].Name);
            }
            bool hasVbA = names.Contains("vbmeta_a");
            bool hasVbB = names.Contains("vbmeta_b");
            bool hasXbA = names.Contains("xbmeta_a");
            bool hasPvA = names.Contains("pvmfw_a");
            bool hasPvB = names.Contains("pvmfw_b");
            bool hasQvA = names.Contains("qvmfw_a");
            bool hasQvB = names.Contains("qvmfw_b");
            if (hasVbA && !hasXbA && !hasQvA && !hasQvB) return "stock";
            if (!hasVbA && hasXbA && hasVbB && !hasPvA && !hasPvB && (hasQvA == hasQvB)) return "noavb-rename";
            if (!hasVbA && !hasXbA && hasVbB) return "legacy-hole";
            return "other";
        }

        public static int HasMidArrayZeroHole(GptImage gpt)
        {
            int firstEmpty = -1;
            for (int i = 0; i < gpt.Entries.Count; i++)
            {
                if (gpt.Entries[i].IsEmpty)
                {
                    if (firstEmpty < 0) firstEmpty = gpt.Entries[i].Index;
                }
                else if (firstEmpty >= 0)
                {
                    return firstEmpty;
                }
            }
            return -1;
        }

        public static void CompactEntries(GptImage gpt)
        {
            List<GptEntry> nonEmpty = new List<GptEntry>();
            for (int i = 0; i < gpt.Entries.Count; i++)
            {
                if (!gpt.Entries[i].IsEmpty) nonEmpty.Add(gpt.Entries[i].Clone());
            }
            int extraLen = Math.Max(0, (int)gpt.PartEntrySize - 128);
            List<GptEntry> compacted = new List<GptEntry>();
            for (int i = 0; i < nonEmpty.Count; i++)
            {
                nonEmpty[i].Index = i;
                compacted.Add(nonEmpty[i]);
            }
            for (int i = nonEmpty.Count; i < (int)gpt.NumPartEntries; i++)
            {
                GptEntry z = new GptEntry();
                z.Index = i;
                z.TypeGuid = new byte[16];
                z.UniqueGuid = new byte[16];
                z.NameRaw = new byte[72];
                z.Extra = new byte[extraLen];
                compacted.Add(z);
            }
            gpt.Entries = compacted;
            gpt.RecomputeCrcs();
        }

        private static bool IsUnexpandedLastParti(GptEntry e, GptImage gpt)
        {
            return e.Name == "last_parti"
                && CryptoHelper.IsAllZero(e.TypeGuid, 0, 16)
                && e.FirstLba == gpt.LastUsableLba + 1UL
                && e.LastLba == gpt.LastUsableLba;
        }

        private static bool IsZeroTypeLastPartiPlaceholder(GptEntry e, GptImage gpt)
        {
            if (e.Name != "last_parti" || !CryptoHelper.IsAllZero(e.TypeGuid, 0, 16))
                return false;
            bool expandedTail = (e.FirstLba >= gpt.FirstUsableLba && e.FirstLba <= e.LastLba && e.LastLba == gpt.LastUsableLba);
            bool zeroLength = (e.LastLba < ulong.MaxValue && e.FirstLba >= gpt.FirstUsableLba && e.FirstLba <= gpt.LastUsableLba + 1UL && e.FirstLba == e.LastLba + 1UL);
            return expandedTail || zeroLength;
        }

        public static GptVerifyResult Verify(GptImage gpt, string expectLayout, string expectSlot)
        {
            GptVerifyResult r = new GptVerifyResult();
            r.Kind = gpt.Kind;
            r.SectorSize = gpt.SectorSize;

            if (gpt.Kind == "main")
            {
                if (gpt.PmbrSector.Length < 512 || gpt.PmbrSector[510] != 0x55 || gpt.PmbrSector[511] != 0xAA)
                    r.Errors.Add("Protective MBR 缺少 0x55AA 签名。");
                if (gpt.CurrentLba != 1UL)
                    r.Errors.Add("Main GPT current_lba != 1 (" + gpt.CurrentLba + ")");
                if (gpt.PartEntryLba != 2UL)
                    r.Errors.Add("Main GPT part_entry_lba != 2 (" + gpt.PartEntryLba + ")");
            }
            else
            {
                if (gpt.BackupLba != 1UL)
                    r.Errors.Add("Backup GPT backup_lba != 1 (" + gpt.BackupLba + ")");
            }

            uint calcPcrc = gpt.CalcPartArrayCrc32();
            uint calcHcrc = gpt.CalcHeaderCrc32();
            r.ArrayCrcOk = (gpt.PartArrayCrc32 == calcPcrc);
            r.HeaderCrcOk = (gpt.HeaderCrc32 == calcHcrc);
            if (!r.ArrayCrcOk)
                r.Errors.Add(string.Format("分区数组 CRC32 不匹配: stored=0x{0:x8}, calc=0x{1:x8}", gpt.PartArrayCrc32, calcPcrc));
            if (!r.HeaderCrcOk)
                r.Errors.Add(string.Format("GPT 头 CRC32 不匹配: stored=0x{0:x8}, calc=0x{1:x8}", gpt.HeaderCrc32, calcHcrc));

            if (gpt.FirstUsableLba > gpt.LastUsableLba)
                r.Errors.Add("无效可用 LBA 范围。");

            Dictionary<string, int> seen = new Dictionary<string, int>();
            List<GptEntry> ranges = new List<GptEntry>();
            int partCount = 0;
            for (int i = 0; i < gpt.Entries.Count; i++)
            {
                GptEntry e = gpt.Entries[i];
                if (e.IsEmpty) continue;
                partCount++;
                if (string.IsNullOrEmpty(e.Name))
                    r.Errors.Add("表项 " + e.Index + " TypeGUID 非零但分区名为空。");
                else if (seen.ContainsKey(e.Name))
                    r.Errors.Add("重复分区名 '" + e.Name + "'。");
                else
                    seen[e.Name] = e.Index;

                if (IsUnexpandedLastParti(e, gpt))
                {
                    r.Warnings.Add("存在未展开的产线占位分区 last_parti。");
                    continue;
                }
                if (IsZeroTypeLastPartiPlaceholder(e, gpt))
                {
                    r.Warnings.Add(string.Format(
                        "检测到 TypeGUID 全零的高通/小米尾区占位项 last_parti [{0}..{1}]（按 UEFI GPT 规范未启用），已原样保留并排除重叠检查。",
                        e.FirstLba, e.LastLba));
                    continue;
                }
                if (e.FirstLba > e.LastLba)
                    r.Errors.Add("分区 '" + e.Name + "' first_lba > last_lba。");
                if (e.FirstLba < gpt.FirstUsableLba || e.LastLba > gpt.LastUsableLba)
                    r.Errors.Add("分区 '" + e.Name + "' LBA 超出可用范围。");
                ranges.Add(e);
            }
            r.PartCount = partCount;
            ranges.Sort(delegate(GptEntry x, GptEntry y) { return x.FirstLba.CompareTo(y.FirstLba); });
            for (int i = 1; i < ranges.Count; i++)
            {
                if (ranges[i].FirstLba <= ranges[i - 1].LastLba)
                {
                    string zPrev = CryptoHelper.IsAllZero(ranges[i - 1].TypeGuid, 0, 16) ? "zero" : "nonzero";
                    string zCur  = CryptoHelper.IsAllZero(ranges[i].TypeGuid, 0, 16) ? "zero" : "nonzero";
                    r.Errors.Add(string.Format(
                        "分区 LBA 重叠: {0} [{1}..{2}, type={3}] 与 {4} [{5}..{6}, type={7}] (usable=[{8}..{9}])",
                        ranges[i - 1].Name, ranges[i - 1].FirstLba, ranges[i - 1].LastLba, zPrev,
                        ranges[i].Name, ranges[i].FirstLba, ranges[i].LastLba, zCur,
                        gpt.FirstUsableLba, gpt.LastUsableLba));
                }
            }

            string actSlot, actSrc;
            DetectActiveSlot(gpt, out actSlot, out actSrc);
            r.ActiveSlot = actSlot;
            r.ActiveSlotSource = actSrc;

            GptEntry ba = gpt.FindEntry("boot_a");
            GptEntry bb = gpt.FindEntry("boot_b");
            if (ba != null && bb != null)
            {
                if (actSlot == "a")
                {
                    if (CryptoHelper.BytesEqual(ba.TypeGuid, InactiveTypeGuid))
                        r.Errors.Add("活动槽为 a，但 boot_a 具有 INACTIVE TypeGUID。");
                    if (!CryptoHelper.BytesEqual(bb.TypeGuid, InactiveTypeGuid))
                        r.Errors.Add("活动槽为 a，但 boot_b 未标记 INACTIVE TypeGUID。");
                }
                else if (actSlot == "b")
                {
                    if (CryptoHelper.BytesEqual(bb.TypeGuid, InactiveTypeGuid))
                        r.Errors.Add("活动槽为 b，但 boot_b 具有 INACTIVE TypeGUID。");
                    if (!CryptoHelper.BytesEqual(ba.TypeGuid, InactiveTypeGuid))
                        r.Errors.Add("活动槽为 b，但 boot_a 未标记 INACTIVE TypeGUID。");
                }
                else if (actSlot == "both")
                {
                    r.Errors.Add("boot_a 与 boot_b 同时被标记为活动槽。");
                }
            }

            string layout = ClassifyLayout(gpt);
            r.Layout = layout;
            int holeIdx = HasMidArrayZeroHole(gpt);
            if (holeIdx >= 0)
            {
                if (layout == "noavb-rename")
                    r.Errors.Add("noavb-rename 布局检测到中段空洞（index=" + holeIdx + "），禁止存在空洞！");
                else
                    r.Warnings.Add("检测到中段空洞（index=" + holeIdx + "）。");
            }

            if (layout == "noavb-rename")
            {
                GptEntry xbA = gpt.FindEntry("xbmeta_a");
                GptEntry vbB = gpt.FindEntry("vbmeta_b");
                if (xbA != null && CryptoHelper.BytesEqual(xbA.TypeGuid, VbmetaActiveTypeGuid))
                    r.Errors.Add("xbmeta_a 不可使用 VBMETA_ACTIVE_TYPE_GUID。");
                if (vbB != null)
                {
                    if (actSlot == "a" && !CryptoHelper.BytesEqual(vbB.TypeGuid, InactiveTypeGuid))
                        r.Errors.Add("活动槽为 a，但 vbmeta_b 未设为 INACTIVE_TYPE_GUID。");
                    if (actSlot == "b" && CryptoHelper.BytesEqual(vbB.TypeGuid, InactiveTypeGuid))
                        r.Errors.Add("活动槽为 b，但 vbmeta_b 为 INACTIVE_TYPE_GUID。");
                }
            }

            if (expectLayout != "any" && layout != expectLayout)
                r.Errors.Add("布局不匹配: 实际=" + layout + ", 期望=" + expectLayout);
            if (expectSlot != "any" && actSlot != expectSlot)
                r.Errors.Add("活动槽位不匹配: 实际=" + actSlot + ", 期望=" + expectSlot);

            r.Ok = (r.Errors.Count == 0);
            return r;
        }

        public static List<string> ApplyNoAvbRename(GptImage gpt)
        {
            if (gpt.FindEntry("vbmeta_b") == null)
                throw new InvalidOperationException("LUN4 GPT 中缺少 vbmeta_b，无法执行零空洞更名。");
            if (gpt.FindEntry("vbmeta_a") == null && gpt.FindEntry("xbmeta_a") == null)
                throw new InvalidOperationException("LUN4 GPT 既无 vbmeta_a 也无 xbmeta_a（疑似旧版打洞布局），请先在设备端通过 pabld migrate-gpt --apply 迁移或恢复原厂 GPT。");

            string[,] pairs = new string[,] {
                { "vbmeta_a", "xbmeta_a" },
                { "pvmfw_a",  "qvmfw_a"  },
                { "pvmfw_b",  "qvmfw_b"  }
            };
            List<string> renamed = new List<string>();
            for (int i = 0; i < 3; i++)
            {
                string src = pairs[i, 0];
                string dst = pairs[i, 1];
                GptEntry se = gpt.FindEntry(src);
                GptEntry de = gpt.FindEntry(dst);
                if (se != null)
                {
                    if (de != null)
                        throw new InvalidOperationException("GPT 中同时存在 " + src + " 和 " + dst + "，已中止以防冲突。");
                    se.Rename(dst);
                    if (dst == "xbmeta_a")
                        se.TypeGuid = (byte[])InactiveTypeGuid.Clone();
                    renamed.Add(src + "->" + dst);
                }
                else if (dst == "xbmeta_a" && de != null)
                {
                    de.TypeGuid = (byte[])InactiveTypeGuid.Clone();
                }
            }

            string actSlot, actSrc;
            DetectActiveSlot(gpt, out actSlot, out actSrc);
            GptEntry vbB = gpt.FindEntry("vbmeta_b");
            if (vbB != null)
            {
                if (actSlot == "b") vbB.TypeGuid = (byte[])VbmetaActiveTypeGuid.Clone();
                else if (actSlot == "a") vbB.TypeGuid = (byte[])InactiveTypeGuid.Clone();
            }

            if (HasMidArrayZeroHole(gpt) >= 0)
                CompactEntries(gpt);

            gpt.RecomputeCrcs();
            return renamed;
        }

        public static List<string> ApplyNoAvbRestore(GptImage gpt)
        {
            string[,] pairs = new string[,] {
                { "xbmeta_a", "vbmeta_a" },
                { "qvmfw_a",  "pvmfw_a"  },
                { "qvmfw_b",  "pvmfw_b"  }
            };
            List<string> restored = new List<string>();
            for (int i = 0; i < 3; i++)
            {
                string src = pairs[i, 0];
                string dst = pairs[i, 1];
                GptEntry se = gpt.FindEntry(src);
                GptEntry de = gpt.FindEntry(dst);
                if (se != null)
                {
                    if (de != null)
                        throw new InvalidOperationException("GPT 中同时存在 " + src + " 和 " + dst + "，已中止还原。");
                    se.Rename(dst);
                    restored.Add(src + "->" + dst);
                }
            }

            string actSlot, actSrc;
            DetectActiveSlot(gpt, out actSlot, out actSrc);
            GptEntry vbA = gpt.FindEntry("vbmeta_a");
            GptEntry vbB = gpt.FindEntry("vbmeta_b");
            if (vbA != null && vbB != null)
            {
                if (actSlot == "a")
                {
                    vbA.TypeGuid = (byte[])VbmetaActiveTypeGuid.Clone();
                    vbB.TypeGuid = (byte[])InactiveTypeGuid.Clone();
                }
                else if (actSlot == "b")
                {
                    vbA.TypeGuid = (byte[])InactiveTypeGuid.Clone();
                    vbB.TypeGuid = (byte[])VbmetaActiveTypeGuid.Clone();
                }
            }

            gpt.RecomputeCrcs();
            return restored;
        }

        public static byte[] BuildFastbootBothBytes(GptImage gpt)
        {
            GptImage work = gpt.Clone();
            CompactEntries(work);
            int arrBytes = (int)(work.NumPartEntries * work.PartEntrySize);
            int sec = work.SectorSize;
            int partEntryArrSz = Math.Max(((arrBytes + sec - 1) / sec) * sec, 16384);
            byte[] pad = new byte[partEntryArrSz - arrBytes];
            work.ArrayTrailingPadding = pad;
            work.RecomputeCrcs();

            int arrSectors = partEntryArrSz / sec;
            GptImage bak = work.Clone();
            bak.Kind = "backup";
            bak.PmbrSector = new byte[0];
            bak.CurrentLba = work.BackupLba;
            bak.BackupLba = work.CurrentLba;
            bak.PartEntryLba = work.BackupLba - (ulong)arrSectors;
            bak.ArrayTrailingPadding = (byte[])pad.Clone();
            bak.RecomputeCrcs();

            byte[] mainBytes = work.Serialize();
            byte[] bakBytes = bak.Serialize();
            byte[] both = new byte[mainBytes.Length + bakBytes.Length];
            Buffer.BlockCopy(mainBytes, 0, both, 0, mainBytes.Length);
            Buffer.BlockCopy(bakBytes, 0, both, mainBytes.Length, bakBytes.Length);

            int expectedSz = (3 * sec) + (2 * partEntryArrSz);
            if (both.Length != expectedSz)
                throw new InvalidOperationException("Fastboot_GPT_both4 尺寸异常: " + both.Length + " != " + expectedSz);
            return both;
        }

        private static bool IsRecoverableNoAvbInputError(string err)
        {
            return err == "xbmeta_a 不可使用 VBMETA_ACTIVE_TYPE_GUID。"
                || err == "活动槽为 a，但 vbmeta_b 未设为 INACTIVE_TYPE_GUID。"
                || err == "活动槽为 b，但 vbmeta_b 为 INACTIVE_TYPE_GUID。";
        }

        private static List<string> FilterHardInputErrors(GptVerifyResult vr)
        {
            List<string> hard = new List<string>();
            for (int i = 0; i < vr.Errors.Count; i++)
            {
                if (!(vr.Layout == "noavb-rename" && IsRecoverableNoAvbInputError(vr.Errors[i])))
                    hard.Add(vr.Errors[i]);
            }
            return hard;
        }

        public static GptPatchPlanResult ProcessLiveGpt(string liveMainPath, string liveBakPath, string outDir, string mode)
        {
            GptPatchPlanResult res = new GptPatchPlanResult();
            try
            {
                byte[] rawMain = File.ReadAllBytes(liveMainPath);
                byte[] rawBak = File.ReadAllBytes(liveBakPath);
                GptImage mainGpt = Parse(rawMain);
                GptImage bakGpt = Parse(rawBak);

                GptVerifyResult vm = Verify(mainGpt, "any", "any");
                GptVerifyResult vb = Verify(bakGpt, "any", "any");
                List<string> hardMain = FilterHardInputErrors(vm);
                List<string> hardBak = FilterHardInputErrors(vb);
                if (hardMain.Count > 0 || hardBak.Count > 0)
                {
                    List<string> errs = new List<string>(hardMain);
                    foreach (string e in hardBak) errs.Add("backup: " + e);
                    res.Ok = false;
                    res.Error = "真机当前 LUN4 GPT 自检未通过，拒绝修改: " + string.Join("; ", errs.ToArray());
                    return res;
                }
                if (!CryptoHelper.BytesEqual(mainGpt.PackEntries(), bakGpt.PackEntries()))
                {
                    res.Ok = false;
                    res.Error = "真机当前 LUN4 主 GPT 与备 GPT 分区数组不一致，拒绝修改！";
                    return res;
                }

                res.LiveLayout = vm.Layout;
                res.ActiveSlot = vm.ActiveSlot;
                res.ActiveSlotSource = vm.ActiveSlotSource;
                res.SectorSize = mainGpt.SectorSize;
                res.PartCount = vm.PartCount;

                if (vm.ActiveSlot != "a" && vm.ActiveSlot != "b")
                {
                    res.Ok = false;
                    res.Error = "不支持的当前活动槽位: " + vm.ActiveSlot;
                    return res;
                }

                Directory.CreateDirectory(outDir);
                string slotTag = vm.ActiveSlot.ToUpperInvariant();

                // 始终生成原厂恢复用 Fastboot 双端表（便于日后 Fastboot 一键救砖）
                GptImage stockGpt = mainGpt.Clone();
                if (vm.Layout == "noavb-rename") ApplyNoAvbRestore(stockGpt);
                if (ClassifyLayout(stockGpt) == "stock")
                {
                    byte[] stockFbBoth = BuildFastbootBothBytes(stockGpt);
                    string stockFbPath = Path.Combine(outDir, "Stock_GPT_both4_" + slotTag + ".bin");
                    File.WriteAllBytes(stockFbPath, stockFbBoth);
                    res.FastbootBothStockPath = stockFbPath;
                }

                GptImage work = mainGpt.Clone();
                List<string> renamed;
                string expectLayout;
                if (mode == "noavb-rename")
                {
                    // 即使已是 noavb-rename 也执行一次幂等归一化，自动修复系统切槽后残留的 vbmeta_b / xbmeta_a TypeGUID 错位
                    renamed = ApplyNoAvbRename(work);
                    expectLayout = "noavb-rename";
                }
                else if (mode == "restore")
                {
                    if (vm.Layout == "stock")
                    {
                        renamed = new List<string>();
                        expectLayout = "stock";
                    }
                    else
                    {
                        renamed = ApplyNoAvbRestore(work);
                        expectLayout = "stock";
                    }
                }
                else
                {
                    throw new ArgumentException("Unsupported GPT mode: " + mode);
                }

                work.RecomputeCrcs();
                byte[] outMainBytes = work.Serialize();
                GptImage checkMain = Parse(outMainBytes);
                GptVerifyResult vOutMain = Verify(checkMain, expectLayout, vm.ActiveSlot);
                if (!vOutMain.Ok)
                {
                    res.Ok = false;
                    res.Error = "生成目标主 GPT 自检失败: " + string.Join("; ", vOutMain.Errors.ToArray());
                    return res;
                }

                GptImage outBakGpt = checkMain.BuildBackupImage();
                byte[] outBakBytes = outBakGpt.Serialize();
                GptVerifyResult vOutBak = Verify(Parse(outBakBytes), expectLayout, vm.ActiveSlot);
                if (!vOutBak.Ok)
                {
                    res.Ok = false;
                    res.Error = "生成目标备 GPT 自检失败: " + string.Join("; ", vOutBak.Errors.ToArray());
                    return res;
                }

                string mainOutPath = Path.Combine(outDir, "gpt_main4_" + mode + "_" + slotTag + ".bin");
                string bakOutPath = Path.Combine(outDir, "gpt_backup4_" + mode + "_" + slotTag + ".bin");
                File.WriteAllBytes(mainOutPath, outMainBytes);
                File.WriteAllBytes(bakOutPath, outBakBytes);

                byte[] fbBothBytes = BuildFastbootBothBytes(checkMain);
                string fbBothPath = Path.Combine(outDir, "Fastboot_GPT_both4_" + mode + "_" + slotTag + ".bin");
                File.WriteAllBytes(fbBothPath, fbBothBytes);

                bool changed = !CryptoHelper.BytesEqual(outMainBytes, rawMain);
                if (renamed.Count == 0 && changed)
                {
                    renamed.Add("fix-vbmeta_b-typeguid(slot_" + vm.ActiveSlot + ")");
                }

                res.Ok = true;
                res.TargetLayout = vOutMain.Layout;
                res.Changed = changed;
                res.RenamedSummary = renamed.Count > 0 ? string.Join(", ", renamed.ToArray()) : "none";
                res.BackupPartEntryLba = outBakGpt.PartEntryLba;
                res.BackupHeaderLba = outBakGpt.CurrentLba;
                res.PrimaryTargetPath = mainOutPath;
                res.BackupTargetPath = bakOutPath;
                res.PrimaryTargetSha256 = CryptoHelper.Sha256Bytes(outMainBytes);
                res.BackupTargetSha256 = CryptoHelper.Sha256Bytes(outBakBytes);
                res.FastbootBothTargetPath = fbBothPath;
                return res;
            }
            catch (Exception ex)
            {
                res.Ok = false;
                res.Error = ex.Message;
                return res;
            }
        }

        public static void SwitchActiveSlot(GptImage gpt, string targetSlot)
        {
            if (targetSlot != "a" && targetSlot != "b")
                throw new ArgumentException("Unsupported targetSlot: " + targetSlot);

            string currentSlot, currentSrc;
            DetectActiveSlot(gpt, out currentSlot, out currentSrc);
            if (currentSlot != "a" && currentSlot != "b")
                throw new InvalidOperationException("无法识别输入 GPT 的当前活动槽位: " + currentSlot);

            string otherSlot = (targetSlot == "a") ? "b" : "a";

            if (targetSlot != currentSlot)
            {
                Dictionary<string, GptEntry> byName = new Dictionary<string, GptEntry>();
                List<string> bases = new List<string>();
                HashSet<string> seen = new HashSet<string>();
                for (int i = 0; i < gpt.Entries.Count; i++)
                {
                    GptEntry e = gpt.Entries[i];
                    if (e.IsEmpty) continue;
                    byName[e.Name] = e;
                    if (e.Name.EndsWith("_a") || e.Name.EndsWith("_b"))
                    {
                        string b = e.Name.Substring(0, e.Name.Length - 2);
                        if (!seen.Contains(b)) { seen.Add(b); bases.Add(b); }
                    }
                }
                for (int i = 0; i < bases.Count; i++)
                {
                    GptEntry ea = null, eb = null;
                    byName.TryGetValue(bases[i] + "_a", out ea);
                    byName.TryGetValue(bases[i] + "_b", out eb);
                    if (ea != null && eb != null)
                    {
                        byte[] tmp = ea.TypeGuid;
                        ea.TypeGuid = eb.TypeGuid;
                        eb.TypeGuid = tmp;
                    }
                }
            }

            GptEntry vbA = gpt.FindEntry("vbmeta_a");
            GptEntry xbA = gpt.FindEntry("xbmeta_a");
            GptEntry vbB = gpt.FindEntry("vbmeta_b");
            if (vbA == null && vbB != null)
            {
                vbB.TypeGuid = (targetSlot == "b") ? (byte[])VbmetaActiveTypeGuid.Clone() : (byte[])InactiveTypeGuid.Clone();
            }
            if (xbA != null)
            {
                xbA.TypeGuid = (byte[])InactiveTypeGuid.Clone();
            }

            // 关键修复：若输入为产线 gpt_main4.bin（currentSrc == "type_guid"，A/B 属性位全 0），
            // 即使 targetSlot == currentSlot 也必须写入标准高通可启动 A/B 属性位，否则重启后 ABL 判无可用槽位直进原厂 Fastboot！
            if (targetSlot == currentSlot && currentSrc == "attributes")
                return;

            const ulong PART_ATT_AB_ALL_MASK = 0xFFUL << 48;
            const ulong ACTIVE_BOOT_BITS    = (3UL << 48) | (1UL << 50) | (6UL << 51) | (1UL << 54);
            const ulong INACTIVE_BOOT_BITS  = (2UL << 48) | (6UL << 51) | (1UL << 54);
            const ulong ACTIVE_OTHER_BITS   = (3UL << 48) | (1UL << 50) | (7UL << 51) | (1UL << 54);
            const ulong INACTIVE_OTHER_BITS = (2UL << 48) | (7UL << 51) | (1UL << 54);

            string bootTgt = "boot_" + targetSlot;
            string bootOth = "boot_" + otherSlot;
            string sufTgt  = "_" + targetSlot;
            string sufOth  = "_" + otherSlot;

            for (int i = 0; i < gpt.Entries.Count; i++)
            {
                GptEntry e = gpt.Entries[i];
                if (e.IsEmpty) continue;
                string nm = e.Name;
                if (nm == bootTgt)
                    e.Attrs = (e.Attrs & ~PART_ATT_AB_ALL_MASK) | ACTIVE_BOOT_BITS;
                else if (nm == bootOth)
                    e.Attrs = (e.Attrs & ~PART_ATT_AB_ALL_MASK) | INACTIVE_BOOT_BITS;
                else if (nm.EndsWith(sufTgt))
                    e.Attrs = (e.Attrs & ~PART_ATT_AB_ALL_MASK) | ACTIVE_OTHER_BITS;
                else if (nm.EndsWith(sufOth))
                    e.Attrs = (e.Attrs & ~PART_ATT_AB_ALL_MASK) | INACTIVE_OTHER_BITS;
            }
        }

        public static GptPatchPlanResult PatchMainGptForFastboot(string mainPath, string outDir, string mode, string expectSlot)
        {
            GptPatchPlanResult res = new GptPatchPlanResult();
            try
            {
                byte[] rawMain = File.ReadAllBytes(mainPath);
                GptImage mainGpt = Parse(rawMain);
                GptVerifyResult vm = Verify(mainGpt, "any", "any");
                List<string> hardMain = FilterHardInputErrors(vm);
                if (hardMain.Count > 0)
                {
                    res.Ok = false;
                    res.Error = "输入的 gpt_main4 自检失败: " + string.Join("; ", hardMain.ToArray());
                    return res;
                }

                string targetSlot = (!string.IsNullOrEmpty(expectSlot) && expectSlot != "any") ? expectSlot : vm.ActiveSlot;
                if (targetSlot != "a" && targetSlot != "b")
                {
                    res.Ok = false;
                    res.Error = "无法确定目标活动槽位: " + targetSlot;
                    return res;
                }

                Directory.CreateDirectory(outDir);
                string slotTag = targetSlot.ToUpperInvariant();

                // 同步生成一份带合法 A/B 启动属性的原厂恢复双端表（供随时一键还原）
                GptImage stockWork = mainGpt.Clone();
                SwitchActiveSlot(stockWork, targetSlot);
                if (ClassifyLayout(stockWork) == "noavb-rename") ApplyNoAvbRestore(stockWork);
                stockWork.RecomputeCrcs();
                if (ClassifyLayout(stockWork) == "stock")
                {
                    byte[] stockFb = BuildFastbootBothBytes(stockWork);
                    string stockFbPath = Path.Combine(outDir, "Stock_GPT_both4_" + slotTag + ".bin");
                    File.WriteAllBytes(stockFbPath, stockFb);
                    res.FastbootBothStockPath = stockFbPath;
                }

                GptImage work = mainGpt.Clone();
                SwitchActiveSlot(work, targetSlot);
                List<string> renamed = (mode == "restore") ? ApplyNoAvbRestore(work) : ApplyNoAvbRename(work);
                string expectLayout = (mode == "restore") ? "stock" : "noavb-rename";
                work.RecomputeCrcs();

                byte[] outMainBytes = work.Serialize();
                GptImage checkMain = Parse(outMainBytes);
                GptVerifyResult vOut = Verify(checkMain, expectLayout, targetSlot);
                if (!vOut.Ok)
                {
                    res.Ok = false;
                    res.Error = "修补后 GPT 自检失败: " + string.Join("; ", vOut.Errors.ToArray());
                    return res;
                }

                byte[] fbBoth = BuildFastbootBothBytes(checkMain);
                string fbPath = Path.Combine(outDir, "Fastboot_GPT_both4_" + mode + "_" + slotTag + ".bin");
                File.WriteAllBytes(fbPath, fbBoth);

                res.Ok = true;
                res.LiveLayout = vm.Layout;
                res.TargetLayout = vOut.Layout;
                res.ActiveSlot = targetSlot;
                res.ActiveSlotSource = vOut.ActiveSlotSource;
                res.SectorSize = mainGpt.SectorSize;
                res.PartCount = vm.PartCount;
                res.Changed = !CryptoHelper.BytesEqual(outMainBytes, rawMain);
                res.RenamedSummary = renamed.Count > 0 ? string.Join(", ", renamed.ToArray()) : "none";
                res.FastbootBothTargetPath = fbPath;
                res.PrimaryTargetSha256 = CryptoHelper.Sha256Bytes(fbBoth);
                return res;
            }
            catch (Exception ex)
            {
                res.Ok = false;
                res.Error = ex.Message;
                return res;
            }
        }
    }

    public class PablImageCheckResult
    {
        public bool Ok;
        public string Error;
        public string DeviceSpec;
        public string[] Aliases = new string[0];
        public uint HeaderVersion;
        public ulong PurePayloadEnd;
        public string Sha256;
    }

    public class BootInspectResult
    {
        public bool Ok;
        public string Error;
        public bool IsPablFront;
        public string FrontDeviceSpec;
        public bool HasValidPabt;
        public bool HasAvbFooter;
        public ulong PartitionSize;
        public uint HeaderVersion;
        public ulong PurePayloadEnd;
        public string Summary;
    }

    public class TrailingPackResult
    {
        public bool Ok;
        public string Error;
        public string Warning;
        public string ModeUsed;
        public string OutputSha256;
        public string ReconstructedSha256;
        public long OutputSize;
    }

    public static class TrailingBootEngine
    {
        public const ulong PABL_BOOT_META_OFFSET    = 0x007FF000UL;
        public const ulong PABL_BOOT_PAYLOAD_OFFSET = 0x00800000UL;
        public const ulong PABL_BOOT_PAGE_SIZE      = 4096UL;
        public const uint  PABL_TRAILING_BOOT_MAGIC = 0x54424150u; // 'PABT'
        public const ushort PABL_TRAILING_BOOT_VER  = 1;
        public const uint  PABL_TB_FLAG_ZERO_TRIMMED = 0x00000002u;
        public const uint  PABL_TB_FLAG_AVB_COMPACTED = 0x00000004u;
        public const uint  PABL_TB_FLAG_LOSSLESS_AVB  = 0x00000008u;
        public const ulong AVB_FOOTER_SIZE          = 64UL;
        public const ulong AVB_GKI_MAX_EXTRA_SIZE   = 0x10000UL;
        public const ulong PABL_TB_MAX_VBMETA_SIZE  = 0x00100000UL;

        public static bool ComputeBootPayloadEnd(byte[] hdr, ulong totalSize, out ulong pureEnd, out uint hdrVer, out string err)
        {
            pureEnd = 0; hdrVer = 0; err = "";
            if (hdr == null || hdr.Length < 4096 || totalSize < 4096)
            {
                err = "Boot 镜像头过小。";
                return false;
            }
            if (Encoding.ASCII.GetString(hdr, 0, 8) != "ANDROID!")
            {
                err = "缺少 ANDROID! 魔数。";
                return false;
            }
            uint ksz = CryptoHelper.ReadLe32(hdr, 8);
            uint ver = CryptoHelper.ReadLe32(hdr, 40);
            if (ver > 4u)
            {
                err = "不支持的 BootImg header_version: " + ver;
                return false;
            }
            ulong total;
            if (ver <= 2u)
            {
                uint rsz = CryptoHelper.ReadLe32(hdr, 16);
                uint ssz = CryptoHelper.ReadLe32(hdr, 24);
                uint pg  = CryptoHelper.ReadLe32(hdr, 36);
                if (pg < 2048u || pg > 65536u || (pg & (pg - 1u)) != 0 || ksz == 0)
                {
                    err = "无效的 v0-v2 BootImg 头。";
                    return false;
                }
                total = (ulong)pg + CryptoHelper.AlignUp(ksz, pg) + CryptoHelper.AlignUp(rsz, pg) + CryptoHelper.AlignUp(ssz, pg);
                if (ver >= 1u) total += CryptoHelper.AlignUp(CryptoHelper.ReadLe32(hdr, 1632), pg);
                if (ver == 2u) total += CryptoHelper.AlignUp(CryptoHelper.ReadLe32(hdr, 1648), pg);
            }
            else
            {
                uint rsz = CryptoHelper.ReadLe32(hdr, 12);
                uint hsz = CryptoHelper.ReadLe32(hdr, 20);
                if (ksz == 0)
                {
                    err = "BootImg v3/v4 kernel_size 为 0。";
                    return false;
                }
                total = 4096UL + CryptoHelper.AlignUp(ksz, 4096UL) + CryptoHelper.AlignUp(rsz, 4096UL);
                if (ver == 4u)
                {
                    if (hsz < 1584u)
                    {
                        err = "无效的 v4 header_size: " + hsz;
                        return false;
                    }
                    total += CryptoHelper.AlignUp(CryptoHelper.ReadLe32(hdr, 1580), 4096UL);
                }
            }
            if (total > totalSize)
            {
                err = string.Format("Boot 镜像被截断: 需要 0x{0:x}, 实际 0x{1:x}", total, totalSize);
                return false;
            }
            pureEnd = total;
            hdrVer = ver;
            return true;
        }

        public static bool ExtractCmdlineDevice(byte[] hdr, out string deviceSpec, out string[] aliases, out string err)
        {
            deviceSpec = "";
            aliases = new string[0];
            err = "";
            if (hdr == null || hdr.Length < 4096 || Encoding.ASCII.GetString(hdr, 0, 8) != "ANDROID!")
            {
                err = "无效 BootImg 头。";
                return false;
            }
            uint ver = CryptoHelper.ReadLe32(hdr, 40);
            if (ver != 3u && ver != 4u)
            {
                err = "PABL-FB 需要 BootImg v3/v4（当前 v" + ver + "）。";
                return false;
            }
            string rawCmd = Encoding.ASCII.GetString(hdr, 44, 1536);
            int nul = rawCmd.IndexOf('\0');
            if (nul >= 0) rawCmd = rawCmd.Substring(0, nul);

            string[] tokens = rawCmd.Split(new char[] { ' ', '\t', '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
            List<string> aliasList = new List<string>();
            for (int i = 0; i < tokens.Length; i++)
            {
                string tok = tokens[i];
                if (tok.StartsWith("pabl_fb.device="))
                {
                    string v = tok.Substring("pabl_fb.device=".Length);
                    if (string.IsNullOrEmpty(v)) { err = "pabl_fb.device 为空。"; return false; }
                    if (!string.IsNullOrEmpty(deviceSpec) && !string.Equals(deviceSpec, v, StringComparison.OrdinalIgnoreCase))
                    {
                        err = "pabl_fb.device 存在冲突定义。";
                        return false;
                    }
                    deviceSpec = v;
                }
                else if (tok.StartsWith("pabl_fb.aliases="))
                {
                    string v = tok.Substring("pabl_fb.aliases=".Length);
                    string[] parts = v.Split(',');
                    for (int k = 0; k < parts.Length; k++)
                    {
                        string dec = parts[k].Replace("%20", " ");
                        if (!string.IsNullOrEmpty(dec) && !aliasList.Contains(dec))
                            aliasList.Add(dec);
                    }
                }
            }
            if (string.IsNullOrEmpty(deviceSpec))
            {
                err = "镜像缺少 pabl_fb.device= 设备标识（不是合法的 PABL-FB v3+ 固件）。";
                return false;
            }
            aliases = aliasList.ToArray();
            return true;
        }

        private static bool VerifyUefiKernelMagic(byte[] imgBytes, uint ksz, out string err)
        {
            err = "";
            if (4096 + ksz > imgBytes.Length || ksz < 18)
            {
                err = "UEFI 内核载荷越界或过小。";
                return false;
            }
            byte[] probe = new byte[256];
            int probeLen = 0;
            if (imgBytes[4096] == 0x1F && imgBytes[4097] == 0x8B && imgBytes[4098] == 0x08)
            {
                try
                {
                    using (MemoryStream ms = new MemoryStream(imgBytes, 4096, (int)ksz))
                    using (GZipStream gz = new GZipStream(ms, CompressionMode.Decompress))
                    {
                        byte[] buf = new byte[32768];
                        int n;
                        while ((n = gz.Read(buf, 0, buf.Length)) > 0)
                        {
                            if (probeLen < probe.Length)
                            {
                                int cp = Math.Min(probe.Length - probeLen, n);
                                Buffer.BlockCopy(buf, 0, probe, probeLen, cp);
                                probeLen += cp;
                            }
                        }
                    }
                }
                catch (Exception ex)
                {
                    err = "GZip UEFI 载荷损坏: " + ex.Message;
                    return false;
                }
            }
            else
            {
                probeLen = (int)Math.Min((uint)probe.Length, ksz);
                Buffer.BlockCopy(imgBytes, 4096, probe, 0, probeLen);
            }

            if (probeLen < 0xA0)
            {
                err = "解压后 UEFI 载荷过小。";
                return false;
            }
            if (Encoding.ASCII.GetString(probe, 0x38, 4) != "ARMd")
            {
                err = "缺少 BootShim ARM64 魔数 ARMd (+0x38)。";
                return false;
            }
            if (Encoding.ASCII.GetString(probe, 0x98, 4) != "_FVH")
            {
                err = "缺少 UEFI _FVH 固件卷魔数 (+0x98)。";
                return false;
            }
            return true;
        }

        public static PablImageCheckResult ValidateFrontPablFile(string imgPath, string expectedDeviceSpec, string expectedSha256)
        {
            PablImageCheckResult r = new PablImageCheckResult();
            try
            {
                byte[] data = File.ReadAllBytes(imgPath);
                r.Sha256 = CryptoHelper.Sha256Bytes(data);
                if (!string.IsNullOrEmpty(expectedSha256) &&
                    !string.Equals(r.Sha256, expectedSha256, StringComparison.OrdinalIgnoreCase))
                {
                    r.Ok = false;
                    r.Error = "固件 SHA-256 校验失败！期望=" + expectedSha256 + "，实际=" + r.Sha256;
                    return r;
                }

                ulong pureEnd; uint hdrVer; string err;
                if (!ComputeBootPayloadEnd(data, (ulong)data.Length, out pureEnd, out hdrVer, out err))
                {
                    r.Ok = false; r.Error = err; return r;
                }
                if (hdrVer != 3u && hdrVer != 4u)
                {
                    r.Ok = false; r.Error = "PABL-FB 镜像必须是 BootImg v3/v4。"; return r;
                }
                uint ksz = CryptoHelper.ReadLe32(data, 8);
                uint rsz = CryptoHelper.ReadLe32(data, 12);
                if (ksz == 0 || rsz != 0)
                {
                    r.Ok = false; r.Error = "PABL-FB 布局无效 (ksz=" + ksz + ", rsz=" + rsz + ")。"; return r;
                }
                if (pureEnd > PABL_BOOT_META_OFFSET)
                {
                    r.Ok = false; r.Error = "PABL-FB 体积超过前段上限 0x7FF000。"; return r;
                }
                if ((ulong)data.Length > pureEnd && !CryptoHelper.IsAllZero(data, (int)pureEnd, data.Length - (int)pureEnd))
                {
                    r.Ok = false; r.Error = "PABL-FB 有效载荷之后存在非零残留数据。"; return r;
                }
                string devSpec; string[] aliases;
                if (!ExtractCmdlineDevice(data, out devSpec, out aliases, out err))
                {
                    r.Ok = false; r.Error = err; return r;
                }
                if (!VerifyUefiKernelMagic(data, ksz, out err))
                {
                    r.Ok = false; r.Error = err; return r;
                }
                if (!string.IsNullOrEmpty(expectedDeviceSpec) &&
                    !string.Equals(devSpec, expectedDeviceSpec, StringComparison.OrdinalIgnoreCase))
                {
                    r.Ok = false;
                    r.Error = "固件机型标识不匹配！固件标识=" + devSpec + "，目标机型=" + expectedDeviceSpec + "（已强制拦截，防止刷错机型变砖）";
                    return r;
                }

                r.Ok = true;
                r.DeviceSpec = devSpec;
                r.Aliases = aliases;
                r.HeaderVersion = hdrVer;
                r.PurePayloadEnd = pureEnd;
                return r;
            }
            catch (Exception ex)
            {
                r.Ok = false;
                r.Error = ex.Message;
                return r;
            }
        }

        private static bool VerifyPabtMetaAndPayload(FileStream fs, out ulong payloadSize, out uint flags, out ulong origImgSz, out ulong origVbOff, out ulong origPartSz, out uint payloadCrc, out string err)
        {
            payloadSize = 0; flags = 0; origImgSz = 0; origVbOff = 0; origPartSz = 0; payloadCrc = 0; err = "";
            if ((ulong)fs.Length < PABL_BOOT_PAYLOAD_OFFSET + 4096UL)
            {
                err = "分区镜像小于 8MiB。";
                return false;
            }
            byte[] metaBlk = new byte[4096];
            fs.Position = (long)PABL_BOOT_META_OFFSET;
            if (ReadFull(fs, metaBlk, 0, 4096) != 4096)
            {
                err = "读取 PABT 元数据失败。";
                return false;
            }
            uint magic = CryptoHelper.ReadLe32(metaBlk, 0);
            ushort ver = (ushort)(metaBlk[4] | (metaBlk[5] << 8));
            ushort hsz = (ushort)(metaBlk[6] | (metaBlk[7] << 8));
            ulong poff = CryptoHelper.ReadLe64(metaBlk, 8);
            ulong psz  = CryptoHelper.ReadLe64(metaBlk, 16);
            // offset 24: header_version (4B)
            uint fl    = CryptoHelper.ReadLe32(metaBlk, 28);
            uint pcrc  = CryptoHelper.ReadLe32(metaBlk, 32);
            ulong oisz = CryptoHelper.ReadLe64(metaBlk, 36);
            ulong ovbo = CryptoHelper.ReadLe64(metaBlk, 44);
            ulong opsz = CryptoHelper.ReadLe64(metaBlk, 52);
            uint mcrc  = CryptoHelper.ReadLe32(metaBlk, 60);

            if (magic != PABL_TRAILING_BOOT_MAGIC || ver != PABL_TRAILING_BOOT_VER || hsz != 64)
            {
                err = "未检测到有效 PABT 元数据。";
                return false;
            }
            uint calcMcrc = CryptoHelper.Crc32Update(0u, metaBlk, 0, 60);
            if (calcMcrc != mcrc)
            {
                err = string.Format("PABT 元数据 CRC32 校验失败 (got 0x{0:x8}, exp 0x{1:x8})", calcMcrc, mcrc);
                return false;
            }
            if (poff != PABL_BOOT_PAYLOAD_OFFSET || psz < 4096UL || poff + psz > (ulong)fs.Length)
            {
                err = "PABT 载荷偏移或长度越界。";
                return false;
            }

            // 校验尾随 payload CRC32
            fs.Position = (long)poff;
            byte[] buf = new byte[65536];
            ulong rem = psz;
            uint calcPcrc = 0u;
            while (rem > 0)
            {
                int want = (int)Math.Min((ulong)buf.Length, rem);
                int got = ReadFull(fs, buf, 0, want);
                if (got != want) { err = "读取尾随内核载荷失败。"; return false; }
                calcPcrc = CryptoHelper.Crc32Update(calcPcrc, buf, 0, got);
                rem -= (ulong)got;
            }
            if (calcPcrc != pcrc)
            {
                err = string.Format("尾随内核 CRC32 校验失败 (got 0x{0:x8}, exp 0x{1:x8})", calcPcrc, pcrc);
                return false;
            }

            payloadSize = psz; flags = fl; origImgSz = oisz; origVbOff = ovbo; origPartSz = opsz; payloadCrc = pcrc;
            return true;
        }

        private static int ReadFull(Stream s, byte[] buf, int off, int count)
        {
            int done = 0;
            while (done < count)
            {
                int n = s.Read(buf, off + done, count - done);
                if (n <= 0) break;
                done += n;
            }
            return done;
        }

        private static bool IsStreamRegionZero(FileStream fs, ulong offset, ulong length)
        {
            fs.Position = (long)offset;
            byte[] buf = new byte[65536];
            ulong rem = length;
            while (rem > 0)
            {
                int want = (int)Math.Min((ulong)buf.Length, rem);
                int got = ReadFull(fs, buf, 0, want);
                if (got != want) return false;
                if (!CryptoHelper.IsAllZero(buf, 0, got)) return false;
                rem -= (ulong)got;
            }
            return true;
        }

        private static bool FindNonZeroSpan(FileStream fs, ulong offset, ulong length, out ulong firstOff, out ulong lastOff, out ulong nonZeroCount)
        {
            firstOff = 0; lastOff = 0; nonZeroCount = 0;
            bool found = false;
            fs.Position = (long)offset;
            byte[] buf = new byte[65536];
            ulong pos = offset;
            ulong rem = length;
            while (rem > 0)
            {
                int want = (int)Math.Min((ulong)buf.Length, rem);
                int got = ReadFull(fs, buf, 0, want);
                if (got != want) { firstOff = pos; lastOff = pos; nonZeroCount = 1; return true; }
                for (int i = 0; i < got; i++)
                {
                    if (buf[i] != 0)
                    {
                        ulong cur = pos + (ulong)i;
                        if (!found) { firstOff = cur; found = true; }
                        lastOff = cur;
                        nonZeroCount++;
                    }
                }
                pos += (ulong)got;
                rem -= (ulong)got;
            }
            return found;
        }

        private static string FormatNonZeroDiag(FileStream fs, string regionName, ulong regStart, ulong regEnd, ulong firstOff, ulong lastOff, ulong nonZeroCount, ulong origImgSz, ulong vbOff, ulong vbSz, ulong fstart, ulong stockSize)
        {
            byte[] head = new byte[16];
            int headLen = (int)Math.Min(16UL, stockSize > firstOff ? stockSize - firstOff : 0UL);
            if (headLen > 0)
            {
                fs.Position = (long)firstOff;
                headLen = ReadFull(fs, head, 0, headLen);
            }
            StringBuilder hx = new StringBuilder();
            StringBuilder asc = new StringBuilder();
            for (int i = 0; i < headLen; i++)
            {
                hx.Append(head[i].ToString("x2"));
                asc.Append((head[i] >= 0x20 && head[i] <= 0x7E) ? (char)head[i] : '.');
            }
            string extra = "";
            if (headLen >= 4 && Encoding.ASCII.GetString(head, 0, 4) == "AVBf" && firstOff + 64UL <= stockSize)
            {
                byte[] df = new byte[64];
                fs.Position = (long)firstOff;
                if (ReadFull(fs, df, 0, 64) == 64)
                {
                    uint dMaj = CryptoHelper.ReadBe32(df, 4);
                    ulong dOrig = CryptoHelper.ReadBe64(df, 12);
                    ulong dVbo = CryptoHelper.ReadBe64(df, 20);
                    ulong dVbs = CryptoHelper.ReadBe64(df, 28);
                    extra = string.Format(", strayAVBf(v={0}, orig=0x{1:x}, vb=0x{2:x}+0x{3:x})", dMaj, dOrig, dVbo, dVbs);
                }
            }
            return string.Format(
                "原厂 boot 在 payload/vbmeta/footer 之间存在非零未知数据: region={0} [0x{1:x}..0x{2:x}), first=0x{3:x} ({4:F2} MiB), last=0x{5:x}, nonZeroBytes={6}, head16={7} ({8}){9}; orig=0x{10:x}, vb=0x{11:x}+0x{12:x}, footer=0x{13:x}, size=0x{14:x}",
                regionName, regStart, regEnd, firstOff, firstOff / 1048576.0, lastOff, nonZeroCount,
                hx.ToString(), asc.ToString(), extra, origImgSz, vbOff, vbSz, fstart, stockSize);
        }

        private static string Sha256FileWithZeroedRange(string path, ulong zeroOff, ulong zeroLen)
        {
            using (SHA256 sha = SHA256.Create())
            using (FileStream fs = File.OpenRead(path))
            {
                byte[] buf = new byte[65536];
                ulong pos = 0;
                ulong total = (ulong)fs.Length;
                ulong zEnd = zeroOff + zeroLen;
                while (pos < total)
                {
                    int want = (int)Math.Min((ulong)buf.Length, total - pos);
                    int got = ReadFull(fs, buf, 0, want);
                    if (got <= 0) break;
                    ulong chunkEnd = pos + (ulong)got;
                    if (chunkEnd > zeroOff && pos < zEnd)
                    {
                        ulong oStart = Math.Max(pos, zeroOff) - pos;
                        ulong oEnd = Math.Min(chunkEnd, zEnd) - pos;
                        Array.Clear(buf, (int)oStart, (int)(oEnd - oStart));
                    }
                    sha.TransformBlock(buf, 0, got, null, 0);
                    pos += (ulong)got;
                }
                sha.TransformFinalBlock(new byte[0], 0, 0);
                return CryptoHelper.BytesToHex(sha.Hash);
            }
        }

        public static BootInspectResult InspectBootImage(string path)
        {
            BootInspectResult r = new BootInspectResult();
            try
            {
                using (FileStream fs = File.OpenRead(path))
                {
                    r.PartitionSize = (ulong)fs.Length;
                    byte[] hdr = new byte[4096];
                    if (ReadFull(fs, hdr, 0, 4096) != 4096)
                    {
                        r.Ok = false; r.Error = "boot 镜像不足 4096 字节。"; return r;
                    }
                    ulong pureEnd; uint hdrVer; string err;
                    if (!ComputeBootPayloadEnd(hdr, r.PartitionSize, out pureEnd, out hdrVer, out err))
                    {
                        r.Ok = false; r.Error = err; return r;
                    }
                    r.HeaderVersion = hdrVer;
                    r.PurePayloadEnd = pureEnd;

                    string devSpec; string[] aliases; string derr;
                    if (ExtractCmdlineDevice(hdr, out devSpec, out aliases, out derr))
                    {
                        r.IsPablFront = true;
                        r.FrontDeviceSpec = devSpec;
                    }

                    ulong psz, oisz, ovbo, opsz; uint fl, pcrc; string perr;
                    if (VerifyPabtMetaAndPayload(fs, out psz, out fl, out oisz, out ovbo, out opsz, out pcrc, out perr))
                    {
                        r.HasValidPabt = true;
                    }

                    if (r.PartitionSize >= pureEnd + AVB_FOOTER_SIZE)
                    {
                        byte[] footer = new byte[64];
                        fs.Position = (long)(r.PartitionSize - AVB_FOOTER_SIZE);
                        if (ReadFull(fs, footer, 0, 64) == 64 && Encoding.ASCII.GetString(footer, 0, 4) == "AVBf")
                        {
                            r.HasAvbFooter = true;
                        }
                    }

                    r.Ok = true;
                    if (r.IsPablFront)
                        r.Summary = string.Format("已安装 PABL-FB ({0}), TrailingBoot={1}", r.FrontDeviceSpec, r.HasValidPabt ? "有效" : "缺失");
                    else
                        r.Summary = string.Format("Android BootImg v{0} (payload=0x{1:x}, AVB={2})", hdrVer, pureEnd, r.HasAvbFooter ? "有" : "无");
                    return r;
                }
            }
            catch (Exception ex)
            {
                r.Ok = false; r.Error = ex.Message; return r;
            }
        }

        private static string ReconstructStockBootSha256(string packedPath, out string err)
        {
            err = "";
            using (FileStream fs = File.OpenRead(packedPath))
            {
                ulong psz, origImgSz, origVbOff, origPartSz; uint flags, pcrc;
                if (!VerifyPabtMetaAndPayload(fs, out psz, out flags, out origImgSz, out origVbOff, out origPartSz, out pcrc, out err))
                    return null;

                if ((flags & (PABL_TB_FLAG_LOSSLESS_AVB | PABL_TB_FLAG_AVB_COMPACTED)) !=
                    (PABL_TB_FLAG_LOSSLESS_AVB | PABL_TB_FLAG_AVB_COMPACTED))
                {
                    err = "非无损 AVB 尾随镜像。";
                    return null;
                }

                ulong vbSz = psz - origImgSz - AVB_FOOTER_SIZE;
                ulong footerStart = origPartSz - AVB_FOOTER_SIZE;
                using (SHA256 sha = SHA256.Create())
                {
                    byte[] buf = new byte[65536];
                    byte[] zbuf = new byte[65536];

                    // 1. [0 .. origImgSz)
                    fs.Position = (long)PABL_BOOT_PAYLOAD_OFFSET;
                    ulong rem = origImgSz;
                    while (rem > 0)
                    {
                        int want = (int)Math.Min((ulong)buf.Length, rem);
                        int got = ReadFull(fs, buf, 0, want);
                        if (got != want) { err = "回溯读取内核失败。"; return null; }
                        sha.TransformBlock(buf, 0, got, null, 0);
                        rem -= (ulong)got;
                    }

                    // 2. zero gap [origImgSz .. origVbOff)
                    rem = origVbOff - origImgSz;
                    while (rem > 0)
                    {
                        int want = (int)Math.Min((ulong)zbuf.Length, rem);
                        sha.TransformBlock(zbuf, 0, want, null, 0);
                        rem -= (ulong)want;
                    }

                    // 3. vbmeta
                    byte[] vb = new byte[vbSz];
                    fs.Position = (long)(PABL_BOOT_PAYLOAD_OFFSET + origImgSz);
                    if (ReadFull(fs, vb, 0, (int)vbSz) != (int)vbSz) { err = "回溯读取 vbmeta 失败。"; return null; }
                    sha.TransformBlock(vb, 0, vb.Length, null, 0);

                    // 4. zero gap [origVbOff + vbSz .. footerStart)
                    rem = footerStart - (origVbOff + vbSz);
                    while (rem > 0)
                    {
                        int want = (int)Math.Min((ulong)zbuf.Length, rem);
                        sha.TransformBlock(zbuf, 0, want, null, 0);
                        rem -= (ulong)want;
                    }

                    // 5. reconstructed footer
                    byte[] footer = new byte[64];
                    fs.Position = (long)(PABL_BOOT_PAYLOAD_OFFSET + origImgSz + vbSz);
                    if (ReadFull(fs, footer, 0, 64) != 64) { err = "回溯读取 AVBf 失败。"; return null; }
                    CryptoHelper.WriteBe64(footer, 12, origImgSz);
                    CryptoHelper.WriteBe64(footer, 20, origVbOff);
                    sha.TransformFinalBlock(footer, 0, 64);

                    return CryptoHelper.BytesToHex(sha.Hash);
                }
            }
        }

        public static TrailingPackResult PackLosslessTrailingBoot(string pablImgPath, string stockBootPath, string outputPath, long targetPartBytes, bool allowNonAvb)
        {
            TrailingPackResult r = new TrailingPackResult();
            try
            {
                byte[] frontBuf = File.ReadAllBytes(pablImgPath);
                ulong frontPureEnd; uint frontVer; string err;
                if (!ComputeBootPayloadEnd(frontBuf, (ulong)frontBuf.Length, out frontPureEnd, out frontVer, out err))
                {
                    r.Ok = false; r.Error = "PABL-FB 头无效: " + err; return r;
                }
                ulong frontAligned = CryptoHelper.AlignUp(frontPureEnd, PABL_BOOT_PAGE_SIZE);
                if (frontAligned > PABL_BOOT_META_OFFSET)
                {
                    r.Ok = false; r.Error = "PABL-FB 体积超过 0x7FF000。"; return r;
                }

                string stockSha = CryptoHelper.Sha256File(stockBootPath);
                using (FileStream sfs = File.OpenRead(stockBootPath))
                {
                    ulong stockSize = (ulong)sfs.Length;
                    if ((ulong)targetPartBytes < stockSize)
                    {
                        r.Ok = false; r.Error = "目标分区尺寸小于备份 boot 尺寸。"; return r;
                    }
                    byte[] shdr = new byte[4096];
                    if (ReadFull(sfs, shdr, 0, 4096) != 4096)
                    {
                        r.Ok = false; r.Error = "原厂 boot 不足 4096 字节。"; return r;
                    }
                    ulong stockPureEnd; uint stockVer;
                    if (!ComputeBootPayloadEnd(shdr, stockSize, out stockPureEnd, out stockVer, out err))
                    {
                        r.Ok = false; r.Error = "原厂 boot 解析失败: " + err; return r;
                    }

                    bool hasLosslessAvb = false;
                    bool hasDupAvbFooter = false;
                    ulong dupAvbFooterOff = 0;
                    ulong origImgSz = 0, origVbOff = 0, vbSz = 0;
                    byte[] rewrittenFooter = null;

                    if (stockSize >= stockPureEnd + AVB_FOOTER_SIZE)
                    {
                        byte[] footer = new byte[64];
                        sfs.Position = (long)(stockSize - AVB_FOOTER_SIZE);
                        if (ReadFull(sfs, footer, 0, 64) == 64 && Encoding.ASCII.GetString(footer, 0, 4) == "AVBf")
                        {
                            uint vmaj = CryptoHelper.ReadBe32(footer, 4);
                            ulong osz = CryptoHelper.ReadBe64(footer, 12);
                            ulong vbo = CryptoHelper.ReadBe64(footer, 20);
                            ulong vbs = CryptoHelper.ReadBe64(footer, 28);
                            ulong fstart = stockSize - AVB_FOOTER_SIZE;

                            if (vmaj != 1u || osz < stockPureEnd || vbo < osz ||
                                vbs < 256UL || vbs > PABL_TB_MAX_VBMETA_SIZE ||
                                vbo > fstart || vbs > (fstart - vbo))
                            {
                                r.Ok = false; r.Error = "原厂 boot 的 AVB Footer 元数据无效。"; return r;
                            }
                            if (osz > stockPureEnd)
                            {
                                ulong gap = osz - stockPureEnd;
                                if (gap > AVB_GKI_MAX_EXTRA_SIZE || (gap & 0xFFFUL) != 0)
                                {
                                    r.Ok = false; r.Error = "原厂 boot 存在非预期 pre-AVB 间隙。"; return r;
                                }
                            }
                            ulong preFirst, preLast, preCnt;
                            if (FindNonZeroSpan(sfs, osz, vbo - osz, out preFirst, out preLast, out preCnt))
                            {
                                r.Ok = false;
                                r.Error = FormatNonZeroDiag(sfs, "pre-vbmeta", osz, vbo, preFirst, preLast, preCnt, osz, vbo, vbs, fstart, stockSize);
                                return r;
                            }
                            ulong postStart = vbo + vbs;
                            ulong postFirst, postLast, postCnt;
                            if (FindNonZeroSpan(sfs, postStart, fstart - postStart, out postFirst, out postLast, out postCnt))
                            {
                                bool isExactDupFooter = false;
                                if (postFirst + 64UL <= fstart && postLast < postFirst + 64UL)
                                {
                                    byte[] dup = new byte[64];
                                    sfs.Position = (long)postFirst;
                                    if (ReadFull(sfs, dup, 0, 64) == 64 && CryptoHelper.BytesEqual(dup, footer))
                                    {
                                        isExactDupFooter = true;
                                        hasDupAvbFooter = true;
                                        dupAvbFooterOff = postFirst;
                                    }
                                }
                                if (!isExactDupFooter)
                                {
                                    r.Ok = false;
                                    r.Error = FormatNonZeroDiag(sfs, "post-vbmeta", postStart, fstart, postFirst, postLast, postCnt, osz, vbo, vbs, fstart, stockSize);
                                    return r;
                                }
                            }
                            byte[] vbHead = new byte[4];
                            sfs.Position = (long)vbo;
                            if (ReadFull(sfs, vbHead, 0, 4) != 4 || Encoding.ASCII.GetString(vbHead) != "AVB0")
                            {
                                r.Ok = false; r.Error = "原厂 boot 的 VBMeta 缺少 AVB0 魔数。"; return r;
                            }

                            hasLosslessAvb = true;
                            origImgSz = osz;
                            origVbOff = vbo;
                            vbSz = vbs;
                            rewrittenFooter = (byte[])footer.Clone();
                            CryptoHelper.WriteBe64(rewrittenFooter, 12, origImgSz);
                            CryptoHelper.WriteBe64(rewrittenFooter, 20, origImgSz);
                        }
                    }

                    if (!hasLosslessAvb && !allowNonAvb)
                    {
                        r.Ok = false;
                        r.Error = "NON_AVB_BOOT";
                        return r;
                    }

                    ulong storedSz = hasLosslessAvb ? (origImgSz + vbSz + AVB_FOOTER_SIZE) : stockPureEnd;
                    ulong alignedStored = CryptoHelper.AlignUp(storedSz, PABL_BOOT_PAGE_SIZE);
                    if (PABL_BOOT_PAYLOAD_OFFSET + alignedStored > (ulong)targetPartBytes)
                    {
                        r.Ok = false; r.Error = "打包后的尾随内核超出 boot 分区总容量。"; return r;
                    }

                    using (FileStream ofs = new FileStream(outputPath, FileMode.Create, FileAccess.ReadWrite, FileShare.None))
                    {
                        ofs.SetLength(targetPartBytes);

                        // 1. 写入前段 PABL-FB
                        ofs.Position = 0;
                        ofs.Write(frontBuf, 0, (int)frontPureEnd);

                        // 2. 写入尾随内核载荷并流式计算 CRC32
                        uint payloadCrc = 0u;
                        byte[] buf = new byte[65536];
                        ofs.Position = (long)PABL_BOOT_PAYLOAD_OFFSET;

                        if (hasLosslessAvb)
                        {
                            sfs.Position = 0;
                            ulong rem = origImgSz;
                            while (rem > 0)
                            {
                                int want = (int)Math.Min((ulong)buf.Length, rem);
                                int got = ReadFull(sfs, buf, 0, want);
                                if (got != want) { r.Ok = false; r.Error = "读取原厂 boot 失败。"; return r; }
                                payloadCrc = CryptoHelper.Crc32Update(payloadCrc, buf, 0, got);
                                ofs.Write(buf, 0, got);
                                rem -= (ulong)got;
                            }
                            byte[] vbBytes = new byte[vbSz];
                            sfs.Position = (long)origVbOff;
                            if (ReadFull(sfs, vbBytes, 0, (int)vbSz) != (int)vbSz)
                            {
                                r.Ok = false; r.Error = "读取原厂 vbmeta 失败。"; return r;
                            }
                            payloadCrc = CryptoHelper.Crc32Update(payloadCrc, vbBytes, 0, vbBytes.Length);
                            ofs.Write(vbBytes, 0, vbBytes.Length);

                            payloadCrc = CryptoHelper.Crc32Update(payloadCrc, rewrittenFooter, 0, 64);
                            ofs.Write(rewrittenFooter, 0, 64);
                        }
                        else
                        {
                            sfs.Position = 0;
                            ulong rem = stockPureEnd;
                            while (rem > 0)
                            {
                                int want = (int)Math.Min((ulong)buf.Length, rem);
                                int got = ReadFull(sfs, buf, 0, want);
                                if (got != want) { r.Ok = false; r.Error = "读取内核失败。"; return r; }
                                payloadCrc = CryptoHelper.Crc32Update(payloadCrc, buf, 0, got);
                                ofs.Write(buf, 0, got);
                                rem -= (ulong)got;
                            }
                        }

                        // 3. 写入 64B PABT 元数据块 @ 0x7FF000
                        byte[] metaBlk = new byte[4096];
                        uint flags = hasLosslessAvb
                            ? (PABL_TB_FLAG_AVB_COMPACTED | PABL_TB_FLAG_ZERO_TRIMMED | PABL_TB_FLAG_LOSSLESS_AVB)
                            : ((stockSize > stockPureEnd) ? PABL_TB_FLAG_ZERO_TRIMMED : 0u);

                        CryptoHelper.WriteLe32(metaBlk, 0, PABL_TRAILING_BOOT_MAGIC);
                        CryptoHelper.WriteLe16(metaBlk, 4, PABL_TRAILING_BOOT_VER);
                        CryptoHelper.WriteLe16(metaBlk, 6, 64);
                        CryptoHelper.WriteLe64(metaBlk, 8, PABL_BOOT_PAYLOAD_OFFSET);
                        CryptoHelper.WriteLe64(metaBlk, 16, storedSz);
                        CryptoHelper.WriteLe32(metaBlk, 24, stockVer);
                        CryptoHelper.WriteLe32(metaBlk, 28, flags);
                        CryptoHelper.WriteLe32(metaBlk, 32, payloadCrc);
                        CryptoHelper.WriteLe64(metaBlk, 36, hasLosslessAvb ? origImgSz : 0UL);
                        CryptoHelper.WriteLe64(metaBlk, 44, hasLosslessAvb ? origVbOff : 0UL);
                        CryptoHelper.WriteLe64(metaBlk, 52, hasLosslessAvb ? stockSize : 0UL);
                        uint metaCrc = CryptoHelper.Crc32Update(0u, metaBlk, 0, 60);
                        CryptoHelper.WriteLe32(metaBlk, 60, metaCrc);

                        ofs.Position = (long)PABL_BOOT_META_OFFSET;
                        ofs.Write(metaBlk, 0, 4096);
                        ofs.Flush(true);
                    }

                    // 4. 写盘前严苛自检
                    if (hasLosslessAvb)
                    {
                        string reconSha = ReconstructStockBootSha256(outputPath, out err);
                        if (string.IsNullOrEmpty(reconSha))
                        {
                            r.Ok = false; r.Error = "无损尾随自检失败: " + err; return r;
                        }
                        string expectedSha = hasDupAvbFooter ? Sha256FileWithZeroedRange(stockBootPath, dupAvbFooterOff, 64UL) : stockSha;
                        if (!string.Equals(reconSha, expectedSha, StringComparison.OrdinalIgnoreCase))
                        {
                            r.Ok = false;
                            r.Error = "无损回溯重建 SHA-256 不一致！expected=" + expectedSha + ", recon=" + reconSha;
                            return r;
                        }
                        if (hasDupAvbFooter)
                        {
                            r.Warning = string.Format("检测到重复 64B AVBf 尾签残留 @ 0x{0:x} ({1:F2} MiB)，与分区末尾 AVBf 完全一致，已安全清理残留副本（本地 backups 仍完整保留原始备份）。", dupAvbFooterOff, dupAvbFooterOff / 1048576.0);
                            r.ModeUsed = string.Format("LOSSLESS_V2 (已忽略重复 AVBf @ 0x{0:x})", dupAvbFooterOff);
                        }
                        else
                        {
                            r.ModeUsed = "LOSSLESS_V2 (含无损 AVB 还原校验)";
                        }
                        r.ReconstructedSha256 = reconSha;
                    }
                    else
                    {
                        using (FileStream vfs = File.OpenRead(outputPath))
                        {
                            ulong psz2, o1, o2, o3; uint f2, c2;
                            if (!VerifyPabtMetaAndPayload(vfs, out psz2, out f2, out o1, out o2, out o3, out c2, out err))
                            {
                                r.Ok = false; r.Error = "尾随容器自检失败: " + err; return r;
                            }
                        }
                        r.ModeUsed = "STANDARD_NON_AVB (无 AVB Footer 内核)";
                        r.ReconstructedSha256 = "";
                    }

                    r.Ok = true;
                    r.OutputSize = targetPartBytes;
                    r.OutputSha256 = CryptoHelper.Sha256File(outputPath);
                    return r;
                }
            }
            catch (Exception ex)
            {
                r.Ok = false; r.Error = ex.Message; return r;
            }
        }

        public static TrailingPackResult UpdateFrontPablOnly(string currentPhysBootPath, string newPablImgPath, string outputPath)
        {
            TrailingPackResult r = new TrailingPackResult();
            try
            {
                byte[] frontBuf = File.ReadAllBytes(newPablImgPath);
                ulong frontPureEnd; uint frontVer; string err;
                if (!ComputeBootPayloadEnd(frontBuf, (ulong)frontBuf.Length, out frontPureEnd, out frontVer, out err))
                {
                    r.Ok = false; r.Error = "新 PABL-FB 镜像无效: " + err; return r;
                }
                if (CryptoHelper.AlignUp(frontPureEnd, PABL_BOOT_PAGE_SIZE) > PABL_BOOT_META_OFFSET)
                {
                    r.Ok = false; r.Error = "新 PABL-FB 镜像超过 0x7FF000。"; return r;
                }

                // 拷贝整分区镜像后仅覆写前段 [0 .. 0x7FEFFF]，彻底保留 0x7FF000 元数据与 0x800000+ 尾随内核
                File.Copy(currentPhysBootPath, outputPath, true);
                using (FileStream ofs = new FileStream(outputPath, FileMode.Open, FileAccess.ReadWrite, FileShare.None))
                {
                    byte[] zeroFront = new byte[(int)PABL_BOOT_META_OFFSET];
                    Buffer.BlockCopy(frontBuf, 0, zeroFront, 0, (int)frontPureEnd);
                    ofs.Position = 0;
                    ofs.Write(zeroFront, 0, zeroFront.Length);
                    ofs.Flush(true);

                    ulong psz, o1, o2, o3; uint f2, c2;
                    if (!VerifyPabtMetaAndPayload(ofs, out psz, out f2, out o1, out o2, out o3, out c2, out err))
                    {
                        r.Ok = false; r.Error = "保留尾随内核后校验失败: " + err; return r;
                    }
                    r.OutputSize = ofs.Length;
                }

                r.Ok = true;
                r.ModeUsed = "FRONT_UPGRADE_ONLY (仅更新前段 PABL-FB，完整保留原尾随内核)";
                r.OutputSha256 = CryptoHelper.Sha256File(outputPath);
                r.ReconstructedSha256 = "";
                return r;
            }
            catch (Exception ex)
            {
                r.Ok = false; r.Error = ex.Message; return r;
            }
        }
    }

    public static class XzLzma2Decoder
    {
        private const int NumStates = 12;
        private const int NumPosSlotBits = 6;
        private const int NumLenToPosStates = 4;
        private const int MatchMinLen = 2;
        private const int NumAlignBits = 4;
        private const int StartPosModelIndex = 4;
        private const int EndPosModelIndex = 14;
        private const int NumFullDistances = 1 << (EndPosModelIndex >> 1);
        private const int NumPosBitsMax = 4;
        private const int NumLowBits = 3;
        private const int NumMidBits = 3;
        private const int NumHighBits = 8;
        private const int NumLowSymbols = 1 << NumLowBits;
        private const int NumMidSymbols = 1 << NumMidBits;
        private const int NumHighSymbols = 1 << NumHighBits;
        private const int BitModelTotal = 1 << 11;
        private const int NumMoveBits = 5;

        private sealed class RangeDecoder
        {
            private byte[] _buf;
            private int _pos;
            private int _end;
            public uint Range;
            public uint Code;

            public void Init(byte[] buf, int offset, int length)
            {
                if (length < 5) throw new InvalidDataException("LZMA range stream too short");
                if (buf[offset] != 0) throw new InvalidDataException("Invalid LZMA range init byte");
                _buf = buf;
                _pos = offset + 1;
                _end = offset + length;
                Range = 0xFFFFFFFFu;
                Code = 0;
                for (int i = 0; i < 4; i++)
                {
                    Code = (Code << 8) | _buf[_pos++];
                }
            }

            private void Normalize()
            {
                if (Range < 0x01000000u)
                {
                    if (_pos >= _end) throw new InvalidDataException("Unexpected EOF in LZMA range stream");
                    Range <<= 8;
                    Code = (Code << 8) | _buf[_pos++];
                }
            }

            public int DecodeBit(ushort[] probs, int index)
            {
                uint prob = probs[index];
                uint bound = (Range >> 11) * prob;
                if (Code < bound)
                {
                    Range = bound;
                    probs[index] = (ushort)(prob + ((BitModelTotal - prob) >> NumMoveBits));
                    Normalize();
                    return 0;
                }
                else
                {
                    Range -= bound;
                    Code -= bound;
                    probs[index] = (ushort)(prob - (prob >> NumMoveBits));
                    Normalize();
                    return 1;
                }
            }

            public int DecodeDirectBits(int numBits)
            {
                int res = 0;
                for (int i = numBits; i > 0; i--)
                {
                    Range >>= 1;
                    uint t = (Code - Range) >> 31;
                    Code -= Range & (t - 1u);
                    res = (res << 1) | (int)(1u - t);
                    Normalize();
                }
                return res;
            }

            public int DecodeBitTree(ushort[] probs, int numBits)
            {
                int m = 1;
                for (int i = 0; i < numBits; i++)
                {
                    m = (m << 1) + DecodeBit(probs, m);
                }
                return m - (1 << numBits);
            }

            public int DecodeReverseBitTree(ushort[] probs, int offset, int numBits)
            {
                int m = 1;
                int symbol = 0;
                for (int i = 0; i < numBits; i++)
                {
                    int bit = DecodeBit(probs, offset + m);
                    m = (m << 1) + bit;
                    symbol |= (bit << i);
                }
                return symbol;
            }
        }

        private sealed class LenDecoder
        {
            private readonly ushort[] _choice = new ushort[2];
            private readonly ushort[][] _low = new ushort[1 << NumPosBitsMax][];
            private readonly ushort[][] _mid = new ushort[1 << NumPosBitsMax][];
            private readonly ushort[] _high = new ushort[NumHighSymbols];

            public LenDecoder()
            {
                for (int i = 0; i < (1 << NumPosBitsMax); i++)
                {
                    _low[i] = new ushort[NumLowSymbols];
                    _mid[i] = new ushort[NumMidSymbols];
                }
            }

            public void Reset()
            {
                InitProbs(_choice);
                for (int i = 0; i < (1 << NumPosBitsMax); i++)
                {
                    InitProbs(_low[i]);
                    InitProbs(_mid[i]);
                }
                InitProbs(_high);
            }

            public int Decode(RangeDecoder rd, int posState)
            {
                if (rd.DecodeBit(_choice, 0) == 0)
                    return rd.DecodeBitTree(_low[posState], NumLowBits);
                if (rd.DecodeBit(_choice, 1) == 0)
                    return NumLowSymbols + rd.DecodeBitTree(_mid[posState], NumMidBits);
                return NumLowSymbols + NumMidSymbols + rd.DecodeBitTree(_high, NumHighBits);
            }
        }

        private static void InitProbs(ushort[] probs)
        {
            for (int i = 0; i < probs.Length; i++) probs[i] = (ushort)(BitModelTotal >> 1);
        }

        private sealed class LzmaState
        {
            public int Lc;
            public int Lp;
            public int Pb;
            public int PosMask;
            public int LpMask;
            public uint Rep0, Rep1, Rep2, Rep3;
            public int State;
            public ushort[] LitProbs;
            public readonly ushort[] IsMatch = new ushort[NumStates << NumPosBitsMax];
            public readonly ushort[] IsRep = new ushort[NumStates];
            public readonly ushort[] IsRepG0 = new ushort[NumStates];
            public readonly ushort[] IsRepG1 = new ushort[NumStates];
            public readonly ushort[] IsRepG2 = new ushort[NumStates];
            public readonly ushort[] IsRep0Long = new ushort[NumStates << NumPosBitsMax];
            public readonly ushort[][] PosSlot = new ushort[NumLenToPosStates][];
            public readonly ushort[] PosDecoders = new ushort[NumFullDistances - EndPosModelIndex + 1];
            public readonly ushort[] Align = new ushort[1 << NumAlignBits];
            public readonly LenDecoder MatchLen = new LenDecoder();
            public readonly LenDecoder RepLen = new LenDecoder();
            public bool HasProps;

            public LzmaState()
            {
                for (int i = 0; i < NumLenToPosStates; i++)
                    PosSlot[i] = new ushort[1 << NumPosSlotBits];
            }

            public void SetProps(byte propByte)
            {
                int d = propByte;
                if (d >= 9 * 5 * 5) throw new InvalidDataException("Invalid LZMA properties byte: " + d);
                Lc = d % 9;
                d /= 9;
                Lp = d % 5;
                Pb = d / 5;
                if (Lc + Lp > 4) throw new InvalidDataException("LZMA2 lc+lp > 4");
                PosMask = (1 << Pb) - 1;
                LpMask = (1 << Lp) - 1;
                LitProbs = new ushort[0x300 << (Lc + Lp)];
                HasProps = true;
            }

            public void ResetState()
            {
                Rep0 = 0; Rep1 = 0; Rep2 = 0; Rep3 = 0;
                State = 0;
                if (LitProbs != null) InitProbs(LitProbs);
                InitProbs(IsMatch);
                InitProbs(IsRep);
                InitProbs(IsRepG0);
                InitProbs(IsRepG1);
                InitProbs(IsRepG2);
                InitProbs(IsRep0Long);
                for (int i = 0; i < NumLenToPosStates; i++) InitProbs(PosSlot[i]);
                InitProbs(PosDecoders);
                InitProbs(Align);
                MatchLen.Reset();
                RepLen.Reset();
            }

            public void DecodeChunk(RangeDecoder rd, MemoryStream outStream, byte[] dict, ref int dictPos, ref long totalOut, int dictSize, int unpackedSize)
            {
                int produced = 0;
                while (produced < unpackedSize)
                {
                    int posState = (int)(totalOut & PosMask);
                    if (rd.DecodeBit(IsMatch, (State << NumPosBitsMax) + posState) == 0)
                    {
                        byte prevByte = (totalOut == 0) ? (byte)0 : dict[(dictPos == 0 ? dictSize : dictPos) - 1];
                        int litIdx = ((((int)(totalOut & LpMask)) << Lc) + (prevByte >> (8 - Lc))) * 0x300;
                        int sym = 1;
                        if (State >= 7)
                        {
                            int matchOff = dictPos - (int)Rep0 - 1;
                            if (matchOff < 0) matchOff += dictSize;
                            int matchByte = dict[matchOff];
                            do
                            {
                                int matchBit = (matchByte >> 7) & 1;
                                matchByte <<= 1;
                                int bit = rd.DecodeBit(LitProbs, litIdx + ((1 + matchBit) << 8) + sym);
                                sym = (sym << 1) | bit;
                                if (matchBit != bit) break;
                            } while (sym < 0x100);
                        }
                        while (sym < 0x100)
                        {
                            sym = (sym << 1) | rd.DecodeBit(LitProbs, litIdx + sym);
                        }
                        byte b = (byte)sym;
                        dict[dictPos++] = b;
                        if (dictPos == dictSize) dictPos = 0;
                        outStream.WriteByte(b);
                        totalOut++;
                        produced++;
                        State = (State < 4) ? 0 : ((State < 10) ? State - 3 : State - 6);
                    }
                    else
                    {
                        int len;
                        if (rd.DecodeBit(IsRep, State) == 1)
                        {
                            len = 0;
                            if (rd.DecodeBit(IsRepG0, State) == 0)
                            {
                                if (rd.DecodeBit(IsRep0Long, (State << NumPosBitsMax) + posState) == 0)
                                {
                                    State = (State < 7) ? 9 : 11;
                                    len = 1;
                                }
                            }
                            else
                            {
                                uint dist;
                                if (rd.DecodeBit(IsRepG1, State) == 0)
                                {
                                    dist = Rep1;
                                }
                                else
                                {
                                    if (rd.DecodeBit(IsRepG2, State) == 0)
                                    {
                                        dist = Rep2;
                                    }
                                    else
                                    {
                                        dist = Rep3;
                                        Rep3 = Rep2;
                                    }
                                    Rep2 = Rep1;
                                }
                                Rep1 = Rep0;
                                Rep0 = dist;
                            }
                            if (len == 0)
                            {
                                len = MatchMinLen + RepLen.Decode(rd, posState);
                                State = (State < 7) ? 8 : 11;
                            }
                        }
                        else
                        {
                            Rep3 = Rep2;
                            Rep2 = Rep1;
                            Rep1 = Rep0;
                            len = MatchMinLen + MatchLen.Decode(rd, posState);
                            State = (State < 7) ? 7 : 10;
                            int posSlotState = (len - MatchMinLen < NumLenToPosStates) ? (len - MatchMinLen) : (NumLenToPosStates - 1);
                            int posSlot = rd.DecodeBitTree(PosSlot[posSlotState], NumPosSlotBits);
                            if (posSlot >= StartPosModelIndex)
                            {
                                int numDirectBits = (posSlot >> 1) - 1;
                                Rep0 = (uint)((2 | (posSlot & 1)) << numDirectBits);
                                if (posSlot < EndPosModelIndex)
                                {
                                    Rep0 += (uint)rd.DecodeReverseBitTree(PosDecoders, (int)Rep0 - posSlot, numDirectBits);
                                }
                                else
                                {
                                    Rep0 += (uint)(rd.DecodeDirectBits(numDirectBits - NumAlignBits) << NumAlignBits);
                                    Rep0 += (uint)rd.DecodeReverseBitTree(Align, 0, NumAlignBits);
                                }
                            }
                            else
                            {
                                Rep0 = (uint)posSlot;
                            }
                        }

                        if (Rep0 >= (uint)dictSize || Rep0 >= (ulong)totalOut)
                            throw new InvalidDataException("LZMA back-reference out of range: rep0=" + Rep0);

                        for (int i = 0; i < len; i++)
                        {
                            int src = dictPos - (int)Rep0 - 1;
                            if (src < 0) src += dictSize;
                            byte b = dict[src];
                            dict[dictPos++] = b;
                            if (dictPos == dictSize) dictPos = 0;
                            outStream.WriteByte(b);
                            totalOut++;
                            produced++;
                        }
                    }
                }
                if (produced != unpackedSize)
                    throw new InvalidDataException("LZMA2 chunk overran unpacked size");
            }
        }

        private static ulong ReadVli(byte[] data, ref int pos)
        {
            ulong val = 0;
            int shift = 0;
            for (int i = 0; i < 9; i++)
            {
                if (pos >= data.Length) throw new InvalidDataException("Truncated XZ VLI");
                byte b = data[pos++];
                val |= ((ulong)(b & 0x7F)) << shift;
                if ((b & 0x80) == 0) return val;
                shift += 7;
            }
            throw new InvalidDataException("Invalid XZ VLI");
        }

        private static int DecodeLzma2DictSize(byte prop)
        {
            if (prop > 40) throw new InvalidDataException("Invalid LZMA2 dict prop: " + prop);
            if (prop == 40) return 0x40000000;
            int b = 2 | (prop & 1);
            return b << ((prop >> 1) + 11);
        }

        public static byte[] DecompressXzBytes(byte[] xz)
        {
            if (xz == null || xz.Length < 32)
                throw new InvalidDataException("XZ stream too short");
            if (xz[0] != 0xFD || xz[1] != 0x37 || xz[2] != 0x7A || xz[3] != 0x58 || xz[4] != 0x5A || xz[5] != 0x00)
                throw new InvalidDataException("Invalid XZ stream magic");

            int checkType = xz[7] & 0x0F;
            int checkSize = 0;
            if (checkType == 0) checkSize = 0;
            else if (checkType == 1) checkSize = 4;
            else if (checkType == 4) checkSize = 8;
            else if (checkType == 10) checkSize = 32;
            else throw new InvalidDataException("Unsupported XZ check type: " + checkType);

            MemoryStream outStream = new MemoryStream();
            int pos = 12;

            while (pos < xz.Length)
            {
                byte bhSizeEnc = xz[pos];
                if (bhSizeEnc == 0) break;
                int bhSize = (bhSizeEnc + 1) * 4;
                if (pos + bhSize > xz.Length)
                    throw new InvalidDataException("Truncated XZ block header");

                int hpos = pos + 1;
                byte flags = xz[hpos++];
                int numFilters = (flags & 0x03) + 1;
                if (numFilters != 1)
                    throw new InvalidDataException("Unsupported XZ multi-filter block");
                if ((flags & 0x40) != 0) ReadVli(xz, ref hpos);
                if ((flags & 0x80) != 0) ReadVli(xz, ref hpos);

                ulong filterId = ReadVli(xz, ref hpos);
                ulong propLen = ReadVli(xz, ref hpos);
                if (filterId != 0x21 || propLen != 1)
                    throw new InvalidDataException("Unsupported XZ filter id=0x" + filterId.ToString("x"));
                byte dictProp = xz[hpos++];
                int dictSize = DecodeLzma2DictSize(dictProp);

                pos += bhSize;
                int dataStart = pos;

                byte[] dict = new byte[dictSize];
                int dictPos = 0;
                long totalOut = 0;
                LzmaState lzma = new LzmaState();
                RangeDecoder rd = new RangeDecoder();

                while (true)
                {
                    if (pos >= xz.Length) throw new InvalidDataException("Truncated LZMA2 stream");
                    byte ctrl = xz[pos++];
                    if (ctrl == 0x00) break;
                    if (ctrl == 0x01 || ctrl == 0x02)
                    {
                        if (ctrl == 0x01) { dictPos = 0; totalOut = 0; }
                        if (pos + 2 > xz.Length) throw new InvalidDataException("Truncated LZMA2 uncompressed header");
                        int uncompLen = ((xz[pos] << 8) | xz[pos + 1]) + 1;
                        pos += 2;
                        if (pos + uncompLen > xz.Length) throw new InvalidDataException("Truncated LZMA2 uncompressed data");
                        for (int i = 0; i < uncompLen; i++)
                        {
                            byte b = xz[pos++];
                            dict[dictPos++] = b;
                            if (dictPos == dictSize) dictPos = 0;
                            outStream.WriteByte(b);
                            totalOut++;
                        }
                    }
                    else if ((ctrl & 0x80) != 0)
                    {
                        int resetMode = (ctrl >> 5) & 0x03;
                        if (pos + 4 > xz.Length) throw new InvalidDataException("Truncated LZMA2 compressed header");
                        int uncompLen = (((ctrl & 0x1F) << 16) | (xz[pos] << 8) | xz[pos + 1]) + 1;
                        int compLen = ((xz[pos + 2] << 8) | xz[pos + 3]) + 1;
                        pos += 4;
                        if (resetMode >= 2)
                        {
                            if (pos >= xz.Length) throw new InvalidDataException("Missing LZMA2 props byte");
                            lzma.SetProps(xz[pos++]);
                        }
                        if (!lzma.HasProps) throw new InvalidDataException("LZMA2 chunk without properties");
                        if (resetMode == 3) { dictPos = 0; totalOut = 0; }
                        if (resetMode >= 1) lzma.ResetState();
                        if (pos + compLen > xz.Length) throw new InvalidDataException("Truncated LZMA2 compressed data");
                        rd.Init(xz, pos, compLen);
                        lzma.DecodeChunk(rd, outStream, dict, ref dictPos, ref totalOut, dictSize, uncompLen);
                        pos += compLen;
                    }
                    else
                    {
                        throw new InvalidDataException("Invalid LZMA2 control byte: 0x" + ctrl.ToString("x2"));
                    }
                }

                int payloadBytes = pos - dataStart;
                int pad = (4 - (payloadBytes & 3)) & 3;
                pos += pad + checkSize;
            }

            return outStream.ToArray();
        }

        public static bool DecompressXzFileToFile(string srcPath, string dstPath, out string err)
        {
            err = "";
            try
            {
                byte[] xz = File.ReadAllBytes(srcPath);
                byte[] raw = DecompressXzBytes(xz);
                File.WriteAllBytes(dstPath, raw);
                return true;
            }
            catch (Exception ex)
            {
                err = ex.Message;
                return false;
            }
        }
    }

    public sealed class MiscCfgPatchResult
    {
        public bool Ok;
        public bool Changed;
        public string Action;
        public int PrevPrimary;
        public bool LicenseAccepted;
        public byte[] OutputBlock;
        public string InputSha256;
        public string OutputSha256;
        public string Error;
    }

    public static class MiscCfgEngine
    {
        public const int BlockSize = 4096;
        public const int StructSize = 32;
        public const uint MagicPabl = 0x4C424150u; // 'PABL'
        public const ushort VersionV1 = 1;
        public const byte PrimaryBootAndroid = 2;

        public static MiscCfgPatchResult PatchPrimaryBootAndroid(byte[] lba1In)
        {
            MiscCfgPatchResult r = new MiscCfgPatchResult();
            r.Ok = false;
            r.Changed = false;
            r.Action = "";
            r.PrevPrimary = -1;
            r.LicenseAccepted = false;
            r.Error = "";

            if (lba1In == null || lba1In.Length != BlockSize)
            {
                r.Action = "invalid-size";
                r.Error = string.Format("misc LBA1 尺寸异常（期望 4096 字节，实际 {0} 字节）。", lba1In == null ? 0 : lba1In.Length);
                return r;
            }

            r.InputSha256 = CryptoHelper.Sha256Bytes(lba1In);
            byte[] buf = new byte[BlockSize];
            Buffer.BlockCopy(lba1In, 0, buf, 0, BlockSize);

            uint magic = CryptoHelper.ReadLe32(buf, 0);
            ushort ver = (ushort)(buf[4] | (buf[5] << 8));
            uint storedCrc = CryptoHelper.ReadLe32(buf, 28);
            uint calcCrc = CryptoHelper.Crc32Update(0u, buf, 0, 28);
            bool headZero = CryptoHelper.IsAllZero(buf, 0, StructSize);

            if (magic == MagicPabl)
            {
                if (ver != VersionV1)
                {
                    r.Action = "skip-unsupported-version";
                    r.Error = string.Format("检测到未知版本的 PABL misc 配置 (version={0})，为安全起见未修改。", ver);
                    return r;
                }
                if (calcCrc == storedCrc)
                {
                    r.PrevPrimary = buf[6];
                    r.LicenseAccepted = (buf[14] != 0);
                    if (buf[6] == PrimaryBootAndroid)
                    {
                        r.Ok = true;
                        r.Changed = false;
                        r.Action = "already-android";
                        r.OutputBlock = buf;
                        r.OutputSha256 = r.InputSha256;
                        return r;
                    }
                    // 仅修改 PrimaryBootEsp (+6)，严格保留其余全部字段（包括 LicenseTermsAccepted (+14) 等）
                    buf[6] = PrimaryBootAndroid;
                    uint newCrc = CryptoHelper.Crc32Update(0u, buf, 0, 28);
                    CryptoHelper.WriteLe32(buf, 28, newCrc);
                    r.Action = "updated-existing";
                }
                else
                {
                    // 魔数匹配 v1 但 CRC 损坏，按上游逻辑清零前 32 字节重建（LicenseTermsAccepted=0）
                    Array.Clear(buf, 0, StructSize);
                    CryptoHelper.WriteLe32(buf, 0, MagicPabl);
                    CryptoHelper.WriteLe16(buf, 4, VersionV1);
                    buf[6] = PrimaryBootAndroid;
                    uint newCrc = CryptoHelper.Crc32Update(0u, buf, 0, 28);
                    CryptoHelper.WriteLe32(buf, 28, newCrc);
                    r.Action = "reinitialized-corrupt";
                    r.LicenseAccepted = false;
                }
            }
            else if (headZero)
            {
                // 全零原厂状态，按上游布局初始化 32 字节结构体（LicenseTermsAccepted=0）
                CryptoHelper.WriteLe32(buf, 0, MagicPabl);
                CryptoHelper.WriteLe16(buf, 4, VersionV1);
                buf[6] = PrimaryBootAndroid;
                uint newCrc = CryptoHelper.Crc32Update(0u, buf, 0, 28);
                CryptoHelper.WriteLe32(buf, 28, newCrc);
                r.Action = "initialized-empty";
                r.LicenseAccepted = false;
            }
            else
            {
                r.Action = "skip-unknown-data";
                r.Error = "misc+0x1000 存在非零且非 PABL 魔数的未知数据，为安全起见未覆盖。";
                return r;
            }

            // 输出严格自检：头字段、CRC32、尾区 0x1020..0x1FFF 零改动、LicenseTermsAccepted 零越权
            if (CryptoHelper.ReadLe32(buf, 0) != MagicPabl ||
                (ushort)(buf[4] | (buf[5] << 8)) != VersionV1 ||
                buf[6] != PrimaryBootAndroid ||
                CryptoHelper.ReadLe32(buf, 28) != CryptoHelper.Crc32Update(0u, buf, 0, 28))
            {
                r.Action = "self-check-failed";
                r.Error = "misc+0x1000 生成结果自检失败。";
                return r;
            }
            if (r.Action == "updated-existing" && buf[14] != lba1In[14])
            {
                r.Action = "self-check-failed";
                r.Error = "LicenseTermsAccepted 状态意外变化，已中止。";
                return r;
            }
            if (r.Action != "updated-existing" && buf[14] != 0)
            {
                r.Action = "self-check-failed";
                r.Error = "初始化时 LicenseTermsAccepted 必须为 0，已中止。";
                return r;
            }
            for (int i = StructSize; i < BlockSize; i++)
            {
                if (buf[i] != lba1In[i])
                {
                    r.Action = "self-check-failed";
                    r.Error = "misc+0x1020..0x1FFF 尾区字节意外变化，已中止。";
                    return r;
                }
            }

            r.Ok = true;
            r.Changed = true;
            r.OutputBlock = buf;
            r.OutputSha256 = CryptoHelper.Sha256Bytes(buf);
            return r;
        }
    }
}
'@

function Ensure-PablCoreEngine {
    if (-not ("PablAutoRelock.GptEngine" -as [type])) {
        Add-Type -TypeDefinition $PablCSharpCode -Language CSharp
    }
}

# ==============================================================================
# 2. 官方机型元数据 & 多镜像可靠下载器
# ==============================================================================
# 已知不支持 NO_AVB 伪回锁的官方参考机型（强制拦截，防变砖）
$NonNoAvbSpecs = @{
    "sm8475/xiaomi-mayfly" = "Xiaomi 12S (mayfly / 2206123SC / L3S) — 官方仅支持 AVB2 透传参考实现，不支持 NO_AVB 伪回锁！"
}

# 内置官方 v3.0.0 离线兜底清单（即使断网或 GitHub 临时超时也能展示完整清单与校验值）
$FallbackManifestJson = @'
{
  "schemaVersion": 2,
  "version": "v3.0.0",
  "versionCode": 235,
  "zipUrl": "https://github.com/WASDDestroy/post-abl-fastboot/releases/download/v3.0.0/pabl_ota_bridge.zip",
  "devices": {
    "sm8750/lenovo-tb522": {
      "version": "v3.0.0",
      "versionCode": 235,
      "imgUrl": "https://github.com/WASDDestroy/post-abl-fastboot/releases/download/v3.0.0/PABL-FB_TB522_20261226.img",
      "sha256": "b0b27ab9144bcb25c73e55669d9fd0d94b3847b362f69bb37684d6b0ef2461ed",
      "aliases": ["mojito", "TB522FU", "lenovo-tb522"]
    },
    "sm8750/xiaomi-haotian": {
      "version": "v3.0.0",
      "versionCode": 235,
      "imgUrl": "https://github.com/WASDDestroy/post-abl-fastboot/releases/download/v3.0.0/PABL-FB_HAOTIAN_20261226.img",
      "sha256": "45e3a2e149e4984254a2210864bd5162bb2f497e04746495d6a63842848ccd29",
      "aliases": ["haotian", "24101PNB7C", "2410DPN6CC", "Xiaomi 15 Pro", "xiaomi-haotian"]
    },
    "sm8750/xiaomi-dada": {
      "version": "v3.0.0",
      "versionCode": 235,
      "imgUrl": "https://github.com/WASDDestroy/post-abl-fastboot/releases/download/v3.0.0/PABL-FB_DADA_20261226.img",
      "sha256": "4174fd6397a3f0d377ceea5e6b8cfbf9b1fa38b3557793fb34ad97dbd757c08b",
      "aliases": ["dada", "24129PN74C", "24129PN74G", "24129PN74I", "Xiaomi 15", "xiaomi-dada"]
    },
    "sm8750/xiaomi-warsaw": {
      "version": "v3.0.0",
      "versionCode": 235,
      "imgUrl": "https://github.com/WASDDestroy/post-abl-fastboot/releases/download/v3.0.0/PABL-FB_WARSAW_20261226.img",
      "sha256": "177c8a1b08407a5a636cb46083c169dbb88a557e71c7b4018292c905999c595d",
      "aliases": ["warsaw", "M332BF", "Redmi K90 Ultra", "xiaomi-warsaw"]
    },
    "sm8475/xiaomi-mayfly": {
      "version": "v3.0.0",
      "versionCode": 235,
      "imgUrl": "https://github.com/WASDDestroy/post-abl-fastboot/releases/download/v3.0.0/PABL-FB_MAYFLY_20261226.img",
      "sha256": "b67a93f8ed8b609a3eee99a11db11f6dbc5c6e087cf4fea46c5afe3fe5141075",
      "aliases": ["mayfly", "2206123SC", "L3S", "Xiaomi 12S", "xiaomi-mayfly"]
    }
  }
}
'@

$DeviceDisplayNames = @{
    "sm8750/lenovo-tb522"    = 'Lenovo Legion Tab Y900 13" (TB522FU / mojito)'
    "sm8750/xiaomi-haotian"  = "Xiaomi 15 Pro (haotian / O2)"
    "sm8750/xiaomi-dada"     = "Xiaomi 15 (dada / O3)"
    "sm8750/xiaomi-warsaw"   = "Redmi K90 Ultra (warsaw / M332BF) [非K100! 须3.0.302.0 ABL/XBL]"
    "sm8750/xiaomi-xuanyuan" = "Xiaomi 15 Ultra (xuanyuan / O1)"
    "sm8750/xiaomi-piano"    = "Xiaomi Pad 8 Pro (piano / P81)"
    "sm8750/xiaomi-annibale" = "Redmi K90 / POCO F8 Pro (annibale / P11)"
    "sm8750/xiaomi-bixi"     = "Xiaomi MIX Flip 2 (bixi / O8) [折叠屏须展开内屏, 须OS3.0.6.0 ABL]"
    "sm8735/xiaomi-onyx"     = "Redmi Turbo 4 Pro (onyx / 25053RT47C) [SM8735, 须OS3.0.11.0 ABL]"
    "sm8550/xiaomi-socrates" = "Redmi K60 Pro (socrates / 22127RK46C) [SM8550, 须OS3.0.4.0 ABL] 合作者:coolapk@小鑫不会玩机呀"
    "sm8550/xiaomi-vermeer"  = "Redmi K70 (vermeer / 23113RKC6C) [SM8550, 须OS3.0.9.0 ABL] 合作者:coolapk@小鑫不会玩机呀"
    "sm8750/xiaomi-miro"     = "Redmi K80 Pro / POCO F7 Ultra (miro / 24122RKC7C) 收编自coolapk@陈情安"
    "sm8475/xiaomi-mayfly"   = "Xiaomi 12S (mayfly / L3S) [不支持NO_AVB伪回锁]"
}

# 内置上游 Nightly (20261231) 离线兜底校验清单（在线启动时总是优先拉取最新 nightly/SHA256SUMS.txt 动态同步日期与哈希）
$FallbackNightlySumsText = @'
b06e2e7408a2633c16734ac2ac77df3ed998c3b8997179c0d3220ba99fcc797d  PABL-FB_ANNIBALE_20261231.img
62949d9a5f5b8f6d7145716cc617a56d828a3d1bc32c7dce0bb427060013f3dc  PABL-FB_BIXI_20261231.img
2272240483a2f8497c63e5f47882d990befa43cfaccd42af776e647fbb7362bb  PABL-FB_DADA_20261231.img
25ece166a496db336023fd56623e9a7f3a4c81a666fdf63c14f3a0b84ed4ece4  PABL-FB_HAOTIAN_20261231.img
78085473373e6b34c9abb235052b5da226a8e3ee2c4a998a3df47d26dca4f0ba  PABL-FB_ONYX_20261231.img
541f2ca3eb8e208845a26657872a1ea3d4fd6b1dbaee8e12efa7da6e20e9e9d8  PABL-FB_PIANO_20261231.img
8e95bef87902f8de38cb6efc6678abc73e1537b84c73980a1e4866148cee45c1  PABL-FB_TB522_20261231.img
5b08538bc9a2c1d75f915524e91812db63aeda5fc0611094c836f8474d1f1c0c  PABL-FB_WARSAW_20261231.img
fffb2ae66f987f22ef2d2e590ef3109991ed2b32e05385b3f3b7830132fb944c  PABL-FB_XUANYUAN_20261231.img
2898d3ff13da9a6dbfb5d82969daa39221d21deff93eff6ad3cb1758daafcd6b  pabl_ota_bridge.zip
'@

# 上游主干已合入且尚未收录进正式 update.json 的机型定义（本脚本默认全部上游机型优先拉取 Nightly，下载异常时自动回退正式版）
$NightlyDeviceDefs = @(
    [PSCustomObject]@{
        Spec       = "sm8750/xiaomi-xuanyuan"
        ProductTag = "XUANYUAN"
        Aliases    = @("xuanyuan", "25010PN30C", "25010PN30G", "25019PNF3C", "Xiaomi 15 Ultra", "xiaomi-xuanyuan")
        Note       = "上游 Nightly 滚动构建优先 (v3.1.0 主干 PR #10)"
    },
    [PSCustomObject]@{
        Spec       = "sm8750/xiaomi-piano"
        ProductTag = "PIANO"
        Aliases    = @("piano", "25091RP04C", "25091RP04G", "Xiaomi Pad 8 Pro", "xiaomi-piano")
        Note       = "上游 Nightly 滚动构建优先 (v3.1.0 主干 PR #11)"
    },
    [PSCustomObject]@{
        Spec       = "sm8750/xiaomi-annibale"
        ProductTag = "ANNIBALE"
        Aliases    = @("annibale", "2510DRK44C", "2510DPC44G", "Redmi K90", "POCO F8 Pro", "xiaomi-annibale")
        Note       = "上游 Nightly 滚动构建优先 (v3.1.0 主干 PR #7)"
    },
    [PSCustomObject]@{
        Spec       = "sm8750/xiaomi-bixi"
        ProductTag = "BIXI"
        Aliases    = @("bixi", "2505APX7BC", "2505APX7BG", "Xiaomi MIX Flip 2", "MIX Flip 2", "xiaomi-bixi")
        Note       = "上游 Nightly 滚动构建优先 (v3.1.0 主干 PR #15)"
    },
    [PSCustomObject]@{
        Spec       = "sm8735/xiaomi-onyx"
        ProductTag = "ONYX"
        Aliases    = @("onyx", "25053RT47C", "Redmi Turbo 4 Pro", "xiaomi-onyx")
        Note       = "上游 Nightly 滚动构建优先 (v3.1.0 主干 PR #9)"
    }
)

# 社区已完成真机反馈并发布公开 GitHub Release 的扩展支持机型（若上游官方 update.json 或 Nightly 后续收录同机型则自动优先上游）
$CommunitySupportedDevices = @(
    [PSCustomObject]@{
        Spec            = "sm8750/xiaomi-miro"
        Version         = "k80pro-finished-packages"
        ImgUrl          = "https://github.com/zhangtielei1-alt/redmi-k80-pro-pabl-fb/releases/download/k80pro-finished-packages/K80Pro-PABL-FB-complete.zip"
        ImgFileName     = "uefi_miro_nosb_v4.img"
        ExtractZipEntry = "uefi_miro_nosb_v4.img"
        RangeStart      = [long]19453369
        RangeEnd        = [long]22154618
        Sha256          = "9569033598f1119514e83ee75a0efd20b1ea11bfa434e56aaa2f2d6f0b4243e7"
        Aliases         = @("miro", "24122RKC7C", "24122RKC7G", "Redmi K80 Pro", "POCO F7 Ultra", "xiaomi-miro")
        Note            = "收编自coolapk@陈情安 (参考仓库: https://github.com/zhangtielei1-alt/redmi-k80-pro-pabl-fb)"
    },
    [PSCustomObject]@{
        Spec            = "sm8550/xiaomi-socrates"
        Version         = "k70-k60-pabl-20261231"
        ImgUrl          = "https://github.com/xiaoxin-creator/k60pro-pabl-fb/releases/download/k70-k60-pabl-20261231/socrates_fakelock.img"
        ImgFileName     = "socrates_fakelock.img"
        ExtractZipEntry = ""
        RangeStart      = [long]-1
        RangeEnd        = [long]-1
        Sha256          = "bbef23bd9169d4cac89a6eb2d12ddb186db4ad7fb3e9f283472cd4fb744115ce"
        Aliases         = @("socrates", "22127RK46C", "Redmi K60 Pro", "xiaomi-socrates")
        Note            = "合作者:coolapk@小鑫不会玩机呀 (Release: https://github.com/xiaoxin-creator/k60pro-pabl-fb/releases/tag/k70-k60-pabl-20261231)"
    },
    [PSCustomObject]@{
        Spec            = "sm8550/xiaomi-vermeer"
        Version         = "k70-k60-pabl-20261231"
        ImgUrl          = "https://github.com/xiaoxin-creator/k60pro-pabl-fb/releases/download/k70-k60-pabl-20261231/vermeer_fakelock.img"
        ImgFileName     = "vermeer_fakelock.img"
        ExtractZipEntry = ""
        RangeStart      = [long]-1
        RangeEnd        = [long]-1
        Sha256          = "20294adf371624ff4abd3bd5405c9d77d0f7e9716c1211a8a3d6c4a5c3367826"
        Aliases         = @("vermeer", "23113RKC6C", "Redmi K70", "xiaomi-vermeer")
        Note            = "合作者:coolapk@小鑫不会玩机呀 (PR #18 / Release: https://github.com/xiaoxin-creator/k60pro-pabl-fb/releases/tag/k70-k60-pabl-20261231)"
    }
)

# 其余尚未在正式版或 Nightly 发布的预留机型（目前均已进入 Nightly 或正式版）
$PendingDeviceDefs = @()

$DeviceSpecialNotes = @{
    "sm8750/xiaomi-haotian" = @(
        "1. 澎湃 4 / 2026 年 2 月及之后版本原厂 abl 默认收紧 AVB2 校验，可能导致 NO_AVB 反复重启。",
        "2. 如重启遇到黄色报错或反复重启，请先核对防回滚 (ARB=0) 后配用 2026 年 1 月官方签名旧版 abl（可运行 一键伪回锁.bat -FlashAblXbl 安全刷入）。"
    )
    "sm8750/xiaomi-dada" = @(
        "1. OS4.0.5.0 等新版原厂 abl (2026-11-01) 默认拦截 NO_AVB 引导。",
        "2. 请先核对防回滚 (ARB=0)，再配用 2026-01-30 官方签名旧版 abl（无需更换 xbl，可用 一键伪回锁.bat -FlashAblXbl 安全刷入）。"
    )
    "sm8750/xiaomi-xuanyuan" = @(
        "1. OS4.0.5.0 及之后版本原厂 abl 默认拦截 NO_AVB，须先核对防回滚 (ARB) 后配用 OS4.0.4.0 官方签名 abl（保留原版 xbl，可用 一键伪回锁.bat -FlashAblXbl 安全刷入）。"
    )
    "sm8750/xiaomi-warsaw" = @(
        "1. 严正确认：本机型仅支持 REDMI K90 Ultra (warsaw / M332BF)，绝不是同样代号为 warsaw 的 REDMI K100！",
        "2. 运行环境硬要求：必须使用 3.0.302.0 版本的 ABL 和 XBL，否则重启进入 NO_AVB 会失败/反复重启。"
    )
    "sm8750/xiaomi-annibale" = @(
        "1. 2026 年 2 月及之后安全补丁版本原厂 abl/xbl 可能拦截 NO_AVB 引导。",
        "2. 本脚本支持从小米官方 CDN 流式按需提取 OS3.0.24.0.WPKCNXM 旧版 abl/xbl（仅约 708 KiB，不搬运任何 OEM 二进制），下一步交互选 Y 即可自动提取校验并通过 Fastboot 刷入（操作前请核对防回滚 ARB）。"
    )
    "sm8750/xiaomi-bixi" = @(
        "1. OS4.0.4.0.XOHCNXM 原厂 abl 已移除 LoadImageNoAuth 路径，须配用 OS3.0.6.0.WOHCNXM 官方签名旧版 abl（本脚本支持从小米官方 CDN 流式按需提取对应旧版 abl/xbl，仅约 708 KiB，下一步交互选 Y 即可自动提取校验并通过 Fastboot 刷入；操作前请核对 ARB）。",
        "2. 折叠屏进入 PABL-FB 菜单时必须展开内屏 (1224x2912)；国行机锁态冷启会触发约 1 秒 CheckSwRom 双跳（PABL-FB 自动清理），按 Vol Up + Vol Down 进菜单须持续按住跨过首次重跳，锁态须保持原厂 Recovery。"
    )
    "sm8735/xiaomi-onyx" = @(
        "1. NO_AVB 伪回锁运行环境须使用兼容旧版官方签名 abl（如 OS3.0.11.0.WOLCNXM / 3.0.306.0），本脚本支持从小米官方 CDN 流式按需提取对应旧版 abl/xbl（仅约 704 KiB），下一步交互选 Y 即可自动提取校验并通过 Fastboot 刷入（请先核对 ARB）。",
        "2. 请务必确认当前活动槽位为 _a；切勿在小米机型原厂 Fastboot 下盲目执行 fastboot --set-active=a！"
    )
    "sm8550/xiaomi-socrates" = @(
        "1. 仅适用于 Redmi K60 Pro (socrates / 22127RK46C / SM8550)，切勿用于 K60 / K60E / K60 至尊版！适配来源：合作者 coolapk@小鑫不会玩机呀 (https://github.com/xiaoxin-creator/k60pro-pabl-fb)。",
        "2. 实机验证基线为 OS3.0.304.0.WMKCNXM (Android 16，256 GB，A 槽，anti=1)，须配用 OS3.0.4.0.VMKCNXM 官方签名旧版 abl（本脚本支持从小米官方 CDN 流式按需提取 OS3.0.4.0.VMKCNXM 旧版 abl/xbl，仅约 651 KiB，下一步交互选 Y 即可自动提取校验并通过 Fastboot 刷入）。",
        "3. 固件镜像在运行时直接从合作者 GitHub Release (k70-k60-pabl-20261231) 自动拉取 socrates_fakelock.img 并执行 SHA-256 + ARMd/_FVH + pabl_fb.device=sm8550/xiaomi-socrates 三重校验（也可通过 -LocalPablImg 指定自建镜像）。",
        "4. 重要提醒：切勿执行任何真实回锁命令 (oem lock / flashing lock)；当前 K60 Pro 电池电压上报未完全适配，切勿在 PABL-FB 菜单长时间停留充电。若原数据在解锁 ORANGE 态初始化，首次切入 NO_AVB 可能需要清空 metadata/userdata 重建数据，请提前备份个人资料。"
    )
    "sm8550/xiaomi-vermeer" = @(
        "1. 仅适用于 Redmi K70 (vermeer / 23113RKC6C / SM8550)，切勿用于 K70 Pro / K70E / K70 至尊版！适配来源：合作者 coolapk@小鑫不会玩机呀 (https://github.com/WASDDestroy/post-abl-fastboot/pull/18)。",
        "2. 实机验证基线为 OS3.0.308.0.WNKCNXM (Android 16，A 槽，anti=1)，须配用 OS3.0.9.0.WNKCNXM 官方签名旧版 abl（本脚本支持从小米官方 CDN 流式按需提取 OS3.0.9.0.WNKCNXM 旧版 abl/xbl，仅约 651 KiB，下一步交互选 Y 即可自动提取校验并通过 Fastboot 刷入）。",
        "3. 固件镜像在运行时直接从合作者 GitHub Release (k70-k60-pabl-20261231) 自动拉取 vermeer_fakelock.img 并执行 SHA-256 + ARMd/_FVH + pabl_fb.device=sm8550/xiaomi-vermeer 三重校验（也可通过 -LocalPablImg 指定自建镜像）。",
        "4. 重要提醒：切勿在原厂 Fastboot 直接刷未展开的 GPT4 或执行任何真实回锁命令 (oem lock / flashing lock)；推荐直接走本脚本开机 Root (ADB) 模式实时读取本机展开后的 LUN4 GPT4。若原数据是在解锁 ORANGE 态初始化的，首次切入 NO_AVB 可能需要清空 metadata/userdata 重建数据，请提前备份个人资料。"
    )
    "sm8750/xiaomi-miro" = @(
        "1. 本机型适配收编自 coolapk@陈情安（仓库 https://github.com/zhangtielei1-alt/redmi-k80-pro-pabl-fb），2026-12-30 已有社区真机实测成功反馈（样本有限，首次使用仍建议先备份并优先尝试 fastboot boot）。",
        "2. OS4.0.4.0.XOMCNXM 原厂 abl (2026-11-01) 已关闭 NO_AVB 支持，须先核对 ARB 后配用 OS3.0.5.0.WOMCNXM 官方签名 abl（本脚本支持从小米官方 CDN 流式按需提取对应旧版 abl/xbl，仅约 672 KiB，下一步交互选 Y 即可自动提取校验并通过 Fastboot 刷入）。",
        "3. 固件镜像在运行时直接从作者 GitHub Release 自动下载、提取 uefi_miro_nosb_v4.img 并执行 SHA-256 + ARMd/_FVH + pabl_fb.device=sm8750/xiaomi-miro 三重校验（也可通过 -LocalPablImg 指定自建镜像）。"
    )
}

# 小米官方全量卡刷包 CDN 多线节点（全部支持 HTTP 206 Range，运行时仅按需流式拉取约 700 KiB 提取旧 abl/xbl，仓库零 OEM 二进制）
$XiaomiCdnHosts = @(
    "https://cdnorg.d.miui.com",
    "https://bkt-sgp-miui-ota-update-alisgp.oss-ap-southeast-1.aliyuncs.com",
    "https://bn.d.miui.com"
)

$XiaomiOldAblXblCatalog = @{
    "annibale" = [PSCustomObject]@{
        Version = "OS3.0.24.0.WPKCNXM"
        RelPath = "OS3.0.24.0.WPKCNXM/annibale-ota_full-OS3.0.24.0.WPKCNXM-user-16.0-f967acd36f.zip"
        Abl     = [PSCustomObject]@{ Offset = [long]330142;     Length = [long]317536; Size = [long]335872;  Sha256 = "3f5e7feeebc0350ee811483823f54c3281c8825f8de111396e39e1b84c5d64cd" }
        Xbl     = [PSCustomObject]@{ Offset = [long]8954083052; Length = [long]407404; Size = [long]1191936; Sha256 = "1991f16baf3360d76cb8d1ff9d8877c63a4ec71bd222c7262ec1fcc307793890" }
    }
    "bixi" = [PSCustomObject]@{
        Version = "OS3.0.6.0.WOHCNXM"
        RelPath = "OS3.0.6.0.WOHCNXM/bixi-ota_full-OS3.0.6.0.WOHCNXM-user-16.0-cc0a2a5040.zip"
        Abl     = [PSCustomObject]@{ Offset = [long]339289;     Length = [long]317516; Size = [long]335872;  Sha256 = "711de955b0444b5a8d4b220f0eb1b4b25712f4c9ea81f39a66949d0ee91e99ec" }
        Xbl     = [PSCustomObject]@{ Offset = [long]9376373747; Length = [long]407416; Size = [long]1191936; Sha256 = "955f262a5bb9a3d310c58fa07886a232a1f96ba7eaf8c8f3cb9939b4690bf303" }
    }
    "dada" = [PSCustomObject]@{
        Version = "OS3.0.7.0.WOCCNXM"
        RelPath = "OS3.0.7.0.WOCCNXM/dada-ota_full-OS3.0.7.0.WOCCNXM-user-16.0-232acd7942.zip"
        Abl     = [PSCustomObject]@{ Offset = [long]307730;     Length = [long]280392; Size = [long]335872;  Sha256 = "c010f4371566ff0e38dd947f088765aec9cdef59c4631c31aa0a191fbc0f1e0c" }
        Xbl     = [PSCustomObject]@{ Offset = [long]8266933234; Length = [long]407424; Size = [long]1191936; Sha256 = "acf1942c424021471dae6183ba2b1f2391591e9d3dffe52d9effe09c4b22fcec" }
    }
    "haotian" = [PSCustomObject]@{
        Version = "OS3.0.7.0.WOBCNXM"
        RelPath = "OS3.0.7.0.WOBCNXM/haotian-ota_full-OS3.0.7.0.WOBCNXM-user-16.0-c2c3a12a50.zip"
        Abl     = [PSCustomObject]@{ Offset = [long]313932;     Length = [long]279900; Size = [long]335872;  Sha256 = "edefaa5c739a0e6d726deb2891a4135fdcefa16ef937a3afd76bb2a48f11c659" }
        Xbl     = [PSCustomObject]@{ Offset = [long]8437560212; Length = [long]407276; Size = [long]1191936; Sha256 = "2816b1210f1a700c0370ca40a076a226438dde144695140a0182bc4fe807e26a" }
    }
    "miro" = [PSCustomObject]@{
        Version = "OS3.0.5.0.WOMCNXM"
        RelPath = "OS3.0.5.0.WOMCNXM/miro-ota_full-OS3.0.5.0.WOMCNXM-user-16.0-b312829048.zip"
        Abl     = [PSCustomObject]@{ Offset = [long]319733;     Length = [long]280484; Size = [long]335872;  Sha256 = "b7faa6690ff7aa91ba6571dd7dbaac05ec3ecb9af2de2c1fc70b5a5249891ecf" }
        Xbl     = [PSCustomObject]@{ Offset = [long]8766857365; Length = [long]407356; Size = [long]1191936; Sha256 = "b468edada6dec356c655f3f07a2e382a6c13f173522e045235a63efd98a65a76" }
    }
    "onyx" = [PSCustomObject]@{
        Version = "OS3.0.11.0.WOLCNXM"
        RelPath = "OS3.0.11.0.WOLCNXM/onyx-ota_full-OS3.0.11.0.WOLCNXM-user-16.0-2ceab380eb.zip"
        Abl     = [PSCustomObject]@{ Offset = [long]303250;     Length = [long]317320; Size = [long]335872;  Sha256 = "1cbacc5d6cbc22e55d6ec5201e5ac96d18e6cbb93348bb2ff3ff7b656703ac71" }
        Xbl     = [PSCustomObject]@{ Offset = [long]8259333801; Length = [long]403456; Size = [long]1171456; Sha256 = "e4e43370372e1f27e006bdbb07950bbe5be3f633fe0758f96ac922b4f1fa57f9" }
    }
    "piano" = [PSCustomObject]@{
        Version = "OS3.0.11.0.WPYCNXM"
        RelPath = "OS3.0.11.0.WPYCNXM/piano-ota_full-OS3.0.11.0.WPYCNXM-user-16.0-1491cbf14d.zip"
        Abl     = [PSCustomObject]@{ Offset = [long]344028;     Length = [long]317388; Size = [long]335872;  Sha256 = "01b973c13113b678bc04fb1c122e742fbfc41ba94939bb3bda248d661e4538cb" }
        Xbl     = [PSCustomObject]@{ Offset = [long]9713482161; Length = [long]407388; Size = [long]1191936; Sha256 = "886be892e0b91c35ea237a32530582a9b6025645dd8333b18bab3ca35c56fb92" }
    }
    "socrates" = [PSCustomObject]@{
        Version = "OS3.0.4.0.VMKCNXM"
        RelPath = "OS3.0.4.0.VMKCNXM/socrates-ota_full-OS3.0.4.0.VMKCNXM-user-15.0-6f309b083f.zip"
        Abl     = [PSCustomObject]@{ Offset = [long]264411;     Length = [long]226952; Size = [long]233472;  Sha256 = "b76e4eebfe99bb4905d5567dc862873e6796a5ae7478eedb4b7f9dbc694267a3" }
        Xbl     = [PSCustomObject]@{ Offset = [long]6955738250; Length = [long]439172; Size = [long]1200128; Sha256 = "591c6833131b175c6196b5d92bb715f4863cd31b89ea7f3041f21feb001c5dbf" }
    }
    "vermeer" = [PSCustomObject]@{
        Version = "OS3.0.9.0.WNKCNXM"
        RelPath = "OS3.0.9.0.WNKCNXM/vermeer-ota_full-OS3.0.9.0.WNKCNXM-user-16.0-af90169c41.zip"
        Abl     = [PSCustomObject]@{ Offset = [long]284310;     Length = [long]227008; Size = [long]233472;  Sha256 = "a2fe718bd870cff79b7d9c453b4745d3a36145849935f2cedc37d5a9ab5abe32" }
        Xbl     = [PSCustomObject]@{ Offset = [long]7497830337; Length = [long]439204; Size = [long]1200128; Sha256 = "6bc11d4095af0be108aa81d010c465b061b89ebcd654e02c8a296af2812442ae" }
    }
    "warsaw" = [PSCustomObject]@{
        Version = "OS3.0.302.0.WHPCNXM"
        RelPath = "OS3.0.302.0.WHPCNXM/warsaw-ota_full-OS3.0.302.0.WHPCNXM-user-16.0-26c32b87c7.zip"
        Abl     = [PSCustomObject]@{ Offset = [long]320276;     Length = [long]317224; Size = [long]335872;  Sha256 = "09a8f5a100d7bd678f0802f0df4b01e2e72c91460f9d6074ce89b951bddb8603" }
        Xbl     = [PSCustomObject]@{ Offset = [long]8573467690; Length = [long]407364; Size = [long]1191936; Sha256 = "75274584660908c5fa7a24ff49736b01f30e70c5c238a25e5c2f0303acbc8b2d" }
    }
    "xuanyuan" = [PSCustomObject]@{
        Version = "OS3.0.8.0.WOACNXM"
        RelPath = "OS3.0.8.0.WOACNXM/xuanyuan-ota_full-OS3.0.8.0.WOACNXM-user-16.0-b4da4f88c6.zip"
        Abl     = [PSCustomObject]@{ Offset = [long]353949;     Length = [long]317148; Size = [long]335872;  Sha256 = "0db309b97372249211a657749395f0b4eac9103a76d978bf508dcc2a05eaf092" }
        Xbl     = [PSCustomObject]@{ Offset = [long]9793383769; Length = [long]407340; Size = [long]1191936; Sha256 = "3d83a9fd6425ed0d495ce6c542b60ea87a5808cf9528250bcac1a578f082b416" }
    }
}

function Get-MirrorCandidates {
    param([string]$Url)
    $list = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($MirrorPrefix)) {
        $p = $MirrorPrefix.TrimEnd("/") + "/"
        $list.Add($p + $Url)
    }
    $list.Add($Url)
    if ($Url -match "^https://(github\.com|raw\.githubusercontent\.com)/") {
        $list.Add("https://cdn.gh-proxy.com/" + $Url)
        $list.Add("https://gh-proxy.com/" + $Url)
        $list.Add("https://hk.gh-proxy.com/" + $Url)
    }
    return $list.ToArray()
}

function Download-WithFallback {
    param(
        [string]$Url,
        [string]$OutFile,
        [string]$ExpectedSha256 = "",
        [int]$TimeoutSec = 12
    )

    if ((Test-Path -LiteralPath $OutFile) -and (-not [string]::IsNullOrWhiteSpace($ExpectedSha256))) {
        $existHash = [PablAutoRelock.CryptoHelper]::Sha256File($OutFile)
        if ($existHash.Equals($ExpectedSha256, [StringComparison]::OrdinalIgnoreCase)) {
            Write-Ok "本地缓存文件 SHA-256 校验通过，直接复用: $(Split-Path -Leaf $OutFile)"
            return $true
        }
        Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue
    }

    $tmpFile = "$OutFile.downloading"
    $candidates = Get-MirrorCandidates -Url $Url
    $connectMs = [Math]::Max(8000, [Math]::Min(15000, $TimeoutSec * 1000))
    $stallMs   = 20000
    for ($ci = 0; $ci -lt $candidates.Length; $ci++) {
        $cand = $candidates[$ci]
        $minKbps = if ($ci -lt ($candidates.Length - 1)) { 16 } else { 0 }
        try {
            Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
            Write-Info "尝试下载: $cand"
            $dlErr = ""
            $code = [PablAutoRelock.CryptoHelper]::DownloadFileWithProgress($cand, $tmpFile, $connectMs, $stallMs, -1L, -1L, $minKbps, [ref]$dlErr)
            if ($code -ne 200 -and $code -ne 206) {
                throw "下载失败 ($dlErr)"
            }
            if (-not (Test-Path -LiteralPath $tmpFile) -or (Get-Item -LiteralPath $tmpFile).Length -lt 64) {
                throw "下载文件为空或过小"
            }
            if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
                $got = [PablAutoRelock.CryptoHelper]::Sha256File($tmpFile)
                if (-not $got.Equals($ExpectedSha256, [StringComparison]::OrdinalIgnoreCase)) {
                    throw "SHA-256 不匹配 (got=$($got.Substring(0,16))..., exp=$($ExpectedSha256.Substring(0,16))...)"
                }
            }
            Move-Item -LiteralPath $tmpFile -Destination $OutFile -Force
            Write-Ok "下载并校验完成: $(Split-Path -Leaf $OutFile)"
            return $true
        } catch {
            Write-Warn "节点失败，切换下一节点: $($_.Exception.Message)"
            Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
        }
    }
    return $false
}

function Extract-EntryFromNestedZip {
    param(
        [string]$ZipPath,
        [string]$EntryFileName,
        [string]$OutFile,
        [string]$ExpectedSha256 = ""
    )
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $tmpOut = "$OutFile.extracting"
    $tmpInner = "$OutFile.inner.zip"
    Remove-Item -LiteralPath $tmpOut, $tmpInner -Force -ErrorAction SilentlyContinue
    $outerZip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
    $found = $false
    try {
        foreach ($entry in $outerZip.Entries) {
            if ($entry.Name.Equals($EntryFileName, [StringComparison]::OrdinalIgnoreCase) -or $entry.FullName.EndsWith("/$EntryFileName", [StringComparison]::OrdinalIgnoreCase) -or $entry.FullName.EndsWith("\$EntryFileName", [StringComparison]::OrdinalIgnoreCase)) {
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $tmpOut, $true)
                $found = $true
                break
            }
        }
        if (-not $found) {
            foreach ($entry in $outerZip.Entries) {
                if (-not $entry.FullName.EndsWith(".zip", [StringComparison]::OrdinalIgnoreCase)) { continue }
                Remove-Item -LiteralPath $tmpInner -Force -ErrorAction SilentlyContinue
                [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $tmpInner, $true)
                $innerZip = [System.IO.Compression.ZipFile]::OpenRead($tmpInner)
                try {
                    foreach ($ie in $innerZip.Entries) {
                        if ($ie.Name.Equals($EntryFileName, [StringComparison]::OrdinalIgnoreCase) -or $ie.FullName.EndsWith("/$EntryFileName", [StringComparison]::OrdinalIgnoreCase) -or $ie.FullName.EndsWith("\$EntryFileName", [StringComparison]::OrdinalIgnoreCase)) {
                            [System.IO.Compression.ZipFileExtensions]::ExtractToFile($ie, $tmpOut, $true)
                            $found = $true
                            break
                        }
                    }
                } finally {
                    $innerZip.Dispose()
                }
                Remove-Item -LiteralPath $tmpInner -Force -ErrorAction SilentlyContinue
                if ($found) { break }
            }
        }
    } finally {
        $outerZip.Dispose()
        Remove-Item -LiteralPath $tmpInner -Force -ErrorAction SilentlyContinue
    }
    if (-not $found -or -not (Test-Path -LiteralPath $tmpOut)) {
        Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
        throw "压缩包中未找到目标固件 $EntryFileName"
    }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
        $got = [PablAutoRelock.CryptoHelper]::Sha256File($tmpOut)
        if (-not $got.Equals($ExpectedSha256, [StringComparison]::OrdinalIgnoreCase)) {
            Remove-Item -LiteralPath $tmpOut -Force -ErrorAction SilentlyContinue
            throw "提取出的 $EntryFileName SHA-256 不匹配 (got=$($got.Substring(0,16))..., exp=$($ExpectedSha256.Substring(0,16))...)"
        }
    }
    Move-Item -LiteralPath $tmpOut -Destination $OutFile -Force
    Write-Ok "已从压缩包自动提取并校验完成: $(Split-Path -Leaf $OutFile)"
}

function Download-TargetPablImage {
    param(
        $TargetDevice,
        [string]$OutFile
    )
    if ((Test-Path -LiteralPath $OutFile) -and (-not [string]::IsNullOrWhiteSpace($TargetDevice.Sha256))) {
        $existHash = [PablAutoRelock.CryptoHelper]::Sha256File($OutFile)
        if ($existHash.Equals($TargetDevice.Sha256, [StringComparison]::OrdinalIgnoreCase)) {
            Write-Ok "本地缓存镜像 SHA-256 校验通过，直接复用: $(Split-Path -Leaf $OutFile)"
            return $true
        }
        Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue
    }

    # 极速 HTTP Range 分片直拉（例如 K80 Pro 仅需下载 2.58 MiB 而非整包 55 MiB）
    if ($null -ne $TargetDevice.RangeStart -and $TargetDevice.RangeStart -ge 0 -and $TargetDevice.RangeEnd -gt $TargetDevice.RangeStart) {
        $expCompLen = ($TargetDevice.RangeEnd - $TargetDevice.RangeStart + 1)
        Write-Info ("启用极速分片直拉模式（仅需下载 {0:F2} MiB，无需下载完整压缩包）..." -f ($expCompLen / 1MB))
        $rangeTmp   = "$OutFile.range.deflate"
        $inflateTmp = "$OutFile.inflating"
        try {
            $rcands = Get-MirrorCandidates -Url $TargetDevice.ImgUrl
            for ($ri = 0; $ri -lt $rcands.Length; $ri++) {
                $cand = $rcands[$ri]
                $minKbps = if ($ri -lt ($rcands.Length - 1)) { 16 } else { 0 }
                Remove-Item -LiteralPath $rangeTmp, $inflateTmp -Force -ErrorAction SilentlyContinue
                Write-Info "尝试分片直拉: $cand"
                $dlErr = ""
                $code = [PablAutoRelock.CryptoHelper]::DownloadFileWithProgress($cand, $rangeTmp, 10000, 20000, [long]$TargetDevice.RangeStart, [long]$TargetDevice.RangeEnd, $minKbps, [ref]$dlErr)
                if ($code -eq 206 -and (Test-Path -LiteralPath $rangeTmp) -and (Get-Item -LiteralPath $rangeTmp).Length -eq $expCompLen) {
                    $infErr = ""
                    if ([PablAutoRelock.CryptoHelper]::RawDeflateFileToFile($rangeTmp, $inflateTmp, [ref]$infErr)) {
                        $got = [PablAutoRelock.CryptoHelper]::Sha256File($inflateTmp)
                        if ([string]::IsNullOrWhiteSpace($TargetDevice.Sha256) -or $got.Equals($TargetDevice.Sha256, [StringComparison]::OrdinalIgnoreCase)) {
                            Move-Item -LiteralPath $inflateTmp -Destination $OutFile -Force
                            Write-Ok "极速分片直拉、解压并校验完成: $(Split-Path -Leaf $OutFile)"
                            return $true
                        }
                        Write-Warn "分片解压后 SHA-256 不匹配，切换下一节点..."
                    } else {
                        Write-Warn "分片解压失败 ($infErr)，切换下一节点..."
                    }
                } else {
                    Write-Warn "分片节点失败 (code=$code, $dlErr)，切换下一节点..."
                }
            }
        } finally {
            Remove-Item -LiteralPath $rangeTmp, $inflateTmp -Force -ErrorAction SilentlyContinue
        }
        Write-Warn "分片直拉未成功，自动回退为完整压缩包下载提取..."
    }

    if (-not [string]::IsNullOrWhiteSpace($TargetDevice.ExtractZipEntry)) {
        $zipTmp = "$OutFile.src.zip"
        try {
            $ok = Download-WithFallback -Url $TargetDevice.ImgUrl -OutFile $zipTmp -ExpectedSha256 "" -TimeoutSec 20
            if (-not $ok) { return $false }
            Write-Info "正在从 Release 压缩包提取 $($TargetDevice.ExtractZipEntry) 并校验 SHA-256..."
            Extract-EntryFromNestedZip -ZipPath $zipTmp -EntryFileName $TargetDevice.ExtractZipEntry -OutFile $OutFile -ExpectedSha256 $TargetDevice.Sha256
            return $true
        } finally {
            Remove-Item -LiteralPath $zipTmp -Force -ErrorAction SilentlyContinue
        }
    }
    return (Download-WithFallback -Url $TargetDevice.ImgUrl -OutFile $OutFile -ExpectedSha256 $TargetDevice.Sha256 -TimeoutSec 20)
}

function Fetch-OfficialManifest {
    $cachePath = Join-Path $DownloadDir "update_latest.json"
    $prevProgress = $ProgressPreference
    $ProgressPreference = "SilentlyContinue"
    try {
        foreach ($cand in (Get-MirrorCandidates -Url $UpdateJsonUrl)) {
            try {
                $resp = Invoke-WebRequest -Uri $cand -UseBasicParsing -TimeoutSec 12 -Headers @{ "User-Agent" = "pabl-fb-auto-relock/3.1" }
                $txt = if ($resp.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($resp.Content) } else { [string]$resp.Content }
                $obj = $txt | ConvertFrom-Json
                if ($obj -and $obj.devices -and $obj.version) {
                    [System.IO.File]::WriteAllText($cachePath, $txt, [System.Text.UTF8Encoding]::new($false))
                    return @{ Manifest = $obj; Source = "在线同步官方清单 ($($obj.version))" }
                }
            } catch {}
        }
    } finally {
        $ProgressPreference = $prevProgress
    }
    if (Test-Path -LiteralPath $cachePath) {
        try {
            $obj = (Get-Content -LiteralPath $cachePath -Raw -Encoding UTF8) | ConvertFrom-Json
            if ($obj -and $obj.devices) {
                return @{ Manifest = $obj; Source = "本地缓存官方清单 ($($obj.version))" }
            }
        } catch {}
    }
    return @{ Manifest = ($FallbackManifestJson | ConvertFrom-Json); Source = "内置兜底官方清单 (v3.0.0)" }
}

function Parse-NightlySha256Sums {
    param([string]$Text)
    $images = @{}
    $otaSha = ""
    $maxDate = ""
    if ([string]::IsNullOrWhiteSpace($Text)) {
        return @{ Images = $images; OtaZipSha256 = ""; Date = "" }
    }
    foreach ($rawLine in ($Text -split "`r?`n")) {
        $line = $rawLine.Trim()
        if ($line -match "^([0-9a-fA-F]{64})\s+\*?(\S+)$") {
            $sha = $Matches[1].ToLowerInvariant()
            $fname = $Matches[2]
            if ($fname -eq "pabl_ota_bridge.zip") {
                $otaSha = $sha
            } elseif ($fname -match "^PABL-FB_([A-Z0-9]+)_(\d{8})\.img$") {
                $tag = $Matches[1].ToUpperInvariant()
                $dt = $Matches[2]
                if ((-not $images.ContainsKey($tag)) -or ($dt -gt $images[$tag].Date)) {
                    $images[$tag] = [PSCustomObject]@{
                        FileName = $fname
                        Date     = $dt
                        Sha256   = $sha
                        ImgUrl   = "$NightlyBaseUrl/$fname"
                    }
                }
                if ($dt -gt $maxDate) { $maxDate = $dt }
            }
        }
    }
    return @{ Images = $images; OtaZipSha256 = $otaSha; Date = $maxDate }
}

function Get-NightlyProductTag {
    param([string]$Spec)
    if ([string]::IsNullOrWhiteSpace($Spec)) { return "" }
    $leaf = ($Spec -split "/")[-1]
    $parts = $leaf -split "-"
    return $parts[$parts.Length - 1].ToUpperInvariant()
}

function Test-CacheFileFresh {
    param([string]$Path, [int]$MaxAgeSec = 300)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $age = ([DateTime]::UtcNow - (Get-Item -LiteralPath $Path).LastWriteTimeUtc).TotalSeconds
        return ($age -ge 0 -and $age -le $MaxAgeSec)
    } catch {
        return $false
    }
}

function Fetch-ManifestsPair {
    param(
        [int]$CacheTtlSec = 300,
        [int]$TimeoutMs = 4500,
        [int]$StaggerMs = 500
    )
    $mCachePath = Join-Path $DownloadDir "update_latest.json"
    $nCachePath = Join-Path $DownloadDir "nightly_sha256sums.txt"

    $mObj = $null
    $mSrc = ""
    $nParsed = $null
    $nLabel = ""

    $useCache = [string]::IsNullOrWhiteSpace($MirrorPrefix)
    if ($useCache -and (Test-CacheFileFresh -Path $mCachePath -MaxAgeSec $CacheTtlSec) -and (Test-CacheFileFresh -Path $nCachePath -MaxAgeSec $CacheTtlSec)) {
        try {
            $tmpM = [System.IO.File]::ReadAllText($mCachePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            $tmpN = Parse-NightlySha256Sums -Text ([System.IO.File]::ReadAllText($nCachePath, [System.Text.Encoding]::UTF8))
            if ($tmpM -and $tmpM.devices -and $tmpM.version -and $tmpN.Images.Count -gt 0) {
                return @{
                    Official = @{ Manifest = $tmpM; Source = "本地缓存官方清单 ($($tmpM.version))" }
                    Nightly  = @{ Data = $tmpN; Label = "Nightly ($($tmpN.Date)) [缓存]" }
                }
            }
        } catch {}
    }

    Write-Host "[*] 正在并行同步官方清单与 Nightly 校验表..." -ForegroundColor Cyan

    $uCands = [string[]](Get-MirrorCandidates -Url $UpdateJsonUrl)
    $nCands = [string[]](Get-MirrorCandidates -Url $NightlySumsUrl)
    $feeds = @{
        m = @{ Urls = $uCands; NextIdx = 0; Done = $false; Text = $null; Obj = $null; Active = (New-Object System.Collections.Generic.List[object]) }
        n = @{ Urls = $nCands; NextIdx = 0; Done = $false; Text = $null; Obj = $null; Active = (New-Object System.Collections.Generic.List[object]) }
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        while (-not ($feeds.m.Done -and $feeds.n.Done)) {
            $nowMs = $sw.ElapsedMilliseconds

            # 按错峰间隔 (staggerMs) 为尚未成功的源并发拉起下一镜像节点
            foreach ($key in @("m", "n")) {
                $f = $feeds[$key]
                if ($f.Done) { continue }
                if ($f.NextIdx -lt $f.Urls.Length -and $nowMs -ge ([long]$f.NextIdx * $StaggerMs)) {
                    $u = $f.Urls[$f.NextIdx]
                    $f.NextIdx++
                    try {
                        $wc = New-Object System.Net.WebClient
                        $wc.Headers["User-Agent"] = "pabl-fb-auto-relock/3.1"
                        $tk = $wc.DownloadDataTaskAsync([Uri]$u)
                        $f.Active.Add([PSCustomObject]@{ Url = $u; Wc = $wc; Task = $tk; StartMs = $nowMs })
                    } catch {}
                }
            }

            $waitTasks = New-Object System.Collections.Generic.List[System.Threading.Tasks.Task]
            foreach ($key in @("m", "n")) {
                $f = $feeds[$key]
                if ($f.Done) { continue }
                for ($i = $f.Active.Count - 1; $i -ge 0; $i--) {
                    $item = $f.Active[$i]
                    if ($item.Task.IsCompleted) {
                        $f.Active.RemoveAt($i)
                        if ($item.Task.Status -eq [System.Threading.Tasks.TaskStatus]::RanToCompletion) {
                            try {
                                $bytes = $item.Task.Result
                                if ($bytes -and $bytes.Length -gt 0 -and $bytes.Length -le 1048576) {
                                    $txt = [System.Text.Encoding]::UTF8.GetString($bytes)
                                    if ($key -eq "m" -and $txt.IndexOf('"devices"', [StringComparison]::Ordinal) -ge 0) {
                                        $obj = $txt | ConvertFrom-Json
                                        if ($obj -and $obj.devices -and $obj.version) {
                                            $f.Text = $txt
                                            $f.Obj = $obj
                                            $f.Done = $true
                                            foreach ($other in $f.Active) {
                                                try { $other.Wc.CancelAsync(); $other.Wc.Dispose() } catch {}
                                            }
                                            $f.Active.Clear()
                                            try { $item.Wc.Dispose() } catch {}
                                            break
                                        }
                                    } elseif ($key -eq "n" -and $txt.IndexOf('PABL-FB_', [StringComparison]::Ordinal) -ge 0) {
                                        $parsed = Parse-NightlySha256Sums -Text $txt
                                        if ($parsed.Images.Count -gt 0) {
                                            $f.Text = $txt
                                            $f.Obj = $parsed
                                            $f.Done = $true
                                            foreach ($other in $f.Active) {
                                                try { $other.Wc.CancelAsync(); $other.Wc.Dispose() } catch {}
                                            }
                                            $f.Active.Clear()
                                            try { $item.Wc.Dispose() } catch {}
                                            break
                                        }
                                    }
                                }
                            } catch {}
                        }
                        try { $item.Wc.Dispose() } catch {}
                    } elseif (($sw.ElapsedMilliseconds - $item.StartMs) -ge $TimeoutMs) {
                        $f.Active.RemoveAt($i)
                        try { $item.Wc.CancelAsync(); $item.Wc.Dispose() } catch {}
                    } else {
                        $waitTasks.Add($item.Task)
                    }
                }
                if (-not $f.Done -and $f.NextIdx -ge $f.Urls.Length -and $f.Active.Count -eq 0) {
                    $f.Done = $true
                }
            }

            if ($feeds.m.Done -and $feeds.n.Done) { break }
            if ($waitTasks.Count -gt 0) {
                try { [void][System.Threading.Tasks.Task]::WaitAny($waitTasks.ToArray(), 50) } catch {}
            } else {
                Start-Sleep -Milliseconds 30
            }
        }
    } finally {
        foreach ($key in @("m", "n")) {
            foreach ($item in $feeds[$key].Active) {
                try { $item.Wc.CancelAsync(); $item.Wc.Dispose() } catch {}
            }
            $feeds[$key].Active.Clear()
        }
    }

    if ($null -ne $feeds.m.Obj) {
        try { [System.IO.File]::WriteAllText($mCachePath, $feeds.m.Text, [System.Text.UTF8Encoding]::new($false)) } catch {}
        $mObj = $feeds.m.Obj
        $mSrc = "在线同步官方清单 ($($mObj.version))"
    } elseif (Test-Path -LiteralPath $mCachePath) {
        try {
            $obj = [System.IO.File]::ReadAllText($mCachePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($obj -and $obj.devices) {
                $mObj = $obj
                $mSrc = "本地缓存官方清单 ($($obj.version))"
            }
        } catch {}
    }
    if ($null -eq $mObj) {
        $mObj = $FallbackManifestJson | ConvertFrom-Json
        $mSrc = "内置兜底官方清单 (v3.0.0)"
    }

    if ($null -ne $feeds.n.Obj) {
        try { [System.IO.File]::WriteAllText($nCachePath, $feeds.n.Text, [System.Text.UTF8Encoding]::new($false)) } catch {}
        $nParsed = $feeds.n.Obj
        $nLabel = "Nightly ($($nParsed.Date))"
    } elseif (Test-Path -LiteralPath $nCachePath) {
        try {
            $parsed = Parse-NightlySha256Sums -Text ([System.IO.File]::ReadAllText($nCachePath, [System.Text.Encoding]::UTF8))
            if ($parsed.Images.Count -gt 0) {
                $nParsed = $parsed
                $nLabel = "本地缓存Nightly ($($parsed.Date))"
            }
        } catch {}
    }
    if ($null -eq $nParsed) {
        $nParsed = Parse-NightlySha256Sums -Text $FallbackNightlySumsText
        $nLabel = "内置兜底Nightly ($($nParsed.Date))"
    }

    return @{
        Official = @{ Manifest = $mObj; Source = $mSrc }
        Nightly  = @{ Data = $nParsed; Label = $nLabel }
    }
}

function Fetch-NightlyManifest {
    param($Manifest = $null)
    $cachePath = Join-Path $DownloadDir "nightly_sha256sums.txt"
    $prevProgress = $ProgressPreference
    $ProgressPreference = "SilentlyContinue"
    try {
        foreach ($cand in (Get-MirrorCandidates -Url $NightlySumsUrl)) {
            try {
                $resp = Invoke-WebRequest -Uri $cand -UseBasicParsing -TimeoutSec 12 -Headers @{ "User-Agent" = "pabl-fb-auto-relock/3.1" }
                $txt = if ($resp.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($resp.Content) } else { [string]$resp.Content }
                $parsed = Parse-NightlySha256Sums -Text $txt
                if ($parsed.Images.Count -gt 0) {
                    [System.IO.File]::WriteAllText($cachePath, $txt, [System.Text.UTF8Encoding]::new($false))
                    return @{ Data = $parsed; Label = "Nightly ($($parsed.Date))" }
                }
            } catch {}
        }
    } finally {
        $ProgressPreference = $prevProgress
    }
    if (Test-Path -LiteralPath $cachePath) {
        try {
            $txt = Get-Content -LiteralPath $cachePath -Raw -Encoding UTF8
            $parsed = Parse-NightlySha256Sums -Text $txt
            if ($parsed.Images.Count -gt 0) {
                return @{ Data = $parsed; Label = "本地缓存Nightly ($($parsed.Date))" }
            }
        } catch {}
    }
    $fb = Parse-NightlySha256Sums -Text $FallbackNightlySumsText
    return @{ Data = $fb; Label = "内置兜底Nightly ($($fb.Date))" }
}

function Get-SupportedNoAvbDevices {
    param($Manifest, $NightlyData = $null)
    $liveSpecs = @{}
    $result = New-Object System.Collections.Generic.List[object]
    $hasNightly = ($null -ne $NightlyData -and $null -ne $NightlyData.Images)
    $otaUrl = if ($hasNightly -and (-not [string]::IsNullOrWhiteSpace($NightlyData.OtaZipSha256))) { "$NightlyBaseUrl/pabl_ota_bridge.zip" } else { "" }
    $otaSha = if ($hasNightly -and $NightlyData.OtaZipSha256) { $NightlyData.OtaZipSha256 } else { "" }
    $otaVer = if ($otaUrl) { if ($NightlyData.Date) { "nightly_$($NightlyData.Date)" } else { "nightly" } } else { "" }

    $props = $Manifest.devices.PSObject.Properties | Sort-Object Name
    foreach ($p in $props) {
        $spec = $p.Name
        $liveSpecs[$spec] = $true
        if ($NonNoAvbSpecs.ContainsKey($spec)) { continue }
        $info = $p.Value
        $disp = if ($DeviceDisplayNames.ContainsKey($spec)) { $DeviceDisplayNames[$spec] } else { "$spec ($($info.aliases -join ' / '))" }
        $stableImgName = if ($info.imgUrl) { Split-Path -Leaf $info.imgUrl } else { "" }
        $tag = Get-NightlyProductTag -Spec $spec

        if ($hasNightly -and (-not [string]::IsNullOrWhiteSpace($tag)) -and $NightlyData.Images.ContainsKey($tag)) {
            $nimg = $NightlyData.Images[$tag]
            $result.Add([PSCustomObject]@{
                Spec                = $spec
                Display             = $disp
                Version             = "nightly-$($nimg.Date)"
                Channel             = "nightly"
                ImgUrl              = $nimg.ImgUrl
                ImgFileName         = $nimg.FileName
                ExtractZipEntry     = ""
                RangeStart          = [long]-1
                RangeEnd            = [long]-1
                Sha256              = $nimg.Sha256
                FallbackImgUrl      = $info.imgUrl
                FallbackImgFileName = $stableImgName
                FallbackSha256      = $info.sha256
                FallbackVersion     = $info.version
                OtaZipUrl           = $otaUrl
                OtaZipSha256        = $otaSha
                OtaZipVersion       = $otaVer
                Aliases             = @($info.aliases)
                Category            = "SUPPORTED"
                Note                = ""
                LocalImgPath        = ""
            })
        } else {
            $result.Add([PSCustomObject]@{
                Spec                = $spec
                Display             = $disp
                Version             = $info.version
                Channel             = "stable"
                ImgUrl              = $info.imgUrl
                ImgFileName         = $stableImgName
                ExtractZipEntry     = ""
                RangeStart          = [long]-1
                RangeEnd            = [long]-1
                Sha256              = $info.sha256
                FallbackImgUrl      = ""
                FallbackImgFileName = ""
                FallbackSha256      = ""
                FallbackVersion     = ""
                OtaZipUrl           = $otaUrl
                OtaZipSha256        = $otaSha
                OtaZipVersion       = $otaVer
                Aliases             = @($info.aliases)
                Category            = "SUPPORTED"
                Note                = ""
                LocalImgPath        = ""
            })
        }
    }
    if ($hasNightly) {
        foreach ($nd in $NightlyDeviceDefs) {
            if ($liveSpecs.ContainsKey($nd.Spec) -or $NonNoAvbSpecs.ContainsKey($nd.Spec)) { continue }
            $tag = $nd.ProductTag.ToUpperInvariant()
            if (-not $NightlyData.Images.ContainsKey($tag)) { continue }
            $nimg = $NightlyData.Images[$tag]
            $liveSpecs[$nd.Spec] = $true
            $disp = if ($DeviceDisplayNames.ContainsKey($nd.Spec)) { $DeviceDisplayNames[$nd.Spec] } else { "$($nd.Spec) ($($nd.Aliases -join ' / '))" }
            $nver = "nightly-$($nimg.Date)"
            $result.Add([PSCustomObject]@{
                Spec                = $nd.Spec
                Display             = $disp
                Version             = $nver
                Channel             = "nightly"
                ImgUrl              = $nimg.ImgUrl
                ImgFileName         = $nimg.FileName
                ExtractZipEntry     = ""
                RangeStart          = [long]-1
                RangeEnd            = [long]-1
                Sha256              = $nimg.Sha256
                FallbackImgUrl      = ""
                FallbackImgFileName = ""
                FallbackSha256      = ""
                FallbackVersion     = ""
                OtaZipUrl           = $otaUrl
                OtaZipSha256        = $otaSha
                OtaZipVersion       = $otaVer
                Aliases             = @($nd.Aliases)
                Category            = "SUPPORTED"
                Note                = $nd.Note
                LocalImgPath        = ""
            })
        }
    }
    foreach ($cd in $CommunitySupportedDevices) {
        if ($liveSpecs.ContainsKey($cd.Spec) -or $NonNoAvbSpecs.ContainsKey($cd.Spec)) { continue }
        $liveSpecs[$cd.Spec] = $true
        $disp = if ($DeviceDisplayNames.ContainsKey($cd.Spec)) { $DeviceDisplayNames[$cd.Spec] } else { "$($cd.Spec) ($($cd.Aliases -join ' / '))" }
        $ctag = Get-NightlyProductTag -Spec $cd.Spec
        if ($hasNightly -and (-not [string]::IsNullOrWhiteSpace($ctag)) -and $NightlyData.Images.ContainsKey($ctag)) {
            $nimg = $NightlyData.Images[$ctag]
            $result.Add([PSCustomObject]@{
                Spec                = $cd.Spec
                Display             = $disp
                Version             = "nightly-$($nimg.Date)"
                Channel             = "nightly"
                ImgUrl              = $nimg.ImgUrl
                ImgFileName         = $nimg.FileName
                ExtractZipEntry     = ""
                RangeStart          = [long]-1
                RangeEnd            = [long]-1
                Sha256              = $nimg.Sha256
                FallbackImgUrl      = ""
                FallbackImgFileName = ""
                FallbackSha256      = ""
                FallbackVersion     = ""
                OtaZipUrl           = $otaUrl
                OtaZipSha256        = $otaSha
                OtaZipVersion       = $otaVer
                Aliases             = @($cd.Aliases)
                Category            = "SUPPORTED"
                Note                = $cd.Note
                LocalImgPath        = ""
            })
        } else {
            $result.Add([PSCustomObject]@{
                Spec                = $cd.Spec
                Display             = $disp
                Version             = $cd.Version
                Channel             = "community"
                ImgUrl              = $cd.ImgUrl
                ImgFileName         = $cd.ImgFileName
                ExtractZipEntry     = $cd.ExtractZipEntry
                RangeStart          = $cd.RangeStart
                RangeEnd            = $cd.RangeEnd
                Sha256              = $cd.Sha256
                FallbackImgUrl      = ""
                FallbackImgFileName = ""
                FallbackSha256      = ""
                FallbackVersion     = ""
                OtaZipUrl           = $otaUrl
                OtaZipSha256        = $otaSha
                OtaZipVersion       = $otaVer
                Aliases             = @($cd.Aliases)
                Category            = "SUPPORTED"
                Note                = $cd.Note
                LocalImgPath        = ""
            })
        }
    }
    $sorted = New-Object System.Collections.Generic.List[object]
    foreach ($item in ($result | Sort-Object Spec)) { $sorted.Add($item) }
    return $sorted
}

function Get-PendingNoAvbDevices {
    param($Manifest, $NightlyData = $null)
    $liveSpecs = @{}
    foreach ($p in $Manifest.devices.PSObject.Properties) {
        $liveSpecs[$p.Name] = $true
    }
    if ($NightlyData -and $NightlyData.Images) {
        foreach ($nd in $NightlyDeviceDefs) {
            if ($NightlyData.Images.ContainsKey($nd.ProductTag.ToUpperInvariant())) {
                $liveSpecs[$nd.Spec] = $true
            }
        }
    }
    foreach ($cd in $CommunitySupportedDevices) {
        $liveSpecs[$cd.Spec] = $true
    }
    $result = New-Object System.Collections.Generic.List[object]
    foreach ($nd in $NightlyDeviceDefs) {
        if ($liveSpecs.ContainsKey($nd.Spec) -or $NonNoAvbSpecs.ContainsKey($nd.Spec)) { continue }
        $disp = if ($DeviceDisplayNames.ContainsKey($nd.Spec)) { $DeviceDisplayNames[$nd.Spec] } else { "$($nd.Spec) ($($nd.Aliases -join ' / '))" }
        $result.Add([PSCustomObject]@{
            Spec            = $nd.Spec
            Display         = $disp
            Version         = "local-build"
            Channel         = "pending"
            ImgUrl          = ""
            ImgFileName     = ""
            ExtractZipEntry = ""
            RangeStart      = [long]-1
            RangeEnd        = [long]-1
            Sha256          = ""
            OtaZipUrl       = ""
            OtaZipSha256    = ""
            OtaZipVersion   = ""
            Aliases         = @($nd.Aliases)
            Category        = "PENDING_RELEASE"
            Note            = $nd.Note
            LocalImgPath    = ""
        })
    }
    foreach ($pd in $PendingDeviceDefs) {
        if ($liveSpecs.ContainsKey($pd.Spec) -or $NonNoAvbSpecs.ContainsKey($pd.Spec)) { continue }
        $disp = if ($DeviceDisplayNames.ContainsKey($pd.Spec)) { $DeviceDisplayNames[$pd.Spec] } else { "$($pd.Spec) ($($pd.Aliases -join ' / '))" }
        $result.Add([PSCustomObject]@{
            Spec            = $pd.Spec
            Display         = $disp
            Version         = "local-build"
            Channel         = "pending"
            ImgUrl          = ""
            ImgFileName     = ""
            ExtractZipEntry = ""
            RangeStart      = [long]-1
            RangeEnd        = [long]-1
            Sha256          = ""
            OtaZipUrl       = ""
            OtaZipSha256    = ""
            OtaZipVersion   = ""
            Aliases         = @($pd.Aliases)
            Category        = $pd.Category
            Note            = $pd.Note
            LocalImgPath    = ""
        })
    }
    return $result
}

# ==============================================================================
# 3. 开屏横幅与支持机型列表（严格按要求置顶显示）
# ==============================================================================
function Show-BannerAndDevices {
    param($Manifest, [string]$ManifestSource, $SupportedList, $PendingList = @())
    Clear-Host
    Set-ScriptWindowTitle -Title $WindowTitleText

    Write-Host "================================================================================" -ForegroundColor DarkCyan
    Write-Host "原作者coolapk@WASD_Destroy 二改及封装自动化脚本coolapk@許憶 合作者:coolapk@小鑫不会玩机呀" -ForegroundColor Cyan
    Write-Host "此脚本已在github开源 如您是收费获取的 请要回来并拉黑 收费司马 收费司马 收费司马 不止司马还司全价" -ForegroundColor Red
    Write-Host "--------------------------------------------------------------------------------" -ForegroundColor DarkCyan
    Write-Host "免费开源地址 : $RepoUrl" -ForegroundColor Green
    Write-Host "上游原版项目 : $UpstreamRepoUrl" -ForegroundColor Gray
    Write-Host "合规声明     : 本脚本免费开源，严禁使用此脚本给他人使用/代刷收费！" -ForegroundColor Yellow
    Write-Host "               所有固件均直接从原作者官方 GitHub Release 下载并强校验，不做二次打包。" -ForegroundColor Gray
    Write-Host "================================================================================" -ForegroundColor DarkCyan
    Write-Host ""
    Write-Host "【当前支持 NO_AVB 伪回锁的机型列表】 ($ManifestSource)" -ForegroundColor White
    Write-Host "--------------------------------------------------------------------------------" -ForegroundColor DarkGray
    $idx = 1
    foreach ($d in $SupportedList) {
        $aliasStr = ($d.Aliases -join ", ")
        $chTag = if ($d.Channel -eq "nightly") { "[OK][Nightly]" } else { "[OK]" }
        Write-Host ("  [{0}] {1} {2}" -f $idx, $chTag, $d.Display) -ForegroundColor Green
        Write-Host ("        档案: {0} | 版本: {1} | 识别代号: {2}" -f $d.Spec, $d.Version, $aliasStr) -ForegroundColor DarkGray
        $idx++
    }
    if ($PendingList -and $PendingList.Count -gt 0) {
        Write-Host "--------------------------------------------------------------------------------" -ForegroundColor DarkGray
        Write-Host "【上游待合入/待发版机型(合入 Nightly 或正式版后自动解锁)】(发版前也可配 -LocalPablImg 导入自建镜像)" -ForegroundColor Cyan
        foreach ($p in $PendingList) {
            $tag = if ($p.Category -eq "COMMUNITY_RESERVED") { "[社区预留]" } else { "[PR待合入/本地镜像]" }
            $color = if ($p.Category -eq "COMMUNITY_RESERVED") { "Yellow" } else { "Cyan" }
            $aliasStr = ($p.Aliases -join ", ")
            Write-Host ("  [-] {0} {1}" -f $tag, $p.Display) -ForegroundColor $color
            Write-Host ("        档案: {0} | 识别代号: {1}" -f $p.Spec, $aliasStr) -ForegroundColor DarkGray
        }
    }
    Write-Host "--------------------------------------------------------------------------------" -ForegroundColor DarkGray
    Write-Host "  [!] [不支持] 不支持伪回锁: Xiaomi 12S (sm8475/xiaomi-mayfly) —— 官方仅支持 AVB2 透传" -ForegroundColor DarkYellow
    Write-Host "  [!] 电池安全提示: PABL-FB 界面期间温控保护未启用，切勿无人看管停留该界面充电！" -ForegroundColor Yellow
    Write-Host "================================================================================" -ForegroundColor DarkCyan
    Write-Host ""
}

# ==============================================================================
# 4. ADB / Fastboot 工具包自动探测与零配置下载
# ==============================================================================
$script:AdbExe = $null
$script:FastbootExe = $null

function Ensure-PlatformTools {
    $localAdb = Join-Path $ToolsDir "adb.exe"
    $localFb  = Join-Path $ToolsDir "fastboot.exe"
    if ((Test-Path -LiteralPath $localAdb) -and (Test-Path -LiteralPath $localFb)) {
        $script:AdbExe = $localAdb
        $script:FastbootExe = $localFb
        Write-Ok "已加载内置 platform-tools: $ToolsDir"
        return $true
    }

    $sysAdb = Get-Command adb.exe -ErrorAction SilentlyContinue
    $sysFb  = Get-Command fastboot.exe -ErrorAction SilentlyContinue
    if ($sysAdb -and $sysFb) {
        $script:AdbExe = $sysAdb.Source
        $script:FastbootExe = $sysFb.Source
        Write-Ok "已加载系统 PATH 中的 ADB/Fastboot: $(Split-Path -Parent $script:AdbExe)"
        return $true
    }

    Write-Warn "未检测到 adb.exe / fastboot.exe，正在自动下载 Google 官方 platform-tools (Windows)..."
    $zipPath = Join-Path $DownloadDir "platform-tools-latest-windows.zip"
    $urls = @(
        "https://dl.google.com/android/repository/platform-tools-latest-windows.zip",
        "https://googledownloads.cn/android/repository/platform-tools-latest-windows.zip"
    )
    $ok = $false
    $prevProgress = $ProgressPreference
    $ProgressPreference = "SilentlyContinue"
    try {
        foreach ($u in $urls) {
            try {
                Write-Info "下载 platform-tools: $u"
                Invoke-WebRequest -Uri $u -OutFile $zipPath -UseBasicParsing -TimeoutSec 60
                if ((Test-Path -LiteralPath $zipPath) -and (Get-Item -LiteralPath $zipPath).Length -gt 1000000) {
                    $ok = $true
                    break
                }
            } catch {
                Write-Warn "下载失败，尝试备用地址: $($_.Exception.Message)"
            }
        }
    } finally {
        $ProgressPreference = $prevProgress
    }

    if (-not $ok) {
        Write-Err "无法自动下载 Google platform-tools！请手动下载并解压到目录: $ToolsDir"
        return $false
    }

    Write-Info "正在解压 platform-tools..."
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    if (Test-Path -LiteralPath $ToolsDir) {
        Remove-Item -LiteralPath $ToolsDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $RootDir)
    if ((Test-Path -LiteralPath $localAdb) -and (Test-Path -LiteralPath $localFb)) {
        $script:AdbExe = $localAdb
        $script:FastbootExe = $localFb
        Write-Ok "platform-tools 自动配置完成！"
        return $true
    }
    Write-Err "解压后未找到 adb.exe / fastboot.exe，请手动将 platform-tools 放到: $ToolsDir"
    return $false
}

function Invoke-NativeTool {
    param(
        [string]$ExePath,
        [string[]]$ArgsList,
        [int]$TimeoutMs = 120000
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ExePath
    $escaped = @()
    foreach ($a in $ArgsList) {
        if ($a -eq "" -or $a -match '[\s"]') {
            $q = [regex]::Replace($a, '(\\*)"', '$1$1\"')
            $q = [regex]::Replace($q, '(\\+)$', '$1$1')
            $escaped += '"' + $q + '"'
        } else {
            $escaped += $a
        }
    }
    $psi.Arguments = ($escaped -join " ")
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false)
    $psi.StandardErrorEncoding  = [System.Text.UTF8Encoding]::new($false)

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    if (-not $proc.WaitForExit($TimeoutMs)) {
        try { $proc.Kill() } catch {}
        throw "命令执行超时 (${TimeoutMs}ms): $ExePath $($psi.Arguments)"
    }
    $proc.WaitForExit()
    return [PSCustomObject]@{
        ExitCode = $proc.ExitCode
        StdOut   = $outTask.Result
        StdErr   = $errTask.Result
    }
}

function Invoke-Adb {
    param(
        [string]$DevSerial,
        [string[]]$ArgsList,
        [switch]$NoCheck,
        [int]$TimeoutMs = 120000
    )
    $full = @()
    if (-not [string]::IsNullOrEmpty($DevSerial)) {
        $full += @("-s", $DevSerial)
    }
    $full += $ArgsList
    $res = Invoke-NativeTool -ExePath $script:AdbExe -ArgsList $full -TimeoutMs $TimeoutMs
    if (-not $NoCheck -and $res.ExitCode -ne 0) {
        throw "ADB 命令失败 (code=$($res.ExitCode)): adb $($full -join ' ')`n$($res.StdErr.Trim())`n$($res.StdOut.Trim())"
    }
    return $res
}

function Invoke-AdbShell {
    param(
        [string]$DevSerial,
        [string]$ShellCmd,
        [bool]$UseSu = $false,
        [switch]$NoCheck,
        [int]$TimeoutMs = 120000
    )
    $wrapped = if ($UseSu) {
        $sq = $ShellCmd -replace "'", "'""'""'"
        "su -c '$sq'"
    } else {
        $ShellCmd
    }
    $res = Invoke-Adb -DevSerial $DevSerial -ArgsList @("shell", $wrapped) -NoCheck:$NoCheck -TimeoutMs $TimeoutMs
    $res.StdOut = $res.StdOut -replace "`r`n", "`n"
    return $res
}

function Invoke-Fastboot {
    param(
        [string]$DevSerial,
        [string[]]$ArgsList,
        [switch]$NoCheck,
        [int]$TimeoutMs = 180000
    )
    $full = @()
    if (-not [string]::IsNullOrEmpty($DevSerial)) {
        $full += @("-s", $DevSerial)
    }
    $full += $ArgsList
    $res = Invoke-NativeTool -ExePath $script:FastbootExe -ArgsList $full -TimeoutMs $TimeoutMs
    if (-not $NoCheck -and $res.ExitCode -ne 0) {
        throw "Fastboot 命令失败 (code=$($res.ExitCode)): fastboot $($full -join ' ')`n$($res.StdErr.Trim())`n$($res.StdOut.Trim())"
    }
    return $res
}

# ==============================================================================
# 5. 自动连接探测与多维度机型识别（含伪装机型模块警告机制）
# ==============================================================================
function Wait-ForConnectedDevice {
    Write-Info "正在自动探测已连接的 Android 设备（支持开机 ADB 模式 与 Fastboot 模式）..."
    while ($true) {
        # 1) 检查 ADB 设备
        $adbRes = Invoke-Adb -DevSerial "" -ArgsList @("devices", "-l") -NoCheck
        $adbOnline = @()
        $adbUnauth = @()
        $adbOffline = @()
        foreach ($line in ($adbRes.StdOut -split "`r?`n")) {
            $t = $line.Trim()
            if (-not $t -or $t.StartsWith("List of") -or $t.StartsWith("*")) { continue }
            $parts = $t -split "\s+"
            if ($parts.Length -ge 2) {
                $ser = $parts[0]
                $st  = $parts[1]
                if ($st -eq "device") { $adbOnline += $ser }
                elseif ($st -eq "unauthorized") { $adbUnauth += $ser }
                elseif ($st -eq "offline") { $adbOffline += $ser }
            }
        }

        if ($adbUnauth.Count -gt 0) {
            Write-Warn "检测到未授权 ADB 设备 ($($adbUnauth -join ', '))！请在手机屏幕勾选『一律允许』并点击允许 USB 调试..."
            Start-Sleep -Seconds 2
            continue
        }
        if ($adbOffline.Count -gt 0 -and $adbOnline.Count -eq 0) {
            Write-Warn "检测到 ADB offline 设备，尝试重新连接..."
            Invoke-Adb -DevSerial "" -ArgsList @("reconnect") -NoCheck | Out-Null
            Start-Sleep -Seconds 2
            continue
        }

        if ($adbOnline.Count -gt 0) {
            $chosen = $null
            if (-not [string]::IsNullOrEmpty($Serial)) {
                if ($adbOnline -contains $Serial) { $chosen = $Serial }
                else { throw "指定的 ADB 设备序列号未在线: $Serial" }
            } elseif ($adbOnline.Count -eq 1) {
                $chosen = $adbOnline[0]
            } else {
                Write-Warn "检测到多台 ADB 设备，请选择要操作的目标设备："
                for ($i = 0; $i -lt $adbOnline.Count; $i++) {
                    Write-Host ("  [{0}] {1}" -f ($i + 1), $adbOnline[$i])
                }
                $pick = Read-Host "请输入序号"
                $idx = 0
                if ([int]::TryParse($pick, [ref]$idx) -and $idx -ge 1 -and $idx -le $adbOnline.Count) {
                    $chosen = $adbOnline[$idx - 1]
                } else {
                    throw "无效的设备序号。"
                }
            }
            Write-Ok "已连接到 ADB 设备: $chosen"
            return [PSCustomObject]@{ Mode = "adb"; Serial = $chosen }
        }

        # 2) 检查 Fastboot 设备
        $fbRes = Invoke-Fastboot -DevSerial "" -ArgsList @("devices") -NoCheck
        $fbOnline = @()
        foreach ($line in ($fbRes.StdOut -split "`r?`n")) {
            $t = $line.Trim()
            if (-not $t) { continue }
            $parts = $t -split "\s+"
            if ($parts.Length -ge 2) { $fbOnline += $parts[0] }
        }
        if ($fbOnline.Count -gt 0) {
            $chosen = $null
            if (-not [string]::IsNullOrEmpty($Serial)) {
                if ($fbOnline -contains $Serial) { $chosen = $Serial }
                else { throw "指定的 Fastboot 设备序列号未在线: $Serial" }
            } elseif ($fbOnline.Count -eq 1) {
                $chosen = $fbOnline[0]
            } else {
                Write-Warn "检测到多台 Fastboot 设备，请选择要操作的目标设备："
                for ($i = 0; $i -lt $fbOnline.Count; $i++) {
                    Write-Host ("  [{0}] {1}" -f ($i + 1), $fbOnline[$i])
                }
                $pick = Read-Host "请输入序号"
                $idx = 0
                if ([int]::TryParse($pick, [ref]$idx) -and $idx -ge 1 -and $idx -le $fbOnline.Count) {
                    $chosen = $fbOnline[$idx - 1]
                } else {
                    throw "无效的设备序号。"
                }
            }
            Write-Ok "已连接到 Fastboot 设备: $chosen"
            return [PSCustomObject]@{ Mode = "fastboot"; Serial = $chosen }
        }

        Write-Host "  等待连接手机...（请开启 USB 调试连接电脑，或进入 Fastboot 模式；按 Ctrl+C 退出）" -ForegroundColor DarkGray
        Start-Sleep -Seconds 2
    }
}

function Get-FastbootVar {
    param([string]$DevSerial, [string]$VarName)
    $r = Invoke-Fastboot -DevSerial $DevSerial -ArgsList @("getvar", $VarName) -NoCheck -TimeoutMs 15000
    $combined = ($r.StdOut + "`n" + $r.StdErr)
    foreach ($line in ($combined -split "`r?`n")) {
        if ($line -match ("^" + [regex]::Escape($VarName) + ":\s*(.*)$")) {
            return $Matches[1].Trim()
        }
    }
    return ""
}

function Read-DeviceIdentity {
    param([string]$Mode, [string]$DevSerial)
    $props = @{}
    $cands = New-Object System.Collections.Generic.List[string]
    $spoofSuspected = $false

    if ($Mode -eq "adb") {
        $propKeys = @(
            "ro.product.device",
            "ro.product.vendor.device",
            "ro.product.odm.device",
            "ro.product.system.device",
            "ro.build.product",
            "ro.product.model",
            "ro.product.vendor.model",
            "ro.product.odm.model",
            "ro.product.marketname",
            "ro.boot.hardware.sku",
            "ro.boot.product.hardware.sku",
            "ro.board.platform",
            "ro.soc.model",
            "ro.boot.slot_suffix",
            "ro.boot.verifiedbootstate",
            "ro.boot.vbmeta.device_state",
            "ro.build.version.incremental"
        )
        $cmd = ($propKeys | ForEach-Object { "printf '%s=%s\n' '$_' `"`$(getprop $_)`"" }) -join "; "
        $out = (Invoke-AdbShell -DevSerial $DevSerial -ShellCmd $cmd -UseSu $false).StdOut
        foreach ($line in ($out -split "`n")) {
            if ($line -match "^([^=]+)=(.*)$") {
                $k = $Matches[1].Trim()
                $v = $Matches[2].Trim()
                $props[$k] = $v
            }
        }
        $idKeys = @(
            "ro.product.vendor.device", "ro.product.odm.device", "ro.product.device",
            "ro.build.product", "ro.product.vendor.model", "ro.product.model",
            "ro.product.marketname", "ro.boot.hardware.sku", "ro.boot.product.hardware.sku"
        )
        foreach ($k in $idKeys) {
            if ($props.ContainsKey($k) -and -not [string]::IsNullOrWhiteSpace($props[$k])) {
                if (-not $cands.Contains($props[$k])) { $cands.Add($props[$k]) }
            }
        }
        # 检测是否疑似装了伪装机型模块（system/prop 与 vendor/odm 底层属性不一致）
        $d1 = $props["ro.product.device"]
        $d2 = $props["ro.product.vendor.device"]
        if ($d1 -and $d2 -and (-not $d1.Equals($d2, [StringComparison]::OrdinalIgnoreCase))) {
            $spoofSuspected = $true
        }
    } else {
        $props["product"]        = Get-FastbootVar -DevSerial $DevSerial -VarName "product"
        $props["current-slot"]   = Get-FastbootVar -DevSerial $DevSerial -VarName "current-slot"
        $props["unlocked"]       = Get-FastbootVar -DevSerial $DevSerial -VarName "unlocked"
        $props["is-userspace"]   = Get-FastbootVar -DevSerial $DevSerial -VarName "is-userspace"
        $props["pabl-fb-device"] = Get-FastbootVar -DevSerial $DevSerial -VarName "pabl-fb-device"
        foreach ($k in @("pabl-fb-device", "product")) {
            if ($props[$k] -and -not $cands.Contains($props[$k])) { $cands.Add($props[$k]) }
        }
    }

    return [PSCustomObject]@{
        Mode           = $Mode
        Serial         = $DevSerial
        Props          = $props
        Candidates     = $cands.ToArray()
        SpoofSuspected = $spoofSuspected
    }
}

function Match-DeviceAgainstManifest {
    param($Identity, $SupportedList, $Manifest, $PendingList = @())

    # 先检查是否命中明确不支持 NO_AVB 的机型（如 xiaomi-mayfly）
    $mayflyAliases = @("mayfly", "2206123SC", "L3S", "Xiaomi 12S", "xiaomi-mayfly", "sm8475/xiaomi-mayfly")
    foreach ($c in $Identity.Candidates) {
        foreach ($ma in $mayflyAliases) {
            if ($c.Equals($ma, [StringComparison]::OrdinalIgnoreCase)) {
                return [PSCustomObject]@{ Status = "NON_NOAVB"; Device = $null; MatchedToken = $c; Spec = "sm8475/xiaomi-mayfly" }
            }
        }
    }

    foreach ($dev in $SupportedList) {
        $allTokens = @($dev.Spec, ($dev.Spec -split "/")[-1]) + $dev.Aliases
        foreach ($c in $Identity.Candidates) {
            foreach ($tok in $allTokens) {
                if ($c.Equals($tok, [StringComparison]::OrdinalIgnoreCase)) {
                    return [PSCustomObject]@{ Status = "SUPPORTED"; Device = $dev; MatchedToken = $c; Spec = $dev.Spec }
                }
            }
        }
    }

    foreach ($pdev in $PendingList) {
        $allTokens = @($pdev.Spec, ($pdev.Spec -split "/")[-1]) + $pdev.Aliases
        foreach ($c in $Identity.Candidates) {
            foreach ($tok in $allTokens) {
                if ($c.Equals($tok, [StringComparison]::OrdinalIgnoreCase)) {
                    return [PSCustomObject]@{ Status = $pdev.Category; Device = $pdev; MatchedToken = $c; Spec = $pdev.Spec }
                }
            }
        }
    }

    return [PSCustomObject]@{ Status = "UNSUPPORTED"; Device = $null; MatchedToken = ""; Spec = "" }
}

function Test-SocPlatformMismatch {
    param($Identity, [string]$DeviceSpec)
    if ($Identity.Mode -ne "adb") { return $null }
    $soc = ($Identity.Props["ro.soc.model"] + " " + $Identity.Props["ro.board.platform"]).ToUpperInvariant()
    if ($DeviceSpec.StartsWith("sm8750/") -and ($soc -match "MT\d{4}|EXYNOS|KIRIN|TENSOR|SM8450|SM8475|SM8550|SM8650|SM8735")) {
        return [PSCustomObject]@{ Expected = "SM8750"; Actual = $soc }
    }
    if ($DeviceSpec.StartsWith("sm8735/") -and ($soc -match "MT\d{4}|EXYNOS|KIRIN|TENSOR|SM8450|SM8475|SM8550|SM8650|SM8750")) {
        return [PSCustomObject]@{ Expected = "SM8735"; Actual = $soc }
    }
    if ($DeviceSpec.StartsWith("sm8550/") -and ($soc -match "MT\d{4}|EXYNOS|KIRIN|TENSOR|SM8450|SM8475|SM8650|SM8735|SM8750")) {
        return [PSCustomObject]@{ Expected = "SM8550"; Actual = $soc }
    }
    return $null
}

function Confirm-DeviceSpecialNotes {
    param([string]$DeviceSpec)
    if ($DeviceSpecialNotes.ContainsKey($DeviceSpec)) {
        Write-Host ""
        Write-Host "======================= 【该机型重要专项提示】 =======================" -ForegroundColor Yellow
        foreach ($n in $DeviceSpecialNotes[$DeviceSpec]) {
            Write-Host "  $n" -ForegroundColor Yellow
        }
        Write-Host "======================================================================" -ForegroundColor Yellow
        $ans = Read-Host "请仔细阅读上方机型提示，确认已知晓并满足条件后输入 yes 继续（其他任意输入退出）"
        if ($ans.Trim().ToLowerInvariant() -ne "yes") {
            throw "用户未确认该机型专项前置要求，已安全中止（未对手机做任何修改）。"
        }
    }
}

function Resolve-TargetDeviceWithGuard {
    param($Identity, $SupportedList, $Manifest, $PendingList = @())

    Write-Host ""
    Write-Host "【设备识别信息】" -ForegroundColor Cyan
    Write-Host "  连接模式 : $($Identity.Mode.ToUpper()) | 序列号: $($Identity.Serial)"
    if ($Identity.Mode -eq "adb") {
        Write-Host "  设备代号 : device=$($Identity.Props['ro.product.device']) | vendor.device=$($Identity.Props['ro.product.vendor.device'])"
        Write-Host "  机型型号 : model=$($Identity.Props['ro.product.model']) | market=$($Identity.Props['ro.product.marketname'])"
        Write-Host "  硬件平台 : platform=$($Identity.Props['ro.board.platform']) | soc=$($Identity.Props['ro.soc.model']) | slot=$($Identity.Props['ro.boot.slot_suffix'])"
        Write-Host "  启动状态 : verifiedboot=$($Identity.Props['ro.boot.verifiedbootstate']) | device_state=$($Identity.Props['ro.boot.vbmeta.device_state'])"
    } else {
        Write-Host "  product  : $($Identity.Props['product']) | pabl-fb-device=$($Identity.Props['pabl-fb-device'])"
        Write-Host "  槽位状态 : current-slot=$($Identity.Props['current-slot']) | unlocked=$($Identity.Props['unlocked']) | userspace=$($Identity.Props['is-userspace'])"
    }

    if ($Identity.SpoofSuspected) {
        Write-Warn "检测到 ro.product.device 与 ro.product.vendor.device 不一致，疑似手机安装了机型伪装模块！"
    }

    $match = Match-DeviceAgainstManifest -Identity $Identity -SupportedList $SupportedList -Manifest $Manifest -PendingList $PendingList

    if ($match.Status -eq "SUPPORTED") {
        $dev = $match.Device
        Write-Ok "自动识别成功！目标机型: $($dev.Display)  [匹配特征: $($match.MatchedToken)]"

        # 额外交叉检查 SoC 平台（防伪装模块把其他芯片设备伪装成支持机型）
        $socMis = Test-SocPlatformMismatch -Identity $Identity -DeviceSpec $dev.Spec
        if ($socMis) {
            Write-Host ""
            Write-Host "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!" -ForegroundColor Red
            Write-Host "[严重警报] 机型名称看似匹配 $($dev.Spec)，但底层 SoC/平台 ($($socMis.Actual)) 不符合 $($socMis.Expected)！" -ForegroundColor Red
            Write-Host "您可能安装了将其他手机伪装为该机型的模块！强行刷入必变黑砖！" -ForegroundColor Red
            Write-Host "如装了伪装机型等模块导致识别错误，确认自己为支持机型，可按回车继续" -ForegroundColor Yellow
            Write-Host "（若非真实 $($socMis.Expected) 支持机型，请立刻关闭本窗口退出！）" -ForegroundColor Red
            Write-Host "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!" -ForegroundColor Red
            [void](Read-Host "按回车继续手动选择真实机型，或直接按 Ctrl+C / 关闭窗口退出")
            return Select-DeviceManually -SupportedList $SupportedList -PendingList $PendingList
        }

        Confirm-DeviceSpecialNotes -DeviceSpec $dev.Spec
        if (-not [string]::IsNullOrWhiteSpace($LocalPablImg)) {
            $dev.LocalImgPath = $LocalPablImg
        }
        return $dev
    }

    if ($match.Status -eq "PENDING_RELEASE" -or $match.Status -eq "COMMUNITY_RESERVED") {
        $pdev = $match.Device
        Write-Host ""
        Write-Host "================================================================================" -ForegroundColor Yellow
        if ($match.Status -eq "PENDING_RELEASE") {
            Write-Host "[提示] 已识别到已建档适配机型（待上游合入 Nightly/正式版）: $($pdev.Display)  [匹配特征: $($match.MatchedToken)]" -ForegroundColor Cyan
            Write-Host "       说明: $($pdev.Note)" -ForegroundColor Cyan
            Write-Host "       上游合入并发布 Nightly 或正式版 update.json 后，本脚本将自动解锁在线下载，无需更新脚本。" -ForegroundColor Gray
        } else {
            Write-Host "[提示] 已识别到社区独立审计预留机型: $($pdev.Display)  [匹配特征: $($match.MatchedToken)]" -ForegroundColor Yellow
            Write-Host "       说明: $($pdev.Note)" -ForegroundColor Yellow
            Write-Host "       严守上游 LICENSE 第 2.4 条，本脚本不提供也不搬运任何预编译固件。" -ForegroundColor Gray
        }
        Write-Host "================================================================================" -ForegroundColor Yellow

        $socMis = Test-SocPlatformMismatch -Identity $Identity -DeviceSpec $pdev.Spec
        if ($socMis) {
            Write-Host ""
            Write-Host "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!" -ForegroundColor Red
            Write-Host "[严重警报] 机型名称看似匹配 $($pdev.Spec)，但底层 SoC/平台 ($($socMis.Actual)) 不符合 $($socMis.Expected)！" -ForegroundColor Red
            Write-Host "如装了伪装机型等模块导致识别错误，确认自己为支持机型，可按回车继续" -ForegroundColor Yellow
            Write-Host "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!" -ForegroundColor Red
            [void](Read-Host "按回车继续手动选择真实机型，或直接按 Ctrl+C / 关闭窗口退出")
            return Select-DeviceManually -SupportedList $SupportedList -PendingList $PendingList
        }

        $localPath = $LocalPablImg
        if ([string]::IsNullOrWhiteSpace($localPath)) {
            if ($DeviceSpecialNotes.ContainsKey($pdev.Spec)) {
                foreach ($n in $DeviceSpecialNotes[$pdev.Spec]) {
                    Write-Warn $n
                }
            }
            Write-Host ""
            Write-Host "您现在可以：" -ForegroundColor Cyan
            Write-Host "  - 若已自行从源码编译该机型对应的 PABL-FB 镜像，可直接拖入本地 .img 路径继续（仍将强制校验 ARMd/_FVH 与 pabl_fb.device=$($pdev.Spec)）；"
            Write-Host "  - 或命令行重新运行: 一键伪回锁.bat -LocalPablImg <本地镜像路径>"
            Write-Host "  - 如装了伪装机型等模块导致识别错误，确认自己为支持机型，可输入 m 手动选择真实机型；" -ForegroundColor Yellow
            Write-Host "  - 直接按回车退出（未对手机做任何修改）。"
            $inPath = (Read-Host "请拖入本地自建 .img 路径（输入 m 手动选机型，留空直接安全退出）").Trim('"', "'", ' ')
            if ([string]::IsNullOrWhiteSpace($inPath)) {
                throw "当前机型尚未在官方 update.json 发布且未提供本地自建镜像，已安全退出（未对手机做任何修改）。"
            }
            if ($inPath.Equals("m", [StringComparison]::OrdinalIgnoreCase)) {
                return Select-DeviceManually -SupportedList $SupportedList -PendingList $PendingList
            }
            if (-not (Test-Path -LiteralPath $inPath)) {
                throw "指定的本地镜像文件不存在: $inPath（未对手机做任何修改）。"
            }
            $localPath = $inPath
        }

        Confirm-DeviceSpecialNotes -DeviceSpec $pdev.Spec
        $pdev.LocalImgPath = $localPath
        Write-Ok "已启用本地自建镜像通道: $($pdev.Display) <- $localPath"
        return $pdev
    }

    # 不支持或仅 AVB2 透传（mayfly） -> 立即告警并暂停，附带伪装机型模块提示
    Write-Host ""
    Write-Host "################################################################################" -ForegroundColor Red
    if ($match.Status -eq "NON_NOAVB") {
        Write-Host "[!] 严重警告：识别到设备为 Xiaomi 12S ($($match.Spec))！" -ForegroundColor Red
        Write-Host "[!] 原作者官方明确该机型不支持 NO_AVB 伪回锁（仅支持 AVB2 透传参考实现）！" -ForegroundColor Red
        Write-Host "[!] 强行对此机型执行 NO_AVB 分区改名会导致无法开机/变砖！" -ForegroundColor Red
    } else {
        Write-Host "[!] 严重警告：当前设备不在支持机型列表中！" -ForegroundColor Red
        Write-Host "[!] 识别到的特征: $($Identity.Candidates -join ', ')" -ForegroundColor Red
        Write-Host "[!] 非支持机型强行刷入不同机型的 UEFI 固件极易导致设备黑砖！" -ForegroundColor Red
    }
    Write-Host ""
    Write-Host ">>> 如装了伪装机型等模块导致识别错误，确认自己为支持机型，可按回车继续 <<<" -ForegroundColor Yellow
    Write-Host ">>> 如果您的设备不在上方支持列表中，请立即直接关闭本窗口退出！ <<<" -ForegroundColor Red
    Write-Host "################################################################################" -ForegroundColor Red
    Write-Host ""
    [void](Read-Host "确认自己为支持机型请按回车继续（非支持机型请直接关闭窗口）")

    return Select-DeviceManually -SupportedList $SupportedList -PendingList $PendingList
}

function Select-DeviceManually {
    param($SupportedList, $PendingList = @())
    Write-Host ""
    Write-Host "【手动选择真实支持机型】请务必核对您的真实物理硬件型号：" -ForegroundColor Yellow
    $allManual = New-Object System.Collections.Generic.List[object]
    foreach ($d in $SupportedList) { $allManual.Add($d) }
    foreach ($p in $PendingList) { $allManual.Add($p) }

    for ($i = 0; $i -lt $allManual.Count; $i++) {
        $d = $allManual[$i]
        if ($d.Category -eq "SUPPORTED") {
            Write-Host ("  [{0}] {1}  ({2})" -f ($i + 1), $d.Display, $d.Spec) -ForegroundColor Cyan
        } else {
            $tag = if ($d.Category -eq "COMMUNITY_RESERVED") { "[社区预留/需本地镜像]" } else { "[v3.1.0待发版/需本地镜像]" }
            Write-Host ("  [{0}] {1} {2}  ({3})" -f ($i + 1), $tag, $d.Display, $d.Spec) -ForegroundColor Yellow
        }
    }
    Write-Host "  [0] 退出脚本（安全放弃）" -ForegroundColor Gray

    $pick = Read-Host "请输入真实机型对应序号"
    if ($pick.Trim() -eq "0") {
        throw "用户选择退出（未对手机做任何修改）。"
    }
    $idx = 0
    if (-not ([int]::TryParse($pick, [ref]$idx) -and $idx -ge 1 -and $idx -le $allManual.Count)) {
        throw "输入序号无效，已安全退出（未对手机做任何修改）。"
    }
    $chosen = $allManual[$idx - 1]
    $shortTag = ($chosen.Spec -split "/")[-1]

    Write-Warn "二次安全防误操作确认：您手动选择了 $($chosen.Display)"
    if ($DeviceSpecialNotes.ContainsKey($chosen.Spec)) {
        foreach ($n in $DeviceSpecialNotes[$chosen.Spec]) {
            Write-Warn $n
        }
    }
    $confirm = Read-Host "为防止误按回车导致刷错机型变砖，请完整输入 '$shortTag' 确认继续"
    if (-not $confirm.Trim().Equals($shortTag, [StringComparison]::OrdinalIgnoreCase)) {
        throw "机型代号确认不匹配，已安全退出（未对手机做任何修改）。"
    }

    if ($chosen.Category -ne "SUPPORTED") {
        $lp = $LocalPablImg
        if ([string]::IsNullOrWhiteSpace($lp)) {
            $lp = (Read-Host "该机型尚未在官方 update.json 发布，请拖入本地自建 .img 路径（留空安全退出）").Trim('"', "'", ' ')
        }
        if ([string]::IsNullOrWhiteSpace($lp) -or -not (Test-Path -LiteralPath $lp)) {
            throw "未提供有效的本地自建镜像，已安全退出（未对手机做任何修改）。"
        }
        $chosen.LocalImgPath = $lp
    } elseif (-not [string]::IsNullOrWhiteSpace($LocalPablImg)) {
        $chosen.LocalImgPath = $LocalPablImg
    }

    Write-Ok "已手动锁定目标机型: $($chosen.Display)"
    return $chosen
}

# ==============================================================================
# 6. 生成带真实路径的《失败救援指南.txt》与失败提示
# ==============================================================================
function Write-RescueGuideFile {
    param(
        [string]$BackupDir,
        [string]$Slot,
        [string]$DeviceDisplay
    )
    $slotUpper = $Slot.ToUpperInvariant()
    $guidePath = Join-Path $BackupDir "失败救援指南.txt"
    $content = @"
================================================================================
PABL-FB 自动化伪回锁 —— 失败排障与救砖指南（请妥善保管本备份文件夹！）
================================================================================
原作者: coolapk@WASD_Destroy (https://github.com/WASDDestroy/post-abl-fastboot)
二改及封装自动化脚本: coolapk@許憶 (https://github.com/xuyi726/pabl-fb-auto-relock)
目标机型: $DeviceDisplay
活动槽位: _$Slot
备份目录: $BackupDir

--------------------------------------------------------------------------------
一、首先判断：手机分区是否被修改？
--------------------------------------------------------------------------------
1. 如果脚本在「刷前体检 / 备份 / 下载 / 校验 / 打包」阶段报错退出：
   => 您的手机分区【一字节都未被修改】！完全安全，排查报错原因后直接重跑脚本即可。
2. 如果脚本在写盘回读校验失败后显示「自动回滚成功」：
   => 脚本已自动将原厂镜像写回并校验一致，手机已恢复安全状态。
3. 如果写盘完成后重启出现异常（卡 Logo / 黄色报错 / 寄存器转储 / 反复重启）：
   => 请按下方步骤 2 秒内安全救回，您的数据不会丢失！

--------------------------------------------------------------------------------
二、重启后出现黄色报错 / 寄存器转储 / 反复重启怎么办？
--------------------------------------------------------------------------------
【第 1 步】偶发竞态重试：
  长按「电源键 + 音量下」10~15 秒强制重启一次，看是否正常进入 PABL-FB 界面。

【第 2 步】若持续报错（常见原因：当前系统版本的 ABL/XBL 不支持 NO_AVB，如澎湃 4 / 2026-02+ 新版 abl）：
  - Redmi K90 Ultra (warsaw) 必须使用 3.0.302.0 版本的 ABL 和 XBL！
  - Xiaomi 15 Pro (haotian) 澎湃 4 / 2026-02+ 须配 2026-01 官方签名 abl (ARB=0)。
  - Xiaomi 15 (dada) OS4.0.5.0 须配 2026-01-30 官方签名 abl (ARB=0，无需 xbl)。
  - Xiaomi 15 Ultra (xuanyuan) OS4.0.5.0+ 须配 OS4.0.4.0 官方签名 abl (保留原版 xbl，先核对 ARB)。
  - Redmi Turbo 4 Pro (onyx) 须使用 OS3.0.11.0.WOLCNXM (3.0.306.0) 官方签名 abl (无需 xbl，确认 A 槽)。
  - Redmi K80 Pro (miro) OS4.0.4.0 须配 OS3.0.5.0.WOMCNXM 官方签名 abl (保留原版 xbl，先核对 ARB)。
  - 开机 Root 模式下可运行 一键伪回锁.bat -FlashAblXbl 自动备份并安全刷入兼容的官方签名 abl/xbl。
  - 若想先恢复原厂正常开机：
    1) 手机关机或重启时长按「音量下」进入原厂 Fastboot（兔子/黑屏 Fastboot）；
    2) 电脑运行本脚本的「一键还原原厂」（或直接打开命令提示符在下方备份目录执行）：

       [重要] 严禁颠倒顺序！必须先刷原厂分区表 partition:4，再刷原厂 boot！*

       "$($script:FastbootExe)" flash partition:4 "$BackupDir\gpt_staged\Stock_GPT_both4_$slotUpper.bin"
       "$($script:FastbootExe)" flash boot_$Slot "$BackupDir\partitions_live\boot_$Slot.img"
       "$($script:FastbootExe)" reboot

--------------------------------------------------------------------------------
三、已经进入 PABL-FB 界面，想退回原厂（取消伪回锁）怎么办？
--------------------------------------------------------------------------------
  方式 A（最简单）：在 PABL-FB 界面连接电脑，双击运行同目录的「一键还原原厂.bat」
                    （或命令行运行 一键伪回锁.bat -Restore），脚本会自动先恢复原厂
                    partition:4 再刷回 raw_boot_$Slot。
  方式 B（手动命令）：在 PABL-FB 首次协议页可选「不同意 -> 恢复原厂模式」，然后执行：
       "$($script:FastbootExe)" flash partition:4 "$BackupDir\gpt_staged\Stock_GPT_both4_$slotUpper.bin"
       "$($script:FastbootExe)" flash raw_boot_$Slot "$BackupDir\partitions_live\boot_$Slot.img"
       "$($script:FastbootExe)" reboot

--------------------------------------------------------------------------------
四、开机后如何手动进入 PABL-FB 菜单？
--------------------------------------------------------------------------------
  - 小米机型：开机/重启时【同时按住 音量上 + 音量下】
  - 联想机型：开机/重启时【按住 音量下】
  - 已装 OTA Bridge 模块：打开 WebUI 点击 Reboot to PABL-FB，或执行 adb reboot pabl

--------------------------------------------------------------------------------
五、极度重要安全红线（切勿触碰！）
--------------------------------------------------------------------------------
  [X] 在没有恢复「完整原厂 GPT4（含 vbmeta_a）」且恢复「完整原厂签名 boot」之前，
      绝对禁止执行 fastboot oem lock / fastboot flashing lock 真回锁！
  [X] 切勿在高温、低温或无人看管时长期停留在 PABL-FB 界面充电！
  [!] 本目录内的 gpt_main4.bin / gpt_backup4.bin / boot_$Slot.img / abl_$Slot.img /
      xbl_$Slot.img / vbmeta_a.img / vbmeta_b.img 均可用于 9008(EDL) 兜底救砖，请勿删除！
================================================================================
"@
    [System.IO.File]::WriteAllText($guidePath, $content, [System.Text.UTF8Encoding]::new($true))
    return $guidePath
}

function Show-FailureRecoveryAdvice {
    param([string]$ErrorMessage)
    Write-LogLine "ERROR: $ErrorMessage"
    Write-Host ""
    Write-Host "================================================================================" -ForegroundColor Red
    Write-Host "【操作中断 / 失败提示与应对方案】" -ForegroundColor Red
    Write-Host "错误详情: $ErrorMessage" -ForegroundColor Yellow
    Write-Host "--------------------------------------------------------------------------------" -ForegroundColor DarkRed
    if (-not $script:DeviceModified) {
        Write-Host "[OK] 手机安全状态: 【未修改任何分区】！您的手机 100% 保持原样，不会变砖。" -ForegroundColor Green
        Write-Host "排查建议:" -ForegroundColor Cyan
        Write-Host "  1. 若提示无 Root：请先在 KernelSU / Magisk / APatch 授予 Shell(ADB) Root 权限，或重启到 Fastboot 模式使用本脚本。"
        Write-Host "  2. 若提示下载失败：可重新运行并指定国内镜像，例如: 一键伪回锁.bat -MirrorPrefix https://gh-proxy.com"
        Write-Host "  3. 若提示 OTA 未完成：请先重启手机让系统更新生效后再运行本脚本。"
        Write-Host "  4. 若提示电量不足：请先充电至 20% 以上再执行。"
    } else {
        Write-Host "[警告] 手机安全状态: 写盘阶段发生中断！请勿立刻拔线或盲目重启！" -ForegroundColor Red
        Write-Host "请立即查看已自动生成的详细救援指南:" -ForegroundColor Yellow
        if ($script:CurrentBackupDir) {
            Write-Host "  $($script:CurrentBackupDir)\失败救援指南.txt" -ForegroundColor White
        }
        Write-Host "若手机仍在线，请直接使用本脚本【一键还原原厂】功能，按『先 GPT 后 boot』顺序恢复原厂备份！" -ForegroundColor Yellow
        if ($script:CurrentBackupDir -and $script:CurrentSlot) {
            try {
                $fbTry = Find-OnlineFastbootSerial -PreferredSerial $script:CurrentSerial
                if (-not [string]::IsNullOrWhiteSpace($fbTry)) {
                    Write-Warn "检测到设备当前处于 Fastboot 模式，正在尝试最后兜底自动修复原厂分区表..."
                    $null = Invoke-AutoRepairViaFastboot -BackupDir $script:CurrentBackupDir -DevSerial $script:CurrentSerial -Slot $script:CurrentSlot -WaitSec 0
                }
            } catch {}
        }
    }
    if ($script:LogFile) {
        Write-Host "完整运行日志: $script:LogFile" -ForegroundColor Gray
    }
    Write-Host "================================================================================" -ForegroundColor Red
}

# ==============================================================================
# 7. ADB Root 底层块设备读写与严格回读校验原语
# ==============================================================================
function Detect-AdbRootMode {
    param([string]$DevSerial)
    $id0 = (Invoke-AdbShell -DevSerial $DevSerial -ShellCmd "id -u" -UseSu $false -NoCheck).StdOut.Trim()
    if ($id0 -eq "0") { return $false }
    $idSu = (Invoke-AdbShell -DevSerial $DevSerial -ShellCmd "id -u" -UseSu $true -NoCheck).StdOut.Trim()
    if ($idSu -eq "0") { return $true }
    throw "未获取到设备 Root 权限 (shell uid=$id0, su uid=$idSu)。请在手机 Root 管理器（KernelSU/SukiSU/Magisk/APatch）中授予 Shell Root 权限后重试，或进入 Fastboot 模式使用 Fastboot 刷入流程。"
}

function Run-AdbPreFlightChecks {
    param([string]$DevSerial, [bool]$UseSu)
    Write-Info "执行刷前安全体检（电量 / OTA 状态 / 临时空间）..."

    # 1) 电量检查 (>=20%)
    $battOut = (Invoke-AdbShell -DevSerial $DevSerial -ShellCmd "dumpsys battery 2>/dev/null | grep -E 'level:|status:'" -UseSu $UseSu -NoCheck).StdOut
    if ($battOut -match "level:\s*(\d+)") {
        $lvl = [int]$Matches[1]
        Write-Info "当前电池电量: ${lvl}%"
        if ($lvl -lt 20) {
            throw "当前电量仅 ${lvl}%（低于 20% 安全红线）！为防止刷写 boot/GPT 中途掉电变砖，请充电至 20% 以上再运行。"
        }
    }

    # 2) OTA 进行中或待重启门禁
    $otaCmd = 'cur=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null); comp=$(cat /data/misc/update_engine/prefs/update-completed-on-boot-id 2>/dev/null); if [ -n "$cur" ] && [ "$cur" = "$comp" ]; then echo "PENDING_REBOOT"; fi; if [ -x /data/adb/modules/pabl_ota_bridge/bin/pabld ]; then /data/adb/modules/pabl_ota_bridge/bin/pabld ota-check >/dev/null 2>&1; rc=$?; if [ "$rc" -eq 2 ]; then echo "PABLD_BUSY"; fi; fi'
    $otaOut = (Invoke-AdbShell -DevSerial $DevSerial -ShellCmd $otaCmd -UseSu $UseSu -NoCheck).StdOut
    if ($otaOut -match "PENDING_REBOOT|PABLD_BUSY") {
        throw "检测到系统有正在进行或已完成待重启的 OTA 更新！请先重启手机完成系统更新后再运行本脚本，避免写入错误槽位。"
    }

    # 3) 检查 /data/local/tmp 剩余空间 (>= 256MB)
    $dfOut = (Invoke-AdbShell -DevSerial $DevSerial -ShellCmd "df -k /data/local/tmp 2>/dev/null | tail -n 1" -UseSu $UseSu -NoCheck).StdOut.Trim()
    $dfParts = $dfOut -split "\s+"
    if ($dfParts.Length -ge 4 -and $dfParts[3] -match "^\d+$") {
        $availKb = [int64]$dfParts[3]
        $availMb = [math]::Floor($availKb / 1024)
        Write-Info "手机 /data/local/tmp 可用空间: ${availMb} MiB"
        if ($availMb -lt 256) {
            throw "手机 /data/local/tmp 可用空间仅 ${availMb} MiB（至少需要 256 MiB），请清理存储空间后重试。"
        }
    }
    Write-Ok "刷前安全体检全部通过！"
}

function Discover-Lun4Disk {
    param([string]$DevSerial, [bool]$UseSu)
    $probes = @("boot_a", "abl_a", "uefi_a", "vbmeta_b", "boot_b", "abl_b", "vbmeta_a", "xbmeta_a")
    $diskPath = $null
    $probeHit = $null
    foreach ($p in $probes) {
        $out = (Invoke-AdbShell -DevSerial $DevSerial -ShellCmd "if [ -e /dev/block/by-name/$p ]; then readlink -f /dev/block/by-name/$p; fi" -UseSu $UseSu -NoCheck).StdOut.Trim()
        if ($out -match "^(/dev/block/(?:sd[a-z]+|vd[a-z]+))\d+$") {
            $diskPath = $Matches[1]; $probeHit = $p; break
        }
        if ($out -match "^(/dev/block/(?:mmcblk|nvme\d+n)\d+)p\d+$") {
            $diskPath = $Matches[1]; $probeHit = $p; break
        }
    }
    if (-not $diskPath) {
        throw "无法自动探测 LUN4 整盘块设备节点（/dev/block/by-name/* 不可读）。"
    }
    $diskName = Split-Path -Leaf $diskPath
    $geomCmd = "test -b '$diskPath' || exit 2; ss=`$(blockdev --getss '$diskPath' 2>/dev/null || cat /sys/block/$diskName/queue/logical_block_size 2>/dev/null); bytes=`$(blockdev --getsize64 '$diskPath' 2>/dev/null || true); sz512=`$(cat /sys/block/$diskName/size 2>/dev/null || true); printf 'ss=%s\nbytes=%s\nsz512=%s\n' `"`$ss`" `"`$bytes`" `"`$sz512`""
    $gout = (Invoke-AdbShell -DevSerial $DevSerial -ShellCmd $geomCmd -UseSu $UseSu).StdOut
    $kv = @{}
    foreach ($line in ($gout -split "`n")) {
        if ($line -match "^([^=]+)=(.*)$") { $kv[$Matches[1].Trim()] = $Matches[2].Trim() }
    }
    $ss = [int]$kv["ss"]
    if ($ss -ne 4096 -and $ss -ne 512) { throw "不支持的扇区大小: $ss" }
    $bytes = if ($kv["bytes"] -match "^\d+$") { [int64]$kv["bytes"] } elseif ($kv["sz512"] -match "^\d+$") { [int64]$kv["sz512"] * 512 } else { 0 }
    if ($bytes -le 0 -or ($bytes % $ss) -ne 0) { throw "无效的 LUN4 磁盘容量: $bytes" }

    return [PSCustomObject]@{
        DiskPath    = $diskPath
        DiskName    = $diskName
        SectorSize  = $ss
        DiskBytes   = $bytes
        DiskSectors = [int64]($bytes / $ss)
        ProbePart   = $probeHit
    }
}

function Resolve-PartitionBlock {
    param([string]$DevSerial, [bool]$UseSu, [string]$PartName)
    $cmd = "p=`$(readlink -f '/dev/block/by-name/$PartName' 2>/dev/null) || exit 2; test -b `"`$p`" || exit 3; sz=`$(blockdev --getsize64 `"`$p`" 2>/dev/null) || exit 4; printf '%s\n%s\n' `"`$p`" `"`$sz`""
    $res = Invoke-AdbShell -DevSerial $DevSerial -ShellCmd $cmd -UseSu $UseSu -NoCheck
    $lines = ($res.StdOut.Trim() -split "`n")
    if ($res.ExitCode -ne 0 -or $lines.Length -lt 2 -or -not $lines[0].StartsWith("/dev/block/") -or -not ($lines[1] -match "^\d+$")) {
        return $null
    }
    return [PSCustomObject]@{
        PartName  = $PartName
        BlockPath = $lines[0].Trim()
        Bytes     = [int64]$lines[1].Trim()
    }
}

function Pull-BlockRange {
    param(
        [string]$DevSerial, [bool]$UseSu, [string]$BlockPath,
        [int]$Bs, [int64]$Skip, [int64]$Count, [string]$LocalDest
    )
    $tag = [guid]::NewGuid().ToString("N").Substring(0, 10)
    $remoteTmp = "/data/local/tmp/pabl_rd_$tag.bin"
    $expected = [int64]$Bs * [int64]$Count
    try {
        $ddCmd = "dd if='$BlockPath' of='$remoteTmp' bs=$Bs skip=$Skip count=$Count 2>/dev/null && chmod 0644 '$remoteTmp'"
        Invoke-AdbShell -DevSerial $DevSerial -ShellCmd $ddCmd -UseSu $UseSu | Out-Null
        Invoke-Adb -DevSerial $DevSerial -ArgsList @("pull", $remoteTmp, $LocalDest) | Out-Null
    } finally {
        Invoke-AdbShell -DevSerial $DevSerial -ShellCmd "rm -f '$remoteTmp'" -UseSu $UseSu -NoCheck | Out-Null
    }
    if (-not (Test-Path -LiteralPath $LocalDest) -or (Get-Item -LiteralPath $LocalDest).Length -ne $expected) {
        throw "读取块设备尺寸异常: $BlockPath (期望 $expected 字节)"
    }
}

function Invoke-AdbExecOutToFile {
    param(
        [string]$DevSerial,
        [string]$RemoteCmd,
        [string]$LocalDest,
        [int]$TimeoutMs = 180000
    )
    $full = @()
    if (-not [string]::IsNullOrEmpty($DevSerial)) {
        $full += @("-s", $DevSerial)
    }
    $full += @("exec-out", $RemoteCmd)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:AdbExe
    $escaped = @()
    foreach ($a in $full) {
        if ($a -eq "" -or $a -match '[\s"]') {
            $q = [regex]::Replace($a, '(\\*)"', '$1$1\"')
            $q = [regex]::Replace($q, '(\\+)$', '$1$1')
            $escaped += '"' + $q + '"'
        } else {
            $escaped += $a
        }
    }
    $psi.Arguments = ($escaped -join " ")
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $fs = [System.IO.File]::Create($LocalDest)
    try {
        [void]$proc.Start()
        $copyTask = $proc.StandardOutput.BaseStream.CopyToAsync($fs)
        $errTask  = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutMs)) {
            try { $proc.Kill() } catch {}
            throw "adb exec-out 超时 (${TimeoutMs}ms)"
        }
        $proc.WaitForExit()
        [void]$copyTask.Wait(15000)
        $fs.Flush()
        return [PSCustomObject]@{
            ExitCode = $proc.ExitCode
            StdErr   = $errTask.Result
        }
    } finally {
        $fs.Dispose()
        $proc.Dispose()
    }
}

function Backup-FullPartition {
    param(
        [string]$DevSerial, [bool]$UseSu, $PartInfo, [string]$BackupDir
    )
    New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null
    $dest = Join-Path $BackupDir "$($PartInfo.PartName).img"
    $freeMiB = -1
    try {
        $root = [System.IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $BackupDir).Path)
        $di = New-Object System.IO.DriveInfo($root)
        $freeMiB = [math]::Round($di.AvailableFreeSpace / 1MB, 1)
        if ($di.AvailableFreeSpace -lt ([int64]$PartInfo.Bytes + 67108864)) {
            throw "本地备份磁盘 ($root) 可用空间不足: 剩余 ${freeMiB} MiB，需要备份 $($PartInfo.PartName) ($([math]::Round($PartInfo.Bytes / 1MB, 1)) MiB)。"
        }
    } catch {
        if ($_.Exception.Message -like "*可用空间不足*") { throw }
    }

    $tag = [guid]::NewGuid().ToString("N").Substring(0, 10)
    $remoteTmp = "/data/local/tmp/pabl_bak_$tag.bin"
    $remoteSha = ""
    $pulledOk = $false
    $diagDetails = @()
    try {
        $prepCmd = "dd if='$($PartInfo.BlockPath)' of='$remoteTmp' bs=4096 2>/dev/null && sync && chmod 0644 '$remoteTmp' && (chown shell:shell '$remoteTmp' 2>/dev/null || true) && (restorecon '$remoteTmp' 2>/dev/null || true) && sha256sum '$remoteTmp' | tr -s ' \t' ' ' | cut -d' ' -f1"
        $prepRes = Invoke-AdbShell -DevSerial $DevSerial -ShellCmd $prepCmd -UseSu $UseSu -TimeoutMs 180000
        $candSha = ($prepRes.StdOut -split "`r?`n" | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ -match '^[0-9a-f]{64}$' } | Select-Object -Last 1)
        if ($candSha) { $remoteSha = $candSha }

        for ($att = 1; $att -le 2; $att++) {
            Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue
            $pullRes = Invoke-Adb -DevSerial $DevSerial -ArgsList @("pull", $remoteTmp, $dest) -NoCheck -TimeoutMs 180000
            if ($pullRes.ExitCode -eq 0 -and (Test-Path -LiteralPath $dest) -and (Get-Item -LiteralPath $dest).Length -eq $PartInfo.Bytes) {
                $localShaTry = [PablAutoRelock.CryptoHelper]::Sha256File($dest)
                if ([string]::IsNullOrEmpty($remoteSha) -or $localShaTry.Equals($remoteSha, [StringComparison]::OrdinalIgnoreCase)) {
                    $pulledOk = $true
                    break
                }
                $diagDetails += "pull#$att SHA mismatch (local=$localShaTry remote=$remoteSha)"
            } else {
                $localSz = if (Test-Path -LiteralPath $dest) { (Get-Item -LiteralPath $dest).Length } else { -1 }
                $diagDetails += "pull#$att rc=$($pullRes.ExitCode) localSz=$localSz freeMiB=$freeMiB err=[$($pullRes.StdErr.Trim())] out=[$($pullRes.StdOut.Trim())]"
            }
            if ($att -eq 1) { Start-Sleep -Milliseconds 500 }
        }

        if (-not $pulledOk) {
            $lsDiag = (Invoke-AdbShell -DevSerial $DevSerial -ShellCmd "ls -laZ '$remoteTmp' 2>&1; df -h /data/local/tmp 2>&1" -UseSu $UseSu -NoCheck).StdOut.Trim()
            Write-LogLine "WARN: adb pull $($PartInfo.PartName) failed ($($diagDetails -join ' | ')); remote=[$($lsDiag -replace "`r?`n", ' ; ')]"
            Write-Warn "adb pull $($PartInfo.PartName) 未成功，自动切换 adb exec-out 流式备份并校验 SHA-256..."
            Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue
            $streamCmd = if ($UseSu) { "su -c 'cat $remoteTmp'" } else { "cat $remoteTmp" }
            $exRes = Invoke-AdbExecOutToFile -DevSerial $DevSerial -RemoteCmd $streamCmd -LocalDest $dest -TimeoutMs 180000
            if ($exRes.ExitCode -eq 0 -and (Test-Path -LiteralPath $dest) -and (Get-Item -LiteralPath $dest).Length -eq $PartInfo.Bytes) {
                $localShaEx = [PablAutoRelock.CryptoHelper]::Sha256File($dest)
                if ([string]::IsNullOrEmpty($remoteSha) -or $localShaEx.Equals($remoteSha, [StringComparison]::OrdinalIgnoreCase)) {
                    $pulledOk = $true
                    Write-Ok "已通过 adb exec-out 流式兜底完整备份 $($PartInfo.PartName)（SHA-256 一致）！"
                } else {
                    $diagDetails += "exec-out SHA mismatch (local=$localShaEx remote=$remoteSha)"
                }
            } else {
                $localSzEx = if (Test-Path -LiteralPath $dest) { (Get-Item -LiteralPath $dest).Length } else { -1 }
                $diagDetails += "exec-out rc=$($exRes.ExitCode) localSz=$localSzEx err=[$($exRes.StdErr.Trim())]"
            }
        }
    } finally {
        Invoke-AdbShell -DevSerial $DevSerial -ShellCmd "rm -f '$remoteTmp'" -UseSu $UseSu -NoCheck | Out-Null
    }
    if (-not $pulledOk) {
        Remove-Item -LiteralPath $dest -Force -ErrorAction SilentlyContinue
        throw "备份分区 $($PartInfo.PartName) 失败: $($diagDetails -join ' | ')"
    }
    $actual = (Get-Item -LiteralPath $dest).Length
    if ($actual -ne $PartInfo.Bytes) {
        throw "备份分区 $($PartInfo.PartName) 尺寸不匹配: 实际 $actual, 分区 $($PartInfo.Bytes)"
    }
    $sha = [PablAutoRelock.CryptoHelper]::Sha256File($dest)
    if ($remoteSha -and (-not $sha.Equals($remoteSha, [StringComparison]::OrdinalIgnoreCase))) {
        throw "备份分区 $($PartInfo.PartName) SHA-256 校验失败: 本地=$sha, 手机端=$remoteSha"
    }
    return [PSCustomObject]@{
        PartName  = $PartInfo.PartName
        BlockPath = $PartInfo.BlockPath
        File      = $dest
        Bytes     = $actual
        Sha256    = $sha
    }
}

function Extract-LiveLun4Gpt {
    param([string]$DevSerial, [bool]$UseSu, $DiskInfo, [string]$OutDir)
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
    $sec = $DiskInfo.SectorSize
    $probePath = Join-Path $OutDir ".gpt_probe.tmp"
    $mainPath  = Join-Path $OutDir "gpt_main4.bin"
    $bakPath   = Join-Path $OutDir "gpt_backup4.bin"
    try {
        Pull-BlockRange -DevSerial $DevSerial -UseSu $UseSu -BlockPath $DiskInfo.DiskPath -Bs $sec -Skip 0 -Count 2 -LocalDest $probePath
        $head2 = [System.IO.File]::ReadAllBytes($probePath)
        if ([System.Text.Encoding]::ASCII.GetString($head2, $sec, 8) -ne "EFI PART") {
            throw "LUN4 LBA 1 缺少 EFI PART 签名！"
        }
        $numEntries = [PablAutoRelock.CryptoHelper]::ReadLe32($head2, $sec + 80)
        $entrySize  = [PablAutoRelock.CryptoHelper]::ReadLe32($head2, $sec + 84)
        $backupLba  = [int64][PablAutoRelock.CryptoHelper]::ReadLe64($head2, $sec + 32)
        $arrSectors = [int64][math]::Ceiling(($numEntries * $entrySize) / [double]$sec)
        $mainSectors = 2 + $arrSectors

        Pull-BlockRange -DevSerial $DevSerial -UseSu $UseSu -BlockPath $DiskInfo.DiskPath -Bs $sec -Skip 0 -Count $mainSectors -LocalDest $mainPath

        if ($backupLba -le $mainSectors -or $backupLba -ge $DiskInfo.DiskSectors) {
            throw "主 GPT backup_lba ($backupLba) 超出磁盘扇区范围 ($($DiskInfo.DiskSectors))。"
        }
        Pull-BlockRange -DevSerial $DevSerial -UseSu $UseSu -BlockPath $DiskInfo.DiskPath -Bs $sec -Skip $backupLba -Count 1 -LocalDest $probePath
        $bakHdr = [System.IO.File]::ReadAllBytes($probePath)
        if ([System.Text.Encoding]::ASCII.GetString($bakHdr, 0, 8) -ne "EFI PART") {
            throw "LUN4 备 GPT 头缺少 EFI PART 签名！"
        }
        $bakArrLba = [int64][PablAutoRelock.CryptoHelper]::ReadLe64($bakHdr, 72)
        $bakSectors = ($backupLba - $bakArrLba) + 1
        Pull-BlockRange -DevSerial $DevSerial -UseSu $UseSu -BlockPath $DiskInfo.DiskPath -Bs $sec -Skip $bakArrLba -Count $bakSectors -LocalDest $bakPath
    } finally {
        Remove-Item -LiteralPath $probePath -Force -ErrorAction SilentlyContinue
    }
    return [PSCustomObject]@{
        MainPath = $mainPath
        BakPath  = $bakPath
    }
}

function Readback-BlockSha256 {
    param([string]$DevSerial, [bool]$UseSu, [string]$BlockPath, [int64]$ByteCount, [int]$Bs = 4096, [int64]$SkipSectors = 0)
    $cmd = if ($SkipSectors -eq 0 -and ($ByteCount % $Bs) -eq 0) {
        "dd if='$BlockPath' bs=$Bs count=$([int64]($ByteCount / $Bs)) 2>/dev/null | sha256sum | tr -s ' \t' ' ' | cut -d' ' -f1"
    } elseif ($SkipSectors -gt 0 -and ($ByteCount % $Bs) -eq 0) {
        "dd if='$BlockPath' bs=$Bs skip=$SkipSectors count=$([int64]($ByteCount / $Bs)) 2>/dev/null | sha256sum | tr -s ' \t' ' ' | cut -d' ' -f1"
    } else {
        "head -c $ByteCount '$BlockPath' 2>/dev/null | sha256sum | tr -s ' \t' ' ' | cut -d' ' -f1"
    }
    $out = (Invoke-AdbShell -DevSerial $DevSerial -ShellCmd $cmd -UseSu $UseSu -TimeoutMs 180000).StdOut.Trim().ToLowerInvariant()
    if ($out.Length -ne 64) {
        throw "回读 SHA-256 输出异常 ($BlockPath): $out"
    }
    return $out
}

function Write-BlockFileVerified {
    param(
        [string]$DevSerial, [bool]$UseSu, [string]$LocalFile, [string]$BlockPath,
        [int]$Bs = 4096, [int64]$SeekSectors = 0, [string]$ExpectedSha256
    )
    $size = (Get-Item -LiteralPath $LocalFile).Length
    $tag = [guid]::NewGuid().ToString("N").Substring(0, 10)
    $remoteTmp = "/data/local/tmp/pabl_wr_$tag.bin"
    try {
        Invoke-Adb -DevSerial $DevSerial -ArgsList @("push", $LocalFile, $remoteTmp) -TimeoutMs 180000 | Out-Null
        # 解除可能存在的块设备只读标志（兼容 UFS Boot LUN1/LUN2 的 xbl_a/xbl_b force_ro）
        $bname = Split-Path -Leaf $BlockPath
        $parentName = $bname -replace '(?:p)?\d+$', ''
        $unroCmd = "for p in /sys/block/$bname/force_ro /sys/class/block/$bname/force_ro /sys/block/$parentName/force_ro /sys/class/block/$parentName/force_ro; do if [ -e `"`$p`" ]; then echo 0 > `"`$p`" 2>/dev/null || true; fi; done; blockdev --setrw '$BlockPath' 2>/dev/null || true"
        Invoke-AdbShell -DevSerial $DevSerial -ShellCmd $unroCmd -UseSu $UseSu -NoCheck | Out-Null

        $ddCmd = "dd if='$remoteTmp' of='$BlockPath' bs=$Bs seek=$SeekSectors conv=fsync 2>/dev/null && sync && (blockdev --flushbufs '$BlockPath' 2>/dev/null || true)"
        Invoke-AdbShell -DevSerial $DevSerial -ShellCmd $ddCmd -UseSu $UseSu -TimeoutMs 180000 | Out-Null
    } finally {
        Invoke-AdbShell -DevSerial $DevSerial -ShellCmd "rm -f '$remoteTmp'" -UseSu $UseSu -NoCheck | Out-Null
    }

    $got = Readback-BlockSha256 -DevSerial $DevSerial -UseSu $UseSu -BlockPath $BlockPath -ByteCount $size -Bs $Bs -SkipSectors $SeekSectors
    if (-not $got.Equals($ExpectedSha256, [StringComparison]::OrdinalIgnoreCase)) {
        throw "写盘回读 SHA-256 不一致 ($BlockPath, seek=$SeekSectors): 实际=$got, 期望=$ExpectedSha256"
    }
}

function Resolve-MiscPartitionInfo {
    param([string]$DevSerial, [bool]$UseSu)
    $probeCmd = 'for c in /dev/block/by-name/misc /dev/block/bootdevice/by-name/misc /dev/block/platform/soc/1d84000.ufshc/by-name/misc /dev/block/platform/soc/*/by-name/misc; do if [ -e "$c" ]; then p=$(readlink -f "$c" 2>/dev/null || echo "$c"); if [ -b "$p" ]; then sz=$(blockdev --getsize64 "$p" 2>/dev/null || echo 0); echo "$p|$sz"; break; fi; fi; done'
    $raw = (Invoke-AdbShell -DevSerial $DevSerial -ShellCmd $probeCmd -UseSu $UseSu -NoCheck).StdOut.Trim()
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    $line = ($raw -split "`r?`n") | Where-Object { $_ -match '^/dev/.+\|\d+$' } | Select-Object -First 1
    if (-not $line) { return $null }
    $parts = $line.Split("|")
    $sz = [int64]0
    if (-not [int64]::TryParse($parts[1], [ref]$sz)) { return $null }
    if ($sz -lt 8192) { return $null }
    return [PSCustomObject]@{ BlockPath = $parts[0]; Bytes = $sz }
}

function Invoke-SetMiscPrimaryBootAndroid {
    param([string]$DevSerial, [bool]$UseSu, [string]$BackupDir, [switch]$DryRunOnly)
    $miscInfo = Resolve-MiscPartitionInfo -DevSerial $DevSerial -UseSu $UseSu
    if (-not $miscInfo) {
        Write-Warn "未探测到可用的 misc 块设备（或容量小于 8 KiB），已跳过自动切换 Primary Boot OS。"
        return [PSCustomObject]@{ Ok = $false; LicenseAccepted = $false; Reason = "misc-not-found" }
    }
    $miscOrigPath = Join-Path $BackupDir "misc_lba1_orig.bin"
    $miscNewPath  = Join-Path $BackupDir "misc_lba1_android.bin"
    try {
        Pull-BlockRange -DevSerial $DevSerial -UseSu $UseSu -BlockPath $miscInfo.BlockPath -Bs 4096 -Skip 1 -Count 1 -LocalDest $miscOrigPath
    } catch {
        Write-Warn "读取 misc+0x1000 失败（已跳过自动切换，不影响已刷入的 boot/GPT）: $($_.Exception.Message)"
        return [PSCustomObject]@{ Ok = $false; LicenseAccepted = $false; Reason = "read-failed" }
    }
    $origBytes = [System.IO.File]::ReadAllBytes($miscOrigPath)
    $patchRes = [PablAutoRelock.MiscCfgEngine]::PatchPrimaryBootAndroid($origBytes)
    if (-not $patchRes.Ok) {
        Write-Warn "已安全跳过自动切换 Primary Boot OS: $($patchRes.Error)"
        return [PSCustomObject]@{ Ok = $false; LicenseAccepted = $false; Reason = $patchRes.Action }
    }
    if (-not $patchRes.Changed) {
        Write-Ok "misc+0x1000 默认启动系统 (Primary Boot OS) 已是 Android (Trailing Boot)，无需重复写入！"
        return [PSCustomObject]@{ Ok = $true; LicenseAccepted = $patchRes.LicenseAccepted; Reason = $patchRes.Action }
    }
    [System.IO.File]::WriteAllBytes($miscNewPath, $patchRes.OutputBlock)
    if ($DryRunOnly) {
        Write-Ok "[DryRun] misc+0x1000 配置块演练生成并自检通过（$($patchRes.Action)，LicenseTermsAccepted=$($patchRes.LicenseAccepted)，未写入手机）！"
        return [PSCustomObject]@{ Ok = $true; LicenseAccepted = $patchRes.LicenseAccepted; Reason = "dryrun-$($patchRes.Action)" }
    }
    try {
        Write-BlockFileVerified -DevSerial $DevSerial -UseSu $UseSu -LocalFile $miscNewPath -BlockPath $miscInfo.BlockPath -Bs 4096 -SeekSectors 1 -ExpectedSha256 $patchRes.OutputSha256
        Write-Ok "已自动将 Primary Boot OS 切换为 Android (Trailing Boot)！(misc+0x1000 4 KiB RMW + 回读 SHA-256 校验通过，原块已备份至 misc_lba1_orig.bin)"
        return [PSCustomObject]@{ Ok = $true; LicenseAccepted = $patchRes.LicenseAccepted; Reason = $patchRes.Action }
    } catch {
        Write-Err "写入 misc+0x1000 失败: $($_.Exception.Message)"
        Write-Warn "正在尝试自动恢复原厂 misc_lba1_orig.bin（不回滚已校验通过的 boot/GPT）..."
        try {
            Write-BlockFileVerified -DevSerial $DevSerial -UseSu $UseSu -LocalFile $miscOrigPath -BlockPath $miscInfo.BlockPath -Bs 4096 -SeekSectors 1 -ExpectedSha256 $patchRes.InputSha256
            Write-Ok "misc_lba1_orig.bin 已自动恢复并通过回读校验。"
        } catch {
            Write-Warn "misc+0x1000 恢复未确认成功（不影响开机进入 PABL-FB，可在 PABL Settings 手动设置）: $($_.Exception.Message)"
        }
        return [PSCustomObject]@{ Ok = $false; LicenseAccepted = $false; Reason = "write-failed" }
    }
}

function Complete-PostRebootPrimaryBootAndroid {
    param(
        [string]$DevSerial,
        [string]$DeviceSpec,
        [int]$TimeoutSec = 180
    )
    Write-Host ""
    Write-Info "正在自动监听设备首次进入 PABL-FB（最多等待 ${TimeoutSec} 秒，按 Ctrl+C 可随时跳过）..."
    Write-Info "请在手机屏幕弹出非商业许可协议后等待 10 秒倒计时并按电源键同意；"
    Write-Info "同意后若进入 PABL-FB 菜单，脚本会自动执行 oem set-primary-boot android 并自动开机进入 Android！"

    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $startTime = Get-Date
    Start-Sleep -Seconds 8
    $stockFbTicks = 0
    $skippedOther = $false

    while ((Get-Date) -lt $deadline) {
        # 1) 优先探测 PABL-FB Fastboot
        $fbRes = Invoke-NativeTool -ExePath $script:FastbootExe -ArgsList @("devices") -TimeoutMs 10000
        $fbSerials = @()
        if ($fbRes.ExitCode -eq 0) {
            foreach ($line in ($fbRes.StdOut -split "`r?`n")) {
                $t = $line.Trim()
                if (-not $t) { continue }
                $parts = $t -split "\s+"
                if ($parts.Count -ge 2 -and $parts[1] -eq "fastboot") {
                    $fbSerials += $parts[0]
                }
            }
        }
        $fbCand = ""
        if ($fbSerials -contains $DevSerial) {
            $fbCand = $DevSerial
        } elseif ($fbSerials.Count -eq 1) {
            $fbCand = $fbSerials[0]
        }

        if ($fbCand) {
            $pablDev = Get-FastbootVar -DevSerial $fbCand -VarName "pabl-fb-device"
            if (-not [string]::IsNullOrWhiteSpace($pablDev)) {
                $stockFbTicks = 0
                if (-not $pablDev.Equals($DeviceSpec, [StringComparison]::OrdinalIgnoreCase)) {
                    if (-not $skippedOther) {
                        Write-Warn "检测到另一台 PABL-FB 设备 ($fbCand, $pablDev)，与当前目标 ($DeviceSpec) 不匹配，已忽略。"
                        $skippedOther = $true
                    }
                } else {
                    Write-Info "检测到设备已进入 PABL-FB Fastboot ($fbCand, pabl-fb-device=$pablDev)，正在补设默认启动系统..."
                    $rSet = Invoke-Fastboot -DevSerial $fbCand -ArgsList @("oem", "set-primary-boot", "android") -NoCheck -TimeoutMs 15000
                    $setTxt = (($rSet.StdOut + "`n" + $rSet.StdErr).Trim())
                    if ($rSet.ExitCode -eq 0) {
                        $rVer = Invoke-Fastboot -DevSerial $fbCand -ArgsList @("oem", "set-primary-boot") -NoCheck -TimeoutMs 15000
                        $verTxt = (($rVer.StdOut + "`n" + $rVer.StdErr).Trim())
                        $verified = ($rVer.ExitCode -eq 0 -and $verTxt -match '(?i)primary-boot-os:\s*android') -or ($setTxt -match '(?i)primary-boot-os:\s*android')
                        if ($verified) {
                            Write-Ok "已通过 PABL-FB 官方 Fastboot 接口将 Primary Boot OS 设为 Android (Trailing Boot)（UEFI 持久化已校验）！"
                        } else {
                            Write-Ok "已向 PABL-FB 发送 oem set-primary-boot android 并收到成功应答！"
                        }
                        $rCont = Invoke-Fastboot -DevSerial $fbCand -ArgsList @("continue") -NoCheck -TimeoutMs 15000
                        if ($rCont.ExitCode -eq 0) {
                            Write-Ok "已自动发送 fastboot continue，手机正在开机进入伪回锁 Android 系统！"
                        } else {
                            Write-Warn "启动项已设置完成，请在手机屏幕手动选中 START 开机。"
                        }
                        return $true
                    } else {
                        Write-Warn "当前 PABL-FB 固件执行 oem set-primary-boot android 失败: $setTxt"
                        Write-Warn "请在手机『PABL 设置 (PABL Settings)』中手动切换一次『Android (Trailing Boot)』，再选 START 开机（之后会永久保持）。"
                        return $false
                    }
                }
            } else {
                $stockFbTicks++
                if ($stockFbTicks -ge 3) {
                    Write-Warn "检测到设备停留在原厂 Fastboot ($fbCand)，尚未进入 PABL-FB；请先排查 ABL/XBL 版本或槽位状态。"
                    return $false
                }
            }
        } else {
            $stockFbTicks = 0
        }

        # 2) 若步骤 [7/8] 已直接生效，手机会跳过 PABL-FB 菜单直接进入 Android
        if (((Get-Date) - $startTime).TotalSeconds -ge 15) {
            $adbRes = Invoke-NativeTool -ExePath $script:AdbExe -ArgsList @("devices") -TimeoutMs 10000
            if ($adbRes.ExitCode -eq 0) {
                $adbUp = $false
                foreach ($line in ($adbRes.StdOut -split "`r?`n")) {
                    $t = $line.Trim()
                    if ($t -match ("^" + [regex]::Escape($DevSerial) + "\s+device$")) {
                        $adbUp = $true
                        break
                    }
                }
                if ($adbUp) {
                    $bc = Invoke-Adb -DevSerial $DevSerial -ArgsList @("shell", "getprop", "sys.boot_completed") -NoCheck -TimeoutMs 8000
                    if ($bc.ExitCode -eq 0 -and $bc.StdOut.Trim() -eq "1") {
                        Write-Ok "手机已直接自动进入 Android 系统，默认启动系统已生效，无需补设！"
                        return $true
                    }
                }
            }
        }

        Start-Sleep -Seconds 2
    }

    Write-Warn "等待超时（${TimeoutSec} 秒内未检测到 PABL-FB Fastboot 或 Android 开机完成），本次刷入已完成且不受影响。"
    Write-Info "若手机仍停在 PABL-FB 界面，请在『PABL 设置 (PABL Settings)』手动切一次『Android (Trailing Boot)』再选 START（之后会永久保持）。"
    return $false
}

function Write-FlashState {
    param(
        [string]$BackupDir, [string]$State, [string]$DevSerial,
        [string]$DeviceSpec, [string]$Slot, [string]$Mode
    )
    if ([string]::IsNullOrWhiteSpace($BackupDir) -or -not (Test-Path -LiteralPath $BackupDir)) { return }
    try {
        $obj = @{
            state       = $State
            serial      = $DevSerial
            device_spec = $DeviceSpec
            active_slot = $Slot
            mode        = $Mode
            updated_at  = (Get-Date).ToString("o")
        }
        $path = Join-Path $BackupDir "flash_state.json"
        [System.IO.File]::WriteAllText($path, ($obj | ConvertTo-Json -Depth 3), [System.Text.UTF8Encoding]::new($false))
    } catch {}
}

function Get-StockBootExpectedSha {
    param([string]$BackupDir, [string]$Slot)
    $mfPath = Join-Path $BackupDir "backup_manifest.json"
    if (-not (Test-Path -LiteralPath $mfPath)) { return "" }
    try {
        $bm = (Get-Content -LiteralPath $mfPath -Raw -Encoding UTF8) | ConvertFrom-Json
        if ($bm.partitions) {
            foreach ($p in $bm.partitions) {
                $pn = if ($p.PartName) { $p.PartName } elseif ($p.part_name) { $p.part_name } else { "" }
                $sh = if ($p.Sha256) { $p.Sha256 } elseif ($p.sha256) { $p.sha256 } else { "" }
                if ($pn -eq "boot_$Slot" -and $sh.Length -eq 64) { return $sh.ToLowerInvariant() }
            }
        }
    } catch {}
    return ""
}

function Find-OnlineFastbootSerial {
    param([string]$PreferredSerial = "")
    $res = Invoke-Fastboot -DevSerial "" -ArgsList @("devices") -NoCheck
    if ($res.ExitCode -ne 0) { return "" }
    $found = @()
    foreach ($line in ($res.StdOut -split "`r?`n")) {
        $t = $line.Trim()
        if ($t -match "^(\S+)\s+fastboot\b") { $found += $Matches[1] }
    }
    if ($found.Count -eq 0) { return "" }
    if (-not [string]::IsNullOrWhiteSpace($PreferredSerial)) {
        if ($found -contains $PreferredSerial) { return $PreferredSerial }
        return ""
    }
    if ($found.Count -eq 1) { return $found[0] }
    return ""
}

function Wait-ForFastbootSerialBrief {
    param([string]$PreferredSerial = "", [int]$TimeoutSec = 15)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $ser = Find-OnlineFastbootSerial -PreferredSerial $PreferredSerial
        if (-not [string]::IsNullOrWhiteSpace($ser)) { return $ser }
        Start-Sleep -Seconds 1
    }
    return ""
}

function Invoke-AutoRepairViaFastboot {
    param(
        [string]$BackupDir, [string]$DevSerial, [string]$Slot,
        [int]$WaitSec = 0, [switch]$RebootAfter
    )
    if ([string]::IsNullOrWhiteSpace($BackupDir) -or -not (Test-Path -LiteralPath $BackupDir)) { return $false }
    if ($Slot -ne "a" -and $Slot -ne "b") { $Slot = "a" }
    $slotUpper = $Slot.ToUpperInvariant()

    $fbBoth = Join-Path $BackupDir "gpt_staged\Stock_GPT_both4_$slotUpper.bin"
    if (-not (Test-Path -LiteralPath $fbBoth) -or (Get-Item -LiteralPath $fbBoth).Length -ne 45056) {
        $liveMain = Join-Path $BackupDir "gpt_live\gpt_main4.bin"
        if (Test-Path -LiteralPath $liveMain) {
            try {
                $tmpDir = Join-Path $BackupDir "gpt_repair_tmp"
                $rp = [PablAutoRelock.GptEngine]::PatchMainGptForFastboot($liveMain, $tmpDir, "restore", $Slot)
                if ($rp.Ok -and $rp.FastbootBothTargetPath -and (Test-Path -LiteralPath $rp.FastbootBothTargetPath)) {
                    $fbBoth = $rp.FastbootBothTargetPath
                } elseif ($rp.Ok -and $rp.FastbootBothStockPath -and (Test-Path -LiteralPath $rp.FastbootBothStockPath)) {
                    $fbBoth = $rp.FastbootBothStockPath
                }
            } catch {}
        }
    }
    if (-not (Test-Path -LiteralPath $fbBoth) -or (Get-Item -LiteralPath $fbBoth).Length -ne 45056) {
        Write-Err "自动修复失败：备份目录缺少合法的 45056B Stock_GPT_both4_$slotUpper.bin ($BackupDir)"
        return $false
    }

    $stockBoot = Join-Path $BackupDir "partitions_live\boot_$Slot.img"
    $bootValid = (Test-Path -LiteralPath $stockBoot) -and ((Get-Item -LiteralPath $stockBoot).Length -gt 0)
    if ($bootValid) {
        $expBootSha = Get-StockBootExpectedSha -BackupDir $BackupDir -Slot $Slot
        if ($expBootSha) {
            $gotBootSha = [PablAutoRelock.CryptoHelper]::Sha256File($stockBoot)
            if (-not $gotBootSha.Equals($expBootSha, [StringComparison]::OrdinalIgnoreCase)) {
                Write-Err "自动修复拒绝写入损坏的原厂 boot_$Slot.img（SHA-256 与 backup_manifest.json 不符）。"
                $bootValid = $false
            }
        }
    }

    $fbSer = if ($WaitSec -gt 0) {
        Wait-ForFastbootSerialBrief -PreferredSerial $DevSerial -TimeoutSec $WaitSec
    } else {
        Find-OnlineFastbootSerial -PreferredSerial $DevSerial
    }
    if ([string]::IsNullOrWhiteSpace($fbSer)) { return $false }

    Write-Warn "已在 Fastboot 检测到设备 $fbSer，正在自动按安全顺序修复分区表（先 GPT4，后 boot）..."
    $gptOk = $false
    $bootOk = $false
    try {
        Invoke-Fastboot -DevSerial $fbSer -ArgsList @("flash", "partition:4", $fbBoth) | Out-Null
        Invoke-Fastboot -DevSerial $fbSer -ArgsList @("set_active", $Slot) -NoCheck | Out-Null
        $gptOk = $true
        Write-Ok "  [1/2] Fastboot 自动修复原厂 LUN4 分区表 (partition:4) 成功！"
    } catch {
        Write-Err "  [1/2] Fastboot 自动修复 partition:4 失败: $($_.Exception.Message)"
        return $false
    }

    if ($bootValid) {
        $isPabl = -not [string]::IsNullOrWhiteSpace((Get-FastbootVar -DevSerial $fbSer -VarName "pabl-fb-device"))
        $bootTarget = if ($isPabl) { "raw_boot_$Slot" } else { "boot_$Slot" }
        try {
            Invoke-Fastboot -DevSerial $fbSer -ArgsList @("flash", $bootTarget, $stockBoot) | Out-Null
            $bootOk = $true
            Write-Ok "  [2/2] Fastboot 自动恢复原厂 $bootTarget 成功！"
        } catch {
            Write-Err "  [2/2] Fastboot 自动恢复 $bootTarget 失败: $($_.Exception.Message)"
        }
    } else {
        Write-Warn "  [2/2] 未找到通过校验的原厂 boot_$Slot.img，已仅完成 LUN4 分区表修复。"
    }

    if ($gptOk -and $bootOk) {
        Write-FlashState -BackupDir $BackupDir -State "rolled_back" -DevSerial $fbSer -DeviceSpec "" -Slot $Slot -Mode "fastboot"
        $script:DeviceModified = $false
        Write-Ok "自动防砖修复完成！原厂 LUN4 分区表与原厂 boot_$Slot 已全部恢复。"
        if ($RebootAfter) {
            Write-Info "正在自动重启回原厂系统..."
            Invoke-Fastboot -DevSerial $fbSer -ArgsList @("reboot") -NoCheck | Out-Null
        }
        return $true
    }
    return $gptOk
}

function Invoke-AutoRecoverInterruptedFlash {
    param($Connection)
    if (-not (Test-Path -LiteralPath $BackupsRoot)) { return $false }
    $dirs = Get-ChildItem -LiteralPath $BackupsRoot -Directory -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
    $hitDir = $null
    $hitState = $null
    foreach ($d in $dirs) {
        $stPath = Join-Path $d.FullName "flash_state.json"
        $mfPath = Join-Path $d.FullName "backup_manifest.json"
        if (-not (Test-Path -LiteralPath $stPath) -or -not (Test-Path -LiteralPath $mfPath)) { continue }
        try {
            $st = (Get-Content -LiteralPath $stPath -Raw -Encoding UTF8) | ConvertFrom-Json
            if ($st.state -eq "in_progress" -and $st.serial -eq $Connection.Serial) {
                $hitDir = $d.FullName
                $hitState = $st
                break
            }
        } catch {}
    }
    if (-not $hitDir) { return $false }

    $slot = if ($hitState.active_slot -eq "b") { "b" } else { "a" }
    Write-Host ""
    Write-Host "================================================================================" -ForegroundColor Red
    Write-Host "【防砖保护已触发：检测到该设备上一次刷写异常中断/未完成！】" -ForegroundColor Red
    Write-Host "  设备序列号 : $($Connection.Serial)" -ForegroundColor Yellow
    Write-Host "  上次机型   : $($hitState.device_spec) (槽位 _$slot)" -ForegroundColor Yellow
    Write-Host "  备份目录   : $hitDir" -ForegroundColor White
    Write-Host "================================================================================" -ForegroundColor Red

    if ($Connection.Mode -eq "fastboot") {
        Write-Warn "设备当前处于 Fastboot，3 秒后将自动修复原厂 LUN4 分区表并恢复原厂 boot_$slot（按 Ctrl+C 可取消）..."
        for ($s = 3; $s -ge 1; $s--) {
            Write-Host "  自动修复倒计时: $s ..." -ForegroundColor Yellow
            Start-Sleep -Seconds 1
        }
        $ok = Invoke-AutoRepairViaFastboot -BackupDir $hitDir -DevSerial $Connection.Serial -Slot $slot -WaitSec 0 -RebootAfter
        if ($ok) { return $true }
        throw "自动修复未完全成功，请查看 $hitDir\失败救援指南.txt 手动救援。"
    } else {
        # ADB 开机态：先只读检查当前 LUN4 GPT 是否真的受损，避免误覆写已正常开机的手机
        $gptHealthy = $false
        try {
            $useSu = Detect-AdbRootMode -DevSerial $Connection.Serial
            $disk = Discover-Lun4Disk -DevSerial $Connection.Serial -UseSu $useSu
            $tmpDir = Join-Path $hitDir "auto_check_tmp"
            $lg = Extract-LiveLun4Gpt -DevSerial $Connection.Serial -UseSu $useSu -DiskInfo $disk -OutDir $tmpDir
            $mGpt = [PablAutoRelock.GptEngine]::Parse([System.IO.File]::ReadAllBytes($lg.MainPath))
            $bGpt = [PablAutoRelock.GptEngine]::Parse([System.IO.File]::ReadAllBytes($lg.BakPath))
            $vm = [PablAutoRelock.GptEngine]::Verify($mGpt, "any", "any")
            $vb = [PablAutoRelock.GptEngine]::Verify($bGpt, "any", "any")
            $gptHealthy = ($vm.Ok -and $vb.Ok)
            if (-not $gptHealthy) {
                Write-Err "检测到当前设备 LUN4 GPT 自检异常！main=[$($vm.Errors -join '; ')] bak=[$($vb.Errors -join '; ')]"
                $ans = (Read-Host "按回车立即通过 ADB 自动修复原厂 LUN4 分区表与 boot_$slot（输入 N 跳过）").Trim().ToUpperInvariant()
                if ($ans -ne "N") {
                    $mainOrig = Join-Path $hitDir "gpt_live\gpt_main4.bin"
                    $bakOrig  = Join-Path $hitDir "gpt_live\gpt_backup4.bin"
                    $bootOrig = Join-Path $hitDir "partitions_live\boot_$slot.img"
                    if ((Test-Path -LiteralPath $mainOrig) -and (Test-Path -LiteralPath $bakOrig)) {
                        $mSha = [PablAutoRelock.CryptoHelper]::Sha256File($mainOrig)
                        $bSha = [PablAutoRelock.CryptoHelper]::Sha256File($bakOrig)
                        $bh = [PablAutoRelock.GptEngine]::Parse([System.IO.File]::ReadAllBytes($bakOrig))
                        Write-BlockFileVerified -DevSerial $Connection.Serial -UseSu $useSu -LocalFile $bakOrig -BlockPath $disk.DiskPath -Bs $disk.SectorSize -SeekSectors $bh.PartEntryLba -ExpectedSha256 $bSha
                        Write-BlockFileVerified -DevSerial $Connection.Serial -UseSu $useSu -LocalFile $mainOrig -BlockPath $disk.DiskPath -Bs $disk.SectorSize -SeekSectors 0 -ExpectedSha256 $mSha
                        Write-Ok "已通过 ADB 自动修复原厂 LUN4 主/备 GPT！"
                    }
                    if (Test-Path -LiteralPath $bootOrig) {
                        $bootPart = Resolve-PartitionBlock -DevSerial $Connection.Serial -UseSu $useSu -PartName "boot_$slot"
                        $bootSha = [PablAutoRelock.CryptoHelper]::Sha256File($bootOrig)
                        Write-BlockFileVerified -DevSerial $Connection.Serial -UseSu $useSu -LocalFile $bootOrig -BlockPath $bootPart.BlockPath -Bs 4096 -SeekSectors 0 -ExpectedSha256 $bootSha
                        Write-Ok "已通过 ADB 自动恢复原厂 boot_$slot！"
                    }
                    Write-FlashState -BackupDir $hitDir -State "rolled_back" -DevSerial $Connection.Serial -DeviceSpec $hitState.device_spec -Slot $slot -Mode "adb"
                    return $true
                }
            }
        } catch {}

        if ($gptHealthy) {
            Write-Warn "检测到设备当前已正常开机且 LUN4 GPT 自检通过；上次刷写记录停留在 in_progress。"
            $ans = (Read-Host "输入 Y 按备份强制还原原厂，直接回车将旧记录标为已忽略并继续").Trim().ToUpperInvariant()
            if ($ans -eq "Y") {
                Invoke-RestoreStockMenu -Mode "adb" -DevSerial $Connection.Serial
                Write-FlashState -BackupDir $hitDir -State "rolled_back" -DevSerial $Connection.Serial -DeviceSpec $hitState.device_spec -Slot $slot -Mode "adb"
                return $true
            }
            Write-FlashState -BackupDir $hitDir -State "dismissed" -DevSerial $Connection.Serial -DeviceSpec $hitState.device_spec -Slot $slot -Mode "adb"
        }
    }
    return $false
}

# ==============================================================================
# 8. 模式 A：ADB Root 全自动一键伪回锁（含自动备份、无损尾随、回读校验与失败自动回滚）
# ==============================================================================
function Invoke-AdbAutoRelock {
    param($Identity, $TargetDevice, $Manifest)

    $devSerial = $Identity.Serial
    $script:CurrentSerial = $devSerial
    $script:CurrentDeviceSpec = $TargetDevice.Spec

    $useSu = Detect-AdbRootMode -DevSerial $devSerial
    Write-Ok ("Root 权限验证通过（模式: {0}）" -f $(if ($useSu) { "su -c" } else { "adbd root" }))

    Run-AdbPreFlightChecks -DevSerial $devSerial -UseSu $useSu

    $ts = Get-Date -Format "yyyyMMdd_HHmmss"
    $shortDev = ($TargetDevice.Spec -split "/")[-1]
    $backupDir = Join-Path $BackupsRoot "${shortDev}_${devSerial}_${ts}"
    $gptLiveDir = Join-Path $backupDir "gpt_live"
    $gptStagedDir = Join-Path $backupDir "gpt_staged"
    $partBakDir = Join-Path $backupDir "partitions_live"
    $workDir = Join-Path $backupDir "work"
    New-Item -ItemType Directory -Force -Path $gptLiveDir, $gptStagedDir, $partBakDir, $workDir | Out-Null

    $script:CurrentBackupDir = $backupDir
    $script:LogFile = Join-Path $backupDir "run.log"
    Write-LogLine "Start ADB Auto-Relock for $($TargetDevice.Spec) on $devSerial"

    # 1. 动态探测 LUN4 并提取实时主/备 GPT
    Write-Info "步骤 [1/8] 正在探测 LUN4 块设备并读取实时主/备 GPT4..."
    $disk = Discover-Lun4Disk -DevSerial $devSerial -UseSu $useSu
    Write-Ok "LUN4 节点: $($disk.DiskPath) (probe=$($disk.ProbePart), 扇区=$($disk.SectorSize)B, 总扇区=$($disk.DiskSectors))"

    $liveGptFiles = Extract-LiveLun4Gpt -DevSerial $devSerial -UseSu $useSu -DiskInfo $disk -OutDir $gptLiveDir
    $gptPlan = [PablAutoRelock.GptEngine]::ProcessLiveGpt($liveGptFiles.MainPath, $liveGptFiles.BakPath, $gptStagedDir, "noavb-rename")
    if (-not $gptPlan.Ok) {
        throw $gptPlan.Error
    }

    $liveSlot = $gptPlan.ActiveSlot
    $script:CurrentSlot = $liveSlot

    # 交叉校验 Android 槽位与 GPT 活动槽位
    $androidSlotRaw = $Identity.Props["ro.boot.slot_suffix"]
    if ($androidSlotRaw -and ($androidSlotRaw -replace "^_", "") -ne $liveSlot) {
        throw "严重冲突：Android 当前槽位 ($androidSlotRaw) 与 LUN4 GPT 活动槽位 (_$liveSlot) 不一致！请先重启手机使槽位同步后再执行。"
    }
    Write-Ok "LUN4 GPT 自检通过！当前布局=$($gptPlan.LiveLayout), 活动槽位=_$liveSlot, 分区数=$($gptPlan.PartCount)"

    # 生成失败救援指南（写盘前即生成，确保任何时刻都有救砖指引）
    $guidePath = Write-RescueGuideFile -BackupDir $backupDir -Slot $liveSlot -DeviceDisplay $TargetDevice.Display
    Write-Info "已生成专属救援文档: $guidePath"

    # 2. 完整备份关键原厂分区
    Write-Info "步骤 [2/8] 正在完整备份关键分区至本地安全目录..."
    $bootPart = Resolve-PartitionBlock -DevSerial $devSerial -UseSu $useSu -PartName "boot_$liveSlot"
    if (-not $bootPart) {
        throw "无法定位当前活动槽位分区 boot_$liveSlot。"
    }
    $bootBak = Backup-FullPartition -DevSerial $devSerial -UseSu $useSu -PartInfo $bootPart -BackupDir $partBakDir
    Write-Ok "已备份 boot_$liveSlot ($([math]::Round($bootBak.Bytes / 1MB, 1)) MiB, sha256=$($bootBak.Sha256.Substring(0,16))...)"

    $extraParts = @("vbmeta_a", "xbmeta_a", "vbmeta_b", "init_boot_$liveSlot", "abl_$liveSlot", "xbl_$liveSlot")
    $backupRecords = @($bootBak)
    foreach ($ep in $extraParts) {
        $pi = Resolve-PartitionBlock -DevSerial $devSerial -UseSu $useSu -PartName $ep
        if ($pi) {
            try {
                $rec = Backup-FullPartition -DevSerial $devSerial -UseSu $useSu -PartInfo $pi -BackupDir $partBakDir
                $backupRecords += $rec
                Write-Info "  已附带备份 $ep (sha256=$($rec.Sha256.Substring(0,16))...)"
            } catch {
                Write-Warn "  附带备份 $ep 跳过: $($_.Exception.Message)"
            }
        }
    }

    # 保存备份清单 JSON
    $manifestObj = @{
        created_at   = (Get-Date).ToString("o")
        device_spec  = $TargetDevice.Spec
        device_name  = $TargetDevice.Display
        serial       = $devSerial
        active_slot  = $liveSlot
        lun4_disk    = $disk.DiskPath
        sector_size  = $disk.SectorSize
        live_layout  = $gptPlan.LiveLayout
        backup_lba   = $gptPlan.BackupPartEntryLba
        partitions   = $backupRecords
    }
    [System.IO.File]::WriteAllText((Join-Path $backupDir "backup_manifest.json"), ($manifestObj | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))

    # 3. 检查当前 boot 状态（首次安装 vs 已装 PABL-FB 升级）
    $bootInspect = [PablAutoRelock.TrailingBootEngine]::InspectBootImage($bootBak.File)
    if (-not $bootInspect.Ok) {
        throw "本机 boot_$liveSlot 镜像解析失败: $($bootInspect.Error)"
    }
    Write-Ok "当前 boot_$liveSlot 状态: $($bootInspect.Summary)"

    if ($bootInspect.IsPablFront) {
        if (-not $bootInspect.FrontDeviceSpec.Equals($TargetDevice.Spec, [StringComparison]::OrdinalIgnoreCase)) {
            throw "当前槽位已安装的 PABL-FB 设备标识 ($($bootInspect.FrontDeviceSpec)) 与目标设备 ($($TargetDevice.Spec)) 不一致，已强制阻断！"
        }
        if ($gptPlan.LiveLayout -eq "noavb-rename") {
            Write-Host ""
            Write-Warn "检测到您的设备已经完成 NO_AVB 伪回锁（已安装 PABL-FB 且 GPT 已为 noavb-rename 布局）！"
            Write-Host "  [1] 继续更新/重刷最新官方 PABL-FB 前段固件（保留现有尾随内核）" -ForegroundColor Cyan
            Write-Host "  [2] 转为执行【一键还原原厂（撤回伪回锁）】" -ForegroundColor Yellow
            Write-Host "  [0] 退出" -ForegroundColor Gray
            $ch = Read-Host "请选择 [默认 1]"
            if ($ch.Trim() -eq "0") { return }
            if ($ch.Trim() -eq "2") {
                Invoke-RestoreStockMenu -Mode "adb" -DevSerial $devSerial
                return
            }
        }
    }

    # 4. 获取并严格校验 PABL-FB 固件与 OTA Bridge 模块
    $useLocalImg = -not [string]::IsNullOrWhiteSpace($TargetDevice.LocalImgPath)
    if ($useLocalImg) {
        Write-Info "步骤 [3/8] 使用本地自建 PABL-FB 镜像并执行严格格式与设备标识校验..."
        $pablImgLocal = $TargetDevice.LocalImgPath
        if (-not (Test-Path -LiteralPath $pablImgLocal)) {
            throw "本地 PABL-FB 镜像文件不存在: $pablImgLocal"
        }
        $imgCheck = [PablAutoRelock.TrailingBootEngine]::ValidateFrontPablFile($pablImgLocal, $TargetDevice.Spec, "")
        if (-not $imgCheck.Ok) {
            throw "本地自建 PABL-FB 镜像安全校验未通过: $($imgCheck.Error)"
        }
        Write-Ok "本地自建 PABL-FB 镜像校验通过！(SHA-256=$($imgCheck.Sha256.Substring(0,16))... | BootImg v$($imgCheck.HeaderVersion) ARMd/_FVH [OK] | pabl_fb.device=$($imgCheck.DeviceSpec) [OK])"
    } else {
        Write-Info "步骤 [3/8] 正在从 GitHub Release 获取最新固件 ($($TargetDevice.Version))..."
        $imgFileName = if (-not [string]::IsNullOrWhiteSpace($TargetDevice.ImgFileName)) { $TargetDevice.ImgFileName } else { Split-Path -Leaf $TargetDevice.ImgUrl }
        $pablImgLocal = Join-Path $DownloadDir $imgFileName
        $activeSha = $TargetDevice.Sha256
        $dlOk = Download-TargetPablImage -TargetDevice $TargetDevice -OutFile $pablImgLocal
        if ((-not $dlOk) -and (-not [string]::IsNullOrWhiteSpace($TargetDevice.FallbackImgUrl))) {
            Write-Warn "上游 Nightly 固件下载失败，自动回退至官方稳定版 ($($TargetDevice.FallbackVersion))..."
            $fbName = if (-not [string]::IsNullOrWhiteSpace($TargetDevice.FallbackImgFileName)) { $TargetDevice.FallbackImgFileName } else { Split-Path -Leaf $TargetDevice.FallbackImgUrl }
            $fbLocal = Join-Path $DownloadDir $fbName
            if (Download-WithFallback -Url $TargetDevice.FallbackImgUrl -OutFile $fbLocal -ExpectedSha256 $TargetDevice.FallbackSha256 -TimeoutSec 20) {
                $pablImgLocal = $fbLocal
                $activeSha = $TargetDevice.FallbackSha256
                $dlOk = $true
            }
        }
        if (-not $dlOk) {
            Write-Warn "自动下载失败！如果您本地已手动下载了 $imgFileName（或对应 Release .zip 压缩包），可直接拖入其路径（或直接回车退出）"
            $manualPath = (Read-Host "本地固件或压缩包路径").Trim('"', "'", ' ')
            if ([string]::IsNullOrWhiteSpace($manualPath) -or -not (Test-Path -LiteralPath $manualPath)) {
                throw "未获取到 PABL-FB 固件镜像，已安全退出（未修改手机任何分区）。"
            }
            if ($manualPath.EndsWith(".zip", [StringComparison]::OrdinalIgnoreCase) -and (-not [string]::IsNullOrWhiteSpace($TargetDevice.ExtractZipEntry))) {
                Extract-EntryFromNestedZip -ZipPath $manualPath -EntryFileName $TargetDevice.ExtractZipEntry -OutFile $pablImgLocal -ExpectedSha256 $activeSha
            } else {
                $pablImgLocal = $manualPath
            }
        }

        $imgCheck = [PablAutoRelock.TrailingBootEngine]::ValidateFrontPablFile($pablImgLocal, $TargetDevice.Spec, $activeSha)
        if (-not $imgCheck.Ok) {
            throw "PABL-FB 固件安全校验未通过: $($imgCheck.Error)"
        }
        Write-Ok "PABL-FB 固件三重校验全部通过！(SHA-256 [OK] | BootImg v$($imgCheck.HeaderVersion) ARMd/_FVH [OK] | pabl_fb.device=$($imgCheck.DeviceSpec) [OK])"
    }

    # 顺带下载官方 pabl_ota_bridge.zip（优先拉取上游 Nightly OTA Bridge 并校验 SHA-256，失败自动回退稳定版）
    $otaZipLocal = $null
    $otaUrl = if (-not [string]::IsNullOrWhiteSpace($TargetDevice.OtaZipUrl)) { $TargetDevice.OtaZipUrl } else { $Manifest.zipUrl }
    $otaVer = if (-not [string]::IsNullOrWhiteSpace($TargetDevice.OtaZipVersion)) { $TargetDevice.OtaZipVersion } else { $Manifest.version }
    $otaSha = if (-not [string]::IsNullOrWhiteSpace($TargetDevice.OtaZipSha256)) { $TargetDevice.OtaZipSha256 } else { "" }
    if (-not [string]::IsNullOrWhiteSpace($otaUrl)) {
        $otaZipPath = Join-Path $DownloadDir "pabl_ota_bridge_$otaVer.zip"
        if (Download-WithFallback -Url $otaUrl -OutFile $otaZipPath -ExpectedSha256 $otaSha) {
            $otaZipLocal = $otaZipPath
        } elseif ((-not [string]::IsNullOrWhiteSpace($Manifest.zipUrl)) -and ($otaUrl -ne $Manifest.zipUrl)) {
            Write-Warn "Nightly pabl_ota_bridge.zip 下载失败，自动回退至稳定版 ($($Manifest.version))..."
            $fbOtaPath = Join-Path $DownloadDir "pabl_ota_bridge_$($Manifest.version).zip"
            if (Download-WithFallback -Url $Manifest.zipUrl -OutFile $fbOtaPath -ExpectedSha256 "") {
                $otaZipLocal = $fbOtaPath
            } else {
                Write-Warn "pabl_ota_bridge.zip 下载失败（不影响本次伪回锁刷入，开机后可自行前往原作者 Release 下载安装）。"
            }
        } else {
            Write-Warn "pabl_ota_bridge.zip 下载失败（不影响本次伪回锁刷入，开机后可自行前往原作者 Release 下载安装）。"
        }
    }

    # 5. 在 PC 端封装无损尾随内核 boot 镜像并执行字节级回溯重建校验
    Write-Info "步骤 [4/8] 正在构建并验证目标 boot_$liveSlot 镜像..."
    $packedBootPath = Join-Path $workDir "boot_${liveSlot}_packed.img"
    $packRes = $null
    if ($bootInspect.IsPablFront -and $bootInspect.HasValidPabt) {
        $packRes = [PablAutoRelock.TrailingBootEngine]::UpdateFrontPablOnly($bootBak.File, $pablImgLocal, $packedBootPath)
    } else {
        $packRes = [PablAutoRelock.TrailingBootEngine]::PackLosslessTrailingBoot($pablImgLocal, $bootBak.File, $packedBootPath, $bootPart.Bytes, $false)
        if (-not $packRes.Ok -and $packRes.Error -eq "NON_AVB_BOOT") {
            Write-Warn "检测到您当前的 boot_$liveSlot 不含官方 AVBf 签名尾（可能是第三方 GKI 内核）。"
            Write-Warn "为了获得最佳的 FBE 解密与原厂 KeyMint 兼容性，原作者推荐使用原厂签名 boot。"
            $yn = Read-Host "是否仍以标准尾随模式封装当前内核继续？(输入 y 继续，其他退出)"
            if ($yn.Trim().ToLowerInvariant() -ne "y") {
                throw "用户取消封装非 AVB 内核，已安全退出（未修改手机任何分区）。"
            }
            $packRes = [PablAutoRelock.TrailingBootEngine]::PackLosslessTrailingBoot($pablImgLocal, $bootBak.File, $packedBootPath, $bootPart.Bytes, $true)
        }
    }
    if (-not $packRes.Ok) {
        throw "尾随内核镜像构建/自检失败: $($packRes.Error)"
    }
    if ($packRes.Warning) {
        Write-Warn $packRes.Warning
    }
    Write-Ok "目标 boot_$liveSlot 构建并自检通过！模式: $($packRes.ModeUsed)"
    if ($packRes.ReconstructedSha256) {
        $reconLabel = if ($packRes.Warning) { "清理重复 AVBf 副本后的原厂 SHA-256" } else { "备份原厂 SHA-256" }
        Write-Ok "无损回溯重建证明: 重建 SHA-256 == $reconLabel ($($packRes.ReconstructedSha256.Substring(0,16))...) 100% 一致！"
    }

    # 展示最终写盘计划
    Write-Host ""
    Write-Host "========================= 【即将写入计划摘要】 =========================" -ForegroundColor Cyan
    Write-Host "  目标设备 : $($TargetDevice.Display) ($devSerial)"
    Write-Host "  活动槽位 : _$liveSlot"
    Write-Host "  1) boot_$liveSlot ($($bootPart.BlockPath)) <- PABL-FB + 无损尾随内核 ($($packRes.OutputSha256.Substring(0,16))...)"
    if ($gptPlan.Changed) {
        Write-Host "  2) LUN4 GPT ($($disk.DiskPath)) : $($gptPlan.LiveLayout) -> $($gptPlan.TargetLayout) ($($gptPlan.RenamedSummary))"
    } else {
        Write-Host "  2) LUN4 GPT ($($disk.DiskPath)) : 已是 $($gptPlan.LiveLayout)，无需改写"
    }
    Write-Host "  3) misc+0x1000 : 自动将 Primary Boot OS 切换为 Android (Trailing Boot)（4 KiB RMW + 回读校验，保留协议确认状态）"
    Write-Host "  原厂备份 : $backupDir"
    Write-Host "========================================================================" -ForegroundColor Cyan

    if ($DryRun) {
        $null = Invoke-SetMiscPrimaryBootAndroid -DevSerial $devSerial -UseSu $useSu -BackupDir $backupDir -DryRunOnly
        Write-Ok "[DryRun 模拟演练模式] 所有校验与镜像生成已完成，未向手机写入任何字节！"
        return
    }

    Write-Warn "3 秒后自动开始原子写盘（全程请勿拔掉数据线！按 Ctrl+C 可立即取消）..."
    for ($s = 3; $s -ge 1; $s--) {
        Write-Host "  倒计时: $s ..." -ForegroundColor Yellow
        Start-Sleep -Seconds 1
    }

    # 6. 原子写盘 + 全量回读校验 + 异常独立自动回滚（含 Fastboot 二级分区表自动修复兜底）
    Write-Info "步骤 [5/8] 正在写入 boot_$liveSlot 并执行全量回读 SHA-256 校验..."
    Write-FlashState -BackupDir $backupDir -State "in_progress" -DevSerial $devSerial -DeviceSpec $TargetDevice.Spec -Slot $liveSlot -Mode "adb"
    $script:DeviceModified = $true
    try {
        Write-BlockFileVerified -DevSerial $devSerial -UseSu $useSu -LocalFile $packedBootPath -BlockPath $bootPart.BlockPath -Bs 4096 -SeekSectors 0 -ExpectedSha256 $packRes.OutputSha256
        Write-Ok "boot_$liveSlot 写盘及全量回读 SHA-256 校验 100% 通过！"
    } catch {
        Write-Err "boot_$liveSlot 写盘或校验失败: $($_.Exception.Message)"
        Write-Warn "此时 LUN4 GPT 尚未改动，正在自动回滚还原原厂 boot_$liveSlot..."
        $rbOk = $false
        try {
            Write-BlockFileVerified -DevSerial $devSerial -UseSu $useSu -LocalFile $bootBak.File -BlockPath $bootPart.BlockPath -Bs 4096 -SeekSectors 0 -ExpectedSha256 $bootBak.Sha256
            $rbOk = $true
            $script:DeviceModified = $false
            Write-FlashState -BackupDir $backupDir -State "rolled_back" -DevSerial $devSerial -DeviceSpec $TargetDevice.Spec -Slot $liveSlot -Mode "adb"
            Write-Ok "自动回滚成功！原厂 boot_$liveSlot 已 100% 完整还原并通过校验。"
        } catch {
            Write-Err "ADB 自动回滚失败: $($_.Exception.Message)"
            $rbOk = Invoke-AutoRepairViaFastboot -BackupDir $backupDir -DevSerial $devSerial -Slot $liveSlot -WaitSec 15 -RebootAfter
            if (-not $rbOk) {
                Write-Err "请立即按备份目录内《失败救援指南.txt》处理！"
            }
        }
        throw "boot_$liveSlot 写入异常已中止。"
    }

    if ($gptPlan.Changed) {
        Write-Info "步骤 [6/8] 正在写入零空洞更名 LUN4 GPT（先备表、后主表，逐表回读校验）..."
        $bakOrigSha  = [PablAutoRelock.CryptoHelper]::Sha256File($liveGptFiles.BakPath)
        $mainOrigSha = [PablAutoRelock.CryptoHelper]::Sha256File($liveGptFiles.MainPath)
        try {
            Write-BlockFileVerified -DevSerial $devSerial -UseSu $useSu -LocalFile $gptPlan.BackupTargetPath -BlockPath $disk.DiskPath -Bs $disk.SectorSize -SeekSectors $gptPlan.BackupPartEntryLba -ExpectedSha256 $gptPlan.BackupTargetSha256
            Write-Ok "  LUN4 备 GPT (LBA $($gptPlan.BackupPartEntryLba)) 写盘及回读校验通过！"

            Write-BlockFileVerified -DevSerial $devSerial -UseSu $useSu -LocalFile $gptPlan.PrimaryTargetPath -BlockPath $disk.DiskPath -Bs $disk.SectorSize -SeekSectors 0 -ExpectedSha256 $gptPlan.PrimaryTargetSha256
            Write-Ok "  LUN4 主 GPT (LBA 0) 写盘及回读校验通过！"
        } catch {
            Write-Err "LUN4 GPT 写盘或校验失败: $($_.Exception.Message)"
            Write-Warn "正在执行紧急自动回滚（独立尝试恢复原厂备表 -> 主表 -> 原厂 boot_$liveSlot）..."
            $bakOk = $false; $mainOk = $false; $bootOk = $false
            try {
                Write-BlockFileVerified -DevSerial $devSerial -UseSu $useSu -LocalFile $liveGptFiles.BakPath -BlockPath $disk.DiskPath -Bs $disk.SectorSize -SeekSectors $gptPlan.BackupPartEntryLba -ExpectedSha256 $bakOrigSha
                $bakOk = $true
            } catch { Write-Err "  备 GPT 回滚失败: $($_.Exception.Message)" }
            try {
                Write-BlockFileVerified -DevSerial $devSerial -UseSu $useSu -LocalFile $liveGptFiles.MainPath -BlockPath $disk.DiskPath -Bs $disk.SectorSize -SeekSectors 0 -ExpectedSha256 $mainOrigSha
                $mainOk = $true
            } catch { Write-Err "  主 GPT 回滚失败: $($_.Exception.Message)" }
            try {
                Write-BlockFileVerified -DevSerial $devSerial -UseSu $useSu -LocalFile $bootBak.File -BlockPath $bootPart.BlockPath -Bs 4096 -SeekSectors 0 -ExpectedSha256 $bootBak.Sha256
                $bootOk = $true
            } catch { Write-Err "  原厂 boot_$liveSlot 回滚失败: $($_.Exception.Message)" }

            if ($bakOk -and $mainOk -and $bootOk) {
                $script:DeviceModified = $false
                Write-FlashState -BackupDir $backupDir -State "rolled_back" -DevSerial $devSerial -DeviceSpec $TargetDevice.Spec -Slot $liveSlot -Mode "adb"
                Write-Ok "紧急自动回滚 100% 成功！手机已恢复到刷前原始状态。"
            } else {
                Write-Warn "ADB 紧急回滚未全部完成 (bak=$bakOk main=$mainOk boot=$bootOk)，自动检测 Fastboot 二级分区表修复..."
                $fbFixed = Invoke-AutoRepairViaFastboot -BackupDir $backupDir -DevSerial $devSerial -Slot $liveSlot -WaitSec 15 -RebootAfter
                if (-not $fbFixed) {
                    Write-Err "请保持数据线连接并立即参考 $guidePath 救援（进入 Fastboot 后重新运行本脚本将自动修复分区表）！"
                }
            }
            throw "LUN4 GPT 写入异常已中止。"
        }
    } else {
        Write-Info "步骤 [6/8] LUN4 GPT 已是零空洞更名布局，跳过写入。"
    }
    Write-FlashState -BackupDir $backupDir -State "completed" -DevSerial $devSerial -DeviceSpec $TargetDevice.Spec -Slot $liveSlot -Mode "adb"

    # 7. 自动将 PABL-FB Primary Boot OS 切换为 Android (Trailing Boot)（misc+0x1000 4 KiB RMW + 回读校验）
    Write-Info "步骤 [7/8] 正在自动将 PABL Settings -> Primary Boot OS 切换为 Android (Trailing Boot)..."
    $miscAutoRes = Invoke-SetMiscPrimaryBootAndroid -DevSerial $devSerial -UseSu $useSu -BackupDir $backupDir

    # 8. 推送官方 pabl_ota_bridge.zip 到手机下载目录
    Write-Info "步骤 [8/8] 推送配套 OTA Bridge 模块到手机..."
    if ($otaZipLocal -and (Test-Path -LiteralPath $otaZipLocal)) {
        try {
            Invoke-Adb -DevSerial $devSerial -ArgsList @("push", $otaZipLocal, "/sdcard/Download/pabl_ota_bridge.zip") | Out-Null
            Write-Ok "已推送至手机: /sdcard/Download/pabl_ota_bridge.zip"
        } catch {
            Write-Warn "推送 pabl_ota_bridge.zip 失败（可开机后手动拷贝）: $($_.Exception.Message)"
        }
    }

    Write-Host ""
    Write-Host "================================================================================" -ForegroundColor Green
    Write-Host "伪回锁刷入全部完成，且所有分区均已通过全量回读 SHA-256 校验！" -ForegroundColor Green
    Write-Host "================================================================================" -ForegroundColor Green
    Write-Host "【接下来只需 3 步即可进入伪回锁 Android 系统】" -ForegroundColor Cyan
    if ($miscAutoRes.Ok) {
        if ($miscAutoRes.LicenseAccepted) {
            Write-Host "  1. 脚本已自动将『默认启动系统 (Primary Boot OS)』切换为『Android (Trailing Boot)』，且本机已同意过协议。"
            Write-Host "  2. 重启后无需任何手动操作，手机将直接自动引导进入伪回锁 Android 系统！"
        } else {
            Write-Host "  1. 重启后手机将首次进入 PABL-FB 界面，并弹出原作者的非商业许可协议（等待 10 秒倒计时后按电源键同意）。"
            Write-Host "  2. 脚本已自动为你打包【无损尾随原厂内核】，并已预写『默认启动系统 (Primary Boot OS)』=『Android (Trailing Boot)』。"
            Write-Host "     部分机型（如首次进 PABL-FB 时 misc+0x1000 缺失/被重置）同意协议后会停在 PABL-FB 菜单："
            Write-Host "     若下方选择 y 自动重启，脚本会自动等待你同意协议并通过 fastboot oem set-primary-boot android 补设后自动开机！"
        }
    } else {
        Write-Host "  1. 重启后手机将首次进入 PABL-FB 界面，并弹出原作者的非商业许可协议（等待 10 秒倒计时后按电源键同意）。"
        Write-Host "  2. 本脚本已为你打包好【无损尾随原厂内核】，无需再手动刷 kernel_boot！"
        Write-Host "     （本次未能自动写入 misc+0x1000）请在 PABL-FB 主界面进入『PABL 设置 (PABL Settings)』->"
        Write-Host "     将『默认启动系统 (Primary Boot OS)』切换为『Android (Trailing Boot)』，再返回选中『START』即可正常开机！"
    }
    Write-Host "  3. 进入 Android 系统后，在 KernelSU / SukiSU / APatch 中刷入已自动推送到手机"
    Write-Host "     /sdcard/Download/pabl_ota_bridge.zip 的官方 OTA Bridge 模块，以支持后续增量/全量 OTA！"
    Write-Host ""
    Write-Host "  [重要] 完整原厂备份与救砖指南已保存至:" -ForegroundColor Yellow
    Write-Host "    $backupDir" -ForegroundColor White
    Write-Host "    （如果重启遇到黄色报错/反复重启，请直接打开该目录下的《失败救援指南.txt》）" -ForegroundColor Gray
    Write-Host "================================================================================" -ForegroundColor Green
    Write-Host ""

    $script:DeviceModified = $false
    $rb = Read-Host "是否现在自动重启手机进入 PABL-FB 并自动补设默认启动系统？(输入 y 立即重启，其他按键稍后手动重启)"
    if ($rb.Trim().ToLowerInvariant() -eq "y") {
        Write-Info "正在重启设备..."
        Invoke-Adb -DevSerial $devSerial -ArgsList @("reboot") -NoCheck | Out-Null
        Write-Ok "已发送重启指令！"
        $null = Complete-PostRebootPrimaryBootAndroid -DevSerial $devSerial -DeviceSpec $TargetDevice.Spec -TimeoutSec 180
    }
}

# ==============================================================================
# 9. 模式 B：Fastboot 模式辅助刷入（支持原厂 Fastboot 与已运行的 PABL-FB Fastboot）
# ==============================================================================
function Invoke-FastbootAutoRelock {
    param($Identity, $TargetDevice, $Manifest)
    $devSerial = $Identity.Serial
    $script:CurrentSerial = $devSerial
    $script:CurrentDeviceSpec = $TargetDevice.Spec

    if ($Identity.Props["is-userspace"].Equals("yes", [StringComparison]::OrdinalIgnoreCase)) {
        Write-Warn "检测到设备正处于 userspace fastbootd 模式，无法安全刷写底层 GPT4/boot！"
        $ans = Read-Host "是否自动执行 fastboot reboot bootloader 重启至底层 Fastboot？(y/n)"
        if ($ans.Trim().ToLowerInvariant() -eq "y") {
            Invoke-Fastboot -DevSerial $devSerial -ArgsList @("reboot", "bootloader") | Out-Null
            Write-Info "已重启至 Bootloader，请等待几秒后重新运行本脚本。"
        }
        return
    }

    $isAlreadyPabl = -not [string]::IsNullOrWhiteSpace($Identity.Props["pabl-fb-device"])
    $slot = ($Identity.Props["current-slot"] -replace "^_", "").ToLowerInvariant()
    if ($slot -ne "a" -and $slot -ne "b") { $slot = "a" }

    # 获取并严格校验 PABL-FB 固件（支持在线官方 Release 与 -LocalPablImg 本地自建镜像）
    $useLocalImg = -not [string]::IsNullOrWhiteSpace($TargetDevice.LocalImgPath)
    if ($useLocalImg) {
        $pablImgLocal = $TargetDevice.LocalImgPath
        if (-not (Test-Path -LiteralPath $pablImgLocal)) { throw "本地 PABL-FB 镜像不存在: $pablImgLocal" }
        $imgCheck = [PablAutoRelock.TrailingBootEngine]::ValidateFrontPablFile($pablImgLocal, $TargetDevice.Spec, "")
        if (-not $imgCheck.Ok) { throw "本地自建 PABL-FB 镜像安全校验失败: $($imgCheck.Error)" }
        Write-Ok "本地自建 PABL-FB 镜像校验通过！(BootImg v$($imgCheck.HeaderVersion) ARMd/_FVH [OK] | pabl_fb.device=$($imgCheck.DeviceSpec) [OK])"
    } else {
        $imgFileName = if (-not [string]::IsNullOrWhiteSpace($TargetDevice.ImgFileName)) { $TargetDevice.ImgFileName } else { Split-Path -Leaf $TargetDevice.ImgUrl }
        $pablImgLocal = Join-Path $DownloadDir $imgFileName
        $activeSha = $TargetDevice.Sha256
        $dlOk = Download-TargetPablImage -TargetDevice $TargetDevice -OutFile $pablImgLocal
        if ((-not $dlOk) -and (-not [string]::IsNullOrWhiteSpace($TargetDevice.FallbackImgUrl))) {
            Write-Warn "上游 Nightly 固件下载失败，自动回退至官方稳定版 ($($TargetDevice.FallbackVersion))..."
            $fbName = if (-not [string]::IsNullOrWhiteSpace($TargetDevice.FallbackImgFileName)) { $TargetDevice.FallbackImgFileName } else { Split-Path -Leaf $TargetDevice.FallbackImgUrl }
            $fbLocal = Join-Path $DownloadDir $fbName
            if (Download-WithFallback -Url $TargetDevice.FallbackImgUrl -OutFile $fbLocal -ExpectedSha256 $TargetDevice.FallbackSha256 -TimeoutSec 20) {
                $pablImgLocal = $fbLocal
                $activeSha = $TargetDevice.FallbackSha256
                $dlOk = $true
            }
        }
        if (-not $dlOk) {
            throw "无法下载 PABL-FB 固件镜像，请检查网络或配置镜像前缀。"
        }
        $imgCheck = [PablAutoRelock.TrailingBootEngine]::ValidateFrontPablFile($pablImgLocal, $TargetDevice.Spec, $activeSha)
        if (-not $imgCheck.Ok) { throw $imgCheck.Error }
        Write-Ok "PABL-FB 固件三重校验通过！"
    }

    if ($isAlreadyPabl) {
        Write-Ok "检测到设备已处于 PABL-FB Fastboot 模式！"
        Write-Host "  [1] 无损更新前段 PABL-FB 固件（保留尾随内核）"
        Write-Host "  [2] 刷入尾随内核 kernel_boot 并设置默认启动 Android"
        Write-Host "  [3] 将默认启动系统设为 Android (oem set-primary-boot android)"
        Write-Host "  [4] 一键还原原厂（撤回伪回锁）"
        $ch = Read-Host "请选择操作"
        switch ($ch.Trim()) {
            "1" {
                Invoke-Fastboot -DevSerial $devSerial -ArgsList @("flash", "pabl_fb", $pablImgLocal) | Out-Null
                Write-Ok "前段 PABL-FB 更新成功！"
            }
            "2" {
                $kpath = (Read-Host "请拖入本机原厂 boot.img 路径").Trim('"', "'", ' ')
                if (-not (Test-Path -LiteralPath $kpath)) { throw "文件不存在: $kpath" }
                Invoke-Fastboot -DevSerial $devSerial -ArgsList @("flash", "kernel_boot", $kpath) | Out-Null
                Invoke-Fastboot -DevSerial $devSerial -ArgsList @("oem", "set-primary-boot", "android") | Out-Null
                Write-Ok "尾随内核刷入成功且已设置默认启动 Android！"
            }
            "3" {
                Invoke-Fastboot -DevSerial $devSerial -ArgsList @("oem", "set-primary-boot", "android") | Out-Null
                Write-Ok "已将默认启动系统切换为 Android！"
            }
            "4" {
                Invoke-RestoreStockMenu -Mode "fastboot" -DevSerial $devSerial
            }
            default { Write-Warn "已取消。" }
        }
        return
    }

    # 原厂 Fastboot 模式
    if ($Identity.Props["unlocked"] -eq "no") {
        throw "设备处于原厂 Fastboot 且 Bootloader 未解锁！原厂 Fastboot 无法直接刷写未签名固件，请先开机使用 Root 权限或通过合法 EDL 方式刷入。"
    }

    Write-Host ""
    Write-Info "检测到设备处于【原厂已解锁 Fastboot 模式】（活动槽位: _$slot）"
    Write-Host "  [1] 推荐：先用 fastboot boot 内存无损试启动 PABL-FB（不改写任何物理分区，最安全！）" -ForegroundColor Green
    Write-Host "  [2] 正式 Fastboot 刷入（需提供本机对应版本的原厂 gpt_main4.bin 与原厂 boot.img）" -ForegroundColor Cyan
    Write-Host "  [3] 一键还原原厂（刷回原厂 partition:4 与 boot）" -ForegroundColor Yellow
    $ch = Read-Host "请选择操作 [推荐 1]"
    if ($ch.Trim() -eq "3") {
        Invoke-RestoreStockMenu -Mode "fastboot" -DevSerial $devSerial
        return
    }
    if ($ch.Trim() -eq "" -or $ch.Trim() -eq "1") {
        Write-Info "正在从内存无损引导 PABL-FB（不会改写手机闪存）..."
        Invoke-Fastboot -DevSerial $devSerial -ArgsList @("boot", $pablImgLocal) | Out-Null
        Write-Ok "已发送内存引导指令！观察手机屏幕能否正常亮起 PABL-FB 菜单。"
        return
    }

    $gptIn = (Read-Host "请拖入本机当前版本的原厂 gpt_main4.bin 路径").Trim('"', "'", ' ')
    if (-not (Test-Path -LiteralPath $gptIn)) { throw "未找到原厂 gpt_main4.bin: $gptIn" }
    $bootIn = (Read-Host "请拖入本机当前版本的原厂 boot.img 路径").Trim('"', "'", ' ')
    if (-not (Test-Path -LiteralPath $bootIn)) { throw "未找到原厂 boot.img: $bootIn" }

    $ts = Get-Date -Format "yyyyMMdd_HHmmss"
    $shortDev = ($TargetDevice.Spec -split "/")[-1]
    $outDir = Join-Path $BackupsRoot "fastboot_${shortDev}_${devSerial}_${ts}"
    $gptStagedDir = Join-Path $outDir "gpt_staged"
    $partBakDir = Join-Path $outDir "partitions_live"
    New-Item -ItemType Directory -Force -Path $gptStagedDir, $partBakDir | Out-Null
    $script:CurrentBackupDir = $outDir
    $script:LogFile = Join-Path $outDir "run.log"

    Copy-Item -LiteralPath $bootIn -Destination (Join-Path $partBakDir "boot_$slot.img") -Force
    $plan = [PablAutoRelock.GptEngine]::PatchMainGptForFastboot($gptIn, $gptStagedDir, "noavb-rename", $slot)
    if (-not $plan.Ok) { throw $plan.Error }

    $manifestObj = @{
        created_at   = (Get-Date).ToString("o")
        device_spec  = $TargetDevice.Spec
        device_name  = $TargetDevice.Display
        serial       = $devSerial
        active_slot  = $slot
        source       = "fastboot_mode"
    }
    [System.IO.File]::WriteAllText((Join-Path $outDir "backup_manifest.json"), ($manifestObj | ConvertTo-Json -Depth 4), [System.Text.UTF8Encoding]::new($false))
    $guidePath = Write-RescueGuideFile -BackupDir $outDir -Slot $slot -DeviceDisplay $TargetDevice.Display

    Write-Ok "已生成并校验 45056B 零空洞双端分区表（含完整 A/B 启动属性）: $($plan.FastbootBothTargetPath)"
    Write-Info "已同步生成原厂恢复表与救援指南: $guidePath"
    Write-Info "1/4 刷入 PABL-FB 到 boot_$slot..."
    Write-FlashState -BackupDir $outDir -State "in_progress" -DevSerial $devSerial -DeviceSpec $TargetDevice.Spec -Slot $slot -Mode "fastboot"
    $script:DeviceModified = $true
    try {
        Invoke-Fastboot -DevSerial $devSerial -ArgsList @("flash", "boot_$slot", $pablImgLocal) | Out-Null
        Write-Info "2/4 刷入零空洞更名 GPT4 到 partition:4..."
        Invoke-Fastboot -DevSerial $devSerial -ArgsList @("flash", "partition:4", $plan.FastbootBothTargetPath) | Out-Null
        Write-Info "3/4 激活槽位 _$slot (fastboot set_active $slot)..."
        Invoke-Fastboot -DevSerial $devSerial -ArgsList @("set_active", $slot) -NoCheck | Out-Null
        Write-Info "4/4 重启进入 PABL-FB..."
        Invoke-Fastboot -DevSerial $devSerial -ArgsList @("reboot") | Out-Null
    } catch {
        Write-Err "Fastboot 刷入过程中断: $($_.Exception.Message)"
        Write-Warn "正在自动修复原厂 LUN4 分区表 (partition:4) 并恢复原厂 boot_$slot..."
        $autoOk = Invoke-AutoRepairViaFastboot -BackupDir $outDir -DevSerial $devSerial -Slot $slot -WaitSec 10
        if (-not $autoOk) {
            Write-Err "未能立即自动完成修复，请进入 Fastboot 后重新运行本脚本（将自动触发分区表修复），或查看 $guidePath！"
        }
        throw "Fastboot 刷入异常已中止。"
    }

    Write-Host ""
    Write-Ok "请观察手机屏幕：等待 10 秒并同意 PABL-FB 非商业条款进入 PABL-FB 主界面后，再按回车！"
    Write-Warn "（如果手机重启后又回到原厂 Fastboot 界面，直接按回车，脚本会自动检测并给出修复/一键还原选项！）"

    while ($true) {
        [void](Read-Host "手机已进入 PABL-FB 主界面后按回车继续")
        $pablDevCheck = Get-FastbootVar -DevSerial $devSerial -VarName "pabl-fb-device"
        if (-not [string]::IsNullOrWhiteSpace($pablDevCheck)) {
            Write-Ok "已确认设备成功进入 PABL-FB Fastboot 模式！(pabl-fb-device=$pablDevCheck)"
            break
        }

        Write-Host ""
        Write-Err "检测到当前连接的仍是【原厂 Fastboot】，尚未进入 PABL-FB！（已拦截误刷 kernel_boot）"
        Write-Warn "常见原因："
        Write-Warn "  1. 手机当前仍停留在原厂 Fastboot 或尚未同意 PABL-FB 首次协议条款；"
        Write-Warn "  2. 当前系统版本的 ABL / XBL 较新，不支持 NO_AVB 启动（例如 HyperOS 2026年2月后固件，或 K90 Ultra 未使用 3.0.302.0 ABL/XBL），导致原厂 ABL 拒绝无校验启动而直接回退原厂 Fastboot。"
        Write-Host ""
        Write-Host "  [1] 重新检测（如刚刚才进 PABL-FB 主界面）" -ForegroundColor Cyan
        Write-Host "  [2] 再执行一次 fastboot set_active $slot + reboot 尝试启动 PABL-FB" -ForegroundColor Yellow
        Write-Host "  [3] 立即一键无损还原原厂（刷回原厂 partition:4 + 原厂 boot_$slot 正常开机）" -ForegroundColor Green
        Write-Host "  [0] 退出脚本" -ForegroundColor Gray
        $fixPick = (Read-Host "请选择 [1/2/3/0]").Trim()
        if ($fixPick -eq "1") {
            continue
        } elseif ($fixPick -eq "2") {
            Invoke-Fastboot -DevSerial $devSerial -ArgsList @("set_active", $slot) -NoCheck | Out-Null
            Invoke-Fastboot -DevSerial $devSerial -ArgsList @("reboot") | Out-Null
            Write-Info "已重新激活槽位 _$slot 并重启，请观察手机是否进入 PABL-FB..."
            continue
        } elseif ($fixPick -eq "3") {
            if ($plan.FastbootBothStockPath -and (Test-Path -LiteralPath $plan.FastbootBothStockPath)) {
                Write-Info "1/3 刷回原厂 LUN4 GPT (partition:4)..."
                Invoke-Fastboot -DevSerial $devSerial -ArgsList @("flash", "partition:4", $plan.FastbootBothStockPath) | Out-Null
                Invoke-Fastboot -DevSerial $devSerial -ArgsList @("set_active", $slot) -NoCheck | Out-Null
                Write-Info "2/3 刷回原厂 boot_$slot..."
                Invoke-Fastboot -DevSerial $devSerial -ArgsList @("flash", "boot_$slot", $bootIn) | Out-Null
                Write-Info "3/3 重启回原厂系统..."
                Invoke-Fastboot -DevSerial $devSerial -ArgsList @("reboot") | Out-Null
                $script:DeviceModified = $false
                Write-FlashState -BackupDir $outDir -State "rolled_back" -DevSerial $devSerial -DeviceSpec $TargetDevice.Spec -Slot $slot -Mode "fastboot"
                Write-Ok "已无损还原原厂并重启！您的系统与数据完全保留。"
                return
            } else {
                throw "未找到原厂恢复表，请参考 $guidePath 手动恢复。"
            }
        } else {
            throw "设备尚未进入 PABL-FB，已安全中止（原厂恢复文件位于 $outDir）。"
        }
    }

    Write-Info "正在向 PABL-FB 刷入尾随内核 kernel_boot..."
    Invoke-Fastboot -DevSerial $devSerial -ArgsList @("flash", "kernel_boot", $bootIn) | Out-Null
    Write-Info "正在将默认启动系统设为 Android..."
    Invoke-Fastboot -DevSerial $devSerial -ArgsList @("oem", "set-primary-boot", "android") | Out-Null
    Write-FlashState -BackupDir $outDir -State "completed" -DevSerial $devSerial -DeviceSpec $TargetDevice.Spec -Slot $slot -Mode "fastboot"
    Write-Ok "尾随内核刷入完成且已设默认启动 Android！现在可以执行 fastboot continue 开机进入伪回锁系统。"
}

# ==============================================================================
# 10. 一键无损还原原厂（严格顺序：先恢复原厂 LUN4 GPT，再恢复原厂 boot！）
# ==============================================================================
function Invoke-RestoreStockMenu {
    param([string]$Mode, [string]$DevSerial)
    Write-Host ""
    Write-Host "==================== 【一键无损还原原厂 / 撤回伪回锁】 ====================" -ForegroundColor Yellow
    Write-Host "安全铁律：严格按照『先恢复原厂 LUN4 GPT (vbmeta_a)，再恢复原厂 boot』顺序执行！" -ForegroundColor Cyan

    $bakFolders = Get-ChildItem -LiteralPath $BackupsRoot -Directory -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
    $chosenDir = $null
    if ($bakFolders -and $bakFolders.Count -gt 0) {
        Write-Host "检测到以下本机备份目录："
        for ($i = 0; $i -lt $bakFolders.Count; $i++) {
            Write-Host ("  [{0}] {1}" -f ($i + 1), $bakFolders[$i].Name)
        }
        Write-Host "  [M] 手动拖入备份目录路径"
        $sel = Read-Host "请选择要还原的备份序号"
        if ($sel.Trim().ToUpperInvariant() -eq "M") {
            $chosenDir = (Read-Host "请拖入备份目录路径").Trim('"', "'", ' ')
        } else {
            $idx = 0
            if ([int]::TryParse($sel, [ref]$idx) -and $idx -ge 1 -and $idx -le $bakFolders.Count) {
                $chosenDir = $bakFolders[$idx - 1].FullName
            }
        }
    } else {
        $chosenDir = (Read-Host "未自动找到备份目录，请拖入原厂备份目录路径").Trim('"', "'", ' ')
    }

    if (-not $chosenDir -or -not (Test-Path -LiteralPath $chosenDir)) {
        throw "备份目录不存在，已取消还原。"
    }
    $mPath = Join-Path $chosenDir "backup_manifest.json"
    if (-not (Test-Path -LiteralPath $mPath)) {
        throw "该目录缺少 backup_manifest.json，请确认是本脚本创建的备份目录。"
    }
    $bm = (Get-Content -LiteralPath $mPath -Raw -Encoding UTF8) | ConvertFrom-Json
    $slot = $bm.active_slot
    $slotUpper = $slot.ToUpperInvariant()
    $stockBoot = Join-Path $chosenDir "partitions_live\boot_$slot.img"
    $stockMainGpt = Join-Path $chosenDir "gpt_live\gpt_main4.bin"
    $stockBakGpt  = Join-Path $chosenDir "gpt_live\gpt_backup4.bin"
    $stockFbBoth  = Join-Path $chosenDir "gpt_staged\Stock_GPT_both4_$slotUpper.bin"

    if (-not (Test-Path -LiteralPath $stockBoot)) { throw "备份目录缺少原厂 boot_$slot.img！" }

    Write-Warn "即将还原设备 $($bm.device_name) (槽位 _$slot) 到备份时的原厂状态！"
    $ok = Read-Host "确认还原请输入 YES"
    if ($ok.Trim() -ne "YES") { Write-Warn "已取消还原。"; return }

    if ($Mode -eq "adb") {
        $useSu = Detect-AdbRootMode -DevSerial $DevSerial
        $disk = Discover-Lun4Disk -DevSerial $DevSerial -UseSu $useSu
        $bootPart = Resolve-PartitionBlock -DevSerial $DevSerial -UseSu $useSu -PartName "boot_$slot"
        $liveTmp = Join-Path $chosenDir "restore_check_tmp"
        $liveGpt = Extract-LiveLun4Gpt -DevSerial $DevSerial -UseSu $useSu -DiskInfo $disk -OutDir $liveTmp
        $restPlan = [PablAutoRelock.GptEngine]::ProcessLiveGpt($liveGpt.MainPath, $liveGpt.BakPath, $liveTmp, "restore")
        if (-not $restPlan.Ok) { throw $restPlan.Error }

        $script:DeviceModified = $true
        if ($restPlan.Changed) {
            Write-Info "1/2 恢复原厂 LUN4 GPT（备表 -> 主表）..."
            Write-BlockFileVerified -DevSerial $DevSerial -UseSu $useSu -LocalFile $restPlan.BackupTargetPath -BlockPath $disk.DiskPath -Bs $disk.SectorSize -SeekSectors $restPlan.BackupPartEntryLba -ExpectedSha256 $restPlan.BackupTargetSha256
            Write-BlockFileVerified -DevSerial $DevSerial -UseSu $useSu -LocalFile $restPlan.PrimaryTargetPath -BlockPath $disk.DiskPath -Bs $disk.SectorSize -SeekSectors 0 -ExpectedSha256 $restPlan.PrimaryTargetSha256
            Write-Ok "原厂 LUN4 GPT 已恢复并校验通过！"
        } else {
            Write-Info "1/2 当前 LUN4 GPT 已是原厂布局，跳过。"
        }

        Write-Info "2/2 恢复原厂 boot_$slot.img..."
        $bootSha = [PablAutoRelock.CryptoHelper]::Sha256File($stockBoot)
        Write-BlockFileVerified -DevSerial $DevSerial -UseSu $useSu -LocalFile $stockBoot -BlockPath $bootPart.BlockPath -Bs 4096 -SeekSectors 0 -ExpectedSha256 $bootSha
        Write-Ok "原厂 boot_$slot 已恢复并校验通过！重启手机即恢复纯原厂引导。"
    } else {
        if (-not (Test-Path -LiteralPath $stockFbBoth)) {
            throw "缺少 Fastboot 恢复双端表 Stock_GPT_both4_$slotUpper.bin。"
        }
        $isPabl = -not [string]::IsNullOrWhiteSpace((Get-FastbootVar -DevSerial $DevSerial -VarName "pabl-fb-device"))
        $script:DeviceModified = $true
        Write-Info "1/2 先刷回原厂 LUN4 GPT (partition:4)..."
        Invoke-Fastboot -DevSerial $DevSerial -ArgsList @("flash", "partition:4", $stockFbBoth) | Out-Null
        $bootTarget = if ($isPabl) { "raw_boot_$slot" } else { "boot_$slot" }
        Write-Info "2/2 再刷回原厂 $bootTarget..."
        Invoke-Fastboot -DevSerial $DevSerial -ArgsList @("flash", $bootTarget, $stockBoot) | Out-Null
        Write-Ok "原厂分区表与原厂 boot 已全部刷回！现在可以执行 fastboot reboot 重启。"
    }
}

# ==============================================================================
# 11. 可选辅助：安全刷入指定 ABL / XBL（如 Redmi K90 Ultra 的 3.0.302.0）
# ==============================================================================
function Invoke-FlashCustomAblXbl {
    param([string]$DevSerial)
    Write-Host ""
    Write-Host "================ 【可选：安全刷入兼容 NO_AVB 的 ABL / XBL】 ================" -ForegroundColor Cyan
    Write-Warn "仅适用于系统过新不支持 NO_AVB（或 Redmi K90 Ultra 需刷 3.0.302.0 ABL/XBL）的设备！"
    $useSu = Detect-AdbRootMode -DevSerial $DevSerial
    $disk = Discover-Lun4Disk -DevSerial $DevSerial -UseSu $useSu
    $ts = Get-Date -Format "yyyyMMdd_HHmmss"
    $bakDir = Join-Path $BackupsRoot "abl_xbl_bak_${DevSerial}_${ts}"
    New-Item -ItemType Directory -Force -Path $bakDir | Out-Null
    $liveGpt = Extract-LiveLun4Gpt -DevSerial $DevSerial -UseSu $useSu -DiskInfo $disk -OutDir $bakDir
    $g = [PablAutoRelock.GptEngine]::Parse([System.IO.File]::ReadAllBytes($liveGpt.MainPath))
    $slot = ""; $src = ""
    [PablAutoRelock.GptEngine]::DetectActiveSlot($g, [ref]$slot, [ref]$src)
    if ($slot -ne "a" -and $slot -ne "b") { throw "无法识别当前活动槽位。" }

    $ablPath = (Read-Host "请拖入兼容的 abl.elf/abl.img（留空跳过）").Trim('"', "'", ' ')
    $xblPath = (Read-Host "请拖入兼容的 xbl.elf/xbl_s.melf（留空跳过）").Trim('"', "'", ' ')
    $items = @()
    if ($ablPath) { $items += @{ Role = "abl"; Path = $ablPath } }
    if ($xblPath) { $items += @{ Role = "xbl"; Path = $xblPath } }
    if ($items.Count -eq 0) { Write-Warn "未选择任何文件，已返回。"; return }

    foreach ($it in $items) {
        if (-not (Test-Path -LiteralPath $it.Path)) { throw "文件不存在: $($it.Path)" }
        $rawBytes = [System.IO.File]::ReadAllBytes($it.Path)
        if ($rawBytes.Length -lt 4 -or -not ($rawBytes[0] -eq 0x7F -and $rawBytes[1] -eq 0x45 -and $rawBytes[2] -eq 0x4C -and $rawBytes[3] -eq 0x46)) {
            throw "$($it.Path) 缺少 ELF 魔数 (\x7fELF)，拒绝刷入以防变砖！"
        }
        $pi = Resolve-PartitionBlock -DevSerial $DevSerial -UseSu $useSu -PartName "$($it.Role)_$slot"
        if (-not $pi) { throw "无法定位分区 $($it.Role)_$slot。" }
        $len = (Get-Item -LiteralPath $it.Path).Length
        if ($len -gt $pi.Bytes) { throw "镜像大小 ($len) 超过分区容量 ($($pi.Bytes))！" }

        $bak = Backup-FullPartition -DevSerial $DevSerial -UseSu $useSu -PartInfo $pi -BackupDir $bakDir
        Write-Ok "已备份原厂 $($pi.PartName) -> $($bak.File)"
        $sha = [PablAutoRelock.CryptoHelper]::Sha256File($it.Path)
        $script:DeviceModified = $true
        Write-BlockFileVerified -DevSerial $DevSerial -UseSu $useSu -LocalFile $it.Path -BlockPath $pi.BlockPath -Bs 4096 -SeekSectors 0 -ExpectedSha256 $sha
        Write-Ok "$($pi.PartName) 刷入并回读校验 100% 通过！"
    }
}

function Find-PresetOldAblXblFiles {
    param([string]$DeviceSpec)
    $codename = (($DeviceSpec -split "-")[-1]).ToLowerInvariant()
    $devDir = Join-Path $OldAblXblDir $codename
    $ablPath = ""
    $xblPath = ""
    if (Test-Path -LiteralPath $devDir) {
        $exactAbl = Join-Path $devDir "abl_old_${codename}.img"
        if (Test-Path -LiteralPath $exactAbl) {
            $ablPath = $exactAbl
        } else {
            $candAbl = Get-ChildItem -LiteralPath $devDir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match "^abl.*\.(img|elf)$" } | Sort-Object Name | Select-Object -First 1
            if ($candAbl) { $ablPath = $candAbl.FullName }
        }

        $exactXbl = Join-Path $devDir "xbl_old_${codename}.img"
        if (Test-Path -LiteralPath $exactXbl) {
            $xblPath = $exactXbl
        } else {
            $candXbl = Get-ChildItem -LiteralPath $devDir -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match "^xbl.*\.(img|elf|melf)$" } | Sort-Object Name | Select-Object -First 1
            if ($candXbl) { $xblPath = $candXbl.FullName }
        }
    }
    $catalogEntry = if ($XiaomiOldAblXblCatalog.ContainsKey($codename)) { $XiaomiOldAblXblCatalog[$codename] } else { $null }
    return [PSCustomObject]@{
        Codename     = $codename
        Dir          = $devDir
        AblPath      = $ablPath
        XblPath      = $xblPath
        HasLocalAny  = ((-not [string]::IsNullOrEmpty($ablPath)) -or (-not [string]::IsNullOrEmpty($xblPath)))
        Catalog      = $catalogEntry
        HasAny       = ((-not [string]::IsNullOrEmpty($ablPath)) -or (-not [string]::IsNullOrEmpty($xblPath)) -or ($null -ne $catalogEntry))
    }
}

function Extract-XiaomiOldAblXblPart {
    param(
        [string]$Codename,
        [string]$PartName,
        $CatalogEntry,
        $PartSpec,
        [string]$OutFile
    )
    $outDir = Split-Path -Parent $OutFile
    if (-not (Test-Path -LiteralPath $outDir)) {
        New-Item -ItemType Directory -Force -Path $outDir | Out-Null
    }
    if (Test-Path -LiteralPath $OutFile) {
        $existSha = [PablAutoRelock.CryptoHelper]::Sha256File($OutFile)
        if ($existSha.Equals($PartSpec.Sha256, [StringComparison]::OrdinalIgnoreCase)) {
            Assert-ElfMagicFile -FilePath $OutFile
            Write-Ok "本地缓存 $(Split-Path -Leaf $OutFile) SHA-256 校验通过，直接复用。"
            return $true
        }
        Remove-Item -LiteralPath $OutFile -Force -ErrorAction SilentlyContinue
    }

    $rangeStart = [long]$PartSpec.Offset
    $rangeEnd   = $rangeStart + [long]$PartSpec.Length - 1
    $xzTmp      = "$OutFile.range.xz"
    $decTmp     = "$OutFile.decoding"
    Write-Info ("正在从小米官方 CDN 流式提取 {0} ({1}，仅拉取 {2:F1} KiB)..." -f (Split-Path -Leaf $OutFile), $CatalogEntry.Version, ($PartSpec.Length / 1KB))

    try {
        for ($hi = 0; $hi -lt $XiaomiCdnHosts.Length; $hi++) {
            $url = "$($XiaomiCdnHosts[$hi])/$($CatalogEntry.RelPath)"
            $minKbps = if ($hi -lt ($XiaomiCdnHosts.Length - 1)) { 16 } else { 0 }
            Remove-Item -LiteralPath $xzTmp, $decTmp -Force -ErrorAction SilentlyContinue
            Write-Info "尝试小米官方节点: $($XiaomiCdnHosts[$hi]) ($PartName)"
            $dlErr = ""
            $code = [PablAutoRelock.CryptoHelper]::DownloadFileWithProgress($url, $xzTmp, 10000, 20000, $rangeStart, $rangeEnd, $minKbps, [ref]$dlErr)
            if ($code -eq 206 -and (Test-Path -LiteralPath $xzTmp) -and (Get-Item -LiteralPath $xzTmp).Length -eq $PartSpec.Length) {
                $xzErr = ""
                if ([PablAutoRelock.XzLzma2Decoder]::DecompressXzFileToFile($xzTmp, $decTmp, [ref]$xzErr)) {
                    $gotLen = (Get-Item -LiteralPath $decTmp).Length
                    $gotSha = [PablAutoRelock.CryptoHelper]::Sha256File($decTmp)
                    if ($gotLen -eq $PartSpec.Size -and $gotSha.Equals($PartSpec.Sha256, [StringComparison]::OrdinalIgnoreCase)) {
                        Assert-ElfMagicFile -FilePath $decTmp
                        Move-Item -LiteralPath $decTmp -Destination $OutFile -Force
                        Write-Ok ("流式提取并校验通过: {0} ({1} B, SHA-256={2}...)" -f (Split-Path -Leaf $OutFile), $gotLen, $gotSha.Substring(0, 16))
                        return $true
                    }
                    Write-Warn "解压结果校验不匹配 (len=$gotLen/$($PartSpec.Size), sha=$($gotSha.Substring(0,16))...)，切换下一节点..."
                } else {
                    Write-Warn "XZ/LZMA2 解压失败 ($xzErr)，切换下一节点..."
                }
            } else {
                Write-Warn "小米 CDN 节点失败 (code=$code, $dlErr)，切换下一节点..."
            }
        }
    } finally {
        Remove-Item -LiteralPath $xzTmp, $decTmp -Force -ErrorAction SilentlyContinue
    }
    return $false
}

function Ensure-OldAblXblImages {
    param($Preset)
    $ablPath = $Preset.AblPath
    $xblPath = $Preset.XblPath
    $cacheDir = Join-Path (Join-Path $DownloadDir "old_abl_xbl") $Preset.Codename

    if ([string]::IsNullOrEmpty($ablPath) -and ($null -ne $Preset.Catalog)) {
        $targetAbl = Join-Path $cacheDir "abl_old_$($Preset.Codename).img"
        if (-not (Extract-XiaomiOldAblXblPart -Codename $Preset.Codename -PartName "abl" -CatalogEntry $Preset.Catalog -PartSpec $Preset.Catalog.Abl -OutFile $targetAbl)) {
            throw "从小米官方 CDN 流式提取 $($Preset.Codename) 旧版 abl ($($Preset.Catalog.Version)) 失败！请检查网络，或手动将 abl_old_$($Preset.Codename).img 放入 old_abl_xbl\$($Preset.Codename)\ 目录后重试（尚未重启或修改手机）。"
        }
        $ablPath = $targetAbl
    }

    if ([string]::IsNullOrEmpty($xblPath) -and ($null -ne $Preset.Catalog)) {
        $targetXbl = Join-Path $cacheDir "xbl_old_$($Preset.Codename).img"
        if (-not (Extract-XiaomiOldAblXblPart -Codename $Preset.Codename -PartName "xbl" -CatalogEntry $Preset.Catalog -PartSpec $Preset.Catalog.Xbl -OutFile $targetXbl)) {
            throw "从小米官方 CDN 流式提取 $($Preset.Codename) 旧版 xbl ($($Preset.Catalog.Version)) 失败！请检查网络，或手动将 xbl_old_$($Preset.Codename).img 放入 old_abl_xbl\$($Preset.Codename)\ 目录后重试（尚未重启或修改手机）。"
        }
        $xblPath = $targetXbl
    }

    if ($ablPath) { Assert-ElfMagicFile -FilePath $ablPath }
    if ($xblPath) { Assert-ElfMagicFile -FilePath $xblPath }
    return [PSCustomObject]@{ AblPath = $ablPath; XblPath = $xblPath }
}

function Assert-ElfMagicFile {
    param([string]$FilePath)
    if (-not (Test-Path -LiteralPath $FilePath)) {
        throw "文件不存在: $FilePath"
    }
    $fs = [System.IO.File]::OpenRead($FilePath)
    try {
        $hdr = New-Object byte[] 4
        $n = $fs.Read($hdr, 0, 4)
        if ($n -lt 4 -or -not ($hdr[0] -eq 0x7F -and $hdr[1] -eq 0x45 -and $hdr[2] -eq 0x4C -and $hdr[3] -eq 0x46)) {
            throw "$FilePath 缺少 ELF 魔数 (\x7fELF)，拒绝刷入以防变砖！"
        }
    } finally {
        $fs.Close()
    }
}

function Wait-ForFastbootDevice {
    param(
        [string]$PreferredSerial = "",
        [int]$TimeoutSec = 90
    )
    Write-Info "正在等待设备进入 Fastboot 模式（超时 ${TimeoutSec} 秒）..."
    Start-Sleep -Seconds 2
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $fbRes = Invoke-Fastboot -DevSerial "" -ArgsList @("devices") -NoCheck -TimeoutMs 15000
        $fbOnline = @()
        foreach ($line in ($fbRes.StdOut -split "`r?`n")) {
            $t = $line.Trim()
            if (-not $t) { continue }
            $parts = $t -split "\s+"
            if ($parts.Length -ge 2) { $fbOnline += $parts[0] }
        }
        if ($fbOnline.Count -gt 0) {
            if (-not [string]::IsNullOrEmpty($PreferredSerial) -and ($fbOnline -contains $PreferredSerial)) {
                Write-Ok "已检测到 Fastboot 设备: $PreferredSerial"
                return $PreferredSerial
            }
            if ($fbOnline.Count -eq 1) {
                Write-Ok "已检测到 Fastboot 设备: $($fbOnline[0])"
                return $fbOnline[0]
            }
            if (-not [string]::IsNullOrEmpty($Serial) -and ($fbOnline -contains $Serial)) {
                Write-Ok "已检测到 Fastboot 设备: $Serial"
                return $Serial
            }
        }
        Start-Sleep -Milliseconds 1500
    }
    throw "等待设备进入 Fastboot 模式超时（${TimeoutSec} 秒）。请确认数据线连接稳定、Fastboot 驱动正常，或手动长按音量下进入 Fastboot 后重试。"
}

function Wait-ForAdbDevice {
    param(
        [string]$PreferredSerial = "",
        [int]$TimeoutSec = 180
    )
    Write-Info "正在等待设备重启回到系统并重新连接 ADB（超时 ${TimeoutSec} 秒，如弹出 USB 调试授权请在手机点击允许）..."
    Start-Sleep -Seconds 5
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $foundSerial = $null
    while ((Get-Date) -lt $deadline) {
        $adbRes = Invoke-Adb -DevSerial "" -ArgsList @("devices") -NoCheck -TimeoutMs 15000
        $adbOnline = @()
        foreach ($line in ($adbRes.StdOut -split "`r?`n")) {
            $t = $line.Trim()
            if (-not $t -or $t.StartsWith("List of") -or $t.StartsWith("*")) { continue }
            $parts = $t -split "\s+"
            if ($parts.Length -ge 2 -and $parts[1] -eq "device") {
                $adbOnline += $parts[0]
            }
        }
        if ($adbOnline.Count -gt 0) {
            if (-not [string]::IsNullOrEmpty($PreferredSerial) -and ($adbOnline -contains $PreferredSerial)) {
                $foundSerial = $PreferredSerial
                break
            }
            if ($adbOnline.Count -eq 1) {
                $foundSerial = $adbOnline[0]
                break
            }
            if (-not [string]::IsNullOrEmpty($Serial) -and ($adbOnline -contains $Serial)) {
                $foundSerial = $Serial
                break
            }
        }
        Start-Sleep -Seconds 2
    }
    if (-not $foundSerial) {
        throw "等待设备重启并恢复 ADB 连接超时（${TimeoutSec} 秒）。若手机已开机，请检查 USB 调试与连接后重新运行本脚本。"
    }
    Write-Ok "设备已重新连接 ADB: $foundSerial，正在等待系统启动完成..."
    $bootDeadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $bootDeadline) {
        $bc = (Invoke-AdbShell -DevSerial $foundSerial -ShellCmd "getprop sys.boot_completed" -UseSu $false -NoCheck -TimeoutMs 10000).StdOut.Trim()
        if ($bc -eq "1") {
            Write-Ok "系统已就绪，继续下一步操作！"
            return $foundSerial
        }
        Start-Sleep -Seconds 2
    }
    Write-Warn "sys.boot_completed 等待超时，将继续尝试下一步操作。"
    return $foundSerial
}

function Invoke-OptionalOldAblXblFastbootFlash {
    param($Connection, $TargetDevice)

    $preset = Find-PresetOldAblXblFiles -DeviceSpec $TargetDevice.Spec
    if (-not $preset.HasAny) {
        Write-Info "未检测到该机型 ($($preset.Codename)) 对应的旧 abl/xbl 来源，已跳过此步骤。"
        return [PSCustomObject]@{ Flashed = $false; Connection = $Connection }
    }

    Write-Host ""
    Write-Host "----------------------- 【旧版 ABL / XBL 准备与检测】 -----------------------" -ForegroundColor Cyan
    Write-Host "  机型代号 : $($preset.Codename) ($($TargetDevice.Spec))" -ForegroundColor White
    if ($preset.AblPath) {
        $ablSz = (Get-Item -LiteralPath $preset.AblPath).Length
        Write-Host "  旧 abl   : 本地覆盖 $(Split-Path -Leaf $preset.AblPath) ($ablSz B)" -ForegroundColor Gray
    } elseif ($null -ne $preset.Catalog) {
        Write-Host ("  旧 abl   : 小米官方 CDN 流式提取 ($($preset.Catalog.Version)，仅拉取 {0:F1} KiB，SHA-256=$($preset.Catalog.Abl.Sha256.Substring(0,12))...)" -f ($preset.Catalog.Abl.Length / 1KB)) -ForegroundColor Gray
    }
    if ($preset.XblPath) {
        $xblSz = (Get-Item -LiteralPath $preset.XblPath).Length
        Write-Host "  旧 xbl   : 本地覆盖 $(Split-Path -Leaf $preset.XblPath) ($xblSz B)" -ForegroundColor Gray
    } elseif ($null -ne $preset.Catalog) {
        Write-Host ("  旧 xbl   : 小米官方 CDN 流式提取 ($($preset.Catalog.Version)，仅拉取 {0:F1} KiB，SHA-256=$($preset.Catalog.Xbl.Sha256.Substring(0,12))...)" -f ($preset.Catalog.Xbl.Length / 1KB)) -ForegroundColor Gray
    }
    Write-Host "--------------------------------------------------------------------------" -ForegroundColor Cyan

    $doFlash = $false
    while ($true) {
        $ans = (Read-Host "是否通过Fastboot刷入对应设备的旧abl和旧xbl(2026年2月补丁后必须刷入)(Y/N)").Trim()
        if ($ans.Equals("y", [StringComparison]::OrdinalIgnoreCase)) {
            $doFlash = $true
            break
        } elseif ($ans.Equals("n", [StringComparison]::OrdinalIgnoreCase)) {
            $doFlash = $false
            break
        } else {
            Write-Warn "输入无效，请重新输入（请输入 Y 或 N）！"
        }
    }

    if (-not $doFlash) {
        Write-Info "已选择跳过刷入旧 abl 和旧 xbl，继续下一步。"
        return [PSCustomObject]@{ Flashed = $false; Connection = $Connection }
    }

    # 重启或写盘前先完成旧 abl 与旧 xbl 的流式提取 / 缓存校验 / ELF 魔数强校验
    $resolved = Ensure-OldAblXblImages -Preset $preset
    $ablImgPath = $resolved.AblPath
    $xblImgPath = $resolved.XblPath
    Write-Ok "对应设备的旧 abl 与旧 xbl 均已就绪并通过 SHA-256 与 ELF 魔数校验！"

    if ($DryRun) {
        Write-Ok "[DryRun 模拟演练模式] 已完成旧 abl/xbl 提取与校验；演练模式不实际重启或执行 fastboot flash，继续下一步。"
        return [PSCustomObject]@{ Flashed = $false; Connection = $Connection }
    }

    $startedInAdb = ($Connection.Mode -eq "adb")
    $fbSerial = $Connection.Serial
    if ($startedInAdb) {
        Write-Info "设备当前处于系统界面 (ADB 模式)，正在自动重启至 Fastboot 模式..."
        Invoke-Adb -DevSerial $Connection.Serial -ArgsList @("reboot", "bootloader") -NoCheck | Out-Null
        $fbSerial = Wait-ForFastbootDevice -PreferredSerial $Connection.Serial -TimeoutSec 90
    } else {
        Write-Info "设备当前已处于 Fastboot 模式，直接开始刷入对应设备的旧 abl 和旧 xbl..."
    }

    # 若误入 userspace fastbootd，自动切回底层 Bootloader Fastboot
    $isUserspace = Get-FastbootVar -DevSerial $fbSerial -VarName "is-userspace"
    if ($isUserspace.Equals("yes", [StringComparison]::OrdinalIgnoreCase)) {
        Write-Warn "检测到当前处于 fastbootd，正在自动重启至底层 Bootloader Fastboot..."
        Invoke-Fastboot -DevSerial $fbSerial -ArgsList @("reboot", "bootloader") | Out-Null
        $fbSerial = Wait-ForFastbootDevice -PreferredSerial $fbSerial -TimeoutSec 60
    }

    $unlocked = Get-FastbootVar -DevSerial $fbSerial -VarName "unlocked"
    if ($unlocked.Equals("no", [StringComparison]::OrdinalIgnoreCase)) {
        throw "当前设备 Bootloader 未解锁 (unlocked=no)，无法通过 Fastboot 刷入旧 abl/xbl！未写入任何分区。"
    }

    $pablDev = Get-FastbootVar -DevSerial $fbSerial -VarName "pabl-fb-device"
    if (-not [string]::IsNullOrWhiteSpace($pablDev)) {
        Write-Warn "检测到设备正处于 PABL-FB Fastboot（默认锁定关键分区 abl/xbl），将尝试刷入；若报错被拒请先授权 unlock_critical 或切回原厂 Fastboot。"
    }

    $slot = ((Get-FastbootVar -DevSerial $fbSerial -VarName "current-slot") -replace "^_", "").ToLowerInvariant()
    if ($slot -ne "a" -and $slot -ne "b") { $slot = "a" }
    $otherSlot = if ($slot -eq "a") { "b" } else { "a" }
    Write-Info "当前 Fastboot 活动槽位: _$slot（将优先刷入活动槽位 _$slot，并同步刷入备用槽位 _$otherSlot）"

    $script:DeviceModified = $true
    if ($ablImgPath) {
        Write-Info "正在通过 Fastboot 刷入 abl_$slot <- $(Split-Path -Leaf $ablImgPath) ..."
        Invoke-Fastboot -DevSerial $fbSerial -ArgsList @("flash", "abl_$slot", $ablImgPath) | Out-Null
        Write-Ok "abl_$slot 刷入成功！"
        try {
            Invoke-Fastboot -DevSerial $fbSerial -ArgsList @("flash", "abl_$otherSlot", $ablImgPath) | Out-Null
            Write-Ok "abl_$otherSlot 同步刷入成功！"
        } catch {
            Write-Warn "备用槽位 abl_$otherSlot 刷入跳过/警告（活动槽位已成功）: $($_.Exception.Message)"
        }
    }

    if ($xblImgPath) {
        Write-Info "正在通过 Fastboot 刷入 xbl_$slot <- $(Split-Path -Leaf $xblImgPath) ..."
        Invoke-Fastboot -DevSerial $fbSerial -ArgsList @("flash", "xbl_$slot", $xblImgPath) | Out-Null
        Write-Ok "xbl_$slot 刷入成功！"
        try {
            Invoke-Fastboot -DevSerial $fbSerial -ArgsList @("flash", "xbl_$otherSlot", $xblImgPath) | Out-Null
            Write-Ok "xbl_$otherSlot 同步刷入成功！"
        } catch {
            Write-Warn "备用槽位 xbl_$otherSlot 刷入跳过/警告（活动槽位已成功）: $($_.Exception.Message)"
        }
    }

    Write-Ok "对应设备的旧 abl 和旧 xbl 通过 Fastboot 刷入完成！"

    if ($startedInAdb) {
        Write-Info "正在重启设备回到系统以继续后续 ADB 自动化伪回锁流程..."
        Invoke-Fastboot -DevSerial $fbSerial -ArgsList @("reboot") | Out-Null
        $newAdbSerial = Wait-ForAdbDevice -PreferredSerial $Connection.Serial -TimeoutSec 180
        return [PSCustomObject]@{ Flashed = $true; Connection = [PSCustomObject]@{ Mode = "adb"; Serial = $newAdbSerial } }
    } else {
        Write-Info "正在重启至 Fastboot 以加载刚刷入的旧 abl/xbl，随后继续下一步..."
        Invoke-Fastboot -DevSerial $fbSerial -ArgsList @("reboot", "bootloader") | Out-Null
        $newFbSerial = Wait-ForFastbootDevice -PreferredSerial $fbSerial -TimeoutSec 60
        return [PSCustomObject]@{ Flashed = $true; Connection = [PSCustomObject]@{ Mode = "fastboot"; Serial = $newFbSerial } }
    }
}

# ==============================================================================
# 12. 主入口流程
# ==============================================================================
try {
    if (-not [string]::IsNullOrWhiteSpace($LocalPablImg)) {
        $LocalPablImg = $LocalPablImg.Trim('"', "'", ' ')
        if (-not (Test-Path -LiteralPath $LocalPablImg)) {
            throw "参数 -LocalPablImg 指定的本地镜像不存在: $LocalPablImg"
        }
    }

    $pairInfo = Fetch-ManifestsPair
    $mInfo = $pairInfo.Official
    $manifest = $mInfo.Manifest
    $nInfo = $pairInfo.Nightly
    $nightlyData = $nInfo.Data
    $manifestSourceDisplay = if (-not [string]::IsNullOrWhiteSpace($nInfo.Label)) { "$($nInfo.Label) 优先 + $($mInfo.Source)" } else { $mInfo.Source }
    $supportedList = Get-SupportedNoAvbDevices -Manifest $manifest -NightlyData $nightlyData
    $pendingList = Get-PendingNoAvbDevices -Manifest $manifest -NightlyData $nightlyData

    Show-BannerAndDevices -Manifest $manifest -ManifestSource $manifestSourceDisplay -SupportedList $supportedList -PendingList $pendingList

    if (-not (Ensure-PlatformTools)) {
        throw "ADB / Fastboot 工具未就绪。"
    }

    $conn = Wait-ForConnectedDevice
    Ensure-PablCoreEngine

    if ($Restore) {
        Invoke-RestoreStockMenu -Mode $conn.Mode -DevSerial $conn.Serial
        Write-Host ""
        Read-Host "按回车键退出"
        exit 0
    }

    if ($FlashAblXbl) {
        if ($conn.Mode -ne "adb") { throw "刷入 ABL/XBL 请在开机 Root (ADB) 模式下执行。" }
        Invoke-FlashCustomAblXbl -DevSerial $conn.Serial
        Write-Host ""
        Read-Host "按回车键退出"
        exit 0
    }

    if ($Menu) {
        Write-Host "【功能菜单】" -ForegroundColor Cyan
        Write-Host "  [1] 自动识别机型并一键执行伪回锁（默认推荐）"
        Write-Host "  [2] 一键无损还原原厂（撤回伪回锁）"
        Write-Host "  [3] 单独刷入兼容 NO_AVB 的 ABL / XBL（如 K90 Ultra 3.0.302.0 / 澎湃 4 旧版 ABL）"
        $sel = Read-Host "请选择 [1-3]"
        if ($sel.Trim() -eq "2") { Invoke-RestoreStockMenu -Mode $conn.Mode -DevSerial $conn.Serial; Read-Host "按回车键退出"; exit 0 }
        if ($sel.Trim() -eq "3") { Invoke-FlashCustomAblXbl -DevSerial $conn.Serial; Read-Host "按回车键退出"; exit 0 }
    }

    # 防砖保护：若检测到该设备上次刷写异常中断 (flash_state.json = in_progress)，优先自动修复分区表！
    if (Invoke-AutoRecoverInterruptedFlash -Connection $conn) {
        Write-Host ""
        Read-Host "防砖自动修复流程已结束，按回车键关闭窗口"
        exit 0
    }

    # 默认直接全自动识别机型 -> 校验支持性 -> 询问是否刷入预置旧 abl/xbl -> 自动执行对应设备的伪回锁！
    $identity = Read-DeviceIdentity -Mode $conn.Mode -DevSerial $conn.Serial
    $targetDev = Resolve-TargetDeviceWithGuard -Identity $identity -SupportedList $supportedList -Manifest $manifest -PendingList $pendingList

    $oldAblRes = Invoke-OptionalOldAblXblFastbootFlash -Connection $conn -TargetDevice $targetDev
    if ($oldAblRes.Flashed) {
        $conn = $oldAblRes.Connection
        $identity = Read-DeviceIdentity -Mode $conn.Mode -DevSerial $conn.Serial
    }

    if ($conn.Mode -eq "adb") {
        Invoke-AdbAutoRelock -Identity $identity -TargetDevice $targetDev -Manifest $manifest
    } else {
        Invoke-FastbootAutoRelock -Identity $identity -TargetDevice $targetDev -Manifest $manifest
    }

    Write-Host ""
    Read-Host "操作已结束，按回车键关闭窗口"
    exit 0
} catch {
    Show-FailureRecoveryAdvice -ErrorMessage $_.Exception.Message
    Write-Host ""
    Read-Host "请仔细阅读上方提示后按回车键退出"
    exit 1
}
