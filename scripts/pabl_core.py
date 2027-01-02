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
Collaborator: coolapk@小鑫不会玩机呀 (https://github.com/xiaoxin-creator)
Non-commercial personal use only. Paid flashing/charging others is strictly prohibited.
"""

from __future__ import annotations

import argparse
import gzip
import hashlib
import io
import json
import lzma
import re
import struct
import sys
import zipfile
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
    "sm8750/xiaomi-xuanyuan": "Xiaomi 15 Ultra (xuanyuan / O1)",
    "sm8750/xiaomi-piano": "Xiaomi Pad 8 Pro (piano / P81)",
    "sm8750/xiaomi-annibale": "Redmi K90 / POCO F8 Pro (annibale / P11)",
    "sm8750/xiaomi-bixi": "Xiaomi MIX Flip 2 (bixi / O8) [折叠屏须展开内屏, 须OS3.0.6.0 ABL]",
    "sm8735/xiaomi-onyx": "Redmi Turbo 4 Pro (onyx / 25053RT47C) [SM8735, 须OS3.0.11.0 ABL]",
    "sm8550/xiaomi-socrates": "Redmi K60 Pro (socrates / 22127RK46C) [SM8550, 须OS3.0.4.0 ABL] 合作者:coolapk@小鑫不会玩机呀",
    "sm8550/xiaomi-vermeer": "Redmi K70 (vermeer / 23113RKC6C) [SM8550, 须OS3.0.9.0 ABL] 合作者:coolapk@小鑫不会玩机呀",
    "sm8750/xiaomi-miro": "Redmi K80 Pro / POCO F7 Ultra (miro / 24122RKC7C) 收编自coolapk@陈情安",
    "sm8475/xiaomi-mayfly": "Xiaomi 12S (mayfly / L3S) [不支持NO_AVB伪回锁]",
}

NIGHTLY_BASE_URL = "https://github.com/WASDDestroy/post-abl-fastboot/releases/download/nightly"

FALLBACK_NIGHTLY_SUMS = """\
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
"""

NIGHTLY_DEVICES = [
    {
        "spec": "sm8750/xiaomi-xuanyuan",
        "productTag": "XUANYUAN",
        "display": DEVICE_DISPLAY_NAMES["sm8750/xiaomi-xuanyuan"],
        "aliases": ["xuanyuan", "25010PN30C", "25010PN30G", "25019PNF3C", "Xiaomi 15 Ultra", "xiaomi-xuanyuan"],
        "note": "上游 Nightly 滚动构建优先 (v3.1.0 主干 PR #10)",
    },
    {
        "spec": "sm8750/xiaomi-piano",
        "productTag": "PIANO",
        "display": DEVICE_DISPLAY_NAMES["sm8750/xiaomi-piano"],
        "aliases": ["piano", "25091RP04C", "25091RP04G", "Xiaomi Pad 8 Pro", "xiaomi-piano"],
        "note": "上游 Nightly 滚动构建优先 (v3.1.0 主干 PR #11)",
    },
    {
        "spec": "sm8750/xiaomi-annibale",
        "productTag": "ANNIBALE",
        "display": DEVICE_DISPLAY_NAMES["sm8750/xiaomi-annibale"],
        "aliases": ["annibale", "2510DRK44C", "2510DPC44G", "Redmi K90", "POCO F8 Pro", "xiaomi-annibale"],
        "note": "上游 Nightly 滚动构建优先 (v3.1.0 主干 PR #7)",
    },
    {
        "spec": "sm8750/xiaomi-bixi",
        "productTag": "BIXI",
        "display": DEVICE_DISPLAY_NAMES["sm8750/xiaomi-bixi"],
        "aliases": ["bixi", "2505APX7BC", "2505APX7BG", "Xiaomi MIX Flip 2", "MIX Flip 2", "xiaomi-bixi"],
        "note": "上游 Nightly 滚动构建优先 (v3.1.0 主干 PR #15)",
    },
    {
        "spec": "sm8735/xiaomi-onyx",
        "productTag": "ONYX",
        "display": DEVICE_DISPLAY_NAMES["sm8735/xiaomi-onyx"],
        "aliases": ["onyx", "25053RT47C", "Redmi Turbo 4 Pro", "xiaomi-onyx"],
        "note": "上游 Nightly 滚动构建优先 (v3.1.0 主干 PR #9)",
    },
]

COMMUNITY_SUPPORTED_DEVICES = [
    {
        "spec": "sm8750/xiaomi-miro",
        "version": "k80pro-finished-packages",
        "imgUrl": "https://github.com/zhangtielei1-alt/redmi-k80-pro-pabl-fb/releases/download/k80pro-finished-packages/K80Pro-PABL-FB-complete.zip",
        "imgFileName": "uefi_miro_nosb_v4.img",
        "extractZipEntry": "uefi_miro_nosb_v4.img",
        "rangeStart": 19453369,
        "rangeEnd": 22154618,
        "sha256": "9569033598f1119514e83ee75a0efd20b1ea11bfa434e56aaa2f2d6f0b4243e7",
        "display": DEVICE_DISPLAY_NAMES["sm8750/xiaomi-miro"],
        "aliases": ["miro", "24122RKC7C", "24122RKC7G", "Redmi K80 Pro", "POCO F7 Ultra", "xiaomi-miro"],
        "note": "收编自coolapk@陈情安 (参考仓库: https://github.com/zhangtielei1-alt/redmi-k80-pro-pabl-fb)",
    },
    {
        "spec": "sm8550/xiaomi-socrates",
        "version": "k70-k60-pabl-20261231",
        "imgUrl": "https://github.com/xiaoxin-creator/k60pro-pabl-fb/releases/download/k70-k60-pabl-20261231/socrates_fakelock.img",
        "imgFileName": "socrates_fakelock.img",
        "extractZipEntry": "",
        "rangeStart": -1,
        "rangeEnd": -1,
        "sha256": "bbef23bd9169d4cac89a6eb2d12ddb186db4ad7fb3e9f283472cd4fb744115ce",
        "display": DEVICE_DISPLAY_NAMES["sm8550/xiaomi-socrates"],
        "aliases": ["socrates", "22127RK46C", "Redmi K60 Pro", "xiaomi-socrates"],
        "note": "合作者:coolapk@小鑫不会玩机呀 (Release: https://github.com/xiaoxin-creator/k60pro-pabl-fb/releases/tag/k70-k60-pabl-20261231)",
    },
    {
        "spec": "sm8550/xiaomi-vermeer",
        "version": "k70-k60-pabl-20261231",
        "imgUrl": "https://github.com/xiaoxin-creator/k60pro-pabl-fb/releases/download/k70-k60-pabl-20261231/vermeer_fakelock.img",
        "imgFileName": "vermeer_fakelock.img",
        "extractZipEntry": "",
        "rangeStart": -1,
        "rangeEnd": -1,
        "sha256": "20294adf371624ff4abd3bd5405c9d77d0f7e9716c1211a8a3d6c4a5c3367826",
        "display": DEVICE_DISPLAY_NAMES["sm8550/xiaomi-vermeer"],
        "aliases": ["vermeer", "23113RKC6C", "Redmi K70", "xiaomi-vermeer"],
        "note": "合作者:coolapk@小鑫不会玩机呀 (PR #18 / Release: https://github.com/xiaoxin-creator/k60pro-pabl-fb/releases/tag/k70-k60-pabl-20261231)",
    },
]

PENDING_DEVICES: list[dict[str, Any]] = []

XIAOMI_CDN_HOSTS = [
    "https://cdnorg.d.miui.com",
    "https://bkt-sgp-miui-ota-update-alisgp.oss-ap-southeast-1.aliyuncs.com",
    "https://bn.d.miui.com",
]

XIAOMI_OLD_ABL_XBL_CATALOG: dict[str, dict[str, Any]] = {
    "annibale": {
        "version": "OS3.0.24.0.WPKCNXM",
        "relPath": "OS3.0.24.0.WPKCNXM/annibale-ota_full-OS3.0.24.0.WPKCNXM-user-16.0-f967acd36f.zip",
        "abl": {"offset": 330142, "length": 317536, "size": 335872, "sha256": "3f5e7feeebc0350ee811483823f54c3281c8825f8de111396e39e1b84c5d64cd"},
        "xbl": {"offset": 8954083052, "length": 407404, "size": 1191936, "sha256": "1991f16baf3360d76cb8d1ff9d8877c63a4ec71bd222c7262ec1fcc307793890"},
    },
    "bixi": {
        "version": "OS3.0.6.0.WOHCNXM",
        "relPath": "OS3.0.6.0.WOHCNXM/bixi-ota_full-OS3.0.6.0.WOHCNXM-user-16.0-cc0a2a5040.zip",
        "abl": {"offset": 339289, "length": 317516, "size": 335872, "sha256": "711de955b0444b5a8d4b220f0eb1b4b25712f4c9ea81f39a66949d0ee91e99ec"},
        "xbl": {"offset": 9376373747, "length": 407416, "size": 1191936, "sha256": "955f262a5bb9a3d310c58fa07886a232a1f96ba7eaf8c8f3cb9939b4690bf303"},
    },
    "dada": {
        "version": "OS3.0.7.0.WOCCNXM",
        "relPath": "OS3.0.7.0.WOCCNXM/dada-ota_full-OS3.0.7.0.WOCCNXM-user-16.0-232acd7942.zip",
        "abl": {"offset": 307730, "length": 280392, "size": 335872, "sha256": "c010f4371566ff0e38dd947f088765aec9cdef59c4631c31aa0a191fbc0f1e0c"},
        "xbl": {"offset": 8266933234, "length": 407424, "size": 1191936, "sha256": "acf1942c424021471dae6183ba2b1f2391591e9d3dffe52d9effe09c4b22fcec"},
    },
    "haotian": {
        "version": "OS3.0.7.0.WOBCNXM",
        "relPath": "OS3.0.7.0.WOBCNXM/haotian-ota_full-OS3.0.7.0.WOBCNXM-user-16.0-c2c3a12a50.zip",
        "abl": {"offset": 313932, "length": 279900, "size": 335872, "sha256": "edefaa5c739a0e6d726deb2891a4135fdcefa16ef937a3afd76bb2a48f11c659"},
        "xbl": {"offset": 8437560212, "length": 407276, "size": 1191936, "sha256": "2816b1210f1a700c0370ca40a076a226438dde144695140a0182bc4fe807e26a"},
    },
    "miro": {
        "version": "OS3.0.5.0.WOMCNXM",
        "relPath": "OS3.0.5.0.WOMCNXM/miro-ota_full-OS3.0.5.0.WOMCNXM-user-16.0-b312829048.zip",
        "abl": {"offset": 319733, "length": 280484, "size": 335872, "sha256": "b7faa6690ff7aa91ba6571dd7dbaac05ec3ecb9af2de2c1fc70b5a5249891ecf"},
        "xbl": {"offset": 8766857365, "length": 407356, "size": 1191936, "sha256": "b468edada6dec356c655f3f07a2e382a6c13f173522e045235a63efd98a65a76"},
    },
    "onyx": {
        "version": "OS3.0.11.0.WOLCNXM",
        "relPath": "OS3.0.11.0.WOLCNXM/onyx-ota_full-OS3.0.11.0.WOLCNXM-user-16.0-2ceab380eb.zip",
        "abl": {"offset": 303250, "length": 317320, "size": 335872, "sha256": "1cbacc5d6cbc22e55d6ec5201e5ac96d18e6cbb93348bb2ff3ff7b656703ac71"},
        "xbl": {"offset": 8259333801, "length": 403456, "size": 1171456, "sha256": "e4e43370372e1f27e006bdbb07950bbe5be3f633fe0758f96ac922b4f1fa57f9"},
    },
    "piano": {
        "version": "OS3.0.11.0.WPYCNXM",
        "relPath": "OS3.0.11.0.WPYCNXM/piano-ota_full-OS3.0.11.0.WPYCNXM-user-16.0-1491cbf14d.zip",
        "abl": {"offset": 344028, "length": 317388, "size": 335872, "sha256": "01b973c13113b678bc04fb1c122e742fbfc41ba94939bb3bda248d661e4538cb"},
        "xbl": {"offset": 9713482161, "length": 407388, "size": 1191936, "sha256": "886be892e0b91c35ea237a32530582a9b6025645dd8333b18bab3ca35c56fb92"},
    },
    "socrates": {
        "version": "OS3.0.4.0.VMKCNXM",
        "relPath": "OS3.0.4.0.VMKCNXM/socrates-ota_full-OS3.0.4.0.VMKCNXM-user-15.0-6f309b083f.zip",
        "abl": {"offset": 264411, "length": 226952, "size": 233472, "sha256": "b76e4eebfe99bb4905d5567dc862873e6796a5ae7478eedb4b7f9dbc694267a3"},
        "xbl": {"offset": 6955738250, "length": 439172, "size": 1200128, "sha256": "591c6833131b175c6196b5d92bb715f4863cd31b89ea7f3041f21feb001c5dbf"},
    },
    "vermeer": {
        "version": "OS3.0.9.0.WNKCNXM",
        "relPath": "OS3.0.9.0.WNKCNXM/vermeer-ota_full-OS3.0.9.0.WNKCNXM-user-16.0-af90169c41.zip",
        "abl": {"offset": 284310, "length": 227008, "size": 233472, "sha256": "a2fe718bd870cff79b7d9c453b4745d3a36145849935f2cedc37d5a9ab5abe32"},
        "xbl": {"offset": 7497830337, "length": 439204, "size": 1200128, "sha256": "6bc11d4095af0be108aa81d010c465b061b89ebcd654e02c8a296af2812442ae"},
    },
    "warsaw": {
        "version": "OS3.0.302.0.WHPCNXM",
        "relPath": "OS3.0.302.0.WHPCNXM/warsaw-ota_full-OS3.0.302.0.WHPCNXM-user-16.0-26c32b87c7.zip",
        "abl": {"offset": 320276, "length": 317224, "size": 335872, "sha256": "09a8f5a100d7bd678f0802f0df4b01e2e72c91460f9d6074ce89b951bddb8603"},
        "xbl": {"offset": 8573467690, "length": 407364, "size": 1191936, "sha256": "75274584660908c5fa7a24ff49736b01f30e70c5c238a25e5c2f0303acbc8b2d"},
    },
    "xuanyuan": {
        "version": "OS3.0.8.0.WOACNXM",
        "relPath": "OS3.0.8.0.WOACNXM/xuanyuan-ota_full-OS3.0.8.0.WOACNXM-user-16.0-b4da4f88c6.zip",
        "abl": {"offset": 353949, "length": 317148, "size": 335872, "sha256": "0db309b97372249211a657749395f0b4eac9103a76d978bf508dcc2a05eaf092"},
        "xbl": {"offset": 9793383769, "length": 407340, "size": 1191936, "sha256": "3d83a9fd6425ed0d495ce6c542b60ea87a5808cf9528250bcac1a578f082b416"},
    },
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


def is_zero_type_last_parti_placeholder(e: GptEntry, gpt: GptImage) -> bool:
    if e.name != "last_parti" or e.type_guid != b"\x00" * 16:
        return False
    expanded_tail = (
        gpt.first_usable_lba <= e.first_lba <= e.last_lba
        and e.last_lba == gpt.last_usable_lba
    )
    zero_length = (
        gpt.first_usable_lba <= e.first_lba <= gpt.last_usable_lba + 1
        and e.first_lba == e.last_lba + 1
    )
    return expanded_tail or zero_length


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
    ranges: list[tuple[int, int, str, bool]] = []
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
        if is_zero_type_last_parti_placeholder(e, gpt):
            warnings.append(
                f"检测到 TypeGUID 全零的高通/小米尾区占位项 last_parti [{e.first_lba}..{e.last_lba}]（按 UEFI GPT 规范未启用），已原样保留并排除重叠检查。"
            )
            continue
        if e.first_lba > e.last_lba:
            errors.append(f"分区 '{e.name}' first_lba > last_lba。")
        if e.first_lba < gpt.first_usable_lba or e.last_lba > gpt.last_usable_lba:
            errors.append(f"分区 '{e.name}' LBA 超出可用范围。")
        ranges.append((e.first_lba, e.last_lba, e.name, e.type_guid == b"\x00" * 16))

    ranges.sort()
    for i in range(1, len(ranges)):
        if ranges[i][0] <= ranges[i - 1][1]:
            zp = "zero" if ranges[i - 1][3] else "nonzero"
            zc = "zero" if ranges[i][3] else "nonzero"
            errors.append(
                f"分区 LBA 重叠: {ranges[i - 1][2]} [{ranges[i - 1][0]}..{ranges[i - 1][1]}, type={zp}] "
                f"与 {ranges[i][2]} [{ranges[i][0]}..{ranges[i][1]}, type={zc}] "
                f"(usable=[{gpt.first_usable_lba}..{gpt.last_usable_lba}])"
            )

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


def find_nonzero_span(f: io.BufferedReader, offset: int, length: int) -> tuple[int, int, int] | None:
    first_off = -1
    last_off = -1
    nz_count = 0
    f.seek(offset)
    pos = offset
    rem = length
    while rem > 0:
        chunk = f.read(min(65536, rem))
        if not chunk:
            return (pos, pos, 1)
        if any(chunk):
            for idx, b in enumerate(chunk):
                if b:
                    cur = pos + idx
                    if first_off < 0:
                        first_off = cur
                    last_off = cur
                    nz_count += 1
        pos += len(chunk)
        rem -= len(chunk)
    if first_off < 0:
        return None
    return (first_off, last_off, nz_count)


def format_nonzero_diag(
    f: io.BufferedReader,
    region_name: str,
    reg_start: int,
    reg_end: int,
    first_off: int,
    last_off: int,
    nz_count: int,
    orig_img_sz: int,
    vb_off: int,
    vb_sz: int,
    fstart: int,
    stock_sz: int,
) -> str:
    f.seek(first_off)
    head = f.read(min(16, max(0, stock_sz - first_off)))
    hx = head.hex()
    asc = "".join(chr(b) if 0x20 <= b <= 0x7E else "." for b in head)
    extra = ""
    if head[:4] == b"AVBf" and first_off + 64 <= stock_sz:
        f.seek(first_off)
        df = f.read(64)
        if len(df) == 64:
            dmaj = struct.unpack_from(">I", df, 4)[0]
            dorig, dvbo, dvbs = struct.unpack_from(">QQQ", df, 12)
            extra = f", strayAVBf(v={dmaj}, orig=0x{dorig:x}, vb=0x{dvbo:x}+0x{dvbs:x})"
    return (
        f"原厂 boot 在 payload/vbmeta/footer 之间存在非零未知数据: "
        f"region={region_name} [0x{reg_start:x}..0x{reg_end:x}), "
        f"first=0x{first_off:x} ({first_off / 1048576.0:.2f} MiB), "
        f"last=0x{last_off:x}, nonZeroBytes={nz_count}, head16={hx} ({asc}){extra}; "
        f"orig=0x{orig_img_sz:x}, vb=0x{vb_off:x}+0x{vb_sz:x}, footer=0x{fstart:x}, size=0x{stock_sz:x}"
    )


def sha256_file_with_zeroed_range(path: Path, zero_off: int, zero_len: int) -> str:
    h = hashlib.sha256()
    z_end = zero_off + zero_len
    pos = 0
    with path.open("rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            c_end = pos + len(chunk)
            if c_end > zero_off and pos < z_end:
                ba = bytearray(chunk)
                o0 = max(pos, zero_off) - pos
                o1 = min(c_end, z_end) - pos
                ba[o0:o1] = b"\x00" * (o1 - o0)
                h.update(ba)
            else:
                h.update(chunk)
            pos = c_end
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
            has_dup_avb_footer = False
            dup_avb_footer_off = 0
            warning_msg = ""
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
                    pre_span = find_nonzero_span(sfs, osz, vbo - osz)
                    if pre_span is not None:
                        return {
                            "ok": False,
                            "error": format_nonzero_diag(
                                sfs, "pre-vbmeta", osz, vbo, pre_span[0], pre_span[1], pre_span[2],
                                osz, vbo, vbs, fstart, stock_sz,
                            ),
                        }
                    post_start = vbo + vbs
                    post_span = find_nonzero_span(sfs, post_start, fstart - post_start)
                    if post_span is not None:
                        p_first, p_last, p_cnt = post_span
                        is_exact_dup = False
                        if p_first + 64 <= fstart and p_last < p_first + 64:
                            sfs.seek(p_first)
                            if sfs.read(64) == footer:
                                is_exact_dup = True
                                has_dup_avb_footer = True
                                dup_avb_footer_off = p_first
                        if not is_exact_dup:
                            return {
                                "ok": False,
                                "error": format_nonzero_diag(
                                    sfs, "post-vbmeta", post_start, fstart, p_first, p_last, p_cnt,
                                    osz, vbo, vbs, fstart, stock_sz,
                                ),
                            }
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
            expected_sha = (
                sha256_file_with_zeroed_range(stock_path, dup_avb_footer_off, 64)
                if has_dup_avb_footer
                else stock_sha
            )
            if recon_sha.lower() != expected_sha.lower():
                return {"ok": False, "error": f"无损回溯重建 SHA-256 不一致！expected={expected_sha}, recon={recon_sha}"}
            if has_dup_avb_footer:
                warning_msg = (
                    f"检测到重复 64B AVBf 尾签残留 @ 0x{dup_avb_footer_off:x} "
                    f"({dup_avb_footer_off / 1048576.0:.2f} MiB)，与分区末尾 AVBf 完全一致，"
                    "已安全清理残留副本（本地 backups 仍完整保留原始备份）。"
                )
                mode_used = f"LOSSLESS_V2 (已忽略重复 AVBf @ 0x{dup_avb_footer_off:x})"
            else:
                mode_used = "LOSSLESS_V2 (含无损 AVB 还原校验)"
        else:
            with out_path.open("rb") as vfs:
                verify_pabt_file(vfs, target_bytes)
            recon_sha = ""
            mode_used = "STANDARD_NON_AVB (无 AVB Footer 内核)"

        return {
            "ok": True,
            "mode_used": mode_used,
            "warning": warning_msg,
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


RECOVERABLE_NOAVB_INPUT_ERRORS = {
    "xbmeta_a 不可使用 VBMETA_ACTIVE_TYPE_GUID。",
    "活动槽为 a，但 vbmeta_b 未设为 INACTIVE_TYPE_GUID。",
    "活动槽为 b，但 vbmeta_b 为 INACTIVE_TYPE_GUID。",
}


def filter_hard_input_errors(vr: dict[str, Any]) -> list[str]:
    if vr.get("layout") != "noavb-rename":
        return list(vr.get("errors", []))
    return [e for e in vr.get("errors", []) if e not in RECOVERABLE_NOAVB_INPUT_ERRORS]


def cmd_process_live_gpt(args: argparse.Namespace) -> int:
    try:
        raw_main = Path(args.main).read_bytes()
        raw_bak = Path(args.backup).read_bytes()
        main_gpt = parse_gpt_bytes(raw_main)
        bak_gpt = parse_gpt_bytes(raw_bak)
        vm = verify_gpt(main_gpt)
        vb = verify_gpt(bak_gpt)
        hard_main = filter_hard_input_errors(vm)
        hard_bak = filter_hard_input_errors(vb)
        if hard_main or hard_bak:
            errs = list(hard_main) + [f"backup: {e}" for e in hard_bak]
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
            # 即使已是 noavb-rename 也执行一次幂等归一化，自动修复系统切槽后残留的 vbmeta_b / xbmeta_a TypeGUID 错位
            renamed = apply_noavb_rename(work)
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

        changed = out_main_bytes != raw_main
        if not renamed and changed:
            renamed = [f"fix-vbmeta_b-typeguid(slot_{act_slot})"]

        print(json.dumps({
            "ok": True,
            "live_layout": vm["layout"],
            "target_layout": v_out_main["layout"],
            "active_slot": act_slot,
            "active_slot_source": vm["active_slot_source"],
            "sector_size": main_gpt.sector_size,
            "part_count": vm["part_count"],
            "changed": changed,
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
        hard_main = filter_hard_input_errors(vm)
        if hard_main:
            print(json.dumps({"ok": False, "error": "输入 gpt_main4 自检失败: " + "; ".join(hard_main)}))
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


def cmd_extract_from_zip(args: argparse.Namespace) -> int:
    zip_path = Path(args.zip)
    out_path = Path(args.out)
    target = args.entry.lower()
    exp_sha = (args.expected_sha256 or "").strip().lower()
    try:
        found_bytes: bytes | None = None
        matched_name = ""

        def match_entry(name: str) -> bool:
            low = name.replace("\\", "/").lower()
            return low == target or low.endswith("/" + target)

        with zipfile.ZipFile(zip_path, "r") as oz:
            for info in oz.infolist():
                if not info.is_dir() and match_entry(info.filename):
                    found_bytes = oz.read(info)
                    matched_name = info.filename
                    break
            if found_bytes is None:
                for info in oz.infolist():
                    if info.is_dir() or not info.filename.lower().endswith(".zip"):
                        continue
                    with oz.open(info, "r") as inner_f:
                        inner_buf = io.BytesIO(inner_f.read())
                    with zipfile.ZipFile(inner_buf, "r") as iz:
                        for i2 in iz.infolist():
                            if not i2.is_dir() and match_entry(i2.filename):
                                found_bytes = iz.read(i2)
                                matched_name = f"{info.filename} -> {i2.filename}"
                                break
                    if found_bytes is not None:
                        break
        if found_bytes is None:
            print(json.dumps({"ok": False, "error": f"压缩包中未找到目标文件 {args.entry}"}, ensure_ascii=False))
            return 0
        got_sha = sha256_bytes(found_bytes)
        if exp_sha and got_sha.lower() != exp_sha:
            print(json.dumps({"ok": False, "error": f"提取的 {args.entry} SHA-256 不匹配 (got={got_sha[:16]}..., exp={exp_sha[:16]}...)"}, ensure_ascii=False))
            return 0
        tmp = out_path.with_suffix(out_path.suffix + ".extracting")
        tmp.write_bytes(found_bytes)
        tmp.replace(out_path)
        print(json.dumps({"ok": True, "sha256": got_sha, "size": len(found_bytes), "matched": matched_name}, ensure_ascii=False))
        return 0
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False))
        return 0


def cmd_raw_inflate(args: argparse.Namespace) -> int:
    src = Path(args.input)
    out = Path(args.out)
    exp_sha = (args.expected_sha256 or "").strip().lower()
    try:
        dec = zlib.decompress(src.read_bytes(), -15)
        got_sha = sha256_bytes(dec)
        if exp_sha and got_sha.lower() != exp_sha:
            print(json.dumps({"ok": False, "error": f"分片解压后 SHA-256 不匹配 (got={got_sha[:16]}..., exp={exp_sha[:16]}...)"}, ensure_ascii=False))
            return 0
        tmp = out.with_suffix(out.suffix + ".inflating")
        tmp.write_bytes(dec)
        tmp.replace(out)
        print(json.dumps({"ok": True, "sha256": got_sha, "size": len(dec)}, ensure_ascii=False))
        return 0
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False))
        return 0


def cmd_xz_decompress(args: argparse.Namespace) -> int:
    src = Path(args.input)
    out = Path(args.out)
    exp_sha = (args.expected_sha256 or "").strip().lower()
    exp_size = int(args.expected_size or 0)
    try:
        dec = lzma.decompress(src.read_bytes())
        got_sha = sha256_bytes(dec)
        if exp_size > 0 and len(dec) != exp_size:
            print(json.dumps({"ok": False, "error": f"解压大小不匹配 (got={len(dec)}, exp={exp_size})"}, ensure_ascii=False))
            return 0
        if exp_sha and got_sha.lower() != exp_sha:
            print(json.dumps({"ok": False, "error": f"SHA-256 不匹配 (got={got_sha[:16]}..., exp={exp_sha[:16]}...)"}, ensure_ascii=False))
            return 0
        if args.require_elf and dec[:4] != b"\x7fELF":
            print(json.dumps({"ok": False, "error": "解压后的文件缺少 ELF 魔数 (\\x7fELF)"}, ensure_ascii=False))
            return 0
        out.parent.mkdir(parents=True, exist_ok=True)
        tmp = out.with_suffix(out.suffix + ".decoding")
        tmp.write_bytes(dec)
        tmp.replace(out)
        print(json.dumps({"ok": True, "sha256": got_sha, "size": len(dec)}, ensure_ascii=False))
        return 0
    except Exception as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, ensure_ascii=False))
        return 0


def cmd_old_abl_xbl_spec(args: argparse.Namespace) -> int:
    codename = args.codename.strip().lower().split("-")[-1]
    entry = XIAOMI_OLD_ABL_XBL_CATALOG.get(codename)
    if not entry:
        print(json.dumps({"found": False, "codename": codename}, ensure_ascii=False))
        return 0
    print(json.dumps({
        "found": True,
        "codename": codename,
        "hosts": XIAOMI_CDN_HOSTS,
        **entry,
    }, ensure_ascii=False))
    return 0


def parse_nightly_sums_text(text: str) -> dict[str, Any]:
    images: dict[str, dict[str, str]] = {}
    ota_sha = ""
    max_date = ""
    line_re = re.compile(r"^\s*([0-9a-fA-F]{64})\s+\*?(\S+)\s*$")
    img_re = re.compile(r"^PABL-FB_([A-Z0-9]+)_(\d{8})\.img$")
    for raw_line in text.splitlines():
        m = line_re.match(raw_line)
        if not m:
            continue
        sha = m.group(1).lower()
        fname = m.group(2)
        if fname == "pabl_ota_bridge.zip":
            ota_sha = sha
            continue
        im = img_re.match(fname)
        if im:
            tag = im.group(1).upper()
            dt = im.group(2)
            if tag not in images or dt > images[tag]["date"]:
                images[tag] = {
                    "fileName": fname,
                    "date": dt,
                    "sha256": sha,
                    "imgUrl": f"{NIGHTLY_BASE_URL}/{fname}",
                }
            if dt > max_date:
                max_date = dt
    return {"images": images, "ota_sha256": ota_sha, "date": max_date}


def load_nightly_sums(nightly_sums_path: str | None) -> dict[str, Any]:
    if nightly_sums_path:
        p = Path(nightly_sums_path)
        if p.is_file():
            parsed = parse_nightly_sums_text(p.read_text(encoding="utf-8", errors="ignore"))
            if parsed["images"]:
                return parsed
    return parse_nightly_sums_text(FALLBACK_NIGHTLY_SUMS)


def nightly_product_tag(spec: str) -> str:
    leaf = spec.rsplit("/", 1)[-1]
    return leaf.rsplit("-", 1)[-1].upper() if leaf else ""


def build_device_catalog(data: dict[str, Any], nightly: dict[str, Any]) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    live_devices = data.get("devices", {})
    n_images = nightly.get("images", {})
    ota_url = f"{NIGHTLY_BASE_URL}/pabl_ota_bridge.zip" if nightly.get("ota_sha256") else ""
    ota_sha = nightly.get("ota_sha256", "") if ota_url else ""
    ota_ver = (f"nightly_{nightly['date']}" if nightly.get("date") else "nightly") if ota_url else ""

    supported_specs: set[str] = set()
    devices_out: list[dict[str, Any]] = []

    for spec in sorted(live_devices.keys()):
        supported_specs.add(spec)
        if spec in NON_NOAVB_SPECS:
            continue
        info = live_devices[spec]
        stable_img_url = info.get("imgUrl", "")
        stable_img_name = stable_img_url.rsplit("/", 1)[-1] if stable_img_url else ""
        stable_ver = info.get("version", data.get("version", ""))
        stable_sha = info.get("sha256", "")
        disp = DEVICE_DISPLAY_NAMES.get(spec, f"{spec} ({' / '.join(info.get('aliases', []))})")
        nimg = n_images.get(nightly_product_tag(spec))
        if nimg:
            devices_out.append({
                "spec": spec,
                "display": disp,
                "version": f"nightly-{nimg['date']}",
                "channel": "nightly",
                "imgUrl": nimg["imgUrl"],
                "imgFileName": nimg["fileName"],
                "extractZipEntry": "",
                "rangeStart": -1,
                "rangeEnd": -1,
                "sha256": nimg["sha256"],
                "fallbackImgUrl": stable_img_url,
                "fallbackImgFileName": stable_img_name,
                "fallbackSha256": stable_sha,
                "fallbackVersion": stable_ver,
                "otaZipUrl": ota_url,
                "otaZipSha256": ota_sha,
                "otaZipVersion": ota_ver,
                "aliases": info.get("aliases", []),
                "category": "SUPPORTED",
                "note": "",
            })
        else:
            devices_out.append({
                "spec": spec,
                "display": disp,
                "version": stable_ver,
                "channel": "stable",
                "imgUrl": stable_img_url,
                "imgFileName": stable_img_name,
                "extractZipEntry": "",
                "rangeStart": -1,
                "rangeEnd": -1,
                "sha256": stable_sha,
                "fallbackImgUrl": "",
                "fallbackImgFileName": "",
                "fallbackSha256": "",
                "fallbackVersion": "",
                "otaZipUrl": ota_url,
                "otaZipSha256": ota_sha,
                "otaZipVersion": ota_ver,
                "aliases": info.get("aliases", []),
                "category": "SUPPORTED",
                "note": "",
            })

    for nd in NIGHTLY_DEVICES:
        spec = nd["spec"]
        if spec in supported_specs or spec in NON_NOAVB_SPECS:
            continue
        nimg = n_images.get(nd["productTag"].upper())
        if not nimg:
            continue
        supported_specs.add(spec)
        devices_out.append({
            "spec": spec,
            "display": nd["display"],
            "version": f"nightly-{nimg['date']}",
            "channel": "nightly",
            "imgUrl": nimg["imgUrl"],
            "imgFileName": nimg["fileName"],
            "extractZipEntry": "",
            "rangeStart": -1,
            "rangeEnd": -1,
            "sha256": nimg["sha256"],
            "fallbackImgUrl": "",
            "fallbackImgFileName": "",
            "fallbackSha256": "",
            "fallbackVersion": "",
            "otaZipUrl": ota_url,
            "otaZipSha256": ota_sha,
            "otaZipVersion": ota_ver,
            "aliases": nd["aliases"],
            "category": "SUPPORTED",
            "note": nd["note"],
        })

    for cd in COMMUNITY_SUPPORTED_DEVICES:
        spec = cd["spec"]
        if spec in supported_specs or spec in NON_NOAVB_SPECS:
            continue
        supported_specs.add(spec)
        nimg = n_images.get(nightly_product_tag(spec))
        if nimg:
            devices_out.append({
                "spec": spec,
                "display": cd["display"],
                "version": f"nightly-{nimg['date']}",
                "channel": "nightly",
                "imgUrl": nimg["imgUrl"],
                "imgFileName": nimg["fileName"],
                "extractZipEntry": "",
                "rangeStart": -1,
                "rangeEnd": -1,
                "sha256": nimg["sha256"],
                "fallbackImgUrl": "",
                "fallbackImgFileName": "",
                "fallbackSha256": "",
                "fallbackVersion": "",
                "otaZipUrl": ota_url,
                "otaZipSha256": ota_sha,
                "otaZipVersion": ota_ver,
                "aliases": cd["aliases"],
                "category": "SUPPORTED",
                "note": cd["note"],
            })
        else:
            devices_out.append({
                "spec": spec,
                "display": cd["display"],
                "version": cd["version"],
                "channel": "community",
                "imgUrl": cd["imgUrl"],
                "imgFileName": cd["imgFileName"],
                "extractZipEntry": cd["extractZipEntry"],
                "rangeStart": cd.get("rangeStart", -1),
                "rangeEnd": cd.get("rangeEnd", -1),
                "sha256": cd["sha256"],
                "fallbackImgUrl": "",
                "fallbackImgFileName": "",
                "fallbackSha256": "",
                "fallbackVersion": "",
                "otaZipUrl": ota_url,
                "otaZipSha256": ota_sha,
                "otaZipVersion": ota_ver,
                "aliases": cd["aliases"],
                "category": "SUPPORTED",
                "note": cd["note"],
            })

    devices_out.sort(key=lambda d: d["spec"])

    pending_out: list[dict[str, Any]] = []
    for p in list(NIGHTLY_DEVICES) + list(PENDING_DEVICES):
        spec = p["spec"]
        if spec in supported_specs or spec in NON_NOAVB_SPECS:
            continue
        pending_out.append({
            "spec": spec,
            "display": p["display"],
            "version": "local-build",
            "channel": "pending",
            "imgUrl": "",
            "imgFileName": "",
            "extractZipEntry": "",
            "rangeStart": -1,
            "rangeEnd": -1,
            "sha256": "",
            "fallbackImgUrl": "",
            "fallbackImgFileName": "",
            "fallbackSha256": "",
            "fallbackVersion": "",
            "otaZipUrl": "",
            "otaZipSha256": "",
            "otaZipVersion": "",
            "aliases": p["aliases"],
            "category": p.get("category", "PENDING_RELEASE"),
            "note": p["note"],
        })
    return devices_out, pending_out


def cmd_manifest_devices(args: argparse.Namespace) -> int:
    data = json.loads(Path(args.manifest).read_text(encoding="utf-8"))
    nightly = load_nightly_sums(getattr(args, "nightly_sums", ""))
    devices_out, pending_out = build_device_catalog(data, nightly)
    print(json.dumps({
        "version": data.get("version", ""),
        "zipUrl": data.get("zipUrl", ""),
        "nightly_date": nightly["date"],
        "devices": devices_out,
        "pending_devices": pending_out,
    }, ensure_ascii=False))
    return 0


def cmd_match_device(args: argparse.Namespace) -> int:
    data = json.loads(Path(args.manifest).read_text(encoding="utf-8"))
    nightly = load_nightly_sums(getattr(args, "nightly_sums", ""))
    devices_out, pending_out = build_device_catalog(data, nightly)
    cands = [c.strip() for c in args.candidates if c.strip()]
    mayfly_aliases = {"mayfly", "2206123sc", "l3s", "xiaomi 12s", "xiaomi-mayfly", "sm8475/xiaomi-mayfly"}
    for c in cands:
        if c.lower() in mayfly_aliases:
            print(json.dumps({"status": "NON_NOAVB", "spec": "sm8475/xiaomi-mayfly", "matched": c}, ensure_ascii=False))
            return 0
    for dev in devices_out:
        spec = dev["spec"]
        tokens = {spec.lower(), spec.split("/")[-1].lower()} | {a.lower() for a in dev.get("aliases", [])}
        for c in cands:
            if c.lower() in tokens:
                res = dict(dev)
                res["status"] = "SUPPORTED"
                res["matched"] = c
                print(json.dumps(res, ensure_ascii=False))
                return 0
    for p in pending_out:
        spec = p["spec"]
        tokens = {spec.lower(), spec.split("/")[-1].lower()} | {a.lower() for a in p.get("aliases", [])}
        for c in cands:
            if c.lower() in tokens:
                res = dict(p)
                res["status"] = p.get("category", "PENDING_RELEASE")
                res["matched"] = c
                print(json.dumps(res, ensure_ascii=False))
                return 0
    print(json.dumps({"status": "UNSUPPORTED", "spec": "", "matched": ""}, ensure_ascii=False))
    return 0


PABL_MISC_CFG_BLOCK_SIZE = 4096
PABL_MISC_CFG_STRUCT_SIZE = 32
PABL_MISC_CFG_MAGIC = 0x4C424150  # 'PABL'
PABL_MISC_CFG_VERSION = 1
PABL_PRIMARY_BOOT_ANDROID = 2


def patch_misc_primary_boot_android(lba1_in: bytes) -> dict[str, Any]:
    if len(lba1_in) != PABL_MISC_CFG_BLOCK_SIZE:
        return {
            "ok": False,
            "changed": False,
            "action": "invalid-size",
            "license_accepted": False,
            "error": f"misc LBA1 尺寸异常（期望 4096 字节，实际 {len(lba1_in)} 字节）。",
        }
    in_sha = hashlib.sha256(lba1_in).hexdigest()
    buf = bytearray(lba1_in)
    magic = struct.unpack_from("<I", buf, 0)[0]
    ver = struct.unpack_from("<H", buf, 4)[0]
    stored_crc = struct.unpack_from("<I", buf, 28)[0]
    calc_crc = zlib.crc32(bytes(buf[:28])) & 0xFFFFFFFF
    head_zero = all(b == 0 for b in buf[:PABL_MISC_CFG_STRUCT_SIZE])
    prev_primary = -1
    license_acc = False

    if magic == PABL_MISC_CFG_MAGIC:
        if ver != PABL_MISC_CFG_VERSION:
            return {
                "ok": False,
                "changed": False,
                "action": "skip-unsupported-version",
                "license_accepted": False,
                "error": f"检测到未知版本的 PABL misc 配置 (version={ver})，为安全起见未修改。",
            }
        if calc_crc == stored_crc:
            prev_primary = int(buf[6])
            license_acc = buf[14] != 0
            if buf[6] == PABL_PRIMARY_BOOT_ANDROID:
                return {
                    "ok": True,
                    "changed": False,
                    "action": "already-android",
                    "prev_primary": prev_primary,
                    "license_accepted": license_acc,
                    "input_sha256": in_sha,
                    "output_sha256": in_sha,
                }
            buf[6] = PABL_PRIMARY_BOOT_ANDROID
            struct.pack_into("<I", buf, 28, zlib.crc32(bytes(buf[:28])) & 0xFFFFFFFF)
            action = "updated-existing"
        else:
            buf[:PABL_MISC_CFG_STRUCT_SIZE] = b"\x00" * PABL_MISC_CFG_STRUCT_SIZE
            struct.pack_into("<IHB", buf, 0, PABL_MISC_CFG_MAGIC, PABL_MISC_CFG_VERSION, PABL_PRIMARY_BOOT_ANDROID)
            struct.pack_into("<I", buf, 28, zlib.crc32(bytes(buf[:28])) & 0xFFFFFFFF)
            action = "reinitialized-corrupt"
    elif head_zero:
        struct.pack_into("<IHB", buf, 0, PABL_MISC_CFG_MAGIC, PABL_MISC_CFG_VERSION, PABL_PRIMARY_BOOT_ANDROID)
        struct.pack_into("<I", buf, 28, zlib.crc32(bytes(buf[:28])) & 0xFFFFFFFF)
        action = "initialized-empty"
    else:
        return {
            "ok": False,
            "changed": False,
            "action": "skip-unknown-data",
            "license_accepted": False,
            "error": "misc+0x1000 存在非零且非 PABL 魔数的未知数据，为安全起见未覆盖。",
        }

    out_bytes = bytes(buf)
    if (
        len(out_bytes) != PABL_MISC_CFG_BLOCK_SIZE
        or struct.unpack_from("<I", out_bytes, 0)[0] != PABL_MISC_CFG_MAGIC
        or struct.unpack_from("<H", out_bytes, 4)[0] != PABL_MISC_CFG_VERSION
        or out_bytes[6] != PABL_PRIMARY_BOOT_ANDROID
        or struct.unpack_from("<I", out_bytes, 28)[0] != (zlib.crc32(out_bytes[:28]) & 0xFFFFFFFF)
        or out_bytes[PABL_MISC_CFG_STRUCT_SIZE:] != lba1_in[PABL_MISC_CFG_STRUCT_SIZE:]
        or (action == "updated-existing" and out_bytes[14] != lba1_in[14])
        or (action != "updated-existing" and out_bytes[14] != 0)
    ):
        return {
            "ok": False,
            "changed": False,
            "action": "self-check-failed",
            "license_accepted": False,
            "error": "misc+0x1000 生成结果自检失败。",
        }
    return {
        "ok": True,
        "changed": True,
        "action": action,
        "prev_primary": prev_primary,
        "license_accepted": license_acc,
        "input_sha256": in_sha,
        "output_sha256": hashlib.sha256(out_bytes).hexdigest(),
        "output_bytes": out_bytes,
    }


def cmd_patch_misc_primary_boot(args: argparse.Namespace) -> int:
    in_path = Path(args.input)
    res = patch_misc_primary_boot_android(in_path.read_bytes())
    out_bytes = res.pop("output_bytes", None)
    if res.get("ok") and res.get("changed") and out_bytes is not None:
        Path(args.out).write_bytes(out_bytes)
    print(json.dumps(res, ensure_ascii=False))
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
    p_man.add_argument("--nightly-sums", default="")
    p_man.set_defaults(func=cmd_manifest_devices)

    p_mat = sub.add_parser("match-device")
    p_mat.add_argument("manifest")
    p_mat.add_argument("--nightly-sums", default="")
    p_mat.add_argument("candidates", nargs="*")
    p_mat.set_defaults(func=cmd_match_device)

    p_ez = sub.add_parser("extract-from-zip")
    p_ez.add_argument("--zip", required=True)
    p_ez.add_argument("--entry", required=True)
    p_ez.add_argument("--out", required=True)
    p_ez.add_argument("--expected-sha256", default="")
    p_ez.set_defaults(func=cmd_extract_from_zip)

    p_ri = sub.add_parser("raw-inflate")
    p_ri.add_argument("--input", required=True)
    p_ri.add_argument("--out", required=True)
    p_ri.add_argument("--expected-sha256", default="")
    p_ri.set_defaults(func=cmd_raw_inflate)

    p_xz = sub.add_parser("xz-decompress")
    p_xz.add_argument("--input", required=True)
    p_xz.add_argument("--out", required=True)
    p_xz.add_argument("--expected-sha256", default="")
    p_xz.add_argument("--expected-size", type=int, default=0)
    p_xz.add_argument("--require-elf", action="store_true")
    p_xz.set_defaults(func=cmd_xz_decompress)

    p_oa = sub.add_parser("old-abl-xbl-spec")
    p_oa.add_argument("codename")
    p_oa.set_defaults(func=cmd_old_abl_xbl_spec)

    p_mc = sub.add_parser("patch-misc-primary-boot")
    p_mc.add_argument("--input", required=True)
    p_mc.add_argument("--out", required=True)
    p_mc.set_defaults(func=cmd_patch_misc_primary_boot)

    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
