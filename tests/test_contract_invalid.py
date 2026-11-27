from running.contract import emit

OLLY = {"wall_time": 2.0, "cpu_time": 2.1, "max_rss_kb": 1000}
PERF = [{"event": "instructions", "counter-value": "100"}, {"event": "cycles", "counter-value": "50"}]


def test_reliable_olly_metrics_are_valid():
    assert all("invalid" not in m for m in emit.olly_metrics({**OLLY, "stats_reliable": True}))


def test_unreliable_olly_invalidates_every_olly_metric():
    ms = emit.olly_metrics({**OLLY, "stats_reliable": False})
    assert ms and all(m["invalid"] == emit.OLLY_UNRELIABLE for m in ms)


def test_incomplete_perf_invalidates_every_perf_metric():
    assert all("invalid" not in m for m in emit.perf_metrics(PERF))
    ms = emit.perf_metrics(PERF, incomplete=True)
    assert ms and all(m["invalid"] == emit.PERF_INCOMPLETE for m in ms)


def test_runtime_bug_invalidates_only_the_affected_metrics_of_that_release():
    olly = {**OLLY, "allocations": {"minor_heap": 800, "promoted_pct": 1.0, "major_heap": 10}}
    bad = {m["name"]: m.get("invalid") for m in emit.olly_metrics(olly, {"kind": "OCaml", "version": "5.5.0"})}
    assert bad["minor_words"] and "ocaml/ocaml#14969" in bad["minor_words"]
    assert bad["promoted_pct"] == bad["minor_words"]
    assert bad["major_words"] is None and bad["wall_time"] is None
    for rt in ({"kind": "OCaml", "version": "5.5.1"}, {"kind": "OxCaml", "version": "5.5.0"}, None):
        assert all("invalid" not in m for m in emit.olly_metrics(olly, rt))
