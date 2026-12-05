# cargomaster math fix (three-stage tick model)

Date: 2026-12-05.  Status: implemented (cargomaster.pl, its spec,
README, and tests all carry the three-stage model).
Supersedes the scaling-factor food/ore model in specs/cargomaster.md
when implemented.

## Problem

The report folds consumption and chain effects into one scaling
step: food/ore "native" is gross producer output multiplied by
`(body net + net chain flow) / gross` (cargomaster.pl
`native_rates`).  The resulting number answers no direct question -
an Algae Pond producing 4640/h prints 848/h because the factor
silently absorbs planetary consumption and chain effects.

## Verified server tick semantics

From `tick_to` (Planet.pm:1763-1988) and `recalc_stats`
(Planet.pm:1463-1694) in `../lacuna_server`:

1. **Local production** enters a per-type production table
   (Planet.pm:1510-1514); each building's food/ore consumption
   accrues to a category-level total (Planet.pm:1506-1507).
2. **Incoming chains** credit the target's per-type production
   (Planet.pm:1581-1587), stalled chains excluded, scaled by
   `min(percent,100)/100 x source-Trade-Ministry-efficiency`.
3. **Outgoing chains** debit the source's per-type production
   (Planet.pm:1542-1548, same scaling).  After the tick, any type
   whose stored is <= 0 stalls **all** its out-chains until stored
   recovers (Planet.pm:1970-1978, `toggle_supply_chain`
   1991-2002); over-drafts convert to happiness loss
   (Planet.pm:2186-2188).
4. **Consumption** (food/ore only) draws first from production,
   proportional to each type's positive production entry
   (Planet.pm:1907-1915 food, 1849-1857 ore); only the shortfall
   beyond production comes from stored, proportional to stored
   shares (Planet.pm:1919-1933 food, 1862-1873 ore); total
   exhaustion falls back to algae/gold with happiness loss
   (Planet.pm:1934-1938 / 1877-1880).  Water/energy/waste have no
   separate draw - their consumption is netted per building
   (Planet.pm:1504) and the tick applies one category number
   (Planet.pm:1817-1837).
5. **Excess over capacity** is discarded (`add_*_type` clamps,
   Planet.pm:2169-2180 and 2249-2256; recalc trims 1606-1611);
   waste overage additionally costs happiness (Planet.pm:2349).

The body summary's `food_hour`/`ore_hour` is the net of the whole
table: production, chains, minus consumption (Planet.pm:2137-2156).
Nothing here damages buildings - shortfalls cost happiness.

## New report model

Per body, per category (water, energy, waste, ore, food) and per
type.  Definitions:

- `G_t`: local per-type production (step 1).  Food: unscaled
  producer sums (`food_share`, no factor).  Ore: `ore_gross`
  split by the body's ore densities - the server's own per-type
  distribution (Planet.pm:1589-1593) - plus excavator per-type
  rates.  Water/energy/waste: `S + F` (consumption already netted
  per building).
- `F`: net chain flow (out - in) on **effective** rates (percent
  capped at 100), **stalled chains excluded** (the server drops
  them from the production table).
- `S`: the body summary's `*_hour` (the all-in net).
- `C`: local food/ore consumption beyond producers' own, derived
  `C = G - F - S` with `G` the category total including
  excavators.  (Self-correcting: whatever production the per-type
  model cannot see is absorbed into `C`, keeping the category
  totals exact.)

Columns - labels confirmed **native / chains / net**, unclamped:

- **native** (step 1) = `G_t`.
- **chains** (step 3) = `E_t = G_t - out_t + in_t` on effective
  flows.  Water/energy/waste: `S`.
- **net** (step 4) = `E_t - C_t`, where
  `C_t = C x max(0,E_t) / sum(max(0,E_u))` over the category's
  types - the server's draw-from-production order (with "stored
  initially 0", consumption is allocated against production, not
  buffers).  Water/energy/waste: `S` (deficits print negative,
  e.g. waste -200).

Reconciliation property: `sum(net_t) = S` exactly for food/ore
whenever `sum(max(0,E)) > 0` - the primary structural test anchor.
Report shape (padding conventions unchanged):

    Overlook:
      water:  native 2519/h, chains 1519/h, net 1519/h
      food:   native 6430/h, chains 7330/h, net 3141/h
        algae:   native 5239/h, chains 4139/h, net 1774/h

Worked example (Overlook, cache snapshot 2026-12-05):

- `G` food = 6430 (pond 4640 + PCC 599 + fungus farm 478 + denton
  patch 388 + herder 225 + four L1 converters at 25 each).
- `F` food = -900 (out: algae 1100 + lapis 1100 to Secret; in:
  lapis 2300 from Friendly + bean 300 + pancake 300 + bread 200
  from Confidence).
- `S` = 3141, so `C` = 6430 + 900 - 3141 = **4189/h** consumed.
- `E_algae` = 5239 - 1100 = 4139; the positive pool is 7330
  (includes chain-credited types: lapis +1200, bean +300, pancake
  +300, bread +200); `C_algae` = 4189 x 4139/7330 = 2365;
  **net algae = 4139 - 2365 = 1774**.  Category net sums to
  7330 - 4189 = 3141 = `S` exactly.

## Guard rework (mutation pass)

Per desired chain (source, type `t`, candidate rate `r`).  All
flows **raw** (pre-percent-cap, conservative as today); `c` = the
existing rate of this source->target chain of type `t` (0 for a
create); `P` = `sum(max(0,E_u))` over the source's category types
on raw flows; `C` per above.

1. Per-type (w/chains stays >= 0): `r <= E_t + c`.
2. Coverage (net stays >= 0 - with post-chain proportional
   allocation, a single type goes negative only when the category
   pool fails to cover consumption):
   `P - max(0,E_t) + max(0,E_t+c-r) >= C`, closed form
   `r <= E_t + c - (C - P + max(0,E_t))` when the bracket is
   positive, else unconstrained.
   If even `r = 0` cannot cover `C`, skip the chain (deficit
   source).
3. `allow = 100 x int(min(cond1, cond2) / 100)`; skip unless
   `allow >= 100` (the 100/h coarse-rate rule stays).

Water/energy/waste: `C_t = 0`, so the guard reduces to today's
per-type cap.  Status missing: `C = 0` (degrades to today's
behavior).  Selection (largest-net source -> smallest-net target
on the status net), quantization, and the 90%-storage skip are
unchanged.

## Decisions confirmed

- Step-4 column unclamped: deficit bodies print negative nets;
  category totals reconcile with the status `*_hour`.
- Labels: `native / chains / net`.
- Guard reserves consumption post-chain proportional (server draw
  order), which collapses the per-type condition to the
  category coverage check - closed form, no iteration.

## Changes by file

1. **cargomaster.pl**
   - `compute_chain_flows`: skip `stalled` chains (they remain
     visible in `--show-chains`, marked).
   - `native_rates`: produce per-type `G_t`; derive `C` per
     food/ore category; compute `E_t` and `net_t`; store
     native/chains/net per body.  `apply_chains` is superseded -
     fold its raw_net bookkeeping into the scan.
   - `build_desired`: guard per the formulas above; debug output
     gains the cap breakdown (cond1, cond2, C, P).
   - `report`/`format_line`/`format_type_line`: three columns.
2. **specs/cargomaster.md**: Report section gains the three-column
   format and tick semantics (referencing this file); Key
   decisions replace the scaling-factor model with the three-stage
   model, `C` derivation, and the reconciliation property; the
   mutation-pass section documents the new guard.
3. **README**: cargomaster entry - the report shows production /
   after-chains / after-consumption.
4. **t/test_cargomaster.t.pl**: see Test plan.

## Edge cases

- **Synthetic fixture consistency**: arbitrary fixture statuses
  can derive nonsense `C` (negative, or excavator streams absent
  from `S`).  Make each report fixture model-consistent:
  `S = G - F - C` with the intended `C` (usually 0, excavators
  included in `G`); the reconciliation assertion catches drift.
- **P = 0** (every post-chain entry <= 0, a deeply deficit body):
  `C_t = 0`, the net column repeats chains, and the shortfall is
  visible only in the category total versus `S`.  Documented
  display edge.
- **Per-building stats are net** (producers' own consumption not
  separable via `get_stats_for_level`, Building.pm:442-445):
  `native` slightly undercounts true production; `C` absorbs the
  difference; reconciliation stays exact.
- **Trade Ministry efficiency factor ignored** (the server scales
  chain movement by the source ministry's efficiency,
  Planet.pm:1543-1545 / 1582-1584): ministries at 100% today;
  noted approximation alongside the percent-cap.
- **Producers missing from `%FOOD_BUILDING_TYPES`** contribute
  nothing to `G_t`; their output is absorbed into `C` (category
  totals still reconcile).

## Test plan

Updates to `t/test_cargomaster.t.pl`:

- `report shows per-body generation`: three-column lines.  Food
  values unchanged (default fixture: `G` 300 = `S`, `C` = 0, the
  old factor was 1).  Ore native becomes the density split of
  `G` + excavators (gold 150 = 100 + 50 excav, bauxite 200;
  chains gold 100 after the 50/h effective outflow).  Body-20 ore
  fixture made model-consistent with its p33 stream.
- `percent above 100 caps at the chain rate`, the mutation and
  slot-cap subtests: same numbers (their fixtures derive `C` = 0),
  third column added to water lines; guard caps unchanged.
- `show-chains`, `type verdicts`, `instances are isolated`:
  unaffected apart from the report line format.
- New assertions/subtests:
  - reconciliation: each food/ore category's net total equals the
    status `food_hour`/`ore_hour`;
  - a nonzero-`C` fixture prints three distinct columns with
    `C_t` allocated proportional to `max(0,E_t)`;
  - guard coverage: `C > 0` tightens a desired rate below the old
    per-type cap, and the `r = 0` cannot-cover case skips the
    chain;
  - a stalled chain is excluded from flows (source native and
    chains unaffected, target inflow not counted);
  - a deficit body prints a negative net line.

## Verification

    ./run_perl.sh t/test_cargomaster.t.pl
    ./run_perl.sh t/test_build_queue.t.pl   # Client.pm untouched; safety
