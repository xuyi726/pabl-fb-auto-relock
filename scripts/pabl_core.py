#!/usr/bin/env python3
"""Cross-platform binary engine for macOS/Linux PABL-FB Auto-Relock script.

Zero third-party dependencies (Python 3 standard library only).
Provides byte-accurate ports of upstream WASDDestroy/post-abl-fastboot:
  - LUN4 GPT4 parse, verify, zero-hole noavb-rename, restore, backup & fastboot_both
  - BootImg v0-v4 parser, PABL-FB UEFI magic (ARMd/_FVH) & pabl_fb.device= verifier
  - Lossless TrailingBoot (PABT) packer with byte-for-byte round-trip proof
  - Front-only PABL-FB upgrade preserving trailing kernel
  - Manifest parsing & device matching

Original project: coolapk@WASD_Destroy (https://github.com/WASDDestroy/post-abl-fastboot)
Automation wrapper: coolapk@許憶 (https://github.com/xuyi726/pabl-fb-auto-relock)
Non-commercial personal use only. Paid flashing/charging others is strictly prohibited.
"""

from __future__ import annotations

import argparse
import gzip
import hashlib
import io
import json
import struct
import sys
import zlib
from dataclasses import dataclass
from pathlib import Path
from typing import Any

# ==============================================================================
# Constants (aligned with upstream scripts/gpt_tool.py & android_ota/src/common.h)
# ==============================================================================
GPT_SIGNATURE = b"EFI PART"
GPT_HEADER_FMT = "<8sIIIIQQQQ16sQIII"
GPT_HEADER_SIZE = 92
GPT_ENTRY_FMT = "<16s16sQQQ72s"
GPT_ENTRY_MIN_SIZE = 128

PART_ATT_ACTIVE_MASK = 1 << 50
INACTIVE_TYPE_GUID = bytes.fromhex("d46c0377d503bb428ed137e5a88baa34")
VBMETA_ACTIVE_TYPE_GUID = bytes.fromhex("d6157a4b2c32ac42811088b7da0c5d77")

NOAVB_RENAME_PAIRS = (
    ("vbmeta_a", "xbmeta_a"),
    ("pvmfw_a", "qvmfw_a"),
    ("pvmfw_b", "qvmfw_b"),
)
NOAVB_RESTORE_PAIRS = (
    ("xbmeta_a", "vbmeta_a"),
    ("qvmfw_a", "pvmfw_a"),
    ("qvmfw_b", "pvmfw_b"),
)

PABL_BOOT_META_OFFSET = 0x007FF000
PABL_BOOT_PAYLOAD_OFFSET = 0x00800000
PABL_BOOT_PAGE_SIZE = 4096
PABL_TRAILING_BOOT_MAGIC = 0x54424150  # 'PABT'
PABL_TRAILING_BOOT_VER = 1
PABL_TB_FLAG_ZERO_TRIMMED = 0x00000002
PABL_TB_FLAG_AVB_COMPACTED = 0x00000004
PABL_TB_FLAG_LOSSLESS_AVB = 0x00000008
AVB_FOOTER_SIZE = 64
AVB_GKI_MAX_EXTRA_SIZE = 0x10000
PABL_TB_MAX_VBMETA_SIZE = 0x00100000

NON_NOAVB_SPECS = {
    "sm8475/xiaomi-mayfly": "Xiaomi 12S (mayfly / 2206123SC / L3S) — 官方仅支持 AVB2 透传参考实现，不支持 NO_AVB 伪回锁！"
}

DEVICE_DISPLAY_NAMES = {
    "sm8750/lenovo-tb522": 'Lenovo Legion Tab Y900 13" (TB522FU / mojito)',
    "sm8750/xiaomi-haotian": "Xiaomi 15 Pro (haotian / O2)",
    "sm8750/xiaomi-dada": "Xiaomi 15 (dada / O3)",
    "sm8750/xiaomi-warsaw": "Redmi K90 Ultra (warsaw / M332BF) [非K100! 须3.0.302.0 ABL/XBL]",
    "sm8750/xiaomi-annibale": "Redmi K90 / POCO F8 Pro (annibale / P11)",
    "sm8475/xiaomi-mayfly": "Xiaomi 12S (mayfly / L3S) [不支持NO_AVB伪回锁]",
}


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def align_up(v: int, a: int) -> int:
    return (v + a - 1) & ~(a - 1)


def is_all_zero(buf: bytes) -> bool:
    return not any(buf)


def encode_gpt_name(name: str) -> bytes:
    raw = name.encode("utf-16le")
    if len(raw) > 72:
        raise ValueError(f"GPT partition name too long: {name!r}")
    return raw + b"\x00" * (72 - len(raw))


# ==============================================================================
# GPT4 Engine
# ==============================================================================
@dataclass
class GptEntry:
    index: int
    type_guid: bytes
    unique_guid: bytes
    first_lba: int
    last_lba: int
    attrs: int
    name_raw: bytes
    extra: bytes

    @property
    def name(self) -> str:
        return self.name_raw.decode("utf-16le", errors="replace").split("\x00", 1)[0]

    @property
    def is_empty(self) -> bool:
        return self.type_guid == b"\x00" * 16 and self.name == ""

    def rename(self, new_name: str) -> None:
        self.name_raw = encode_gpt_name(new_name)

    def copy(self) -> "GptEntry":
        return GptEntry(
            self.index, self.type_guid, self.unique_guid,
            self.first_lba, self.last_lba, self.attrs,
            self.name_raw, self.extra,
        )

    def to_bytes(self, entry_size: int) -> bytes:
        base = struct.pack(
            GPT_ENTRY_FMT,
            self.type_guid, self.unique_guid,
            self.first_lba, self.last_lba,
            self.attrs, self.name_raw,
        )
        if entry_size > GPT_ENTRY_MIN_SIZE:
            pad = self.extra[: entry_size - GPT_ENTRY_MIN_SIZE]
            if len(pad) < entry_size - GPT_ENTRY_MIN_SIZE:
                pad += b"\x00" * (entry_size - GPT_ENTRY_MIN_SIZE - len(pad))
            return base + pad
        return base[:entry_size]


@dataclass
class GptImage:
    kind: str
    sector_size: int
    pmbr_sector: bytes
    signature: bytes
    revision: int
    header_size: int
    header_crc32: int
    reserved: int
    current_lba: int
    backup_lba: int
    first_usable_lba: int
    last_usable_lba: int
    disk_guid: bytes
    part_entry_lba: int
    num_part_entries: int
    part_entry_size: int
    part_array_crc32: int
    header_tail: bytes
    entries: list[GptEntry]
    array_trailing_padding: bytes

    def clone(self) -> "GptImage":
        return GptImage(
            self.kind, self.sector_size, self.pmbr_sector, self.signature,
            self.revision, self.header_size, self.header_crc32, self.reserved,
            self.current_lba, self.backup_lba, self.first_usable_lba,
            self.last_usable_lba, self.disk_guid, self.part_entry_lba,
            self.num_part_entries, self.part_entry_size, self.part_array_crc32,
            self.header_tail, [e.copy() for e in self.entries],
            self.array_trailing_padding,
        )

    def find_entry(self, name: str) -> GptEntry | None:
        for e in self.entries:
            if not e.is_empty and e.name == name:
                return e
        return None

    def pack_entries(self) -> bytes:
        return b"".join(e.to_bytes(self.part_entry_size) for e in self.entries)

    def calc_part_array_crc32(self) -> int:
        return zlib.crc32(self.pack_entries()) & 0xFFFFFFFF

    def pack_header(self, crc_override: int | None = None) -> bytes:
        crc_val = self.header_crc32 if crc_override is None else crc_override
        hdr = struct.pack(
            GPT_HEADER_FMT,
            self.signature, self.revision, self.header_size, crc_val,
            self.reserved, self.current_lba, self.backup_lba,
            self.first_usable_lba, self.last_usable_lba, self.disk_guid,
            self.part_entry_lba, self.num_part_entries, self.part_entry_size,
            self.part_array_crc32,
        )
        full = hdr + self.header_tail
        if len(full) < self.header_size:
            full += b"\x00" * (self.header_size - len(full))
        return full[: self.header_size]

    def calc_header_crc32(self) -> int:
        return zlib.crc32(self.pack_header(crc_override=0)) & 0xFFFFFFFF

    def recompute_crcs(self) -> None:
        self.part_array_crc32 = self.calc_part_array_crc32()
        self.header_crc32 = self.calc_header_crc32()

    def serialize(self) -> bytes:
        hdr_sec = self.pack_header()
        if len(hdr_sec) < self.sector_size:
            hdr_sec += b"\x00" * (self.sector_size - len(hdr_sec))
        arr = self.pack_entries() + self.array_trailing_padding
        if self.kind == "main":
            pmbr = self.pmbr_sector
            if len(pmbr) < self.sector_size:
                pmbr += b"\x00" * (self.sector_size - len(pmbr))
            return pmbr[: self.sector_size] + hdr_sec[: self.sector_size] + arr
        return arr + hdr_sec[: self.sector_size]

    def build_backup_image(self) -> "GptImage":
        if self.kind == "backup":
            b = self.clone()
            b.recompute_crcs()
            return b
        arr_bytes_len = self.num_part_entries * self.part_entry_size
        if self.backup_lba > self.last_usable_lba + 1:
            arr_sectors = self.backup_lba - self.last_usable_lba - 1
        else:
            arr_sectors = (arr_bytes_len + self.sector_size - 1) // self.sector_size
        total_arr_bytes = arr_sectors * self.sector_size
        trailing_len = max(0, total_arr_bytes - arr_bytes_len)
        bak = self.clone()
        bak.kind = "backup"
        bak.pmbr_sector = b""
        bak.current_lba = self.backup_lba
        bak.backup_lba = self.current_lba
        bak.part_entry_lba = self.backup_lba - arr_sectors
        bak.array_trailing_padding = b"\x00" * trailing_len
        bak.recompute_crcs()
        return bak


def parse_gpt_bytes(data: bytes) -> GptImage:
    kind = None
    sec = 0
    for s in (4096, 512):
        if len(data) >= s * 3 and data[s : s + 8] == GPT_SIGNATURE:
            kind = "main"
            sec = s
            break
    if kind is None:
        for s in (4096, 512):
            if len(data) >= s * 2 and data[-s : -s + 8] == GPT_SIGNATURE:
                kind = "backup"
                sec = s
                break
    if kind is None:
        raise ValueError("无法在 GPT 镜像中找到 'EFI PART' 签名。")

    if kind == "main":
        pmbr = data[:sec]
        hdr_off = sec
        arr_off = sec * 2
        arr_end = len(data)
    else:
        pmbr = b""
        hdr_off = len(data) - sec
        arr_off = 0
        arr_end = hdr_off

    fields = struct.unpack(GPT_HEADER_FMT, data[hdr_off : hdr_off + GPT_HEADER_SIZE])
    (
        sig, rev, hsz, hcrc, rsv, cur_lba, bak_lba, first_lba, last_lba,
        disk_guid, pe_lba, num_pe, pe_sz, pa_crc,
    ) = fields
    if hsz < GPT_HEADER_SIZE or hsz > sec:
        raise ValueError(f"无效 GPT header_size={hsz}")
    if pe_sz < GPT_ENTRY_MIN_SIZE or pe_sz > 4096:
        raise ValueError(f"无效 GPT part_entry_size={pe_sz}")
    arr_len = num_pe * pe_sz
    if arr_off + arr_len > arr_end:
        raise ValueError("GPT 分区表数组被截断。")

    htail = data[hdr_off + GPT_HEADER_SIZE : hdr_off + hsz]
    arr_raw = data[arr_off : arr_off + arr_len]
    tpad = data[arr_off + arr_len : arr_end]

    entries: list[GptEntry] = []
    for i in range(num_pe):
        raw_e = arr_raw[i * pe_sz : (i + 1) * pe_sz]
        tg, ug, fl, ll, at, nr = struct.unpack(GPT_ENTRY_FMT, raw_e[:GPT_ENTRY_MIN_SIZE])
        entries.append(GptEntry(i, tg, ug, fl, ll, at, nr, raw_e[GPT_ENTRY_MIN_SIZE:]))

    return GptImage(
        kind, sec, pmbr, sig, rev, hsz, hcrc, rsv, cur_lba, bak_lba,
        first_lba, last_lba, disk_guid, pe_lba, num_pe, pe_sz, pa_crc,
        htail, entries, tpad,
    )


def detect_active_slot(gpt: GptImage) -> tuple[str, str]:
    ba = gpt.find_entry("boot_a")
    bb = gpt.find_entry("boot_b")
    a_act = bool(ba and (ba.attrs & PART_ATT_ACTIVE_MASK))
    b_act = bool(bb and (bb.attrs & PART_ATT_ACTIVE_MASK))
    if a_act and b_act:
        return "both", "attributes"
    if a_act:
        return "a", "attributes"
    if b_act:
        return "b", "attributes"
    a_guid = bool(ba and ba.type_guid != INACTIVE_TYPE_GUID)
    b_guid = bool(bb and bb.type_guid != INACTIVE_TYPE_GUID)
    if a_guid and not b_guid:
        return "a", "type_guid"
    if b_guid and not a_guid:
        return "b", "type_guid"
    if a_guid and b_guid:
        return "both", "type_guid"
    return "none", "none"


def classify_layout(gpt: GptImage) -> str:
    names = {e.name for e in gpt.entries if not e.is_empty}
    has_vb_a = "vbmeta_a" in names
    has_vb_b = "vbmeta_b" in names
    has_xb_a = "xbmeta_a" in names
    has_pv_a = "pvmfw_a" in names
    has_pv_b = "pvmfw_b" in names
    has_qv_a = "qvmfw_a" in names
    has_qv_b = "qvmfw_b" in names
    if has_vb_a and not has_xb_a and not has_qv_a and not has_qv_b:
        return "stock"
    if not has_vb_a and has_xb_a and has_vb_b and not has_pv_a and not has_pv_b and (has_qv_a == has_qv_b):
        return "noavb-rename"
    if not has_vb_a and not has_xb_a and has_vb_b:
        return "legacy-hole"
    return "other"


def has_mid_array_zero_hole(gpt: GptImage) -> int | None:
    first_empty = None
    for e in gpt.entries:
        if e.is_empty:
            if first_empty is None:
                first_empty = e.index
        elif first_empty is not None:
            return first_empty
    return None


def compact_entries(gpt: GptImage) -> None:
    non_empty = [e.copy() for e in gpt.entries if not e.is_empty]
    extra_len = max(0, gpt.part_entry_size - GPT_ENTRY_MIN_SIZE)
    compacted: list[GptEntry] = []
    for idx, e in enumerate(non_empty):
        e.index = idx
        compacted.append(e)
    for idx in range(len(non_empty), gpt.num_part_entries):
        compacted.append(
            GptEntry(idx, b"\x00" * 16, b"\x00" * 16, 0, 0, 0, b"\x00" * 72, b"\x00" * extra_len)
        )
    gpt.entries = compacted
    gpt.recompute_crcs()


def is_unexpanded_last_parti(e: GptEntry, gpt: GptImage) -> bool:
    return (
        e.name == "last_parti"
        and e.type_guid == b"\x00" * 16
        and e.first_lba == gpt.last_usable_lba + 1
        and e.last_lba == gpt.last_usable_lba
    )


def verify_gpt(gpt: GptImage, expect_layout: str = "any", expect_slot: str = "any") -> dict[str, Any]:
    errors: list[str] = []
    warnings: list[str] = []

    if gpt.kind == "main":
        if len(gpt.pmbr_sector) < 512 or gpt.pmbr_sector[510:512] != b"\x55\xAA":
            errors.append("Protective MBR 缺少 0x55AA 签名。")
        if gpt.current_lba != 1:
            errors.append(f"Main GPT current_lba={gpt.current_lba} != 1")
        if gpt.part_entry_lba != 2:
            errors.append(f"Main GPT part_entry_lba={gpt.part_entry_lba} != 2")
    else:
        if gpt.backup_lba != 1:
            errors.append(f"Backup GPT backup_lba={gpt.backup_lba} != 1")

    calc_pcrc = gpt.calc_part_array_crc32()
    calc_hcrc = gpt.calc_header_crc32()
    if gpt.part_array_crc32 != calc_pcrc:
        errors.append(f"分区数组 CRC32 不匹配: stored=0x{gpt.part_array_crc32:08x}, calc=0x{calc_pcrc:08x}")
    if gpt.header_crc32 != calc_hcrc:
        errors.append(f"GPT 头 CRC32 不匹配: stored=0x{gpt.header_crc32:08x}, calc=0x{calc_hcrc:08x}")
    if gpt.first_usable_lba > gpt.last_usable_lba:
        errors.append("无效可用 LBA 范围。")

    non_empty = [e for e in gpt.entries if not e.is_empty]
    seen: dict[str, int] = {}
    ranges: list[tuple[int, int, str]] = []
    for e in non_empty:
        if not e.name:
            errors.append(f"表项 {e.index} TypeGUID 非零但分区名为空。")
        elif e.name in seen:
            errors.append(f"重复分区名 '{e.name}'。")
        else:
            seen[e.name] = e.index
        if is_unexpanded_last_parti(e, gpt):
            warnings.append("存在未展开的产线占位分区 last_parti。")
            continue
        if e.first_lba > e.last_lba:
            errors.append(f"分区 '{e.name}' first_lba > last_lba。")
        if e.first_lba < gpt.first_usable_lba or e.last_lba > gpt.last_usable_lba:
            errors.append(f"分区 '{e.name}' LBA 超出可用范围。")
        ranges.append((e.first_lba, e.last_lba, e.name))

    ranges.sort()
    for i in range(1, len(ranges)):
        if ranges[i][0] <= ranges[i - 1][1]:
            errors.append(f"分区 LBA 重叠: {ranges[i - 1][2]} 与 {ranges[i][2]}")

    active_slot, active_src = detect_active_slot(gpt)
    ba = gpt.find_entry("boot_a")
    bb = gpt.find_entry("boot_b")
    if ba and bb:
        if active_slot == "a":
            if ba.type_guid == INACTIVE_TYPE_GUID:
                errors.append("活动槽为 a，但 boot_a 具有 INACTIVE TypeGUID。")
            if bb.type_guid != INACTIVE_TYPE_GUID:
                errors.append("活动槽为 a，但 boot_b 未标记 INACTIVE TypeGUID。")
        elif active_slot == "b":
            if bb.type_guid == INACTIVE_TYPE_GUID:
                errors.append("活动槽为 b，但 boot_b 具有 INACTIVE TypeGUID。")
            if ba.type_guid != INACTIVE_TYPE_GUID:
                errors.append("活动槽为 b，但 boot_a 未标记 INACTIVE TypeGUID。")
        elif active_slot == "both":
            errors.append("boot_a 与 boot_b 同时被标记为活动槽。")

    layout = classify_layout(gpt)
    hole_idx = has_mid_array_zero_hole(gpt)
    if hole_idx is not None:
        if layout == "noavb-rename":
            errors.append(f"noavb-rename 布局检测到中段空洞 (index={hole_idx})。")
        else:
            warnings.append(f"检测到中段空洞 (index={hole_idx})。")

    if layout == "noavb-rename":
        xb_a = gpt.find_entry("xbmeta_a")
        vb_b = gpt.find_entry("vbmeta_b")
        if xb_a is not None and xb_a.type_guid == VBMETA_ACTIVE_TYPE_GUID:
            errors.append("xbmeta_a 不可使用 VBMETA_ACTIVE_TYPE_GUID。")
        if vb_b is not None:
            if active_slot == "a" and vb_b.type_guid != INACTIVE_TYPE_GUID:
                errors.append("活动槽为 a，但 vbmeta_b 未设为 INACTIVE_TYPE_GUID。")
            elif active_slot == "b" and vb_b.type_guid == INACTIVE_TYPE_GUID:
                errors.append("活动槽为 b，但 vbmeta_b 为 INACTIVE_TYPE_GUID。")

    if expect_layout != "any" and layout != expect_layout:
        errors.append(f"布局不匹配: 实际={layout}, 期望={expect_layout}")
    if expect_slot != "any" and active_slot != expect_slot:
        errors.append(f"活动槽位不匹配: 实际={active_slot}, 期望={expect_slot}")

    return {
        "ok": len(errors) == 0,
        "kind": gpt.kind,
        "sector_size": gpt.sector_size,
        "layout": layout,
        "active_slot": active_slot,
        "active_slot_source": active_src,
        "part_count": len(non_empty),
        "errors": errors,
        "warnings": warnings,
    }


def apply_noavb_rename(gpt: GptImage) -> list[str]:
    if gpt.find_entry("vbmeta_b") is None:
        raise RuntimeError("LUN4 GPT 中缺少 vbmeta_b，无法执行零空洞更名。")
    if gpt.find_entry("vbmeta_a") is None and gpt.find_entry("xbmeta_a") is None:
        raise RuntimeError("LUN4 GPT 既无 vbmeta_a 也无 xbmeta_a（疑似旧版打洞布局），请先通过 pabld migrate-gpt --apply 迁移或恢复原厂 GPT。")

    renamed: list[str] = []
    for src, dst in NOAVB_RENAME_PAIRS:
        se = gpt.find_entry(src)
        de = gpt.find_entry(dst)
        if se is not None:
            if de is not None:
                raise RuntimeError(f"GPT 中同时存在 {src} 和 {dst}，已中止。")
            se.rename(dst)
            if dst == "xbmeta_a":
                se.type_guid = INACTIVE_TYPE_GUID
            renamed.append(f"{src}->{dst}")
        elif dst == "xbmeta_a" and de is not None:
            de.type_guid = INACTIVE_TYPE_GUID

    act_slot, _ = detect_active_slot(gpt)
    vb_b = gpt.find_entry("vbmeta_b")
    if vb_b is not None:
        if act_slot == "b":
            vb_b.type_guid = VBMETA_ACTIVE_TYPE_GUID
        elif act_slot == "a":
            vb_b.type_guid = INACTIVE_TYPE_GUID

    if has_mid_array_zero_hole(gpt) is not None:
        compact_entries(gpt)
    gpt.recompute_crcs()
    return renamed


def apply_noavb_restore(gpt: GptImage) -> list[str]:
    restored: list[str] = []
    for src, dst in NOAVB_RESTORE_PAIRS:
        se = gpt.find_entry(src)
        de = gpt.find_entry(dst)
        if se is not None:
            if de is not None:
                raise RuntimeError(f"GPT 中同时存在 {src} 和 {dst}，已中止还原。")
            se.rename(dst)
            restored.append(f"{src}->{dst}")

    act_slot, _ = detect_active_slot(gpt)
    vb_a = gpt.find_entry("vbmeta_a")
    vb_b = gpt.find_entry("vbmeta_b")
    if vb_a is not None and vb_b is not None:
        if act_slot == "a":
            vb_a.type_guid = VBMETA_ACTIVE_TYPE_GUID
            vb_b.type_guid = INACTIVE_TYPE_GUID
        elif act_slot == "b":
            vb_a.type_guid = INACTIVE_TYPE_GUID
            vb_b.type_guid = VBMETA_ACTIVE_TYPE_GUID
    gpt.recompute_crcs()
    return restored


def build_fastboot_both_bytes(gpt: GptImage) -> bytes:
    work = gpt.clone()
    compact_entries(work)
    arr_bytes = work.num_part_entries * work.part_entry_size
    sec = work.sector_size
    part_entry_arr_sz = max(((arr_bytes + sec - 1) // sec) * sec, 16384)
    pad = b"\x00" * (part_entry_arr_sz - arr_bytes)
    work.array_trailing_padding = pad
    work.recompute_crcs()

    arr_sectors = part_entry_arr_sz // sec
    bak = work.clone()
    bak.kind = "backup"
    bak.pmbr_sector = b""
    bak.current_lba = work.backup_lba
    bak.backup_lba = work.current_lba
    bak.part_entry_lba = work.backup_lba - arr_sectors
    bak.array_trailing_padding = pad
    bak.recompute_crcs()

    both = work.serialize() + bak.serialize()
    expected_sz = (3 * sec) + (2 * part_entry_arr_sz)
    if len(both) != expected_sz:
        raise RuntimeError(f"Fastboot_GPT_both4 尺寸异常: {len(both)} != {expected_sz}")
    return both


# ==============================================================================
# BootImg v0-v4, PABL-FB Verifier & Lossless TrailingBoot Packer
# ==============================================================================
def compute_boot_payload_end(hdr: bytes, total_size: int) -> tuple[int, int]:
    if len(hdr) < 4096 or total_size < 4096:
        raise ValueError("Boot 镜像头不足 4096 字节。")
    if hdr[:8] != b"ANDROID!":
        raise ValueError("缺少 ANDROID! 魔数。")
    ksz = struct.unpack_from("<I", hdr, 8)[0]
    ver = struct.unpack_from("<I", hdr, 40)[0]
    if ver > 4:
        raise ValueError(f"不支持的 BootImg header_version: {ver}")
    if ver <= 2:
        rsz = struct.unpack_from("<I", hdr, 16)[0]
        ssz = struct.unpack_from("<I", hdr, 24)[0]
        pg = struct.unpack_from("<I", hdr, 36)[0]
        if pg < 2048 or pg > 65536 or (pg & (pg - 1)) != 0 or ksz == 0:
            raise ValueError("无效的 v0-v2 BootImg 头。")
        total = pg + align_up(ksz, pg) + align_up(rsz, pg) + align_up(ssz, pg)
        if ver >= 1:
            total += align_up(struct.unpack_from("<I", hdr, 1632)[0], pg)
        if ver == 2:
            total += align_up(struct.unpack_from("<I", hdr, 1648)[0], pg)
    else:
        rsz = struct.unpack_from("<I", hdr, 12)[0]
        hsz = struct.unpack_from("<I", hdr, 20)[0]
        if ksz == 0:
            raise ValueError("BootImg v3/v4 kernel_size 为 0。")
        total = 4096 + align_up(ksz, 4096) + align_up(rsz, 4096)
        if ver == 4:
            if hsz < 1584:
                raise ValueError(f"无效的 v4 header_size: {hsz}")
            total += align_up(struct.unpack_from("<I", hdr, 1580)[0], 4096)
    if total > total_size:
        raise ValueError(f"Boot 镜像被截断: 需要 0x{total:x}, 实际 0x{total_size:x}")
    return total, ver


def extract_cmdline_device(hdr: bytes) -> tuple[str, list[str]]:
    if len(hdr) < 4096 or hdr[:8] != b"ANDROID!":
        raise ValueError("无效 BootImg 头。")
    ver = struct.unpack_from("<I", hdr, 40)[0]
    if ver not in (3, 4):
        raise ValueError(f"PABL-FB 需要 BootImg v3/v4（当前 v{ver}）。")
    raw_cmd = hdr[44 : 44 + 1536].split(b"\x00", 1)[0].decode("ascii", errors="ignore")
    dev_spec = ""
    aliases: list[str] = []
    for tok in raw_cmd.split():
        if tok.startswith("pabl_fb.device="):
            v = tok[len("pabl_fb.device=") :]
            if not v:
                raise ValueError("pabl_fb.device 为空。")
            if dev_spec and dev_spec.lower() != v.lower():
                raise ValueError("pabl_fb.device 存在冲突定义。")
            dev_spec = v
        elif tok.startswith("pabl_fb.aliases="):
            for part in tok[len("pabl_fb.aliases=") :].split(","):
                dec = part.replace("%20", " ")
                if dec and dec not in aliases:
                    aliases.append(dec)
    if not dev_spec:
        raise ValueError("镜像缺少 pabl_fb.device= 设备标识。")
    return dev_spec, aliases


def verify_uefi_kernel_magic(img_bytes: bytes, ksz: int) -> None:
    if 4096 + ksz > len(img_bytes) or ksz < 18:
        raise ValueError("UEFI 内核载荷越界或过小。")
    kbuf = img_bytes[4096 : 4096 + ksz]
    if kbuf[:3] == b"\x1f\x8b\x08":
        try:
            probe = gzip.decompress(kbuf)[:256]
        except Exception as exc:
            raise ValueError(f"GZip UEFI 载荷损坏: {exc}") from exc
    else:
        probe = kbuf[:256]
    if len(probe) < 0xA0:
        raise ValueError("解压后 UEFI 载荷过小。")
    if probe[0x38:0x3C] != b"ARMd":
        raise ValueError("缺少 BootShim ARM64 魔数 ARMd (+0x38)。")
    if probe[0x98:0x9C] != b"_FVH":
        raise ValueError("缺少 UEFI _FVH 固件卷魔数 (+0x98)。")


def validate_front_pabl(img_path: Path, expected_device: str, expected_sha256: str) -> dict[str, Any]:
    data = img_path.read_bytes()
    actual_sha = sha256_bytes(data)
    if expected_sha256 and actual_sha.lower() != expected_sha256.lower():
        return {"ok": False, "error": f"固件 SHA-256 校验失败！期望={expected_sha256}，实际={actual_sha}"}
    try:
        pure_end, ver = compute_boot_payload_end(data[:4096], len(data))
        if ver not in (3, 4):
            raise ValueError("PABL-FB 镜像必须是 BootImg v3/v4。")
        ksz = struct.unpack_from("<I", data, 8)[0]
        rsz = struct.unpack_from("<I", data, 12)[0]
        if ksz == 0 or rsz != 0:
            raise ValueError(f"PABL-FB 布局无效 (ksz={ksz}, rsz={rsz})。")
        if pure_end > PABL_BOOT_META_OFFSET:
            raise ValueError("PABL-FB 体积超过前段上限 0x7FF000。")
        if len(data) > pure_end and not is_all_zero(data[pure_end:]):
            raise ValueError("PABL-FB 有效载荷之后存在非零残留数据。")
        dev_spec, aliases = extract_cmdline_device(data[:4096])
        verify_uefi_kernel_magic(data, ksz)
        if expected_device and dev_spec.lower() != expected_device.lower():
            raise ValueError(f"固件机型标识不匹配！固件={dev_spec}，目标={expected_device}（已强制拦截，防止刷错变砖）")
        return {
            "ok": True,
            "device_spec": dev_spec,
            "aliases": aliases,
            "header_version": ver,
            "pure_payload_end": pure_end,
            "sha256": actual_sha,
        }
    except Exception as exc:
        return {"ok": False, "error": str(exc)}


def verify_pabt_file(f: io.BufferedReader, file_size: int) -> dict[str, Any]:
    if file_size < PABL_BOOT_PAYLOAD_OFFSET + 4096:
        raise ValueError("分区镜像小于 8MiB。")
    f.seek(PABL_BOOT_META_OFFSET)
    meta_blk = f.read(4096)
    if len(meta_blk) != 4096:
        raise ValueError("读取 PABT 元数据失败。")
    (
        magic, ver, hsz, poff, psz, hdr_ver, flags, pcrc, oisz, ovbo, opsz, mcrc,
    ) = struct.unpack_from("<IHHQQIIIQQQI", meta_blk, 0)
    if magic != PABL_TRAILING_BOOT_MAGIC or ver != PABL_TRAILING_BOOT_VER or hsz != 64:
        raise ValueError("未检测到有效 PABT 元数据。")
    calc_mcrc = zlib.crc32(meta_blk[:60]) & 0xFFFFFFFF
    if calc_mcrc != mcrc:
        raise ValueError(f"PABT 元数据 CRC32 不匹配 (got 0x{calc_mcrc:08x}, exp 0x{mcrc:08x})")
    if poff != PABL_BOOT_PAYLOAD_OFFSET or psz < 4096 or poff + psz > file_size:
        raise ValueError("PABT 载荷偏移或长度越界。")

    f.seek(poff)
    rem = psz
    calc_pcrc = 0
    while rem > 0:
        chunk = f.read(min(65536, rem))
        if not chunk:
            raise ValueError("读取尾随内核载荷失败。")
        calc_pcrc = zlib.crc32(chunk, calc_pcrc) & 0xFFFFFFFF
        rem -= len(chunk)
    if calc_pcrc != pcrc:
        raise ValueError(f"尾随内核 CRC32 校验失败 (got 0x{calc_pcrc:08x}, exp 0x{pcrc:08x})")
    return {
        "payload_size": psz,
        "header_version": hdr_ver,
        "flags": flags,
        "payload_crc32": pcrc,
        "orig_image_size": oisz,
        "orig_vbmeta_offset": ovbo,
        "orig_partition_size": opsz,
    }


def is_stream_region_zero(f: io.BufferedReader, offset: int, length: int) -> bool:
    f.seek(offset)
    rem = length
    while rem > 0:
        chunk = f.read(min(65536, rem))
        if len(chunk) == 0:
            return False
        if any(chunk):
            return False
        rem -= len(chunk)
    return True


def inspect_boot_image(path: Path) -> dict[str, Any]:
    try:
        fsz = path.stat().st_size
        with path.open("rb") as f:
            hdr = f.read(4096)
            pure_end, ver = compute_boot_payload_end(hdr, fsz)
            is_pabl = False
            front_dev = ""
            try:
                front_dev, _ = extract_cmdline_device(hdr)
                is_pabl = True
            except Exception:
                pass
            has_pabt = False
            try:
                verify_pabt_file(f, fsz)
                has_pabt = True
            except Exception:
                pass
            has_avb = False
            if fsz >= pure_end + AVB_FOOTER_SIZE:
                f.seek(fsz - AVB_FOOTER_SIZE)
                if f.read(4) == b"AVBf":
                    has_avb = True
        summary = (
            f"已安装 PABL-FB ({front_dev}), TrailingBoot={'有效' if has_pabt else '缺失'}"
            if is_pabl
            else f"Android BootImg v{ver} (payload=0x{pure_end:x}, AVB={'有' if has_avb else '无'})"
        )
        return {
            "ok": True,
            "is_pabl_front": is_pabl,
            "front_device_spec": front_dev,
            "has_valid_pabt": has_pabt,
            "has_avb_footer": has_avb,
            "partition_size": fsz,
            "header_version": ver,
            "pure_payload_end": pure_end,
            "summary": summary,
        }
    except Exception as exc:
        return {"ok": False, "error": str(exc)}


def reconstruct_stock_boot_sha256(packed_path: Path) -> str:
    fsz = packed_path.stat().st_size
    with packed_path.open("rb") as f:
        meta = verify_pabt_file(f, fsz)
        flags = meta["flags"]
        if (flags & (PABL_TB_FLAG_LOSSLESS_AVB | PABL_TB_FLAG_AVB_COMPACTED)) != (
            PABL_TB_FLAG_LOSSLESS_AVB | PABL_TB_FLAG_AVB_COMPACTED
        ):
            raise ValueError("非无损 AVB 尾随镜像。")
        oisz = meta["orig_image_size"]
        ovbo = meta["orig_vbmeta_offset"]
        opsz = meta["orig_partition_size"]
        vb_sz = meta["payload_size"] - oisz - AVB_FOOTER_SIZE
        footer_start = opsz - AVB_FOOTER_SIZE

        h = hashlib.sha256()
        zbuf = b"\x00" * 65536

        f.seek(PABL_BOOT_PAYLOAD_OFFSET)
        rem = oisz
        while rem > 0:
            chunk = f.read(min(65536, rem))
            h.update(chunk)
            rem -= len(chunk)

        rem = ovbo - oisz
        while rem > 0:
            n = min(65536, rem)
            h.update(zbuf[:n])
            rem -= n

        f.seek(PABL_BOOT_PAYLOAD_OFFSET + oisz)
        h.update(f.read(vb_sz))

        rem = footer_start - (ovbo + vb_sz)
        while rem > 0:
            n = min(65536, rem)
            h.update(zbuf[:n])
            rem -= n

        f.seek(PABL_BOOT_PAYLOAD_OFFSET + oisz + vb_sz)
        footer = bytearray(f.read(AVB_FOOTER_SIZE))
        struct.pack_into(">QQ", footer, 12, oisz, ovbo)
        h.update(footer)
        return h.hexdigest()


def pack_lossless_trailing_boot(
    pabl_path: Path, stock_path: Path, out_path: Path, target_bytes: int, allow_non_avb: bool
) -> dict[str, Any]:
    try:
        front_buf = pabl_path.read_bytes()
        front_pure_end, _ = compute_boot_payload_end(front_buf[:4096], len(front_buf))
        if align_up(front_pure_end, PABL_BOOT_PAGE_SIZE) > PABL_BOOT_META_OFFSET:
            return {"ok": False, "error": "PABL-FB 体积超过 0x7FF000。"}

        stock_sha = sha256_file(stock_path)
        stock_sz = stock_path.stat().st_size
        if target_bytes < stock_sz:
            return {"ok": False, "error": "目标分区尺寸小于备份 boot 尺寸。"}

        with stock_path.open("rb") as sfs:
            shdr = sfs.read(4096)
            stock_pure_end, stock_ver = compute_boot_payload_end(shdr, stock_sz)

            has_lossless_avb = False
            orig_img_sz = 0
            orig_vb_off = 0
            vb_sz = 0
            rewritten_footer = b""

            if stock_sz >= stock_pure_end + AVB_FOOTER_SIZE:
                sfs.seek(stock_sz - AVB_FOOTER_SIZE)
                footer = sfs.read(AVB_FOOTER_SIZE)
                if footer[:4] == b"AVBf":
                    vmaj = struct.unpack_from(">I", footer, 4)[0]
                    osz, vbo, vbs = struct.unpack_from(">QQQ", footer, 12)
                    fstart = stock_sz - AVB_FOOTER_SIZE
                    if (
                        vmaj != 1 or osz < stock_pure_end or vbo < osz
                        or vbs < 256 or vbs > PABL_TB_MAX_VBMETA_SIZE
                        or vbo > fstart or vbs > (fstart - vbo)
                    ):
                        return {"ok": False, "error": "原厂 boot 的 AVB Footer 元数据无效。"}
                    if osz > stock_pure_end:
                        gap = osz - stock_pure_end
                        if gap > AVB_GKI_MAX_EXTRA_SIZE or (gap & 0xFFF) != 0:
                            return {"ok": False, "error": "原厂 boot 存在非预期 pre-AVB 间隙。"}
                    if not is_stream_region_zero(sfs, osz, vbo - osz) or not is_stream_region_zero(
                        sfs, vbo + vbs, fstart - (vbo + vbs)
                    ):
                        return {"ok": False, "error": "原厂 boot 在 payload/vbmeta/footer 之间存在非零未知数据。"}
                    sfs.seek(vbo)
                    if sfs.read(4) != b"AVB0":
                        return {"ok": False, "error": "原厂 boot 的 VBMeta 缺少 AVB0 魔数。"}
                    has_lossless_avb = True
                    orig_img_sz = osz
                    orig_vb_off = vbo
                    vb_sz = vbs
                    rf = bytearray(footer)
                    struct.pack_into(">QQ", rf, 12, orig_img_sz, orig_img_sz)
                    rewritten_footer = bytes(rf)

            if not has_lossless_avb and not allow_non_avb:
                return {"ok": False, "error": "NON_AVB_BOOT"}

            stored_sz = (orig_img_sz + vb_sz + AVB_FOOTER_SIZE) if has_lossless_avb else stock_pure_end
            aligned_stored = align_up(stored_sz, PABL_BOOT_PAGE_SIZE)
            if PABL_BOOT_PAYLOAD_OFFSET + aligned_stored > target_bytes:
                return {"ok": False, "error": "打包后的尾随内核超出 boot 分区总容量。"}

            with out_path.open("wb") as ofs:
                ofs.truncate(target_bytes)
                ofs.seek(0)
                ofs.write(front_buf[:front_pure_end])

                payload_crc = 0
                ofs.seek(PABL_BOOT_PAYLOAD_OFFSET)
                if has_lossless_avb:
                    sfs.seek(0)
                    rem = orig_img_sz
                    while rem > 0:
                        chunk = sfs.read(min(65536, rem))
                        payload_crc = zlib.crc32(chunk, payload_crc) & 0xFFFFFFFF
                        ofs.write(chunk)
                        rem -= len(chunk)
                    sfs.seek(orig_vb_off)
                    vb_bytes = sfs.read(vb_sz)
                    payload_crc = zlib.crc32(vb_bytes, payload_crc) & 0xFFFFFFFF
                    ofs.write(vb_bytes)
                    payload_crc = zlib.crc32(rewritten_footer, payload_crc) & 0xFFFFFFFF
                    ofs.write(rewritten_footer)
                else:
                    sfs.seek(0)
                    rem = stock_pure_end
                    while rem > 0:
                        chunk = sfs.read(min(65536, rem))
                        payload_crc = zlib.crc32(chunk, payload_crc) & 0xFFFFFFFF
                        ofs.write(chunk)
                        rem -= len(chunk)

                flags = (
                    (PABL_TB_FLAG_AVB_COMPACTED | PABL_TB_FLAG_ZERO_TRIMMED | PABL_TB_FLAG_LOSSLESS_AVB)
                    if has_lossless_avb
                    else (PABL_TB_FLAG_ZERO_TRIMMED if stock_sz > stock_pure_end else 0)
                )
                meta_head = struct.pack(
                    "<IHHQQIIIQQQ",
                    PABL_TRAILING_BOOT_MAGIC,
                    PABL_TRAILING_BOOT_VER,
                    64,
                    PABL_BOOT_PAYLOAD_OFFSET,
                    stored_sz,
                    stock_ver,
                    flags,
                    payload_crc,
                    orig_img_sz if has_lossless_avb else 0,
                    orig_vb_off if has_lossless_avb else 0,
                    stock_sz if has_lossless_avb else 0,
                )
                meta_crc = zlib.crc32(meta_head) & 0xFFFFFFFF
                meta_blk = meta_head + struct.pack("<I", meta_crc) + b"\x00" * (4096 - 64)
                ofs.seek(PABL_BOOT_META_OFFSET)
                ofs.write(meta_blk)
                ofs.flush()

        if has_lossless_avb:
            recon_sha = reconstruct_stock_boot_sha256(out_path)
            if recon_sha.lower() != stock_sha.lower():
                return {"ok": False, "error": f"无损回溯重建 SHA-256 不一致！stock={stock_sha}, recon={recon_sha}"}
            mode_used = "LOSSLESS_V2 (含无损 AVB 还原校验)"
        else:
            with out_path.open("rb") as vfs:
                verify_pabt_file(vfs, target_bytes)
            recon_sha = ""
            mode_used = "STANDARD_NON_AVB (无 AVB Footer 内核)"

        return {
            "ok": True,
            "mode_used": mode_used,
            "output_sha256": sha256_file(out_path),
            "reconstructed_sha256": recon_sha,
            "output_size": target_bytes,
        }
    except Exception as exc:
        return {"ok": False, "error": str(exc)}


def update_front_pabl_only(current_boot: Path, new_pabl: Path, out_path: Path) -> dict[str, Any]:
    try:
        front_buf = new_pabl.read_bytes()
        front_pure_end, _ = compute_boot_payload_end(front_buf[:4096], len(front_buf))
        if align_up(front_pure_end, PABL_BOOT_PAGE_SIZE) > PABL_BOOT_META_OFFSET:
            return {"ok": False, "error": "新 PABL-FB 镜像超过 0x7FF000。"}
        cur_bytes = bytearray(current_boot.read_bytes())
        cur_bytes[:PABL_BOOT_META_OFFSET] = b"\x00" * PABL_BOOT_META_OFFSET
        cur_bytes[:front_pure_end] = front_buf[:front_pure_end]
        out_path.write_bytes(cur_bytes)
        with out_path.open("rb") as vfs:
            verify_pabt_file(vfs, len(cur_bytes))
        return {
            "ok": True,
            "mode_used": "FRONT_UPGRADE_ONLY (仅更新前段 PABL-FB，完整保留原尾随内核)",
            "output_sha256": sha256_file(out_path),
            "reconstructed_sha256": "",
            "output_size": len(cur_bytes),
        }
    except Exception as exc:
        return {"ok": False, "error": str(exc)}


# ==============================================================================
# CLI Subcommands (JSON output for clean shell consumption)
# ==============================================================================
def cmd_parse_gpt_header(args: argparse.Namespace) -> int:
    raw = Path(args.file).read_bytes()
    sec = args.sector_size
    if args.backup:
        if raw[:8] != GPT_SIGNATURE:
            print(json.dumps({"ok": False, "error": "备 GPT 头缺少 EFI PART 签名"}))
            return 1
        pe_lba = struct.unpack_from("<Q", raw, 72)[0]
        print(json.dumps({"ok": True, "part_entry_lba": pe_lba}))
        return 0
    if raw[sec : sec + 8] != GPT_SIGNATURE:
        print(json.dumps({"ok": False, "error": "主 GPT LBA1 缺少 EFI PART 签名"}))
        return 1
    backup_lba = struct.unpack_from("<Q", raw, sec + 32)[0]
    num_pe, pe_sz = struct.unpack_from("<II", raw, sec + 80)
    arr_sectors = (num_pe * pe_sz + sec - 1) // sec
    print(json.dumps({
        "ok": True,
        "backup_lba": backup_lba,
        "num_part_entries": num_pe,
        "part_entry_size": pe_sz,
        "main_sectors": 2 + arr_sectors,
    }))
    return 0


def cmd_process_live_gpt(args: argparse.Namespace) -> int:
    try:
        raw_main = Path(args.main).read_bytes()
        raw_bak = Path(args.backup).read_bytes()
        main_gpt = parse_gpt_bytes(raw_main)
        bak_gpt = parse_gpt_bytes(raw_bak)
        vm = verify_gpt(main_gpt)
        vb = verify_gpt(bak_gpt)
        if not vm["ok"] or not vb["ok"]:
            errs = list(vm["errors"]) + [f"backup: {e}" for e in vb["errors"]]
            print(json.dumps({"ok": False, "error": "真机当前 LUN4 GPT 自检未通过: " + "; ".join(errs)}))
            return 0
        if main_gpt.pack_entries() != bak_gpt.pack_entries():
            print(json.dumps({"ok": False, "error": "真机当前 LUN4 主 GPT 与备 GPT 分区数组不一致！"}))
            return 0

        act_slot = vm["active_slot"]
        if act_slot not in ("a", "b"):
            print(json.dumps({"ok": False, "error": f"不支持的活动槽位: {act_slot}"}))
            return 0

        out_dir = Path(args.out_dir)
        out_dir.mkdir(parents=True, exist_ok=True)
        slot_tag = act_slot.upper()

        stock_gpt = main_gpt.clone()
        if vm["layout"] == "noavb-rename":
            apply_noavb_restore(stock_gpt)
        stock_fb_path = ""
        if classify_layout(stock_gpt) == "stock":
            p = out_dir / f"Stock_GPT_both4_{slot_tag}.bin"
            p.write_bytes(build_fastboot_both_bytes(stock_gpt))
            stock_fb_path = str(p)

        work = main_gpt.clone()
        if args.mode == "noavb-rename":
            renamed = [] if vm["layout"] == "noavb-rename" else apply_noavb_rename(work)
            expect_layout = "noavb-rename"
        elif args.mode == "restore":
            renamed = [] if vm["layout"] == "stock" else apply_noavb_restore(work)
            expect_layout = "stock"
        else:
            raise ValueError(f"Unsupported mode: {args.mode}")

        work.recompute_crcs()
        out_main_bytes = work.serialize()
        check_main = parse_gpt_bytes(out_main_bytes)
        v_out_main = verify_gpt(check_main, expect_layout=expect_layout, expect_slot=act_slot)
        if not v_out_main["ok"]:
            print(json.dumps({"ok": False, "error": "目标主 GPT 自检失败: " + "; ".join(v_out_main["errors"])}))
            return 0

        out_bak_gpt = check_main.build_backup_image()
        out_bak_bytes = out_bak_gpt.serialize()
        v_out_bak = verify_gpt(parse_gpt_bytes(out_bak_bytes), expect_layout=expect_layout, expect_slot=act_slot)
        if not v_out_bak["ok"]:
            print(json.dumps({"ok": False, "error": "目标备 GPT 自检失败: " + "; ".join(v_out_bak["errors"])}))
            return 0

        main_out_path = out_dir / f"gpt_main4_{args.mode}_{slot_tag}.bin"
        bak_out_path = out_dir / f"gpt_backup4_{args.mode}_{slot_tag}.bin"
        fb_out_path = out_dir / f"Fastboot_GPT_both4_{args.mode}_{slot_tag}.bin"
        main_out_path.write_bytes(out_main_bytes)
        bak_out_path.write_bytes(out_bak_bytes)
        fb_out_path.write_bytes(build_fastboot_both_bytes(check_main))

        print(json.dumps({
            "ok": True,
            "live_layout": vm["layout"],
            "target_layout": v_out_main["layout"],
            "active_slot": act_slot,
            "active_slot_source": vm["active_slot_source"],
            "sector_size": main_gpt.sector_size,
            "part_count": vm["part_count"],
            "changed": out_main_bytes != raw_main,
            "renamed_summary": ", ".join(renamed) if renamed else "none",
            "backup_part_entry_lba": out_bak_gpt.part_entry_lba,
            "backup_header_lba": out_bak_gpt.current_lba,
            "primary_target_path": str(main_out_path),
            "backup_target_path": str(bak_out_path),
            "primary_target_sha256": sha256_bytes(out_main_bytes),
            "backup_target_sha256": sha256_bytes(out_bak_bytes),
            "fastboot_both_target_path": str(fb_out_path),
            "fastboot_both_stock_path": stock_fb_path,
        }))
        return 0
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}))
        return 0


def switch_active_slot(gpt: GptImage, target_slot: str) -> None:
    if target_slot not in ("a", "b"):
        raise ValueError(f"Unsupported target_slot: {target_slot}")
    current_slot, current_src = detect_active_slot(gpt)
    if current_slot not in ("a", "b"):
        raise ValueError(f"无法识别输入 GPT 的当前活动槽位: {current_slot}")
    other_slot = "b" if target_slot == "a" else "a"

    if target_slot != current_slot:
        by_name = {e.name: e for e in gpt.entries if not e.is_empty}
        seen: set[str] = set()
        for name in list(by_name.keys()):
            if name.endswith("_a") or name.endswith("_b"):
                base = name[:-2]
                if base not in seen:
                    seen.add(base)
                    ea = by_name.get(f"{base}_a")
                    eb = by_name.get(f"{base}_b")
                    if ea is not None and eb is not None:
                        ea.type_guid, eb.type_guid = eb.type_guid, ea.type_guid

    vb_a = gpt.find_entry("vbmeta_a")
    xb_a = gpt.find_entry("xbmeta_a")
    vb_b = gpt.find_entry("vbmeta_b")
    if vb_a is None and vb_b is not None:
        vb_b.type_guid = VBMETA_ACTIVE_TYPE_GUID if target_slot == "b" else INACTIVE_TYPE_GUID
    if xb_a is not None:
        xb_a.type_guid = INACTIVE_TYPE_GUID

    if target_slot == current_slot and current_src == "attributes":
        return

    ab_mask = 0xFF << 48
    active_boot_bits = (3 << 48) | (1 << 50) | (6 << 51) | (1 << 54)
    inactive_boot_bits = (2 << 48) | (6 << 51) | (1 << 54)
    active_other_bits = (3 << 48) | (1 << 50) | (7 << 51) | (1 << 54)
    inactive_other_bits = (2 << 48) | (7 << 51) | (1 << 54)

    for e in gpt.entries:
        if e.is_empty:
            continue
        if e.name == f"boot_{target_slot}":
            e.attrs = (e.attrs & ~ab_mask) | active_boot_bits
        elif e.name == f"boot_{other_slot}":
            e.attrs = (e.attrs & ~ab_mask) | inactive_boot_bits
        elif e.name.endswith(f"_{target_slot}"):
            e.attrs = (e.attrs & ~ab_mask) | active_other_bits
        elif e.name.endswith(f"_{other_slot}"):
            e.attrs = (e.attrs & ~ab_mask) | inactive_other_bits


def cmd_patch_fastboot_gpt(args: argparse.Namespace) -> int:
    try:
        raw_main = Path(args.main).read_bytes()
        main_gpt = parse_gpt_bytes(raw_main)
        vm = verify_gpt(main_gpt)
        if not vm["ok"]:
            print(json.dumps({"ok": False, "error": "输入 gpt_main4 自检失败: " + "; ".join(vm["errors"])}))
            return 0
        target_slot = args.expect_slot if (args.expect_slot and args.expect_slot != "any") else vm["active_slot"]
        if target_slot not in ("a", "b"):
            print(json.dumps({"ok": False, "error": f"无法确定目标活动槽位: {target_slot}"}))
            return 0

        out_dir = Path(args.out_dir)
        out_dir.mkdir(parents=True, exist_ok=True)
        slot_tag = target_slot.upper()

        stock_work = main_gpt.clone()
        switch_active_slot(stock_work, target_slot)
        if classify_layout(stock_work) == "noavb-rename":
            apply_noavb_restore(stock_work)
        stock_work.recompute_crcs()
        stock_fb_path = ""
        if classify_layout(stock_work) == "stock":
            sp = out_dir / f"Stock_GPT_both4_{slot_tag}.bin"
            sp.write_bytes(build_fastboot_both_bytes(stock_work))
            stock_fb_path = str(sp)

        work = main_gpt.clone()
        switch_active_slot(work, target_slot)
        renamed = apply_noavb_restore(work) if args.mode == "restore" else apply_noavb_rename(work)
        expect_layout = "stock" if args.mode == "restore" else "noavb-rename"
        work.recompute_crcs()
        out_main_bytes = work.serialize()
        check_main = parse_gpt_bytes(out_main_bytes)
        v_out = verify_gpt(check_main, expect_layout=expect_layout, expect_slot=target_slot)
        if not v_out["ok"]:
            print(json.dumps({"ok": False, "error": "修补后 GPT 自检失败: " + "; ".join(v_out["errors"])}))
            return 0

        fb_bytes = build_fastboot_both_bytes(check_main)
        fb_path = out_dir / f"Fastboot_GPT_both4_{args.mode}_{slot_tag}.bin"
        fb_path.write_bytes(fb_bytes)
        print(json.dumps({
            "ok": True,
            "active_slot": target_slot,
            "renamed_summary": ", ".join(renamed) if renamed else "none",
            "fastboot_both_target_path": str(fb_path),
            "fastboot_both_stock_path": stock_fb_path,
            "sha256": sha256_bytes(fb_bytes),
        }))
        return 0
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}))
        return 0


def cmd_manifest_devices(args: argparse.Namespace) -> int:
    data = json.loads(Path(args.manifest).read_text(encoding="utf-8"))
    devices_out = []
    for spec in sorted(data.get("devices", {}).keys()):
        if spec in NON_NOAVB_SPECS:
            continue
        info = data["devices"][spec]
        devices_out.append({
            "spec": spec,
            "display": DEVICE_DISPLAY_NAMES.get(spec, f"{spec} ({' / '.join(info.get('aliases', []))})"),
            "version": info.get("version", data.get("version", "")),
            "imgUrl": info.get("imgUrl", ""),
            "sha256": info.get("sha256", ""),
            "aliases": info.get("aliases", []),
        })
    print(json.dumps({
        "version": data.get("version", ""),
        "zipUrl": data.get("zipUrl", ""),
        "devices": devices_out,
    }, ensure_ascii=False))
    return 0


def cmd_match_device(args: argparse.Namespace) -> int:
    data = json.loads(Path(args.manifest).read_text(encoding="utf-8"))
    cands = [c.strip() for c in args.candidates if c.strip()]
    mayfly_aliases = {"mayfly", "2206123sc", "l3s", "xiaomi 12s", "xiaomi-mayfly", "sm8475/xiaomi-mayfly"}
    for c in cands:
        if c.lower() in mayfly_aliases:
            print(json.dumps({"status": "NON_NOAVB", "spec": "sm8475/xiaomi-mayfly", "matched": c}, ensure_ascii=False))
            return 0
    for spec in sorted(data.get("devices", {}).keys()):
        if spec in NON_NOAVB_SPECS:
            continue
        info = data["devices"][spec]
        tokens = {spec.lower(), spec.split("/")[-1].lower()} | {a.lower() for a in info.get("aliases", [])}
        for c in cands:
            if c.lower() in tokens:
                print(json.dumps({
                    "status": "SUPPORTED",
                    "spec": spec,
                    "display": DEVICE_DISPLAY_NAMES.get(spec, spec),
                    "version": info.get("version", data.get("version", "")),
                    "imgUrl": info.get("imgUrl", ""),
                    "sha256": info.get("sha256", ""),
                    "matched": c,
                }, ensure_ascii=False))
                return 0
    print(json.dumps({"status": "UNSUPPORTED", "spec": "", "matched": ""}, ensure_ascii=False))
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="PABL-FB Auto-Relock cross-platform binary engine")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_hdr = sub.add_parser("parse-gpt-header")
    p_hdr.add_argument("file")
    p_hdr.add_argument("--sector-size", type=int, default=4096)
    p_hdr.add_argument("--backup", action="store_true")
    p_hdr.set_defaults(func=cmd_parse_gpt_header)

    p_live = sub.add_parser("process-live-gpt")
    p_live.add_argument("--main", required=True)
    p_live.add_argument("--backup", required=True)
    p_live.add_argument("--out-dir", required=True)
    p_live.add_argument("--mode", choices=("noavb-rename", "restore"), required=True)
    p_live.set_defaults(func=cmd_process_live_gpt)

    p_fb = sub.add_parser("patch-fastboot-gpt")
    p_fb.add_argument("--main", required=True)
    p_fb.add_argument("--out-dir", required=True)
    p_fb.add_argument("--mode", choices=("noavb-rename", "restore"), default="noavb-rename")
    p_fb.add_argument("--expect-slot", default="any")
    p_fb.set_defaults(func=cmd_patch_fastboot_gpt)

    p_val = sub.add_parser("validate-pabl")
    p_val.add_argument("file")
    p_val.add_argument("--expected-device", default="")
    p_val.add_argument("--expected-sha256", default="")
    p_val.set_defaults(func=lambda a: (print(json.dumps(validate_front_pabl(Path(a.file), a.expected_device, a.expected_sha256), ensure_ascii=False)) or 0))

    p_insp = sub.add_parser("inspect-boot")
    p_insp.add_argument("file")
    p_insp.set_defaults(func=lambda a: (print(json.dumps(inspect_boot_image(Path(a.file)), ensure_ascii=False)) or 0))

    p_pack = sub.add_parser("pack-trailing")
    p_pack.add_argument("--pabl", required=True)
    p_pack.add_argument("--stock", required=True)
    p_pack.add_argument("--out", required=True)
    p_pack.add_argument("--target-bytes", type=int, required=True)
    p_pack.add_argument("--allow-non-avb", action="store_true")
    p_pack.set_defaults(func=lambda a: (print(json.dumps(pack_lossless_trailing_boot(Path(a.pabl), Path(a.stock), Path(a.out), a.target_bytes, a.allow_non_avb), ensure_ascii=False)) or 0))

    p_upd = sub.add_parser("update-front")
    p_upd.add_argument("--current", required=True)
    p_upd.add_argument("--pabl", required=True)
    p_upd.add_argument("--out", required=True)
    p_upd.set_defaults(func=lambda a: (print(json.dumps(update_front_pabl_only(Path(a.current), Path(a.pabl), Path(a.out)), ensure_ascii=False)) or 0))

    p_sha = sub.add_parser("sha256")
    p_sha.add_argument("file")
    p_sha.set_defaults(func=lambda a: (print(sha256_file(Path(a.file))) or 0))

    p_man = sub.add_parser("manifest-devices")
    p_man.add_argument("manifest")
    p_man.set_defaults(func=cmd_manifest_devices)

    p_mat = sub.add_parser("match-device")
    p_mat.add_argument("manifest")
    p_mat.add_argument("candidates", nargs="*")
    p_mat.set_defaults(func=cmd_match_device)

    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
