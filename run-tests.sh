#!/bin/bash
#
# Local test runner & CI debugging script for mod_cluster testsuite.
#
# PURPOSE:
#   This script is intended for developers to run tests locally and debug
#   matrix pipeline executions outside of Jenkins. It simulates the Jenkins
#   CI test environment by supporting the same matrix variables, distribution
#   resolution mechanisms, and Maven configurations.
#
# Expected environment (set by user or matrix axes):
#   WHICH_BALANCER     - "undertow" or "httpd" (matrix axis)
#   BUILD_ZIP_URL      - URL to server ZIP (file:// or http(s)://)
#   BUILD_ZIP_ROOT_DIR - top-level directory inside the ZIP (unused by tests, reserved)
#   WILDFLY_ZIP_PATH   - explicit path to a local ZIP (skips download)
#   WILDFLY_VERSION    - WildFly version to download from Maven Central as last resort
#   EAP_VERSION        - EAP version string for build description (derived automatically)
#   HTTPD_ZIP_PATH     - explicit path to a local httpd ZIP (skips download)
#   HTTPD_ZIP_URL      - base directory URL containing httpd ZIPs
#   HTTPD_LABEL        - &&-separated substrings to match ZIP filename (e.g. "RHEL9&&x86_64")
#   USERNAME / TOKEN   - credentials for authenticated downloads from Jenkins
#

set -euo pipefail

# ---------- Helpers ----------

# Execute wget securely without exposing credentials in process listings (ps / proc).
# TLS verification is enabled by default; can be bypassed with INSECURE_TLS=true if needed.
#   $1 - URL to request
#   remaining args - extra options passed to wget
secure_wget() {
    local URL="$1"
    shift
    local EXTRA_TLS_ARGS=()
    if [ "${INSECURE_TLS:-false}" = "true" ]; then
        EXTRA_TLS_ARGS=("--no-check-certificate")
    fi

    # Only attach credentials if URL targets trusted internal Jenkins domains
    if [ -n "${USERNAME:-}" ] && [ -n "${TOKEN:-}" ] && [[ "$URL" =~ jenkins.*\.redhat\.com ]]; then
        local WGETRC_TMP
        WGETRC_TMP=$(mktemp)
        chmod 600 "$WGETRC_TMP"
        cat <<EOF > "$WGETRC_TMP"
http_user = ${USERNAME}
http_password = ${TOKEN}
auth_no_challenge = on
EOF
        WGETRC="$WGETRC_TMP" wget "${EXTRA_TLS_ARGS[@]}" "$@" "$URL"
        local RET=$?
        rm -f "$WGETRC_TMP"
        return $RET
    else
        wget "${EXTRA_TLS_ARGS[@]}" "$@" "$URL"
    fi
}

# Verify file SHA-256 checksum if expected hash is provided.
#   $1 - file path
#   $2 - expected SHA-256 hash (optional)
verify_checksum() {
    local FILE_PATH=$1
    local EXPECTED_SHA256=${2:-}

    if [ -n "$EXPECTED_SHA256" ]; then
        echo "Verifying SHA-256 checksum for $FILE_PATH..."
        echo "${EXPECTED_SHA256}  ${FILE_PATH}" | sha256sum -c -
        echo "✓ Checksum valid"
    fi
}

# Download or copy a remote file given by URL to a local path.
# Supports file://, http://, https:// schemes.
# Uses USERNAME/TOKEN credentials securely for jenkins.*.redhat.com URLs.
#   $1 - remote file URL
#   $2 - local output file path
#   $3 - expected SHA-256 hash (optional)
download_file() {
    local DOWNLOAD_URL=$1
    local OUTPUT_PATH=$2
    local EXPECTED_SHA256=${3:-}

    if echo "$DOWNLOAD_URL" | grep -q '^file://'; then
        local LOCAL_PATH
        LOCAL_PATH=$(echo "$DOWNLOAD_URL" | sed 's#\\\\#/#g' | sed 's|^file:///\([a-zA-Z]:\)|\1|' | sed 's|^file:/*|/|')
        cp "$LOCAL_PATH" "$OUTPUT_PATH"
    else
        secure_wget "$DOWNLOAD_URL" -q --tries=99 --waitretry=120 --retry-connrefused --timeout=5400 "--output-document=${OUTPUT_PATH}"
    fi

    if [ -n "$EXPECTED_SHA256" ]; then
        verify_checksum "$OUTPUT_PATH" "$EXPECTED_SHA256"
    fi
}

# Fetch a directory listing from a URL, extract .zip hrefs, and filter by
# &&-separated label tokens. Returns the matching filename on stdout.
# Fails if 0 or >1 matches.
#   $1 - directory URL
#   $2 - label expression (e.g. "RHEL9&&x86_64")
resolve_zip_from_listing() {
    local DIR_URL="${1%/}"
    local LABEL_EXP="$2"

    # Fetch listing, extract href="...*.zip" filenames
    local LISTING
    LISTING=$(secure_wget "$DIR_URL/" -q -O - | grep -oP 'href="\K[^"]*\.zip' | sort -u)

    if [ -z "$LISTING" ]; then
        echo "ERROR: No .zip files found at $DIR_URL" >&2
        return 1
    fi

    # Filter by &&-separated tokens that appear in the listing;
    # tokens not found in any filename (e.g. "large") are skipped.
    local MATCHES="$LISTING"
    IFS='&&' read -ra TOKENS <<< "$LABEL_EXP"
    for TOKEN_VAL in "${TOKENS[@]}"; do
        TOKEN_VAL=$(echo "$TOKEN_VAL" | xargs)  # trim whitespace
        [ -z "$TOKEN_VAL" ] && continue
        local FILTERED
        FILTERED=$(echo "$MATCHES" | grep -F "$TOKEN_VAL" || true)
        if [ -n "$FILTERED" ]; then
            MATCHES="$FILTERED"
        else
            echo "NOTE: Ignoring label token '$TOKEN_VAL' (not found in any ZIP filename)" >&2
        fi
    done

    local COUNT
    COUNT=$(echo "$MATCHES" | grep -c . || true)
    if [ "$COUNT" -eq 0 ]; then
        echo "ERROR: No ZIP matching label '$LABEL_EXP' in listing from $DIR_URL" >&2
        echo "Available: $(echo "$LISTING" | tr '\n' ' ')" >&2
        return 1
    elif [ "$COUNT" -gt 1 ]; then
        echo "ERROR: Multiple ZIPs match label '$LABEL_EXP': $(echo "$MATCHES" | tr '\n' ' ')" >&2
        return 1
    fi

    echo "$MATCHES"
}

# ---------- Banner ----------

echo "============================================="
echo " mod_cluster testsuite"
echo "============================================="
echo " Balancer:  ${WHICH_BALANCER:-undertow}"
echo " Node:      $(hostname)"
echo " Date:      $(date)"
echo " Java:      $(java -version 2>&1 | head -1)"
echo " Maven:     $(mvn --version 2>&1 | head -1)"
echo " Httpd ZIP: ${HTTPD_ZIP_PATH:-<default: build from source>}"
echo "============================================="
echo

# ---------- Resolve distribution ZIP ----------
# Priority:
#   1. WILDFLY_ZIP_PATH          - explicit local path
#   2. BUILD_ZIP_URL             - download from URL
#   3. distributions/*.zip       - auto-detect local ZIP
#   4. WILDFLY_VERSION           - download from Maven Central

mkdir -p distributions

if [ -n "${WILDFLY_ZIP_PATH:-}" ]; then
    echo "Using explicit ZIP path: $WILDFLY_ZIP_PATH"

elif [ -n "${BUILD_ZIP_URL:-}" ]; then
    ZIP_FILENAME=$(basename "$BUILD_ZIP_URL")
    WILDFLY_ZIP_PATH="distributions/${ZIP_FILENAME}"
    echo "Downloading server ZIP from: $BUILD_ZIP_URL"
    download_file "$BUILD_ZIP_URL" "$WILDFLY_ZIP_PATH" "${BUILD_ZIP_SHA256:-${WILDFLY_ZIP_SHA256:-}}"
    export WILDFLY_ZIP_PATH
    echo "Downloaded: $WILDFLY_ZIP_PATH"

else
    # Auto-detect from distributions/
    ZIP=$(find distributions/ -maxdepth 1 -name '*.zip' 2>/dev/null | head -1)
    if [ -n "$ZIP" ]; then
        export WILDFLY_ZIP_PATH="$ZIP"
        echo "Auto-detected ZIP: $WILDFLY_ZIP_PATH"
    else
        # Last resort: download from Maven Central
        WILDFLY_VERSION="${WILDFLY_VERSION:-39.0.1.Final}"
        echo "No ZIP found — downloading WildFly ${WILDFLY_VERSION} from Maven Central..."
        mvn -B generate-test-resources \
            -Pdownload-wildfly \
            -Dwildfly.version="${WILDFLY_VERSION}" \
            -DskipTests
        export WILDFLY_ZIP_PATH="distributions/wildfly-${WILDFLY_VERSION}.zip"
    fi
fi

echo "Using distribution: $WILDFLY_ZIP_PATH"

# ---------- Derive EAP_VERSION for build description ----------

if [ -z "${EAP_VERSION:-}" ]; then
    EAP_VERSION=$(basename "${WILDFLY_ZIP_PATH}" .zip)
    export EAP_VERSION
fi
echo "EAP_VERSION=${EAP_VERSION}"
echo

# ---------- Resolve httpd ZIP (optional) ----------
# Priority:
#   1. HTTPD_ZIP_PATH   - explicit local path
#   2. HTTPD_ZIP_URL + HTTPD_LABEL - download matching ZIP from directory listing

if [ -z "${HTTPD_ZIP_PATH:-}" ] && [ -n "${HTTPD_ZIP_URL:-}" ] && [ -n "${HTTPD_LABEL:-}" ]; then
    echo "Resolving httpd ZIP from: $HTTPD_ZIP_URL (label: $HTTPD_LABEL)"
    HTTPD_ZIP_NAME=$(resolve_zip_from_listing "$HTTPD_ZIP_URL" "$HTTPD_LABEL")
    HTTPD_ZIP_PATH="distributions/${HTTPD_ZIP_NAME}"
    echo "Downloading httpd ZIP: $HTTPD_ZIP_URL/$HTTPD_ZIP_NAME"
    download_file "$HTTPD_ZIP_URL/$HTTPD_ZIP_NAME" "$HTTPD_ZIP_PATH" "${HTTPD_ZIP_SHA256:-}"
    export HTTPD_ZIP_PATH
    echo "Downloaded: $HTTPD_ZIP_PATH"
fi

if [ -n "${HTTPD_ZIP_PATH:-}" ]; then
    echo "Using httpd ZIP: $HTTPD_ZIP_PATH"
fi

# ---------- Run tests ----------

mvn -B test \
    -Dbalancer.type="${WHICH_BALANCER:-undertow}" \
    -Dwildfly.zip.path="$WILDFLY_ZIP_PATH" \
    ${HTTPD_ZIP_PATH:+-Dhttpd.zip.path="$HTTPD_ZIP_PATH"} \
    ${TEST_CLASS:+-Dtest="$TEST_CLASS"} \
    ${ADDITIONAL_PARAMS:-} \
    "$@"
