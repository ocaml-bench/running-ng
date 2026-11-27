"""Native contract emission (when a config sets schema_version): measurement
and manifest artifacts are written during the run from in-memory identity
rather than parsed from filenames.
"""
import datetime
import json
import logging
import os
import re
import shutil
import socket
import subprocess
from pathlib import Path
from typing import Any, Dict

from running import olly, osinfo
from running.contract import emit, vocab


def _machine():
    m = {"hostname": socket.gethostname()}  # type: Dict[str, Any]
    try:
        m["kernel"] = os.uname().release
    except Exception:
        pass
    c = osinfo.core_count()
    if c:
        m["cores"] = c
    model = osinfo.cpu_model()
    if model:
        m["cpu_model"] = model
    # Topology matters for comparability (E-cores, multiple sockets); nothing
    # else in the manifest would show it.
    m.update(osinfo.machine_topology_summary())
    return m


def _tool_version(cmd):
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=15)
        text = (out.stdout or "") + "\n" + (out.stderr or "")
        m = re.search(r"\d+\.\d+(?:\.\d+)?", text)
        return m.group(0) if m else None
    except Exception:
        return None


def _iso_now():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def _olly_version():
    try:
        return olly.version()
    except Exception:
        return None


#: Modifier types that normally only observe a run; one without `measurement_only`
#: is probably a mistake.
OBSERVER_TYPES = frozenset(("PerfAndOllyAttach", "MemtraceAttach", "CpuPin", "Companion"))

#: Written beside contract/ by runbms: what each (benchmark, config) ran with.
BUILDS = "builds.json"


class NativeEmitter:
    """Accumulates contract artifacts across a run; finalize() writes the manifest."""

    def __init__(self, contract_dir, run_id, runtimes, comparisons=None, resume=False,
                 modifiers=None):
        # `runtimes` and `modifiers` are the raw dicts captured before
        # Configuration.resolve_class() turns the values into objects.
        self.dir = Path(contract_dir)
        self.run_id = run_id
        self.runtimes = runtimes or {}
        self.modifiers = modifiers or {}
        self.comparisons = comparisons or []
        for name, spec in self.modifiers.items():
            if ((spec or {}).get("type") in OBSERVER_TYPES
                    and not spec.get("measurement_only")):
                logging.warning("modifier %s (%s) lacks measurement_only: true, so "
                                "it splits configs in the contract", name, spec["type"])
        self.configs = {}         # config_id -> descriptor
        self.benchmarks = {}      # (name, suite) -> ref
        self._inv = {}            # (bench, config_id) -> next invocation index
        self._cfg_cache = {}      # config_str -> descriptor
        self._resumed_cids = set()  # config_ids found in a resumed run's rows
        self._config_strs = {}    # config_id -> config_str, for those rows
        (self.dir / "measurements").mkdir(parents=True, exist_ok=True)
        for tool in ("olly", "perf"):
            p = self._ndjson(tool)
            if not p.exists():
                continue
            if resume:
                self._load(p)
            else:
                # do not append to a prior run's output in the same dir
                p.unlink()

    def _ndjson(self, tool):
        return self.dir / "measurements" / (tool + ".ndjson")

    def _rows(self, path):
        with open(path) as f:
            for line in f:
                if line.strip():
                    yield json.loads(line)

    def _load(self, path):
        """Pick up the measurements an interrupted session of this run wrote."""
        for m in self._rows(path):
            name, suite = m["benchmark"]["name"], m["benchmark"]["suite"]
            cid = m["config"]["config_id"]
            self.benchmarks[(name, suite)] = {"name": name, "suite": suite}
            self._resumed_cids.add(cid)
            key = (name, cid)
            self._inv[key] = max(self._inv.get(key, 0), m["invocation"] + 1)

    def set_config_strings(self, config_strs):
        """The run's config strings, so resumed rows' configs get descriptors."""
        for c in config_strs:
            d = self._descriptor(c, register=False)
            self._config_strs[d["config_id"]] = c

    def discard(self, bm, config_str):
        """Drop a cell's rows before it is run again from its first invocation."""
        cid = self._descriptor(config_str, register=False)["config_id"]
        name, suite = bm.name, bm.suite_name
        for tool in ("olly", "perf"):
            p = self._ndjson(tool)
            if not p.exists():
                continue
            keep = [m for m in self._rows(p)
                    if not (m["benchmark"]["name"] == name
                            and m["benchmark"]["suite"] == suite
                            and m["config"]["config_id"] == cid)]
            tmp = p.with_suffix(".tmp")
            with open(tmp, "w") as f:
                for m in keep:
                    f.write(json.dumps(m, separators=(",", ":")) + "\n")
            os.replace(tmp, p)
        self._inv.pop((name, cid), None)

    def _descriptor(self, config_str, register=True):
        d = self._cfg_cache.get(config_str)
        if d is not None:
            if register:
                self.configs[d["config_id"]] = d
            return d
        runtime_name = config_str.split("|")[0]
        spec = self.runtimes.get(runtime_name, {}) or {}
        kind = spec.get("type", "OCaml")
        version = spec.get("version") or runtime_name
        commit = spec.get("commit") or spec.get("hash")
        options = spec.get("configure_args") or []
        tokens = config_str.split("|")[1:]
        identity = [tok for tok in tokens
                    if not (self.modifiers.get(tok.split("-")[0]) or {}).get("measurement_only")]
        dims = {}
        for tok in tokens:
            parts = tok.split("-")
            name = parts[0]
            value = None
            if len(parts) >= 2:
                value = parts[1]
                try:
                    value = int(value)
                except ValueError:
                    pass
            entry = vocab.DIMENSION_OF_MODIFIER.get(name)
            if entry:
                if "value" in entry:        # flag modifier, e.g. mmtk_bactrian
                    value = entry["value"]
                elif value is None:
                    continue
                dims.setdefault(entry["dimension"], value)
            elif (self.modifiers.get(name) or {}).get("measurement_only"):
                continue
            else:
                # Any other modifier changes the measured program, so it splits
                # configs under its own name.
                dims.setdefault(name, True if value is None else value)
        d = emit.config_descriptor(kind, version, commit, options, identity, dims,
                                   runtime_name=runtime_name,
                                   all_modifiers=tokens,
                                   tools=["olly", "perf"])
        self._cfg_cache[config_str] = d
        if register:
            self.configs[d["config_id"]] = d
        return d

    def record(self, bm, config_str, companion_out, ok=True):
        """Record one invocation's {olly, perf} companion as per-tool NDJSON rows.
        `ok` is the runner's verdict; failed invocations are dropped wholesale."""
        if not companion_out or not ok:
            return
        try:
            data = json.loads(companion_out)
        except Exception:
            return
        cfg = self._descriptor(config_str)
        cid = cfg["config_id"]
        name, suite = bm.name, bm.suite_name
        self.benchmarks[(name, suite)] = {"name": name, "suite": suite}
        key = (name, cid)
        inv = self._inv.get(key, 0)
        self._inv[key] = inv + 1
        olly_m = emit.olly_metrics(data.get("olly"), cfg["runtime"])
        # perf counters of a crashed invocation are partial too; drop both tools.
        if emit.crashed(olly_m):
            return
        for tool, metrics in (("olly", olly_m),
                              ("perf", emit.perf_metrics(data.get("perf"), data.get("perf_incomplete")))):
            if data.get(tool) is not None:
                m = emit.measurement(self.run_id, name, suite, cid, inv, metrics)
                emit.append_ndjson(str(self._ndjson(tool)), m)

    def _runtime_selector(self, name):
        """Selector isolating runtime `name` by version/options/commit. Options are
        pinned even when empty, so a stock build is not matched by its same-version
        fp/flambda variants."""
        spec = self.runtimes.get(name, {}) or {}
        sel = {"runtime.version": spec.get("version") or name}
        sel["runtime.options"] = spec.get("configure_args") or []
        commit = spec.get("commit") or spec.get("hash")
        if commit:
            sel["runtime.commit"] = commit
        return sel

    def _map_comparisons(self):
        """Map a/b comparison blocks to contract comparisons; a list on `a` splits
        into one comparison per baseline."""
        out = []
        for block in self.comparisons:
            if not isinstance(block, dict) or block.get("a") is None or block.get("b") is None:
                continue
            a = block["a"]; b = block["b"]
            a_list = a if isinstance(a, list) else [a]
            b_list = b if isinstance(b, list) else [b]
            for base in a_list:
                c = {
                    "kind": "inter",
                    "over": "runtime",
                    "mode": block.get("mode", "pairwise"),
                    "baseline": self._runtime_selector(base),
                    "variants": [self._runtime_selector(x) for x in b_list],
                }
                if block.get("label"):
                    c["label"] = block["label"]
                out.append(c)
        return out

    def _builds(self):
        """builds.json's rows for the benchmarks and configs this manifest lists."""
        p = self.dir.parent / BUILDS
        if not p.exists():
            return []
        out = []
        for row in json.loads(p.read_text())["builds"]:
            if (row["benchmark"], row["suite"]) not in self.benchmarks:
                continue
            cid = self._descriptor(row["config"], register=False)["config_id"]
            if cid not in self.configs:
                continue
            out.append(emit.build(row, cid))
        return out

    def finalize(self):
        for cid in self._resumed_cids - set(self.configs):
            if cid in self._config_strs:
                self._descriptor(self._config_strs[cid])
            else:
                logging.warning("resumed measurements name config %s, which this "
                                "run's configs do not produce; it is left out of "
                                "the manifest", cid)
        tv = {}
        pv = _tool_version(["perf", "--version"])
        if pv:
            tv["perf"] = pv
        dv = _tool_version(["dune", "--version"])
        if dv:
            tv["dune"] = dv
        ov = _olly_version()
        if ov:
            tv["olly"] = ov
        man = emit.manifest(self.run_id, _iso_now(), _machine(),
                            list(self.configs.values()),
                            tool_versions=tv, comparisons=self._map_comparisons(),
                            benchmarks=list(self.benchmarks.values()),
                            builds=self._builds(),
                            produced_by="running-ng (native)")
        emit.write_json(str(self.dir / "manifest.json"), man)
        return len(self.configs), len(self.benchmarks)
