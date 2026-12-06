# yardmaster (empire fleet maintenance)

## Purpose

Maintain a configured fleet across the empire: for each configured ship
type, keep a target number of ships **docked or building** empire-wide;
when the count falls short, queue new builds at the shipyards best able
to complete them soon. Implemented by `yardmaster.pl` in the repo root.
The scope is **stocking only**; every RPC-level support it needs already
exists in `Client.pm` and is kept there.

- **Fleet config**: a JSON fleet file (`yardmaster.json`, type ->
  target count) merged with repeatable `--ship type=N` CLI overrides.
- **Build-only**: yardmaster never sends, recalls, or scuttles ships.
  Surplus ships are left alone; a shortfall is filled, never trimmed.
- **Empire-wide targets**: counts are summed across every managed body,
  not enforced per body. Placement - which planet builds - is decided
  per run from dock space, resources, and completion times.

## Key decisions

- **Counting** (per configured type): **docked + building only**.
  Docked ships are rows of the body's `view_all_ships` with
  `task eq 'Docked'`; building ships are the yard queues'
  `ships_building` entries (counted as `quantity // 1`). Ships out on
  missions (Travelling, Mining, Supply Chain, Waste Chain, Orbiting,
  Defend) do **not** count: with a target of 20 probes and 5 out
  probing, yardmaster builds 5 more that briefly overstock when those
  return. Deliberate - the target models the home stock, not the
  census.
- **Building counts come from yard queues**, not from the ship list's
  `Building` rows: the queue is authoritative for what is in progress
  and its `date_completed` values feed the completion model below.
  (The Client folds new builds into the cached ship list too; the
  queue re-fetch replaces those stubs on completion.)
- **Never scuttle**: an empire over target is reported, not corrected.
  Ships may be mid-mission; destroying docked surplus is an operator
  decision.
- **Bodies in scope**: every `empire_status->{planets}` body
  (optionally `--body` regex filtered) that has both a Space Port and
  a Shipyard. A body whose data fetch RPC fails is skipped with a
  warning - one bad body never aborts the run (including the cached
  RPC-limit 1010, per AGENTS.md).
- **Dock math**: a body's dock capacity is **twice the sum of its
  Space Port levels** (single port: twice its level, per the api-spec
  `spaceport/view` description; multiple ports sum). Every ship row
  returned by `view_all_ships` occupies one dock - docked,
  travelling, building, and chain-task ships alike; a ship reserves
  its dock when queued for building and keeps it while in flight.
  `docks_free = 2 x sum(port levels) - all ship rows of the body`.
- **Queue capacity**: per yard, a shipyard holds at most its **level**
  in ships being built (`queue_room = yard level - ships_building at
  that yard`). The server refuses over-capacity builds with error
  1013; the same error also reports missing per-type prerequisite
  buildings.
- **Placement algorithm** (`plan_builds` - a pure method, no client
  access, so tests drive it directly): a per-run state of
  - per-yard `work_done` = `max(now, latest date_completed in that
    yard's queue)` - builds already in progress delay new builds at
    the same yard,
  - per-body `docks_free`,
  - per-yard `queue_room`,
  - per-body estimated stores (decremented as assignments are made).
  Greedy: for each ship still needed, pick the passing yard with the
  **smallest `work_done`** and assign one ship there;
  `work_done += cost.seconds` - completion times stack sequentially
  per yard, exactly as the server stacks them. A yard passes only
  when all gates hold:
  - the type is buildable there (`get_buildable`'s `can`, else its
    `reason` is recorded for the report),
  - `docks_free > 0` on its body,
  - `queue_room > 0` at the yard,
  - the body's estimated stores still cover the ship (affordability,
    with a running per-body decrement so multiple types assigned to
    one body never double-spend the same ore),
  - the resulting completion time lands within `now +
    max_build_time` (the cutoff: a yard buried under hours of queue
    is skipped this run and picks up work in a later run as its
    queue drains).
  Stop at the shortfall met or at no passing yard; the blocking gate
  is reported per yard (docks full / can't afford / queue full / past
  cutoff / not buildable + reason).
- **Cheap types first**: types are planned in ascending
  `cost.seconds` order so cheap ships claim yard/dock/store budget
  before expensive ones (harbormaster precedent).
- **Affordability is reckoned locally**, from
  `Client::estimated_body_status` (the cached snapshot advanced by
  its own production rates, clamped to capacity) with
  `affordable_count`-style per-ship division - the same approach as
  probe_hunter's probe builds. `get_buildable`'s `can` flag rides a
  30-minute cache, so its resource verdict is stale on arrival; only
  its prerequisite verdict (and per-ship cost table) is trusted.
- **`get_buildable`'s `docks_available` and `build_queue_used` are
  not trusted** (same staleness); dock and queue figures are computed
  from `view_all_ships` and the yard queues instead.
- **Batch builds with fallback**: one `yard_build(yard, type, n)`
  call per yard per type; on a `LacunaRPCException` retry the same
  yard with quantity 1 (probe_hunter precedent). Expected failure
  codes: 1011 resources (data names the resource), 1013 queue full
  or prerequisites, 1009 docks. A race between plan and build (a
  ship lands, a store dips) surfaces as one of these and costs at
  most one retry.
- **Class-based, cargomaster style**: `Yardmaster->new(client =>
  ..., out => ..., args => ...)` receives the Client, an output
  wrapper (`emit`/`emit_debug`), and the parsed CLI; all state lives
  on the instance so tests inject fakes and no state leaks between
  them. No script globals - not even constants are needed.
- RPC error handling everywhere: `eval` +
  `Exception::Class->caught('LacunaRPCException')` -> emit and skip;
  `die $@ if $@` for real errors.

## CLI

Usage: `./run_perl.sh yardmaster.pl [--fleet yardmaster.json]
[--ship type=N ...] [--body regex ...] [--max-build-time 2h]
[--noaction]`

- `--fleet` FILE: JSON hash of ship type -> target count. Default
  `yardmaster.json`; optional when `--ship` is given; a missing
  default file is not an error (fleet-file only mode reads it,
  silently skipping an absent file). The live fleet file is
  gitignored; `yardmaster.json.template` documents the shape.
- `--ship` / `-s` `type=N` (repeatable): overrides or extends the
  fleet file. Malformed specs die with a usage hint. At least one
  source (file or option) must yield a target, else usage error.
- `--body` / `-b` regex (repeatable): manage only bodies whose name
  matches one of the patterns (default: all bodies).
- `--max-build-time`: duration `NNs`, `NNm`, `NNh`, or `NNd`
  (default `2h`). Assignments whose completion would land past
  `now + cutoff` are skipped.
- `--noaction` / `-n`: plan and report, zero RPC mutations.
- `--config`, `--debug` (repeatable), `--quiet`, `--help` as usual.

## Flow

1. **Startup**: parse options; read the fleet file if present; merge
   `--ship` overrides; parse `--max-build-time` to seconds; die
   with a usage hint when no targets are configured.
2. **resolve_bodies**: fresh `empire_status` (invalidated first);
   `--body` regexes filter the planet names; bodies sorted by name.
   A pattern matching nothing is fatal.
3. **scan_bodies**: per body - Space Ports and Shipyards via
   `find_building` in list context; skip bodies lacking either
   (debug-reported). For each remaining body:
   `port_all_ships`, per yard `yard_queue` + `yard_buildable`, and
   `estimated_body_status`. Each body's fetches are eval-isolated:
   an RPC failure skips that body with a warning.
4. **Count** per configured type: docked + building, summed
   empire-wide; `shortfall = target - have`. Zero-or-negative
   shortfalls are reported as satisfied.
5. **plan_builds** per type, cheapest first, over the shared
   placement state (running decrements across types). Unassignable
   shortfall records the blocking gate per yard.
6. **execute_builds**: `--noaction` gates all mutations. Per
   assignment (yard, type, count): one batch `yard_build`, fallback
   quantity 1 on `LacunaRPCException`; both failing -> failure
   counted, next assignment. Successful builds report the yard
   coordinates and count.
7. **Summary**: per type `have/target`, then `built=`, `failed=`,
   `bodies=`, `skipped=`.

## Server-side facts this design depends on

(Shapes verified against `api-spec/` - the TLE Community OpenAPI
clone in this repo: `src/spec/paths/buildings/shipyard.ts` and
`src/spec/paths/buildings/spaceport.ts`. Semantics cross-checked in
`../lacuna_server`. The live server accepts the classic method names
`build_ship` / `view_all_ships` used by `Client.pm` - proven by
`log/` traffic - while the v2 clone registers `build_fleet` /
`view_all_fleets`; trust `api-spec/` for shapes, the clone only for
semantic detail.)

- Ships are **built at the Shipyard** and **docked at the Space
  Port**; a body needs both to participate.
- `spaceport/view_all_ships(building_id, { no_paging => 1 })` ->
  `{ ships: [ { id, type, type_human, task, ... } ], number_of_ships,
  status }` - every ship of the body, whatever it is doing: task is
  one of Building, Defend, Docked, Mining, Orbiting, Supply Chain,
  Travelling, Waiting on Trade, Waste Chain.
- `spaceport/view` -> `max_ships` ("twice the level of the Space
  Port"), `docks_available`, `docked_ships` keyed by ship type.
- `shipyard/build_ship(building_id, type, quantity 1..600)` -> the
  post-build queue (same shape as `view_build_queue`); builds stack
  sequentially: a new entry's `date_completed` = previous queue end +
  build seconds.
- `shipyard/view_build_queue` -> `{ number_of_ships_building,
  cost_to_subsidize, ships_building: [ { id, type, type_human,
  date_completed } ] }`; `date_completed` format
  `%Y %m %d %H:%M:%S %z`, parsed by `Client::parse_time`.
- `shipyard/get_buildable` -> `{ buildable: { <type>: { can, reason,
  cost { seconds, food, water, energy, ore, waste }, attributes } },
  docks_available, build_queue_max, build_queue_used, status }`.
- Build refusal codes: **1011** not enough resources (data names the
  resource), **1013** shipyard queue full or per-type prerequisite
  buildings missing, **1009** not enough docks at the Space Port.
  Ships under construction reserve their docks at queue time;
  in-flight ships keep theirs.
- RPC limits: ~2500/day, 1010 on exceed, with the cached
  short-circuit described in AGENTS.md; a cached-limit exception is
  just another per-body skip.

## Client support (already in `Client.pm` - kept)

- `Client::port_all_ships(body_id)`: cached `spaceport_view_all_ships`
  with completion-aware expiry; `yard_build` folds queued ships into
  it as `Building` rows until the server's full records replace them.
- `Client::yard_queue(yard_id)`: cached `shipyard_view_build_queue`,
  paged until complete, cached until the earliest completion.
- `Client::yard_buildable(yard_id)`: cached `shipyard_buildable`
  (30-minute TTL, tightened by pending building completions) - the
  per-type cost table and prerequisite verdict.
- `Client::yard_build(yard_id, type, count)`: the mutation; adjusts
  body stores, invalidates `shipyard_buildable`, and re-caches the
  post-build queue it returns.
- `Client::estimated_body_status(body_id)`: the cached body snapshot
  advanced by `*_hour` rates, clamped to capacity - the
  affordability source with no RPC.
- `Client::find_building` (list context), `Client::empire_status`,
  `Client::parse_time` / `Client::format_time`.

## Edge cases

- No fleet file and no `--ship`: usage error. A fleet file naming a
  type no yard can build (prerequisites, unknown type): reported
  once with the `get_buildable` reason, nothing planned for it.
- A body with a Space Port but no Shipyard (or vice versa): skipped -
  without both, it can neither stock nor build.
- A configured type whose shortfall cannot be placed anywhere:
  reported with the blocking gate per yard; later runs retry as
  queues drain and stores recover.
- Dock room or stores vanish between plan and build (a ship lands, a
  build elsewhere spends the ore): the server refuses with 1009/1011
  and the fallback retry absorbs it.
- `--noaction` performs no RPC mutations; the plan is printed with
  the same per-yard detail a live run would act on.
- `--body` pattern matching nothing: fatal, since it almost certainly
  names a planet that was abandoned or renamed.

## Files

- `yardmaster.pl` in the repo root - the class-based implementation
  (`Yardmaster->new(client => ..., out => ..., args => ...)`;
  `Yardmaster::Output` for emit/emit_debug; `package main` holds
  only usage and the `main()` CLI parser).
- `yardmaster.json.template`: the fleet file shape; the live
  `yardmaster.json` is gitignored.
- `t/test_yardmaster.t.pl`: FakeClient + FakeOut injected through the
  constructor - duration/spec parsing, fleet merge, counting,
  `plan_builds` state cases (stacking, dock/queue/afford/cutoff
  gates, multi-type store decrements), and full `run` passes
  (noaction emits a plan with zero mutation calls; a live run issues
  the expected `yard_build` calls, with the fallback retry on a
  thrown 1013).

## Verification

1. `./run_perl.sh yardmaster.pl --help` prints usage.
2. `./run_perl.sh yardmaster.pl --noaction --ship probe=3 --debug`:
   inspect the plan against the live empire (counts, gates, chosen
   yards, stacked completion times).
3. `./run_perl.sh t/test_yardmaster.t.pl` passes.
4. A live `--noaction` run with the real fleet file, then a small
   real build (one cheap type, quantity 1) verified in
   `view_build_queue` afterward.
