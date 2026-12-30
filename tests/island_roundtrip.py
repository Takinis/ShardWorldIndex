"""Run offline DST shards against a fresh, isolated Island Adventures save."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile
import time

MOD = Path(__file__).resolve().parents[1]
MODS = MOD.parent
BIN = MODS.parent / "MacOS" / "dontstarve_dedicated_server_nullrenderer"


def setup(shards, port, pause=False, mixed=False, louis=False):
    for name, folder in (("ia-core", "3435352667"), ("ia-shipwrecked", "1467214795")):
        source = MODS.parents[4] / "workshop/content/322330" / folder
        link = MODS / name
        if not (source / "modinfo.lua").is_file():
            raise FileNotFoundError(source)
        if not link.exists():
            link.symlink_to(source, target_is_directory=True)
        if not link.samefile(source):
            raise FileExistsError(link)
    root = Path(tempfile.mkdtemp(prefix="SWI-", dir=Path.home() / "Documents/Klei"))
    cluster = root / "Cluster_1"
    cluster.mkdir()
    (cluster / "cluster.ini").write_text(f"""[GAMEPLAY]
pause_when_empty = {str(pause).lower()}
max_players = 6
[NETWORK]
offline_cluster = true
lan_only_cluster = true
cluster_name = SWI Offline Test
[MISC]
console_enabled = true
[SHARD]
shard_enabled = {str(len(shards) > 1).lower()}
bind_ip = 127.0.0.1
master_ip = 127.0.0.1
master_port = {19765 + port}
cluster_key = {root.name}
""")
    for i, (shard, shard_id) in enumerate(shards.items()):
        directory = cluster / shard
        directory.mkdir()
        (directory / "server.ini").write_text(f"""[NETWORK]
server_port = {11000 + port + i}
[SHARD]
is_master = {str(i == 0).lower()}
name = {shard}
id = {shard_id}
[STEAM]
master_server_port = {27886 + port + i}
authentication_port = {9886 + port + i}
""")
        preset = "DST_CAVE" if i else "SURVIVAL_TOGETHER"
        if mixed and i >= 2:
            preset = ("SURVIVAL_SHIPWRECKED_CLASSIC", "SURVIVAL_VOLCANO_CLASSIC")[i - 2]
        (directory / "worldgenoverride.lua").write_text(
            f'return {{override_enabled=true, preset="{preset}"}}\n')
        mods = ["ShardWorldIndex", "ia-core", "ia-shipwrecked"]
        if louis:
            mods.extend(["GlassicAPI", "Louis-Manutsawee"])
        entries = ", ".join(f'["{name}"]={{enabled=true}}' for name in mods)
        (directory / "modoverrides.lua").write_text("return {" + entries + "}\n")
    return root


def launch(root, shard):
    with (root / f"{shard}.log").open("ab") as log:
        return subprocess.Popen([BIN, "-conf_dir", root.name, "-cluster", "Cluster_1",
                                 "-shard", shard, "-offline"], cwd=BIN.parent,
                                stdin=subprocess.PIPE, stdout=log, stderr=subprocess.STDOUT)


def send(process, command):
    process.stdin.write((command + "\n").encode())
    process.stdin.flush()


def worlds(shards, island):
    surface = ("shipwrecked", "SURVIVAL_SHIPWRECKED_CLASSIC") if island else ("forest", "SURVIVAL_TOGETHER")
    secondary = ("volcano", "SURVIVAL_VOLCANO_CLASSIC") if island else ("cave", "DST_CAVE")
    return [(secondary if i else surface) + ((21 if island else 11) + i,)
            for i in range(len(shards))]

MARK = """
local box = SpawnPrefab("treasurechest")
box.Transform:SetPosition(8, 0, 8)
local gold = SpawnPrefab("goldnugget")
gold.components.stackable:SetStackSize(%d)
box.components.container:GiveItem(gold)
"""
CHECK = """
if TheWorld and TheWorld.ismastersim and ShardGameIndex.worldindex then
    local n = 0
    for _, box in ipairs(TheSim:FindEntities(8, 0, 8, 0.5)) do
        if box.prefab == "treasurechest" then
            local item = box.components.container:GetItemInSlot(1)
            n = item and item.prefab == "goldnugget" and item.components.stackable:StackSize() or -1
        end
    end
    print("SWICHECK", ShardGameIndex.worldindex:GetRuntimeWorldType(),
        TheNet:GetSessionIdentifier(), n, GetTableSize(Shard_GetConnectedShards()),
        ShardGameIndex:GetGenOptions().id, GetRegisteredWorld("sw") ~= nil, TheNet:IsServerPaused())
end
"""


def wait_for_world(process, log, expected, peers, create=False, replay=False, loaded=False, rollback=False):
    world, preset, count = expected
    deadline = time.monotonic() + 180
    command = (MARK % count if create else "") + CHECK
    loaded = loaded or create
    replayed = False
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError(f"{world}: server exited with {process.returncode}")
        if loaded:
            send(process, " ".join(command.split()))
            command = CHECK
        time.sleep(0.4)
        for line in log.readlines():
            if "Telling Client our new session identifier:" in line:
                loaded = True
            if "rollback refused" in line.lower() or ("Synchronizing backward" in line and not rollback):
                raise RuntimeError(line)
            if "]: SWIREPLAY\t" in line:
                print(line.strip(), flush=True)
                replayed = True
            if "]: SWIREQUEST\tfalse" in line:
                raise RuntimeError(line)
            if "LUA ERROR stack traceback" in line or "MOD ERROR:" in line:
                raise RuntimeError(line)
            if "]: SWICHECK\t" not in line:
                continue
            actual, session, gold, peer, level, registered, paused = line.split()[2:]
            if actual != world or int(peer) < peers:
                continue
            if level != preset or registered != "true" or session == "nil":
                raise RuntimeError(line)
            if replay and not replayed:
                time.sleep(2)
                send(process, 'local id = TheNet:GetCurrentSnapshot() - 1 '
                     'TheWorld:PushEvent("secondary_autosaverupdate", {snapshot=id}) '
                     'print("SWIREPLAY", id, TheNet:GetCurrentSnapshot())')
                continue
            print(line.strip(), flush=True)
            return session, int(gold)
    raise TimeoutError(f"Waiting for {world} in {log.name}")


def saved_snapshots(root, shards, pair, sessions):
    numbers = []
    for shard, (world, _, _) in zip(shards, pair):
        directory = root / "Cluster_1" / shard / "save/session" / sessions[shard, world]
        numbers.append(max(int(path.name) for path in directory.iterdir()
                           if path.name.isdigit() and path.stat().st_size > 0))
    return numbers


def restart(root, shards, servers, logs, indexes, interrupt=False):
    for i in indexes:
        if interrupt:
            servers[i].kill()
        else:
            send(servers[i], "c_shutdown(true)")
    for i in indexes:
        status = servers[i].wait(timeout=30)
        if not interrupt and status != 0:
            raise RuntimeError(f"Shutdown exited with {status}")
        logs[i].seek(0, 2)
        servers[i] = launch(root, list(shards)[i])


def change_topology(root, shards, servers, logs):
    names = list(shards)
    originals = []
    for i, expected in enumerate(worlds(shards, False)):
        wait_for_world(servers[i], logs[i], expected, 2 if i == 0 else 1)
        originals.append(wait_for_world(servers[i], logs[i], expected, 1, create=True))
    for operation in ("rename", "change_id", "remove"):
        for server in servers:
            send(server, "c_shutdown(true)")
        for server, log in zip(servers, logs):
            if server.wait(timeout=30):
                raise RuntimeError("Server shutdown failed")
            log.seek(0, 2)
        config = root / "Cluster_1" / names[2] / "server.ini"
        if operation == "rename":
            config.write_text(config.read_text().replace("name = Caves2", "name = East"))
        elif operation == "change_id":
            config.write_text(config.read_text().replace("id = 3", "id = 7"))
            shards[names[2]] = 7
        else:
            shards.pop(names[2])
            servers.pop()
            logs.pop().close()
        for i, shard in enumerate(shards):
            servers[i] = launch(root, shard)
        for i, expected in enumerate(worlds(shards, False)):
            current = wait_for_world(servers[i], logs[i], expected, len(shards)-1 if not i else 1)
            if current != originals[i]:
                raise RuntimeError(f"{operation} changed session or marker: {current}")
        if operation != "rename":
            send(servers[0], 'print("SWIGUARD",c_switchworld("sw"))')
            line = wait_for_line(servers[0], logs[0], "]: SWIGUARD")
            if not line.strip().endswith("false"):
                raise RuntimeError("Missing shard did not block switching")
            old_id = 3 if operation == "change_id" else 7
            send(servers[0], f'c_swi_retire_shard("{old_id}")')
            wait_for_line(servers[0], logs[0], f"Retired shard {old_id} ")
        print("PASS:", operation, flush=True)
    return {(shard, world[0]): originals[i][0] for i, (shard, world) in enumerate(zip(shards, worlds(shards, False)))}


def interrupt_generation(root, shards, servers, logs):
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        for line in logs[0].readlines():
            if "Generating world with these parameters" in line:
                print("Interrupting Master during worldgen", flush=True)
                restart(root, shards, servers, logs, [0], interrupt=True)
                return
        time.sleep(0.1)
    raise TimeoutError("No world generation")


def wait_for_line(process, log, marker, timeout=90):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        for line in log.readlines():
            if "RemoteCommandInput:" not in line and marker in line:
                print(line.strip(), flush=True)
                return line
            if "LUA ERROR" in line or "MOD ERROR:" in line:
                raise RuntimeError(line)
        if process.poll() is not None:
            raise RuntimeError(f"Server exited before {marker}")
        time.sleep(.05)
    raise TimeoutError(marker)


def load_survivor_tests(process):
    source = Path(__file__).with_name("island_survivors.lua").read_text()
    send(process, 'TheWorld.swi_source=""')
    for pos in range(0, len(source), 600):
        send(process, "TheWorld.swi_source=TheWorld.swi_source.." + json.dumps(source[pos:pos+600]))
    send(process, "TheWorld.swi_test=assert(loadstring(TheWorld.swi_source))()")


def check_map(process, log, maps, world):
    reveal = "true" if world not in maps else "false"
    send(process, f'local ok,signature=pcall(TheWorld.swi_test.map_record,{reveal}) '
         'print("SWIMAP",ok,signature)')
    line = wait_for_line(process, log, "]: SWIMAP", 15)
    if line.split()[2] != "true":
        raise RuntimeError(line)
    signature = line.split()[3]
    if world not in maps and signature in maps.values():
        raise RuntimeError("Different exploration patterns produced the same map")
    if signature != maps.setdefault(world, signature):
        raise RuntimeError(f"Map changed for {world}")


def check_survivors(process, log, seed=False, boats=False, louis=False):
    if louis:
        send(process, "TheWorld.swi_test.add_characters()")
    if seed:
        if boats:
            send(process, "TheWorld.swi_test.boats()")
        send(process, "TheWorld.swi_test.start()")
        time.sleep(2)
    send(process, 'local ok,n=pcall(TheWorld.swi_test.inspect) print("SWISURVIVORS",ok,n,#AllPlayers)')
    line = wait_for_line(process, log, "]: SWISURVIVORS", 15)
    if line.split()[2:] != ["true", "12" if louis else "10", "0"]:
        raise RuntimeError(line)
    if boats and not seed:
        send(process, 'local ok,n=pcall(TheWorld.swi_test.check_boats) print("SWIBOATS",ok,n)')
        line = wait_for_line(process, log, "]: SWIBOATS", 15)
        if line.split()[2:] != ["true", "2"]:
            raise RuntimeError(line)


def interrupt_transition(root, shards, servers, logs, pair, sessions, phase, request):
    # Stop at a specific callback in the disposable process only.
    target = len(shards) - 1 if phase in ("K04", "T07") else 0
    if phase in ("K03", "K04", "U06"):
        before = saved_snapshots(root, shards, pair, sessions)
        send(servers[0], "c_save()")
        deadline = time.monotonic() + 25
        while min(saved_snapshots(root, shards, pair, sessions)) <= max(before):
            if time.monotonic() > deadline:
                raise TimeoutError("Initial save")
            time.sleep(.25)
        hook = ('local f=ShardGameIndex.SaveCurrent function ShardGameIndex:SaveCurrent(cb,shutdown) '
                'self.SaveCurrent=f return f(self,function(ok) assert(ok~=false) print("SWISTOP") end,shutdown) end')
    elif phase == "K09":
        hook = ('local f=ShardGameIndex.Save local source=ShardGameIndex:GetSession() '
                'function ShardGameIndex:Save(cb) if self:GetSession()==source then return f(self,cb) end '
                'self.Save=f return f(self,function(ok) assert(ok~=false) print("SWISTOP") end) end')
    else:
        hook = 'StartNextInstance=function() print("SWISTOP") end'
    if phase != "T07":
        for i in (range(len(shards)) if phase == "K10" else [target]):
            send(servers[i], hook + ' print("SWIARMED")')
            wait_for_line(servers[i], logs[i], "]: SWIARMED")
    send(servers[0], f'print("SWIREQUEST", {request})')
    if phase == "T07":
        wait_for_line(servers[target], logs[target], "Generating world with these parameters")
        restart(root, shards, servers, logs, [target], interrupt=True)
        return
    indexes = range(len(shards))
    for i in (indexes if phase == "K10" else [target]):
        wait_for_line(servers[i], logs[i], "]: SWISTOP")
    restart(root, shards, servers, logs, indexes, interrupt=phase != "U06")
    if phase == "K10":
        return
    for i, shard in enumerate(shards):
        world, _, gold = pair[i]
        result = wait_for_world(servers[i], logs[i], pair[i], len(shards) - 1 if i == 0 else 1)
        if result != (sessions[shard, world], gold):
            raise RuntimeError(f"{phase} recovery mismatch on {shard}: {result}")
    print(f"PASS: {phase} source restored, retrying", flush=True)
    send(servers[0], f'print("SWIREQUEST", {request})')


def test_rollback(root, shards, servers, logs, pair, sessions):
    for delta in (0, 1):
        before = saved_snapshots(root, shards, pair, sessions)
        for i, (_, _, count) in enumerate(pair):
            if delta:
                send(servers[i], 'for _, box in ipairs(TheSim:FindEntities(8,0,8,0.5)) do '
                     'if box.prefab=="treasurechest" then '
                     f'box.components.container:GetItemInSlot(1).components.stackable:SetStackSize({count + delta}) end end')
        time.sleep(1)
        send(servers[0], "c_save()")
        deadline = time.monotonic() + 30
        while min(saved_snapshots(root, shards, pair, sessions)) <= max(before):
            if time.monotonic() > deadline:
                raise TimeoutError("Save before rollback")
            time.sleep(0.5)
        for i, shard in enumerate(shards):
            world, _, count = pair[i]
            observed = wait_for_world(servers[i], logs[i], pair[i], 0, loaded=True)
            if observed != (sessions[shard, world], count + delta):
                raise RuntimeError(f"Unexpected state before rollback: {observed}")
    send(servers[0], "c_rollback(1)")
    for i, shard in enumerate(shards):
        world, _, count = pair[i]
        observed = wait_for_world(servers[i], logs[i], pair[i], len(shards) - 1 if i == 0 else 1, rollback=True)
        if observed != (sessions[shard, world], count):
            raise RuntimeError(f"Incorrect rollback: {observed}")
    print("PASS: rollback restored all markers", flush=True)


def check_connected_portal(shards, servers, logs):
    expected = worlds(shards, False)[:2] + worlds(shards, True)[:2]
    for i, world in enumerate(expected):
        wait_for_world(servers[i], logs[i], world, 3 if i == 0 else 1)
    send(servers[0], 'local p=SpawnPrefab("seaworthy") local d=CONSTANT_DIMENSIONS.SHIPWRECKED '
         'local w=p.components.worthyportal local offered=table.contains(GetValidWorthyPortalDestinations(p),d) '
         'local ready=w.ondestinationselectedfn(p,nil,d) '
         'print("SWIPORTAL",offered,ready,p.components.worldmigrator.linkedWorld,ShardGameIndex.worldindex:IsActive())')
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        for line in logs[0].readlines():
            if "]: SWIPORTAL\t" in line:
                if line.split()[2:] != ["true", "true", str(list(shards.values())[2]), "false"]:
                    raise RuntimeError(line)
                print("PASS:", line.strip(), flush=True)
                return
        time.sleep(0.25)
    raise TimeoutError("No portal result")


def check_links(servers, logs, step):
    if step == 0:
        send(servers[0], 'for _,p in pairs(ShardPortals) do if p.prefab=="cave_entrance" then '
             'p.components.workable:WorkedBy_Internal(TheWorld,100) break end end')
    time.sleep(2)
    names = ("volcano", "volcano_exit") if step % 2 else ("cave_entrance_open", "cave_exit")
    links = []
    for i, (server, log) in enumerate(zip(servers, logs)):
        send(server, 'for _,p in pairs(ShardPortals) do local m=p.components.worldmigrator '
             'print("SWILINK",p.prefab,m.id,m.linkedWorld,m:GetStatusString()) end print("SWILINKEND")')
        deadline = time.monotonic() + 10
        rows = []
        while time.monotonic() < deadline:
            for line in log.readlines():
                if "]: SWILINK\t" in line:
                    rows.append(line.split()[2:])
                if "]: SWILINKEND" in line:
                    break
            else:
                time.sleep(0.2)
                continue
            break
        valid = {row[1] for row in rows if row[0] == names[i] and row[2:] == [str(2-i), "active"]}
        links.append(valid)
        print("Portals", names[i], sorted(valid), flush=True)
    if not links[0].intersection(links[1]):
        raise RuntimeError(f"No active paired portals: {links}")


def timed_restart(root, shards, servers, logs, pair, sessions, interval):
    started = time.monotonic()
    before = saved_snapshots(root, shards, pair, sessions)
    for elapsed in (0, interval // 2, interval):
        time.sleep(max(0, started + elapsed - time.monotonic()))
        rss = [int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(s.pid)])) for s in servers]
        size = sum(p.stat().st_size for p in (root / "Cluster_1").glob("*/save/**/*") if p.is_file())
        print(f"SOAK {elapsed}s rss_kib={rss} save_bytes={size}", flush=True)
    send(servers[0], 'TheWorld:PushEvent("ms_nextcycle")')
    deadline = time.monotonic() + 20
    while min(saved_snapshots(root, shards, pair, sessions)) <= max(before):
        if time.monotonic() > deadline:
            raise TimeoutError("Cycle autosave")
        time.sleep(0.5)
    print("Cycle autosave", saved_snapshots(root, shards, pair, sessions), flush=True)


def run(root, shards, servers, logs, args):
    sessions = change_topology(root, shards, servers, logs) if args.topology else {}
    maps = {}
    previous = None
    for step in range(args.rounds * 2 + 1):
        started = time.monotonic()
        pair = worlds(shards, step % 2)
        if step:
            before = saved_snapshots(root, shards, previous, sessions)
            request = 'c_switchworld("sw")' if step % 2 else "c_returnworld()"
            print(request, flush=True)
            if args.interrupt and step == (2 if args.interrupt == "K09" else 1):
                interrupt_transition(root, shards, servers, logs, previous, sessions, args.interrupt, request)
            else:
                send(servers[0], f'print("SWIREQUEST", {request})')
            if step == 1 and args.interrupt_generation:
                interrupt_generation(root, shards, servers, logs)
                recovered = wait_for_world(servers[0], logs[0], previous[0], 0)
                if recovered != (sessions["Master", "forest"], previous[0][2]):
                    raise RuntimeError(f"Incorrect source recovery: {recovered}")
                print("PASS: interrupted generation restored the forest. Retrying.", flush=True)
                send(servers[0], f'print("SWIREQUEST", {request})')
        for shard, server, log, expected in zip(shards, servers, logs, pair):
            world, _, count = expected
            key = shard, world
            peers = len(shards) - 1 if shard == "Master" else 1
            session, gold = wait_for_world(server, log, expected, peers, loaded=args.topology and not step,
                                           replay=step == 3 and world == "volcano")
            if key not in sessions:
                if gold or session in sessions.values():
                    raise RuntimeError(f"Unexpected initial state for {world}")
                sessions[key] = session
                session, gold = wait_for_world(server, log, expected, peers, create=True)
            if session != sessions[key] or gold != count:
                raise RuntimeError(f"{key}: expected {sessions[key]} with {count} gold")
            if step == 0 and shard != "Master" and args.check_clock:
                send(server, 'TheWorld:PushEvent("secondary_clockupdate", {segs={10,4,2}, '
                     'cycles=0, phase=0, moonphase=1, mooniswaxing=true, '
                     'totaltimeinphase=300, remainingtimeinphase=270})')
                if wait_for_world(server, log, expected, peers, loaded=True) != (session, count):
                    raise RuntimeError("Invalid clock update disrupted the secondary")
                if "Skipping incomplete secondary_clockupdate phase 0" not in Path(log.name).read_text(errors="replace"):
                    raise RuntimeError("Missing clock guard")
        if step:
            after = saved_snapshots(root, shards, previous, sessions)
            print(f"Transition {step} took {time.monotonic() - started:.1f}s", flush=True)
            print(f"Source snapshots {list(shards)}: {before} -> {after}", flush=True)
            if len(set(after)) != 1 or after[0] <= max(before):
                raise RuntimeError("Source shards did not advance to a common snapshot")
        if step == 1 and args.rollback:
            test_rollback(root, shards, servers, logs, pair, sessions)
        if args.links:
            check_links(servers, logs, step)
        if args.maps or args.survivors:
            load_survivor_tests(servers[0])
        if args.maps:
            check_map(servers[0], logs[0], maps, pair[0][0])
        if args.survivors:
            check_survivors(servers[0], logs[0], seed=step == 0, boats=args.boats, louis=args.louis)
            if step == 1 and args.crash_after_restore:
                restart(root, shards, servers, logs, [0], interrupt=True)
                recovered = wait_for_world(servers[0], logs[0], pair[0], 0)
                if recovered[0] != sessions["Master", "shipwrecked"]:
                    raise RuntimeError(f"Unexpected restored session: {recovered}")
                load_survivor_tests(servers[0])
                check_survivors(servers[0], logs[0], louis=args.louis)
                # The newly placed island chest had not been saved yet.
                if recovered[1] == 0:
                    wait_for_world(servers[0], logs[0], pair[0], 0, create=True)
        if step % 2 and args.interval:
            timed_restart(root, shards, servers, logs, pair, sessions, args.interval)
        if (step == 1 and args.restart) or (step % 2 and args.interval):
            indexes = {"all": range(len(shards)), "master": [0], "secondary": [1]}[args.restart]
            print(f"Restart: {args.restart}", flush=True)
            restart(root, shards, servers, logs, indexes)
            for i, shard in enumerate(shards):
                world, _, count = pair[i]
                peers = len(shards) - 1 if i == 0 else 1
                result = wait_for_world(servers[i], logs[i], pair[i], peers, loaded=i not in indexes)
                if result != (sessions[shard, world], count):
                    raise RuntimeError(f"Restart mismatch on {shard}: {result}")
            deadline = time.monotonic() + 25
            while len(set(saved_snapshots(root, shards, pair, sessions))) != 1:
                if time.monotonic() > deadline:
                    raise RuntimeError(f"Restart snapshots: {saved_snapshots(root, shards, pair, sessions)}")
                time.sleep(0.5)
            print(f"Restart snapshots: {saved_snapshots(root, shards, pair, sessions)}", flush=True)
        previous = pair
    print(f"PASS: {args.rounds} round trips in {root}", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--shards", type=int, choices=range(1, 5), default=2)
    parser.add_argument("--rounds", type=int, default=2)
    parser.add_argument("--custom", action="store_true")
    parser.add_argument("--restart", choices=["all", "master", "secondary"])
    parser.add_argument("--interrupt-generation", action="store_true")
    parser.add_argument("--interrupt", choices=["U06", "T07", "K03", "K04", "K09", "K10"])
    parser.add_argument("--port-offset", type=int, choices=range(16))
    parser.add_argument("--rollback", action="store_true")
    parser.add_argument("--check-clock", action="store_true")
    parser.add_argument("--pause", action="store_true")
    parser.add_argument("--mixed", action="store_true")
    parser.add_argument("--topology", action="store_true")
    parser.add_argument("--links", action="store_true")
    parser.add_argument("--survivors", action="store_true")
    parser.add_argument("--maps", action="store_true")
    parser.add_argument("--louis", action="store_true")
    parser.add_argument("--boats", action="store_true")
    parser.add_argument("--crash-after-restore", action="store_true")
    parser.add_argument("--interval", type=int, help="Wait this many seconds on each island visit before cycle save and restart")
    parser.add_argument("--stagger", type=int, default=0)
    parser.add_argument("--secondaries-first", action="store_true")
    args = parser.parse_args()
    if args.topology and (args.shards != 3 or args.custom or args.mixed):
        parser.error("Topology checks require three default shards")
    if args.boats or args.louis:
        args.survivors = True
    if args.crash_after_restore and (not args.survivors or args.shards != 1):
        parser.error("Crash after restore requires a single shard and --survivors")
    if args.links and (args.shards != 2 or args.custom or args.mixed):
        parser.error("Portal checks require Master and Caves")
    if args.interval is not None:
        if args.interval < 65 or args.pause or args.mixed:
            parser.error("Timed restarts require an active world for at least 65 seconds")
        args.restart = "all"
    if args.interrupt_generation and args.shards != 1:
        parser.error("Interrupted generation requires a single shard")
    if args.rounds < 1 or args.stagger < 0 or (args.restart == "secondary" and args.shards < 2):
        parser.error("Invalid round count, launch delay or secondary selection")
    names = ("Master", "East", "West", "North") if args.custom else ("Master", "Caves", "Caves2", "Caves3")
    if args.mixed:
        args.shards = 4
        names = ("Master", "Caves", "Shipwrecked", "Volcano")
    ids = (1, 3, 7, 12) if args.custom else (1, 2, 3, 4)
    shards = dict(zip(names[:args.shards], ids))
    if args.interrupt in ("T07", "K04") and len(shards) < 2:
        parser.error("This interruption requires a secondary")
    offset = args.port_offset if args.port_offset is not None else args.shards * 4 - 2
    root = setup(shards, offset, args.pause, args.mixed, args.louis)
    print(root, flush=True)
    servers = []
    logs = []
    try:
        order = list(reversed(shards)) if args.secondaries_first else list(shards)
        for shard in order:
            if servers and args.stagger:
                time.sleep(args.stagger)
            servers.append(launch(root, shard))
        if args.secondaries_first:
            servers.reverse()
        for shard in shards:
            logs.append((root / f"{shard}.log").open(errors="replace"))
        if args.mixed:
            check_connected_portal(shards, servers, logs)
        else:
            run(root, shards, servers, logs, args)
    finally:
        for server in servers:
            if server.poll() is None:
                server.terminate()
        for server in servers:
            try:
                server.wait(timeout=15)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()
        for log in logs:
            log.close()


if __name__ == "__main__":
    main()
