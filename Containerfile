ARG JAVA_VERSION=25
ARG UBUNTU_CODENAME=resolute
ARG JENA_VERSION=6.2.0
ARG FUSEKI_SHA1=d3490295a2b95677c1227d25bca8564d40f993a7


# Internal, passed between stages.
## Fuseki
ARG FUSEKI_DIR=/fuseki
ARG FUSEKI_JAR=jena-fuseki-server-${JENA_VERSION}.jar


# Multi-platform builds: stages based on build-jre run once, natively, on the build machine, since their output (JAR, TDB2 database, Lucene and spatial indexes) is the same on every platform. Only the final image is built for each target platform.

## ---- Stage: Java runtime (Temurin JRE on Ubuntu), for the target platform
FROM eclipse-temurin:${JAVA_VERSION}-jre-${UBUNTU_CODENAME} AS jre

## ---- Stage: Java runtime, for the build platform
FROM --platform=$BUILDPLATFORM eclipse-temurin:${JAVA_VERSION}-jre-${UBUNTU_CODENAME} AS build-jre


## ---- Stage: download Fuseki JAR
FROM build-jre AS fuseki-download

ARG JENA_VERSION
ARG FUSEKI_DIR
ARG FUSEKI_SHA1
ARG FUSEKI_JAR
ARG REPO=https://repo1.maven.org/maven2
ARG FUSEKI_JAR_URL=${REPO}/org/apache/jena/jena-fuseki-server/${JENA_VERSION}/${FUSEKI_JAR}

WORKDIR ${FUSEKI_DIR}

# The Temurin image has no wget or curl, so BuildKit fetches the JAR. Maven
# Central only publishes a SHA-1 (ADD --checksum needs SHA-256), so check it here.
# Remote ADD files default to mode 600: make the JAR readable by the service user.
ADD --chmod=644 ${FUSEKI_JAR_URL} ./${FUSEKI_JAR}
RUN echo "${FUSEKI_SHA1}  ${FUSEKI_JAR}" | sha1sum -c -


## ---- Stage: Default build context value for the config folder
FROM scratch AS config
COPY config/ /

## ---- Stage: Default build context value for the data folder
FROM scratch AS data
COPY data/ /


## ---- Stage: load data, apply inference, build text and spatial indexes
FROM build-jre AS loader

ARG FUSEKI_DIR
ARG FUSEKI_JAR
# Reasoner JVM options. Inferences are held in memory, so give most of the build container's memory rather than the JVM default of 25%.
ARG INFERENCE_JAVA_OPTIONS="-XX:MaxRAMPercentage=75"

WORKDIR ${FUSEKI_DIR}

COPY --from=fuseki-download ${FUSEKI_DIR}/${FUSEKI_JAR} ./

# jena [JVM options] <command> [arguments]: run a Jena command from the Fuseki JAR.
RUN printf '#!/bin/sh\nexec "$JAVA_HOME/bin/java" --add-modules jdk.incubator.vector -cp "%s" "$@"\n' \
        "${FUSEKI_DIR}/${FUSEKI_JAR}" > /usr/local/bin/jena && \
    chmod 755 /usr/local/bin/jena

# Load data
# Load all RDF file from data including subfolders and gzipped;
# Skip other files (READMEs, .DS_Store...);
# Fail the build rather than producing an empty store.
COPY --from=data . ./data/
RUN set -eu; \
    rdf_files() { \
        find ./data -type f -regextype posix-extended \
            -iregex '.*\.(ttl|nt|nq|trig|rdf|owl|jsonld)(\.gz)?' "$@"; \
    }; \
    if [ -z "$(rdf_files -print -quit)" ]; then \
        echo "No RDF files found in the data build context" >&2; \
        exit 1; \
    fi; \
    rdf_files -exec jena tdb2.tdbloader --loader=parallel --loc ./raw-db {} +

# Configuration
COPY --from=config . ./config/

## Import data
## If import.ru exists, run its SPARQL updates on the loaded data, before inference, so the reasoner also sees what they add (such as remote data fetched with LOAD <url> or SERVICE).
## The build caches this step: remote data is fetched again only when the config or data changes, or when building with --no-cache.
RUN set -eu; \
    if [ -f config/import.ru ]; then \
        jena tdb2.tdbupdate --loc ./raw-db --update=config/import.ru; \
    fi

## Ontology version
## If ontology-version.ru exists, run its SPARQL updates after the import, before inference, to copy the named graphs the reasoner should run over (such as a version of the ontology) into the default graph: the reasoner only reads the default graph.
RUN set -eu; \
    if [ -f config/ontology-version.ru ]; then \
        jena tdb2.tdbupdate --loc ./raw-db --update=config/ontology-version.ru; \
    fi

## Inference
## If reasoner.ttl exists, read the default graph through its reasoner and load the result into a fresh store, so queries don't pay for reasoning. Named graphs are copied as loaded, without inference.
## SELECT streams its rows (CONSTRUCT would build the whole result in memory).
## TSV rows are Turtle terms separated by tabs, and tabs inside literals are escaped: drop the header, then end each row with " ." (default graph) or wrap it as "<graph> { s p o . }" (TriG).
RUN set -eu; \
    if [ -f config/reasoner.ttl ]; then \
        jena ${INFERENCE_JAVA_OPTIONS} -XX:+ExitOnOutOfMemoryError \
            arq.sparql --desc config/reasoner.ttl --results=tsv \
            'SELECT ?s ?p ?o WHERE { ?s ?p ?o }' > default.tsv; \
        sed -i '1d; s/$/ ./' default.tsv; \
        mv default.tsv default.ttl; \
        jena tdb2.tdbquery --loc ./raw-db --results=tsv \
            'SELECT ?s ?p ?o ?g WHERE { GRAPH ?g { ?s ?p ?o } }' > named.tsv; \
        sed -i '1d; s/^\(.*\)\t\([^\t]*\)$/\2 { \1 . }/' named.tsv; \
        mv named.tsv named.trig; \
        jena tdb2.tdbloader --loader=parallel --loc ./db default.ttl named.trig; \
        rm -r default.ttl named.trig raw-db; \
    else \
        mv raw-db db; \
    fi

# Property of the default full-text search, as mapped in text-indexing.ttl
ARG FTS_DEFAULT_PROPERTY=urn:triple-store:text-index:default

# Build the text index, with the default full-text search: the text indexer only indexes a triple under the property it is mapped to, without following rdfs:subPropertyOf.
# So declare the properties of the default search (full-text-search-defaults.ru, empty for none), copy their literal values to the default search property, in the default graph and named graphs, and index.
# Then remove the copies and the declarations from the store: the text index keeps them, and queries don't see them.
#
# Build the spatial index. There is no command line tool for it: Jena builds it when it assembles the dataset and the index file in its config (spatial-indexing.ttl) doesn't exist yet, and saves it there.
# The text indexer assembles the whole dataset, so it builds the spatial index too, if the config has one: create its folder first.
RUN set -eu; \
    sub="?p <http://www.w3.org/2000/01/rdf-schema#subPropertyOf> <${FTS_DEFAULT_PROPERTY}>"; \
    jena tdb2.tdbupdate --loc ./db --update=config/full-text-search-defaults.ru; \
    jena tdb2.tdbupdate --loc ./db " \
        INSERT { ?s <${FTS_DEFAULT_PROPERTY}> ?o } WHERE { ${sub} . ?s ?p ?o . FILTER isLiteral(?o) } ; \
        INSERT { GRAPH ?g { ?s <${FTS_DEFAULT_PROPERTY}> ?o } } WHERE { ${sub} . GRAPH ?g { ?s ?p ?o . FILTER isLiteral(?o) } }"; \
    mkdir spatial-index; \
    jena jena.textindexer --desc config/config.ttl; \
    jena tdb2.tdbupdate --loc ./db " \
        DELETE WHERE { ?s <${FTS_DEFAULT_PROPERTY}> ?o } ; \
        DELETE WHERE { GRAPH ?g { ?s <${FTS_DEFAULT_PROPERTY}> ?o } } ; \
        DELETE WHERE { ${sub} }"

# For configs without a text index, starting Fuseki builds the spatial index; it also checks the config starts.
# Start Fuseki, wait until it listens (bash's /dev/tcp, as the image has no wget or curl), stop it and wait for it to exit so the store is closed.
# Fuseki still listens when it skips a service it can't build, so fail on any error it logged.
RUN bash -euc ' \
        jena org.apache.jena.fuseki.main.cmds.FusekiBasicCmd \
            --localhost --port 3031 --config config/config.ttl > fuseki-build.log 2>&1 & \
        fuseki=$!; \
        until (: > /dev/tcp/127.0.0.1/3031) 2> /dev/null; do \
            kill -0 "$fuseki" 2> /dev/null || { cat fuseki-build.log; exit 1; }; \
            sleep 1; \
        done; \
        kill "$fuseki"; \
        wait "$fuseki" || true; \
        cat fuseki-build.log; \
        if grep -q " ERROR " fuseki-build.log; then exit 1; fi; \
        rm fuseki-build.log'


## ---- Stage: runtime
FROM jre

ARG JENA_VERSION
ARG FUSEKI_DIR
ARG FUSEKI_JAR
ARG JENA_USER=fuseki
ARG JENA_GROUP=$JENA_USER
ARG JENA_GID=1000
ARG JENA_UID=1000

WORKDIR ${FUSEKI_DIR}

# Ubuntu images ship an "ubuntu" user and group with UID/GID 1000: remove them so the service user can take those IDs.
# -M : no home directory; useradd leaves the password locked by default
RUN if id -u ubuntu >/dev/null 2>&1; then userdel ubuntu; fi && \
    if getent group ubuntu >/dev/null; then groupdel ubuntu; fi && \
    groupadd -g "${JENA_GID}" "${JENA_GROUP}" && \
    useradd -u "${JENA_UID}" -g "${JENA_GROUP}" -s /usr/sbin/nologin -M "${JENA_USER}"

# JAR and config stay root-owned (read-only for the service user).
COPY --link --from=fuseki-download ${FUSEKI_DIR}/${FUSEKI_JAR} ./
COPY --link --from=config ./log4j2.properties .
COPY --link --from=loader --chown=${JENA_UID}:${JENA_GID} ${FUSEKI_DIR}/db/ ./db/
COPY --link --from=loader --chown=${JENA_UID}:${JENA_GID} ${FUSEKI_DIR}/fts-index/ ./fts-index/
COPY --link --from=loader --chown=${JENA_UID}:${JENA_GID} ${FUSEKI_DIR}/spatial-index/ ./spatial-index/
# config.ttl and the files it imports (such as text-indexing.ttl and spatial-indexing.ttl)
COPY --link --from=config ./*.ttl .

USER ${JENA_USER}

# Heap sized from the container memory limit. TDB2 uses memory-mapped files
# outside the heap, so leave headroom rather than giving the heap everything.
ENV \
    JAVA_OPTIONS="--enable-native-access=ALL-UNNAMED --add-modules=jdk.incubator.vector -XX:MaxRAMPercentage=50 -XX:InitialRAMPercentage=50" \
    JENA_VERSION=${JENA_VERSION} \
    FUSEKI_JAR="${FUSEKI_JAR}" \
    FUSEKI_DIR="${FUSEKI_DIR}"

EXPOSE 3030

# FusekiBasicCmd serves only the endpoints in config.ttl.
# No UI, admin, /$/ping or /$/metrics, and nothing written to disk at runtime.
ENTRYPOINT ["/bin/sh", "-c", "exec \"$JAVA_HOME/bin/java\" $JAVA_OPTIONS -cp \"$FUSEKI_DIR/$FUSEKI_JAR\" org.apache.jena.fuseki.main.cmds.FusekiBasicCmd \"$@\"", "--"]

CMD ["--conf", "./config.ttl"]
