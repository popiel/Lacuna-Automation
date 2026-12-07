# cargomaster (empire resource balancing)

## Purpose

Own **empire resource balancing** via supply chains: keep resource
accumulation even across colonies so future needs can be met from
stocks on hand. Implemented by `cargomaster.pl` in the repo root. The
scope is **balancing only**; the RPC-level support it needs already
exists in `Client.pm` and is kept there.

- **Report**: every run prints per-body resource generation, grouped
  by category with the aggregate rate, then the individual type
  rates - each line showing native production and after-chain net
  side by side. Water, energy, and waste are single-type categories
  and appear only as the category line.
- **Empire balancing**: the same computation feeds a desired set -
  per resource type, chains from every surplus body to every deficit
  body, sized to equalize all colonies' net columns at one common
  level.  Straight-line chains are preferred; a source out of chain
  slots re-routes the excess through intermediates (cheapest added
  duty capacity first).
- **Mutation on request only**: chains change only with an explicit
  `--update N` (up to N chains, the desired-rate-furthest-from-current
  first). Without it the run is report-only, and no mutation - a
  rate, a create, or a victim replacement - ever pushes a planet's
  net production below zero.
- **Coarse rates**: every chain `resource_hour` the tool sets is a
  multiple of **100/h** - no fine-grained rates, so ordinary
  production drift never triggers trivial chain tweaking.

## Key decisions

- **Generation model** (per body, per resource type): the amount of
  food and ore generated on a planet is determined by **summing the
  output of individual producer buildings** - per-building rates from
  the cached `Client::building_stats_for_level` (one read per
  building+level), never from raw category totals alone. Producers
  are identified data-driven, not by name, in two tiers: a
  **per-type verdict** (`Client::building_type_verdict`, keyed by
  building `url`, shared across bodies, recorded by
  `Client::record_building_type_verdict` from the first instance's
  stats - producer verdicts permanent, non-producer verdicts
  expiring after 30 days) gates the per-instance scan, so a
  non-producer type costs one probe per type, never one call per
  instance per level. A building whose stats report
  `food_hour`/`ore_hour` > 0 is a food/ore producer, covering Mine,
  Mining Ministry, the LCOT plans, and Beach permanents alike.
  Instance-dynamic types - the Ore Ministry, whose output depends on
  its mining platforms, and the Lost City of Tyleon parts, which
  produce at the set's minimum effective level (zero while
  incomplete - the server applies that gate in LCOTa's
  effective_level override, so the stats response at the
  instance's own level already carries it and no min-level
  computation exists client-side) - are always scanned
  (`%ALWAYS_SCAN_URLS`): a verdict learned from one instance never
  skips another.
  - **Three-stage model** (per body, per type - the server tick
    order per `specs/cargomaster_math_fix.md`): **native** is local
    production `G_t` (step 1); **chains** is `E_t = G_t` minus
    outgoing plus incoming chain effects on effective rates
    (step 3); **net** is `E_t - C_t`, local consumption drawn
    proportionally to each type's positive post-chain entry
    (step 4). Water/energy/waste have no separate consumption
    draw (their consumption nets per building), so their
    chains/net columns are the summary `*_hour` and native adds
    the chain flow back.
  - Food types per producer come from a **lookup table** (building
    name -> food types, as in `show_foods.pl`); a producer's
    `food_hour` splits evenly across its types (the LCOT plans make
    six foods each). A food type's gross rate is the sum of the
    per-building contributions to it. A food producer missing from
    the table contributes nothing to the shares - its output is
    absorbed into the derived consumption, keeping the category
    totals exact.
  - Ore producers contribute their per-building `ore_hour` to the
    body's gross total; the split across ore types is **proportional
    to the body's ore densities**
    (`per-type = ore_hour x density[type] / sum(densities)`, the
    server's own Planet.pm formula). Active excavator streams
    (`view_excavators`) add on top, per their own bodies' ore maps.
  - **`*_hour` are net figures**: the body summary's `*_hour` is
    production plus chain effects minus consumption (the server
    folds chains into the per-type production table at both ends).
    Local consumption is **derived**, not measured:
    `C = G - F - S` per food/ore category (G the gross total
    including excavators, F the net effective chain flow, S the
    summary) - whatever production the per-type model cannot see
    is absorbed into C. The **reconciliation property** follows:
    the category's net column sums to exactly the summary's
    `food_hour`/`ore_hour` (whenever some post-chain entry is
    positive), the report's structural test anchor.
  - Water/energy/waste: native = `*_hour` + outgoing - incoming
    chain effects; chains = net = `*_hour`.
- **Balancing feeds an in-memory desired set**: each run computes the
  generation model above per body, then per resource type equalizes
  the balancing-eligible bodies' **net** columns (post-chain,
  post-consumption) toward one common level: the level at which the
  total net above it among shippable bodies equals the total net
  below it among receivable ones, floored at zero.  Every shippable
  body above the level ships its excess (its **quota**), every
  receivable body below it receives its shortfall - straight-line
  chains only, one per (source, target, type) pair, chosen greedily
  (most-negative target first, the largest allowance carrying the
  load).  When the quotas cannot cover the total shortfall, every
  shortfall is scaled by the same fraction (**proportional fill** -
  all deficits converge on the common level together).  Bodies above
  90% of a category's storage never receive but may still ship; a
  Trade Ministry is required to ship, never to receive.
- **Slot fitting (daisy re-routing)**: after the type loop, a source
  whose desired chains exceed its `max_supply_chains` (Trade Ministry
  effective level x 3) re-routes the excess before anything else
  gives way.  One step moves one target's direct pair S->T to a
  forwarding pair M->T, where M is a target of the same type already
  receiving from S, holds a Trade Ministry, and has a free slot; the
  S->M leg grows by the moved rate, so S spends one less chain and M
  spends one forwarding.  Straight lines always beat two legs in total
  duty capacity (the server pools capacity as `2 x distance x rate`
  per chain, so a daisy's premium is the triangle-inequality slack),
  and steps apply globally cheapest-first - every over-slot source's
  candidates compete on `rate x (d(S,M) + d(M,T) - d(S,T))`,
  euclidean on the cached body coordinates.  One intermediate hop
  only; intermediates are receiving targets only.  Forwarding never
  worsens the intermediate (its per-type entry only grows - the
  inflow pays for the extra outflow), so the sole guard is the entry
  staying non-negative; a legacy chain on the forwarding pair fatter
  than the moved rate is a shrink for the target and needs the target
  floor.  A re-routed pair carrying an existing chain becomes a
  **rate-0 desired entry - a delete action** (targets are immutable,
  so redirect = delete + the forwarding pair).  A source still over
  its limit after re-routing keeps its largest-rate pairs and drops
  the rest with a visible warning; the shortfall waits for a run
  with room.
- **Rates are multiples of 100/h**: every planned pair rate is the
  pair's current rate plus its allocated increment, rounded **down**
  to a multiple of 100 - a rate that rounds below 100 (or lands on
  the current rate) produces **no chain at all** - sub-100/h
  imbalances are noise, not work. The quanta also obsolete the
  classic minimum-change guard: **no percent-change filter exists**,
  because every nonzero candidate distance is already at least
  100/h (never trivial), and a desired rate recomputed at the same
  multiple is exactly zero distance (never a candidate).
- **Never drive a planet's net negative**: by construction the plan
  only moves a body's net toward the common level and the level is
  floored at zero, so a source's post-plan net lands at or above the
  level and a target's only rises.  Belt-and-braces caps on every
  planned pair, all reckoned on raw (full-rate, percent-ignored)
  flows so the guard holds even once duty ships fully staff every
  chain:
  1. a source's total planned outflow adjustment per type never
     exceeds the type's raw entry (`rate <= raw_net_t + current`,
     summed over every planned pair of the type on that source);
  2. for food/ore, the **category headroom budget** - the positive
     raw pool minus derived consumption, shared across every type
     of the category on that source - bounds the total pool
     decrease (`sum of positive per-type adjustments <= P - C`),
     so several food types shipping together cannot jointly overdraw
     the pool the way independent per-type brackets could.  A body
     whose pool already fails to cover its own consumption ships
     nothing in that category (deficit source).
  Rates are multiples of 100/h; a quantization landing below a
  legacy chain's odd rate is a shrink, planned only when the target
  stays non-negative without the difference (**target floor**,
  `removal_is_safe` on the scan model) - otherwise the pair is left
  alone.  The same test guards the pass's other mutations: every
  victim replacement (delete or resource switch) is judged by
  `removal_is_safe` before it happens, never leaving any planet's
  net negative - the guarantee spans rates, creates, and victims.
- **Mutation pass** (only when `--update N` is passed; a plain run is
  report-only): fetch each source's cached `view_supply_chains`
  (which carries `max_supply_chains` = Trade Ministry effective level
  x 3), then:
  1. Candidate list: for each desired chain, `current` is the matching
     existing chain's `resource_hour` (0 if none); the **distance** is
     `abs(desired - current)`. Already-conformed chains (zero
     distance) drop out. A **rate-0 desired entry** (a re-routed pair
     whose direct chain must go) is a delete candidate with distance
     `current`; it applies only when the chain still exists at
     action time.
   2. **Keep List**: per source, apply at most the
      `max_supply_chains` largest-rate chains from that source's
      candidates (slot fitting keeps the desired set itself under
      the limits, so this rarely binds) - deletes are exempt (they
      free a slot, so they never crowd out a conform).  Chains the
      plan mentions but does not apply this run stay protected from
      victimhood: the victim exclusion in step 4 tests membership
      in the whole desired set, not just this run's keep list.
  3. **Action List**: sort by distance descending and keep at most the
     `--update N` chains whose desired rate is furthest from the
     current rate - at most N mutations (worst case, all delete+create
     pairs = 2N RPCs; same-target changes are a single update RPC).
  4. Apply each action: an existing chain for the source/target/
     resource is `update_supply_chain`-ed in place (targets are
     immutable on the server - `update_supply_chain` accepts only
     `resource_type` and `resource_hour`, no `target_id`, verified in
     the clone's `RPC/Building/Trade.pm`); a new chain is created if
     the source holds fewer than `max_supply_chains` existing chains;
     otherwise a replacement is chosen from that source's existing
     chains whose (target, resource) is NOT in the desired set -
     prioritizing chains carrying the same resource, then the highest
     `resource_hour` - **among the safe ones only**: a victim is
     taken only when its target keeps a non-negative net without the
     chain's flow (`removal_is_safe` on raw scan rates: the summary
     for water/energy/waste, plus the category's positive pool
     covering its derived consumption for food/ore), with every
     removal already applied this pass - delete or resource-switch -
     drained from the reference first, so two same-pass victims can
     never jointly strand one target.  Stalled chains are always
     safe (the server already excludes them from the target's
     flows); unscanned targets are protected by default (no data
     means no verifiable safety).  A safe victim whose target
     matches the action's is updated in place (a resource switch,
     since an exact match would have taken the update path above),
     else deleted and recreated with the new target/resource/rate.
     No safe victim: the action warns and drops.  Views are
     tracked locally across the pass so slot counts stay accurate
     without re-fetch RPCs.
- **Duty ships are never managed by the script.** No
  `add_fleet_to_supply_duty`/`remove_supply_fleet` calls, no
  percent-transferred loops, no balance-rate trimming for capacity:
  staffing chains is the operator's responsibility.
  `percent_transferred` below 100 simply means a chain moves slower
  than its rate until more/bigger duty ships are parked on the source.
- Chains the desired set no longer mentions are left alone (rates and
  all) unless picked as a replacement candidate; there is no separate
  shedding, normalization, or registry-adoption pass - a legacy chain
  at an odd rate persists until it loses a replacement contest. The
  persistent `trade_chain_registry` (Client misc cache) records the
  purpose (`balance`) for every chain the Client wrappers create,
  purely for observability.
- Excluded bodies (abandonments) are invisible: never sources or
  targets of balance chains.

## Report

The default mode - every run prints it, with or without `--update`:

- One block per body, grouped by resource category (water, energy,
  waste, ore, food). The category line carries the **aggregate
  rates**; the type lines under ore and food carry the **individual
  generation rates**.
- Every line shows three figures on the same line, mirroring the
  server tick order (`specs/cargomaster_math_fix.md`): **native**
  (step 1, local production: building sums for food/ore;
  `*_hour` plus outgoing minus incoming for water/energy/waste),
  **chains** (step 3, native adjusted by chain effects on effective
  rates, percent capped at 100, stalled chains excluded), and
  **net** (step 4, chains minus local consumption drawn
  proportionally to each type's positive post-chain entry). For
  food/ore the net column sums to exactly the body summary's
  `food_hour`/`ore_hour`; for water/energy/waste chains = net =
  the summary `*_hour`.
- Water, energy, and waste are single-type categories and appear only
  as the category line; ore and food list every produced type, plus
  types a chain touches (native 0, chains > 0); types with no
  production and no chain flow are omitted.
- Type names are padded **after the colon** to the widest type label
  printed in the body's block (ores and foods share one width), so
  every column lines up vertically.

    Overlook:
      water:  native    1200/h, chains     900/h, net     900/h
      energy: native     800/h, chains     800/h, net     800/h
      waste:  native      60/h, chains      60/h, net      60/h
      ore:    native    5000/h, chains   4600/h, net   4600/h
        gold:    native    1250/h, chains   1050/h, net   1050/h
        bauxite: native    1750/h, chains   1750/h, net   1750/h
      food:   native    3000/h, chains   3000/h, net   2600/h
        algae:   native     900/h, chains    900/h, net    700/h

### Chains report (only with `--show-chains`)

Appended after the standard report, one block per body in name order:

    Overlook: fulfillment 100% (5 of 15 slots)
      algae   -> Friendly at 300/h
      wheat   -> Friendly at 120/h
      bauxite -> Friendly at   50/h
      gold    -> Friendly at 100/h, stalled
      water   -> Secret   at 200/h

- **Fulfillment** is the body's `percent_transferred` - a duty-ship
  capacity ratio the server shares across every chain of a body -
  capped at 100 for display; the raw figure shows as
  `(capacity N%)` when above 100. Slot usage is `(N of M)` from
  `max_supply_chains` (Trade Ministry level x 3, default 15).
- Rows are the body's outgoing chains, grouped by **target name**,
  then by **resource category** (food, ore, water, energy, waste -
  the category from `type_category`, populated by the scan), then
  by type name, with chain id as the hidden tie-breaker. Target
  names come from the chain payload, so unscanned targets display
  fine. No extra RPC: the section formats the scan's
  `view_supply_chains` data.
- Resource, target, and rate pad to the body block's widest values
  (rate right-aligned) so the columns line up; stalled chains are
  marked.
- A body with a Trade Ministry but no chains prints `no chains`;
  without one, `no chains (no Trade Ministry)`. `--quiet`
  suppresses the section. Purely informational: works with or
  without `--update`, reflecting the scan-time view.

## CLI

Usage: `./run_perl.sh cargomaster.pl [--body Name] [--exclude-body Name]
[--update N] [--show-chains]`

- `--body` / `-b`: repeatable; restrict to named colonies (default
  all colonies).
- `--exclude-body` / `-x`: repeatable; a body invisible to balancing -
  never a chain source or target (still reported). Resolution warns
  and ignores names that no longer exist.
- `--update N`: perform the mutation pass - up to N supply chains,
  the desired-rate-furthest-from-current first, are conformed
  (update-in-place, create, or replace). Omitted: **report-only**,
  zero chain mutations.
- `--show-chains`: append the chains report - every active outgoing
  chain per body (target, resource, rate, stalled) grouped by target
  then resource category, with each body's fulfillment percentage.
  Works with or without `--update`.
- `--debug` (repeatable), `--quiet`, `--config file`, `--help` as
  usual.

The script is built as a class: `Cargomaster->new(client => ...,
out => ..., args => { update, bodies, exclude, show_chains })` receives
a Client instance, an output wrapper (with `emit`/`emit_debug`), and
the parsed CLI arguments; every run method lives on the instance, so
tests inject fakes and no state leaks between them. Only the constant
lookup tables (the building -> food table) are package globals.

## Server-side facts this design depends on

(Verified in `../lacuna_server`; behavior is identical on the live
server.)

- **Supply chains** (verified in `Trade.pm`, `SupplyChain.pm`,
  `Planet.pm`): a chain is one row - source body + Trade Ministry,
  target body, a single `resource_type` (any food/ore type or water/
  waste/energy), and `resource_hour`. Nothing flies: the chain shifts
  hourly production by `resource_hour x percent x efficiency` on both
  ends at every planet tick (pro-rated by elapsed hours; ticks also
  advance lazily on RPC access). Targets must be own colonies (or
  alliance stations); not self; targets are immutable (redirect =
  delete + recreate). Chain slots: `Trade Ministry effective_level x 3`
  per source. `percent_transferred` is one shared figure for all
  chains from a body: `sum(hold x speed of duty ships) / sum(2 x
  distance x resource_hour)` x 100 - duty ships are pooled (task
  `Supply Chain`, docked in place, never fly), so ship capacity serves
  every chain on that body at once. It is a capacity **ratio, not a
  bound percentage**: an overstaffed source shows figures above 100
  (e.g. 3978), and the effective shift never exceeds the chain's own
  `resource_hour` - treat it as capped at 100. The body summary's
  `*_hour` fields are therefore **net of chain flows**. A dry source
  stalls the chain
  (flag `stalled`, auto-resume). Mutations:
  `create_supply_chain(trade_id, target_id, resource_type, resource_hour)`,
  `update_supply_chain(trade_id, chain_id, resource_type?, resource_hour?)`,
  `delete_supply_chain(trade_id, chain_id)`, all returning the fresh
  `view_supply_chains` payload; `add_fleet_to_supply_duty` takes named
  args only (`{building_id, fleet_id, quantity?}` - Client's session
  prepend completes the key/value list) and requires a docked
  `SHIP_TRADE_TYPES` ship (cargo_ship, smuggler_ship, freighter, dory,
  barge, galleon, hulk, hulk_fast, hulk_huge) with hold space and
  `berth_level <= body max_berth`; `remove_supply_fleet` returns ships
  home when the last chain goes.
- Per-type ore production is exactly
  `density[type] x ore_hour / sum(densities)` (Planet.pm recalc), with
  the per-body 20-type `ore` density map riding the cached body status;
  food buildings produce `X_production x prod_rate^(level-1) x
  efficiency x farming_bonus` per their clone class constants - the
  same figures a building's `get_stats_for_level` returns, which is
  what the per-building sums use.
- RPC limits: ~2500/day, 1010 on exceed. `Client::call` short-circuits
  on the cached `rpc_limit` flag. The type-verdict layer keeps the
  stat scan cheap: the first pass costs one `get_stats_for_level` per
  distinct type (plus one per producer instance+level), and the
  whole-body `building_stats` invalidation after an Ore Refinery /
  Oversight Ministry upgrade only re-fetches producer rates.

## Client support (already in `Client.pm` - kept)

- `Client::building_stats_for_level(url, building_id, level)` caches
  `get_stats_for_level` (`building_stats` cache, keyed by building +
  level) - the per-building rate source for the generation model.
- `Client::building_type_verdict(url)` /
  `Client::record_building_type_verdict(url, stats_building)` cache
  the per-type producer verdict (`producer_types` cache, keyed by
  the sanitized building `url`, shared across bodies); non-producer
  verdicts carry a 30-day TTL so an odd probe self-heals.
- `Client::supply_chains(body_id)` caches `trade/view_supply_chains`
  (~1 h, invalidated by every chain mutator).
- `Client::create/update/delete_supply_chain` wrap the mutation RPCs,
  invalidate the view cache, and register each created chain in the
  persistent `trade_chain_registry` (chain_id -> purpose, endpoints)
  for observability.
- `Client::add_ship_to_supply_duty` / `remove_supply_fleet` wrap the
  duty RPCs (kept available even though the management design never
  calls them; `dans_dory.pl` uses the add wrapper).
- Chain deliveries shift the target's stores hourly, so
  `Client::trade_stored_resources`' 30-minute snapshot TTL naturally
  covers them; a half-TTL of chain rate is noise at balancing scales.

## Edge cases

- A chain stalls (`stalled`, source dry): the server auto-resumes when
  the source recovers; the next run's desired set naturally re-points
  capacity elsewhere if the stall persists.
- Duty ships run short on a source: `percent_transferred` sits below 100
  and the chain moves slower than its rate until the operator parks
  more or bigger supply ships there.
- Chain slots exhausted on a source: slot fitting first re-routes the
  excess through intermediaries (above); only when no feasible
  re-route exists does the source keep its largest-rate pairs and
  drop the rest with a visible warning, and only then does the
  replacement algorithm pick the best safe victim - same resource
  first, then the highest transfer rate - among existing chains not
  in the desired set; if no victim is safe (every candidate would
  strand its target), the action warns and drops this run.
- Balance flow targeting: per resource type every shippable body
  above the common level sources chains and every receivable body
  below it receives one, sized toward the level; targets above 90% of
  a category's storage are never balance targets (they may still
  source); a spread below the 100/h rounding floor adds nothing (the
  imbalance waits until it grows); capped supply distributes
  proportionally across the shortfalls.
- Chains the plan no longer mentions are left alone (rates and all)
  unless picked as replacement candidates; the equalization
  compensates around them because the nets it levels already include
  their flows.  A body whose deficit comes from its own legacy
  out-chains is still a target - its accumulation is genuinely slow -
  so the plan may feed a body that is simultaneously draining itself;
  delete or exclude such chains to stop the subsidy.
- An excluded body disappears entirely (abandonment completes): the
  name resolves to nothing, warns, and is ignored; no balance chain
  references it, and a lingering existing chain to it can only be
  displaced by the replacement algorithm.
- Daisy re-routing limits: one intermediate hop only, and the
  intermediate must already receive that resource from the
  over-slot source (a pure waypoint gets nothing from the fat leg
  passing through).  Distances are plain euclidean on the cached
  body coordinates - the server also scales by a constant 100 and
  folds the map's wrap-around into its own capacity formula, both
  constant for colonies far from the map seams; candidates with
  unknown coordinates are skipped.  The transition run may still
  need the replacement algorithm: the desired set is fitted to
  slot limits, but unplanned existing chains occupy real slots
  until they are conformed, deleted, or victimized.

## Files

- `cargomaster.pl` in the repo root - the class-based implementation
  (`Cargomaster->new(client => ..., out => ..., args => ...)`; all
  state on the instance, only the constant lookup tables are package
  globals).
- `t/test_cargomaster.t.pl`: unit tests with fakes injected through
  the constructor (report format, generation model, desired-set
  quantization and guards, mutation pass, victim replacement,
  instance isolation).
- `Client.pm`: the wrappers above (view cache, create/update/delete,
  registry, duty add/remove) - shared support.
- `t/test_client_trade_cache.t.pl`: covers the wrappers (cache
  behavior, positional wire formats, registry bookkeeping).
