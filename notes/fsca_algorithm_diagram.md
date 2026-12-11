# fSCA algorithm: flow diagrams

Diagrams of how snow cover fraction (fSCA, `frac_sno`) is computed in ELM. Code is on
the local E3SM branch `fsca` (`../E3SM`), at `e69103dae1` (2026-12-11: two-step fSCA
update in `CanopyHydrology` on a column-mean snow depth, layers rescaled when fSCA
changes, soil and crop columns only). Paths are relative to `components/elm/src/`. Line
numbers are from that version and will drift.

Related notes: [fsca_development_status.md](fsca_development_status.md) (status, design
decisions, the fSCA timing discussion), [elm_code_architecture.md](elm_code_architecture.md).

The diagrams are Mermaid, so they render on GitHub and in VS Code (with a Mermaid
preview extension). They were written by hand from the source, so check them against the
code after changes.

## 1. Where fSCA sits in one time step

Order of calls in `main/elm_driver.F90` for step k (from t_(k-1) to t_k), for non-lake
columns. Only the calls that read or write snow state are shown.

```mermaid
flowchart TD
    A["BeginColWaterBalance<br/>reads h2osno for begwb"] --> B
    B["elm_drv_init<br/>h2osno_old = h2osno<br/>do_capsnow = h2osno > h2osno_max"] --> C
    C["<b>CanopyHydrology</b><br/>fSCA from SWE(t_(k-1)) and newsnow_k<br/>then h2osno += newsnow"] --> D
    D["SurfaceRadiation, CanopyTemperature, SoilFluxes<br/>fluxes weighted by frac_sno_eff"] --> E
    E["SoilTemperature → PhaseChange<br/>melt computed with this fSCA<br/>h2osno decreases"] --> F
    F["HydrologyNoDrainage<br/>SnowWater, SnowCompaction,<br/>CombineSnowLayers: h2osno = Σ layers → SWE(t_k)<br/>(frac_sno = 0 only if the pack disappears)"] --> G
    G["History output<br/>H2OSNO = SWE(t_k), FSNO = fSCA from C"] --> H
    H(["step k+1: CanopyHydrology sees SWE(t_k)"])

    classDef key fill:#ffe9b3,stroke:#b07d00,color:#000
    class C key
```

Consequences (see [fsca_development_status.md, fSCA timing](fsca_development_status.md#fsca-timing-within-the-elm-time-step-2026-11-25)):
- fSCA is explicit in time: it is fixed during the step, and the step's melt affects
  fSCA at the next step.
- In history, `FSNO` is one step behind `H2OSNO`.

## 2. Snow section of `CanopyHydrology`, per column

`biogeophys/CanopyHydrologyMod.F90`, loop over `filter_nolakec`, lines 509–842, then
`FracH2OSfc` (line 845). `newsnow = qflx_snow_grnd_col * dtime` is this step's snowfall
reaching the ground. `snowmelt` is the previous step's melt.

```mermaid
flowchart TD
    S0["Save temp_snow_depth = snow_depth,<br/>swe_old per layer"] --> Q1
    Q1{"do_capsnow and not firn?<br/>(SWE > h2osno_max)"}
    Q1 -- yes --> CAP["frac_sno = 1, int_snow = 500<br/>h2osno and depth unchanged<br/>(snowfall already sent to qflx_snwcp_ice)"]
    Q1 -- no --> P1

    P1["bifall = new-snow density from forc_t<br/>(NewSnowBulkDensity if firn)<br/>int_snow = max(int_snow, h2osno)<br/>snowmelt = qflx_snow_melt · dtime"] --> Q2
    Q2{"CZ26 and Aug 1 (N hem.)<br/>or Feb 1 (S hem.)?"}
    Q2 -- yes --> RST["swe_max_eff = 0"] --> Q3
    Q2 -- no --> Q3
    Q3{"snow_fsca_param =<br/>SL12_legacy?"}

    Q3 -- yes --> L1
    subgraph LEG["Legacy path (bit-for-bit original E3SM), lines 567–606"]
        L1{"h2osno ≤ 0 and newsnow ≤ 0?"}
        L1 -- yes --> L0["frac_sno = 0"]
        L1 -- no --> L2{"h2osno > 0 and snowmelt > 0?"}
        L2 -- yes --> L3["fsca_SL12_update(newsnow = 0)<br/>deplete, state int_snow, n_melt = col_pp%n_melt"] --> L4
        L2 -- no --> L4{"newsnow > 0?"}
        L4 -- yes --> L5["fsca_SL12_update(newsnow)<br/>accumulate"] --> L6
        L4 -- no --> L6
        L0 --> L6
        L6["after fSCA: snow_depth += newsnow / (bifall · frac_sno)<br/>new snow piled on snow-covered area<br/>(no / frac_sno if not subgrid snow)"]
    end

    Q3 -- no --> N0
    subgraph NEW["New path (all other schemes), lines 607–759"]
        N0["<b>Step 1: to column mean</b><br/>f_old = frac_sno if subgrid_snow_eff and frac_sno > 0, else 1<br/>mean = snow_depth · f_old (0 if h2osno ≤ 0)"] --> N1
        N1["<b>Step 2: depletion</b><br/>UpdateSnowCoverFraction(newsnow = 0, mean)<br/>(diagram 3)"] --> N3
        N3{"newsnow > 0?"}
        N3 -- yes --> N4["<b>Step 3: accumulation</b><br/>mean += newsnow / bifall (uniform over the column)<br/>UpdateSnowCoverFraction(newsnow, mean)<br/>(diagram 3)"] --> N5
        N3 -- no --> N5
        N5["<b>Step 4: back to covered-area depth</b><br/>f_new = frac_sno if subgrid_snow_eff and frac_sno > 0, else 1<br/>snow_depth = mean / f_new"] --> N7
        N7{"f_new ≠ f_old?"}
        N7 -- yes --> N8["<b>Step 5: rescale layers</b><br/>dz ·= f_old / f_new, z and zi recomputed bottom up<br/>temp_snow_depth ·= f_old / f_new"] --> N6
        N7 -- no --> N6
        N6(["end new path"])
    end

    L6 --> M1
    N6 --> M1
    M1["h2osno += newsnow, int_snow += newsnow<br/>dz_snowf = (snow_depth − temp_snow_depth) / dtime"] --> J1
    CAP --> J1

    J1["frac_sno_eff = frac_sno<br/>(soil/crop with subgridflag = 1, else 1)<br/>wetland above freezing: h2osno = 0, snow_depth = 0"] --> Q4
    Q4{"snl = 0 and frac_sno · snow_depth ≥ 1 cm<br/>(and snowfall, if not firn)?"}
    Q4 -- yes --> NN["New top snow layer:<br/>dz(0) = snow_depth, h2osoi_ice(0) = h2osno,<br/>reset SNICAR aerosols and grain size"]
    Q4 -- no --> Q5{"snl < 0<br/>(layers exist)?"}
    Q5 -- yes --> AD["top layer: h2osoi_ice += newsnow,<br/>dz += dz_snowf · dtime"]
    Q5 -- no --> END1
    NN --> END1
    AD --> END1
    END1["after the column loop:<br/>FracH2OSfc: if frac_sno > 1 − frac_h2osfc,<br/>frac_sno = 1 − frac_h2osfc (depth not rescaled)"]

    classDef key fill:#ffe9b3,stroke:#b07d00,color:#000
    class N1,N4,N8 key
```

How the new path treats snow depth:
- ELM stores `snow_depth` and layer `dz` as depth over the snow-covered area; mass is per
  column area. The schemes see the column-mean depth, snow volume / column area
  (`mean` above), which is what NY07, AR25 and GFDL were fitted to.
- New snow adds `newsnow / bifall` to the column mean, whatever fSCA does. Stored, that is
  `newsnow / (bifall · f_new)`, the same as legacy's new snow.
- When fSCA changes, each existing layer keeps its volume per column area, `f · dz`, so
  its density doesn't change. Legacy keeps `dz` instead, so the pack gains volume when
  fSCA grows and loses it when fSCA shrinks.
- `f_old` is taken before depletion: it is the area the layers refer to at the start of
  the step, so step 5 includes the fSCA change from both depletion and accumulation.
- `temp_snow_depth` is rescaled with the layers, so `dz_snowf` (below) is only the new
  snow, and the top layer gets `newsnow / (bifall · f_new)`.
- **Area rule (steps 1 and 4):**
  - Area 1 when fSCA = 0. This avoids 0/0 on snow-free steps. If a scheme sets fSCA to 0
    while snow remains (CZ26 can), the depth is stored as a column mean and read back
    the same way.
  - Area 1 on columns other than soil/crop with `subgridflag = 1`. `subgrid_snow_eff` is
    the rule that sets `frac_sno_eff` (box after the merge). On glacier and wetland,
    `frac_sno_eff = 1`, so their depth stays a column mean and isn't rescaled. Legacy
    uses `subgrid_snow` (not urban), unchanged.
- On glacier and wetland, the `frac_sno · snow_depth ≥ 1 cm` layer test now multiplies
  a column-mean depth by `frac_sno`. So the first layer forms later than in legacy (open
  issue, left for now).

## 3. `UpdateSnowCoverFraction` dispatch

`biogeophys/SnowCoverFractionMod.F90`, line 138. Called once per step with
`newsnow = 0` (depletion), then again with the actual `newsnow` if there is snowfall
(accumulation). Inputs: `swe` = `h2osno` before new snow (same in both calls), `newsnow`,
`snow_depth` = column-mean depth (including new snow in the accumulation call only),
`sigma_elev` = gridcell `fsca_stdev_elev`, `dx = sqrt(grid area)`. State: `frac_sno`,
`swe_max_eff`.

```mermaid
flowchart TD
    D0{"swe ≤ 0 and newsnow ≤ 0?"}
    D0 -- yes --> Z["frac_sno = 0, swe_max_eff = 0<br/>return"]
    D0 -- no --> D1{"fsca_method<br/>(from snow_fsca_param)"}

    D1 -- SL12 --> S0["n_melt = 200 / max(10, sigma_elev)"] --> S1["fsca_SL12_update(newsnow)"]
    D1 -- CZ26 --> C1["fsca_CZ26_update(newsnow)<br/>n_melt from sigma_elev inside"]

    D1 -- NY07 --> Y1["fsca_NY07_update<br/>tanh(HS / (2.5 z0 · (ρ/ρ_new)^m))"]
    D1 -- AR25 --> A0{"dx < ar25_dx_max?"}
    A0 -- yes --> A1["fsca_NY07_update(dx)<br/>scale and m from dx"]
    A0 -- no --> STOP
    D1 -- GFDL --> G1["fsca_GFDL_update<br/>HS / (HS + Dcrit)"]
    D1 -- "SL12_legacy, Helbig21" --> STOP["endrun<br/>(legacy runs from CanopyHydrology;<br/>Helbig21 disabled)"]
```

NY07, AR25 and GFDL have no memory of earlier fSCA: each call recomputes it from the
current state, so on a snowfall step the accumulation call replaces the depletion result.

SL12 and CZ26 are hysteresis schemes. Each call follows one curve:

```mermaid
flowchart LR
    U0{"newsnow > 0?"}
    U0 -- yes --> U1["<b>Accumulation</b><br/>SL12: f = 1 − (1 − tanh(0.1 · newsnow)) (1 − f)<br/>CZ26: f = F + S − O, footprint S = A tanh(b · newsnow),<br/>overlap O from α(F, σ), clamped to [max(F,S), min(1,F+S)]"] --> U2
    U2["reset swe_max_eff by inverting the depletion<br/>curve at swe + newsnow, so the new f is on it"]
    U0 -- "no, swe > 0" --> U3["<b>Depletion</b><br/>f = 1 − (acos(2 · swe/swe_max_eff − 1) / π)^n_melt<br/>(a function of current SWE only)"]
```

Because the accumulation step puts the new fSCA on the depletion curve, a depletion call
at unchanged SWE returns the same fSCA. That is why `CanopyHydrology` can always
make the depletion call first. On bare ground (`swe` = 0) the depletion call just sets
`frac_sno` and `swe_max_eff` to 0, and the accumulation call starts from there.

## Not shown

- Lake columns (`LakeHydrology`). Urban columns: in the new path they keep a column-mean
  depth (`subgrid_snow_eff` false), and `frac_sno` is overwritten later from depth
  (`main/elm_driver.F90`).
- `SnowCompaction` (`SnowHydrologyMod.F90`) recomputes a melt fSCA from `int_snow` and
  `col_pp%n_melt` for compaction, separate from the scheme's state (open issue in the
  status note).
- Canopy interception and the rain/snow split before the snow section.
