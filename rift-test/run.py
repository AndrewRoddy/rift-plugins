"""Runs rift plugin specs in headless rift.

    python rift-test/run.py                      every plugin with a tests/ folder
    python rift-test/run.py rift-flipcase        one plugin (a folder name or path)
    python rift-test/run.py rift-join/tests/join_spec.lua
    python rift-test/run.py rift-join -k "gJ"    only cases whose name contains "gJ"

Options: -j N parallel rift processes (default: CPU count), -v to print every
replay script, --keep to keep the sandboxes (their paths are printed).

Each plugin's tests are `tests/*_spec.lua` files (see rift-test/README.md).
Every `it` runs in its own rift-replay process with a throwaway config that
holds only the plugin under test and the harness, so your real config
(%APPDATA%/rift) is never read or touched.
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
HARNESS = os.path.join(HERE, "harness")

# Lua run as %APPDATA%/rift/init.lua in the sandbox: passes the case's options
# (written by this script as JSON) to the plugin's setup().
INIT_LUA = """\
local path = rift.env.get("RIFT_TEST_CONFIG")
if path and path ~= "" then
  local text = rift.fs.read(path)
  local cfg = text and rift.json.decode(text)
  if type(cfg) == "table" then rift.plugin.config(rift.env.get("RIFT_TEST_PLUGIN"), cfg) end
end
"""

GREEN, RED, YELLOW, DIM, RESET = "\033[32m", "\033[31m", "\033[33m", "\033[2m", "\033[0m"
if not sys.stdout.isatty() or os.environ.get("NO_COLOR"):
    GREEN = RED = YELLOW = DIM = RESET = ""


def find_specs(targets):
    """(plugin_dir, spec_path) pairs for the given targets."""
    if not targets:
        targets = sorted(
            os.path.join(REPO, d) for d in os.listdir(REPO)
            if os.path.isdir(os.path.join(REPO, d, "tests"))
        )
    out = []
    for target in targets:
        target = os.path.abspath(target if os.path.exists(target) else os.path.join(REPO, target))
        if target.endswith("_spec.lua"):
            out.append((os.path.dirname(os.path.dirname(target)), target))
            continue
        tests = os.path.join(target, "tests")
        if not os.path.isdir(tests):
            continue
        for name in sorted(os.listdir(tests)):
            if name.endswith("_spec.lua"):
                out.append((target, os.path.join(tests, name)))
    return out


def make_sandbox(plugin_dir):
    """A temp folder standing in for %APPDATA%: rift/plugins/<plugin> + rift-test."""
    root = tempfile.mkdtemp(prefix="rift-test-")
    plugins = os.path.join(root, "app", "rift", "plugins")
    name = os.path.basename(plugin_dir)
    ignore = shutil.ignore_patterns(".git", "tests", "target", "node_modules")
    shutil.copytree(plugin_dir, os.path.join(plugins, name), ignore=ignore)
    shutil.copytree(HARNESS, os.path.join(plugins, "rift-test"))
    with open(os.path.join(root, "app", "rift", "init.lua"), "w", newline="\n") as f:
        f.write(INIT_LUA)
    return root


def replay_keys(keys):
    # The replay `keys` verb takes the rest of the line, so spell out spaces
    # and line breaks.
    return keys.replace(" ", "<Space>").replace("\n", "<CR>")


def run_replay(sandbox, script, env_extra, timeout=120):
    path = os.path.join(sandbox, f"{env_extra['RIFT_TEST_CASE']}.replay")
    with open(path, "w", newline="\n") as f:
        f.write(script)
    env = dict(os.environ)
    env.update(env_extra)
    env["APPDATA"] = os.path.join(sandbox, "app")
    if os.name != "nt":
        env["XDG_CONFIG_HOME"] = os.path.join(sandbox, "app")
    try:
        proc = subprocess.run(["rift-replay", path], env=env, capture_output=True,
                              text=True, encoding="utf-8", errors="replace", timeout=timeout)
        return proc.returncode, (proc.stderr or "") + (proc.stdout if proc.returncode else "")
    except subprocess.TimeoutExpired:
        return -1, f"rift-replay timed out after {timeout}s"


def read_json(path):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def env_for(sandbox, plugin, spec, mode, case_id, out):
    return {
        "RIFT_TEST_MODE": mode,
        "RIFT_TEST_SPEC": spec.replace("\\", "/"),
        "RIFT_TEST_PLUGIN": plugin,
        "RIFT_TEST_CASE": str(case_id),
        "RIFT_TEST_OUT": out,
    }


def discover(sandbox, plugin, spec):
    out = os.path.join(sandbox, "discover.json")
    script = "new\nsize 30 100\nwait idle 50\nkeys <F12>\nwait idle 50\n"
    code, err = run_replay(sandbox, script, env_for(sandbox, plugin, spec, "discover", "discover", out))
    data = read_json(out)
    if data is None:
        return None, f"discovery failed (rift-replay exit {code}):\n{err}"
    if "cases" not in data or data.get("status") == "error":
        return None, data.get("message", "discovery failed")
    return data["cases"], None


def run_case(sandbox, plugin, spec, case, verbose):
    cid = case["id"]
    tmp = os.path.join(sandbox, f"case{cid}")
    os.makedirs(tmp)
    out = os.path.join(sandbox, f"case{cid}.json")
    cfg = os.path.join(sandbox, f"case{cid}.config.json")
    with open(cfg, "w") as f:
        json.dump(case.get("config"), f)

    lines = ["new", "size 30 100", "wait idle 100", "keys <F12>", "wait idle 50"]
    for feed in case["feeds"]:
        # A list of batches is typed with a short idle between them (for
        # prompts, which open on the next tick), and only one <F12> after.
        batches = feed["keys"] if isinstance(feed["keys"], list) else [feed["keys"]]
        for i, keys in enumerate(batches):
            if i > 0:
                lines.append("wait idle 100")
            if keys:
                lines.append("keys " + replay_keys(keys))
        lines.append(f"wait idle {max(int(feed.get('wait') or 0), 50)}")
        lines.append("keys <F12>")
        lines.append("wait idle 50")
    lines.append("wait idle 300")
    script = "\n".join(lines) + "\n"
    if verbose:
        print(f"{DIM}--- {case['name']}\n{script}{RESET}")

    env = env_for(sandbox, plugin, spec, "run", cid, out)
    env["RIFT_TEST_TMP"] = tmp.replace("\\", "/")
    env["RIFT_TEST_CONFIG"] = cfg
    env["RIFT_TEST_FEEDS"] = str(len(case["feeds"]))
    # Scratch files plugins put in %TEMP% stay inside the case's folder.
    env["TEMP"] = env["TMP"] = env["TMPDIR"] = tmp
    code, err = run_replay(sandbox, script, env)
    result = read_json(out)
    if result is None:
        why = "the case never finished (a key may have been swallowed, or rift got stuck)"
        if code != 0:
            why = f"rift-replay exit {code}: {err.strip()}"
        return {"status": "error", "message": why}
    return result


def run_spec(plugin_dir, spec, args):
    plugin = os.path.basename(plugin_dir)
    rel = os.path.relpath(spec, REPO).replace("\\", "/")
    print(f"\n{rel}")
    sandbox = make_sandbox(plugin_dir)
    try:
        cases, err = discover(sandbox, plugin, spec)
        if err:
            print(f"  {RED}ERROR{RESET} {err}")
            return 0, 1, 0
        if args.k:
            cases = [c for c in cases if args.k.lower() in c["name"].lower()]

        def one(case):
            if case.get("pending"):
                return {"status": "pending"}
            return run_case(sandbox, plugin, spec, case, args.verbose)

        with ThreadPoolExecutor(max_workers=args.jobs) as pool:
            results = list(pool.map(one, cases))

        passed = failed = skipped = 0
        for case, res in zip(cases, results):
            status = res.get("status")
            if status == "pass":
                passed += 1
                print(f"  {GREEN}ok{RESET}      {case['name']}")
            elif status == "pending":
                skipped += 1
                print(f"  {YELLOW}pending{RESET} {case['name']}")
            else:
                failed += 1
                print(f"  {RED}FAIL{RESET}    {case['name']}")
                for line in str(res.get("message", "")).splitlines():
                    print(f"          {line}")
        return passed, failed, skipped
    finally:
        if args.keep:
            print(f"  {DIM}sandbox kept: {sandbox}{RESET}")
        else:
            shutil.rmtree(sandbox, ignore_errors=True)


def main():
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("targets", nargs="*", help="plugin folders or spec files (default: all)")
    ap.add_argument("-k", help="only run cases whose name contains this text")
    ap.add_argument("-j", "--jobs", type=int, default=os.cpu_count() or 4)
    ap.add_argument("-v", "--verbose", action="store_true", help="print each replay script")
    ap.add_argument("--keep", action="store_true", help="keep the sandbox folders")
    args = ap.parse_args()

    if not shutil.which("rift-replay"):
        sys.exit("rift-replay not found on PATH (it is installed with rift: cargo install monster-rift)")

    specs = find_specs(args.targets)
    if not specs:
        sys.exit("no tests/*_spec.lua files found")
    totals = [0, 0, 0]
    for plugin_dir, spec in specs:
        for i, n in enumerate(run_spec(plugin_dir, spec, args)):
            totals[i] += n
    passed, failed, skipped = totals
    colour = RED if failed else GREEN
    print(f"\n{colour}{passed} passed, {failed} failed{RESET}" + (f", {skipped} pending" if skipped else ""))
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
