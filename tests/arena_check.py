#!/usr/bin/env python3
"""Gameplay arena (res://arena/arena.tscn) against a real EngAIn runtime, end to end.

Runs EngAIn's own 8080 handler (signed /scene/activate, /command through the gateway, /snapshot/peek) in this
process on an ephemeral port, loads a PLACEHOLDER Test Bench configuration through the gateway as an operator,
then runs the arena headless with --arena-selftest: reset (signed activation + first turn), attack, refused
attack without TP, end turn, an enemy acting, reset again, and the player standing on the floor.

ISOLATED TEST, NOT PRODUCTION: a disposable activation policy and key in a temp dir; the Test Bench log goes to the
temp dir. Every number below is a TEST-ONLY PLACEHOLDER, not an approved gameplay value.

Usage: python3 tests/arena_check.py [--screenshot=PNG]   (screenshot needs a display; needs `godot` on PATH; ENGAIN_ROOT, default
~/Desktop/burdens_of_a_forgotten_past/EngAIn; exit 0 = pass)
"""
import json
import os
import subprocess
import sys
import tempfile
import threading
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer
from pathlib import Path

PROJECT = Path(__file__).resolve().parent.parent
ENGAIN = Path(os.environ.get("ENGAIN_ROOT", Path.home() / "Desktop/burdens_of_a_forgotten_past/EngAIn"))
sys.path.insert(0, str(ENGAIN))
os.environ.setdefault("PYTHONDONTWRITEBYTECODE", "1")
sys.dont_write_bytecode = True

from tier2.godotsim import scene_activation_intake as sai  # noqa: E402
from tier2.godotsim.combat_test_support import exact_damage_rows, fighter_fields  # noqa: E402
from tier2.godotsim.http_handlers import RuntimeHTTPHandler  # noqa: E402
from tier2.godotsim.runtime_core import EngAInRuntime  # noqa: E402

ACTIVATOR = "arena-test-activator"
PLAYER, ENEMY_A, ENEMY_B = "proposed.char.geralt", "arena.enemy.a", "arena.enemy.b"


def pools(hp, stam, mp):
    return {"health": hp, "max_health": hp, "resources": {
        "resource.stamina": {"current": stam, "max": stam}, "resource.mp": {"current": mp, "max": mp}}}


# Same shape integration/engain/arena.py (unified-codex-prototype) builds; values are placeholders.
SCENE = {
    "scene_id": "scene.gameplay_arena", "title": "Gameplay arena (test only)",
    "=segments": [{"type": "narration", "text": "Gameplay test arena. Test-only placeholder values."}],
    "entities": [
        {"entity_id": PLAYER, "name": "Geralt", "side": "player", "pos": [0.0, 0.0, 0.0], **pools(30.0, 10.0, 10.0),
         **fighter_fields(power=5)},
        {"entity_id": ENEMY_A, "name": "Enemy A", "side": "enemy", "pos": [-3.0, 0.0, -6.0], **pools(20.0, 10.0, 5.0),
         **fighter_fields(power=5)},
        {"entity_id": ENEMY_B, "name": "Enemy B", "side": "enemy", "pos": [3.0, 0.0, -6.0], **pools(20.0, 10.0, 5.0),
         **fighter_fields(power=5)},
    ],
    "arena": {"test_only": True, "runtime_scene_id": "scene.gameplay_arena", "player": PLAYER,
              "basic_attack": {"command": "combat/damage", "action_id": "action.basic_attack"},
              "placements": {PLAYER: [0, 0, 0], ENEMY_A: [-3, 0, -6], ENEMY_B: [3, 0, -6]}},
}
BENCH = {"schema": "engain.gameplay_test_config.v1", "test_only": True, "config_id": "PLACEHOLDER arena check",
         "overrides": [
             {"key": "everyone", "parameter": "tp.capacity", "scope": "global", "target": "", "value": 1},
             {"key": "enemies", "parameter": "tp.capacity", "scope": "side", "target": "enemy", "value": 2},
             {"key": "attack", "parameter": "action.basic_attack.tp_cost", "scope": "global", "target": "",
              "value": 1},
             # combat values EngAIn resolves damage with: every hit lands for exactly the ability's power (5)
             *({"key": f"x{i}", "parameter": p, "scope": s, "target": t, "value": v}
               for i, (p, s, t, v) in enumerate(exact_damage_rows()))]}


def post(url, body):
    req = urllib.request.Request(url, data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        return resp.status, json.loads(resp.read())


def main():
    with tempfile.TemporaryDirectory(prefix="arena_") as tmp:
        tmp = Path(tmp)
        os.environ[sai.FLAG_ENV] = "1"
        os.environ[EngAInRuntime.TESTBENCH_LOG_ENV] = str(tmp / "testbench_results.log")
        policy = tmp / "activation_policy.json"
        policy.write_text(json.dumps({"contract": "engainos.local_client_policy.v1",
                                      "clients": {ACTIVATOR: {"routes": ["activate"]}}}))
        RuntimeHTTPHandler.runtime = runtime = EngAInRuntime()
        RuntimeHTTPHandler.activation_intake, why = sai.compose_from_environment(
            policy_path=policy, transport_dir=tmp / "transport")
        assert RuntimeHTTPHandler.activation_intake is not None, why
        server = ThreadingHTTPServer(("127.0.0.1", 0), RuntimeHTTPHandler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        url = f"http://127.0.0.1:{server.server_address[1]}"

        code, result = post(url + "/command", {"command": "testbench/apply", "config": BENCH,
                                               "reality_mode": "DRAFT", "actor_authority_tier": 2, "actor_id": "owner"})
        assert code == 200 and result.get("status") == "queued", (code, result)
        (tmp / "arena_scene.json").write_text(json.dumps(SCENE))
        env = dict(os.environ, ENGAIN_RUNTIME_URL=url, ENGAIN_ARENA_SCENE=str(tmp / "arena_scene.json"),
                   ENGAIN_ACTIVATOR_CLIENT_ID=ACTIVATOR,
                   ENGAIN_ACTIVATOR_KEY_FILE=str(tmp / "transport" / sai.SERVER_NAME / f"{ACTIVATOR}.key"))
        shot = [a for a in sys.argv[1:] if a.startswith("--screenshot=")]  # needs a display (e.g. xvfb-run)
        out = subprocess.run(["godot", *([] if shot else ["--headless"]), "--path", str(PROJECT),
                              "res://arena/arena.tscn", "--", "--arena-selftest", *shot],
                             env=env, capture_output=True, text=True, timeout=300)
        line = next((l for l in out.stdout.splitlines() if l.startswith("ARENA_RESULT ")), None)
        if line is None:
            print(out.stdout[-4000:], out.stderr[-4000:])
            raise SystemExit(f"arena self-test produced no result (exit {out.returncode})")
        failures = []
        for name, ok, detail in json.loads(line[len("ARENA_RESULT "):])["checks"]:
            print(("PASS " if ok else "FAIL ") + name + ("" if ok else f"  {json.dumps(detail)[:600]}"))
            failures += [] if ok else [name]
        logged = [json.loads(l) for l in (tmp / "testbench_results.log").read_text().splitlines()]
        stamped = [e for e in logged if e.get("type") == "gameplay/action"]
        ok = len(stamped) >= 2 and all(e["test_config"]["config_id"] == BENCH["config_id"] for e in stamped)
        print(("PASS " if ok else "FAIL ") + "arena_results_are_logged_with_the_test_bench_revision")
        failures += [] if ok else ["arena_results_are_logged_with_the_test_bench_revision"]
        resolved = [e for e in logged if e.get("type") == "gameplay/attack_resolved"]
        ok = len(resolved) >= 2 and all(e["resolution"]["amount"] == 5 for e in resolved)
        print(("PASS " if ok else "FAIL ") + "engain_resolved_every_attack")
        failures += [] if ok else ["engain_resolved_every_attack"]
        try:
            post(url + "/command", {"command": "combat/damage", "source": PLAYER, "target": ENEMY_B, "damage": 99,
                                    "reality_mode": "DRAFT", "actor_authority_tier": 1, "actor_id": "godot"})
            ok = False
        except urllib.error.HTTPError as err:
            ok = err.code == 403 and "client may not set damage" in err.read().decode()
        print(("PASS " if ok else "FAIL ") + "client_damage_amount_is_refused")
        failures += [] if ok else ["client_damage_amount_is_refused"]
        server.shutdown()
        runtime.running = False
    print(f"ARENA {'PASS' if not failures else 'FAIL'} ({len(failures)} failed)")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
