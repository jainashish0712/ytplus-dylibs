#!/usr/bin/env python3
# Fails CI if a dylib could not load in LiveContainer (non-jailbroken iOS, tweaks dlopen'ed by TweakLoader):
# it must be a Mach-O dylib with a plain arm64 slice, and every dependency must be a system library or the
# Substrate framework LiveContainer ships (@rpath/CydiaSubstrate.framework). Rootful/rootless jailbreak paths fail.
# Usage: check-dylib.py file.dylib [...]
import struct, sys

CPU_ARM64, MH_DYLIB = 0x0100000C, 6
ALLOWED = ("/usr/lib/", "/System/Library/", "@rpath/CydiaSubstrate.framework/CydiaSubstrate")
DEP_CMDS = {0xC, 0x18, 0x1F, 0x23}  # LOAD, LOAD_WEAK, REEXPORT, LAZY/UPWARD (compared without the LC_REQ_DYLD bit)


def arm64_slice(d):
    if d[:4] == b"\xca\xfe\xba\xbe":  # fat
        for i in range(struct.unpack_from(">I", d, 4)[0]):
            cpu, sub, off = struct.unpack_from(">3I", d, 8 + 20 * i)
            if cpu == CPU_ARM64 and sub & 0xFF == 0:
                return off
        return None
    if d[:4] == b"\xcf\xfa\xed\xfe":
        cpu, sub = struct.unpack_from("<2I", d, 4)
        return 0 if cpu == CPU_ARM64 and sub & 0xFF == 0 else None
    return None


def check(path):
    d = open(path, "rb").read()
    off = arm64_slice(d)
    if off is None:
        return ["no plain arm64 Mach-O slice (arm64e-only or not a Mach-O)"]
    _, _, _, ftype, ncmds, _, _ = struct.unpack_from("<7I", d, off)
    errors = [] if ftype == MH_DYLIB else [f"filetype {ftype} is not MH_DYLIB"]
    p, deps = off + 32, []
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<2I", d, p)
        if cmd & 0x7FFFFFFF in DEP_CMDS:
            name_off = struct.unpack_from("<I", d, p + 8)[0]
            deps.append(d[p + name_off:p + size].split(b"\0")[0].decode())
        p += size
    errors += [f"dependency LiveContainer cannot provide: {dep}" for dep in deps if not dep.startswith(ALLOWED)]
    print(f"{path}: arm64 dylib, {len(deps)} deps" + (", uses CydiaSubstrate (LiveContainer provides it)"
                                                      if any("CydiaSubstrate" in x for x in deps) else ""))
    return errors


failed = False
for path in sys.argv[1:]:
    for err in check(path):
        print(f"::error::{path}: {err}")
        failed = True
sys.exit(1 if failed or len(sys.argv) < 2 else 0)
