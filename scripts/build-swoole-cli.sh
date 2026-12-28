#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Self-contained static swoole-cli build script for Alpine 3.18 container.
#
# Environment variables:
#   PHP_VERSION  - Target PHP version (e.g. 8.5.14, 8.4.29, latest-8.5, latest-8.4)
#                  Default: 8.5.14
#   EXTENSIONS   - Extra extensions passed to prepare.php
#                  Default: "+inotify +mongodb +xlswriter"
#   ARCH         - Target architecture: x86_64 or aarch64 (default: uname -m)
#   WORKDIR      - Path to swoole/swoole-cli checkout (default: /work)
#   OUTPUT_DIR   - Directory where release archives & sha256sums.txt are written
#                  Default: /output
# ==============================================================================

PHP_VERSION="${PHP_VERSION:-8.5.14}"
EXTENSIONS="${EXTENSIONS:-+inotify +mongodb +xlswriter}"
ARCH="${ARCH:-$(uname -m)}"
WORKDIR="${WORKDIR:-/work}"
OUTPUT_DIR="${OUTPUT_DIR:-/output}"

log() {
    printf '\n==> [%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"
}

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

resolve_php_version() {
    local input="$1"
    if [[ "$input" =~ ^latest-(8\.[0-9]+)$ ]]; then
        local series="${BASH_REMATCH[1]}"
        log "Resolving latest PHP release for series ${series}..."
        command -v curl >/dev/null 2>&1 || apk add --no-cache curl
        local json resolved
        json="$(curl -fsSL "https://www.php.net/releases/index.php?json&version=${series}")"
        resolved="$(printf '%s' "$json" | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)".*/\1/p' | head -n 1)"
        [[ -n "$resolved" ]] || die "Failed to resolve latest PHP version for ${series}"
        printf '%s' "$resolved"
    else
        printf '%s' "$input"
    fi
}

parse_php_version_id() {
    local ver="$1"
    if [[ ! "$ver" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
        die "Invalid PHP_VERSION '${ver}'. Expected format X.Y.Z (e.g. 8.5.14) or latest-8.5 / latest-8.4."
    fi
    local major="${BASH_REMATCH[1]}"
    local minor="${BASH_REMATCH[2]}"
    local patch="${BASH_REMATCH[3]}"
    printf '%d' $(( major * 10000 + minor * 100 + patch ))
}

check_swoole_php_ceiling() {
    local version_id="$1"
    # Pre-flight ceiling guard: Swoole 6.3.x requires PHP_VERSION_ID < 80600
    if (( version_id >= 80600 )); then
        die "PHP ${PHP_VERSION} (PHP_VERSION_ID=${version_id}) exceeds Swoole's supported ceiling (PHP_VERSION_ID < 80600)."
    fi
    if (( version_id < 80100 )); then
        die "PHP ${PHP_VERSION} (PHP_VERSION_ID=${version_id}) is below Swoole's minimum supported PHP version (8.1.0)."
    fi

    # If Swoole header is already unpacked, verify against ext-src/php_swoole_private.h directly
    local header=""
    for candidate in \
        "${WORKDIR}/ext/swoole/ext-src/php_swoole_private.h" \
        "${WORKDIR}"/var/swoole*/ext-src/php_swoole_private.h \
        "${WORKDIR}"/thirdparty/swoole*/ext-src/php_swoole_private.h; do
        if [[ -f "$candidate" ]]; then
            header="$candidate"
            break
        fi
    done

    if [[ -n "$header" ]]; then
        local max_id
        max_id="$(grep -B1 '#error' "$header" | grep -Eo 'PHP_VERSION_ID[[:space:]]*>=[[:space:]]*[0-9]+' | grep -Eo '[0-9]+' | sort -nr | head -n 1 || true)"
        if [[ -n "$max_id" ]] && (( version_id >= max_id )); then
            die "PHP ${PHP_VERSION} (PHP_VERSION_ID=${version_id}) violates ${header} ceiling (PHP_VERSION_ID < ${max_id})."
        fi
        log "Verified Swoole PHP ceiling in ${header} (target PHP_VERSION_ID=${version_id}, ceiling < ${max_id:-80600})"
    fi
}

fix_phar_internal_newline() {
    local target="${WORKDIR}/ext/phar/phar_internal.h"
    [[ -f "$target" ]] || return 0
    php -r '
        $f = $argv[1];
        $c = file_get_contents($f);
        $fixed = str_replace("\\n#include", "\n#include", $c);
        if ($fixed !== $c) {
            file_put_contents($f, $fixed);
            fwrite(STDOUT, "Fixed Alpine /bin/sh literal \\n#include in {$f}\n");
        }
    ' "$target"
    if grep -q '\\n#include' "$target"; then
        die "Literal \\n#include still present in ${target}"
    fi
}

apply_php85_pre_prepare_patches() {
    local php_src="${WORKDIR}/var/php-${PHP_VERSION}"
    [[ -d "$php_src" ]] || die "Expected synced PHP source directory not found: ${php_src}"

    log "Applying PHP 8.5+ pre-prepare adaptation patches..."

    # 1. Copy new PHP 8.5 core extensions missed by sync-source-code.php
    for core_ext in lexbor uri; do
        if [[ -d "${php_src}/ext/${core_ext}" ]]; then
            rm -rf "${WORKDIR}/ext/${core_ext}"
            cp -rf "${php_src}/ext/${core_ext}" "${WORKDIR}/ext/${core_ext}"
            echo "Copied PHP 8.5 core extension: ext/${core_ext}"
        fi
    done

    # 2. Revert PHP 8.4 OPcache static-build hacks (PHP 8.5 OPcache is built-in)
    cp -f "${php_src}/main/main.c" "${WORKDIR}/main/main.c"
    cp -f "${php_src}/ext/opcache/config.m4" "${WORKDIR}/ext/opcache/config.m4"
    rm -f "${WORKDIR}/ext/opcache/php_opcache.h"

    # 3. Wrap opcache_module_entry struct definition in sapi/cli/patch.c with #if PHP_VERSION_ID < 80500
    if [[ -f "${WORKDIR}/sapi/cli/patch.c" ]]; then
        php -r '
            $f = $argv[1];
            $c = file_get_contents($f);
            if (strpos($c, "opcache_module_entry") !== false && strpos($c, "PHP_VERSION_ID < 80500") === false) {
                $fixed = preg_replace(
                    "/(zend_module_entry\\s+opcache_module_entry\\s*=\\s*\\{.*?\\};)/s",
                    "#if PHP_VERSION_ID < 80500\n$1\n#endif",
                    $c,
                    -1,
                    $count
                );
                if ($fixed === null || $count === 0) {
                    fwrite(STDERR, "ERROR: Failed to match opcache_module_entry struct in {$f}\n");
                    exit(1);
                }
                file_put_contents($f, $fixed);
                fwrite(STDOUT, "Wrapped opcache_module_entry struct ({$count} block) in {$f} with #if PHP_VERSION_ID < 80500\n");
            }
        ' "${WORKDIR}/sapi/cli/patch.c"
    fi

    # 4. Replace removed PHP_OUTPUT(sapi/cli/php.1) with AC_CONFIG_FILES([sapi/cli/php.1])
    if [[ -f "${WORKDIR}/sapi/cli/config.m4" ]]; then
        php -r '
            $f = $argv[1];
            $c = file_get_contents($f);
            $fixed = str_replace("PHP_OUTPUT(sapi/cli/php.1)", "AC_CONFIG_FILES([sapi/cli/php.1])", $c);
            if ($fixed !== $c) {
                file_put_contents($f, $fixed);
                fwrite(STDOUT, "Replaced PHP_OUTPUT(sapi/cli/php.1) in {$f}\n");
            }
        ' "${WORKDIR}/sapi/cli/config.m4"
    fi

    # 5. Remove hardcoded "register_argc_argv=1\n" from sapi/cli/php_cli.c to avoid PHP 8.5 deprecation warning
    if [[ -f "${WORKDIR}/sapi/cli/php_cli.c" ]]; then
        php -r '
            $f = $argv[1];
            $c = file_get_contents($f);
            $fixed = preg_replace("/^[ \t]*\"register_argc_argv=1\\\\n\"[ \t]*\r?\n/m", "", $c);
            if ($fixed !== null && $fixed !== $c) {
                file_put_contents($f, $fixed);
                fwrite(STDOUT, "Removed register_argc_argv=1 from {$f}\n");
            }
        ' "${WORKDIR}/sapi/cli/php_cli.c"
    fi
}

apply_php85_post_prepare_patches() {
    log "Applying PHP 8.5+ post-prepare PECL extension patches (php_smart_string.h -> zend_smart_string.h)..."
    local targets=(
        "${WORKDIR}/ext/imagick/imagick.c"
        "${WORKDIR}/ext/yaml/php_yaml.h"
        "${WORKDIR}/ext/redis/common.h"
    )

    # Also scan ext/ for any other PECL extension referencing the removed header
    while IFS= read -r found; do
        [[ -n "$found" ]] && targets+=("$found")
    done < <(grep -rl 'ext/standard/php_smart_string.h' "${WORKDIR}/ext" 2>/dev/null || true)

    local patched=0
    local seen=""
    for f in "${targets[@]}"; do
        [[ -f "$f" ]] || continue
        case "$seen" in
            *"|${f}|"*) continue ;;
        esac
        seen="${seen}|${f}|"
        php -r '
            $f = $argv[1];
            $c = file_get_contents($f);
            $fixed = str_replace("ext/standard/php_smart_string.h", "zend_smart_string.h", $c);
            if ($fixed !== $c) {
                file_put_contents($f, $fixed);
                fwrite(STDOUT, "Patched zend_smart_string.h include in {$f}\n");
            }
        ' "$f"
        patched=$((patched + 1))
    done
    log "Checked ${patched} file(s) for php_smart_string.h"
}

verify_binary() {
    local bin="${WORKDIR}/bin/dist/swoole-cli"
    [[ -x "$bin" ]] || die "Built binary not found or not executable: ${bin}"

    log "Verifying static linkage of ${bin}..."
    command -v file >/dev/null 2>&1 || apk add --no-cache file

    local file_out
    file_out="$(file "$bin")"
    echo "file: ${file_out}"
    if [[ "$file_out" != *"statically linked"* ]]; then
        die "Binary is not statically linked: ${file_out}"
    fi
    if [[ "$file_out" != *"stripped"* ]]; then
        die "Binary is not stripped: ${file_out}"
    fi

    local ldd_out=""
    set +e
    ldd_out="$(ldd "$bin" 2>&1)"
    local ldd_rc=$?
    set -e
    echo "ldd (rc=${ldd_rc}): ${ldd_out}"
    if printf '%s\n' "$ldd_out" | grep -q '=> /'; then
        die "Binary has dynamic library dependencies: ${ldd_out}"
    fi

    log "Running smoke tests on ${bin}..."
    "$bin" -v
    "$bin" -m

    local actual_php actual_swoole actual_openssl
    actual_php="$("$bin" -r 'echo PHP_VERSION;')"
    actual_swoole="$("$bin" -r 'echo SWOOLE_VERSION;')"
    actual_openssl="$("$bin" -r 'echo OPENSSL_VERSION_TEXT;')"

    echo "PHP_VERSION=${actual_php}"
    echo "SWOOLE_VERSION=${actual_swoole}"
    echo "OPENSSL_VERSION_TEXT=${actual_openssl}"

    [[ "$actual_php" == "$PHP_VERSION" ]] || die "PHP version mismatch: expected ${PHP_VERSION}, got ${actual_php}"
    [[ -n "$actual_swoole" ]] || die "SWOOLE_VERSION is empty"
    [[ -n "$actual_openssl" ]] || die "OPENSSL_VERSION_TEXT is empty"

    # Verify zero PHP startup deprecation warnings (e.g. register_argc_argv)
    local stderr_out
    stderr_out="$("$bin" -r 'echo "ok";' 2>&1 >/dev/null)"
    if [[ -n "$stderr_out" ]]; then
        die "Unexpected stderr output during startup: ${stderr_out}"
    fi

    # Verify all requested +extensions are loaded
    local ext_token ext_name
    for ext_token in ${EXTENSIONS}; do
        if [[ "$ext_token" == +* ]]; then
            ext_name="${ext_token#+}"
            if ! "$bin" -r 'exit(extension_loaded($argv[1]) ? 0 : 1);' -- "$ext_name"; then
                die "Requested extension '${ext_name}' is not loaded in built binary!"
            fi
            echo "Extension loaded: ${ext_name}"
        fi
    done

    # Verify Swoole coroutine runtime
    local co_out
    co_out="$("$bin" -r 'Co\run(function () { Co::sleep(0.01); echo "coroutine-ok"; });')"
    [[ "$co_out" == "coroutine-ok" ]] || die "Swoole coroutine smoke test failed: ${co_out}"
    echo "Swoole coroutine test: ${co_out}"
}

package_artifacts() {
    local bin="${WORKDIR}/bin/dist/swoole-cli"
    local swoole_ver openssl_ver arch_label commit_sha
    swoole_ver="$("$bin" -r 'echo SWOOLE_VERSION;')"
    openssl_ver="$("$bin" -r 'echo OPENSSL_VERSION_TEXT;')"
    commit_sha="$(git -C "$WORKDIR" rev-parse --short HEAD 2>/dev/null || echo 'unknown')"

    case "$ARCH" in
        x86_64|amd64|x64) arch_label="x64" ;;
        aarch64|arm64)    arch_label="arm64" ;;
        *)                arch_label="$ARCH" ;;
    esac

    mkdir -p "$OUTPUT_DIR"

    local raw_main="${WORKDIR}/swoole-cli-v${swoole_ver}-linux-${arch_label}.tar.xz"
    local raw_debug="${WORKDIR}/swoole-cli-v${swoole_ver}-linux-${arch_label}-debug.tar.xz"

    if [[ ! -f "$raw_main" ]]; then
        raw_main="$(find "$WORKDIR" -maxdepth 1 -type f -name 'swoole-cli-v*-linux-*.tar.xz' ! -name '*-debug.tar.xz' | head -n 1 || true)"
    fi
    [[ -f "$raw_main" ]] || die "Main archive not found after ./make.sh archive"

    local tagged_main="swoole-cli-v${swoole_ver}-php${PHP_VERSION}-linux-${arch_label}.tar.xz"
    cp -f "$raw_main" "${OUTPUT_DIR}/${tagged_main}"
    log "Packaged main archive: ${OUTPUT_DIR}/${tagged_main}"

    if [[ ! -f "$raw_debug" ]]; then
        raw_debug="$(find "$WORKDIR" -maxdepth 1 -type f -name 'swoole-cli-v*-linux-*-debug.tar.xz' | head -n 1 || true)"
    fi
    if [[ -f "$raw_debug" ]]; then
        local tagged_debug="swoole-cli-v${swoole_ver}-php${PHP_VERSION}-linux-${arch_label}-debug.tar.xz"
        cp -f "$raw_debug" "${OUTPUT_DIR}/${tagged_debug}"
        log "Packaged debug archive: ${OUTPUT_DIR}/${tagged_debug}"
    fi

    (
        cd "$OUTPUT_DIR"
        sha256sum *.tar.xz > sha256sums.txt
        cat sha256sums.txt
    )

    {
        printf 'SWOOLE_VERSION=%q\n' "$swoole_ver"
        printf 'PHP_VERSION=%q\n' "$PHP_VERSION"
        printf 'OPENSSL_VERSION=%q\n' "$openssl_ver"
        printf 'ARCH=%q\n' "$ARCH"
        printf 'ARCH_LABEL=%q\n' "$arch_label"
        printf 'EXTENSIONS=%q\n' "$EXTENSIONS"
        printf 'SWOOLE_CLI_COMMIT=%q\n' "$commit_sha"
    } > "${OUTPUT_DIR}/build-meta.env"
    log "Wrote build metadata to ${OUTPUT_DIR}/build-meta.env"
}

main() {
    PHP_VERSION="$(resolve_php_version "$PHP_VERSION")"
    local php_version_id
    php_version_id="$(parse_php_version_id "$PHP_VERSION")"

    log "Build configuration: PHP=${PHP_VERSION} (id=${php_version_id}), EXTENSIONS='${EXTENSIONS}', ARCH=${ARCH}, WORKDIR=${WORKDIR}"
    check_swoole_php_ceiling "$php_version_id"

    cd "$WORKDIR"

    # Ensure build directories (including pool subdirs required by prepare.php) exist and are writable
    mkdir -p "${WORKDIR}/thirdparty" "${WORKDIR}/var" "${WORKDIR}/pool/ext" "${WORKDIR}/pool/lib" "${WORKDIR}/pool/php-tar" "${WORKDIR}/pool/native" "${WORKDIR}/bin"
    chmod -R u+rwX "${WORKDIR}/thirdparty" "${WORKDIR}/var" "${WORKDIR}/pool" "${WORKDIR}/bin"

    # Ensure bootstrap tools exist before setup-php-runtime.sh (runs before alpine-init.sh)
    log "Installing bootstrap packages for setup-php-runtime.sh..."
    apk add --no-cache curl tar xz ca-certificates

    # Install build PHP runtime and configure PATH (upstream moved runtime to var/runtime/php)
    log "Setting up build PHP runtime..."
    bash setup-php-runtime.sh
    export PATH="${WORKDIR}/var/runtime/php:${WORKDIR}/bin/runtime:${PATH}"
    export COMPOSER_ALLOW_SUPERUSER=1
    php -v

    log "Installing Composer dependencies..."
    composer install --no-interaction --prefer-dist

    log "Initializing Alpine 3.18 build toolchain..."
    bash sapi/quickstart/linux/alpine-init.sh
    command -v file >/dev/null 2>&1 || apk add --no-cache file
    git config --global --add safe.directory "${WORKDIR}"

    # Re-ensure directories are writable after alpine-init.sh
    mkdir -p "${WORKDIR}/thirdparty" "${WORKDIR}/var" "${WORKDIR}/pool" "${WORKDIR}/bin"
    chmod -R u+rwX "${WORKDIR}/thirdparty" "${WORKDIR}/var" "${WORKDIR}/pool" "${WORKDIR}/bin"

    # Sync target PHP source code
    local current_php_conf=""
    if [[ -f "${WORKDIR}/sapi/PHP-VERSION.conf" ]]; then
        current_php_conf="$(tr -d '[:space:]' < "${WORKDIR}/sapi/PHP-VERSION.conf")"
    fi
    log "Syncing PHP source code (conf: '${current_php_conf}' -> target: '${PHP_VERSION}')..."
    printf '%s\n' "$PHP_VERSION" > "${WORKDIR}/sapi/PHP-VERSION.conf"
    php sync-source-code.php --action run

    # Always fix Alpine /bin/sh echo '\n...' bug in ext/phar/phar_internal.h
    fix_phar_internal_newline

    # Apply PHP 8.5+ adaptation patches before prepare.php
    if (( php_version_id >= 80500 )); then
        apply_php85_pre_prepare_patches
    fi

    # Prepare build scripts and unpack third-party extensions
    log "Running prepare.php with extensions: ${EXTENSIONS}"
    local ext_args=()
    if [[ -n "${EXTENSIONS// }" ]]; then
        read -r -a ext_args <<< "$EXTENSIONS"
    fi
    php prepare.php "${ext_args[@]}"

    # Re-verify Swoole PHP version ceiling against unpacked Swoole source
    check_swoole_php_ceiling "$php_version_id"

    # Apply PHP 8.5+ PECL extension header patches after prepare.php unpacks ext/*
    if (( php_version_id >= 80500 )); then
        apply_php85_post_prepare_patches
    fi

    log "Building static libraries (./make.sh all-library)..."
    ./make.sh all-library

    log "Configuring swoole-cli (./make.sh config)..."
    ./make.sh config

    log "Compiling swoole-cli (./make.sh build)..."
    ./make.sh build

    log "Archiving swoole-cli (./make.sh archive)..."
    ./make.sh archive

    verify_binary
    package_artifacts

    log "swoole-cli static build completed successfully!"
}

main "$@"
