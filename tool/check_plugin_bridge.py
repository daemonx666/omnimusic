"""Exercise a locally built OmniMusic QuickJS library with tracked callbacks.

This uses only in-process synthetic strings. No audio, network or credentials
are needed. Pass the native library from your own trusted build.
"""

import argparse
import ctypes as c
from pathlib import Path


def check(library):
    lib = c.CDLL(str(library.resolve(strict=True)))
    callback = c.CFUNCTYPE(c.c_void_p, c.c_char_p)
    release = c.CFUNCTYPE(None, c.c_void_p)
    pending = {}
    errors = []
    counts = {"allocated": 0, "released": 0, "rejected": 0}

    @callback
    def make(raw):
        if raw == b"bad":
            counts["rejected"] += 1
            return None
        if raw != b"ping":
            errors.append("input")
        # Retain each distinct Python-owned buffer until it comes back to the
        # release callback. The bridge may copy it but may never call free().
        buf = c.create_string_buffer(b"pong")
        address = c.addressof(buf)
        pending[address] = buf
        counts["allocated"] += 1
        return address

    @release
    def drop(address):
        if pending.pop(address, None) is None:
            errors.append("unknown address")
        else:
            counts["released"] += 1

    lib.omni_create_v2.argtypes = [c.c_int, callback, release]
    lib.omni_create_v2.restype = c.c_void_p
    lib.omni_eval.argtypes = [c.c_void_p, c.c_char_p, c.c_int]
    lib.omni_eval.restype = c.c_char_p
    lib.omni_failed.argtypes = [c.c_void_p]
    lib.omni_failed.restype = c.c_int
    lib.omni_destroy.argtypes = [c.c_void_p]
    lib.omni_destroy.restype = None
    if lib.omni_create_v2(3000, callback(), drop) or lib.omni_create_v2(3000, make, release()):
        raise RuntimeError("Missing ownership callback was accepted")
    code = rb"""(() => {
      for (let i = 0; i < 128; ++i) {
        if (_digest("ping") !== "pong") return "wrong output";
        try { _digest("bad"); return "bad accepted"; }
        catch (e) { if (!(e instanceof TypeError)) return "bad error"; }
        try { _digest("bad\x00data"); return "NUL accepted"; }
        catch (e) { if (!(e instanceof RangeError)) return "bad size"; }
      }
      return "ok";
    })()"""
    for _ in range(8):
        js = lib.omni_create_v2(3000, make, drop)
        if not js:
            raise RuntimeError("QuickJS engine could not start")
        try:
            output = lib.omni_eval(js, code, 0)
            if output != b"ok" or lib.omni_failed(js):
                raise RuntimeError(f"Unexpected bridge result {output!r}")
        finally:
            lib.omni_destroy(js)
        if pending or errors:
            raise RuntimeError(f"Outstanding {len(pending)}, invalid callbacks {len(errors)}")
    if counts != dict(allocated=1024, released=1024, rejected=1024):
        raise RuntimeError(f"Unexpected counts {counts!r}")
    print("8 engines", counts, "outstanding", len(pending), "mismatches", len(errors))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("library", type=Path, help="Path to a local OmniMusic native library")
    check(parser.parse_args().library)
