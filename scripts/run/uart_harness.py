#!/usr/bin/env python3
"""uart_harness.py - drive the guest's UART from OUTSIDE the emulator."""
import argparse
import json
import os
import re
import subprocess
import sys
import threading
import time

DEFAULT_INTERVAL = 0.05     # polling step; small so the prompt is noticed quickly
MIN_RESEND = 0.3            # gap between two refills; polling is faster than typing
QUIET_RESEND = 0.4          # fallback: console silent this long -> firmware is waiting
MAX_REFILLS = 40            # bound on how much we may pour in; reported when hit
QUIET_WINDOW_S = 10.0

RX_REPORT = re.compile(
    r"BOOTWEAVER-RX\s+s=(\d+)\s+e=(\d+)\s+p=(\d+)\s+q=(\d+)")
HOST_LINE = re.compile(r"^qemu-system-[\w-]+: ")
MARK_WINDOW = 4096          # console tail searched for a mark token on each newline


def load_plan(path):
    """The derived input plan, or an honest "none"."""
    plan = {
        "byte": "",
        "count": 0,
        "contiguous": True,
        "empty_poll_budget": 0,
        "one_shot": True,
        "gate_addr": None,
        "source": "absent",
        "evidence": "",
        "note": "",
    }
    if not path or not os.path.exists(path):
        plan["note"] = "no input_plan.json"
        return plan
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        plan["note"] = "input_plan.json could not be read"
        return plan
    gate = data.get("autoboot_interrupt") if isinstance(data, dict) else None
    if not isinstance(gate, dict) or not gate:
        plan["note"] = "input_plan.json has no autoboot_interrupt"
        return plan
    raw = gate.get("bytes")
    count = gate.get("count")
    if not (isinstance(raw, str) and raw and isinstance(count, int)
            and not isinstance(count, bool) and count > 0):
        plan["note"] = "autoboot_interrupt needs both bytes and count"
        return plan
    try:
        plan["byte"] = raw.encode().decode("unicode_escape")
    except UnicodeError:
        plan["note"] = "autoboot_interrupt bytes could not be decoded"
        return plan
    plan["count"] = count
    if isinstance(gate.get("contiguous"), bool):
        plan["contiguous"] = gate["contiguous"]
    if isinstance(gate.get("empty_poll_budget"), int) and gate["empty_poll_budget"] >= 0:
        plan["empty_poll_budget"] = gate["empty_poll_budget"]
    if isinstance(gate.get("one_shot"), bool):
        plan["one_shot"] = gate["one_shot"]
    plan["gate_addr"] = gate.get("gate_addr")
    plan["evidence"] = gate.get("evidence", "")
    plan["source"] = "derived"
    return plan


class Guest:
    """QEMU plus the two things we learn from it: console text and RX reports."""

    def __init__(self, argv):
        self.proc = subprocess.Popen(argv, stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE)
        self.lock = threading.Lock()
        self.seen = bytearray()          # console tail, for prompt matching
        self.console_len = 0             # total, not just the retained tail
        self.rx_served = None
        self.rx_empty = None
        self.rx_polls = None
        self.rx_pending = None
        self.rx_reports = 0
        self.poll_samples = []           # (wall clock, polls) for every report
        self.t0 = time.time()
        self.host_log = None             # open file or None
        self.host_lines = 0
        self.marks = {}                  # name -> {"token": bytes, "epoch": float|None}

    def check_marks(self):
        """Stamp the first time each mark token shows on the console (lock held)."""
        for spec in self.marks.values():
            if spec["epoch"] is None:
                at = self.seen.find(spec["token"],
                                    max(0, len(self.seen) - MARK_WINDOW - len(spec["token"])))
                if at >= 0:
                    spec["epoch"] = time.time()

    def start_readers(self, console_file):
        threading.Thread(target=self._pump_stdout, args=(console_file,),
                         daemon=True).start()
        threading.Thread(target=self._pump_stderr, daemon=True).start()

    def _pump_stdout(self, console_file):
        while True:
            chunk = self.proc.stdout.read(1)
            if not chunk:
                return
            console_file.write(chunk)
            with self.lock:
                self.seen.extend(chunk)
                self.console_len += 1
                if len(self.seen) > 65536:      # only the tail is ever matched
                    del self.seen[:32768]
                if chunk == b"\n" and self.marks:
                    self.check_marks()

    def _pump_stderr(self):
        """Parse the RX report, then pass every line through untouched."""
        for raw in self.proc.stderr:
            text = raw.decode("utf-8", errors="replace")
            if self.host_log is not None and HOST_LINE.match(text):
                self.host_log.write(f"{time.time():.6f} {text.rstrip(chr(10))}\n")
                self.host_log.flush()
                self.host_lines += 1
            match = RX_REPORT.search(text)
            if match:
                with self.lock:
                    (self.rx_served, self.rx_empty,
                     self.rx_polls, self.rx_pending) = (int(g) for g in match.groups())
                    self.rx_reports += 1
                    self.poll_samples.append((time.time(), self.rx_polls))
            try:
                sys.stderr.buffer.write(raw)
                sys.stderr.buffer.flush()
            except (BrokenPipeError, ValueError):
                pass

    def snapshot(self):
        with self.lock:
            return {
                "console_len": self.console_len,
                "served": self.rx_served,
                "pending": self.rx_pending,
                "polls": self.rx_polls,
                "reports": self.rx_reports,
                "have_reports": self.rx_reports > 0,
            }

    def prompt_seen(self, token):
        if not token:
            return False
        with self.lock:
            return token.encode() in self.seen


def parked_on_input(samples, ended, quiet_since, started):
    """True/False/None: was the firmware found waiting on its console input?"""
    elapsed = ended - started
    if not samples or elapsed < 1.0:
        return None
    window = min(QUIET_WINDOW_S, elapsed / 4.0)
    since = ended - window
    if quiet_since > since:
        return False                       # the console was still moving: not parked
    before = 0
    for t, polls in samples:
        if t <= since:
            before = polls
    grew = any(t > since and polls > before for t, polls in samples)
    return bool(grew)


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--console", required=True)
    parser.add_argument("--input-log", required=True)
    parser.add_argument("--plan", default=None)
    parser.add_argument("--summary", default=None,
                        help="where to write the machine-readable run summary; "
                             "defaults to input_summary.json beside the input log")
    parser.add_argument("--timeout", type=float, default=8.0)
    parser.add_argument("--cmd", default="help")
    parser.add_argument("--prompt-token", default=None,
                        help="console text meaning the surface is up; when seen, "
                             "the harness stops interrupting and sends the command")
    parser.add_argument("--surface", default="shell")
    parser.add_argument("--host-log", default=None,
                        help="copy QEMU's diagnostic lines here, each with a wall-clock epoch")
    parser.add_argument("--mark", action="append", default=[], metavar="NAME=TOKEN",
                        help="record when TOKEN first appears on the console")
    parser.add_argument("--stop-file", default=None,
                        help="end the run as soon as this file exists")
    parser.add_argument("qemu", nargs=argparse.REMAINDER)
    return parser.parse_args()


class HarnessRun:
    """One emulator run: supply the interrupt pattern, send the command at the prompt, then collect."""

    def __init__(self, args, qemu):
        self.args = args
        self.plan = load_plan(args.plan)
        self.pattern = (self.plan["byte"] * self.plan["count"]).encode()
        self.summary_path = args.summary or os.path.join(
            os.path.dirname(os.path.abspath(args.input_log)), "input_summary.json")
        self.console = open(args.console, "wb", buffering=0)
        self.input_log = open(args.input_log, "w", encoding="utf-8")
        self.guest = Guest(qemu)
        self.sent_bytes = 0
        self.sent_since_report = 0
        self.refills = 0
        self.state = "SUPPLY"
        self.prompt_at = None
        self.command_sent = False
        self.supply_capped = False
        self.last_send = 0.0
        self.last_console_len = 0
        self.last_reports_seen = 0
        self.exit_code = None
        self.early_exit = None
        self.offer_input = args.surface != "none"
        self.offer_pattern = self.offer_input and bool(self.pattern)
        self.started = time.time()
        self.last_console_change = self.started
        self.ended = None

    def note(self, text):
        self.input_log.write(text)
        self.input_log.flush()

    def send(self, data, note):
        try:
            self.guest.proc.stdin.write(data)
            self.guest.proc.stdin.flush()
        except (BrokenPipeError, ValueError):
            return False
        self.sent_bytes += len(data)
        self.sent_since_report += len(data)
        self.note(f"{time.time():.3f} {note}: {data!r}\n")
        return True

    def start(self):
        plan = self.plan
        self.input_log.write("# input sent by the harness (not made by the emulator)\n")
        if self.pattern:
            self.note(f"# interrupt pattern: {plan['byte']!r} x{plan['count']} ({plan['source']}, "
                      f"contiguous={plan['contiguous']}, empty_poll_budget={plan['empty_poll_budget']})\n")
        else:
            self.note(f"# interrupt pattern: none ({plan['source']}: {plan['note']}) - no derived gate, "
                      "so no interrupt is sent\n")
        if self.args.host_log:
            self.guest.host_log = open(self.args.host_log, "w", encoding="utf-8")
        for spec in self.args.mark:
            name, _, token = spec.partition("=")
            if name and token:
                self.guest.marks.setdefault(name, {"token": token.encode(), "epoch": None})
        self.guest.start_readers(self.console)
        self.started = time.time()
        self.last_console_change = self.started
        if not self.offer_input:
            self.state = "COLLECT"
            self.note("# no surface (--surface none) - sending no input, reading the console only\n")
        if self.offer_input and not self.pattern:
            self.note("# no derived gate - sending no interrupt and waiting for the prompt "
                      "(when it appears, the command is sent once)\n")
            print(f"[bootweaver] run: no derived input gate ({plan['note']}), so no interrupt pattern is sent; "
                  "if the surface stays closed, the Firmware Analyzer must derive input_plan.json",
                  file=sys.stderr)
        if self.offer_pattern and self.send(self.pattern, "autoboot interrupt attempt (first supply)"):
            self.last_send = self.started
            self.refills = 1

    def observe(self, now):
        if self.guest.marks:
            with self.guest.lock:
                self.guest.check_marks()
        snap = self.guest.snapshot()
        if snap["console_len"] != self.last_console_len:
            self.last_console_len = snap["console_len"]
            self.last_console_change = now
        if snap["reports"] != self.last_reports_seen:
            self.last_reports_seen = snap["reports"]
            self.sent_since_report = 0
        return snap

    def supply(self, now, snap):
        """SUPPLY state: refill the interrupt pattern until the prompt appears; True when it did."""
        if self.guest.prompt_seen(self.args.prompt_token):
            self.prompt_at = now - self.started
            self.state = "DISPATCH"
            return True
        if not self.offer_pattern:
            return False
        if self.refills < MAX_REFILLS and now - self.last_send >= MIN_RESEND:
            if snap["have_reports"]:
                due = (snap["pending"] or 0) + self.sent_since_report < self.plan["count"]
            else:
                due = now - self.last_console_change >= QUIET_RESEND
            if due and self.send(self.pattern, "autoboot interrupt attempt"):
                self.last_send = now
                self.refills += 1
        elif self.refills >= MAX_REFILLS and not self.supply_capped:
            self.supply_capped = True
            self.note(f"# supply limit of {MAX_REFILLS} reached - no more refills, waiting for the prompt only\n")
        return False

    def loop(self):
        deadline = self.started + self.args.timeout
        while time.time() < deadline:
            self.exit_code = self.guest.proc.poll()
            if self.exit_code is not None:
                break
            if self.args.stop_file and os.path.exists(self.args.stop_file):
                self.early_exit = "stop_file"
                break
            now = time.time()
            snap = self.observe(now)
            if self.state == "SUPPLY":
                if self.supply(now, snap):
                    continue
            elif self.state == "DISPATCH":
                if self.args.surface == "shell" and not self.command_sent:
                    self.command_sent = self.send(self.args.cmd.encode() + b"\r",
                                                  "command (after the prompt was seen)")
                self.state = "COLLECT"
            time.sleep(DEFAULT_INTERVAL)

    def stop(self):
        if self.prompt_at is None and self.guest.prompt_seen(self.args.prompt_token):
            self.prompt_at = time.time() - self.started
        self.ended = time.time()
        if self.exit_code is None:
            self.guest.proc.terminate()
            try:
                self.guest.proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.guest.proc.kill()
            self.exit_code = 124
        time.sleep(0.2)  # let the reader threads drain the pipes
        with self.guest.lock:
            if self.guest.marks:
                self.guest.check_marks()
            if self.guest.console_len != self.last_console_len:
                self.last_console_change = time.time()
        self.console.close()
        if self.guest.host_log is not None:
            self.guest.host_log.close()

    def summary(self):
        plan, guest, snap = self.plan, self.guest, self.guest.snapshot()
        summary = {
            "pattern": plan["byte"],
            "count": plan["count"],
            "source": plan["source"],
            "contiguous": plan["contiguous"],
            "empty_poll_budget": plan["empty_poll_budget"],
            "gate_addr": plan["gate_addr"],
            "surface": self.args.surface,
            "prompt_token": self.args.prompt_token or "",
            "timeout_s": self.args.timeout,
            "elapsed_s": round(time.time() - self.started, 3),
            "bytes_sent": self.sent_bytes,
            "supply_attempts": self.refills,
            "supply_capped": self.supply_capped,
            "prompt_seen": self.prompt_at is not None,
            "prompt_seen_at_s": round(self.prompt_at, 3) if self.prompt_at is not None else None,
            "command_sent": self.command_sent,
            "command_blind": False,
            "rx_reported": snap["have_reports"],
            "rx_served": snap["served"],
            "rx_pending": snap["pending"],
            "rx_polls": snap["polls"],
            "exit_code": self.exit_code,
        }
        summary["input_starved"] = bool(self.offer_pattern and snap["have_reports"]
                                        and (snap["polls"] or 0) > 0 and (snap["served"] or 0) == 0)
        summary["input_offered"] = self.sent_bytes > 0
        if plan["note"]:
            summary["plan_note"] = plan["note"]
        with guest.lock:
            poll_samples = list(guest.poll_samples)
        summary["waiting_for_input"] = parked_on_input(poll_samples, self.ended, self.last_console_change,
                                                       self.started)
        if guest.marks:
            summary["marks"] = {
                name: {"token": spec["token"].decode("utf-8", "replace"),
                       "epoch": spec["epoch"],
                       "elapsed_s": round(spec["epoch"] - self.started, 3) if spec["epoch"] is not None else None}
                for name, spec in guest.marks.items()}
        if self.args.host_log:
            summary["host_lines"] = guest.host_lines
        if self.args.stop_file:
            summary["early_exit"] = self.early_exit
        return summary, snap

    def finish(self, summary, snap):
        with open(self.summary_path, "w", encoding="utf-8") as handle:
            json.dump(summary, handle, ensure_ascii=False, indent=2)
        self.input_log.write(f"# exit rc={self.exit_code}, prompt_seen={summary['prompt_seen']}, "
                             f"command_sent={self.command_sent}, supplied {self.refills} times/{self.sent_bytes}B")
        if snap["have_reports"]:
            self.input_log.write(f", bytes read by the firmware={snap['served']} "
                                 f"(polls {snap['polls']}, pending {snap['pending']})")
        if self.early_exit:
            self.input_log.write(f", early exit: {self.early_exit}")
        self.input_log.write("\n")
        self.input_log.close()
        if not summary["prompt_seen"]:
            print("[bootweaver] run: the prompt was not seen, so the command was not sent "
                  f"(surface not reached, {self.summary_path})", file=sys.stderr)
        if summary["input_starved"]:
            print("[bootweaver] run: the firmware polled the console but never read the harness bytes "
                  "(a harness problem, not a firmware verdict)", file=sys.stderr)


def main() -> int:
    args = parse_args()
    qemu = [a for a in args.qemu if a != "--"]
    if not qemu:
        print("[bootweaver] run: uart_harness needs a QEMU command", file=sys.stderr)
        return 2
    run = HarnessRun(args, qemu)
    run.start()
    run.loop()
    run.stop()
    summary, snap = run.summary()
    run.finish(summary, snap)
    return run.exit_code


if __name__ == "__main__":
    sys.exit(main())
