# The `int_snow` "double add" in ELM/CLM SL12 — evidence, effect, and options
The following is an AI mediated assessment of 'int_snow' performed by Enrico. 


- **Code basis:** E3SM `master` and ESCOMP/CTSM `master`, fetched from GitHub on 2026-12-08.
- **Line numbers** refer to those versions.
- **Simulation:** `intsnow_sim.py`.
- **Figure:** `intsnow_double_add_effect.png` ({{artifact:8e118a4b-fa4c-4bd3-af3a-5bf0e193a8ef}}).

## 1. The question

In the Swenson & Lawrence (2012) fSCA scheme (SL12), `int_snow` (W_max) is the denominator of the melt-depletion curve:

    f = 1 − [acos(2·W/int_snow − 1)/π]^n_melt

After every snowfall, ELM and CTSM:

1. **reset** `int_snow`, so that the new (f, W + newsnow) lies exactly on the depletion curve; and then
2. **add `newsnow` again** to `int_snow`.

Step 2 pushes the state off the curve. The next time melt triggers the depletion branch, f is recomputed from a ratio W/int_snow that is lower than intended.

Is step 2 a bug, and what should the NN-fSCA project do about it?

---

## 2. The code, annotated

### 2.1 ELM — `components/elm/src/biogeophys/CanopyHydrologyMod.F90` (subroutine `CanopyHydrology`)

```fortran
! l.537  newsnow = snowfall reaching the ground in this step (mm)
newsnow(c) = qflx_snow_grnd_col(c) * dtime

! l.540  int_snow can never be below the current SWE (e.g., frost added mass)
int_snow(c) = max(int_snow(c),h2osno(c)) !h2osno could be larger due to frost

! l.543  melt from the PREVIOUS time step (mm) triggers the depletion branch
snowmelt(c) = qflx_snow_melt(c) * dtime
accum_factor=0.1

if (h2osno(c) > 0.0) then
   ! --- depletion: put f on the SL12 curve at r = W/int_snow ---------------
   if(snowmelt(c) > 0._r8) then
      smr=min(1._r8,(h2osno(c))/(int_snow(c)))                        ! l.555
      frac_sno(c) = 1. - (acos(min(1._r8,(2.*smr - 1._r8)))/rpi)**(n_melt(c))
   endif
   ! --- accumulation: cover a fraction tanh(0.1*newsnow) of the bare area --
   if (newsnow(c) > 0._r8) then
      fsno_new = 1._r8 - (1._r8 - tanh(accum_factor*newsnow(c)))*(1._r8 - frac_sno(c))
      frac_sno(c) = fsno_new
      ! RESET: choose int_snow so that F((h2osno+newsnow)/int_snow) = frac_sno,
      ! i.e. invert the depletion curve.  The denominator is the inverse of F:
      ! r = 0.5*(cos(pi*(1-f)**(1/n_melt)) + 1).
      temp_intsnow= (h2osno(c) + newsnow(c)) &
           / (0.5*(cos(rpi*(1._r8-max(frac_sno(c),1e-6_r8))**(1./n_melt(c)))+1._r8))
      int_snow(c) = min(1.e8_r8,temp_intsnow)                          ! l.569
   endif
   ...
else !h2osno == 0  -> first snow on bare ground
   if (newsnow(c) > 0._r8) then
      frac_sno(c) = tanh(accum_factor*newsnow(c))
      ! make int_snow consistent w/ new fsno, h2osno
      int_snow(c) = 0. !reset prior to adding newsnow below                ! l.606  <-- note this comment
      temp_intsnow= (h2osno(c) + newsnow(c)) &
           / (0.5*(cos(rpi*(1._r8-max(frac_sno(c),1e-6_r8))**(1./n_melt(c)))+1._r8))
      int_snow(c) = min(1.e8_r8,temp_intsnow)                          ! l.609  overwrites the 0
      ...
endif

! l.636-637  bookkeeping after both branches
h2osno(c) = h2osno(c) + newsnow(c)
int_snow(c) = int_snow(c) + newsnow(c)     ! <-- the "double add": newsnow is already
                                           !     inside temp_intsnow above
```

What this does:
- Whenever `newsnow > 0`, one of the two reset branches always runs. So line 637 *always* adds `newsnow` a second time on top of a value that already contains it.
- When `newsnow = 0`, line 637 adds zero.
- The line therefore has no effect except the double add. A "fix" would amount to deleting it, or guarding it.

### 2.2 ELM — `SnowHydrologyMod.F90`: the other places `int_snow` changes

```fortran
! SnowWater, l.459-460: rain and dew on the snow-covered fraction also increase int_snow
int_snow(c) = int_snow(c) + frac_sno_eff(c) &
              * (qflx_dew_snow(c) + qflx_dew_grnd(c) + qflx_rain_grnd(c)) * dtime

! l.469-470 (no-snow columns) and l.1024-1029 (after snow layers are removed):
! reset when the snowpack is gone
if (h2osno(c) <= 0) int_snow(c) = 0.
...
   frac_sno(c) = 0._r8 ; frac_sno_eff(c) = 0._r8 ; int_snow(c) = 0._r8

! SnowCompaction, l.715-719: melt compaction re-evaluates the SAME curve with int_snow
fsno_melt = 1. - (acos(2.*min(1._r8,wsum/int_snow(c)) - 1._r8)/rpi)**(n_melt(c))
ddz3 = ddz3 - max(0._r8,(fsno_melt - frac_sno(c))/frac_sno(c))
```

Two more points:
- Rain on snow raises `int_snow` (and so lowers f at the next melt step), even though rain does not raise W_max in the SL12 sense. This is a second, separate source of drift between `int_snow` and "maximum accumulated SWE".
- ELM has no upper limit on `int_snow` other than the 1e8 cap. CTSM has `int_snow_max` (§2.3).

### 2.3 CTSM — `src/biogeophys/SnowCoverFractionSwensonLawrence2012Mod.F90`

```fortran
subroutine AddNewsnowToIntsnow(this, bounds, num_c, filter_c, newsnow, h2osno_total, frac_sno_albedo, int_snow)
   ...
   if (newsnow(c) > 0._r8) then
      ! reset int_snow after accumulation events: make int_snow consistent with new
      ! fsno, h2osno_total
      temp_intsnow= (h2osno_total(c) + newsnow(c)) &
           / (0.5*(cos(rpi*(1._r8-max(frac_sno_albedo(c),1e-6_r8))**(1./this%n_melt(c)))+1._r8))
      int_snow(c) = min(1.e8_r8,temp_intsnow)
   end if

   ! NOTE(wjs, 2019-07-25) Sean Swenson and Bill Sacks aren't sure whether this extra
   ! addition of new_snow is correct: it seems to be double-adding newsnow, but we're
   ! not positive that it's wrong. This seems to have been in place ever since the
   ! clm45 branch came to the trunk.
   int_snow(c) = int_snow(c) + newsnow(c)

pure function FracSnowDuringMelt(this, c, h2osno_total, int_snow) result(frac_sno)
   int_snow_limited = min(int_snow, this%int_snow_max)      ! CTSM-only cap (namelist)
   smr = min(1._r8, h2osno_total/int_snow_limited)
   frac_sno = 1. - (acos(min(1._r8,(2.*smr - 1._r8)))/rpi)**(this%n_melt(c))
```

CTSM keeps the double add, with an explicit note of uncertainty.

---

## 3. Where it has been discussed (sources)

| # | Source | What it says |
|---|---|---|
| 1 | **CTSM code comment**, `SnowCoverFractionSwensonLawrence2012Mod.F90`, `AddNewsnowToIntsnow` (quoted in §2.3) | The only explicit statement found. Sean Swenson (the SL12 author) and Bill Sacks "aren't sure whether this extra addition of new_snow is correct"; it "seems to be double-adding newsnow". It dates back to when the CLM4.5 branch came to trunk |
| 2 | **CTSM commit `2f9efe84eb`** (Bill Sacks, 2019-07-25, "Put an int_snow update in its own routine") — https://github.com/ESCOMP/CTSM/commit/2f9efe84eb | Introduced the note above |
| 3 | **CTSM PR #769**, "Modularize snow cover fraction method" (opened 2019-07-27; Swenson reviewed) — https://github.com/ESCOMP/CTSM/pull/769 | Moved the addition of `newsnow` to `int_snow` into the SL12-specific class; answers unchanged (bit-for-bit, BFB). The PR conversation contains no discussion of whether the double add is correct |
| 4 | **CTSM commit `40abe787f4`** (2019-07-22, "Move int_snow update to later") — https://github.com/ESCOMP/CTSM/commit/40abe787f4 | Its diff shows the original CLM4.5 code, including `int_snow(c) = 0. !reset prior to adding newsnow below`. ELM still carries this comment (l.606). See the interpretation below this table |
| 5 | **CTSM issue #748** (open, 2019) — https://github.com/ESCOMP/CTSM/issues/748 | Related: `int_snow` can be inconsistent after interpolating initial conditions. Bill Sacks notes `int_snow_max` "is set to super-large for clm45 cases" and "to 2000" for clm50 |
| 6 | **CTSM issue #784** (2019) — https://github.com/ESCOMP/CTSM/issues/784 | Related: a round-off-safer, algebraically equivalent form of the accumulation update, f += tanh(k·S)(1 − f), now in CTSM. It is not about `int_snow` |
| 7 | **E3SM issue #2546** (jonbob, 2018) — https://github.com/E3SM-Project/E3SM/issues/2546 | Related: spurious snow depths up to 1800 m, traced to the melt-compaction block that uses the `int_snow`-based `fsno_melt` |
| 8 | **CLM5 Technical Note**, Snow Hydrology, eqs. 8.14–8.16 (`doc/source/tech_note/Snow_Hydrology/CLM50_Tech_Note_Snow_Hydrology.rst`) | Defines W_max as "the maximum accumulated snow" and says it is reset to zero when W reaches zero. **It does not document the post-snowfall reset or the second addition.** (Separately, eq. 8.16 prints N_melt = 200/min(10, σ_topo); the code uses max) |
| 9 | **E3SM GitHub search** ("int_snow" in issues and PRs, plus related terms) | No E3SM issue or PR discusses the double add. ELM inherited the CLM4.5 code unchanged |
| 10 | **Swenson & Lawrence (2012), JGR, doi:10.1029/2012JD018178** | Full text not retrievable here (paywalled for automated access). Check the methods section for how W_max is meant to be updated after accumulation |

**Interpretation (inference, not documented).** The CLM4.5 comment "reset prior to adding newsnow below" suggests an earlier design. In it, `int_snow` was simply integrated snowfall: it was reset to 0 on bare ground, and every snowfall was added at the end of the step.

The curve-consistent reset (`temp_intsnow`, which already includes `newsnow`) appears to have been inserted later, without removing the final addition. Under this reading, the double add is a leftover rather than a deliberate design. However, the SL12 author did not confirm this in 2019.

---

## 4. What the double add does

**Mechanism.**
- After the reset, F((W + S)/int_snow) = f exactly.
- After the extra +S, r = (W + S)/(int_snow + S) is lower. The next melt-triggered evaluation therefore returns an f below the value just set by snowfall.
- With n_melt < 1 (σ_topo > 200 m), F is very steep near r = 1, so a small change in r gives a large drop in f.

**Size of a single step** (no melt; pre-step f = 0.8; f right after snowfall → F with the extra +S):

| n_melt | W (mm) | S = 0.5 mm | S = 2.5 mm | S = 5 mm | S = 10 mm |
|---|---|---|---|---|---|
| 0.5 | 50 | 0.810 → 0.731 | 0.849 → 0.628 | 0.892 → 0.568 | 0.952 → 0.503 |
| 0.5 | 300 | 0.810 → 0.789 | 0.849 → 0.751 | 0.892 → 0.714 | 0.952 → 0.664 |
| 1 | 50 | 0.810 → 0.801 | 0.849 → 0.800 | 0.892 → 0.788 | 0.952 → 0.750 |
| 2 | 50 | 0.810 → 0.808 | 0.849 → 0.838 | 0.892 → 0.868 | 0.952 → 0.900 |
| 2 | 300 | 0.810 → 0.810 | 0.849 → 0.847 | 0.892 → 0.888 | 0.952 → 0.941 |

With n_melt = 0.5 and a shallow pack, heavy snowfall in the last step before melt leaves f *below* its pre-snowfall value once melt resumes (e.g., 0.8 → 0.892 → 0.568). That is non-physical.

**Spreading a storm over 30-min steps limits it.**
- Each snowfall step re-anchors `int_snow` from the current f, so only the **last snowfall step's** `newsnow` remains double-counted.
- Effects are therefore larger for intense snowfall in a single step, and for longer model time steps.
- Correction to the v2 design note: §2.2 of `fsca_nn_elm_design.md` (v2) used whole-storm amounts in a single step and attributed the full post-storm drop to the double add. That overstated it. Much of the sharp drop at n_melt < 1 is the steep SL12 curve itself, as the "fixed" curves in the figure show.

**Synthetic melt season** (`intsnow_sim.py`):
- Setup: ELM update order at 30-min steps; W₀ = 400 mm; daytime melt rising through the season; storms of 15, 10, 20 and 8 mm, each spread over six 30-min steps; melt prescribed, so there is no albedo feedback.

| n_melt (σ_topo) | Mean f, as coded | Mean f, without extra +S | Max \|Δf\| |
|---|---|---|---|
| 0.5 (400 m) | 0.290 | 0.294 | 0.104 |
| 2 (100 m) | 0.503 | 0.504 | 0.005 |
| 10 (≤ 20 m) | 0.571 | 0.571 | 0.003 |

Per storm, at n_melt = 0.5, the first melt-triggered evaluation gives (as coded / fixed):
- 0.767 / 0.863
- 0.755 / 0.802
- 0.719 / 0.824
- 0.659 / 0.685

The offset decays to about 0.01–0.03 by the next afternoon and persists until the next storm.

![fSCA with and without the double add]({{artifact:8e118a4b-fa4c-4bd3-af3a-5bf0e193a8ef}})

What the figure shows: the effect is a systematic negative bias of a few hundredths in rugged terrain, with brief excursions of about 0.1 after storms. It is negligible where n_melt ≥ 2. In a coupled run the lower f would also feed back on albedo and melt, which this offline replay does not include.

---

## 5. Options

| Option | Change | Pros | Cons |
|---|---|---|---|
| A. Keep as is | none | BFB with current ELM; NN training replays the same bookkeeping | The NN learns partly to undo a code artifact (largest where n_melt < 1, which is exactly the mountain cells it targets). Its corrections then stop being valid if ELM is ever fixed |
| B. Fix in ELM behind a flag, and train with the fix | Guard l.637: `if (.not. int_snow_fix) int_snow(c) = int_snow(c) + newsnow(c)`. Namelist `int_snow_fix`, default `.false.` | Clean SL12 prior. The NN's corrections stay interpretable. The BFB default is preserved | Needs agreement from E3SM land developers. Also requires a new "SL12-fixed" baseline run |
| C. Train on both | Two replays in training; report both baselines | Quantifies how much NN skill is just the artifact removal | Doubles evaluation effort (training cost is small, about 2.4 h per model) |
| D. Also address rain/dew additions and add an `int_snow_max` | `SnowHydrologyMod` l.459; port CTSM's `int_snow_max` | Further consistency with "maximum accumulated SWE" | A broader change, and further from the plain SL12 baseline |

**Recommendation.**
- Propose **B** to the E3SM land team, with **C** as the evaluation design: report SL12 as coded, SL12 fixed, and NN-on-fixed-SL12.
- Then the NN is credited only for what it adds beyond removing the artifact.
- If the team prefers no code change, use **A**. The training code already replays ELM's bookkeeping exactly, including the double add, so the NN stays consistent with what runs online.

In the proposed ratio-form update, f ← f·[F(W)/F(W_old)]^b, the double add still shifts both terms through `int_snow`. The effect is smaller than with ELM's direct `f = F(W/int_snow)`, because f is not snapped back onto the curve.

## 6. Questions for the E3SM land developers

1. Is the final `int_snow += newsnow` after the curve-consistent reset intentional (CanopyHydrologyMod l.637)? CTSM carries the same line with a 2019 note of uncertainty from S. Swenson and B. Sacks.
2. Should rain and dew on the snow-covered fraction increase `int_snow` (SnowHydrologyMod l.459)?
3. Should ELM adopt CTSM's `int_snow_max` limit on the depletion denominator (CLM5 default 2000 mm per CTSM #748)?
4. Is a namelist-guarded fix (default off, BFB) acceptable for experiments such as the NN-fSCA work?
5. The melt-compaction term (`fsno_melt`) uses the same `int_snow`. Should any fix also be checked against the compaction pathology reported in E3SM #2546?

## 7. How the sources were found

- **GitHub search:** `int_snow`, `newsnow double`, `double-adding`, `int_snow newsnow` and `int_snow_max`, in issues, PRs and commits of `ESCOMP/CTSM` and `E3SM-Project/E3SM`.
- **Commit history** of CTSM `SnowHydrologyMod.F90` (July–August 2019) and `SnowCoverFractionSwensonLawrence2012Mod.F90`.
- **Raw source** of the current ELM and CTSM files.
- **The CLM5 technical note**, Snow Hydrology chapter, from the CTSM repository.
- **Not checked:** E3SM/CESM mailing lists and forums, and the SL12 paper's full text.
