# fSCA development status

Status of the snow cover fraction (fSCA) work in ELM. Code is on the E3SM fork, branch
`fsca` (`../E3SM`, pushed to `origin/fsca`). Paths below are relative to
`components/elm/src/biogeophys/` unless given in full.

Related notes: [elm_code_architecture.md](elm_code_architecture.md) (where fSCA sits in
the time step, what snow depth means), [test_workflow.md](test_workflow.md) (unit tests,
regression runs, sweeps), [fsca_algorithm_diagram.md](fsca_algorithm_diagram.md)
(Mermaid flow diagrams of the time step, CanopyHydrology and the scheme dispatch).

## Goal

Implement new fSCA algorithms in ELM behind an architecture that is easy to read and
maintain, while keeping the legacy behavior available for comparison:

- one module, `SnowCoverFractionMod.F90`, holds every fSCA scheme;
- each scheme is one routine that takes only the inputs it uses and is unit-testable on
  its own;
- the scheme is chosen with the `snow_fsca_param` namelist variable;
- legacy E3SM behavior (`SL12_legacy`) stays bit-for-bit reproducible, so new schemes
  can be compared with it.

## Current status (2026-12-11)

**Column-mean snow depth design restored**, rewritten as five commented steps in
`CanopyHydrology` (see [Architecture](#architecture-as-of-e69103dae1)). It was removed on
2026-12-03 to get to a version where every part was understood. It is back because without
it new snow got the wrong density and NY07/AR25/GFDL saw the wrong depth (both were open
issues until 2026-12-11). This version also fixes two problems in the 2026-11-06
version: fSCA = 0 with snow left, and glacier/wetland columns.

| Item | State |
|---|---|
| Latest commit | `e69103dae1` "Fixed glacier bug that was rescaling snow when is shouldn't have" (local; `origin/fsca` is at `58418fe6c4`) |
| Unit tests (laptop) | 23/23 pass |
| Builds on Perlmutter | `2f00a8dd4a` yes; `c27cf6efbf`, `e69103dae1` no build recorded |
| Regression runs (tier 2) | `2f00a8dd4a` `SL12_legacy` = `edcbdcd34c` (identical history); `e69103dae1` no run recorded |
| Season runs / sweeps (tier 3) | not started for the new SL12 |

## Commit history

| Commit | Date | Change |
|---|---|---|
| `edcbdcd34c` | 2026-09-30 | NY07 subroutine. Last commit with fSCA inline in CanopyHydrology and integer `snow_fsca_param` (`0` SL12, `1` NY07, `2` Helbig21) |
| `fe85f116b9` | 2026-10-30 | All schemes moved into `SnowCoverFractionMod`; string `snow_fsca_param`; `SL12_legacy` added; separate `swe_max_eff` state for SL12/CZ26 |
| `2f00a8dd4a` | 2026-11-06 | Simplified interface (below). Schemes no longer change snow depth; SL12 follows one curve per step; legacy sequence moved into CanopyHydrology |
| `7141602472` | 2026-11-06 | Column-mean snow depth design (removed in `c27cf6efbf`) |
| `4fe1d5a69d` | 2026-11-25 | SL12 and CZ26 deplete before accumulating, inside the dispatcher |
| `322398bbac` | 2026-12-03 | `UpdateSnowDepthNewSnow` removed, legacy depth update inline in CanopyHydrology |
| `60166d7054` | 2026-12-03 | Deplete and accumulate are two calls from CanopyHydrology |
| `c27cf6efbf` | 2026-12-03 | Schemes use `snow_depth(c)`; no column-mean conversion, no layer rescaling |
| `58418fe6c4` | 2026-12-11 | Column-mean depth and layer rescaling restored, as five commented steps; new unit test for the layers |
| `e69103dae1` | 2026-12-11 | Column-mean conversion only on soil and crop columns (`subgrid_snow_eff`), so glacier and wetland snow is not rescaled |

## Architecture (as of `e69103dae1`)

Per column, per time step, in `CanopyHydrology` (`CanopyHydrologyMod.F90`, new path at
lines 609–760), before new snow is added to `h2osno`:

```
if snow_fsca_param == SL12_legacy:
    if melt last step:  fsca_SL12_update(newsnow = 0)       ! depletion
    if new snow:        fsca_SL12_update(newsnow)           ! accumulation
    (state: int_snow, exponent: col_pp%n_melt)
    snow_depth += newsnow/(bifall*frac_sno)                 ! new snow piled on frac_sno
else:
    ! area the stored depth refers to: frac_sno on soil/crop with subgridflag = 1,
    ! otherwise (glacier, wetland, urban, subgridflag = 0, or fSCA = 0) 1
    f_old = area(frac_sno)
    mean  = snow_depth*f_old  (0 if h2osno = 0)             ! 1. to column mean
    UpdateSnowCoverFraction(newsnow = 0, mean)              ! 2. depletion
    if new snow:
        mean += newsnow/bifall                              ! uniform over the column
        UpdateSnowCoverFraction(newsnow, mean)              ! 3. accumulation
    f_new = area(frac_sno)
    snow_depth = mean/f_new                                 ! 4. back to covered-area depth
    dz *= f_old/f_new; z, zi recomputed                     ! 5. rescale layers
    temp_snow_depth *= f_old/f_new
h2osno += newsnow; int_snow += newsnow
dz_snowf = snow_depth - temp_snow_depth                     ! added to the top layer
```

**Snow depth convention.** ELM (with `subgridflag = 1`) stores `snow_depth` and the layer
`dz` as depth over the snow-covered area (the snow "tile"); mass (`h2osno`,
`h2osoi_ice`) is per column area. The new path converts to a column-mean depth (snow
volume / column area) for the fSCA schemes and back afterwards:
- New snow adds `newsnow/bifall` to the column mean, whatever fSCA does.
- When fSCA changes, every existing layer keeps its volume per column area, `f·dz`, so
  its density doesn't change. That is why `dz` is rescaled.
- `f_old` is taken **before** depletion, because it is the area the layers refer to at
  the start of the step. The rescaling then covers changes from both depletion and
  accumulation.
- `temp_snow_depth` (depth at the start of the step) is rescaled with the layers, so
  `dz_snowf` (line 772) is only the new snow, `newsnow/(bifall·f_new)`.
- The area rule is the same in steps 1 and 4:
  - fSCA = 0 means area 1, which avoids 0/0 on snow-free steps. If a scheme sets fSCA to 0
    while snow remains (CZ26 can), the depth is stored as a column mean and read back
    the same way on the next step, so no volume is created or lost.
  - Only soil and crop columns with `subgridflag = 1` use `frac_sno`
    (`subgrid_snow_eff`, line 650). This is the rule that sets `frac_sno_eff`
    (line 779), which the snow physics uses for density. On glacier and wetland,
    `frac_sno_eff = 1`, so `dz` there is a column-mean depth. `subgrid_snow` (also true
    on glacier and wetland) is kept for `SL12_legacy`, so legacy stays bit-for-bit.

Legacy adds `newsnow/(bifall*frac_sno)` and keeps `dz` when fSCA changes.

Design rules:
- **Schemes update fSCA and their own state only.** Snow depth is an
  input; CanopyHydrology updates the stored depth. `bifall`, `subgrid`, `snowmelt` and
  `int_snow` are not part of the scheme interface.
- **Deplete, then accumulate (SL12, CZ26).** On a step with new snow on an existing
  pack, CanopyHydrology first depletes to the current SWE, then accumulates. Without
  snowfall, only depletion runs. This replaces the earlier "one curve per step" rule
  (2026-11-25); the reasons are in
  [fSCA timing](#fsca-timing-within-the-elm-time-step-2026-11-25). Unlike
  `SL12_legacy`, the depletion does not depend on `snowmelt > 0`.
- **Legacy quirks stay in the caller.** The module has no legacy-only arguments.

### Schemes

| `snow_fsca_param` | Routine | Uses | State | Notes |
|---|---|---|---|---|
| `SL12` (default) | `fsca_SL12_update(swe, newsnow, n_melt, frac_sno, swe_max_eff)` | `n_melt = 200/max(10, sigma_elev)`, set in the dispatcher | `swe_max_eff` | **Results differ from legacy** (see below) |
| `SL12_legacy` | same routine, called twice from CanopyHydrology | `col_pp%n_melt`, `snowmelt` | `int_snow` | Bit-for-bit with original E3SM code |
| `NY07` | `fsca_NY07_update(swe, newsnow, snow_depth, frac_sno [, dx])` | column-mean depth | none | `dx` present selects AR25 (Abolafia-Rosenzweig et al. 2025); not wired up |
| `CZ26` | `fsca_CZ26_update(swe, newsnow, sigma_elev, frac_sno, swe_max_eff)` | `sigma_elev`; `n_melt = 200/max(10, sigma)` inside | `swe_max_eff` | `swe_max_eff` reset Aug 1 / Feb 1 in CanopyHydrology |
| `Helbig21` | `fsca_Helbig21_update(...)` | many | `col_ws%helbig_*` | Preserved, **disabled** (stops the model) |

`sigma_elev` is the gridcell field `fsca_stdev_elev`, read from the surface file variable
`fsca_stddev_elev`. The read is unconditional: a surface file without it (or without
`fsca_slope_mu`) stops the model (`components/elm/src/main/surfrdMod.F90`, `surfrd_get_grid`).

Why SL12 takes `n_melt` as an argument instead of deriving it from sigma like CZ26: the
legacy path uses `col_pp%n_melt` (per column, `200/max(10, topo_std)`, fixed at 10 on
`istice_mec` columns, `components/elm/src/main/initVerticalMod.F90`), which can't be
rebuilt from `sigma_elev`.

### What changed in the new SL12 vs. legacy

Intended changes, so `SL12` is **not** expected to match `SL12_legacy`:
1. No fSCA drop on the first melt after snowfall (`swe_max_eff` is separate from
   `int_snow`, which CanopyHydrology also adds snowfall to). Since `fe85f116b9`.
2. ~~A step with snowfall only accumulates; no depletion first. Since `2f00a8dd4a`.~~
   Reverted 2026-11-25 (`4fe1d5a69d`): SL12 depletes first, as legacy does after melt.
   The difference from legacy is now item 3 (depletion also after sublimation).
3. Depletion runs on every step without snowfall, not only after melt, so SWE loss by
   sublimation now lowers fSCA. Since `2f00a8dd4a`.
4. `n_melt` comes from the gridcell `fsca_stdev_elev` instead of the column `topo_std`.
   Since `2f00a8dd4a`.
5. Column-mean depth: new snow adds `newsnow/bifall` to the column-mean depth, and
   existing layers are rescaled when fSCA changes, so the pack keeps its density.
   Legacy piles new snow on `frac_sno` and keeps `dz`. Since `58418fe6c4`.

## Verification

| Check | How | Result |
|---|---|---|
| `SL12_legacy` = original inline CanopyHydrology code | unit test `test_SL12_legacy_matches_original`, 200k random cases, exact comparison | pass |
| NY07, CZ26, SL12_legacy unchanged by `2f00a8dd4a` | old and new module compiled side by side, 2M random cases each, exact comparison of `frac_sno`, `snow_depth`, CZ26 `swe_max_eff` (one-off, scratch program) | 0 mismatches |
| New SL12 behavior (items 3–4 above) | unit tests `test_SL12_sublimation`, `test_SL12_n_melt_from_sigma` | pass |
| Deplete then accumulate (SL12, CZ26) | unit tests `test_SL12_deplete_then_accumulate` (matches legacy after melt; no-op when SWE unchanged), `test_CZ26_deplete_then_accumulate` | pass |
| fSCA in [0,1], depth >= 0 | unit test `test_bounds`, all schemes | pass |
| Column-mean depth grows by exactly `newsnow/bifall` (all new schemes, incl. fSCA = 0 and no subgrid) | unit test `test_column_mean_depth` (replaces `test_new_snow_depth`) | pass |
| Layers still sum to `snow_depth`, existing layers keep `f·dz` | unit test `test_layers_sum_to_depth`, 500k random steps. Checked that it fails without the `dz` rescale and without the `temp_snow_depth` rescale | pass |
| Glacier/wetland not rescaled (`subgrid_snow_eff`) | not unit tested (`ch_step` has no landunit type); WUS run | **pending** |
| CanopyHydrology compiles | only on Perlmutter | **pending** |
| Full-model bit-for-bit | regression runs | **pending** |

The unit tests run the CanopyHydrology sequence through a copy, `ch_step` in
`test/SnowCoverFraction_test/test_SnowCoverFraction.F90`. Keep it in sync when the
sequence in CanopyHydrology changes.

## Next: Perlmutter tests

With `run_scripts/testing/TG_NLDAS2_5d_2000.sh` and `cprnc` (see
[test_workflow.md, section 2](test_workflow.md#2-short-elm-run)):

Done for `2f00a8dd4a`: build, and `SL12_legacy` identical to `edcbdcd34c` (`FSCA=0`).

For `e69103dae1` (push it first; `c27cf6efbf` was never built, so skip it):

| # | Reference | New | Expect |
|---|---|---|---|
| 1 | — | build | builds. The new `CanopyHydrology` code has never been compiled |
| 2 | `2f00a8dd4a` or `edcbdcd34c` (`FSCA=0`), `SL12_legacy` | `FSCA=SL12_legacy` | identical (the shared `dz_snowf` line is back to the original) |
| 3 | `2f00a8dd4a`, `FSCA=SL12` / `NY07` / `CZ26` | same | differ; check plausibility (tier 3) |

For #3, with `hist_dov2xy = .false.`, check per column:
- implied pack density `H2OSNO/(FSNO_EFF*SNOW_DEPTH)` stays between about 50 and 500 kg/m³,
  also where fSCA is low
- `SNOW_DEPTH` doesn't jump during melt with no snowfall (compaction issue, below)
- on glacier and wetland columns (WUS), density looks like the `SL12_legacy` run's

A 5-day run only exercises the code paths that occur in those 5 days. For melt and
season reset, use the water-year run `TG_NLDAS2_WY20XX.sh`.

## fSCA timing within the ELM time step (2026-11-25)

Summary of a discussion on when fSCA is computed relative to SWE, and why SL12/CZ26
now deplete before they accumulate.

**Order in one step k** (from t_(k-1) to t_k), from `components/elm/src/main/elm_driver.F90`:

| Order | What happens | `h2osno` seen |
|---|---|---|
| `BeginColWaterBalance`, `elm_drv_init` | read only (`begwb`; `h2osno_old = h2osno`; `do_capsnow`) | SWE(t_(k-1)) |
| `CanopyHydrology` | fSCA from SWE(t_(k-1)) and `newsnow`; then `h2osno += newsnow` | SWE(t_(k-1)) |
| `SurfaceRadiation`, `CanopyTemperature`, `SoilFluxes` | fluxes weighted by that fSCA | |
| `SoilTemperature` → `PhaseChange` | melt, using that fSCA | SWE drops |
| `HydrologyNoDrainage` → `CombineSnowLayers` | `h2osno` rebuilt from the layers (`SnowHydrologyMod.F90`) | SWE(t_k) |
| step k+1, `CanopyHydrology` | fSCA from SWE(t_k) | |

- `h2osno` at the start of `CanopyHydrology` is the end of the previous step's value;
  nothing before it in the step changes it. `snowmelt` there is also last step's melt.
- fSCA is explicit in time: it is fixed for the whole step, and the step's melt changes
  it only at the next step. fSCA = f(SWE(t_k)) during step k would be implicit (melt
  needs fSCA, fSCA needs post-melt SWE) and would need iteration. `frac_sno` changes
  within a step only when the snow disappears (`SnowHydrologyMod.F90`, two places).
- **History output is offset by one step.** At the same time stamp, `H2OSNO` = SWE(t_k)
  after melt, but `FSNO` = f(SWE(t_(k-1)) + newsnow_k). Python recalculations of fSCA
  from `H2OSNO` (sweep analysis) should use the previous step's `H2OSNO` plus new snow.

**Why deplete, then accumulate.**
- SL12 and CZ26 are hysteresis schemes: accumulation and depletion follow different
  curves, so fSCA isn't a function of SWE alone. They need the gross snowfall and the SWE
  loss separately; a net ΔSWE can't say which curve to follow (5 mm snow + 6 mm melt =
  -1 mm, which would lose the fresh cover).
- In ELM the two parts arrive separately: the melt (and sublimation, frost) since the last
  call is already in `h2osno`, and `newsnow` is this step's snowfall. Depleting first
  follows the order the events happened, because of the one-step lag.
- In reality melt and snowfall happen at the same time. Applying them one after the
  other is operator splitting (Lie): first-order, and it converges to the simultaneous
  rate equation as Δt → 0. The two orders differ only by cross terms of order M·P·Δt².
  The snow mass budget already treats them together (new snow goes into the top layer
  and that step's melt acts on it); only the area is split.
- With "one curve per step", accumulation started from a stale fSCA, and the
  `swe_max_eff` reset after accumulation (inverting the melt curve) made the missed
  depletion permanent: fSCA too high whenever snow fell on a pack that had lost SWE,
  common in spring.
- The depletion call does nothing when SWE hasn't changed since the last accumulation,
  because `swe_max_eff` was set by inverting the depletion curve there. So it doesn't
  need the `snowmelt > 0` condition that legacy uses.
- NY07, AR25 and GFDL depend only on the current state (`snow_depth` with new snow,
  bulk density), so melt is already included; no change.
- Possible alternative: deplete at the end of the step (after `CombineSnowLayers`)
  with SWE(t_k). Accumulate-then-deplete within one step: no lag, and `FSNO` matches
  `H2OSNO` in history. It is no more accurate in splitting terms, and needs `dz` /
  `snow_depth` rescaling there too. Not done.

**Timestep dependence of the accumulation curves** (open, see Open issues). This
matters more than the melt/accumulation order. Accumulation is not linear in the new
snow, so splitting one storm over many steps changes the result. SL12 per step:
f → 1 - (1 - tanh(k·p))(1 - f).
- one update with the daily total P: fSCA = tanh(kP)
- many small steps with total P: fSCA = 1 - ∏(1 - tanh(k·p_i)) → 1 - exp(-kP)
- kP = 1 (10 mm with k = 0.1): 0.76 vs 0.63, so sub-daily steps give less cover.

CZ26 has the same problem, and it is worse: S(dSWE) and α were fitted together on daily
SWE increments, but are applied to each 30-min `newsnow`, so both the footprint and the
overlap act on much smaller increments than they were fitted to.

## Snow depth rescaling: why, and why not `snow_depth` (2026-12-01)

> **Applies again since `58418fe6c4` (2026-12-11).** Written for the 2026-11-06 version
> (`7141602472`). The current code follows the same reasoning, with the changes listed
> under [Architecture](#architecture-as-of-e69103dae1): the area rule for fSCA = 0 and
> glacier/wetland. Line numbers below are from the old version.

Why the new path rescales `dz` when fSCA changes (`CanopyHydrologyMod.F90`, the
`snow_area_new /= snow_area_old` block, ~lines 613–637), when legacy doesn't.

**Storage.** With `subgridflag = 1`, mass (`h2osno`, `h2osoi_ice`, `h2osoi_liq`) is per
column area, but `snow_depth` and layer `dz` are depth over the snow-covered area. So
snow volume per column area = `frac_sno · dz`, and snow density = `mass / (frac_sno · dz)`.
ELM uses that density in `CombineSnowLayers` (`SnowHydrologyMod.F90:1050`), the
compaction floor (`:747`), thermal conductivity and heat capacity, and SNICAR layer
thicknesses (`:1255`). If `frac_sno` changes while `dz` and mass don't, snow volume and
density change. Some rule has to say what happens to the existing pack's depth.

**Two rules.**
- Legacy (`UpdateSnowDepthNewSnow`): existing snow keeps its covered-area depth; new
  snow is spread over the new fSCA.
- New path: existing snow keeps its column-mean depth (volume), so its density is
  unchanged. Keeping `f · dz` constant needs `dz · f_old/f_new`, plus `z`, `zi`
  recomputed so the layers still sum to `snow_depth`.

**Example, snowfall raises fSCA.** fSCA 0.5, covered-area depth 1 m (column mean 0.5 m),
SWE 150 mm (300 kg/m³); 5 mm new snow at `bifall` = 100 kg/m³ (0.05 m column mean);
fSCA goes to 0.8.

| | Covered-area depth | Column-mean depth | Density (kg/m³) |
|---|---|---|---|
| Before | 1.00 m | 0.50 m | 300 |
| Legacy | 1.06 m | 0.85 m | 182 |
| New (rescaled) | 0.69 m | 0.55 m | 282 |

Legacy adds 0.35 m of column-mean depth, of which only 0.05 m is new snow: old snow is
spread over a larger area without thinning, creating volume with no mass.

**Why legacy got away with it.**
- SL12 legacy fSCA depends only on SWE, so the extra depth doesn't feed back into fSCA.
  It still lowers the density and changes thermal properties.
- NY07, AR25 and GFDL depend on column-mean depth. Without rescaling, higher fSCA
  raises the column-mean depth, which raises fSCA again: a feedback from bookkeeping,
  not from snow.
- When fSCA drops during melt, the rescaling deepens the remaining covered area, which
  is the right direction (thin snow melts out first). Legacy keeps `dz` and handles this
  only in the `SnowCompaction` melt term (see Open issues).

Neither rule is fully realistic: after snowfall on a patchy pack, old patches have old
plus new snow and newly covered ground has only new snow. One snow tile can't represent
that, so the model must average. Conserving volume and mass (so density) is the
averaging that doesn't create or destroy snow volume.

**Would passing `snow_depth` (covered-area depth) instead of `snow_depth_mean` fix it?**
No. There are two separate decisions:
1. Which depth the scheme takes as input (only NY07, AR25, GFDL use depth).
2. What happens to `dz` when fSCA changes (all schemes, because of the density).

`snow_depth` only changes decision 1, and makes it wrong:
- It is the column mean divided by fSCA, so it is too large by 1/fSCA, worst at low
  cover. NY07, AR25 and GFDL were fitted to grid-cell mean depth.
- NY07's bulk density `(swe + newsnow)/snow_depth` would mix column mass with
  covered-area depth, so it is too low, and a lower density raises fSCA further.

Example, NY07 as coded (2.5·z0 = 0.025 m, m = 1, ρ_new = 100):
fSCA = tanh(HS / (0.025 · ρ/100)), SWE 15 mm, column-mean depth 0.05 m (300 kg/m³).

| Depth given to NY07 | Depth (m) | ρ_bulk used (kg/m³) | fSCA |
|---|---|---|---|
| column mean (current code) | 0.050 | 300 | 0.58 |
| covered-area depth at fSCA 0.58 | 0.086 | 175 | 0.96 |

GFDL, HS/(HS + 0.1), gives 0.33 from the column mean versus 0.60 from the covered-area
depth.

With `snow_depth` as input and no rescaling, the covered-area depth doesn't change when
fSCA changes, so the feedback stops. But NY07 then sits at the wrong value (0.96), the
column-mean depth goes from 0.05 to 0.082 m with no added mass, and density falls from
300 to about 180 kg/m³, which affects heat conduction, compaction and SNICAR.

The only setup where the two depths are equal is `subgridflag = 0`, which isn't a way out
(see Open issues: it also sets `frac_sno_eff = 1` and needs the deprecated
`h2osfcflag = 0`).

So the column-mean design is the consistent one: give the scheme the column-mean depth it was
fitted to, and rescale `dz` so the pack's volume and density don't change with fSCA.

## Open issues

- **Accumulation curves depend on the model timestep** (SL12, CZ26). See
  [fSCA timing](#fsca-timing-within-the-elm-time-step-2026-11-25). Options: refit S and α
  at the model timestep, or accumulate `newsnow` over an event or a day and apply the
  accumulation once (needs a new state variable and an event-end rule). First, measure
  the size of the effect in the sweep.

- **Compaction uses legacy state.** `SnowHydrologyMod.F90` (`SnowCompaction`, melt
  compaction with `subgridflag == 1`) recomputes a melt fSCA from `int_snow` and
  `col_pp%n_melt`. For `SL12` and `CZ26` this doesn't match their own `swe_max_eff` and
  `n_melt`. The term `- max(0, (fsno_melt - frac_sno)/frac_sno)`
  (`SnowHydrologyMod.F90:717`) thickens the layer when the recomputed fSCA is larger than
  `frac_sno`. The new schemes don't reset `int_snow` to match their fSCA, so in early melt
  `fsno_melt` is near 1; with `frac_sno` = 0.5, `dz` would roughly double on each melting
  step where the layer loses mass. From reading the code, not seen in a run.
  **Decision (2026-12-08): leave it for now**, to limit the number of modules changed.
  Watch for `SNOW_DEPTH` jumping up during melt with no snowfall, and
  `H2OSNO/(FSNO_EFF*SNOW_DEPTH)` falling toward 50 kg/m³. Since `58418fe6c4` the
  thickening is also kept by the rescaling as snow volume, so it raises the column-mean
  depth that NY07, AR25 and GFDL see on the next step.
- **NY07 differs from `master`'s `oldfflag = 1` NY07.** It now gets the column-mean depth
  it was fitted to (since `58418fe6c4`); `master` gives it the covered-area depth after an
  SL12 update. (Background:
  [elm_code_architecture.md, section 6](elm_code_architecture.md#concern-fsca-parameterizations-use-column-mean-depth).)
- **`FracH2OSfc` can lower `frac_sno` after the depth update** (line 845, end of
  CanopyHydrology, surface water cap) without rescaling `dz`. The next step's `f_old` is
  then the lowered `frac_sno`, so the column-mean depth (snow volume) drops a little.
  Same file; could rescale there too.
- **Glacier and wetland: first snow layer forms later.** A layer forms when
  `frac_sno*snow_depth >= 1 cm` (lines 798, 815). There `snow_depth` is now the column
  mean, so the test uses less than the column-mean depth. Legacy's `snow_depth` is a
  covered-area depth, so the same test gives the column mean.
  **Decision (2026-12-11): leave it for now.**
- **CZ26 can set fSCA to 0 while snow remains** (e.g. after the Aug 1 / Feb 1 reset of
  `swe_max_eff` on a perennial pack). The depth is then stored as a column mean, so no
  volume is lost, but the energy balance sees no snow cover while snow exists, and
  `frac_sno_eff = 0` divides by zero in the layer density (`SnowHydrologyMod.F90`,
  `SoilTemperatureMod.F90`). Decide what CZ26 should do.
- **`subgridflag = 0` is not a way to get uniform depth.** It also sets `frac_sno_eff = 1`
  (energy balance as fully snow covered), and needs `h2osfcflag = 0` (deprecated;
  build-namelist's check misses it when `h2osfcflag` isn't set, because the Fortran
  default is 1).
- **CZ26 season reset** of `swe_max_eff` is done in CanopyHydrology. Could move into the
  module.
- **Helbig21** is disabled. To re-enable, call it from `UpdateSnowCoverFraction` and pass
  the `col_ws%helbig_*` state.
- **fsca_algorithm_diagram.md** shows `c27cf6efbf` (no column-mean conversion). Update
  it for `e69103dae1`.
- **elm_code_architecture.md sections 4–6** describe the code before `2f00a8dd4a`
  (melt-then-accumulate for SL12, `update_snow_depth_from_fsca`, old line numbers). Update
  them.

## Log

- **2026-12-11** Column-mean snow depth restored (`58418fe6c4`), then the conversion
  limited to soil and crop columns (`e69103dae1`). Rewrote the new path as five commented
  steps. Fixes compared with the 2026-11-06 version: area 1 when fSCA = 0 in both steps 1
  and 4 (old code kept the depth and then read it as a column mean, inflating volume by
  1/fSCA), and glacier/wetland not rescaled. A hand edit's bugs were
  caught in review before commit: `dz_snowf` adding the whole pack to the top layer
  (also broke `SL12_legacy`), 0/0 on snow-free steps, and layers not rescaled for
  depletion. Added `test_layers_sum_to_depth`; unit tests 23/23. Resolved open issues: new
  snow density (`bifall/frac_sno`) and NY07/AR25/GFDL depth meaning. Not yet built on
  Perlmutter.
- **2026-12-08** Updated this note and the diagrams for `c27cf6efbf`. Unit tests rerun:
  22/22 pass.
- **2026-12-03** Replaced the column-mean design with a simpler one (`322398bbac`,
  `60166d7054`, `c27cf6efbf`), to get to an algorithm where every part is understood
  before changing it further.
- **2026-12-01** Added the snow depth rescaling section (why the new path rescales `dz`,
  why `snow_depth` instead of the column mean doesn't help) and the `SnowCompaction`
  `max(0, ·)` question. Added [fsca_algorithm_diagram.md](fsca_algorithm_diagram.md).
- **2026-11-25** (`4fe1d5a69d`) SL12 and CZ26 deplete to the current SWE before
  accumulating on snowfall steps (`UpdateSnowCoverFraction`). Replaced
  `test_SL12_one_curve_per_step` with `test_SL12_deplete_then_accumulate` and
  `test_CZ26_deplete_then_accumulate`; `test_SL12_n_melt_from_sigma` reference updated
  to two calls. Unit tests 22/22. Added the fSCA timing section and the timestep
  dependence issue. Not yet built on Perlmutter.
- **2026-11-06** (`7141602472`) Column-mean snow depth bookkeeping for all non-legacy
  schemes. Layer `dz`, `z`, `zi` rescaled when fSCA changes. Unit tests 16/16.
- **2026-11-06** Regression on Perlmutter: `2f00a8dd4a` `SL12_legacy` identical to
  `edcbdcd34c`.
- **2026-11-06** Simplified the scheme interface (`2f00a8dd4a`). Moved snow depth out of
  the schemes (`UpdateSnowDepthNewSnow`), made SL12 one curve per step, moved the legacy
  two-call sequence into CanopyHydrology, made NY07 take depth as input. Updated unit
  tests (15 pass).
- **2026-10-30** Moved all schemes into `SnowCoverFractionMod` (`fe85f116b9`).
