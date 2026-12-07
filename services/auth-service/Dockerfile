FROM eclipse-temurin:25-jdk-alpine AS build
WORKDIR /src
COPY .mvn .mvn
COPY mvnw pom.xml ./
RUN ./mvnw -q -B dependency:go-offline
COPY src src
RUN ./mvnw -q -B package -DskipTests && cp target/auth-service-*.jar /app.jar

# A Java runtime holding only the modules the application uses (jdeps), about a third of a full JRE,
# and the application unpacked into its jar plus lib/ (the stable classpath layout the AOT cache needs).
FROM eclipse-temurin:25-jdk-alpine AS runtime
COPY --from=build /app.jar /app.jar
RUN java -Djarmode=tools -jar /app.jar extract --destination /app \
 && mods=$(jdeps --ignore-missing-deps -q --recursive --multi-release 25 --print-module-deps \
           --class-path '/app/lib/*' /app/app.jar) \
 && jlink --add-modules "$mods,jdk.crypto.ec,jdk.localedata,jdk.naming.dns,jdk.management" \
          --include-locales=en --strip-debug --no-man-pages --no-header-files --compress=zip-6 \
          --generate-cds-archive --output /jre

FROM alpine:3.24
RUN addgroup -S app && adduser -S -G app -u 10001 app \
    && mkdir -p /var/lib/auth && chown app:app /var/lib/auth
COPY --from=runtime /jre /opt/jre
COPY --from=runtime /app /app
# AOT cache (Java 25, Project Leyden — JEP 483/514/515): a training start (it stops once the context
# is refreshed, before anything touches the database) records the classes Spring loads and links, plus
# their method profiles; every real start maps them in and skips loading, linking and re-profiling.
# Measured on Temurin 25 (median full start-to-ready, bench/auth-startup.sh): ~3.85 s with the
# JDK-module CDS alone falls to ~2.60 s — a little faster than the pre-25 AppCDS archive (~2.75 s) and
# with better warm-up, for ~18 MB more cache. The cache is read-only and shared by every JVM on the host.
RUN cd /tmp && OIDC_CLIENT_SECRET=training-only-xxxxxxxxxxxxxxxxxxxxxxxxxx GATEWAY_SECRET=training-only-xxxxxxxxxxxxxxxxxxxxxxxxxxxx \
    AUTH_SIGNING_KEY_PATH=/tmp/training-key.json \
    /opt/jre/bin/java -XX:AOTCacheOutput=/app/app.aot -Dspring.context.exit=onRefresh \
      -Dspring.flyway.enabled=false -Dlogging.level.root=warn -jar /app/app.jar \
 && rm -f /tmp/training-key.json && test -s /app/app.aot
USER app
# The signing key lives on a volume so restarts keep issued tokens valid.
ENV AUTH_SIGNING_KEY_PATH=/var/lib/auth/signing-key.json
VOLUME /var/lib/auth
EXPOSE 8081
# Heap: 75% of the container's memory, so a bigger instance needs no flag. The JVM picks its
# garbage collector from the CPUs and memory it sees (Serial on small containers, G1 on larger).
ENTRYPOINT ["/opt/jre/bin/java", "-XX:AOTCache=/app/app.aot", "-XX:MaxRAMPercentage=75", \
            "-XX:+ExitOnOutOfMemoryError", "-jar", "/app/app.jar"]
