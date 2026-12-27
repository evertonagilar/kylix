# Writes in each case of cases/*.json what the original Jinja gives: "result", or "error" and its "line".
# With --check it changes nothing, and fails if a file is not as the original says.
import importlib.metadata, json, pathlib, sys
import jinja2, markupsafe


def value(v):
    """A value of JSON. {"$tuple": [...]} and {"$safe": "..."} are what JSON does not have."""
    if isinstance(v, list):
        return [value(x) for x in v]
    if isinstance(v, dict):
        if set(v) == {"$tuple"}:
            return tuple(value(v["$tuple"]))
        if set(v) == {"$safe"}:
            return markupsafe.Markup(v["$safe"])
        return {k: value(x) for k, x in v.items()}
    return v


def run(case):
    files = dict(case.get("files", {}), main=case["template"])
    env = jinja2.Environment(loader=jinja2.DictLoader(files), **{"autoescape": True, **case.get("options", {})})
    try:
        return {"result": env.get_template("main").render(value(case.get("data", {})))}
    except jinja2.TemplateSyntaxError as e:
        return {"error": type(e).__name__, "line": e.lineno}
    except Exception as e:
        return {"error": type(e).__name__}


bad = 0
for path in sorted((pathlib.Path(__file__).parent / "cases").glob("*.json")):
    old = path.read_text(encoding="utf-8")
    cases = json.loads(old)
    names = [c["name"] for c in cases]
    assert len(names) == len(set(names)), f"{path.name}: a name is repeated"
    new = [{**{k: v for k, v in c.items() if k not in ("result", "error", "line")}, **run(c)} for c in cases]
    text = json.dumps(new, ensure_ascii=False, indent=1) + "\n"
    if text != old:
        bad += 1
        print(f"{path.name}: {'differs from the original Jinja' if '--check' in sys.argv else 'written'}")
        if "--check" not in sys.argv:
            path.write_text(text, encoding="utf-8")
print(f"Jinja {importlib.metadata.version("jinja2")}, MarkupSafe {importlib.metadata.version("markupsafe")}")
sys.exit(1 if bad and "--check" in sys.argv else 0)
