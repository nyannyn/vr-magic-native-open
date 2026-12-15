#!/usr/bin/env python3
"""Hand latency from a play log (log.jsonl, or the readable log-*.txt).

Prints, per gesture, the median and 90th percentile of:
  castMs   camera took the first picture of the gesture -> spell decided (build 11 on)
  charge   camera took the first picture -> charge light shown
and the per-second camToHandMs / handToGameMs / handRate. Target: castMs at or under 100 ms.
"""
import json, re, sys, statistics

def pct(v, p):
    v = sorted(v)
    if not v: return None
    k = (len(v) - 1) * p / 100
    f = int(k); c = min(f + 1, len(v) - 1)
    return v[f] + (v[c] - v[f]) * (k - f)

def rows(path):
    text = open(path, encoding="utf-8").read()
    if path.endswith(".jsonl"):
        for line in text.splitlines():
            if line.strip(): yield json.loads(line)
        return
    # readable log: "  12.34s type k=v k=v"
    for line in text.splitlines():
        m = re.match(r"\s*([\d.]+)s (\w+)(.*)", line)
        if not m: continue
        o = {"t": float(m.group(1)), "type": m.group(2)}
        for k, v in re.findall(r"(\w+)=(\S+)", m.group(3)):
            try: o[k] = float(v)
            except ValueError: o[k] = v
        yield o

def main(path):
    cast, charge, state = {}, {}, []
    for o in rows(path):
        if o["type"] == "cast" and "castMs" in o: cast.setdefault(o["spell"], []).append(float(o["castMs"]))
        if o["type"] == "charge": charge.setdefault(o.get("gesture"), []).append(float(o["ms"]))
        if o["type"] == "state": state.append(o)
    def line(name, v):
        if not v: return f"{name:10s} -"
        ok = sum(1 for x in v if x <= 100)
        return f"{name:10s} n={len(v):3d}  p50={pct(v,50):6.0f}  p90={pct(v,90):6.0f}  max={max(v):6.0f}  <=100ms {ok}/{len(v)}"
    print("camera -> spell decided (castMs)")
    for k, v in sorted(cast.items()): print("  " + line(k, v))
    print("camera -> charge light")
    for k, v in sorted(charge.items()): print("  " + line(str(k), v))
    for key in ["camToHandMs", "handToGameMs", "handRate", "fps", "maxTickGapMs", "heat"]:
        v = [s[key] for s in state if key in s]
        if not v: continue
        if isinstance(v[0], str): print(f"{key}: {sorted(set(v))}")
        else: print(f"{key}: p50={pct(v,50):.1f} p90={pct(v,90):.1f} min={min(v):.1f} max={max(v):.1f}")

if __name__ == "__main__":
    main(sys.argv[1])
