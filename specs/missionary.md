# missionary.pl

## Purpose

Farm Lost City of Tyleon (LCOT) plans from the Mission Command missions system,
and liquidate the surplus:

- Vend the mission lists of every Mission Command building every run.
- Record every mission instance ever seen under `missions/` as JSON.
- Classify each vended mission by the items in its **rewards** (live vended
  data only; the local `../lacuna_server` mission files are background, never
  authoritative - the live server may have additional missions).
- Complete LCOT missions and missions whose rewards are usable for LCOT
  missions: send ships to the exact named star/body targets, push glyph/plan
  cargo, redistribute docked ships, report blockers.
- Never haul resources between colonies: resource shortfalls are measured
  against the anchor's stored snapshot and reported in one aggregated line;
  the sole make-up is SST 1:1 transmutation, **disabled by default** and
  enabled only by an explicit `--transmute N` (see "Key decisions").
- Skip only missions that are completely useless.
- Accumulate at least 9 copies of each LCOT plan letter (A-I); offer copies
  beyond 6 for sale on the Subspace Transporter (SST) market at 20 essentia
  each.
- Supply chain management (empire resource balancing and its
  reconciliation pass) is **no longer part of missionary.pl**: it is
  specified separately in `specs/cargomaster.md` and builds on the
  supply-chain support kept in `Client.pm`.

## Key decisions

- Classification is by parsed **reward items**, never by mission title. An
  LCOT mission is any vended instance whose rewards include a plan whose
  class name starts with `Lost City of Tyleon` (the letter comes from the
  plan class, e.g. `Lost City of Tyleon (A)` / plan_type `LCOTa`).
- The "needed set" for the broad usefulness test is seeded from the known
  LCOT mission definitions in `../lacuna_server/mission/missions`
  (`*.mission` and `*.partN` files whose `mission_reward` grants a
  `Building::LCOTx` plan - their `mission_objective` sections, with plan
  classnames matched against reward display names through a normalized
  class key), and extended live by the parsed **objective** items of all
  LCOT instances currently vended plus LCOT instances recorded on disk
  within the last 30 days. The files are a baseline, not an authority:
  live vended LCOT missions add to the set (the server may have
  additional missions), and classification of a vended mission is always
  by its own parsed rewards. Missions rewarding an item appearing in that
  set (resources and happiness included) are useful.
- Missions rewarding **glyph-building plans and/or plans of buildings
  upgraded with Halls** get their own priority tier, one step below LCOT:
  the qualifying classes are derived from the server clone - the glyph
  recipe keys in `server/lib/Lacuna/DB/Result/Plan.pm` (Halls of Vrbansk
  recipe variants normalize to `HallsOfVrbansk`) and every building class
  consuming `Lacuna::Role::Building::UpgradeWithHalls`. Any reward plan in
  those sets makes the mission useful (even without a needed-set match)
  with fulfillment priority 2. Plan classes are matched through the
  normalized class key, so vended display names (e.g. `Beach [2]`) match
  clone classnames (`Permanent::Beach2`).
- A mission that **trades one resource for another** (rewards are pure
  resources) is useless - and skippable - when a consumed resource is
  (a) used by at least one prioritized mission (any LCOT or
  glyph/halls-rewarding mission, known from the clone files or vended) and
  (b) generated empire-wide slower than the rewarded resource's category.
  Generation rates are the summed `*_hour` fields of every colony's
  `body_status`, compared per category (water/energy/waste/ore/food, with
  the ore and food type lists parsed from the clone's `Lacuna/Constants.pm`);
  same-category trades are never flagged.
- A mission that **trades resources for ships** (rewards contain ships and
  no plans/glyphs/essentia/happiness; resource rewards allowed and
  credited) is useless - and skippable - when both hold: (a) the
  objectives' resource **accumulation time** (per-category production
  rates) exceeds the accumulation time of building the same ships at my
  best shipyards (live `shipyard/get_buildable` costs, cheapest
  buildable yard) **plus** the reward resources' accumulation time; and
  (b) no rewarded ship carries a stat that prioritized missions need and
  no listing yard produces (per-stat maximum over the level-adjusted
  `attributes` of every yard that **lists** the type). Buildability is
  judged by the listing, not by `can`: a `can => 0` entry only means no
  dock or store is free at that instant (its attributes and cost describe
  what the yard CAN build, and a queued build starts once a dock frees),
  so a mission-paid ship is compared against the shipyard even while the
  Space Ports are full of in-flight missions - otherwise the trade check
  would go inert exactly when missionary keeps the docks busy. Types no
  yard lists (mission/exchange-only ships) keep their value and the rule
  stays inert. Zero-rate categories are infinite on the pay side and
  skipped on the get side.
- Missions are never presumed gone. An instance's status changes only on
  direct evidence: our own `complete_mission`/`skip_mission` outcome, or a
  fresh `get_missions` list for that Mission Command building in which a
  previously vended instance no longer appears. Completing one instance never
  marks sibling instances - they stay `active` until each building's own
  fresh list proves otherwise. A `complete_mission` 1002 is also evidence
  (another empire completed it, or the posting expired).
- `complete_mission` is only attempted for instances present in the issuing
  building's current fresh list.
- Skipping is heavyweight (the mission file is suppressed empire-wide for 30
  days), so only missions that are completely useless are skipped: rewards
  match nothing in the needed set AND provide nothing of standalone value,
  or consume more than they provide. A mission with net positive value that
  could plausibly be completed within a day or two is never skipped, even if
  not fulfillable today.
- Fleet-movement objectives name their exact targets in the objective string
  (`Send Probe to Star Name (123,-456).`). Ships are sent by coordinates:
  `send_ship(ship_id, { x, y })` - the server resolves x,y to a body or star.
  No `stars.db` access.
- The fleet-movement arrival requirement is per-empire, keyed on exact ship
  type plus exact target, valid 30 days, and never consumed - probe_hunter
  traffic often satisfies star objectives already. The client cannot query
  the counter; it sends, records the ETA, and lets `complete_mission` rule.
- Cross-colony **resource** hauling (ores, foods, water, energy, waste) is
  gone entirely - no chains, no one-shot trade pushes. A mission anchor
  short a resource reports the shortfall and waits for the anchor's own
  production (or the operator, via the design in
  `specs/cargomaster.md`). The sole in-script make-up is **1:1
  transmutation** on the SST anchor's transporter
  (`transporter/trade_one_for_one`, 3 essentia per use): opt-in via
  `--transmute N` (default 0 = **disabled**; the scheduled
  `build_queue_job.cmd` invocations never pass it), capped at N uses per
  run and gated by the essentia floor. It is also gated on being the
  **last remaining gap**: the non-resource kinds (fleet movements, ships,
  glyphs, plans, happiness, essentia) are evaluated first, and no swap is
  attempted when any of them has a hard shortfall (a fleet-movement ship
  missing everywhere, happiness or essentia short, ships still short after
  transfers, glyphs or plans with no source body) - never spend essentia
  on a mission that cannot complete anyway. In-flight logistics (sent
  ships, pushes, transfers awaiting ETAs) do not gate it, and resource
  shortfalls do not gate each other (a second short resource may close
  via accumulation or a later run's cap). Glyph and plan cargo still
  travels by `trade_push`; `transporter/push_items` remains unusable
  (2 essentia, transporter at both ends).
- **One log line per mission.** Routine visibility is exactly one line per
  vended mission - `<planet>: <title> (id <id>): <actions> -> <result>`
  (e.g. `Friendly: Honest Dan Used Ship Deals E (id 57578): sent 1 dory,
  transmuted 3640 resources -> blocked waiting on resources (1 dory, 11806
  energy)`) - plus a single end-of-run summary. Actions aggregate per verb
  (`sent 4 probes`, `pushed 2 dory`, `carried 1 scanner`,
  `hauled 2 anthracite glyph`, `transmuted 3640 resource`, `renamed 3
  ship`). Results: `skipped`, `completed`, `waiting on arrivals`,
  `blocked waiting on resources (<short list>)`, `blocked missing ships`,
  `gone`, `kept` (valuable-reward junk deliberately not skipped), `excluded
  anchor`, `deferred (rpc budget)`. Everything else - vended/retired
  notices, arrival detail, per-step sends/pushes/renames, SST chatter -
  prints only under `--debug`. A run-level guard (`%line_emitted`) keeps
  the line count at one even when several code paths touch the same
  mission.
- **Per-planet mission churn.** After each `get_missions` fetch: record
  every visible instance, then skip the skippable junk (1 RPC each), then
  decide whether to relist. Relisting stops when nothing in the visible
  window was skippable (all Mission Command slots - up to its effective
  level - are blocked with missions worth keeping) or when any visible
  mission has `max_university_level` over the current band (the band is
  the next multiple of 10 at or above the empire's tech level: 9 -> 10).
  The server lists ascending by `max_university_level`, so an over-band
  mission proves no unskipped in-band (LCOT) mission remains hidden
  behind the window; it prevents the *next* relist only - everything
  already visible is still processed and skipped. Each mission id is
  skipped at most once per run (the server flags skips per-empire for 30
  days), which also bounds a frozen test client. After the fulfill pass,
  planets where a mission completed get one more churn round while
  budget remains (completions free slots too).
- **RPC budget.** `--rpc-cap` (default 100, login included) is a hard
  per-run cap enforced inside `Client::_transact`: the call that would
  exceed it throws a dedicated `LacunaRPCBudgetException` - deliberately
  not a `LacunaRPCException` subclass, so the per-call eval handlers
  cannot swallow it and it bubbles to run-level boundaries. Churning
  stops when fewer than 25 RPCs remain (the fulfillment reserve);
  dispatching stops below 5; missions never reached log `deferred (rpc
  budget)` and wait for the next run. Cached reads cost nothing. A
  budget escape anywhere else is caught by a top-level eval around
  `online_run` so the run exits with a message instead of dying.
- **Run summary.** `summary: <total> missions this run: X skipped, Y
  completed, Z waiting (<breakdown>)[, K kept...]; rpc <used>/<cap>;
  outstanding LCOT letters: <letters>` - counts tallied per run from the
  mission-line results, with `waiting` broken down by exact result. The
  old records-by-status census moved to `--debug`.
- **Excluded bodies** (`--exclude-body Name`, repeatable; currently
  Noseeum, being abandoned) are logistics-invisible: no trade pushes, no
  ship transfers to them, no sends from them, and no transmutation for
  their missions. Their Mission Command still
  vends and records - but their missions are record-only (fulfillment and
  completion are skipped with a `anchor excluded (abandoning)` blocker,
  since a completion there would strand the reward on a dying planet).
  Name resolution tolerates an already-vanished planet (warn and ignore).
  Excluded bodies still count toward `empire_resource_rates` while they
  exist.
- Ship handling is move-and-report only: qualifying docked ships are
  transferred between colonies; shortages are reported (with a suggested
  `shipbuild` queue line whenever any shipyard **lists** the type in
  `shipyard/get_buildable` - `can => 0` from full docks still gets the
  build advice, since a queued build starts once a dock frees). The
  script never writes to shipyards.
- Ships consumed by a mission are **server-chosen** (alphabetically by ship
  name), so a ship with higher stats than needed can be eaten while a lesser
  qualifying ship survives. Protective renaming (step 7a) reconciles the
  server's alphabetical pick with the desired least-stat-first pick using
  the **fewest renames**: either the overqualified keepers get stable names
  sorting late, or - when fewer renames suffice - the lesser ships to be
  consumed get stable names sorting early so the server picks them. Names
  are derived from **absolute stats** (never relative position or rank), so
  alphabetical order becomes increasing-stat order and a ship never needs
  renaming twice.
- Happiness cannot be hauled; happiness objectives that exceed the anchor
  body's realistic accumulation are reported as long-term blockers and the
  mission is kept.
- SST sales: copies beyond 6 per letter may be listed at 20 essentia. The
  transporter's level caps concurrent listings (Confidence is L1: one at a
  time), so at most one listing is created per run and sold copies are
  relisted on later runs. Listing debits the plan copies from the body at
  offer time; listed-but-unsold copies still count as ours.
- 9/6/20 are defaults, overridable by `--goal`, `--keep`, `--list-at`.

## Server-side facts this design depends on

(Verified in `../lacuna_server`; behavior is identical on the live server.)

- `missioncommand/get_missions(session, building_id)` returns
  `{ missions => [ { id, name, description, objectives, rewards,
   max_university_level, date_posted } ] }`. The list is zone-scoped to the
   building's body, ordered **ascending by max_university_level** (then
   date_posted), capped at the building's effective level (the visible
   "slots"), filtered to `max_university_level >= empire university level`,
   deduped by mission file name, and excludes files the
   empire completed or skipped in the last 30 days. Postings are seeded a few
   per zone per hour and die at 72h or when any empire completes them.
   Because the ordering is ascending, a visible over-band mission means
   every posting behind the window is over-band too - the basis of the
   churn stop rule.
- `objectives` and `rewards` are arrays of pre-rendered strings (see
  "Payload formats" below). Quantities are commified; multi-count lines are
  prefixed by `sprintf("%5s %s", commify(qty), item)`.
- `complete_mission(session, building_id, mission_id)` re-validates
  everything live against the Mission Command's body: university level,
  essentia (empire-wide), happiness (body), stored resources (body), glyphs
  (body), docked ships meeting `>=` stat minimums (body, non-overlapping
  assignment), fleet-movement arrival counters, plans with `level >=` and
  `extra_build_level >=` (lowest-sufficient consumed first). Shortfalls
  throw 1013/1002 with a human-readable message naming the missing item -
  these messages are the authoritative feedback loop. On success it
  consumes the objectives, grants rewards to that body, marks the file done
  for the empire for 30 days, and deletes the posting zone-wide.
- `skip_mission(session, building_id, mission_id)`: free; marks the file
  done for **the empire** for 30 days (so the posting vanishes from every
  colony's list, not just this building's); the posting stays for other
  empires.
- Ship consumption at completion is server-chosen: `complete_mission` accepts
  no ship ids. For each ship objective the server selects from the anchor
  body's ships with `task => 'Docked'` and every stat `>=` the minimums,
  ordered by `name ASC, id ASC`, with the candidate rows capped at the total
  needed across all specs (`Mission::get_ship_list`); a greedy pass then
  assigns the tightest-slack spec first and never uses one ship for two
  specs. The selected ids are deleted. The client's only lever over which
  qualifying ships get eaten is ship names (`spaceport/name_ship`).
- `trade/get_plan_summary` returns `{ plans => [ { name, plan_type, level,
  extra_build_level, quantity } ] }`; `name` is the class display name
  (`Lost City of Tyleon (A)`), `plan_type` is the class tail (`LCOTa`).
- Trader payload items for plans and glyphs:
  `{ type => 'plan', plan_type => 'LCOTa', quantity => 1 }` and
  `{ type => 'glyph', name => $type, quantity => N }`. A `plan_id` is not
  required.
- `transporter/add_to_market(session, building_id, offer, ask)`: 1 essentia
  listing fee; ask must be 0.1..100; concurrent listings capped at the
  transporter's effective_level; the offered payload is debited from the body
  immediately. `transporter/view_my_market(session, building_id, [page])`
  returns `{ trades => [ { id, date_offered, ask, offer } ], trade_count }`.
  Buyers pay ask+1; the seller receives the ask.
- `transporter/trade_one_for_one(session, building_id, have, want, qty)`
  swaps resources 1:1 (3 essentia).
- RPC limits: ~2500/day, 1010 on exceed. `Client::call` short-circuits on the
  cached `rpc_limit` flag; missionary treats a thrown 1010 as a clean exit.

## Payload formats

Objectives (suffix-less lines may carry a padded count prefix):

| Kind | Format |
| --- | --- |
| essentia | `10,000 essentia.` |
| happiness | `50,000,000 happiness.` |
| resource | `5,000 gold` |
| glyph | `1 anthracite glyph` / `2 gold glyphs` |
| ship (objective) | `3 Dory (speed >= 1, stealth >= 0, hold size >= 100, combat >= 0, berth >= 1)` |
| ship (reward) | `1 Snark (speed: 500, stealth: 250, hold size: 0, combat: 100, berth: 1)` |
| fleet movement | `Send Surveyor to Body Name (123,-456).` |
| plan (objective) | `2 Halls of Vrbansk (>= 1) plans` (level may be `1+1`) |
| plan (reward) | `1 Lost City of Tyleon (A) level 1 plan` |

Parsing rules:

- Strip the leading count: `^\s*(\d[\d,]*)\s+`, then de-commify.
- Ship display names map to types via `lc($display) =~ s/\s+/_/g`
  (server `type_human` is the inverse).
- Plan display names map to `plan_type` by exact string match against
  `get_plan_summary`'s `name` field; the LCOT letter is taken from
  `plan_type =~ /^LCOT([a-i])$/i` or the `(A)`..`(I)` suffix of the name.
- Fleet movement targets: `Send <Type> to <Name> \((-?\d+),(-?\d+)\)\.$`
  with its own count prefix (e.g. two identical movements consolidate to
  `    2 Send Probe to Star (x,y).`).

## CLI

Usage: `./run_perl.sh missionary.pl [--body Name] [--config file]
[--noaction|-n] [--debug] [--quiet] [--transmute N] [--essentia-floor N]
[--goal N] [--keep N] [--list-at F] [--stored-ttl N] [--db file]
[--rpc-cap N] [--exclude-body Name]`

- `--body` / `-b`: repeatable. Restrict to named colonies (resolved with
  `Client::match_planet`). Default: all colonies.
- `--noaction` / `-n`: repeatable, counted.
  - Level 1 (single `-n`): simulate mutations; reads still happen (vend,
    record, classify, print the plan), no RPC mutations, records still
    written.
  - Level >= 2 (repeated `-n -n`): **fully offline - no RPC calls at all,
    including reads**. No login (the login itself is an RPC), no vend, no
    status fetches. Print a report from local state only (`missions/**/*.json`
    - statuses, classifications, recorded fleet ETAs and blockers,
    holdings as of the last online run) and exit.
- `--debug` / `-d`: repeatable; print parsed needs, decisions, JSON
  snapshots.
- `--quiet`: suppress routine output; errors still print.
- `--config`: client config file, default `config.json`.
- `--transmute N`: enable up to N `trade_one_for_one` uses per run.
  Default 0: **disabled**. The scheduled `build_queue_job.cmd` invocations
  do not pass it, so scheduled runs never transmute; only an explicit
  `--transmute N` (N >= 1) on a manual run does, and only when the
  resource shortfall is the mission's last remaining gap (see "Key
  decisions").
- `--essentia-floor`: never transmute below this essentia. Default: 20,
  raised automatically to `max_objective_essentia + 10` over LCOT instances
  seen in the last 30 days (e.g. the 100-essentia LCOT mission keeps the
  floor at 110 while it may appear).
- `--goal`: copies per LCOT letter to accumulate. Default 9.
- `--keep`: copies per letter retained before selling surplus. Default 6.
- `--list-at`: SST ask price per surplus plan copy. Default 20.
- `--stored-ttl`: minutes to trust cached stored-resource snapshots
  (`Client::trade_stored_resources`). Default 30.
- `--db`: star database used to skip sends to recently probed or scanned
  targets. Default `stars.db`.
- `--rpc-cap`: hard per-run RPC limit, login included, enforced inside
  `Client::_transact` (the call that would exceed it throws
  `LacunaRPCBudgetException`). Default 100. Churning reserves 25 for
  fulfillment; dispatch stops below 5; missions not reached log
  `deferred (rpc budget)`.
- `--exclude-body` / `-x`: repeatable. A body excluded from all logistics
  (no pushes to/from, no transfers to, no sends from; its missions are
  record-only). Currently used for
  Noseeum, which is being abandoned; the scheduled invocations in
  `build_queue_job.cmd` pass `--exclude-body Noseeum` explicitly.
  Resolution warns and ignores names that no longer exist.

## Flow

### 1. Startup

- Set up `@INC` with the repo root and the local Perl library path.
- If `--noaction` was given twice or more (level >= 2): print the
  disk-only report (statuses, classifications, recorded fleet-movement
  ETAs, open blockers, and holdings as of the last online run, all from
  `missions/**/*.json`) and exit **before constructing the client** - the
  login handshake is itself an RPC, so nothing is called.
- Connect `Client`; fetch `empire_status` (university level, essentia,
  colonies with coordinates).
- Resolve `--body` names; default to all colonies.
- Resolve `--exclude-body` names into an exclusion set; a name that no
  longer exists (abandonment completed) warns and is ignored. Excluded
  bodies stay in the colony list for vending and records but are
  logistics-invisible everywhere else.

### 2. Locate buildings

- For each colony: `body_buildings`, then find the Mission Command (skip and
  report bodies without one). Record per body: Mission Command (id, level),
  Trade Ministry, Subspace Transporter (id, level), Space Ports, Shipyards.
- The body whose transporter exists is the SST anchor (currently
  Confidence). Bodies without a Trade Ministry cannot be trade-push
  sources.

### 3. Churn and record

- Per Mission Command, loop (bounded by a round cap and the RPC reserve):
  - `mission_list(building_id)` (fresh: the 600 s cache expires well
    before the 30-minute cadence; each skip invalidates it).
  - Dedupe instances by id across buildings (the same zone posting can be
    vended by two bodies in one zone); track which buildings vend it.
    A mission already skipped this run is dropped from the work set even
    if a stale list still shows it.
  - Record every visible instance (below) and classify it on the spot;
    worthwhile missions accumulate in the run's vended set.
  - Skip every skippable (useless && `should_skip`) mission - one
    `mission_skip` per id per run, logged as its own one-line result -
    which frees the list slot for the next posting.
  - Relist (loop again) only when something was skipped, **no mission over
    the current band is visible** (an over-band mission prevents the
    *next* relist; everything visible is still processed first), and the
    RPC reserve allows it. In `--noaction` mode the loop runs a single
    round: simulated skips cannot change the server's list.
- After the fulfill pass, planets where a mission completed are churned
  once more while budget remains (a completion also frees a slot).
- Record every instance under `missions/<title>/<id>.json`, where `<title>`
  is the mission name sanitized with `s/[^A-Za-z0-9\-.]/_/g` (keep
  alphanumerics, `-`, `.`; everything else, including spaces, parentheses,
  apostrophes, and UTF-8 punctuation, becomes `_`; e.g.
  `Tyleon Dig (part 1)` -> `Tyleon_Dig__part_1_`).
- File content: the raw mission payload plus metadata:

      first_seen, last_seen,
      seen_on: [ { body_id, building_id, last_vended_at } ],
      status: active | completed | skipped | no_longer_listed,
      status_at, status_evidence (e.g. "rpc:complete_mission:ok" or
                                  "list_diff:<building_id>"),
      status_hint (clearly-labeled inference: title_completed_by_us_recently
                   | likely_72h_expiry | likely_sniped | unknown),
      classification: lcot | useful | useless,
      classification_reason, lcot_letter (lcot only),
      actions: [ { time, action, params, result, eta } ]

- Writes merge into existing files: `first_seen` and `actions` are
  preserved; `last_seen`, `seen_on`, classification refresh. Timestamps use
  `Client::format_time` (GMT).
- The needed set and prioritized objectives (step 5) are seeded from
  files and records **before** churning and grow incrementally as
  LCOT/glyph-halls missions are vended mid-churn, so skip decisions see
  everything uncovered so far.

### 4. Status transitions from fresh lists

- An active instance is retired (`no_longer_listed`, evidence
  `list_diff:all_vending_buildings`, plus the inferred `status_hint`) only
  when every building that previously vended it produced a fresh list this
  run and none of those lists still contains it. Absence from a single
  building is not evidence: `get_missions` caps the list at the building's
  effective level, so a shorter Mission Command can omit a posting that a
  taller one in the same zone still vends. Nothing is ever marked
  preemptively; completing a title never touches sibling instances.

### 5. Compute holdings and needed set

- Per LCOT letter (a-i): holdings = sum of `quantity` over every colony's
  `get_plan_summary` entries with `plan_type` matching `^LCOT<letter>$`,
  plus copies inside the SST anchor's active `view_my_market` listings.
- Letters with holdings < `--goal` are outstanding.
- Needed set = union of parsed objective items (resource names and
  quantities, happiness, essentia, glyph types, ship types with their stat
  minimums, plan class/level/extra) over three sources: the known LCOT
  mission files in `../lacuna_server/mission/missions` (parsed from their
  structured `mission_objective` sections), all LCOT instances currently
  vended, and LCOT instances on disk with `last_seen` within 30 days.

### 6. Classify

Fulfillment priority: 0 = lcot (outstanding letters first, then
surplus-building), 1 = lcot for letters at `--goal`, 2 = glyph/halls-plan
rewards, 3 = useful, 9 = useless (never fulfilled).

- lcot: rewards include a `Lost City of Tyleon` plan. Never skipped. Record
  the letter.
- glyph/halls: rewards include a plan whose class is a glyph building
  (Plan.pm recipes) or a Halls-upgradable building (UpgradeWithHalls
  consumers). Kept as useful with priority 2 regardless of the needed set.
- useful: rewards contain any item in the needed set (broad: resources and
  happiness count; ship stats must meet or exceed some needed minimum; plan
  levels likewise). Kept with priority 3.
- useless: a resource-for-resource trade draining a scarcer needed
  resource, OR a ship trade costlier than building the ships without a
  unique necessary stat, OR nothing in the rewards matches the needed set
  and the mission provides nothing of standalone value, or it consumes more
  than it provides. -> `mission_skip` (unless `--noaction`), recorded as an
  action and status change. On RPC failure, report and leave `active`.

After classifying the vended missions, every record on disk (including
retired ones) is re-classified against the current needed set and
priorities; labels change in place while status and actions stay
historical, so records never carry stale verdicts from earlier rules.

### 7. Fulfill

Process lcot missions first (outstanding letters first), then useful
missions, each against the body whose Mission Command vended it. Parse the
objectives into structured needs and satisfy what can be satisfied. An
instance whose anchor is an excluded body is **record-only**: skip all
fulfillment with an `anchor excluded (abandoning)` blocker, since nothing
may be shipped there and a completion would strand the reward:

- Fleet movements: find docked ships of the exact type across all colonies
  (`port_all_ships`), skipping excluded bodies as senders; skip if one is
  already in transit to that target; otherwise `send_ship(id, { x, y })`
  from the nearest colony holding one. Record the ETA as an action. If no
  ship of the type exists anywhere: report a blocker - if
  `shipyard/get_buildable` (live) lists the type, emit a suggested
  `shipbuild <type>` queue line; otherwise note it as a mission/
  exchange-only type (e.g. snark, bleeder, placebo, seeker, supply pod
  classes). A missing fleet-movement ship is a hard blocker for
  transmutation (below). **Ingest-probe pairing**: a `scanner` or
  `surveyor` send whose target body has no `orbitals` row in stars.db
  also sends a `probe` to the target's system star - the closest stars.db
  star within 5 units (bodies sit at most 2 on one axis, 1 on the other
  from their star; no two stars have overlapping orbits). Bodies only
  reach stars.db once their system has been probed and ingested, and
  without the row the scan arrival mail cannot be recorded by
  `star_db_util.pl --scan-mail`; a probe arrival lets a later ingest
  (`star_db_util.pl --fetch`) create the row that lets a later scan-mail
  run record this very arrival. The probe is suppressed when a probe is
  already in transit to that star, when one has already been sent for
  this mission, or when no probe is docked anywhere; suppression or
  failure is a soft action note, never a mission blocker. The paired
  probe counts as an extra `sent 1 probe` action on the mission line
  (and one extra `send_ship` RPC against `--rpc-cap`).
- Happiness: compare the anchor body's happiness (current or
  `estimated_body_status`). Cannot be hauled; a shortfall is a hard
  blocker for transmutation and lands in the aggregated line (below).
- Essentia: compare `empire_status` essentia. Cannot be fabricated; a
  shortfall is a hard blocker for transmutation and lands in the
  aggregated line (the floor also keeps any swap from ever spending
  below mission-critical balances).
- Docked-ship objectives: count anchor-body docked ships meeting the stat
  minimums (`port_all_ships`); check free port slots (2 x sum of port
  levels). Shortfall -> relocate qualifying docked ships from other
  colonies via the source body's Trade Ministry (`trade/push_items`), slot
  permitting, never from or to excluded bodies, and never through the
  Space Port: the live server rejects `send_ship` for trade ships with
  1009 ("Use the push feature in the Trade Ministry to send this ship to
  another planet"), so a trade ship (any CargoExchange type: dory,
  smuggler ship, cargo ship, etc.) pushes itself with a token cargo (1
  unit of the body's best-stored resource; push_items refuses an empty
  hold) and `stay => 1`, while every other ship type rides as cargo
  (`{ type => 'ship', ship_id }`, 50000 hold space per ship) on a docked
  trade ship with room to spare, whose carrier returns home
  (`stay => 0`). Record ETAs (ships must be docked at completion). No
  source Trade Ministry, or no 50k-hold carrier for a non-trade ship ->
  the relocation is skipped with a `blocker`-tagged note. Still short ->
  hard blocker for transmutation, entry in the aggregated line, plus the
  live buildability note as above.
  Once the count is satisfied, run the protective-renaming pass (7a) so
  the hand-in cannot consume better ships than the mission needs.
- Glyphs: `glyph_list(anchor)` per type; shortfall -> push glyph cargo from
  a colony holding them (`trade_push`, hauler from the cached ship lists,
  biggest docked CargoExchange-capable hold, never to/from an excluded
  body); no source body -> hard blocker for transmutation, entry in the
  aggregated line (glyph assembly is out of scope).
- Plans: `body_plans(anchor)`; shortfall -> push plan cargo from a colony
  holding a sufficient plan (`trade_push`, plan payload item by
  `plan_type`, same hauler and exclusion rules); no source body -> hard
  blocker for transmutation, entry in the aggregated line.
- Resources (evaluated **last**, so every other kind's verdict is known):
  compare anchor body stores (`Client::trade_stored_resources`) and
  collect every shortfall - nothing is hauled, ever. Transmutation is the
  sole make-up and runs here: `transporter/trade_one_for_one` on the SST
  anchor's transporter, within the `--transmute` cap and the essentia
  floor, **only when no hard shortfall was found above** - the gate. Each
  successful swap is applied to the stored snapshot via
  `Client::trade_stored_delta`; a transmuted mission stays pending and
  completes on a later run. Whatever is still short is folded into the
  aggregated line.
- Shortfall reporting: a mission with any remaining shortfall emits
  exactly **one** line - `<name>: short <item, item, ...>` under the
  `blocker` tag - and records exactly one blocker action with the same
  list: every still-short resource, ship spec, glyph type, plan class,
  happiness, and essentia. In-flight logistics (sends, pushes, transfers
  awaiting ETAs) are not shortfalls. The mission stays pending;
  completion is attempted only when nothing is short.

### 7a. Protective ship renaming

Run before any completion attempt whose mission has ship objectives
(`ships` in the parsed objectives):

1. Mirror the server's selection exactly: per spec, the anchor body's
   docked ships of the type with every stat `>=` the minimums, ordered by
   `name, id` (case-insensitive collation), candidate rows capped at the
   total needed across all specs; then the greedy tightest-slack-first
   assignment with no ship used twice. The result is the would-consume
   set.
2. Candidates are totally ordered by stats (hold_size, speed, stealth,
   combat, berth_level). The **desired consume set** is the same greedy
   assignment run over the candidates in increasing-stat order: a mission
   should always eat the least-stat qualifying ships. If the would-consume
   set already equals it, no renames are needed.
3. Otherwise, simulate both repair plans against the mirror and count the
   renames each requires. Renaming re-orders the capped rows and the
   greedy windows, so each plan is iterated until it settles:
   - **Keep plan**: rename every consumed-but-undesired ship to its late
     scheme name (`zzm ...`), re-run the mirror, and repeat while any
     consumed ship is still undesired. Overqualified ships sorted ahead of
     the lesser ones can cascade - each rename may scroll another one
     into the window.
   - **Consume plan**: rename every desired-but-missed ship to its early
     scheme name (`aam ...`), re-run the mirror, and repeat until the
     would-consume set equals the desired set.
   Ships already carrying their scheme name cost nothing (skip them).
4. Execute the plan with fewer renames; on a tie, prefer the keep plan -
   keeper names persist and protect every future hand-in, while sacrifice
   names are destroyed with the consumed ship and would be paid again on
   the next hand-in. The consume plan is typically cheaper when many
   overqualified ships sort ahead of a few lesser ships (renaming the few
   settles it; renaming the many cascades).
5. Scheme names (both are pure functions of absolute stats, and ship
   stats are immutable, so a ship is never renamed twice):

       zzm h<hold:07d> s<speed:06d> t<stealth:05d> c<combat:04d> b<berth:02d>
       aam h<hold:07d> s<speed:06d> t<stealth:05d> c<combat:04d> b<berth:02d>
       e.g. `zzm h0150000 s000200 t00000 c0000 b01` (keep),
            `aam h0004000 s000200 t00000 c0000 b01` (consume)

   - `zzm` sorts after ordinary ship names (digits and letters `a`-`y`
     precede it in the server's case-insensitive collation), so keepers
     are consumed only when too few earlier ships qualify - and then in
     increasing-stat order among scheme names.
   - `aam` sorts before ordinary letter-leading names, so sacrifices are
     consumed first.
   - Fixed-width zero-padded fields make lexicographic order equal
     increasing-stat order for both prefixes; the field order is fixed
     globally: hold_size, speed, stealth, combat, berth_level (hold first
     because it is the binding minimum in the LCOT ship objectives; ties
     break deterministically down the list).
   - Names sorting outside the assumed ranges (a hand-named `zzzz
     Guardian`, a digit-leading `007`) are caught by the re-simulations:
     the offending ship is renamed by the same rule, or the plan switches
     direction. Identical-stat ties produce identical names; the server
     breaks ties by id, and either ship is equally qualified.
6. Renames are recorded as actions and cost one RPC each (a one-time cost
   per ship). `--noaction` simulates them in the local mirror only.

### 8. Completion attempts

- At most one `mission_complete` attempt per instance per run, only when
  the instance is in the issuing building's current fresh list, the
  anchor is not excluded, all local checks pass, every required fleet
  movement has an action record whose ETA has passed (or whose shortfall
  was previously reported as satisfied), and - for missions with ship
  objectives - the would-consume mirror matches the desired least-stat
  consume set after the step 7a renames.
- In `eval`: success -> status `completed`, record and emit. 1013 -> record
  the message as the authoritative shortfall and schedule the fix for the
  next run (a message naming a fleet movement whose send ETA has already
  passed triggers one replacement send). 1002 -> status
  `no_longer_listed` with RPC evidence.

### 9. SST sales

- Reconcile `view_my_market` on the SST anchor: count listed LCOT copies
  per letter. A listing that disappeared since last run was sold (or
  withdrawn); holdings are recounted fresh each run, so no tracking state
  is needed.
- For each letter with `holdings > keep`: sellable copies =
  `holdings - keep - listed_copies`. At most one new listing per run
  (transporter level cap; also skip if any listing is active):
  - If no sellable copy is on the SST anchor, haul one there via
    `trade_push` (plan cargo) and list it on the next run.
  - Else `add_to_market(transporter_id, [ { type => 'plan', plan_type =>
    "LCOT<letter>", quantity => 1 } ], list_at)` (1e fee), recorded as an
    action.
- No automatic withdrawal. List at most one listing per run even after a
  sale (relist next run).

### 10. Output and summary

- Each vended mission produces exactly one routine log line when its run
  fate is known (see "Key decisions" for the format and the full result
  vocabulary); a leftover pass after fulfillment gives kept missions their
  line.
- The run ends with the summary line: skipped, completed, waiting (with a
  per-result breakdown), kept/gone/excluded extras, RPC usage against
  `--rpc-cap`, and outstanding LCOT letters. The records-by-status census
  prints only under `--debug`.
- Errors never abort the whole run; a 1010 (daily RPC limit short-circuit
  from `Client::call`) exits cleanly, and a `LacunaRPCBudgetException` is
  caught at the churn/mission/SST boundaries (with a top-level net in
  `run`) so the summary still prints.

## Cache notes

Stored resources and trade-ship selection are the RPC-dominant paths; they
run entirely through Client-level caches so that no script burns the daily
budget re-querying them:

- `Client::trade_stored_resources(body_id, stale => N)` wraps
  `trade/get_stored_resources` in a Client `misc` cache
  (`trade_stored_resources_<body_id>`, a `{_fetched, resources}` snapshot,
  trusted for `--stored-ttl` minutes, default 30). Snapshots carry their
  own `_fetched` epoch so corrections never reset the TTL clock.
- `Client::trade_stored_delta(body_id, deltas, as_of)` applies known
  quantity changes to a warm snapshot (positive or negative), skipping
  events older than the snapshot; cold bodies are untouched and simply
  refetch.
- `Client::trade_push` maintains the cache automatically on every push:
  it subtracts the resource cargo from the source snapshot at departure
  and records a pending arrival in the persistent
  `trade_pending_arrivals` tracker (`{body_id, ship_id, eta, cargo}` -
  resource items only; plan/glyph cargo is excluded because
  `trade_push` already revalidates the target's plans/glyphs/ship caches
  to the ship's arrival). The tracker is shared infrastructure: any future
  script that trades through `Client::trade_push` gets tracking for free.
- `Client::trade_arrivals(body_ids)` runs once per missionary run before
  any stored read: it merges the cached body-status
  `incoming_own_ships`/`incoming_ally_ships` (ship id + arrival time,
  zero extra RPC) with the tracker into one list per body, marking each
  arrival known (ours, with cargo) or unknown. Landed known-with-cargo
  entries update the target snapshot (guarded by `_fetched` so a snapshot
  fetched after landing is never double-counted); landed unknown entries
  invalidate the target snapshot only when the ship is trade-relevant -
  type resolved from cached port ship lists, with
  CargoExchange-capable/ally/unresolvable ships treated as relevant and
  probes and other non-cargo own traffic ignored so probe_hunter cannot
  defeat the cache. Week-old entries are pruned. The merged list is
  reported per body (`arriving: N known with cargo, N known, N unknown;
  next <eta>`).
- Haulers for **glyph/plan `trade_push` cargo** are chosen from cached
  `port_all_ships` lists (`Client::trade_ship_types()` - the
  CargoExchange-capable set parsed from the server clone - docked with
  hold space, biggest hold first); `trade/get_trade_ships` is never
  called, and excluded bodies are never sources or targets. A
  stale-list push failure is handled by the existing per-call error
  recovery.
- Resource production rates come from `estimated_body_status` (zero RPC),
  falling back to `body_status` when no snapshot exists (the
  classification trade rules use them; nothing in fulfillment does).
- `transmute_resource` success and successful `mission_complete` apply
  their known resource changes via `trade_stored_delta` (update, never
  invalidate).
- Read via Client wrappers: `mission_list` (600 s, always stale at the
  30-min cadence), `body_buildings`, `port_all_ships`, `body_plans`,
  `glyph_list`.
- `mission_complete`/`mission_skip` invalidate the building's mission list;
  `mission_complete` also invalidates the anchor's ship cache when ship-stat
  text appears.
- `send_ship` invalidates the sending body's ship list; `name_ship`
  invalidates the renamed body's ship list; `add_to_market` changes the
  anchor's plan holdings (plans cache) and spends empire essentia.
- Direct raw calls remaining: `shipyard/get_buildable`,
  `transporter/trade_one_for_one`, `transporter/add_to_market`,
  `transporter/view_my_market`.
- Projected steady-state cost: ~4 `mission_list` + ~4 `port_all_ships` +
  at most one stored-resource fetch per body per run (TTL-bounded) plus
  actual work calls.

## Edge cases

- A mission vanishes from the list mid-run (completed elsewhere or
  expired): handled at step 4 next run, or via the 1002 at step 8.
- The same instance vended by two Mission Commands in one zone: one record,
  both bodies in `seen_on`; completion via either body.
- Non-ASCII titles (curly quotes, e.g. `The Va'lox of Tyleon`): the
  sanitizer turns every non-`[A-Za-z0-9\-.]` byte into `_`; matching is by
  instance id, never by title.
- University level rises above a vended mission's `max_university_level`:
  `complete_mission` 1013 names it; record, do not retry that day.
- Transporter missing, level 0, or market down: skip the sales phase (and
  transmutation) with a report.
- No Mission Command on any body: report and exit.
- An excluded body disappears entirely (abandonment completes): the
  `--exclude-body` name resolves to nothing, warns, and is ignored; its
  records stay on disk untouched.
- Ships with identical stats produce identical scheme names; the server
  breaks the tie by id, and either ship is equally qualified - no rename
  contest occurs.
- Names sorting outside the assumed ranges (a hand-named `zzzz Guardian`,
  a digit-leading `007`) are caught by the step 7a re-simulations; the
  offending ship is renamed by the same rule or the plan switches
  direction.
- A hand-in that ultimately fails (1013/1002) after renames leaves scheme
  names in place; they remain correct (stats are immutable), keeper names
  keep protecting future hand-ins, and lingering sacrifice names just
  make those low-stat ships the preferred consumption next time.
- An alternative protection lever (never automated): a ship sent travelling
  before hand-in is not a consumption candidate, since only `Docked` ships
  qualify.
- `--noaction` level 1: performs no RPC mutations (send/push/rename/
  transmute/skip/complete/list);
  still vends, records, classifies, and prints the plan. Level >= 2: performs no RPC at all - including reads
  and the login - prints the disk-only report, and exits without writing
  records.

## Files

- `missionary.pl` in the repo root (testable layout: package `our` vars,
  subs, `run() unless caller;`), with `t/test_missionary.t.pl` and the
  Client-level `t/test_client_trade_cache.t.pl`.
- `build_queue_job.cmd`: `missionary.pl --exclude-body Noseeum >>
  logs\missionary.log 2>&1` inside both half-hour windows (minutes 0-4 and
  30-34, next to the existing probe_hunter invocations) - the exclusion
  flag rides the scheduled invocations explicitly and is removed when the
  abandonment completes. The log is append-only; existing log content is
  never modified.
- `missions/` in `.gitignore`.
- Client.pm: the trade-cache infrastructure (stored snapshots, pending
  arrivals, trade ship types) plus the supply-chain support wrappers
  (`supply_chains` view cache, create/update/delete,
  `trade_chain_registry`, duty add/remove). They are kept for the
  cargomaster design (`specs/cargomaster.md`) and other consumers
  (e.g. `dans_dory.pl`); missionary.pl no longer calls any of them.

## Verification

1. `./run_perl.sh t/test_missionary.t.pl` - unit tests pass.
2. `./run_perl.sh missionary.pl --help` prints usage.
3. `./run_perl.sh missionary.pl --noaction --debug`: vends, writes
   `missions/`, classifies, prints the plan with zero mutations. Inspect
   `missions/**/*.json` with `jq`.
4. Run again with no intervening changes: no duplicate actions, statuses
   stable (no spurious `no_longer_listed`), second completions attempted
   only where ETAs have passed.
5. Real run `./run_perl.sh missionary.pl`; then a follow-up run completes a
   mission whose ships arrived and lists one surplus plan copy at 20e
   (verify with `view_my_market`).
6. Confirm the scheduled task runs it at :00-:04 and :30-:34 with
   `--exclude-body Noseeum` and appends to `logs/missionary.log`.
 7. Transmutation and shortfall-report tests (FakeClient): disabled by
     default - no `transporter/trade_one_for_one` call, the shortfall
     lands in the aggregated line; enabled via `--transmute` with the
     resource shortfall as the sole gap - one swap, delta applied to the
     stored snapshot; enabled but another hard shortfall present (e.g.
     happiness short) - no swap call, both items in the single
     aggregated blocker line; multiple shortfall kinds log as exactly
     one line and one blocker action per mission.
8. Unit-test the consumption mirror and rename policy: with a fabricated
   docked fleet, the would-consume set reproduces the server's algorithm
   (alphabetical by name/id, tightest-slack greedy, no ship used twice);
   the desired set is the greedy assignment over increasing-stat order;
   both repair plans are counted cascade-aware and the cheaper executed
   with ties going to the keep plan (e.g. many overqualified ships ahead
   of two lesser ones with a need of two: keep plan costs 6 renames,
   consume plan costs 2 - consume plan wins); renames are idempotent
   (scheme-named ships are skipped); after renaming, the simulated
   consumption equals the desired set; `zzm` names sort after and `aam`
   names sort before ordinary names, and both sort in increasing-stat
   order among themselves.
 9. `./run_perl.sh missionary.pl -n -n` makes zero RPC calls - no new
    entries under `log/` for that minute, no session created - and prints
    the disk-only report; a unit test asserts a FakeClient at level >= 2
    records no calls at all.
10. Churn and budget tests (FakeClient): junk is skipped until the list
    holds only worthwhile missions (skip + relist accounting); an
    over-band mission still lets the visible junk be skipped but prevents
    the next relist; the rpc floor stops churning before the fulfillment
    reserve; a stale list cannot re-add a mission skipped this run; a
    thrown `LacunaRPCBudgetException` defers the aborted mission and every
    unstarted one with one line each; the band derivation unit test pins
    `mission_band_for` (9->10, 10->10, 11->20).
11. Client-level budget test (FakeUA): `Client->_transact` posts while
    under `rpc_budget` and throws `LacunaRPCBudgetException` - not a
    `LacunaRPCException` subclass - at the cap, with nothing reaching
    the wire beyond it.
12. Logging tests (capture_stdout): exactly one line per mission with the
    `planet: title (id N): actions -> result` shape, the run summary
    format, and the one-line guard across repeated leftover passes.
13. Ship-trade yard semantics (FakeClient): `yard_buildable_data` counts
    every yard that lists a type as buildable (`can_now` tracks the ones
    that could start immediately; attributes max and build-time min span
    all listing yards, so a fully dock-blocked yard still reports the
    type). The ROCK OUT regression pins the live failure mode: with the
    Jazz dory spec (hold >= 2000) in the needed set and yards listing
    dory at can => 0, the dory-reward trade classifies useless with the
    pay-vs-build accounting and is skippable, while 400-hold yards keep
    the 5000-hold reward useful (unique rescue intact).
14. Missing-ship note tests: a listed-but-dock-blocked type gets the
    `shipbuild <type>` queue advice; a type no yard lists stays
    mission/exchange-only.
15. Ingest-probe pairing tests (temp SQLite stars.db): `closest_star_to`
    picks the nearest star within cutoff and returns undef beyond it;
    scanner and surveyor sends whose target has no orbitals row pair a
    probe to the system star; no pairing when the orbitals row exists; a
    probe already in transit to the star or already recorded for the
    mission suppresses a second send; a missing probe leaves a soft
    error note, never a blocker.
