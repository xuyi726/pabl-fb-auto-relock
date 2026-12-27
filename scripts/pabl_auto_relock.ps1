<#
.SYNOPSIS
    PABL-FB 自动化伪回锁一键脚本（Windows 原生 PowerShell + .NET，零 Python 依赖）
    原作者: coolapk@WASD_Destroy (https://github.com/WASDDestroy/post-abl-fastboot)
    二改及封装自动化脚本: coolapk@許憶 (https://github.com/xuyi726/pabl-fb-auto-relock)
    本脚本完全免费开源，严禁使用此脚本给他人使用或收费代刷！
#>

[CmdletBinding()]
param(
    [switch]$Menu,
    [switch]$Restore,
    [switch]$FlashAblXbl,
    [switch]$DryRun,
    [string]$MirrorPrefix = "",
    [string]$Serial = ""
)

$ErrorActionPreference = "Stop"

# ==============================================================================
# 0. 基础编码、TLS 1.2
# ==============================================================================
$WindowTitleText = "原作者coolapk@WASD_Destroy 二改及封装自动化脚本coolapk@許憶 此脚本已在github开源"
$RepoUrl         = "https://github.com/xuyi726/pabl-fb-auto-relock"
$UpstreamRepoUrl = "https://github.com/WASDDestroy/post-abl-fastboot"
$UpdateJsonUrl   = "https://raw.githubusercontent.com/WASDDestroy/post-abl-fastboot/main/update.json"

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

$ScriptDir   = Split-Path -Parent $MyInvocation.MyCommand.Path
$RootDir     = Split-Path -Parent $ScriptDir
$ToolsDir    = Join-Path $RootDir "platform-tools"
$DownloadDir = Join-Path $RootDir "downloads"
$BackupsRoot = Join-Path $RootDir "backups"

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
using System.IO;
using System.IO.Compression;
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
                    r.Errors.Add("分区 LBA 重叠: " + ranges[i - 1].Name + " 与 " + ranges[i].Name);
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
                if (!vm.Ok || !vb.Ok)
                {
                    List<string> errs = new List<string>(vm.Errors);
                    foreach (string e in vb.Errors) errs.Add("backup: " + e);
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
                    if (vm.Layout == "noavb-rename")
                    {
                        renamed = new List<string>();
                        expectLayout = "noavb-rename";
                    }
                    else
                    {
                        renamed = ApplyNoAvbRename(work);
                        expectLayout = "noavb-rename";
                    }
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

                res.Ok = true;
                res.TargetLayout = vOutMain.Layout;
                res.Changed = !CryptoHelper.BytesEqual(outMainBytes, rawMain);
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
                if (!vm.Ok)
                {
                    res.Ok = false;
                    res.Error = "输入的 gpt_main4 自检失败: " + string.Join("; ", vm.Errors.ToArray());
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
                            if (!IsStreamRegionZero(sfs, osz, vbo - osz) ||
                                !IsStreamRegionZero(sfs, vbo + vbs, fstart - (vbo + vbs)))
                            {
                                r.Ok = false; r.Error = "原厂 boot 在 payload/vbmeta/footer 之间存在非零未知数据。"; return r;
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
                        if (!string.Equals(reconSha, stockSha, StringComparison.OrdinalIgnoreCase))
                        {
                            r.Ok = false;
                            r.Error = "无损回溯重建 SHA-256 不一致！stock=" + stockSha + ", recon=" + reconSha;
                            return r;
                        }
                        r.ModeUsed = "LOSSLESS_V2 (含无损 AVB 还原校验)";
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
}
'@

if (-not ("PablAutoRelock.GptEngine" -as [type])) {
    Add-Type -TypeDefinition $PablCSharpCode -Language CSharp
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
    "sm8750/xiaomi-annibale" = "Redmi K90 / POCO F8 Pro (annibale / P11)"
    "sm8475/xiaomi-mayfly"   = "Xiaomi 12S (mayfly / L3S) [不支持NO_AVB伪回锁]"
}

$DeviceSpecialNotes = @{
    "sm8750/xiaomi-warsaw" = @(
        "1. 严正确认：本机型仅支持 REDMI K90 Ultra (warsaw / M332BF)，绝不是同样代号为 warsaw 的 REDMI K100！",
        "2. 运行环境硬要求：必须使用 3.0.302.0 版本的 ABL 和 XBL，否则重启进入 NO_AVB 会失败/反复重启。"
    )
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
        $list.Add("https://gh-proxy.com/" + $Url)
        $list.Add("https://ghfast.top/" + $Url)
        $list.Add("https://mirror.ghproxy.com/" + $Url)
    }
    return $list.ToArray()
}

function Download-WithFallback {
    param(
        [string]$Url,
        [string]$OutFile,
        [string]$ExpectedSha256 = "",
        [int]$TimeoutSec = 45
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
    $prevProgress = $ProgressPreference
    $ProgressPreference = "SilentlyContinue"
    try {
        foreach ($cand in $candidates) {
            try {
                Remove-Item -LiteralPath $tmpFile -Force -ErrorAction SilentlyContinue
                Write-Info "尝试下载: $cand"
                Invoke-WebRequest -Uri $cand -OutFile $tmpFile -UseBasicParsing -TimeoutSec $TimeoutSec -Headers @{ "User-Agent" = "pabl-fb-auto-relock/1.0" }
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
    } finally {
        $ProgressPreference = $prevProgress
    }
    return $false
}

function Fetch-OfficialManifest {
    $cachePath = Join-Path $DownloadDir "update_latest.json"
    $prevProgress = $ProgressPreference
    $ProgressPreference = "SilentlyContinue"
    try {
        foreach ($cand in (Get-MirrorCandidates -Url $UpdateJsonUrl)) {
            try {
                $resp = Invoke-WebRequest -Uri $cand -UseBasicParsing -TimeoutSec 12 -Headers @{ "User-Agent" = "pabl-fb-auto-relock/1.0" }
                $txt = $resp.Content
                $obj = $txt | ConvertFrom-Json
                if ($obj -and $obj.devices -and $obj.version) {
                    [System.IO.File]::WriteAllText($cachePath, $txt, [System.Text.UTF8Encoding]::new($false))
                    return @{ Manifest = $obj; Source = "在线同步最新官方清单 ($($obj.version))" }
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

function Get-SupportedNoAvbDevices {
    param($Manifest)
    $result = New-Object System.Collections.Generic.List[object]
    $props = $Manifest.devices.PSObject.Properties | Sort-Object Name
    foreach ($p in $props) {
        $spec = $p.Name
        if ($NonNoAvbSpecs.ContainsKey($spec)) { continue }
        $info = $p.Value
        $disp = if ($DeviceDisplayNames.ContainsKey($spec)) { $DeviceDisplayNames[$spec] } else { "$spec ($($info.aliases -join ' / '))" }
        $result.Add([PSCustomObject]@{
            Spec    = $spec
            Display = $disp
            Version = $info.version
            ImgUrl  = $info.imgUrl
            Sha256  = $info.sha256
            Aliases = @($info.aliases)
        })
    }
    return $result
}

# ==============================================================================
# 3. 开屏横幅与支持机型列表（严格按要求置顶显示）
# ==============================================================================
function Show-BannerAndDevices {
    param($Manifest, [string]$ManifestSource, $SupportedList)
    Clear-Host
    Set-ScriptWindowTitle -Title $WindowTitleText

    Write-Host "================================================================================" -ForegroundColor DarkCyan
    Write-Host "原作者coolapk@WASD_Destroy 二改及封装自动化脚本coolapk@許憶" -ForegroundColor Cyan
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
        Write-Host ("  [{0}] [OK] {1}" -f $idx, $d.Display) -ForegroundColor Green
        Write-Host ("        档案: {0} | 识别代号: {1}" -f $d.Spec, $aliasStr) -ForegroundColor DarkGray
        $idx++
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
    param($Identity, $SupportedList, $Manifest)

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
    return [PSCustomObject]@{ Status = "UNSUPPORTED"; Device = $null; MatchedToken = ""; Spec = "" }
}

function Resolve-TargetDeviceWithGuard {
    param($Identity, $SupportedList, $Manifest)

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

    $match = Match-DeviceAgainstManifest -Identity $Identity -SupportedList $SupportedList -Manifest $Manifest

    if ($match.Status -eq "SUPPORTED") {
        $dev = $match.Device
        Write-Ok "自动识别成功！目标机型: $($dev.Display)  [匹配特征: $($match.MatchedToken)]"

        # 额外交叉检查 SoC 平台（防伪装模块把其他芯片设备伪装成 SM8750 机型）
        if ($Identity.Mode -eq "adb" -and $dev.Spec.StartsWith("sm8750/")) {
            $soc = ($Identity.Props["ro.soc.model"] + " " + $Identity.Props["ro.board.platform"]).ToUpperInvariant()
            if ($soc -match "MT\d{4}|EXYNOS|KIRIN|TENSOR|SM8450|SM8475|SM8550|SM8650") {
                Write-Host ""
                Write-Host "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!" -ForegroundColor Red
                Write-Host "[严重警报] 机型名称看似匹配 $($dev.Spec)，但底层 SoC/平台 ($soc) 不符合 SM8750！" -ForegroundColor Red
                Write-Host "您可能安装了将其他手机伪装为该机型的模块！强行刷入必变黑砖！" -ForegroundColor Red
                Write-Host "如装了伪装机型等模块导致识别错误，确认自己为支持机型，可按回车继续" -ForegroundColor Yellow
                Write-Host "（若非真实 SM8750 支持机型，请立刻关闭本窗口退出！）" -ForegroundColor Red
                Write-Host "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!" -ForegroundColor Red
                [void](Read-Host "按回车继续手动选择真实机型，或直接按 Ctrl+C / 关闭窗口退出")
                return Select-DeviceManually -SupportedList $SupportedList
            }
        }

        if ($DeviceSpecialNotes.ContainsKey($dev.Spec)) {
            Write-Host ""
            Write-Host "======================= 【该机型重要专项警告】 =======================" -ForegroundColor Yellow
            foreach ($n in $DeviceSpecialNotes[$dev.Spec]) {
                Write-Host "  $n" -ForegroundColor Yellow
            }
            Write-Host "======================================================================" -ForegroundColor Yellow
            $ans = Read-Host "请确认你完全符合上述要求（输入 yes 继续，其他任意输入退出）"
            if ($ans.Trim().ToLowerInvariant() -ne "yes") {
                throw "用户未确认该机型专项前置要求，已安全中止（未对手机做任何修改）。"
            }
        }
        return $dev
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

    return Select-DeviceManually -SupportedList $SupportedList
}

function Select-DeviceManually {
    param($SupportedList)
    Write-Host ""
    Write-Host "【手动选择真实支持机型】请务必核对您的真实物理硬件型号：" -ForegroundColor Yellow
    for ($i = 0; $i -lt $SupportedList.Count; $i++) {
        $d = $SupportedList[$i]
        Write-Host ("  [{0}] {1}  ({2})" -f ($i + 1), $d.Display, $d.Spec) -ForegroundColor Cyan
    }
    Write-Host "  [0] 退出脚本（安全放弃）" -ForegroundColor Gray

    $pick = Read-Host "请输入真实机型对应序号"
    if ($pick.Trim() -eq "0") {
        throw "用户选择退出（未对手机做任何修改）。"
    }
    $idx = 0
    if (-not ([int]::TryParse($pick, [ref]$idx) -and $idx -ge 1 -and $idx -le $SupportedList.Count)) {
        throw "输入序号无效，已安全退出（未对手机做任何修改）。"
    }
    $chosen = $SupportedList[$idx - 1]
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

【第 2 步】若持续报错（常见原因：当前系统版本的 ABL/XBL 不支持 NO_AVB）：
  - Redmi K90 Ultra (warsaw) 必须使用 3.0.302.0 版本的 ABL 和 XBL！
  - 其他机型若系统较新，建议使用 2026 年 2 月前发布的原厂线刷包中的 abl / xbl。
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

function Backup-FullPartition {
    param(
        [string]$DevSerial, [bool]$UseSu, $PartInfo, [string]$BackupDir
    )
    $dest = Join-Path $BackupDir "$($PartInfo.PartName).img"
    $tag = [guid]::NewGuid().ToString("N").Substring(0, 10)
    $remoteTmp = "/data/local/tmp/pabl_bak_$tag.bin"
    try {
        $cmd = "dd if='$($PartInfo.BlockPath)' of='$remoteTmp' bs=4096 2>/dev/null && chmod 0644 '$remoteTmp'"
        Invoke-AdbShell -DevSerial $DevSerial -ShellCmd $cmd -UseSu $UseSu -TimeoutMs 180000 | Out-Null
        Invoke-Adb -DevSerial $DevSerial -ArgsList @("pull", $remoteTmp, $dest) -TimeoutMs 180000 | Out-Null
    } finally {
        Invoke-AdbShell -DevSerial $DevSerial -ShellCmd "rm -f '$remoteTmp'" -UseSu $UseSu -NoCheck | Out-Null
    }
    $actual = (Get-Item -LiteralPath $dest).Length
    if ($actual -ne $PartInfo.Bytes) {
        throw "备份分区 $($PartInfo.PartName) 尺寸不匹配: 实际 $actual, 分区 $($PartInfo.Bytes)"
    }
    $sha = [PablAutoRelock.CryptoHelper]::Sha256File($dest)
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

        $ddCmd = "dd if='$remoteTmp' of='$BlockPath' bs=$Bs seek=$SeekSectors conv=fsync 2>/dev/null && sync"
        Invoke-AdbShell -DevSerial $DevSerial -ShellCmd $ddCmd -UseSu $UseSu -TimeoutMs 180000 | Out-Null
    } finally {
        Invoke-AdbShell -DevSerial $DevSerial -ShellCmd "rm -f '$remoteTmp'" -UseSu $UseSu -NoCheck | Out-Null
    }

    $got = Readback-BlockSha256 -DevSerial $DevSerial -UseSu $UseSu -BlockPath $BlockPath -ByteCount $size -Bs $Bs -SkipSectors $SeekSectors
    if (-not $got.Equals($ExpectedSha256, [StringComparison]::OrdinalIgnoreCase)) {
        throw "写盘回读 SHA-256 不一致 ($BlockPath, seek=$SeekSectors): 实际=$got, 期望=$ExpectedSha256"
    }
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
    Write-Info "步骤 [1/7] 正在探测 LUN4 块设备并读取实时主/备 GPT4..."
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
    Write-Info "步骤 [2/7] 正在完整备份关键分区至本地安全目录..."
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

    # 4. 下载并三重校验原作者官方 PABL-FB 固件与 OTA Bridge 模块
    Write-Info "步骤 [3/7] 正在从原作者官方 GitHub Release 获取最新固件 ($($TargetDevice.Version))..."
    $imgFileName = Split-Path -Leaf $TargetDevice.ImgUrl
    $pablImgLocal = Join-Path $DownloadDir $imgFileName
    $dlOk = Download-WithFallback -Url $TargetDevice.ImgUrl -OutFile $pablImgLocal -ExpectedSha256 $TargetDevice.Sha256
    if (-not $dlOk) {
        Write-Warn "自动下载失败！如果您本地已从原作者 Release 手动下载了 $imgFileName，可直接拖入其路径（或直接回车退出）"
        $manualPath = (Read-Host "本地固件路径").Trim('"', "'", ' ')
        if ([string]::IsNullOrWhiteSpace($manualPath) -or -not (Test-Path -LiteralPath $manualPath)) {
            throw "未获取到官方 PABL-FB 固件镜像，已安全退出（未修改手机任何分区）。"
        }
        $pablImgLocal = $manualPath
    }

    $imgCheck = [PablAutoRelock.TrailingBootEngine]::ValidateFrontPablFile($pablImgLocal, $TargetDevice.Spec, $TargetDevice.Sha256)
    if (-not $imgCheck.Ok) {
        throw "官方 PABL-FB 固件安全校验未通过: $($imgCheck.Error)"
    }
    Write-Ok "PABL-FB 固件三重校验全部通过！(SHA-256 [OK] | BootImg v$($imgCheck.HeaderVersion) ARMd/_FVH [OK] | pabl_fb.device=$($imgCheck.DeviceSpec) [OK])"

    # 顺带下载官方 pabl_ota_bridge.zip（用于开机后安装 OTA 辅助模块）
    $otaZipLocal = $null
    if ($Manifest.zipUrl) {
        $otaZipPath = Join-Path $DownloadDir "pabl_ota_bridge_$($Manifest.version).zip"
        if (Download-WithFallback -Url $Manifest.zipUrl -OutFile $otaZipPath) {
            $otaZipLocal = $otaZipPath
        } else {
            Write-Warn "pabl_ota_bridge.zip 下载失败（不影响本次伪回锁刷入，开机后可自行前往原作者 Release 下载安装）。"
        }
    }

    # 5. 在 PC 端封装无损尾随内核 boot 镜像并执行字节级回溯重建校验
    Write-Info "步骤 [4/7] 正在构建并验证目标 boot_$liveSlot 镜像..."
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
    Write-Ok "目标 boot_$liveSlot 构建并自检通过！模式: $($packRes.ModeUsed)"
    if ($packRes.ReconstructedSha256) {
        Write-Ok "无损回溯重建证明: 重建原厂 SHA-256 == 备份原厂 SHA-256 ($($packRes.ReconstructedSha256.Substring(0,16))...) 100% 一致！"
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
    Write-Host "  原厂备份 : $backupDir"
    Write-Host "========================================================================" -ForegroundColor Cyan

    if ($DryRun) {
        Write-Ok "[DryRun 模拟演练模式] 所有校验与镜像生成已完成，未向手机写入任何字节！"
        return
    }

    Write-Warn "3 秒后自动开始原子写盘（全程请勿拔掉数据线！按 Ctrl+C 可立即取消）..."
    for ($s = 3; $s -ge 1; $s--) {
        Write-Host "  倒计时: $s ..." -ForegroundColor Yellow
        Start-Sleep -Seconds 1
    }

    # 6. 原子写盘 + 全量回读校验 + 异常自动回滚
    Write-Info "步骤 [5/7] 正在写入 boot_$liveSlot 并执行全量回读 SHA-256 校验..."
    $script:DeviceModified = $true
    try {
        Write-BlockFileVerified -DevSerial $devSerial -UseSu $useSu -LocalFile $packedBootPath -BlockPath $bootPart.BlockPath -Bs 4096 -SeekSectors 0 -ExpectedSha256 $packRes.OutputSha256
        Write-Ok "boot_$liveSlot 写盘及全量回读 SHA-256 校验 100% 通过！"
    } catch {
        Write-Err "boot_$liveSlot 写盘或校验失败: $($_.Exception.Message)"
        Write-Warn "此时 LUN4 GPT 尚未改动，正在自动回滚还原原厂 boot_$liveSlot..."
        try {
            Write-BlockFileVerified -DevSerial $devSerial -UseSu $useSu -LocalFile $bootBak.File -BlockPath $bootPart.BlockPath -Bs 4096 -SeekSectors 0 -ExpectedSha256 $bootBak.Sha256
            $script:DeviceModified = $false
            Write-Ok "自动回滚成功！原厂 boot_$liveSlot 已 100% 完整还原并通过校验。"
        } catch {
            Write-Err "自动回滚失败: $($_.Exception.Message) —— 请立刻按备份目录内《失败救援指南.txt》处理！"
        }
        throw "boot_$liveSlot 写入异常已中止。"
    }

    if ($gptPlan.Changed) {
        Write-Info "步骤 [6/7] 正在写入零空洞更名 LUN4 GPT（先备表、后主表，逐表回读校验）..."
        $bakOrigSha  = [PablAutoRelock.CryptoHelper]::Sha256File($liveGptFiles.BakPath)
        $mainOrigSha = [PablAutoRelock.CryptoHelper]::Sha256File($liveGptFiles.MainPath)
        try {
            Write-BlockFileVerified -DevSerial $devSerial -UseSu $useSu -LocalFile $gptPlan.BackupTargetPath -BlockPath $disk.DiskPath -Bs $disk.SectorSize -SeekSectors $gptPlan.BackupPartEntryLba -ExpectedSha256 $gptPlan.BackupTargetSha256
            Write-Ok "  LUN4 备 GPT (LBA $($gptPlan.BackupPartEntryLba)) 写盘及回读校验通过！"

            Write-BlockFileVerified -DevSerial $devSerial -UseSu $useSu -LocalFile $gptPlan.PrimaryTargetPath -BlockPath $disk.DiskPath -Bs $disk.SectorSize -SeekSectors 0 -ExpectedSha256 $gptPlan.PrimaryTargetSha256
            Write-Ok "  LUN4 主 GPT (LBA 0) 写盘及回读校验通过！"
        } catch {
            Write-Err "LUN4 GPT 写盘或校验失败: $($_.Exception.Message)"
            Write-Warn "正在执行紧急自动回滚（恢复原厂 LUN4 备表 -> 主表 -> 原厂 boot_$liveSlot）..."
            try {
                Write-BlockFileVerified -DevSerial $devSerial -UseSu $useSu -LocalFile $liveGptFiles.BakPath -BlockPath $disk.DiskPath -Bs $disk.SectorSize -SeekSectors $gptPlan.BackupPartEntryLba -ExpectedSha256 $bakOrigSha
                Write-BlockFileVerified -DevSerial $devSerial -UseSu $useSu -LocalFile $liveGptFiles.MainPath -BlockPath $disk.DiskPath -Bs $disk.SectorSize -SeekSectors 0 -ExpectedSha256 $mainOrigSha
                Write-BlockFileVerified -DevSerial $devSerial -UseSu $useSu -LocalFile $bootBak.File -BlockPath $bootPart.BlockPath -Bs 4096 -SeekSectors 0 -ExpectedSha256 $bootBak.Sha256
                $script:DeviceModified = $false
                Write-Ok "紧急自动回滚 100% 成功！手机已恢复到刷前原始状态。"
            } catch {
                Write-Err "紧急回滚未能完全成功: $($_.Exception.Message) —— 请立即参考 $guidePath 救援！"
            }
            throw "LUN4 GPT 写入异常已中止。"
        }
    } else {
        Write-Info "步骤 [6/7] LUN4 GPT 已是零空洞更名布局，跳过写入。"
    }

    # 7. 推送官方 pabl_ota_bridge.zip 到手机下载目录
    Write-Info "步骤 [7/7] 推送配套 OTA Bridge 模块到手机..."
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
    Write-Host "  1. 重启后手机将首次进入 PABL-FB 界面，并弹出原作者的非商业许可协议（等待 10 秒倒计时后按电源键同意）。"
    Write-Host "  2. 本脚本已为你打包好【无损尾随原厂内核】，无需再手动刷 kernel_boot！"
    Write-Host "     在 PABL-FB 主界面进入『PABL 设置 (PABL Settings)』-> 将『默认启动系统 (Primary Boot OS)』"
    Write-Host "     切换为『Android (Trailing Boot)』，再返回选中『START』即可正常开机进入伪回锁系统！"
    Write-Host "  3. 进入 Android 系统后，在 KernelSU / SukiSU / APatch 中刷入已自动推送到手机"
    Write-Host "     /sdcard/Download/pabl_ota_bridge.zip 的官方 OTA Bridge 模块，以支持后续增量/全量 OTA！"
    Write-Host ""
    Write-Host "  [重要] 完整原厂备份与救砖指南已保存至:" -ForegroundColor Yellow
    Write-Host "    $backupDir" -ForegroundColor White
    Write-Host "    （如果重启遇到黄色报错/反复重启，请直接打开该目录下的《失败救援指南.txt》）" -ForegroundColor Gray
    Write-Host "================================================================================" -ForegroundColor Green
    Write-Host ""

    $rb = Read-Host "是否现在自动重启手机进入 PABL-FB？(输入 y 立即重启，其他按键稍后手动重启)"
    if ($rb.Trim().ToLowerInvariant() -eq "y") {
        Write-Info "正在重启设备..."
        Invoke-Adb -DevSerial $devSerial -ArgsList @("reboot") -NoCheck | Out-Null
        Write-Ok "已发送重启指令！"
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

    # 下载并校验官方 PABL-FB 固件
    $imgFileName = Split-Path -Leaf $TargetDevice.ImgUrl
    $pablImgLocal = Join-Path $DownloadDir $imgFileName
    if (-not (Download-WithFallback -Url $TargetDevice.ImgUrl -OutFile $pablImgLocal -ExpectedSha256 $TargetDevice.Sha256)) {
        throw "无法下载官方 PABL-FB 固件镜像，请检查网络或配置镜像前缀。"
    }
    $imgCheck = [PablAutoRelock.TrailingBootEngine]::ValidateFrontPablFile($pablImgLocal, $TargetDevice.Spec, $TargetDevice.Sha256)
    if (-not $imgCheck.Ok) { throw $imgCheck.Error }
    Write-Ok "官方 PABL-FB 固件三重校验通过！"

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
    $script:DeviceModified = $true
    Invoke-Fastboot -DevSerial $devSerial -ArgsList @("flash", "boot_$slot", $pablImgLocal) | Out-Null
    Write-Info "2/4 刷入零空洞更名 GPT4 到 partition:4..."
    Invoke-Fastboot -DevSerial $devSerial -ArgsList @("flash", "partition:4", $plan.FastbootBothTargetPath) | Out-Null
    Write-Info "3/4 激活槽位 _$slot (fastboot set_active $slot)..."
    Invoke-Fastboot -DevSerial $devSerial -ArgsList @("set_active", $slot) -NoCheck | Out-Null
    Write-Info "4/4 重启进入 PABL-FB..."
    Invoke-Fastboot -DevSerial $devSerial -ArgsList @("reboot") | Out-Null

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

# ==============================================================================
# 12. 主入口流程
# ==============================================================================
try {
    $mInfo = Fetch-OfficialManifest
    $manifest = $mInfo.Manifest
    $supportedList = Get-SupportedNoAvbDevices -Manifest $manifest

    Show-BannerAndDevices -Manifest $manifest -ManifestSource $mInfo.Source -SupportedList $supportedList

    if (-not (Ensure-PlatformTools)) {
        throw "ADB / Fastboot 工具未就绪。"
    }

    $conn = Wait-ForConnectedDevice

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
        Write-Host "  [3] 单独刷入兼容 NO_AVB 的 ABL / XBL（如 K90 Ultra 3.0.302.0）"
        $sel = Read-Host "请选择 [1-3]"
        if ($sel.Trim() -eq "2") { Invoke-RestoreStockMenu -Mode $conn.Mode -DevSerial $conn.Serial; Read-Host "按回车键退出"; exit 0 }
        if ($sel.Trim() -eq "3") { Invoke-FlashCustomAblXbl -DevSerial $conn.Serial; Read-Host "按回车键退出"; exit 0 }
    }

    # 默认直接全自动识别机型 -> 校验支持性 -> 自动执行对应设备的伪回锁！
    $identity = Read-DeviceIdentity -Mode $conn.Mode -DevSerial $conn.Serial
    $targetDev = Resolve-TargetDeviceWithGuard -Identity $identity -SupportedList $supportedList -Manifest $manifest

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
