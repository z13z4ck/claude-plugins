#!/usr/bin/env python3
"""threat-crew intake: open a case folder with validated metadata.
Python 3.9+ stdlib only. Run by the orchestrator (one Bash command) for
/threat-crew:case, after it has classified the request.

  case.py new --slug <slug> --type <case_type> [--use internal|external] [--approval <offering id>]
              [--sample <sha256>]... [--read-root <absolute dir>]... [--isolation vm|host] [--repo <dir>]
  case.py check --slug <slug> [--repo <dir>]

case_type must be a CVP Defense Access type: security-operations,
incident-response, malware-analysis, detection-engineering, vuln-triage.
Red Team Access work and work prohibited in every tier is refused with the
reason (exit 3, "REFUSED: ..."). use external needs the external_approval
recorded in .threat-crew/config. A case needs evidence: at least one sample
(in the store) or one read root (an absolute directory outside the store, with
source code, configuration or logs). Writes cases/<slug>/case.json and prints
the brief's case line and which root is roots/1, roots/2, ... Exit 0 OK, 2
usage, 3 refused.
"""

import json
import os
import sys

sys.dont_write_bytecode = True  # no __pycache__ in the plugin directory
sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import tc_common as tc  # noqa: E402


class Refused(Exception):
    pass


def parse(argv):
    a, multi = {}, {"--sample": [], "--read-root": []}
    rest = list(argv)
    while rest:
        k = rest.pop(0)
        if k in multi and rest:
            multi[k].append(rest.pop(0))
        elif k in ("--slug", "--type", "--use", "--approval", "--isolation", "--repo") and rest:
            a[k] = rest.pop(0)
        else:
            raise ValueError("unexpected argument %r" % k)
    a.update(multi)
    return a


def new(a):
    slug = a.get("--slug", "")
    if not tc.SLUG_RE.match(slug):
        raise ValueError("--slug must match [a-z0-9][a-z0-9-]{0,47}")
    ok, why = tc.classify_type(a.get("--type"))
    if not ok:
        raise Refused(why)
    repo = tc.repo_root(a.get("--repo") or os.getcwd())
    if not repo or not os.path.isfile(os.path.join(repo, ".threat-crew", "config")):
        raise ValueError("not a threat-crew case repo (run /threat-crew:init and commit)")
    config = tc.load_config(repo)
    use = a.get("--use") or (config.get("threat-crew") or {}).get("use") or "internal"
    ok, why = tc.check_use(use, a.get("--approval") or (config.get("threat-crew") or {}).get("external_approval")
                           if use == "external" else None, config)
    if not ok:
        raise Refused(why)
    for sha in a["--sample"]:
        try:
            tc.sample_file(sha)
        except ValueError as e:
            raise ValueError("sample %s: %s" % (sha, e))
    roots = []
    for r in a["--read-root"]:
        real = os.path.realpath(r)
        if not r.startswith("/") or not os.path.isdir(real):
            raise ValueError("--read-root must be an existing absolute directory: %s" % r)
        if tc.under(real, os.path.realpath(tc.store())) or tc.under(os.path.realpath(tc.store()), real):
            raise ValueError("--read-root must not contain or be inside the samples store")
        roots.append(real)
    if not a["--sample"] and not roots:
        raise ValueError("a case needs evidence: at least one --sample <sha256> or one --read-root <absolute dir>")
    iso = a.get("--isolation")
    if iso is None:
        import health
        iso = health.isolation()
    if iso not in tc.ISOLATION:
        raise ValueError("--isolation must be vm or host")
    case = os.path.join(repo, "cases", slug)
    if os.path.exists(os.path.join(case, "case.json")):
        raise ValueError("cases/%s/case.json exists already" % slug)
    os.makedirs(case, exist_ok=True)
    meta = {"case": slug, "case_type": a["--type"].strip().lower(), "use": use, "isolation": iso,
            "samples": a["--sample"], "read_roots": roots, "created": tc.now_iso()}
    if use == "external":
        meta["external_approval"] = (config.get("threat-crew") or {}).get("external_approval")
    with open(os.path.join(case, "case.json"), "w", encoding="utf-8") as f:
        json.dump(meta, f, indent=2)
        f.write("\n")
    loaded, why = tc.load_case(repo, slug)
    if loaded is None:
        raise ValueError(why)
    print("case opened: cases/%s/ (%s, use %s, isolation %s, %d sample%s, %d read root%s)" % (
        slug, meta["case_type"], use, iso, len(meta["samples"]), "" if len(meta["samples"]) == 1 else "s",
        len(roots), "" if len(roots) == 1 else "s"))
    print("Case folder: cases/%s/" % slug)
    for i, r in enumerate(roots, 1):
        print("roots/%d = %s" % (i, r))
    if iso == "host":
        print("note: isolation host. Reader mode only; the hooks are an accident guard, not containment.")
    return 0


def main(argv):
    try:
        if len(argv) >= 2 and argv[1] == "new":
            return new(parse(argv[2:]))
        if len(argv) >= 2 and argv[1] == "check":
            a = parse(argv[2:])
            repo = tc.repo_root(a.get("--repo") or os.getcwd()) or os.getcwd()
            meta, why = tc.load_case(repo, a.get("--slug", ""))
            if meta is None:
                print("NOT-VALID %s" % why)
                return 3
            print("VALID %s %s %s %s" % (meta["case"], meta["case_type"], meta["use"], meta["isolation"]))
            return 0
        raise ValueError("usage: case.py new --slug <slug> --type <case_type> [...] | case.py check --slug <slug>")
    except Refused as e:
        print("REFUSED: %s" % e)
        return 3
    except ValueError as e:
        sys.stderr.write("case.py: %s\n" % e)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
