#!/usr/bin/env bash
# Measure auth-service cold start-to-ready on the JDK that runs this script, for three runtime caches:
#
#   plain   - the jlink custom runtime's default CDS archive only (JDK modules)
#   appcds  - plain + an application class-data archive (-XX:ArchiveClassesAtExit, the pre-25 approach)
#   aot     - plain + a Java 25 AOT cache (-XX:AOTCacheOutput/-XX:AOTCache: AOT-linked classes + method
#             profiles; supersedes AppCDS). Skipped automatically if the JDK is older than 25.
#
# It builds the jar, jlinks the same runtime the Dockerfile does, trains each cache, then times full
# start-to-ready ("Started AuthApplication in N seconds") several times against a local PostgreSQL,
# dropping the first run of each variant as warm-up and reporting the median and minimum.
#
#   RUNS=6 PGHOST=localhost ./bench/auth-startup.sh
#
# Needs: this JDK (java/jdeps/jlink on PATH), a reachable PostgreSQL, and network for the Maven build.
set -euo pipefail
cd "$(dirname "$0")/.."/services/auth-service

RUNS=${RUNS:-6}                      # runs per variant; the first is discarded as warm-up
START_TIMEOUT=${START_TIMEOUT:-120}  # seconds to wait for the "Started" line
PGHOST=${PGHOST:-localhost}
PGPORT=${PGPORT:-5432}
PGDB=${PGDB:-auth}
PGUSER=${PGUSER:-auth}
PGPASS=${PGPASS:-benchpw}

say() { printf '%s\n' "$*"; }
jver=$(java -version 2>&1 | head -1)
say "JDK: $jver"
major=$(java -version 2>&1 | sed -n '1s/.*version "\([0-9]*\).*/\1/p')

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

say "== build jar =="
./mvnw -q -B -DskipTests package
jar=$(ls target/auth-service-*.jar | head -1)
cp "$jar" "$work/app.jar"          # named app.jar so `extract` yields app/app.jar, as the Dockerfile does
cd "$work"

say "== jlink custom runtime (same flags as the Dockerfile) =="
java -Djarmode=tools -jar app.jar extract --destination app
mods=$(jdeps --ignore-missing-deps -q --recursive --multi-release "${major:-25}" --print-module-deps \
        --class-path 'app/lib/*' app/app.jar)
jlink --add-modules "$mods,jdk.crypto.ec,jdk.localedata,jdk.naming.dns,jdk.management" \
      --include-locales=en --strip-debug --no-man-pages --no-header-files --compress=zip-6 \
      --generate-cds-archive --output jre
JAVA=jre/bin/java
say "   jre size: $(du -sh jre | cut -f1)"

# App env. Training exits at context refresh and needs no database; measured runs start fully and do.
export POSTGRES_HOST="$PGHOST" POSTGRES_PORT="$PGPORT" POSTGRES_DB="$PGDB" \
       AUTH_DB_USER="$PGUSER" AUTH_DB_PASSWORD="$PGPASS" \
       OIDC_CLIENT_SECRET="bench-only-0123456789abcdef0123456789abcdef" \
       GATEWAY_SECRET="bench-only-0123456789abcdef0123456789abcdef" \
       AUTH_SIGNING_KEY_PATH="$work/signing-key.json" \
       LOG_LEVEL=info
train="-Dspring.context.exit=onRefresh -Dspring.flyway.enabled=false -Dlogging.level.root=warn"

say "== train caches =="
"$JAVA" -XX:ArchiveClassesAtExit=app/app.jsa $train -jar app/app.jar >/dev/null 2>&1 \
  && say "   AppCDS archive: $(du -sh app/app.jsa | cut -f1)" || say "   AppCDS training FAILED"
if [ "${major:-0}" -ge 25 ]; then
  if "$JAVA" -XX:AOTCacheOutput=app/app.aot $train -jar app/app.jar >aot-train.log 2>&1; then
    say "   AOT cache: $(du -sh app/app.aot | cut -f1)"
  else
    say "   AOT training FAILED (see below):"; tail -5 aot-train.log; AOT_OK=no
  fi
else
  say "   AOT cache: skipped (JDK < 25)"; AOT_OK=skip
fi

median() { printf '%s\n' "$@" | sort -n | awk '{a[NR]=$1} END{if(NR==0){print "n/a";exit} m=(NR%2)?a[(NR+1)/2]:(a[NR/2]+a[NR/2+1])/2; printf "%.3f", m}'; }
minimum() { printf '%s\n' "$@" | sort -n | head -1; }

measure() { # label, extra java flags...
  local label="$1"; shift
  local -a t=()
  for i in $(seq 1 "$RUNS"); do
    rm -f "$AUTH_SIGNING_KEY_PATH"
    : >run.log
    "$JAVA" "$@" -XX:MaxRAMPercentage=75 -XX:+ExitOnOutOfMemoryError -jar app/app.jar >run.log 2>&1 &
    local pid=$! secs="" waited=0
    while [ "$waited" -lt "$((START_TIMEOUT*4))" ]; do
      if grep -q "Started AuthApplication in" run.log; then
        secs=$(grep -o "Started AuthApplication in [0-9.]*" run.log | head -1 | grep -o "[0-9.]*$"); break
      fi
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.25; waited=$((waited+1))
    done
    kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
    if [ -n "$secs" ]; then
      [ "$i" -gt 1 ] && t+=("$secs")      # drop run 1 (warm-up)
      printf '   %-26s run %d: %ss%s\n' "$label" "$i" "$secs" "$([ "$i" = 1 ] && echo '  (warm-up, dropped)')"
    else
      printf '   %-26s run %d: no "Started" line within %ss\n' "$label" "$i" "$START_TIMEOUT"
      tail -3 run.log | sed 's/^/        /'
    fi
  done
  if [ "${#t[@]}" -gt 0 ]; then
    printf 'RESULT %-22s median %ss   min %ss   (n=%d)\n' "$label" "$(median "${t[@]}")" "$(minimum "${t[@]}")" "${#t[@]}"
  else
    printf 'RESULT %-22s no successful runs\n' "$label"
  fi
}

say "== measure full start-to-ready (median of $((RUNS-1)) after warm-up) =="
measure "plain (JDK-module CDS)"
measure "appcds" -XX:SharedArchiveFile=app/app.jsa
if [ "${AOT_OK:-yes}" = "yes" ]; then
  measure "aot (Java 25)" -XX:AOTCache=app/app.aot
fi
say "== done =="
