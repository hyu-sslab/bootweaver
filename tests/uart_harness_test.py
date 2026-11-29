#!/usr/bin/env python3
"""Regression tests for the UART input harness (scripts/run/uart_harness.py).

Runs without QEMU: tests/fake_guest.py stands in for the guest. The cases cover a gate that opens early or late in the
time budget, a surface that never comes up, an emulator without RX counters, the interrupt plan (present, absent,
unusable), and a command that must not be buried behind empty prompts.

Usage: python3 tests/uart_harness_test.py     (exit code 0 when every case passes)
"""
import json
import os
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
HARNESS = os.path.join(ROOT, "scripts", "run", "uart_harness.py")
GUEST = os.path.join(HERE, "fake_guest.py")
PROMPT = "S-BOOT # "


def run_case(name: str, guest_args: list, timeout: float = 4.0, plan=None):
    workdir = tempfile.mkdtemp(prefix="uart-harness-")
    console = os.path.join(workdir, "console.txt")
    inlog = os.path.join(workdir, "input.txt")
    summary = os.path.join(workdir, "input_summary.json")
    plan_path = None
    if plan is not None:
        plan_path = os.path.join(workdir, "input_plan.json")
        with open(plan_path, "w", encoding="utf-8") as fh:
            json.dump(plan, fh)

    cmd = [sys.executable, HARNESS,
           "--console", console, "--input-log", inlog, "--summary", summary,
           "--timeout", str(timeout), "--cmd", "help",
           "--prompt-token", PROMPT, "--surface", "shell"]
    if plan_path:
        cmd += ["--plan", plan_path]
    cmd += ["--", sys.executable, GUEST] + guest_args

    proc = subprocess.run(cmd, capture_output=True, timeout=timeout + 20)
    with open(summary, encoding="utf-8") as fh:
        got = json.load(fh)
    with open(console, "rb") as fh:
        text = fh.read().decode("latin-1")
    got["_console"] = text
    got["_prompts"] = text.count(PROMPT)
    got["_stderr"] = proc.stderr.decode("latin-1")
    return name, got, workdir


def check(name: str, got: dict, expected: dict) -> bool:
    problems = []
    for key, want in expected.items():
        have = got.get(key)
        if have != want:
            problems.append(f"    {key}: expected {want!r} / actual {have!r}")
    if problems:
        print(f"[FAIL] {name}")
        print("\n".join(problems))
        return False
    print(f"[PASS] {name}")
    return True


def main() -> int:
    gate_count = 10
    plan = {"autoboot_interrupt": {"bytes": "\\r", "count": gate_count,
                                   "contiguous": True, "empty_poll_budget": 0,
                                   "gate_addr": "0xf4844f7c",
                                   "evidence": "test"}}
    unusable_plans = (
        ("bytes without count", {"autoboot_interrupt": {"bytes": "\\r"}}),
        ("count without bytes", {"autoboot_interrupt": {"count": 3}}),
        ("count is 0", {"autoboot_interrupt": {"bytes": "\\r", "count": 0}}),
        ("autoboot_interrupt is empty", {"autoboot_interrupt": {}}),
        ("a plan that is not an object", [1, 2, 3]),
    )
    gate = ["--gate-count", str(gate_count), "--prompt", PROMPT]
    quick = ["--gate-count", "3", "--prompt", PROMPT]
    cases = {
        "A": ("A the gate opens inside the window (0.8 s)",
              ["--gate-at", "0.8", *gate, "--run", "4", "--rx-report"], 4.0, plan),
        # The gate opens at 80% of the budget; the harness must still supply the pattern and report the prompt honestly.
        "B": ("B the gate opens late (80% of the budget)",
              ["--gate-at", "3.2", *gate, "--run", "5", "--rx-report"], 4.0, plan),
        "C": ("C the surface never comes up: no command is sent",
              ["--gate-at", "0.8", *gate, "--run", "4", "--rx-report", "--never-prompt"], 3.0, plan),
        "D": ("D the emulator reports no RX activity: the fallback still reaches the surface",
              ["--gate-at", "1.2", *gate, "--run", "4"], 4.0, plan),
        "E": ("E the command is not buried behind empty prompt lines",
              ["--gate-at", "0.8", *gate, "--run", "4", "--rx-report"], 4.0, plan),
        "F": ("F the derived gate properties appear in the summary",
              ["--gate-at", "0.8", *gate, "--run", "3", "--rx-report"], 3.0, plan),
        # No input_plan.json means no derived gate: the harness offers no interrupt pattern of its own.
        "G": ("G without a plan file not one interrupt byte is sent",
              ["--gate-at", "0.5", *quick, "--run", "2.5", "--rx-report"], 2.5, None),
        # A bootloader without a gate shows its prompt by itself and the command is typed exactly once.
        "I": ("I no gate and no plan: only the command is sent, once, when the prompt shows",
              ["--gate-at", "0.5", "--gate-count", "0", "--prompt", PROMPT, "--run", "2.5", "--rx-report"], 2.5, None),
    }
    for index, (label, bad_plan) in enumerate(unusable_plans):
        cases["H%d" % index] = (f"H unusable plan ({label}): nothing is completed from a default and nothing is sent",
                                ["--gate-at", "0.5", *quick, "--run", "1.8", "--rx-report"], 1.8, bad_plan)

    with ThreadPoolExecutor(max_workers=len(cases)) as pool:
        futures = {key: pool.submit(run_case, *spec) for key, spec in cases.items()}
        results = {key: future.result() for key, future in futures.items()}

    ok = True
    name, got, _ = results["A"]
    ok &= check(name, got, {"prompt_seen": True, "command_sent": True, "command_blind": False, "input_starved": False})
    name, got, _ = results["B"]
    ok &= check(name, got, {"prompt_seen": True, "command_sent": True, "command_blind": False})
    name, got, _ = results["C"]
    ok &= check(name, got, {"prompt_seen": False, "command_sent": False})
    name, got, _ = results["D"]
    ok &= check(name, got, {"prompt_seen": True, "command_sent": True, "rx_reported": False})

    name, got, _ = results["E"]
    if got["_prompts"] > 6:
        print(f"[FAIL] {name}\n    the prompt was printed {got['_prompts']} times: "
              f"the remaining pattern is consumed as empty command lines")
        ok = False
    elif "Following commands are supported" not in got["_console"]:
        print(f"[FAIL] {name}\n    the command did not run")
        ok = False
    else:
        print(f"[PASS] {name} ({got['_prompts']} prompts)")

    name, got, _ = results["F"]
    ok &= check(name, got, {"count": gate_count, "contiguous": True, "empty_poll_budget": 0,
                            "source": "derived", "gate_addr": "0xf4844f7c"})

    name, got, workdir = results["G"]
    ok &= check(name, got, {"source": "absent", "plan_note": "no input_plan.json",
                            "bytes_sent": 0, "supply_attempts": 0, "input_offered": False,
                            "input_starved": False, "prompt_seen": False,
                            "command_sent": False, "count": 0, "pattern": ""})
    with open(os.path.join(workdir, "input.txt"), encoding="utf-8") as fh:
        inlog = fh.read()
    if "interrupt pattern: none" in inlog and "autoboot interrupt attempt" not in inlog:
        print("[PASS] G2 the input log says there is no pattern and records no attempt")
    else:
        print("[FAIL] G2 the input log does not say there is no pattern, or an attempt is recorded")
        ok = False

    for index in range(len(unusable_plans)):
        name, got, _ = results["H%d" % index]
        ok &= check(name, got, {"source": "absent", "bytes_sent": 0, "supply_attempts": 0,
                                "prompt_seen": False, "command_sent": False})

    name, got, _ = results["I"]
    ok &= check(name, got, {"source": "absent", "prompt_seen": True, "command_sent": True,
                            "command_blind": False, "supply_attempts": 0,
                            "bytes_sent": len(b"help\r"), "input_offered": True,
                            "input_starved": False})
    if "Following commands are supported" not in got["_console"]:
        print("[FAIL] I2 the command did not run")
        ok = False
    else:
        print("[PASS] I2 the command ran")

    print()
    print("all passed" if ok else "some cases failed")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
