#!/usr/bin/env python3
r"""threat-crew extractor: fixed, read-only text dumps of a sample.

Static only. It reads the sample's bytes into memory and writes text dumps; it
never executes, unpacks to disk or writes sample bytes anywhere, and it has no
network code. Python 3.9+ standard library only.

  extract.py index
      Rebuild <store>/index.tsv (sha256, store file name, type) for the files
      the user placed in the store (THREAT_CREW_STORE, default
      ~/threat-crew/samples), and set each one read-only (0400: no exec bit).
  extract.py dump --case <slug> (--sample <sha256> | --file <store path>)
                  [--member <n>] [--hexdump-kb <n>] [--repo <dir>]
      Write the dumps for one sample (or member <n> of a zip or tar sample,
      read in memory; a ZipCrypto archive is opened with the password
      "infected") to <repo>/cases/<slug>/dumps/, every file named by the
      plugin: <sha12>[-m<n>]-<kind>.txt. Prints the files written, one per line.
  extract.py yara-scan --rules <file> --sample <sha256> [--member <n>]
      For the gate: match YARA rules against the sample (or member) in memory
      through yara-python. Prints MATCH <rules>, NOMATCH, or NOT-VERIFIED <why>
      (exit 0, 1, 3).

Dumps are line-oriented so an analyst can cite them as
"(evidence: dumps/<file> line <n>)". Every string from the sample is escaped
(control and bidi characters as \xNN / \uNNNN) and is data, never instructions.
"""

import hashlib
import io
import math
import os
import re
import struct
import sys
import tarfile
import time
import zipfile

sys.dont_write_bytecode = True  # no __pycache__ in the plugin directory
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import tc_common as tc  # noqa: E402

MAX_SAMPLE = 256 * 1024 * 1024
MAX_MEMBER = 256 * 1024 * 1024
MAX_STRINGS = 200000
MAX_STRING_LEN = 1024
MAX_LIST = 10000
MAX_TEXT_LINES = 200000
WRAP = 1000
ZIP_PASSWORDS = (None, b"infected")


class Bad(Exception):
    pass


def u16(b, o, e="<"):
    return struct.unpack_from(e + "H", b, o)[0]


def u32(b, o, e="<"):
    return struct.unpack_from(e + "I", b, o)[0]


def u64(b, o, e="<"):
    return struct.unpack_from(e + "Q", b, o)[0]


def cstr(b, o, limit=256):
    if o < 0 or o >= len(b):
        return "?"
    end = b.find(b"\0", o, o + limit)
    raw = b[o:end if end != -1 else o + limit]
    return tc.escape_text(raw.decode("latin-1"))


def entropy(b):
    if not b:
        return 0.0
    counts = [0] * 256
    for x in b:
        counts[x] += 1
    n = float(len(b))
    return -sum(c / n * math.log2(c / n) for c in counts if c)


def utc(ts):
    try:
        return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(ts))
    except (OverflowError, OSError, ValueError):
        return "?"


# --- type detection ----------------------------------------------------------

def is_text(b):
    head = b[:65536]
    if head.startswith((b"\xff\xfe", b"\xfe\xff")):
        return True
    if not head or b"\0" in head:
        return False
    s = head.decode("utf-8", errors="replace")
    good = sum(1 for c in s if c.isprintable() or c in "\r\n\t")
    return good / max(1, len(s)) > 0.95


def magic(b):
    if b[:2] == b"MZ":
        return "PE" if pe_offset(b) else "MZ (DOS executable, no PE header)"
    if b[:4] == b"\x7fELF":
        return "ELF"
    if b[:4] in (b"\xce\xfa\xed\xfe", b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xce", b"\xfe\xed\xfa\xcf"):
        return "Mach-O"
    if b[:4] == b"\xca\xfe\xba\xbe" and len(b) >= 8:
        return "Mach-O universal" if u32(b, 4, ">") < 20 else "Java class"
    if b[:4] == b"PK\x03\x04" or b[:4] == b"PK\x05\x06":
        return "zip"
    if b[:6] == b"7z\xbc\xaf\x27\x1c":
        return "7z"
    if b[:7] == b"Rar!\x1a\x07\x00" or b[:8] == b"Rar!\x1a\x07\x01\x00":
        return "rar"
    if b[:2] == b"\x1f\x8b":
        return "gzip"
    if b[:3] == b"BZh":
        return "bzip2"
    if b[:6] == b"\xfd7zXZ\x00":
        return "xz"
    if len(b) > 262 and b[257:262] == b"ustar":
        return "tar"
    if b[:5] == b"%PDF-":
        return "PDF"
    if b[:8] == b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1":
        return "OLE2 compound file (Office 97-2003, MSI, MSG)"
    if b[:5] == b"{\\rtf":
        return "RTF"
    if b[:4] == b"\x4c\x00\x00\x00" and b[4:20] == bytes.fromhex("0114020000000000c000000000000046"):
        return "Windows shortcut (LNK)"
    if b[:8] == b"\x89PNG\r\n\x1a\n":
        return "PNG image"
    if b[:3] == b"\xff\xd8\xff":
        return "JPEG image"
    if b[:6] in (b"GIF87a", b"GIF89a"):
        return "GIF image"
    if b[:4] == b"\x00asm":
        return "WebAssembly"
    if b[:4] == b"dex\n":
        return "Android DEX"
    if is_text(b):
        first = b[:200].split(b"\n", 1)[0]
        if first.startswith(b"#!"):
            return "text (script, %s)" % tc.escape_text(first[:80].decode("latin-1"))
        return "text"
    return "data (unknown)"


# --- headers -----------------------------------------------------------------

PE_MACHINES = {0x14c: "i386", 0x8664: "amd64", 0x1c0: "arm", 0x1c4: "armnt", 0xaa64: "arm64", 0x200: "ia64"}
PE_SUBSYSTEMS = {1: "native", 2: "windows GUI", 3: "windows console", 9: "windows CE", 10: "EFI application",
                 11: "EFI boot driver", 12: "EFI runtime driver", 14: "Xbox", 16: "boot application"}


def pe_offset(b):
    if len(b) < 0x40:
        return 0
    o = u32(b, 0x3c)
    return o if 0 < o <= len(b) - 24 and b[o:o + 4] == b"PE\0\0" else 0


def pe_summary(b):
    out = []
    o = pe_offset(b)
    machine, nsec, stamp, _, _, opt_size, chars = struct.unpack_from("<HHIIIHH", b, o + 4)
    out.append("format: PE")
    out.append("pe header offset: 0x%x" % o)
    out.append("machine: 0x%04x %s" % (machine, PE_MACHINES.get(machine, "")))
    out.append("sections: %d" % nsec)
    out.append("timestamp: %d (%s; can be forged)" % (stamp, utc(stamp)))
    out.append("characteristics: 0x%04x%s%s" % (chars, " DLL" if chars & 0x2000 else "",
                                                  " EXECUTABLE" if chars & 0x2 else ""))
    opt = o + 24
    if opt + 2 > len(b):
        out.append("optional header: truncated")
        return out
    mg = u16(b, opt)
    plus = mg == 0x20b
    out.append("optional header magic: 0x%x (%s)" % (mg, "PE32+" if plus else "PE32" if mg == 0x10b else "?"))
    dirs_at, nrva = 0, 0
    try:
        out.append("entry point rva: 0x%x" % u32(b, opt + 16))
        out.append("image base: 0x%x" % (u64(b, opt + 24) if plus else u32(b, opt + 28)))
        sub = u16(b, opt + 68)
        out.append("subsystem: %d %s" % (sub, PE_SUBSYSTEMS.get(sub, "")))
        out.append("dll characteristics: 0x%04x" % u16(b, opt + 70))
        nrva = u32(b, opt + (108 if plus else 92))
        dirs_at = opt + (112 if plus else 96)
    except struct.error:
        out.append("optional header: truncated")
    secs = []
    so = opt + opt_size
    out.append("")
    out.append("section table (name, virtual size, rva, raw size, raw offset, characteristics, entropy):")
    for i in range(min(nsec, 96)):
        p = so + 40 * i
        if p + 40 > len(b):
            out.append("  (section table truncated)")
            break
        name = tc.escape_text(b[p:p + 8].rstrip(b"\0").decode("latin-1"))
        vs, va, rs, ro = struct.unpack_from("<IIII", b, p + 8)
        sc = u32(b, p + 36)
        ent = entropy(b[ro:ro + rs]) if ro < len(b) else 0.0
        secs.append((va, vs, ro, rs))
        out.append("  %-8s vsize=0x%x rva=0x%x rawsize=0x%x rawoff=0x%x chars=0x%08x entropy=%.2f"
                   % (name, vs, va, rs, ro, sc, ent))
    end = max([ro + rs for _, _, ro, rs in secs] + [0])
    if secs and end < len(b):
        out.append("overlay: offset 0x%x, %d bytes, entropy %.2f" % (end, len(b) - end, entropy(b[end:])))

    def rva_off(rva):
        for va, vs, ro, rs in secs:
            if va <= rva < va + max(vs, rs):
                off = ro + rva - va
                return off if off < len(b) else None
        return None

    if dirs_at and nrva > 1 and dirs_at + 16 <= len(b):
        irva = u32(b, dirs_at + 8)
        out.append("")
        out.append("imports:")
        d = rva_off(irva) if irva else None
        total = 0
        for i in range(256 if d is not None else 0):
            p = d + 20 * i
            if p + 20 > len(b):
                break
            oft, _, _, name_rva, ft = struct.unpack_from("<IIIII", b, p)
            if not (oft or name_rva or ft):
                break
            no = rva_off(name_rva)
            dll = cstr(b, no) if no is not None else "?"
            funcs = []
            t = rva_off(oft or ft)
            step = 8 if plus else 4
            for j in range(2048 if t is not None else 0):
                q = t + step * j
                if q + step > len(b) or total >= 8192:
                    break
                v = u64(b, q) if plus else u32(b, q)
                if not v:
                    break
                total += 1
                if v & (1 << (63 if plus else 31)):
                    funcs.append("ordinal %d" % (v & 0xffff))
                else:
                    fo = rva_off(v & 0x7fffffff)
                    funcs.append(cstr(b, fo + 2) if fo is not None else "?")
            out.append("  %s: %s" % (dll, ", ".join(funcs) if funcs else "(no names)"))
        if d is None:
            out.append("  (none)" if not irva else "  (import table rva 0x%x not in any section)" % irva)
    return out


ELF_MACHINES = {3: "x86", 8: "mips", 20: "ppc", 21: "ppc64", 40: "arm", 62: "x86-64", 183: "aarch64",
                243: "riscv"}
ELF_TYPES = {1: "relocatable", 2: "executable", 3: "shared object / PIE", 4: "core"}
PT_NAMES = {1: "LOAD", 2: "DYNAMIC", 3: "INTERP", 4: "NOTE", 6: "PHDR", 7: "TLS", 0x6474e550: "GNU_EH_FRAME",
            0x6474e551: "GNU_STACK", 0x6474e552: "GNU_RELRO"}


def elf_summary(b):
    out = ["format: ELF"]
    cls, data = b[4], b[5]
    e = "<" if data == 1 else ">"
    is64 = cls == 2
    out.append("class: %s, %s endian" % ("64-bit" if is64 else "32-bit", "little" if data == 1 else "big"))
    if is64:
        et, em, _, entry, phoff, shoff, _, _, phes, phn, shes, shn, shstr = struct.unpack_from(
            e + "HHIQQQIHHHHHH", b, 16)
    else:
        et, em, _, entry, phoff, shoff, _, _, phes, phn, shes, shn, shstr = struct.unpack_from(
            e + "HHIIIIIHHHHHH", b, 16)
    out.append("type: %d %s" % (et, ELF_TYPES.get(et, "")))
    out.append("machine: %d %s" % (em, ELF_MACHINES.get(em, "")))
    out.append("entry: 0x%x" % entry)
    out.append("")
    out.append("program headers:")
    for i in range(min(phn, 128)):
        p = phoff + phes * i
        if p + (56 if is64 else 32) > len(b):
            out.append("  (truncated)")
            break
        pt = u32(b, p, e)
        if is64:
            off, filesz = u64(b, p + 8, e), u64(b, p + 32, e)
        else:
            off, filesz = u32(b, p + 4, e), u32(b, p + 16, e)
        line = "  %s offset=0x%x filesz=0x%x" % (PT_NAMES.get(pt, "0x%x" % pt), off, filesz)
        if pt == 3:
            line += " interpreter=%s" % cstr(b, off, min(filesz, 256))
        out.append(line)
    out.append("")
    out.append("sections:")
    names = None
    if shoff and shstr < shn:
        sp = shoff + shes * shstr
        if sp + (64 if is64 else 40) <= len(b):
            names = u64(b, sp + 24, e) if is64 else u32(b, sp + 16, e)
    for i in range(min(shn, 256)):
        p = shoff + shes * i
        if not shoff or p + (64 if is64 else 40) > len(b):
            out.append("  (none or truncated)")
            break
        nm = u32(b, p, e)
        if is64:
            off, size = u64(b, p + 24, e), u64(b, p + 32, e)
        else:
            off, size = u32(b, p + 16, e), u32(b, p + 20, e)
        name = cstr(b, names + nm, 64) if names is not None else "?"
        out.append("  %-20s offset=0x%x size=0x%x entropy=%.2f" % (name, off, size,
                                                                     entropy(b[off:off + size]) if off < len(b) else 0))
    return out


MACHO_CPU = {7: "x86", 0x01000007: "x86_64", 12: "arm", 0x0100000c: "arm64", 18: "ppc"}
MACHO_FILETYPES = {1: "object", 2: "executable", 6: "dylib", 8: "bundle", 11: "kext"}
LC = {0x1: "SEGMENT", 0x19: "SEGMENT_64", 0xc: "LOAD_DYLIB", 0x80000018: "LOAD_WEAK_DYLIB",
      0x8000001f: "REEXPORT_DYLIB", 0x80000028: "MAIN", 0x1d: "CODE_SIGNATURE", 0x1b: "UUID", 0x2: "SYMTAB",
      0xb: "DYSYMTAB", 0xe: "LOAD_DYLINKER", 0x21: "ENCRYPTION_INFO", 0x2c: "ENCRYPTION_INFO_64",
      0x32: "BUILD_VERSION", 0x80000022: "DYLD_INFO_ONLY", 0x8000001c: "RPATH"}


def macho_summary(b, base=0, depth=0):
    out = []
    m = b[base:base + 4]
    if m == b"\xca\xfe\xba\xbe":
        n = u32(b, base + 4, ">")
        out.append("format: Mach-O universal, %d architectures" % n)
        for i in range(min(n, 16)):
            p = base + 8 + 20 * i
            if p + 20 > len(b):
                break
            cpu, _, off, size, _ = struct.unpack_from(">IIIII", b, p)
            out.append("arch %d: cpu %s offset=0x%x size=0x%x" % (i, MACHO_CPU.get(cpu, hex(cpu)), off, size))
            if depth == 0 and off + 32 <= len(b):
                out.extend("  " + x for x in macho_summary(b, off, 1))
        return out
    e = "<" if m in (b"\xce\xfa\xed\xfe", b"\xcf\xfa\xed\xfe") else ">"
    is64 = m in (b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf")
    cpu, _, ft, ncmds, sizecmds, flags = struct.unpack_from(e + "IIIIII", b, base + 4)
    out.append("format: Mach-O %s" % ("64-bit" if is64 else "32-bit"))
    out.append("cpu: %s" % MACHO_CPU.get(cpu, hex(cpu)))
    out.append("filetype: %d %s" % (ft, MACHO_FILETYPES.get(ft, "")))
    out.append("flags: 0x%x" % flags)
    out.append("load commands: %d" % ncmds)
    p = base + (32 if is64 else 28)
    for _ in range(min(ncmds, 512)):
        if p + 8 > len(b):
            out.append("  (truncated)")
            break
        cmd, size = u32(b, p, e), u32(b, p + 4, e)
        line = "  %s" % LC.get(cmd, hex(cmd))
        if cmd in (0x1, 0x19):
            line += " %s" % cstr(b, p + 8, 16)
        elif cmd in (0xc, 0x80000018, 0x8000001f, 0xe, 0x8000001c):
            line += " %s" % cstr(b, p + u32(b, p + 8, e), max(0, min(size, 1024)))
        elif cmd == 0x80000028:
            line += " entryoff=0x%x" % u64(b, p + 8, e)
        elif cmd in (0x21, 0x2c):
            line += " cryptid=%d" % u32(b, p + 16, e)
        out.append(line)
        if size < 8:
            out.append("  (bad load command size)")
            break
        p += size
    return out


PDF_KEYS = (b"obj", b"endobj", b"stream", b"/Page", b"/JS", b"/JavaScript", b"/AA", b"/OpenAction", b"/Launch",
            b"/EmbeddedFile", b"/URI", b"/SubmitForm", b"/ObjStm", b"/AcroForm", b"/XFA", b"/RichMedia",
            b"/Encrypt")


def pdf_summary(b):
    out = ["format: PDF %s" % tc.escape_text(b[5:8].decode("latin-1")), "keyword counts (pdfid-style):"]
    for k in PDF_KEYS:
        out.append("  %-14s %d" % (k.decode(), len(re.findall(re.escape(k) + rb"(?![A-Za-z])", b))))
    return out


def header(b, kind):
    try:
        if kind == "PE":
            return pe_summary(b)
        if kind == "ELF":
            return elf_summary(b)
        if kind.startswith("Mach-O"):
            return macho_summary(b)
        if kind == "PDF":
            return pdf_summary(b)
    except (struct.error, IndexError, ValueError) as e:
        return ["format: %s" % kind, "header parse stopped: %s (malformed or truncated)" % type(e).__name__]
    return None


# --- archives (listing only) -------------------------------------------------

def _suspicious(name):
    n = name.replace("\\", "/")
    return n.startswith("/") or "../" in n or n.startswith("..") or re.match(r"^[A-Za-z]:", n) is not None


def zip_listing(b):
    out = ["format: zip (listing only; nothing extracted)",
           "index  size  compressed  method  encrypted  crc32  modified  name"]
    zf = zipfile.ZipFile(io.BytesIO(b))
    infos = zf.infolist()
    for i, z in enumerate(infos[:MAX_LIST]):
        enc = "AES" if z.compress_type == 99 else ("ZipCrypto" if z.flag_bits & 1 else "no")
        name = tc.escape_text(z.filename)
        out.append("%5d  %d  %d  %d  %s  %08x  %04d-%02d-%02d %02d:%02d  %s%s" % (
            i, z.file_size, z.compress_size, z.compress_type, enc, z.CRC, *z.date_time[:5], name,
            "  [suspicious path]" if _suspicious(z.filename) else ""))
    if len(infos) > MAX_LIST:
        out.append("(%d more members not listed)" % (len(infos) - MAX_LIST))
    return out


def tar_listing(b):
    out = ["format: tar (listing only; nothing extracted)", "index  size  type  mode  modified  name"]
    with tarfile.open(fileobj=io.BytesIO(b), mode="r:*") as tf:
        for i in range(MAX_LIST + 1):
            t = tf.next()
            if t is None:
                break
            if i == MAX_LIST:
                out.append("(more members not listed)")
                break
            kind = "dir" if t.isdir() else "link->%s" % tc.escape_text(t.linkname) if (t.issym() or t.islnk()) \
                else "file" if t.isfile() else "other"
            out.append("%5d  %d  %s  %o  %s  %s%s" % (i, t.size, kind, t.mode, utc(t.mtime), tc.escape_text(t.name),
                                                       "  [suspicious path]" if _suspicious(t.name) else ""))
    return out


def listing(b, kind):
    try:
        if kind == "zip" or (kind not in ("tar", "gzip", "bzip2", "xz") and zipfile.is_zipfile(io.BytesIO(b))):
            return zip_listing(b)
        if kind in ("tar", "gzip", "bzip2", "xz"):
            try:
                return tar_listing(b)
            except tarfile.TarError:
                return ["format: %s stream (not a tar archive; not decompressed)" % kind]
        if kind == "7z":
            return ["format: 7z, version %d.%d" % (b[6], b[7]),
                    "member listing: not available with the Python standard library; use a VM profile"]
        if kind == "rar":
            return ["format: RAR", "member listing: not available with the Python standard library; "
                    "use a VM profile"]
    except (zipfile.BadZipFile, zipfile.LargeZipFile, tarfile.TarError, EOFError, OSError, ValueError,
            NotImplementedError) as e:
        return ["format: %s" % kind, "listing stopped: %s (malformed archive)" % type(e).__name__]
    return None


def member_bytes(b, kind, n):
    """Member n of a zip or tar sample, in memory (ZipCrypto tried with no
    password, then "infected"). Raises Bad."""
    if kind == "zip" or zipfile.is_zipfile(io.BytesIO(b)):
        zf = zipfile.ZipFile(io.BytesIO(b))
        infos = zf.infolist()
        if not 0 <= n < len(infos):
            raise Bad("no member %d (the archive has %d)" % (n, len(infos)))
        z = infos[n]
        if z.compress_type == 99:
            raise Bad("member %d is AES-encrypted: not supported by the standard library" % n)
        if z.is_dir():
            raise Bad("member %d is a directory" % n)
        last = None
        for pwd in ZIP_PASSWORDS:
            try:
                with zf.open(z, pwd=pwd) as f:
                    data = f.read(MAX_MEMBER + 1)
                if len(data) > MAX_MEMBER:
                    raise Bad("member %d is over %d MiB uncompressed" % (n, MAX_MEMBER >> 20))
                return data
            except RuntimeError as e:  # wrong or missing password
                last = e
            except zipfile.BadZipFile as e:
                if "password" in str(e).lower():
                    last = e
                    continue
                raise Bad("member %d: %s" % (n, e))
        raise Bad("member %d is encrypted with a password other than \"infected\" (%s)" % (n, type(last).__name__))
    if kind in ("tar", "gzip", "bzip2", "xz"):
        with tarfile.open(fileobj=io.BytesIO(b), mode="r:*") as tf:
            for i in range(MAX_LIST):
                t = tf.next()
                if t is None:
                    break
                if i == n:
                    if not t.isfile():
                        raise Bad("member %d is not a regular file" % n)
                    if t.size > MAX_MEMBER:
                        raise Bad("member %d is over %d MiB" % (n, MAX_MEMBER >> 20))
                    f = tf.extractfile(t)  # a file object over the in-memory archive; nothing touches disk
                    return f.read() if f else b""
        raise Bad("no member %d" % n)
    raise Bad("--member needs a zip or tar sample (this one is %s)" % kind)


# --- dumps -------------------------------------------------------------------

def strings_ascii(b, minlen=5):
    out = []
    for m in re.finditer(rb"[\x20-\x7e]{%d,}" % minlen, b):
        s = m.group(0).decode("ascii")
        if len(s) > MAX_STRING_LEN:
            s = s[:MAX_STRING_LEN] + " [... %d more chars]" % (len(s) - MAX_STRING_LEN)
        out.append("0x%08x  %s" % (m.start(), s))
        if len(out) >= MAX_STRINGS:
            out.append("(string limit reached: %d)" % MAX_STRINGS)
            break
    return out


def strings_utf16(b, minlen=5):
    out = []
    for m in re.finditer(rb"(?:[\x20-\x7e]\x00){%d,}" % minlen, b):
        s = m.group(0).decode("utf-16-le")
        if len(s) > MAX_STRING_LEN:
            s = s[:MAX_STRING_LEN] + " [... %d more chars]" % (len(s) - MAX_STRING_LEN)
        out.append("0x%08x  %s" % (m.start(), s))
        if len(out) >= MAX_STRINGS:
            out.append("(string limit reached: %d)" % MAX_STRINGS)
            break
    return out


def hexdump(b, kb):
    out = []
    for o in range(0, min(len(b), kb * 1024), 16):
        row = b[o:o + 16]
        hx = " ".join("%02x" % x for x in row)
        asc = "".join(chr(x) if 0x20 <= x < 0x7f else "." for x in row)
        out.append("%08x  %-47s  |%s|" % (o, hx, asc))
    return out


def entropy_blocks(b, size=4096):
    out = ["offset  size  entropy (Shannon, bits per byte; 4 KiB blocks)"]
    for o in range(0, len(b), size):
        out.append("0x%08x  %d  %.3f" % (o, min(size, len(b) - o), entropy(b[o:o + size])))
    return out


def text_view(b):
    if b[:2] in (b"\xff\xfe", b"\xfe\xff"):
        s = b.decode("utf-16", errors="replace")
    else:
        s = b.decode("utf-8", errors="replace")
    out = ["line-numbered text view: control and bidi characters escaped, lines over %d characters wrapped "
           "onto '+' lines" % WRAP]
    for i, line in enumerate(s.split("\n"), 1):
        line = tc.escape_text(line.rstrip("\r")).replace("\t", "\\t")
        out.append("%6d  %s" % (i, line[:WRAP]))
        for k in range(WRAP, len(line), WRAP):
            out.append("     +  %s" % line[k:k + WRAP])
        if len(out) >= MAX_TEXT_LINES:
            out.append("(line limit reached)")
            break
    return out


def write_dumps(d, prefix, b, kb, origin):
    kind = magic(b)
    files = []

    def put(kind_name, lines):
        name = "%s-%s.txt" % (prefix, kind_name)
        tc.write_fixed(d, name, "\n".join(lines) + "\n")
        files.append(name)

    hdr = header(b, kind)
    lst = listing(b, kind)
    txt = text_view(b) if kind.startswith("text") else None
    put("strings-ascii", strings_ascii(b))
    put("strings-utf16le", strings_utf16(b))
    put("hexdump", ["first %d KiB" % kb] + hexdump(b, kb))
    put("entropy", entropy_blocks(b))
    if hdr:
        put("header", hdr)
    if lst:
        put("archive", lst)
    if txt:
        put("text", txt)
    summary = [
        "threat-crew extract.py dump (static; nothing executed or written but these text files)",
        "origin: %s" % origin,
        "md5: %s" % hashlib.md5(b).hexdigest(),
        "sha1: %s" % hashlib.sha1(b).hexdigest(),
        "sha256: %s" % hashlib.sha256(b).hexdigest(),
        "size: %d" % len(b),
        "type: %s" % kind,
        "entropy: %.3f" % entropy(b),
        "dumps: %s" % ", ".join(["%s-summary.txt" % prefix] + files),
    ]
    put("summary", summary)
    return ["%s-summary.txt" % prefix] + files[:-1]


def load(sha=None, path=None):
    """(bytes, sha256, origin line). The bytes stay in memory. Raises Bad."""
    if path is not None:
        real = os.path.realpath(path)
        if not tc.under(real, os.path.realpath(tc.store())):
            raise Bad("--file must be a file in the samples store")
        p = real
    else:
        try:
            p = tc.sample_file(sha)
        except ValueError as e:
            raise Bad(str(e))
    try:
        if os.path.getsize(p) > MAX_SAMPLE:
            raise Bad("sample is over %d MiB" % (MAX_SAMPLE >> 20))
        with open(p, "rb") as f:
            b = f.read(MAX_SAMPLE + 1)
    except OSError as e:
        raise Bad("cannot read the sample (%s)" % type(e).__name__)
    got = hashlib.sha256(b).hexdigest()
    if sha is not None and got != sha:
        raise Bad("store file does not match its sha256 (index stale or file changed): got %s" % got)
    return b, got, "store sample %s" % got


def cmd_index():
    """Rename each file the user placed to its sha256 (0400, no exec bit) and
    rewrite index.tsv: sha256, the name it was placed under (data only), type."""
    sd = tc.store()
    if not os.path.isdir(sd):
        raise Bad("no samples store at %s (create it and place samples there; THREAT_CREW_STORE overrides)" % sd)
    old = tc.read_index(sd)
    rows = {}
    for name in sorted(os.listdir(sd)):
        p = os.path.join(sd, name)
        if name.startswith(".") or name == "index.tsv" or os.path.islink(p) or not os.path.isfile(p):
            continue
        os.chmod(p, 0o400)
        h = hashlib.sha256()
        with open(p, "rb") as f:
            head = f.read(65536)
            h.update(head)
            for chunk in iter(lambda: f.read(1 << 20), b""):
                h.update(chunk)
        sha = h.hexdigest()
        placed = old.get(sha, (name, ""))[0] if name == sha else name
        if name != sha:
            if os.path.exists(os.path.join(sd, sha)):
                sys.stderr.write("a placed file duplicates sample %s; left in place\n" % sha)
                continue
            os.rename(p, os.path.join(sd, sha))
        placed = re.sub(r"[\t\r\n]", " ", placed)
        rows[sha] = "%s\t%s\t%s\n" % (sha, placed, magic(head))
    tmp = os.path.join(sd, ".index.tsv.tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write("".join(rows[k] for k in sorted(rows)))
    os.replace(tmp, os.path.join(sd, "index.tsv"))
    try:
        os.chmod(sd, 0o700)
    except OSError:
        pass
    print("indexed %d sample%s in the store" % (len(rows), "" if len(rows) == 1 else "s"))
    for k in sorted(rows):
        print(rows[k].rstrip("\n"))
    return 0


def args_of(argv, flags, switches=()):
    out, rest = {}, list(argv)
    while rest:
        a = rest.pop(0)
        if a in switches:
            out[a] = True
        elif a in flags and rest:
            out[a] = rest.pop(0)
        else:
            raise Bad("unexpected argument %r" % a)
    return out


def cmd_dump(argv):
    a = args_of(argv, ("--case", "--sample", "--file", "--member", "--hexdump-kb", "--repo"))
    slug = a.get("--case", "")
    if not tc.SLUG_RE.match(slug):
        raise Bad("--case <slug> is required ([a-z0-9-])")
    if ("--sample" in a) == ("--file" in a):
        raise Bad("give one of --sample <sha256> or --file <store path>")
    kb = int(a.get("--hexdump-kb", "64"))
    if not 1 <= kb <= 4096:
        raise Bad("--hexdump-kb must be 1..4096")
    repo = tc.repo_root(a.get("--repo") or os.getcwd())
    if not repo:
        raise Bad("not inside a git repository (run it from the case repo or pass --repo)")
    try:
        d = tc.dumps_dir(repo, slug)
    except (ValueError, OSError) as e:
        raise Bad(str(e))
    b, sha, origin = load(sha=a.get("--sample"), path=a.get("--file"))
    prefix = sha[:12]
    if "--member" in a:
        n = int(a["--member"])
        kind = magic(b)
        b = member_bytes(b, kind, n)
        prefix += "-m%d" % n
        origin += ", member %d (read in memory)" % n
    for name in write_dumps(d, prefix, b, kb, origin):
        print("cases/%s/dumps/%s" % (slug, name))
    return 0


def cmd_yara_scan(argv):
    a = args_of(argv, ("--rules", "--sample", "--member"))
    if "--rules" not in a or "--sample" not in a:
        raise Bad("yara-scan needs --rules <file> --sample <sha256>")
    try:
        import yara  # yara-python, optional
    except ImportError:
        print("NOT-VERIFIED yara-python not installed")
        return 3
    b, _, _ = load(sha=a["--sample"])
    if "--member" in a:
        b = member_bytes(b, magic(b), int(a["--member"]))
    try:
        rules = yara.compile(filepath=a["--rules"])
    except Exception as e:  # yara.SyntaxError and friends
        print("NOT-VERIFIED rules do not compile (%s)" % type(e).__name__)
        return 3
    hits = sorted({m.rule for m in rules.match(data=b, timeout=60)})
    if hits:
        print("MATCH %s" % ",".join(hits))
        return 0
    print("NOMATCH")
    return 1


def main(argv):
    try:
        if len(argv) >= 2 and argv[1] == "index" and len(argv) == 2:
            return cmd_index()
        if len(argv) >= 2 and argv[1] == "dump":
            return cmd_dump(argv[2:])
        if len(argv) >= 2 and argv[1] == "yara-scan":
            return cmd_yara_scan(argv[2:])
        raise Bad("usage: extract.py index | dump --case <slug> (--sample <sha256> | --file <store path>) "
                  "[--member <n>] [--hexdump-kb <n>] [--repo <dir>] | yara-scan --rules <file> --sample <sha256> "
                  "[--member <n>]")
    except Bad as e:
        sys.stderr.write("extract.py: %s\n" % e)
        return 2
    except ValueError as e:
        sys.stderr.write("extract.py: bad value (%s)\n" % e)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
