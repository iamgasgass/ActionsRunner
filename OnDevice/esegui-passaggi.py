#!/usr/bin/env python3
"""Esegue qui i passaggi del workflow di preparazione che ActionsRunner scrive per un progetto.

Serve alle prove: su GitHub lo fa il runner. Le azioni pronte si saltano, tranne il checkout di un altro repository.
Uso: esegui-passaggi.py workflow.yml cartella-di-lavoro
"""
import json, os, re, subprocess, sys, tempfile

workflow, workspace = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
temp = os.environ.get("RUNNER_TEMP") or tempfile.gettempdir()
lines = open(workflow, encoding="utf-8").read().splitlines()
top = next((json.loads(line[5:]) for line in lines if line.startswith("env: {")), {})
steps = [json.loads(line[8:]) for line in lines if line.startswith("      - {")]
# Le variabili di questo lavoro non devono arrivare ai passaggi del progetto.
env = {name: value for name, value in os.environ.items() if not name.startswith(("TEST_RUNNER_", "ONDEVICE", "ACTIONS_", "INPUT_")) and name not in ("PROJECT", "SCHEME", "APP_NAME", "PROGETTO")}
env["GITHUB_WORKSPACE"] = workspace
outputs = {}


def term(text):
    text = text.strip()
    if re.fullmatch(r"'[^']*'", text): return text[1:-1]
    if text.startswith(("vars.", "secrets.", "inputs.", "matrix.")): return ""
    if text == "github.workspace": return workspace
    if text == "runner.temp": return temp
    if text == "runner.os": return "macOS"
    if text.startswith("env."): return env.get(text[4:], "")
    found = re.fullmatch(r"steps\.([\w-]+)\.outputs\.([\w-]+)", text)
    if found: return outputs.get(found[1], {}).get(found[2], "")
    sys.exit(f"espressione sconosciuta: {text}")


def fill(text):
    return re.sub(r"\$\{\{(.*?)\}\}", lambda match: next((value for value in map(term, match[1].split("||")) if value), ""), str(text))


def wanted(condition):
    condition = re.sub(r"^\$\{\{(.*)\}\}$", r"\1", condition.strip()).strip()
    if condition in ("!cancelled()", "always()", "success()"): return True
    found = re.fullmatch(r"(\S+)\s*(==|!=)\s*(\S+)", condition)
    if not found: sys.exit(f"condizione sconosciuta: {condition}")
    return (term(found[1]) == term(found[3])) == (found[2] == "==")


def pairs(path):
    """Il formato di GITHUB_ENV e GITHUB_OUTPUT: NOME=valore, oppure NOME<<FINE e più righe."""
    result, rest = {}, open(path, encoding="utf-8").read().splitlines()
    while rest:
        line = rest.pop(0)
        found = re.match(r"([^=<]+)<<(.+)", line)
        if found:
            body = []
            while rest and rest[0] != found[2]: body.append(rest.pop(0))
            rest = rest[1:]
            result[found[1]] = "\n".join(body)
        elif "=" in line:
            name, value = line.split("=", 1)
            result[name] = value
    return result


env.update({name: fill(value) for name, value in top.items()})
for step in steps:
    name = step.get("name") or step.get("uses") or "passaggio"
    if "if" in step and not wanted(step["if"]): continue
    if "uses" in step:
        options = step.get("with", {})
        if step["uses"].startswith("actions/checkout@") and "repository" in options:
            folder = os.path.join(workspace, options.get("path", ""))
            subprocess.run(["git", "clone", "-q", "--depth", "1", *(["--branch", options["ref"]] if "ref" in options else []), *(["--recurse-submodules"] if options.get("submodules") else []),
                            f"https://github.com/{options['repository']}.git", folder], check=True)
        else: print(f"== {name}: saltato", flush=True)
        continue
    print(f"== {name}", flush=True)
    files = {key: tempfile.mkstemp(dir=temp)[1] for key in ("GITHUB_ENV", "GITHUB_OUTPUT", "GITHUB_PATH", "GITHUB_STEP_SUMMARY")}
    own = {**env, **files, **{key: fill(value) for key, value in step.get("env", {}).items()}}
    folder = os.path.join(workspace, fill(step.get("working-directory", "")))
    code = subprocess.run(["bash", "-e", *(["-o", "pipefail"] if step.get("shell") == "bash" else []), "-c", fill(step["run"])], cwd=folder, env=own).returncode
    env.update(pairs(files["GITHUB_ENV"]))
    if "id" in step: outputs[step["id"]] = pairs(files["GITHUB_OUTPUT"])
    for path in open(files["GITHUB_PATH"], encoding="utf-8").read().split("\n"):
        if path: env["PATH"] = path + ":" + env["PATH"]
    if code:
        print(f"== {name}: errore {code}", flush=True)
        if not step.get("continue-on-error"): sys.exit(code)
