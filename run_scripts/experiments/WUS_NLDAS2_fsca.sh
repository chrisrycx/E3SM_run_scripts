#!/bin/bash
# Production fSCA experiment: ELM over the Western US (WUS, 0.125 deg, 21872 land
# cells), forced with NLDAS2, for a range of water years, with one case per
# snow_fsca_param scheme. ELM is built once; the other schemes are clones of that
# build (create_clone --keepexe), so every scheme runs the same executable. Each
# case is submitted as its own chain of batch jobs.
#
# Usage: ./WUS_NLDAS2_fsca.sh [options] START_WY END_WY FSCA [FSCA ...]
#   START_WY END_WY  water years, inclusive. NLDAS2 (1980-2018) allows WY 1981-2018.
#                    The run is 1 Oct (START_WY-1) to 1 Oct END_WY 00:00 (no-leap
#                    calendar: 365 days per year), so every winter is complete.
#   FSCA             snow_fsca_param values, checked against the valid_values in
#                    $E3SM_ROOT's namelist_definition.xml (fsca branch, 541d09ebfa:
#                    SL12 SL12_legacy NY07 AR25 Helbig21 CZ26 GFDL)
# Options:
#   -n NTASKS     MPI tasks (default 1024 = 8 pm-cpu nodes). Fixed at build time.
#   -c YEARS      maximum simulated years per batch job (default 5). See "Job chain".
#   -w HH:MM:SS   wallclock per job (default: 1 h per simulated year + 1 h, max 48 h)
#   -i FILE       finidat: initial conditions (an ELM restart, e.g. from a spin-up).
#                 Default: cold start.
#   -x LINES      extra user_nl_elm lines for every case, e.g. -x "snow_shape = 'spheroid'"
#   -e FILE       machine env file (default ../config/${MACHINE_ENV:-pm-cpu}.env)
#   -o            overwrite: delete and redo requested cases that exist but aren't
#                 queued or running. Never applies to the case that holds the build.
#   -k            keep the existing build even if E3SM_ROOT has moved to another commit
#   -d            allow building from an E3SM_ROOT with uncommitted changes
#   -S            set up (and build) the cases but don't submit them
#   -l            list the status of this experiment's cases and exit
#   -h            show this help
#
# Example (38 water years, 5 schemes):
#   ./WUS_NLDAS2_fsca.sh 1981 2018 SL12 NY07 AR25 CZ26 GFDL
# makes WUS_NLDAS2_1981_2018_SL12, ..._NY07, ... in $OUTPUT_ROOT.
#
# Run it on a login node: the build (~20 min) runs in the foreground, then each case
# goes to the regular queue. Rerunning it is safe: existing cases are skipped (and
# their status shown), so to add a scheme later, rerun with that scheme only.
#
# Case layout (the same for every case):
#   $OUTPUT_ROOT/<case>/            case scripts, CaseStatus, user_nl_elm, E3SM_COMMIT.txt
#   $OUTPUT_ROOT/<case>/run/        logs, history (*.elm.h0.* daily, *.elm.h1.* monthly), restarts
#   $OUTPUT_ROOT/<case>/bld/        only in the build case (the first scheme built for this
#                                   year range). The clones run its executable: don't delete
#                                   or rebuild it while they are needed.
#
# Job chain: a 38-year run takes ~25 h of compute (~40 min per simulated year on 1024
# tasks, from the 5-day WUS test: 6.6 s per simulated day), so each case is split into
# chunks of at most -c years. Each job runs one chunk, writes a restart, and resubmits
# itself (RESUBMIT; CIME sets CONTINUE_RUN=TRUE for the next job, see
# cime/CIME/case/case_submit.py). Chunks are a whole number of months that divide the run
# exactly, so the last job ends on 1 Oct END_WY (e.g. 38 years with -c 5: 8 jobs of 57
# months). A failed job stops the chain; fix the cause, then in the case directory
# run ./case.submit, which continues from the last restart.
#
# Cold start: soil moisture and temperature start from arbitrary values. They take
# several years to settle, so leave the first years out of the analysis, or spin up
# once and pass the restart with -i.
#
# Output size: ~0.7 GB of daily history per simulated year per case (estimated from
# the WY2012 run), so ~27 GB per case for 38 years, plus one restart file per chunk.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() { sed -n '2,/^set -euo/{/^set -euo/d;s/^# \{0,1\}//;p}' "${BASH_SOURCE[0]}"; }

# --- Options ------------------------------------------------------------------
NTASKS=1024
CHUNK_YEARS=5
WALLCLOCK=""
FINIDAT=""
EXTRA_NML=""
ENV_FILE="$SCRIPT_DIR/../config/${MACHINE_ENV:-pm-cpu}.env"
OVERWRITE=0; KEEP_BUILD=0; ALLOW_DIRTY=0; NO_SUBMIT=0; LIST_ONLY=0

while getopts "n:c:w:i:x:e:okdSlh" opt; do
    case $opt in
        n) NTASKS=$OPTARG ;;
        c) CHUNK_YEARS=$OPTARG ;;
        w) WALLCLOCK=$OPTARG ;;
        i) FINIDAT=$OPTARG ;;
        x) EXTRA_NML=$OPTARG ;;
        e) ENV_FILE=$OPTARG ;;
        o) OVERWRITE=1 ;;
        k) KEEP_BUILD=1 ;;
        d) ALLOW_DIRTY=1 ;;
        S) NO_SUBMIT=1 ;;
        l) LIST_ONLY=1 ;;
        h) usage; exit 0 ;;
        *) usage >&2; exit 1 ;;
    esac
done
shift $((OPTIND - 1))

die() { echo "ERROR: $*" >&2; exit 1; }

if (( LIST_ONLY )); then
    (( $# >= 2 )) || die "usage: $0 -l START_WY END_WY"
else
    (( $# >= 3 )) || { usage >&2; exit 1; }
fi
START_WY=$1; END_WY=$2; shift 2
FSCAS=("$@")

[ -f "$ENV_FILE" ] || die "env file not found: $ENV_FILE"
set -a; source "$ENV_FILE"; set +a
: "${E3SM_ROOT:?must be set in $ENV_FILE}"
: "${DATA_ROOT:?must be set in $ENV_FILE}"
: "${OUTPUT_ROOT:?must be set in $ENV_FILE}"
MACH=${MACH:-pm-cpu}
COMPILER=${COMPILER:-gnu}
PROJECT=${PROJECT:-m4986}

# --- Experiment ---------------------------------------------------------------
REGION=WUS
FORCING=NLDAS2
PREFIX="${REGION}_${FORCING}_${START_WY}_${END_WY}"   # case = ${PREFIX}_<FSCA>

for y in "$START_WY" "$END_WY"; do
    [[ "$y" =~ ^[0-9]{4}$ ]] && (( y >= 1981 && y <= 2018 )) \
        || die "water years must be 1981-2018 (NLDAS2 covers 1980-2018), got: $y"
done
(( START_WY <= END_WY )) || die "START_WY ($START_WY) is after END_WY ($END_WY)"

# --- Status helpers -----------------------------------------------------------
# Batch jobs are named run.<case> (CIME); this also catches the chain's next job
in_queue() {
    squeue -h -u "$USER" -o '%j' 2>/dev/null | grep -qx "run\.$1"
}

# none | built | queued/running | done | failed | partial (chain stopped early)
case_status() {
    local name=$1 dir=$OUTPUT_ROOT/$1 last resub
    [ -f "$dir/CaseStatus" ] || { echo none; return; }
    if in_queue "$name"; then echo "queued/running"; return; fi
    last=$(grep -E "case\.run (starting|success|error)" "$dir/CaseStatus" | tail -1 || true)
    case "$last" in
        *"case.run error"*)    echo failed ;;
        *"case.run starting"*) echo failed ;;   # started, not in the queue, never finished
        *"case.run success"*)
            resub=$(cd "$dir" && ./xmlquery --value RESUBMIT 2>/dev/null || echo "?")
            if [ "$resub" = 0 ]; then echo done; else echo "partial (RESUBMIT=$resub left)"; fi ;;
        *) if grep -q "case.build success" "$dir/CaseStatus" 2>/dev/null \
               || [ -f "$dir/fsca_clone.txt" ]; then echo built; else echo none; fi ;;
    esac
}

if (( LIST_ONLY )); then
    module load python/3.13
    echo "Cases ${PREFIX}_* in $OUTPUT_ROOT:"
    found=0
    for d in "$OUTPUT_ROOT/${PREFIX}_"*/; do
        [ -f "$d/CaseStatus" ] || continue
        name=$(basename "$d"); found=1
        printf '  %-40s %s\n' "$name" "$(case_status "$name")"
    done
    (( found )) || echo "  (none)"
    exit 0
fi

# --- Check the FSCA list against this E3SM's namelist definition ---------------
NML_DEF=$E3SM_ROOT/components/elm/bld/namelist_files/namelist_definition.xml
VALID_FSCA=$(grep -A1 'id="snow_fsca_param"' "$NML_DEF" \
    | sed -n 's/.*valid_values="\([^"]*\)".*/\1/p' | tr ',' ' ')
[ -n "$VALID_FSCA" ] || die "snow_fsca_param isn't in $NML_DEF (E3SM_ROOT needs the fsca branch)"
declare -A seen=()
for f in "${FSCAS[@]}"; do
    [[ " $VALID_FSCA " == *" $f "* ]] || die "unknown FSCA '$f'; valid here: $VALID_FSCA"
    [ -z "${seen[$f]:-}" ] || die "FSCA '$f' given twice"
    seen[$f]=1
done
[[ " ${FSCAS[*]} " == *" Helbig21 "* ]] && \
    echo "WARNING: the namelist definition says Helbig21 is currently disabled." >&2

# --- Other inputs -------------------------------------------------------------
LAND_CELLS=21872   # land cells (mask = 1) in the WUS domain file
[[ "$NTASKS" =~ ^[0-9]+$ ]] && (( NTASKS >= 1 && NTASKS <= LAND_CELLS )) \
    || die "NTASKS must be 1-$LAND_CELLS (ELM needs at least one land cell per task), got: $NTASKS"
[[ "$CHUNK_YEARS" =~ ^[0-9]+$ ]] && (( CHUNK_YEARS >= 1 )) \
    || die "-c must be a positive number of years, got: $CHUNK_YEARS"
[ -z "$FINIDAT" ] || [ -f "$FINIDAT" ] || die "finidat file not found: $FINIDAT"

# --- Run length and job chain -------------------------------------------------
NYEARS=$(( END_WY - START_WY + 1 ))
YEAR_START=$(( START_WY - 1 ))     # run starts 1 Oct of the year before START_WY
YEAR_END=$END_WY                   # last forcing year DATM needs
TOTAL_MONTHS=$(( 12 * NYEARS ))
# Fewest jobs with at most CHUNK_YEARS each, such that equal month-chunks fit exactly
NJOBS=$(( (NYEARS + CHUNK_YEARS - 1) / CHUNK_YEARS ))
while (( TOTAL_MONTHS % NJOBS )); do NJOBS=$(( NJOBS + 1 )); done
CHUNK_MONTHS=$(( TOTAL_MONTHS / NJOBS ))
RESUBMIT=$(( NJOBS - 1 ))
if [ -z "$WALLCLOCK" ]; then
    hours=$(( (CHUNK_MONTHS + 11) / 12 + 1 ))
    (( hours > 48 )) && hours=48   # regular QOS limit on pm-cpu
    WALLCLOCK=$(printf '%02d:00:00' "$hours")
fi
[[ "$WALLCLOCK" =~ ^[0-9]{1,2}:[0-9]{2}:[0-9]{2}$ ]] || die "-w must be HH:MM:SS, got: $WALLCLOCK"

# --- Site input data ----------------------------------------------------------
# From Enrico's WUS_surface_data_FSCA/ (see ezdemo/run_WUS_fsca.sh); same as
# testing/WUS_NLDAS2_WY20XX.sh. 0.125 deg, 235-256E, 32-50N, inside the NLDAS2 domain.
domainPath=$DATA_ROOT/WUS/
domainFile=domain_WUS_0125_c260113_areafix.nc   # area fixed to radian^2 (orig. had deg^2)
surfdataFile=surfdata_WUS_0125_c260113_merged.nc
for f in "$domainPath$domainFile" "$domainPath$surfdataFile"; do
    [ -f "$f" ] || die "input file not found: $f"
done

# --- History output -----------------------------------------------------------
# Tape 1 (h0): daily, 365 per file. Tape 2 (h1): monthly means, 12 per file.
# The run starts 1 Oct, so each file is one water year, named by its start date
# (<case>.elm.h0.1980-10-01-00000.nc, ...). Job boundaries don't split files: ELM
# saves the open file's name in the restart and the next job appends to it
# (components/elm/src/main/histFileMod.F90, "If history file is not full, open it").
SNOW_FIELDS="'FSNO','FSNO_EFF','H2OSNO','SNOWDP','SNOW_DEPTH','QSNOMELT','SNORDSL','SNOTTOPL'"
MET_FIELDS="'SNOW','RAIN','TSA','FSDS','FSR','FSA','FSH','EFLX_LH_TOT','QRUNOFF','TG'"
HIST_FIELDS="${SNOW_FIELDS},${MET_FIELDS}"

fsca_nml() { if [[ "$1" =~ ^[0-9]+$ ]]; then echo "$1"; else echo "'$1'"; fi; }

module load python/3.13

# --- E3SM source version ------------------------------------------------------
HEAD_COMMIT=$(git -C "$E3SM_ROOT" rev-parse HEAD)
E3SM_BRANCH=$(git -C "$E3SM_ROOT" branch --show-current)
DIRTY=0
[ -z "$(git -C "$E3SM_ROOT" status --porcelain --untracked-files=no)" ] || DIRTY=1

# --- Find or pick the build case ----------------------------------------------
# Any case of this year range with its own successful build (clones have no bld/).
BUILD_CASE=""
for d in "$OUTPUT_ROOT/${PREFIX}_"*/; do
    [ -d "$d/bld" ] && grep -q "case.build success" "$d/CaseStatus" 2>/dev/null || continue
    BUILD_CASE=$(basename "$d"); break
done

if [ -n "$BUILD_CASE" ]; then
    build_dir=$OUTPUT_ROOT/$BUILD_CASE
    build_commit=$(sed -n 's/^commit: //p' "$build_dir/E3SM_COMMIT.txt" | head -1)
    build_ntasks=$(cd "$build_dir" && ./xmlquery --value NTASKS_LND)
    echo "Using the existing build in $BUILD_CASE (commit ${build_commit:0:10}, NTASKS $build_ntasks)"
    if [ "${build_commit%-dirty}" != "$HEAD_COMMIT" ] && (( ! KEEP_BUILD )); then
        die "$BUILD_CASE was built from ${build_commit:0:10}, but E3SM_ROOT is at ${HEAD_COMMIT:0:10}.
       Every scheme in an experiment must use the same build. Either use the old build
       for new schemes (-k), or move the old ${PREFIX}_* cases away to build the new code."
    fi
    (( build_ntasks == NTASKS )) || \
        die "$BUILD_CASE was built with NTASKS=$build_ntasks; -n $NTASKS needs a new build"
else
    (( DIRTY == 0 || ALLOW_DIRTY )) || die "$E3SM_ROOT has uncommitted changes. Commit them
       (a production run should be reproducible from a commit) or pass -d."
    # Build with the first requested scheme that doesn't exist yet
    for f in "${FSCAS[@]}"; do
        [ -e "$OUTPUT_ROOT/${PREFIX}_$f" ] || { BUILD_CASE="${PREFIX}_$f"; break; }
    done
    [ -n "$BUILD_CASE" ] || die "all requested cases exist but none has a build; delete them first"
fi

echo
echo "Experiment ${PREFIX}: WY $START_WY-$END_WY ($NYEARS years, ${YEAR_START}-10-01 to ${END_WY}-10-01)"
echo "  schemes:   ${FSCAS[*]}"
echo "  build:     $BUILD_CASE"
echo "  job chain: $NJOBS jobs of $CHUNK_MONTHS months, wallclock $WALLCLOCK, $NTASKS tasks"
echo "  finidat:   ${FINIDAT:-(cold start)}"
echo

# Run a command; on failure, report it and leave the subshell it runs in
must() { "$@" || { echo "FAILED: $* (in $PWD)" >&2; exit 1; }; }

# --- Settings shared by every case (run-time only, so they also apply to clones) ---
# Also resets CONTINUE_RUN/RESUBMIT, which a clone copies from its source case's
# current state (a source case that has already run has CONTINUE_RUN=TRUE).
set_run_control() {
    must ./xmlchange RUN_STARTDATE="${YEAR_START}-10-01",START_TOD=0
    must ./xmlchange STOP_OPTION=nmonths,STOP_N=$CHUNK_MONTHS
    must ./xmlchange REST_OPTION=nmonths,REST_N=$CHUNK_MONTHS
    must ./xmlchange CONTINUE_RUN=FALSE,RESUBMIT=$RESUBMIT
    must ./xmlchange JOB_QUEUE=regular,JOB_WALLCLOCK_TIME="$WALLCLOCK"
    must ./xmlchange DOUT_S=FALSE   # keep everything in run/, no short-term archive
    # Forcing: model year Y uses forcing year Y
    must ./xmlchange DATM_MODE=CLMNLDAS2
    must ./xmlchange DATM_CLMNCEP_YR_START=$YEAR_START,DATM_CLMNCEP_YR_END=$YEAR_END
    must ./xmlchange DATM_CLMNCEP_YR_ALIGN=$YEAR_START
}

write_user_nl_elm() {   # $1 = FSCA
    cat > user_nl_elm <<EOF
fsurdat           = '${domainPath}${surfdataFile}'
hist_empty_htapes = .true.
hist_fincl1       = ${HIST_FIELDS}
hist_fincl2       = ${HIST_FIELDS}
hist_mfilt        = 365, 12
hist_nhtfrq       = -24, 0
use_snicar_ad     = .true.
use_top_solar_rad = .false.
snow_fsca_param   = $(fsca_nml "$1")
EOF
    [ -z "$FINIDAT" ] || echo "finidat           = '${FINIDAT}'" >> user_nl_elm
    [ -z "$EXTRA_NML" ] || printf '%s\n' "$EXTRA_NML" >> user_nl_elm
}

write_settings() {   # $1 = FSCA; appended to E3SM_COMMIT.txt
    echo "experiment: $PREFIX"
    echo "FSCA: $1"
    echo "water years: $START_WY-$END_WY (${YEAR_START}-10-01 to ${END_WY}-10-01)"
    echo "job chain: $NJOBS x $CHUNK_MONTHS months, wallclock $WALLCLOCK"
    echo "NTASKS: $NTASKS"
    echo "FINIDAT: ${FINIDAT:-(cold start)}"
    echo "EXTRA_NML: ${EXTRA_NML:-(none)}"
    echo "date: $(date -Iseconds)"
}

# --- Build case ---------------------------------------------------------------
NEW_CASES=()   # set up now, to submit at the end
if [ ! -d "$OUTPUT_ROOT/$BUILD_CASE" ]; then
    build_fsca=${BUILD_CASE#${PREFIX}_}
    build_dir=$OUTPUT_ROOT/$BUILD_CASE
    COMMIT=$HEAD_COMMIT; (( DIRTY )) && COMMIT="${COMMIT}-dirty"
    echo "=== Creating and building $BUILD_CASE from E3SM ${COMMIT:0:10} (${E3SM_BRANCH:-detached HEAD})"
    (
        cd "$E3SM_ROOT/cime/scripts"
        # The case directory holds the case scripts, with bld/ and run/ inside it
        must ./create_newcase --compset IELMBC --res ELM_USRDAT --case "$build_dir" \
            --output-root "$OUTPUT_ROOT" --compiler "$COMPILER" --mach "$MACH" --project "$PROJECT"
        cd "$build_dir"
        must ./xmlchange NTASKS=$NTASKS   # all components share the same tasks
        must ./xmlchange LND_DOMAIN_FILE="$domainFile",ATM_DOMAIN_FILE="$domainFile"
        must ./xmlchange LND_DOMAIN_PATH="$domainPath",ATM_DOMAIN_PATH="$domainPath"
        set_run_control
        write_user_nl_elm "$build_fsca"
        must ./case.setup
        must ./preview_namelists   # fails early on invalid namelist options
        {
            echo "commit: $COMMIT"
            echo "branch: ${E3SM_BRANCH:-detached HEAD}"
            echo "E3SM_ROOT: $E3SM_ROOT"
            write_settings "$build_fsca"
            echo; echo "# git log -1"
            git -C "$E3SM_ROOT" log -1 --format='%H %an %ad%n    %s'
            echo; echo "# git status --short (empty = clean)"
            git -C "$E3SM_ROOT" status --short
            echo; echo "# git submodule status"
            git -C "$E3SM_ROOT" submodule status
        } > E3SM_COMMIT.txt
        must ./case.build
    ) || die "build of $BUILD_CASE failed; no cases submitted. See the output above
       and $build_dir/bld/*.bldlog.*"
    NEW_CASES+=("$BUILD_CASE")
fi

# --- One clone per remaining scheme -------------------------------------------
build_dir=$OUTPUT_ROOT/$BUILD_CASE
skipped=(); failed=()
for f in "${FSCAS[@]}"; do
    name="${PREFIX}_$f"
    dir=$OUTPUT_ROOT/$name
    [ "$name" = "$BUILD_CASE" ] && continue   # built above, or already existed

    if [ -e "$dir" ]; then
        status=$(case_status "$name")
        if (( OVERWRITE )) && [ "$status" != "queued/running" ]; then
            echo "=== $name exists ($status); deleting it (-o)"
            rm -rf "$dir"
        else
            echo "=== $name exists ($status); skipping"
            skipped+=("$name"); continue
        fi
    fi

    echo "=== Cloning $name from $BUILD_CASE"
    if (
        must "$E3SM_ROOT/cime/scripts/create_clone" --clone "$build_dir" --case "$dir" \
            --keepexe --cime-output-root "$OUTPUT_ROOT"
        cd "$dir"
        must ./xmlchange RUNDIR="$dir/run"
        set_run_control
        write_user_nl_elm "$f"
        must ./case.setup
        must ./preview_namelists
        {
            write_settings "$f"
            echo; echo "# clone (create_clone --keepexe, no rebuild)"
            echo "executable from: $BUILD_CASE"
            echo "EXEROOT: $(./xmlquery --value EXEROOT)"
            echo; echo "# build case record ($BUILD_CASE/E3SM_COMMIT.txt)"
            cat "$build_dir/E3SM_COMMIT.txt"
        } > E3SM_COMMIT.txt
        echo "$BUILD_CASE" > fsca_clone.txt
    ); then
        NEW_CASES+=("$name")
    else
        failed+=("$name")
    fi
done

# The build case is also a requested scheme; report it if it already existed
if [[ " ${NEW_CASES[*]} " != *" $BUILD_CASE "* ]] && [[ " ${FSCAS[*]} " == *" ${BUILD_CASE#${PREFIX}_} "* ]]; then
    echo "=== $BUILD_CASE exists ($(case_status "$BUILD_CASE")); skipping"
    skipped+=("$BUILD_CASE")
fi

# --- Submit -------------------------------------------------------------------
submitted=()
if (( NO_SUBMIT )); then
    echo; echo "Not submitting (-S). To submit a case: cd $OUTPUT_ROOT/<case> && ./case.submit"
else
    for name in "${NEW_CASES[@]}"; do
        echo "=== Submitting $name"
        if (cd "$OUTPUT_ROOT/$name" && ./case.submit); then
            submitted+=("$name")
        else
            failed+=("$name")
        fi
    done
fi

# --- Summary ------------------------------------------------------------------
echo
echo "Experiment $PREFIX (build: $BUILD_CASE)"
echo "  set up now:      ${NEW_CASES[*]:-}"
echo "  submitted:       ${submitted[*]:-}"
echo "  existing, kept:  ${skipped[*]:-}"
echo "  failed:          ${failed[*]:-}"
echo "Status: $0 -l $START_WY $END_WY    (jobs: squeue -u \$USER)"
echo "Output: $OUTPUT_ROOT/${PREFIX}_<FSCA>/run/*.elm.h0.*.nc (daily), *.elm.h1.*.nc (monthly)"
(( ${#failed[@]} == 0 ))
