#!/usr/bin/env python3
"""Build the unit tests once and run them in a few test hosts side by side.

Usage:
  scripts/run_tests.py                          the whole unit suite
  scripts/run_tests.py DatabaseManagerTests     one class (or Class/testName; several are fine)
  scripts/run_tests.py --no-build               reuse the last build

The hosts are launched directly instead of by `xcodebuild test`. Xcode's test
daemon launches them through launchd, so macOS treats each host as an app of
its own: with the build folder on an external drive it asks for access to
removable volumes, and the host waits in dyld's open() until someone answers.
Started from here, a host uses the access your terminal already has.

Each host gets a throwaway home folder and is a copy of the app with a bundle
ID of its own, because macOS keeps preferences per bundle ID, not per home. So
hosts can't change each other's settings or the Debug app's, and tests always
start from the default settings. (`xcodebuild test` uses the Debug app's own
preferences, and tests stopped halfway leave them changed.)
"""
import argparse
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BUNDLE = "OrttaaiTests"
# Hosts of the full run. Everything not named here, including classes added
# later, runs in the "rest" host, so a new class can't be missed.
HOSTS = {
    "dictation": ["DictationCoordinatorTests"],
    "slow": ["SoundAnchorMacTests", "TrendCardViewTests", "EditLearningWatcherTests", "FloatingPanelCompactShapeTests"],
}
FINISHED = re.compile(r"Test Suite '(?:All|Selected) tests' (?:passed|failed)")
SUMMARY = re.compile(r"Executed (\d+) tests?, with (?:(\d+) tests? skipped and )?(\d+) failures?")


def build(derived_data: Path, args) -> None:
    command = [
        "xcodebuild", "build-for-testing", "-quiet",
        "-project", str(ROOT / "Orttaai.xcodeproj"), "-scheme", "Orttaai",
        "-configuration", "Debug", "-destination", "platform=macOS,arch=arm64",
        "-derivedDataPath", str(derived_data), "-only-testing:" + BUNDLE,
    ]
    if args.packages:
        command += ["-clonedSourcePackagesDirPath", args.packages]
    if args.jobs:
        command += ["-jobs", str(args.jobs)]
    # Hosts launched from here don't need a signature, or a provisioning
    # profile that can go stale.
    command += ["CODE_SIGNING_ALLOWED=NO"]
    # Every compiler warning would bury the errors; the log keeps them.
    log = derived_data / "build-for-testing.log"
    derived_data.mkdir(parents=True, exist_ok=True)
    with open(log, "w") as output:
        code = subprocess.run(command, cwd=ROOT, stdout=output, stderr=subprocess.STDOUT).returncode
    if code != 0:
        errors = [line for line in log.read_text(errors="replace").splitlines() if "error:" in line]
        print("\n".join(dict.fromkeys(errors[:40])))
        sys.exit(f"Build failed, see {log}")


def host_id(name: str) -> str:
    """This run's bundle ID for a host: unique, so runs can overlap."""
    return f"com.orttaai.Orttaai.debug.tests.{name}-{os.getpid()}"


def launch(products: Path, folder: Path, name: str, selection: list[str], inverted: bool):
    shutil.rmtree(folder, ignore_errors=True)
    (folder / "home").mkdir(parents=True)
    app = folder / "Orttaai.app"
    # -c clones on APFS, which copies nothing until a file changes.
    if subprocess.run(["cp", "-cR", str(products / "Orttaai.app"), str(app)], capture_output=True).returncode != 0:
        shutil.rmtree(app, ignore_errors=True)
        shutil.copytree(products / "Orttaai.app", app, symlinks=True)
    info = app / "Contents/Info.plist"
    values = plistlib.loads(info.read_bytes())
    values["CFBundleIdentifier"] = host_id(name)
    info.write_bytes(plistlib.dumps(values))
    xcode = subprocess.check_output(["xcode-select", "-p"], text=True).strip()
    platform = f"{xcode}/Platforms/MacOSX.platform/Developer"
    environment = {
        **os.environ,
        "CFFIXED_USER_HOME": str(folder / "home"),
        "LLVM_PROFILE_FILE": "/dev/null",
        # Present, so the app keeps its menu bar, hotkeys and models off.
        "XCTestConfigurationFilePath": "",
        "XCTestBundlePath": f"Contents/PlugIns/{BUNDLE}.xctest",
        "DYLD_INSERT_LIBRARIES": f"/usr/lib/libRPAC.dylib:{app}/Contents/Frameworks/libXCTestBundleInject.dylib:{xcode}/usr/lib/libMainThreadChecker.dylib",
        "DYLD_LIBRARY_PATH": f"{products}:{platform}/usr/lib",
        "DYLD_FRAMEWORK_PATH": f"{products}:{products}/PackageFrameworks:{xcode}/../SharedFrameworks:{platform}/Library/Frameworks",
    }
    command = [str(app / "Contents/MacOS/Orttaai"), "-ApplePersistenceIgnoreState", "YES"]
    if inverted:
        command += ["-XCTestInvertScope", "YES"]
    command += ["-XCTest", ",".join(selection)]
    log = open(folder / "test.log", "w")
    return subprocess.Popen(command, env=environment, stdout=log, stderr=subprocess.STDOUT)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("tests", nargs="*", help="Class or Class/testName; the whole suite when omitted")
    parser.add_argument("--no-build", action="store_true")
    parser.add_argument("--derived-data", default=os.environ.get("ORTTAAI_DERIVED_DATA_PATH", str(ROOT / ".build/codex/DerivedData")))
    parser.add_argument("--packages", help="SwiftPM checkout folder to reuse")
    parser.add_argument("--jobs", type=int, help="limit the build's parallel jobs")
    parser.add_argument("--timeout", type=int, default=600, help="seconds before a stuck host is stopped")
    args = parser.parse_args()

    derived_data = Path(args.derived_data).resolve()
    started = time.time()
    if not args.no_build:
        build(derived_data, args)
        print(f"Built in {time.time() - started:.0f}s", flush=True)

    products = derived_data / "Build/Products/Debug"
    if args.tests:
        plan = {"selected": (args.tests, False)}
    else:
        plan = {name: (classes, False) for name, classes in HOSTS.items()}
        plan["rest"] = (sum(HOSTS.values(), []), True)

    started = time.time()
    hosts = {
        name: launch(products, derived_data / "TestHosts" / name, name, selection, inverted)
        for name, (selection, inverted) in plan.items()
    }
    logs = {name: derived_data / "TestHosts" / name / "test.log" for name in plan}
    total = skipped = failures = 0
    broken = False
    try:
        for name, host in hosts.items():
            try:
                code = host.wait(timeout=max(1, args.timeout - (time.time() - started)))
            except subprocess.TimeoutExpired:
                host.kill()
                host.wait()
                code = "stopped: no result in time"
            text = logs[name].read_text(errors="replace")
            for line in text.splitlines():
                if "error: -[" in line:
                    print(line)
            summaries = SUMMARY.findall(text)
            # A host that crashed or matched nothing must never look like a pass.
            if code != 0 or not FINISHED.search(text) or not summaries or int(summaries[-1][0]) == 0:
                broken = True
                print(f"{name}: exit {code}, see {logs[name]}")
            if summaries:
                total += int(summaries[-1][0])
                skipped += int(summaries[-1][1] or 0)
                failures += int(summaries[-1][2])
    finally:
        for name, host in hosts.items():
            if host.poll() is None:
                host.kill()
                host.wait()
            subprocess.run(["defaults", "delete", host_id(name)], capture_output=True)
            (Path.home() / "Library/Preferences" / f"{host_id(name)}.plist").unlink(missing_ok=True)
            # SharedDefaultsLock's file.
            (Path(tempfile.gettempdir()) / f"orttaai-tests-dictation-settings-{host_id(name)}.lock").unlink(missing_ok=True)
    print(f"Ran {total} tests ({skipped} skipped, {failures} failed) in {time.time() - started:.0f}s with {len(hosts)} host(s)")
    sys.exit(1 if broken or failures else 0)


if __name__ == "__main__":
    main()
