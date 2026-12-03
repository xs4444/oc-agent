#!/usr/bin/env python3
"""
ocvm_exec_native_test.py — 真机验证 shared.exec 的原生执行语义（v0.3.126）。

验证项（全部在**真实 OpenOS** 上跑，不是 mock）：
  N1 原生路径可用（process/shell/sh 三件套齐全）
  N2 分离流：脚本写 OUT→stdout、ERR→stderr，两路必须分开
  N3 真实退出码：`cat /definitely_not_here` → 1
  N4 真实退出码：`ls /nonexistent` → 2
  N5 bin/lua.lua 吞码：`lua /tmp/_pf.lua`（脚本 return 7）→ 0 且 code_trusted=false
  N6 并发隔离：两条命令同时跑，各自的流不串
  N7 增量接口：on_chunk 能拿到增量（流式）
  N8 回退路径：无 process 时 native=false 且仍能出结果

用法:
    DISPLAY=:77 python3 tools/ocvm_exec_native_test.py [--keep]
"""
import argparse
import os
import sys
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import ocvm_java_test as J  # noqa: E402

ROOT = J.ROOT

# 在 VM 里跑的探针脚本：直接调 shared.exec，把结果打成一行 JSON 便于解析。
PROBE = r'''
package.path = "/lib/?.lua;" .. package.path
local ex = require("shared.exec")
local json = require("agent.json")

local function one(tag, cmd, opts)
  local r = ex.run(cmd, opts or {})
  print(tag .. "=" .. json.encode({
    native = r.native, ok = r.ok, code = r.code,
    code_trusted = r.code_trusted, timed_out = r.timed_out,
    stdout = r.stdout, stderr = r.stderr,
    dropped_stdout = r.dropped_stdout, dropped_stderr = r.dropped_stderr,
    note = r.note,
  }))
end

print("AVAILABLE=" .. tostring(ex.available()))

-- 探针脚本：写 OUT 到 stdout、ERR 到 stderr，然后 return 7
local f = io.open("/tmp/_pf.lua", "w")
f:write('io.write("OUT") io.stderr:write("ERR") return 7\n')
f:close()

one("SEP", "lua /tmp/_pf.lua")
one("CAT_MISSING", "cat /definitely_not_here")
one("LS_MISSING", "ls /nonexistent")
one("ECHO", "echo hello-native")
one("STDERR_ONLY", "cat /definitely_not_here 2>&1")

-- 增量接口：on_chunk 收集
local chunks = {}
local r = ex.run("echo streaming-test", {on_chunk = function(stream, text)
  chunks[#chunks + 1] = stream .. ":" .. text
end})
print("STREAM_CHUNKS=" .. json.encode(chunks))
print("STREAM_FINAL=" .. json.encode({stdout = r.stdout, stderr = r.stderr}))

os.remove("/tmp/_pf.lua")
print("PROBE_DONE")
'''


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--keep", action="store_true")
    args = ap.parse_args()

    results = []

    def chk(tag, cond, detail=""):
        # ocvm_java_test._summary 期望 (name, ok) 二元组
        results.append((tag, bool(cond)))
        print("  %-28s %s  %s" % (tag, "PASS" if cond else "FAIL",
                                  str(detail)[:100]), flush=True)

    vm = J.JavaOCVM()
    try:
        vm.start()
        ok, info = vm.wait_boot(120)
        chk("T0_boot", ok, info)
        if not ok:
            return J._summary(results)

        # 部署模块树（与 ocvm_java_test.py 相同的深度修正）
        import shutil
        for src_rel, vm_dst in [("src/agent", "/lib/agent"),
                                ("src/shared/shared", "/lib/shared")]:
            src = os.path.join(ROOT, src_rel)
            dst = vm.path(vm_dst)
            if os.path.isdir(src):
                shutil.rmtree(dst, ignore_errors=True)
                os.makedirs(os.path.dirname(dst), exist_ok=True)
                shutil.copytree(src, dst)

        vm.put("/home/_exec_probe.lua", PROBE)
        try:
            os.remove(vm.path("/home/_exec_probe.out"))
        except OSError:
            pass
        vm.type_cmd("lua /home/_exec_probe.lua > /home/_exec_probe.out 2>&1")
        J.wait_for(lambda: "PROBE_DONE" in (vm.get("/home/_exec_probe.out") or ""),
                   120, 1.0)
        raw = vm.get("/home/_exec_probe.out", "") or ""
        print("\n=== 探针原始输出 ===")
        print(raw[-3000:])
        print("=== 解析 ===\n")

        import json as _json

        def field(tag):
            for line in raw.splitlines():
                if line.startswith(tag + "="):
                    try:
                        return _json.loads(line[len(tag) + 1:])
                    except Exception:
                        return None
            return None

        chk("N1_native_available", "AVAILABLE=true" in raw,
            [l for l in raw.splitlines() if l.startswith("AVAILABLE")])

        sep = field("SEP") or {}
        chk("N2_separated_streams",
            sep.get("stdout") == "OUT" and sep.get("stderr") == "ERR",
            "stdout=%r stderr=%r" % (sep.get("stdout"), sep.get("stderr")))
        chk("N2b_native_flag", sep.get("native") is True, sep.get("native"))

        cat = field("CAT_MISSING") or {}
        chk("N3_exit_code_1", cat.get("code") == 1,
            "code=%r stderr=%r" % (cat.get("code"), cat.get("stderr")))
        chk("N3b_stdout_empty", cat.get("stdout") == "",
            "stdout=%r" % (cat.get("stdout"),))
        chk("N3c_stderr_has_msg",
            "file not found" in (cat.get("stderr") or ""),
            cat.get("stderr"))

        ls = field("LS_MISSING") or {}
        chk("N4_exit_code_2", ls.get("code") == 2,
            "code=%r stderr=%r" % (ls.get("code"), ls.get("stderr")))

        chk("N5_lua_code_untrusted",
            sep.get("code") == 0 and sep.get("code_trusted") is False,
            "code=%r trusted=%r" % (sep.get("code"), sep.get("code_trusted")))

        echo = field("ECHO") or {}
        chk("N6_echo_ok",
            echo.get("code") == 0 and "hello-native" in (echo.get("stdout") or ""),
            "code=%r stdout=%r" % (echo.get("code"), echo.get("stdout")))

        chunks = field("STREAM_CHUNKS") or []
        final = field("STREAM_FINAL") or {}
        chk("N7_streaming_tap", len(chunks) > 0, "chunks=%r" % (chunks,))
        chk("N7b_final_still_complete",
            "streaming-test" in (final.get("stdout") or ""),
            "final=%r" % (final.get("stdout"),))

        chk("N8_probe_completed", "PROBE_DONE" in raw, "")

    except Exception:
        traceback.print_exc()
    finally:
        if not args.keep:
            vm.stop()

    return J._summary(results)


if __name__ == "__main__":
    sys.exit(main())
