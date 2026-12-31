#!/usr/bin/env python3
"""Measures how fast chats open, switch and scroll, against budgets.

Builds an optimized development instance (`bench` by default), seeds it once
with stand-in chats through the server's real write path (`bench` turns), and
runs the app's chat benchmarks through debug requests (`DebugBenchmark`):

  switch  choosing chats one after another: first open, then again
  press   choosing chats never opened as a click does, pressed 80 ms first
  rapid   clicking down the sidebar every 120 ms
  scroll1 trackpad scrolling one long chat paged back to 300 messages
  scroll5 the same with five long chats side by side
  steady  scrolling one long chat up a trackpad step at a time, before and
          after the window narrows: how far what shows moves beyond each step
  panes   reading the middle of a long chat while a link opens the browser
          beside it, and the browser fills the window, goes back and closes:
          how far each moves the line at the top; the same from a second panel
  history switch away and back, then reach the first message via the scroll view
  load    the main thread and switching while ten chats stream turns
  stress  clicking down the sidebar every 100 ms, then flicking the last
          chat up hard, twelve times: the main thread must keep answering

It prints each measure beside its budget and exits 1 when one is over.
`--profile NAME` records a Time Profiler trace while benchmark NAME runs and
prints where the app's main thread spent its time.
`--json FILE` keeps the numbers; `--compare FILE` prints them beside an
earlier run's. Run it on a Mac with the display awake and nothing else busy;
the window must stay in front while it scrolls.
"""
import argparse
import collections
import json
import os
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ElementTree
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent

# The budgets: each measure's highest acceptable value. A frame at 120 Hz is
# 8.3 ms; a click shows its chat in the frame after it when the chat was open
# before, and within 100 ms the first time.
BUDGETS = {
    "switch.warm.frameMs.p95": 17,
    "switch.cold.frameMs.p95": 100,
    "switch.cold.bytes.p95": 262_144,
    "rapid.lastFrameMs": 100,
    "rapid.lateness.p95": 17,
    "scroll1.work.p95": 8,
    "scroll1.hitches": 3,
    "scroll5.work.p95": 8,
    "scroll5.hitches": 3,
    "steady.maxMovePt": 1,
    "steady.resized.maxMovePt": 1,
    "panes.maxMovePt": 1,
    "panes.second.maxMovePt": 1,
    "load.idle.longestStallMs": 50,
    "load.idle.lateness.p99": 17,
    "load.switch.frameMs.p95": 100,
    "history.failed": 0,
    "stress.hung": 0,
    "stress.refusedWriteBacks": 0,
}


def display_asleep():
    """Whether the main display sleeps: it then draws no frames, and every
    measure waiting for one would wait until it wakes."""
    import ctypes
    import ctypes.util
    graphics = ctypes.CDLL(ctypes.util.find_library("CoreGraphics"))
    graphics.CGMainDisplayID.restype = ctypes.c_uint32
    graphics.CGDisplayIsAsleep.argtypes = [ctypes.c_uint32]
    graphics.CGDisplayIsAsleep.restype = ctypes.c_bool
    return graphics.CGDisplayIsAsleep(graphics.CGMainDisplayID())


def profile(instance):
    out = subprocess.run([sys.executable, str(REPO / "scripts/dev-build.py"), "--instance", instance],
                         check=True, capture_output=True, text=True).stdout
    return json.loads(out)


class App:
    def __init__(self, instance):
        self.profile = profile(instance)
        product = self.profile["product"]
        cache = Path(os.environ.get("WOVENMATTER_DEV_CACHE_DIR", Path.home() / "Library/Developer/Woven Matter Dev"))
        self.app = cache / instance / "DerivedData/Build/Products/Debug" / f"{product}.app"
        self.executable = self.app / "Contents/MacOS" / product
        self.folder = Path(tempfile.mkdtemp(prefix="woven-bench-"))
        self.requests = self.folder / "request"
        self.pid = None

    def launch(self):
        self.requests.write_text("")
        subprocess.run(["/usr/bin/open", "-n", str(self.app), "--args", "--debug-open", str(self.requests)], check=True)
        for _ in range(300):
            found = subprocess.run(["pgrep", "-f", f"{self.executable} --debug-open"],
                                   capture_output=True, text=True).stdout.split()
            if found:
                self.pid = int(found[0])
                break
            time.sleep(0.1)
        else:
            raise SystemExit("The app did not start.")
        # A signal before the app listens for it would end it, and a request
        # before its workspace shows goes unanswered: wait, then ask until it answers.
        time.sleep(5)
        for _ in range(60):
            if self.bench("ready", timeout=2, required=False) is not None:
                return
        raise SystemExit("The app did not answer.")

    def send(self, request):
        self.requests.write_text(request)
        os.kill(self.pid, 31)  # SIGUSR2
        time.sleep(0.2)

    def bench(self, name, *arguments, timeout=600, required=True):
        out = self.folder / f"{name}-{time.time_ns()}.json"
        self.send("|".join([f"bench:{name}", str(out), *arguments]))
        deadline = time.time() + timeout
        while time.time() < deadline:
            if out.exists() and out.stat().st_size > 0:
                time.sleep(0.05)
                return json.loads(out.read_text())
            time.sleep(0.1)
        if not required:
            return None
        raise TimeoutError(f"bench:{name} did not finish in {timeout} s.")

    def running(self):
        return bool(subprocess.run(["pgrep", "-f", f"{self.executable} --debug-open"],
                                   capture_output=True, text=True).stdout.split())

    def stop(self):
        # A busy app can refuse to quit for a while: ask again until it has.
        for _ in range(30):
            subprocess.run(["swift", str(REPO / "scripts/stop-development.swift"), str(self.executable)], check=False)
            if not self.running():
                return
            time.sleep(10)
        raise SystemExit("The app did not quit.")


class Profile:
    """A Time Profiler recording of the app, and its main thread's time by function."""

    def __init__(self, pid, name):
        self.trace = Path(tempfile.mkdtemp(prefix="woven-profile-")) / f"{name}.trace"
        self.process = subprocess.Popen(
            ["xcrun", "xctrace", "record", "--template", "Time Profiler", "--attach", str(pid),
             "--output", str(self.trace), "--no-prompt"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(3)  # the recording starts a moment after it is asked for

    def stop(self):
        self.process.send_signal(2)  # SIGINT ends a recording and saves it
        self.process.wait(timeout=300)
        Profile.report(self.trace)

    @staticmethod
    def report(trace, top=40):
        out = subprocess.run(["xcrun", "xctrace", "export", "--input", str(trace), "--xpath",
                              '/trace-toc/run[@number="1"]/data/table[@schema="time-profile"]'],
                             capture_output=True, text=True).stdout
        inclusive, leaf = collections.Counter(), collections.Counter()
        total = 0
        known = {}

        def resolve(element):
            ref = element.get("ref")
            if ref is not None:
                return known.get(ref, element)
            if element.get("id") is not None:
                known[element.get("id")] = element
            for child in element:
                resolve(child)
            return element

        root = ElementTree.fromstring(out) if out.strip() else None
        for row in ([] if root is None else root.iter("row")):
            resolve(row)
            fields = {child.tag: known.get(child.get("ref"), child) if child.get("ref") else child for child in row}
            thread = fields.get("thread")
            if thread is None or "Main Thread" not in (thread.get("fmt") or ""):
                continue
            weight = int(fields["weight"].text or 0) if "weight" in fields else 1
            backtrace = fields.get("backtrace", fields.get("tagged-backtrace"))
            if backtrace is None:
                continue
            names = []
            for frame in backtrace:
                frame = known.get(frame.get("ref"), frame) if frame.get("ref") else frame
                names.append(frame.get("name") or frame.get("addr") or "?")
            if not names:
                continue
            total += weight
            leaf[names[0]] += weight
            for name in set(names):
                inclusive[name] += weight
        print(f"\nMain thread: {total / 1e6:.0f} ms sampled ({trace})")
        print("Inclusive:")
        for name, weight in inclusive.most_common(top):
            print(f"  {weight / 1e6:8.1f} ms  {name[:150]}")
        print("Self:")
        for name, weight in leaf.most_common(top // 2):
            print(f"  {weight / 1e6:8.1f} ms  {name[:150]}")


def pct(values, p):
    values = sorted(v for v in values if v is not None and v >= 0)
    if not values:
        return None
    return values[min(len(values) - 1, int((len(values) - 1) * p))]


def summarize(results):
    flat = {}
    # A covered window draws no frames and its app may nap: those measures mean little.
    hidden = [name for name, result in results.items()
              if not all(result.get("window", {}).get(key, True) for key in ("visibleBefore", "visibleAfter"))]
    flat["window.hidden"] = ",".join(hidden) or "none"
    for name, result in results.items():
        if "error" in result:
            print(f"{name}: {result['error']}")
            flat[f"{name}.failed"] = 1
    results = {name: result for name, result in results.items() if "error" not in result}
    if "switch" in results:
        runs = results["switch"]["runs"]
        for label, number in (("cold", 0), ("warm", 1)):
            chosen = [r for r in runs if r["pass"] == number]
            flat[f"switch.{label}.frameMs.p50"] = pct([r["frameMs"] for r in chosen], 0.5)
            flat[f"switch.{label}.loadedMs.p50"] = pct([r.get("loadedMs") for r in chosen], 0.5)
            flat[f"switch.{label}.frameMs.p95"] = pct([r["frameMs"] for r in chosen], 0.95)
            flat[f"switch.{label}.bytes.p95"] = pct([r["bytes"] for r in chosen], 0.95)
            flat[f"switch.{label}.longestStallMs"] = max([r["longestStallMs"] for r in chosen] or [0])
        flat["switch.failed"] = len([r for r in runs if r["frameMs"] < 0])
        flat["switch.appeared"] = f"{results['switch'].get('appeared')}/{results['switch'].get('disappeared')}"
        flat["switch.madeAgain"] = results['switch'].get('madeAgain', 0)
    if "press" in results:
        runs = results["press"]["runs"]
        flat["press.frameMs.p50"] = pct([r["frameMs"] for r in runs], 0.5)
        flat["press.frameMs.p95"] = pct([r["frameMs"] for r in runs], 0.95)
        flat["press.failed"] = len([r for r in runs if r["frameMs"] < 0])
    if "rapid" in results:
        rapid = results["rapid"]
        flat["rapid.lastFrameMs"] = rapid["lastFrameMs"]
        flat["rapid.lateness.p95"] = rapid["lateness"].get("p95")
        flat["rapid.longestStallMs"] = rapid["longestStallMs"]
        flat["rapid.busyFraction"] = rapid["busyFraction"]
    for name in ("scroll1", "scroll5"):
        if name in results:
            frames = results[name]["frames"]
            flat[f"{name}.work.p50"] = frames["work"].get("p50")
            flat[f"{name}.work.p95"] = frames["work"].get("p95")
            flat[f"{name}.interval.p95"] = frames["interval"].get("p95")
            flat[f"{name}.hitches"] = frames["hitches"]
            flat[f"{name}.frames"] = frames["frames"]
            flat[f"{name}.nsviews"] = results[name]["nsviews"]
            flat[f"{name}.messages"] = results[name]["messages"]
            flat[f"{name}.posted"] = f"{results[name].get('posted')}/{results[name].get('events')}"
            paging = results[name].get("paging", {})
            flat[f"{name}.paging.seconds"] = paging.get("seconds")
            flat[f"{name}.paging.pages"] = paging.get("pages")
            flat[f"{name}.paging.longestStallMs"] = paging.get("longestStallMs")
    for name, label in (("steady", "steady"), ("steadyResized", "steady.resized")):
        if name in results:
            flat[f"{label}.maxMovePt"] = results[name]["maxMove"]
            flat[f"{label}.steps"] = results[name]["steps"]
    for name, label in (("panes", "panes"), ("panesSecond", "panes.second")):
        if name in results:
            steps = results[name]["steps"]
            # A line that is gone, in a transcript made again elsewhere, has no measure: over budget.
            flat[f"{label}.maxMovePt"] = None if any(s["move"] < 0 for s in steps) else max(s["move"] for s in steps)
            flat[f"{label}.longestStallMs"] = max(s["longestStallMs"] for s in steps)
    if "history" in results:
        history = results["history"]
        flat["history.failed"] = int(not history["complete"])
        flat["history.steps"] = len(history["steps"])
        flat["history.messages"] = history["steps"][-1]["messages"]
        flat["history.longestStallMs"] = history["longestStallMs"]
    if "load" in results:
        load = results["load"]
        flat["load.idle.longestStallMs"] = load["idle"]["longestStallMs"]
        flat["load.idle.lateness.p99"] = load["idle"]["lateness"].get("p99")
        flat["load.idle.busyFraction"] = load["idle"]["busyFraction"]
        flat["load.switch.frameMs.p95"] = pct([r["frameMs"] for r in load["switch"]["runs"]], 0.95)
    if "stress" in results:
        stress = results["stress"]
        flat["stress.hung"] = int(bool(stress.get("hung")))
        guards = stress.get("scrollGuards", {})
        flat["stress.refusedWriteBacks"] = guards.get("refused")
        flat["stress.mostWriteBacksInTurn"] = guards.get("mostWriteBacksInTurn")
        flat["stress.longestStallMs"] = stress.get("longestStallMs")
        flat["stress.lateness.p95"] = stress.get("lateness", {}).get("p95")
    return flat


def report(flat, earlier=None):
    failed = []
    width = max(len(k) for k in flat) + 2
    print(f"{'measure':<{width}}{'value':>12}{'budget':>12}" + (f"{'before':>12}" if earlier else ""))
    for key in sorted(flat):
        value = flat[key]
        budget = BUDGETS.get(key)
        over = budget is not None and (value is None or value > budget)
        if over:
            failed.append(key)
        shown = "-" if value is None else (f"{value:.1f}" if isinstance(value, float) else str(value))
        line = f"{key:<{width}}{shown:>12}{'' if budget is None else str(budget):>12}"
        if earlier:
            before = earlier.get(key)
            line += f"{'-' if before is None else (f'{before:.1f}' if isinstance(before, float) else str(before)):>12}"
        print(line + ("  OVER" if over else ""))
    return failed


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--instance", default="bench")
    parser.add_argument("--no-build", action="store_true", help="use the instance as last built")
    parser.add_argument("--seed", default="standard", choices=["standard", "small"])
    parser.add_argument("--history-wheel", action="store_true",
                        help="use wheel gestures with momentum for the history benchmark")
    parser.add_argument("--only", default="switch,press,rapid,scroll1,scroll5,steady,panes,load,history,stress")
    parser.add_argument("--json", help="write the raw results and the summary here")
    parser.add_argument("--compare", help="an earlier --json file to print beside")
    parser.add_argument("--profile", help="record the main thread while this benchmark runs")
    parser.add_argument("--report", help="print where the main thread spent its time in this recording, and stop")
    args = parser.parse_args()
    if args.report:
        Profile.report(args.report)
        return
    if display_asleep():
        raise SystemExit("The display is asleep: the benchmarks measure frames, and it draws none.")

    if not args.no_build:
        subprocess.run([str(REPO / "scripts/build_and_run.sh"), "build", "--instance", args.instance, "--optimized"],
                       check=True)
    app = App(args.instance)
    app.stop()
    app.launch()
    results = {}
    try:
        ready = app.bench("ready", timeout=120)
        app.send("window:2400x1400")
        titles = {c["title"] for c in ready.get("chats", [])}
        if not {"Bench long 6", "Bench short 40"} <= titles and args.seed == "standard" or not titles:
            print("Seeding chats (once per instance; this takes a few minutes)…", flush=True)
            print(app.bench("seed", args.seed, timeout=3600), flush=True)
            ready = app.bench("ready", timeout=120)
        chats = {c["title"]: c["id"] for c in ready["chats"]}
        longs = [chats[t] for t in sorted(chats) if t.startswith("Bench long")]
        prose = [chats[t] for t in sorted(chats) if t.startswith("Bench prose")]
        shorts = [chats[t] for t in sorted(chats, key=lambda t: int(t.split()[-1]) if t.split()[-1].isdigit() else 0)
                  if t.startswith("Bench short")]
        only = set(args.only.split(","))

        def measure(name, run):
            profile = Profile(app.pid, name) if args.profile == name else None
            try:
                return run()
            except TimeoutError as error:
                # Measured as failed; the app starts again for the benchmarks after it.
                print(error, flush=True)
                app.stop()
                app.launch()
                app.send("window:2400x1400")
                return {"error": str(error)}
            finally:
                if profile:
                    profile.stop()

        if "switch" in only:
            order = (longs[:2] + prose[:1] + shorts[:6] + longs[2:3])
            results["switch"] = measure("switch", lambda: app.bench("switch", ",".join(order), "2", timeout=600))
        if "press" in only:
            # Chats no other benchmark opens, each pressed as long as a click holds the button.
            fresh = shorts[22:24] + shorts[38:40] + longs[5:6] + prose[1:2]
            results["press"] = measure("press", lambda: app.bench("switch", ",".join(fresh), "1", "0.08", timeout=300))
        if "rapid" in only:
            results["rapid"] = measure("rapid", lambda: app.bench("rapid", ",".join(shorts[6:22] + longs[3:5]), "0.12", timeout=600))
        if "scroll1" in only and longs:
            results["scroll1"] = measure("scroll1", lambda: app.bench("scroll", longs[0], "300", timeout=900))
        if "scroll5" in only and len(longs) >= 5:
            results["scroll5"] = measure("scroll5", lambda: app.bench("scroll", ",".join(longs[:5]), "300", timeout=1800))
        if "steady" in only and longs:
            results["steady"] = measure("steady", lambda: app.bench("steady", longs[0], "300", timeout=600))
            results["steadyResized"] = measure("steady", lambda: app.bench("steady", longs[0], "300", "resize", timeout=600))
        if "panes" in only and len(longs) > 1:
            results["panes"] = measure("panes", lambda: app.bench("panes", longs[0], "100", timeout=120))
            results["panesSecond"] = measure("panes", lambda: app.bench("panes", ",".join(longs[1::-1]), "100", timeout=120))
        if "load" in only and len(shorts) >= 34:
            app.bench("scroll", shorts[0], "0", timeout=120)  # back to one panel
            results["load"] = measure("load", lambda: app.bench("load", ",".join(shorts[24:34]), ",".join(shorts[34:38]), timeout=900))
        if "history" in only and longs and shorts:
            mode = "wheel" if args.history_wheel else "offset"
            results["history"] = measure("history", lambda: app.bench("history", ",".join([longs[-1], shorts[0]]), mode, timeout=90))
        if "stress" in only and longs:
            results["stress"] = measure("stress", lambda: app.bench(
                "stress", ",".join(longs + prose + shorts[:16]), "12", "0.1", timeout=900))
            if results["stress"].get("hung") and "rounds" not in results["stress"]:
                # Only the watchdog wrote: the main thread stopped answering, and the app will not quit.
                print(f"The app stopped answering during stress ({results['stress'].get('step')}).", flush=True)
    finally:
        # An app that stopped answering would refuse to quit: it is left
        # for the person, and the measures are reported first.
        stress = results.get("stress", {})
        hung = bool(stress.get("hung")) and "rounds" not in stress
        if not hung:
            app.stop()
    flat = summarize(results)
    # Other work on the Mac slows every measure: the load is kept beside them.
    flat["machine.load1"] = round(os.getloadavg()[0], 1)
    earlier = json.loads(Path(args.compare).read_text())["summary"] if args.compare else None
    failed = report(flat, earlier)
    if args.json:
        Path(args.json).write_text(json.dumps({"summary": flat, "results": results, "budgets": BUDGETS}, indent=2))
    if hung:
        print(f"\nThe app stopped answering and is still open: {app.executable}")
    if failed:
        print(f"\nOver budget: {', '.join(failed)}")
        sys.exit(1)


if __name__ == "__main__":
    main()
