# cargomaster (empire supply chain management)

## Purpose

Own all **supply chain management** for the empire. This design was
originally implemented inside `missionary.pl`; it has been removed from
that script (which now reports resource shortfalls instead of hauling
them) and is preserved here for reimplementation as a dedicated tool -
`cargomaster.pl`, no file yet. The RPC-level support it needs already
exists in `Client.pm` and is kept there.

- **Mission haul chains**: cover mission resource shortfalls with
  fire-and-forget chains instead of one-shot hauls - per (source body ->
  anchor, resource type) a chain ships `resource_hour` continuously at
  no per-trip RPC.
- **Empire balancing**: keep resource accumulation even across colonies
  so future missions can be fulfilled from stocks on hand.
- **End-of-run reconciliation**: one bounded pass (at most 10 chain
  mutations per run) that makes the existing chains match the desired
  set, update-in-place whenever possible.

## Key decisions

- Mission chains are sized to close the shortfall before the posting
  expires: `rate = ceil(shortfall / max(1, hours until the posting's
  optimistic expiry first_seen + 72h))`, at least 1/hour. **No chain is
  mutated during fulfillment work.** Every mission shortfall is
  recorded into an in-memory **desired set** (`%desired_chains`, keyed
  `source|target|resource`, rates summed per key, purpose `mission`),
  and all chain RPC happens once, in the end-of-run reconciliation.
  Chains cannot carry glyphs or plans - those travel by `trade_push`.
- **Empire balancing runs every run and feeds the same desired set**:
  each run computes per-body net generation per type (foods precisely
  from buildings - clone food-building production constants x cached
  levels, scaled to match the cached `food_hour` category total to
  absorb affinity/efficiency; ores exactly from the cached body status
  (`per-type = density[type] x ore_hour / sum(densities)`, the server's
  own formula) plus active excavator streams (`view_excavators`);
  water/energy/waste directly from `*_hour` - all adjusted by existing
  chain flows, in/out rates x percent), then adds a desired chain
  (purpose `balance`) from the largest-surplus body to the
  largest-deficit body at `rate = max(1, int(delta / 2))` per resource
  type, skipping targets above 90% of that category's storage and keys a
  mission desired chain already occupies.
- **Reconciliation** (every run, after fulfillment): fetch each source's
  cached `view_supply_chains` (which carries `max_supply_chains` =
  Trade Ministry effective level x 3), then:
  1. Candidate list: for each desired chain, the **absolute target
     value** is its summed rate; the **percent change** is
     `abs(rate - current) / current x 100` against the matching
     existing chain's `resource_hour` (`100` when no existing chain -
     new chains always qualify).
  2. **Desired List**: per source, keep only the N largest
     absolute-value (rate) chains, N = `max_supply_chains` from that
     source's view.
  3. Discard any chain with less than 10% change.
  4. **Action List**: sort the remainder by percent change, keep the top
     10. At most 10 chain mutations happen per run (worst case, all 10
     are delete+create pairs = 20 RPCs; same-target changes are a single
     update RPC).
  5. Apply each action: an existing chain for the source/target/resource
     is `update_supply_chain`-ed in place (targets are immutable on the
     server - `update_supply_chain` accepts only `resource_type` and
     `resource_hour`, no `target_id`, verified in the clone's
     `RPC/Building/Trade.pm`); a new chain is created if the source
     holds fewer than `max_supply_chains` existing chains; otherwise a
     replacement is chosen from that source's existing chains whose
     (target, resource) is NOT in the Desired List - prioritizing chains
     carrying the same resource, then the highest `resource_hour` - and
     updated in place when its target already matches the new chain's
     target, else deleted and recreated with the new target/resource/
     rate. Views are tracked locally across the pass so slot counts
     stay accurate without re-fetch RPCs.
- **Duty ships are never managed by the script.** No
  `add_fleet_to_supply_duty`/`remove_supply_fleet` calls, no
  percent-transferred loops, no balance-rate trimming for capacity:
  staffing chains is the operator's responsibility.
  `percent_transferred` below 100 simply means a chain moves slower than
  its rate until more/bigger duty ships are parked on the source.
- Chains the desired set no longer mentions are left alone (rates and
  all) unless picked as a replacement candidate; there is no separate
  restore-to-balance-rate, shedding, or registry-adoption pass. The
  persistent `trade_chain_registry` (Client misc cache) records a
  purpose (`mission` or `balance`, mission ids) for every chain the
  Client wrappers create, purely for observability.
- Excluded bodies (abandonments) are invisible: never sources or
  targets of desired-set entries, never balance endpoints.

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
  per source. `percent_transferred` is one shared figure for all chains
  from a body: `sum(hold x speed of duty ships) / sum(2 x distance x
  resource_hour)` x 100 - duty ships are pooled (task `Supply Chain`,
  docked in place, never fly), so ship capacity serves every chain on
  that body at once. A dry source stalls the chain (flag `stalled`,
  auto-resume). Mutations:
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
  efficiency x farming_bonus` per their clone class constants.
- RPC limits: ~2500/day, 1010 on exceed. `Client::call` short-circuits
  on the cached `rpc_limit` flag.

## Client support (already in `Client.pm` - kept)

- `Client::supply_chains(body_id)` caches `trade/view_supply_chains`
  (~1 h, invalidated by every chain mutator).
- `Client::create/update/delete_supply_chain` wrap the mutation RPCs,
  invalidate the view cache, and register each created chain in the
  persistent `trade_chain_registry` (chain_id -> purpose, mission ids,
  endpoints) for observability.
- `Client::add_ship_to_supply_duty` / `remove_supply_fleet` wrap the
  duty RPCs (kept available even though the management design never
  calls them; `dans_dory.pl` uses the add wrapper).
- Chain deliveries shift the target's stores hourly, so
  `Client::trade_stored_resources`' 30-minute snapshot TTL naturally
  covers them; a half-TTL of chain rate is noise at mission scales, and
  a premature completion attempt bounces off the server's 1013
  feedback loop.

## Edge cases

- A chain stalls (`stalled`, source dry): the server auto-resumes when
  the source recovers; the next run's desired set naturally re-points
  capacity elsewhere if the stall persists.
- Duty ships run short on a source: `percent_transferred` sits below 100
  and the chain moves slower than its rate until the operator parks
  more or bigger supply ships there.
- Chain slots exhausted on a source: the replacement algorithm picks the
  best victim - same resource first, then the highest transfer rate -
  among existing chains not in the Desired List; if every slot is
  desired, the extra action is silently dropped this run.
- Balance flow targeting: only one balance desired chain per resource
  type (largest-surplus -> largest-deficit) per run; a mission desired
  chain on the same source|target|resource absorbs the key and the
  balance half is skipped. Targets above 90% of a category's storage
  are never balance targets.
- An excluded body disappears entirely (abandonment completes): the
  name resolves to nothing, warns, and is ignored; desired-set entries
  never reference it, and a lingering existing chain to it can only be
  displaced by the replacement algorithm.

## Files

- `Client.pm`: the wrappers above (view cache, create/update/delete,
  registry, duty add/remove) - shared support; no script currently
  manages chains end-to-end.
- `t/test_client_trade_cache.t.pl`: covers the wrappers (cache
  behavior, positional wire formats, registry bookkeeping).
