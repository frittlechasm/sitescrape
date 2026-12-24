#!/bin/bash

set -u

# install.sh reads these shell variables before falling back to the test HOME.
unset binDir explicitBinDir

repoDir="$(cd "$(dirname "$0")/.." && pwd)"
fixtureDir="$repoDir/tests/fixtures"
fakeBin="$repoDir/tests/fake-bin"
testRoot="$(mktemp -d /tmp/sitescrape-tests.XXXXXX)" || exit 1
runId="$$-$RANDOM"
passed=0
failed=0

function cleanupTests() {
  local outputDir
  local prefix
  local candidate

  if [ -f "$testRoot/output-dirs" ]; then
    while IFS= read -r outputDir; do
      case "$outputDir" in
        /tmp/site/sitescrape-test-"$runId"-*.example.test)
          # Also clean the test domain if www stripping or userinfo rejection regresses.
          for prefix in '' www. fixture-user@; do
            candidate="/tmp/site/$prefix${outputDir##*/}"
            [ ! -d "$candidate" ] || find "$candidate" -depth -delete
          done
          ;;
      esac
    done < "$testRoot/output-dirs"
  fi
  find "$testRoot" -depth -delete
}

trap cleanupTests EXIT

function beginCase() {
  local name="$1"

  TEST_DOMAIN="sitescrape-test-$runId-$name.example.test"
  TEST_BASE_URL="https://$TEST_DOMAIN"
  TEST_OUTPUT_DIR="/tmp/site/$TEST_DOMAIN"
  TEST_STATE_DIR="$testRoot/$name"
  TEST_FIXTURE_DIR="$fixtureDir"
  TEST_CLI="${SITESCRAPE_TEST_CLI:-$repoDir/sitescrape}"
  mkdir -p "$TEST_STATE_DIR/home"
  : > "$TEST_STATE_DIR/calls"
  printf "%s\n" "$TEST_OUTPUT_DIR" >> "$testRoot/output-dirs"
  export TEST_BASE_URL TEST_FIXTURE_DIR TEST_STATE_DIR
}

function useCliCopy() {
  TEST_CLI="$TEST_STATE_DIR/sitescrape"
  sed "$@" "${SITESCRAPE_TEST_CLI:-$repoDir/sitescrape}" > "$TEST_CLI" || return 1
  chmod +x "$TEST_CLI"
}

function runCommand() {
  CLI_STATUS=0
  HOME="$TEST_STATE_DIR/home" "$@" > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr" || CLI_STATUS=$?
}

function runCli() {
  PATH="$fakeBin:$PATH" runCommand "$TEST_CLI" "$@"
}

function assertEqual() {
  local expected="$1"
  local actual="$2"
  local message="$3"

  if [ "$expected" != "$actual" ]; then
    echo "    $message: expected '$expected', got '$actual'" >&2
    return 1
  fi
}

function assertNotEqual() {
  local unexpected="$1"
  local actual="$2"
  local message="$3"

  if [ "$unexpected" = "$actual" ]; then
    echo "    $message: did not expect '$unexpected'" >&2
    return 1
  fi
}

function assertNoFile() {
  local file="$1"

  if [ -e "$file" ]; then
    echo "    unexpected file: $file" >&2
    return 1
  fi
}

function assertContains() {
  local expected="$1"
  local file="$2"

  if ! grep -Fq "$expected" "$file"; then
    echo "    '$expected' not found in $file" >&2
    return 1
  fi
}

function fileCount() {
  find "$1" -type f -name "$2" | wc -l | tr -d ' '
}

function assertSameFile() {
  if ! cmp "$1" "$2"; then
    echo "    unexpected content in $3" >&2
    return 1
  fi
}

function assertSnapshot() {
  assertSameFile "$TEST_STATE_DIR/previous" "$TEST_OUTPUT_DIR/urls.txt" "snapshot after $1"
}

function testOutputPaths() {
  local outputRoot
  local safeTarget
  local mode

  beginCase unsafe-output-root
  outputRoot="$TEST_STATE_DIR/output"
  safeTarget="$TEST_STATE_DIR/keep"
  mkdir "$safeTarget" || return 1
  printf 'keep me\n' > "$safeTarget/marker"
  # Relocate both the output root and the temporary run directory.
  useCliCopy "s#/tmp/site#$outputRoot#g" || return 1
  ln -s "$safeTarget" "$outputRoot" || return 1
  runCli "$TEST_BASE_URL/flat"
  assertNotEqual 0 "$CLI_STATUS" "symlinked root status" || return 1
  assertContains "Refusing unsafe output directory" "$TEST_STATE_DIR/stderr" || return 1
  assertContains "keep me" "$safeTarget/marker" || return 1
  assertEqual 0 "$(wc -l < "$TEST_STATE_DIR/calls" | tr -d ' ')" "unsafe root fetch count" || return 1
  rm "$outputRoot"
  printf 'keep me\n' > "$outputRoot"
  runCli "$TEST_BASE_URL/flat"
  assertNotEqual 0 "$CLI_STATUS" "non-directory root status" || return 1
  assertContains "keep me" "$outputRoot" || return 1
  rm "$outputRoot"
  mkdir -m 755 "$outputRoot" || return 1
  runCli "$TEST_BASE_URL/flat"
  assertEqual 0 "$CLI_STATUS" "private output root status" || return 1
  mode="$(stat -f '%Lp' "$outputRoot" 2>/dev/null)" || mode="$(stat -c '%a' "$outputRoot")"
  assertEqual 700 "$mode" "private output root mode" || return 1

  mv "$outputRoot/$TEST_DOMAIN" "$TEST_STATE_DIR/normal" || return 1
  ln -s "$safeTarget" "$outputRoot/$TEST_DOMAIN" || return 1
  runCli "$TEST_BASE_URL/flat"
  assertNotEqual 0 "$CLI_STATUS" "symlinked domain status" || return 1
  assertContains "Refusing to replace unsafe output path" "$TEST_STATE_DIR/stderr" || return 1
  assertContains "keep me" "$safeTarget/marker" || return 1
  assertNoFile "$safeTarget/urls.txt"
}

function testNestedDeduplication() {
  beginCase nested
  runCli "$TEST_BASE_URL/index"
  assertEqual 0 "$CLI_STATUS" "nested sitemap status" || return 1
  assertEqual 1 "$(grep -Fxc "$TEST_BASE_URL/child" "$TEST_STATE_DIR/calls")" "child fetch count" || return 1
  assertEqual 2 "$(fileCount "$TEST_OUTPUT_DIR" '*.xml')" "nested sitemap files" || return 1
  printf '%s/article.xml\n' "$TEST_BASE_URL" | assertSameFile - "$TEST_OUTPUT_DIR/urls.txt" "nested page"
}

function testConcurrencyLimit() {
  beginCase concurrency
  mkdir "$TEST_STATE_DIR/workers" || return 1
  # Observe each batch at the wait boundary, independent of worker scheduling.
  useCliCopy '/^function waitForJobs() {/a\
  echo "$#" >> "$TEST_STATE_DIR/batches"
' || return 1
  assertContains 'TEST_STATE_DIR/batches' "$TEST_CLI" || return 1
  runCli "$TEST_BASE_URL/batch-index"
  if [ -e "$TEST_STATE_DIR/workers/timeout" ]; then
    echo "    five child requests did not overlap" >&2
    return 1
  fi
  assertEqual 0 "$CLI_STATUS" "nested sitemap status" || return 1
  assertEqual 5 "$(fileCount "$TEST_STATE_DIR/workers" '[0-9]*')" "concurrent child fetches" || return 1
  assertEqual $'1\n5\n1' "$(cat "$TEST_STATE_DIR/batches")" "index and child batch sizes" || return 1
  assertEqual 7 "$(fileCount "$TEST_OUTPUT_DIR" '*.xml')" "saved sitemap count" || return 1
  printf '%s\n' "$TEST_BASE_URL"/page-{1..6} | assertSameFile - "$TEST_OUTPUT_DIR/urls.txt" "pages from all six children"
}

function testSnapshotReplacement() {
  beginCase snapshots
  runCli "$TEST_BASE_URL/flat"
  assertEqual 0 "$CLI_STATUS" "flat sitemap status" || return 1
  printf '%s\n' "$TEST_BASE_URL/one" "$TEST_BASE_URL/two?a=1&b=2" | assertSameFile - "$TEST_OUTPUT_DIR/urls.txt" "flat URLs" || return 1
  assertEqual 1 "$(fileCount "$TEST_OUTPUT_DIR" '*.xml')" "flat sitemap files" || return 1
  cp "$TEST_OUTPUT_DIR/urls.txt" "$TEST_STATE_DIR/previous" || return 1

  runCli "$TEST_BASE_URL/failure"
  assertNotEqual 0 "$CLI_STATUS" "failed fetch status" || return 1
  assertSnapshot "failed fetch" || return 1

  runCli "$TEST_BASE_URL/child"
  assertEqual 0 "$CLI_STATUS" "nonempty replacement" || return 1
  printf '%s/article.xml\n' "$TEST_BASE_URL" | assertSameFile - "$TEST_OUTPUT_DIR/urls.txt" "replacement URLs" || return 1

  runCli "$TEST_BASE_URL/empty"
  assertEqual 0 "$CLI_STATUS" "empty replacement" || return 1
  assertEqual 1 "$(fileCount "$TEST_OUTPUT_DIR" '*.xml')" "empty replacement files" || return 1
  assertNoFile "$TEST_OUTPUT_DIR/urls.txt"
}

function testHttpAndWww() {
  beginCase http-www
  TEST_BASE_URL="http://www.$TEST_DOMAIN"
  runCli "$TEST_BASE_URL/flat"
  assertEqual 0 "$CLI_STATUS" "HTTP sitemap status" || return 1
  printf '%s\n' "$TEST_BASE_URL/one" "$TEST_BASE_URL/two?a=1&b=2" | assertSameFile - "$TEST_OUTPUT_DIR/urls.txt" "www normalization"
}

function testEmptySitemap() {
  beginCase empty
  runCli "$TEST_BASE_URL/empty"
  assertEqual 0 "$CLI_STATUS" "empty sitemap status" || return 1
  assertEqual 1 "$(fileCount "$TEST_OUTPUT_DIR" '*.xml')" "empty sitemap files" || return 1
  assertNoFile "$TEST_OUTPUT_DIR/urls.txt"
}

function testUtf8Bom() {
  beginCase bom
  runCli "$TEST_BASE_URL/bom"
  assertEqual 0 "$CLI_STATUS" "UTF-8 BOM with declaration" || return 1
  printf '%s\n' "$TEST_BASE_URL/one" "$TEST_BASE_URL/two?a=1&b=2" | assertSameFile - "$TEST_OUTPUT_DIR/urls.txt" "BOM URLs" || return 1
  runCli "$TEST_BASE_URL/bom-no-declaration"
  assertEqual 0 "$CLI_STATUS" "UTF-8 BOM without declaration" || return 1
  assertNoFile "$TEST_OUTPUT_DIR/urls.txt"
}

function testInvalidArguments() {
  beginCase unsafe-urls

  runCli
  assertNotEqual 0 "$CLI_STATUS" "missing arguments status" || return 1
  assertContains "Pass a Site Map URL" "$TEST_STATE_DIR/stderr" || return 1

  runCli "ftp://$TEST_DOMAIN/flat"
  assertNotEqual 0 "$CLI_STATUS" "unsupported scheme status" || return 1

  runCli "https://fixture-user@$TEST_DOMAIN/flat"
  assertNotEqual 0 "$CLI_STATUS" "credential URL status" || return 1

  assertEqual 0 "$(wc -l < "$TEST_STATE_DIR/calls" | tr -d ' ')" "unsafe URL fetch count" || return 1
  assertNoFile "$TEST_OUTPUT_DIR/urls.txt"
}

function testXmlAndGzip() {
  beginCase xml-gzip
  runCli "$TEST_BASE_URL/namespace-gzip"
  assertEqual 0 "$CLI_STATUS" "gzip sitemap status" || return 1
  assertEqual "$TEST_BASE_URL/page?a=1&b=2" "$(cat "$TEST_OUTPUT_DIR/urls.txt")" "only page locations" || return 1
  assertEqual 1 "$(fileCount "$TEST_OUTPUT_DIR" '*.xml')" "decompressed XML count" || return 1
  sed "s#__BASE_URL__#$TEST_BASE_URL#g" "$fixtureDir/namespace-image.xml" | assertSameFile - "$TEST_OUTPUT_DIR"/*.xml "decompressed XML"
}

function testMixedDomainUrls() {
  local secondaryDir

  beginCase mixed
  export TEST_SECONDARY_DOMAIN="sitescrape-test-$runId-secondary.example.test"
  secondaryDir="/tmp/site/$TEST_SECONDARY_DOMAIN"
  printf "%s\n" "$secondaryDir" >> "$testRoot/output-dirs"

  runCli "$TEST_BASE_URL/large-mixed"
  assertEqual 0 "$CLI_STATUS" "mixed sitemap status" || return 1
  # Each domain has 600 distinct pages followed by a repeat of the first.
  printf '%s\n' "$TEST_BASE_URL"/primary-{1..600} "$TEST_BASE_URL/primary-1" \
    | assertSameFile - "$TEST_OUTPUT_DIR/urls.txt" "primary URLs" || return 1
  printf '%s\n' "https://$TEST_SECONDARY_DOMAIN"/secondary-{1..600} "https://$TEST_SECONDARY_DOMAIN/secondary-1" \
    | assertSameFile - "$secondaryDir/urls.txt" "secondary URLs"
}

function testRejectedInputsPreserveSnapshot() {
  local path

  beginCase rejected
  runCli "$TEST_BASE_URL/flat"
  assertEqual 0 "$CLI_STATUS" "seed snapshot status" || return 1
  cp "$TEST_OUTPUT_DIR/urls.txt" "$TEST_STATE_DIR/previous" || return 1

  # unsafe-scheme-page reuses an already accepted host, so its scheme must still be checked.
  for path in unsafe-page unsafe-scheme-page corrupt-gzip doctype incomplete-doctype ebcdic-doctype utf7-doctype utf7-padded-doctype \
    utf16 utf16-valid malformed html; do
    runCli "$TEST_BASE_URL/$path"
    assertNotEqual 0 "$CLI_STATUS" "$path status" || return 1
    case "$path" in
      incomplete-doctype) assertContains "DOCTYPE is not supported" "$TEST_STATE_DIR/stderr" || return 1 ;;
      utf16-valid) assertContains "Unsupported sitemap encoding" "$TEST_STATE_DIR/stderr" || return 1 ;;
    esac
    assertSnapshot "$path" || return 1
  done
}

function testParserLimits() {
  local path
  local utf8Locale

  beginCase parser-limits
  # Exercise the byte guard in a multibyte locale when one is available.
  utf8Locale="$(locale -a 2>/dev/null | grep -Ei '^(C|en_US)\.utf-?8$' | head -n 1)"
  for path in many-locations long-location long-bytes; do
    if [ "$path" = long-bytes ] && [ -n "$utf8Locale" ]; then
      LC_ALL="$utf8Locale" runCli "$TEST_BASE_URL/$path"
    else
      runCli "$TEST_BASE_URL/$path"
    fi
    assertNotEqual 0 "$CLI_STATUS" "$path status" || return 1
    case "$path" in
      many-locations) assertContains "exceeds 50000 locations" "$TEST_STATE_DIR/stderr" || return 1 ;;
      long-location) assertContains "exceeds 2048 characters" "$TEST_STATE_DIR/stderr" || return 1 ;;
      long-bytes) assertContains "exceeds 2048 bytes" "$TEST_STATE_DIR/stderr" || return 1 ;;
    esac
    assertNoFile "$TEST_OUTPUT_DIR/urls.txt" || return 1
  done
}

function testDestinationBoundaries() {
  local destination

  beginCase destinations
  # A rejected port or hostname could otherwise publish to another /tmp/site directory on regression.
  useCliCopy "s#/tmp/site#$TEST_STATE_DIR/output#g" || return 1
  TEST_OUTPUT_DIR="$TEST_STATE_DIR/output/$TEST_DOMAIN"
  runCli "$TEST_BASE_URL/child"
  assertEqual 0 "$CLI_STATUS" "destination seed status" || return 1
  cp "$TEST_OUTPUT_DIR/urls.txt" "$TEST_STATE_DIR/previous" || return 1
  for destination in 'http://127.0.0.1:65532/empty' 'https://other.example.test/empty' \
    "http://$TEST_DOMAIN/empty" "https://$TEST_DOMAIN:443/empty" "https://www.$TEST_DOMAIN/empty" \
    "https://$TEST_DOMAIN.evil.example.test/empty" 'ftp://other.example.test/empty'; do
    : > "$TEST_STATE_DIR/calls"
    export TEST_NESTED_URL="$destination"
    runCli "$TEST_BASE_URL/nested-destination"
    assertNotEqual 0 "$CLI_STATUS" "cross-origin child $destination" || return 1
    assertEqual "$TEST_BASE_URL/nested-destination" "$(cat "$TEST_STATE_DIR/calls")" "requests for $destination" || return 1
    assertSnapshot "$destination" || return 1
  done

  : > "$TEST_STATE_DIR/calls"
  runCli "$TEST_BASE_URL/redirect"
  assertNotEqual 0 "$CLI_STATUS" "redirect with XML body status" || return 1
  assertEqual "$TEST_BASE_URL/redirect" "$(cat "$TEST_STATE_DIR/calls")" "redirect requests" || return 1
  assertSnapshot redirect || return 1

  # An explicitly supplied URL is already approved, even on another origin.
  export TEST_NESTED_URL="https://www.$TEST_DOMAIN/empty"
  : > "$TEST_STATE_DIR/calls"
  runCli "$TEST_BASE_URL/nested-destination" "$TEST_NESTED_URL"
  assertEqual 0 "$CLI_STATUS" "explicit cross-origin input status" || return 1
  assertEqual 2 "$(wc -l < "$TEST_STATE_DIR/calls" | tr -d ' ')" "explicit input fetch count" || return 1

  # Check the transport contract as well as the fake responses.
  if grep -E -- '^-[^-]*L|^--(location(-trusted)?|follow)(=|$)' "$TEST_STATE_DIR"/curl-arguments-* >/dev/null; then
    echo "    sitemap transport follows redirects" >&2
    return 1
  fi
  assertContains '=http,https' "$(find "$TEST_STATE_DIR" -name 'curl-arguments-*' -print -quit)"
}

function testResourceLimits() {
  local path

  beginCase limits
  # Exercise the real controls with small budgets instead of creating large artifacts.
  useCliCopy -e 's/^maxFileKiB=10240$/maxFileKiB=4/' \
    -e 's/^maxSitemaps=256$/maxSitemaps=8/' -e 's/^maxDepth=10$/maxDepth=3/' || return 1
  runCli "$TEST_BASE_URL/deep-1"
  assertEqual 0 "$CLI_STATUS" "three nested levels at the depth limit" || return 1
  runCli "$TEST_BASE_URL/flat"
  assertEqual 0 "$CLI_STATUS" "limit seed status" || return 1
  cp "$TEST_OUTPUT_DIR/urls.txt" "$TEST_STATE_DIR/previous" || return 1
  for path in too-large gzip-bomb nested-gzip wide deep-0; do
    runCli "$TEST_BASE_URL/$path"
    assertNotEqual 0 "$CLI_STATUS" "$path limit status" || return 1
    case "$path" in
      gzip-bomb) assertContains 'Unable to decompress sitemap' "$TEST_STATE_DIR/stderr" || return 1 ;;
      nested-gzip) assertContains 'Unsupported sitemap document' "$TEST_STATE_DIR/stderr" || return 1 ;;
      wide|deep-0) assertContains 'Sitemap discovery limit exceeded' "$TEST_STATE_DIR/stderr" || return 1 ;;
    esac
    assertSnapshot "$path" || return 1
  done

  useCliCopy -e 's/^maxTotalBytes=104857600$/maxTotalBytes=1500/' -e 's/^maxLocations=100000$/maxLocations=3/' || return 1
  runCli "$TEST_BASE_URL/padded" "$TEST_BASE_URL/padded?second"
  assertNotEqual 0 "$CLI_STATUS" "aggregate byte status" || return 1
  assertContains 'Total sitemap byte limit exceeded' "$TEST_STATE_DIR/stderr" || return 1
  assertSnapshot "aggregate byte limit" || return 1
  runCli "$TEST_BASE_URL/flat" "$TEST_BASE_URL/flat?second"
  assertNotEqual 0 "$CLI_STATUS" "aggregate location status" || return 1
  assertContains 'Total location limit exceeded' "$TEST_STATE_DIR/stderr" || return 1
  assertSnapshot "aggregate location limit"
}

function testLargeLogAndPageSpaces() {
  local status=0

  beginCase large-log
  # Sparse test-owned log: exceeding the worker file cap must not prevent logging.
  dd if=/dev/zero of="$TEST_STATE_DIR/stdout" bs=1024 count=0 seek=11264 2>/dev/null || return 1
  HOME="$TEST_STATE_DIR/home" PATH="$fakeBin:$PATH" "$TEST_CLI" "$TEST_BASE_URL/spaced-page" \
    >> "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr" || status=$?
  assertEqual 0 "$status" "large log status" || return 1
  assertEqual "$TEST_BASE_URL/page name" "$(cat "$TEST_OUTPUT_DIR/urls.txt")" "unfetched page path space"
}

function beginInstallCase() {
  beginCase "$1"
  INSTALL_BIN="$TEST_STATE_DIR/$2"
  INSTALL_PATH="$TEST_STATE_DIR/dependencies:$INSTALL_BIN:$PATH"
  mkdir -p "$TEST_STATE_DIR/dependencies" "$INSTALL_BIN" || return 1
  ln -s "$fakeBin/install-curl" "$TEST_STATE_DIR/dependencies/curl" || return 1
  unset TEST_INSTALL_RELEASE_API_FAIL TEST_INSTALL_RELEASE_PARTIAL TEST_INSTALL_RELEASE_PREFIX TEST_INSTALL_PAYLOAD_FAIL TEST_INSTALL_PAYLOAD
  export TEST_INSTALL_RELEASE_TAG=v9.8.7
  export TEST_INSTALL_CURL_LOG="$TEST_STATE_DIR/download-url"
  export TEST_INSTALL_RELEASE_API_URL="https://api.github.com/repos/frittlechasm/sitescrape/releases/latest"
}

function assertInstalled() {
  if [ ! -f "$INSTALL_BIN/sitescrape" ] || [ ! -x "$INSTALL_BIN/sitescrape" ]; then
    echo "    missing executable at $INSTALL_BIN/sitescrape" >&2
    return 1
  fi
  assertSameFile "$1" "$INSTALL_BIN/sitescrape" "installed executable"
}

function beginUpdateCase() {
  beginInstallCase "$1" bin || return 1
  cp "$TEST_CLI" "$INSTALL_BIN/sitescrape"
}

function testUpdate() {
  local replacement

  beginUpdateCase update || return 1
  replacement="$TEST_STATE_DIR/replacement"
  printf '%s\n' '#!/bin/bash' 'echo updated' > "$replacement"

  TEST_INSTALL_SOURCE="$repoDir/install.sh" TEST_INSTALL_PAYLOAD="$replacement" \
    SITESCRAPE_INSTALL_SOURCE="$replacement" PATH="$INSTALL_PATH" runCommand "$INSTALL_BIN/sitescrape" update
  assertEqual 0 "$CLI_STATUS" "update status" || return 1
  assertInstalled "$replacement" || return 1
  assertContains "sitescrape is up to date." "$TEST_STATE_DIR/stdout" || return 1
  assertEqual "https://github.com/frittlechasm/sitescrape/releases/latest
https://raw.githubusercontent.com/frittlechasm/sitescrape/v9.8.7/install.sh
https://raw.githubusercontent.com/frittlechasm/sitescrape/v9.8.7/sitescrape" "$(cat "$TEST_INSTALL_CURL_LOG")" "pinned update requests"
}

function testUpdatePreservesExecutable() {
  beginUpdateCase update-invalid || return 1
  printf '%s\n' '#!/bin/bash' 'if then' > "$TEST_STATE_DIR/invalid"

  TEST_INSTALL_SOURCE="$TEST_STATE_DIR/invalid" PATH="$INSTALL_PATH" runCommand "$INSTALL_BIN/sitescrape" update
  assertNotEqual 0 "$CLI_STATUS" "invalid update status" || return 1
  assertContains "Downloaded sitescrape installer failed validation" "$TEST_STATE_DIR/stderr" || return 1
  assertInstalled "$TEST_CLI" || return 1

  TEST_INSTALL_SOURCE="$repoDir/install.sh" TEST_INSTALL_PAYLOAD_FAIL=1 PATH="$INSTALL_PATH" runCommand "$INSTALL_BIN/sitescrape" update
  assertNotEqual 0 "$CLI_STATUS" "interrupted update status" || return 1
  assertContains "Unable to download sitescrape from" "$TEST_STATE_DIR/stderr" || return 1
  assertInstalled "$TEST_CLI"
}

function testUpdateRejectsUnresolvedRelease() {
  local scenario

  beginUpdateCase update-release-failure || return 1
  for scenario in TEST_INSTALL_RELEASE_API_FAIL=1 TEST_INSTALL_RELEASE_PARTIAL=1 TEST_INSTALL_RELEASE_TAG=main \
    TEST_INSTALL_RELEASE_PREFIX=https://other.example.test/releases/tag/; do
    : > "$TEST_INSTALL_CURL_LOG"
    PATH="$INSTALL_PATH" runCommand env "$scenario" "$INSTALL_BIN/sitescrape" update
    assertNotEqual 0 "$CLI_STATUS" "$scenario update status" || return 1
    assertEqual "https://github.com/frittlechasm/sitescrape/releases/latest" "$(cat "$TEST_INSTALL_CURL_LOG")" "$scenario requests" || return 1
    assertInstalled "$TEST_CLI" || return 1
  done
}

function testLocalInstaller() {
  beginInstallCase installer bin || return 1
  PATH="$INSTALL_PATH" runCommand "$repoDir/install.sh" --source "$repoDir/sitescrape" --bin-dir "$INSTALL_BIN"
  assertEqual 0 "$CLI_STATUS" "local installer status" || return 1
  assertInstalled "$repoDir/sitescrape" || return 1
  assertContains "Installed sitescrape at: $INSTALL_BIN/sitescrape" "$TEST_STATE_DIR/stdout" || return 1
  assertContains "Uninstall with:" "$TEST_STATE_DIR/stdout" || return 1

  TEST_CLI="$INSTALL_BIN/sitescrape"
  runCli "$TEST_BASE_URL/flat"
  assertEqual 0 "$CLI_STATUS" "installed CLI status" || return 1
  printf '%s\n' "$TEST_BASE_URL/one" "$TEST_BASE_URL/two?a=1&b=2" | assertSameFile - "$TEST_OUTPUT_DIR/urls.txt" "installed CLI output" || return 1

  PATH="$INSTALL_PATH" runCommand "$repoDir/install.sh" --source "$repoDir/sitescrape" --bin-dir "$INSTALL_BIN"
  assertEqual 0 "$CLI_STATUS" "local reinstall status" || return 1
  assertInstalled "$repoDir/sitescrape"
}

function testInstallerPath() {
  beginCase installer-path
  INSTALL_BIN="$TEST_STATE_DIR/home/.local/bin"

  runCommand "$repoDir/install.sh" --source "$repoDir/sitescrape"
  assertNotEqual 0 "$CLI_STATUS" "default directory off PATH" || return 1
  assertContains "Install directory is not on PATH: $INSTALL_BIN" "$TEST_STATE_DIR/stderr" || return 1
  assertNoFile "$INSTALL_BIN/sitescrape" || return 1

  INSTALL_BIN="$TEST_STATE_DIR/bin"
  runCommand "$repoDir/install.sh" --source "$repoDir/sitescrape" --bin-dir "$INSTALL_BIN"
  assertEqual 0 "$CLI_STATUS" "explicit directory off PATH" || return 1
  assertContains "Warning: install directory is not on the current PATH" "$TEST_STATE_DIR/stderr" || return 1
  assertInstalled "$repoDir/sitescrape"
}

function testMissingDependencies() {
  local dependency
  local dependencyBin

  beginCase installer-dependencies
  dependencyBin="$TEST_STATE_DIR/dependencies"
  mkdir "$dependencyBin" || return 1
  for dependency in gzip od uname; do
    ln -s "$(command -v "$dependency")" "$dependencyBin/$dependency" || return 1
  done

  PATH="$dependencyBin" runCommand /bin/bash "$repoDir/install.sh" --source "$repoDir/sitescrape" --bin-dir "$TEST_STATE_DIR/bin"
  assertNotEqual 0 "$CLI_STATUS" "installer dependency status" || return 1
  assertContains "Missing required commands: curl xsltproc xmllint awk" "$TEST_STATE_DIR/stderr" || return 1
  assertContains "Install the missing dependencies" "$TEST_STATE_DIR/stderr" || return 1
  assertNoFile "$TEST_STATE_DIR/bin/sitescrape" || return 1

  ln -s "$fakeBin/curl" "$dependencyBin/curl" || return 1
  for dependency in xsltproc xmllint awk; do
    PATH="$dependencyBin" runCommand "$TEST_CLI" "$TEST_BASE_URL/flat"
    assertNotEqual 0 "$CLI_STATUS" "CLI missing $dependency" || return 1
    assertContains "Missing required command: $dependency" "$TEST_STATE_DIR/stderr" || return 1
    ln -s "$(command -v "$dependency")" "$dependencyBin/$dependency" || return 1
  done
}

function runRemoteInstaller() {
  PATH="$INSTALL_PATH" TEST_INSTALL_SOURCE="$repoDir/sitescrape" runCommand \
    env -u SITESCRAPE_INSTALL_SOURCE -u SITESCRAPE_INSTALL_URL -u SITESCRAPE_RELEASE_API_URL -u SITESCRAPE_RAW_BASE_URL \
    /bin/bash -s -- "$@" < "$repoDir/install.sh"
}

function assertReleaseRequests() {
  assertEqual "$TEST_INSTALL_RELEASE_API_URL
https://raw.githubusercontent.com/frittlechasm/sitescrape/v9.8.7/sitescrape" "$(cat "$TEST_INSTALL_CURL_LOG")" "$1"
}

function testInstallerDownloadsSource() {
  beginInstallCase installer-download home/.local/bin || return 1
  runRemoteInstaller
  assertEqual 0 "$CLI_STATUS" "remote installer status" || return 1
  assertInstalled "$repoDir/sitescrape" || return 1
  assertReleaseRequests "pinned installer requests"
}

function beginExistingInstall() {
  beginInstallCase "$1" bin || return 1
  printf '%s\n' '#!/bin/bash' 'echo existing' > "$TEST_STATE_DIR/existing" || return 1
  install -m 0755 "$TEST_STATE_DIR/existing" "$INSTALL_BIN/sitescrape"
}

function assertReleaseFailure() {
  assertNotEqual 0 "$CLI_STATUS" "$1 status" || return 1
  assertContains "$2" "$TEST_STATE_DIR/stderr" || return 1
  assertEqual "$TEST_INSTALL_RELEASE_API_URL" "$(cat "$TEST_INSTALL_CURL_LOG")" "$1 requests" || return 1
  assertInstalled "$TEST_STATE_DIR/existing"
}

function testInstallerReleaseFailure() {
  beginExistingInstall installer-release-failure || return 1
  TEST_INSTALL_RELEASE_API_FAIL=1 runRemoteInstaller --bin-dir "$INSTALL_BIN"
  assertReleaseFailure "failed release lookup" "Unable to determine the latest sitescrape release" || return 1

  : > "$TEST_INSTALL_CURL_LOG"
  TEST_INSTALL_RELEASE_PARTIAL=1 runRemoteInstaller --bin-dir "$INSTALL_BIN"
  assertReleaseFailure "partial release response" "Unable to determine the latest sitescrape release"
}

function testInstallerRejectsInvalidReleaseTag() {
  local tag
  beginExistingInstall installer-invalid-tag || return 1
  for tag in not-a-version main; do
    : > "$TEST_INSTALL_CURL_LOG"
    TEST_INSTALL_RELEASE_TAG="$tag" runRemoteInstaller --bin-dir "$INSTALL_BIN"
    assertReleaseFailure "$tag" "Latest sitescrape release has an invalid or missing tag" || return 1
  done
}

function testInstallerPayloadFailures() {
  local scenario
  beginExistingInstall installer-payload || return 1
  printf '%s\n' '#!/bin/bash' 'if then' > "$TEST_STATE_DIR/invalid"
  : > "$TEST_STATE_DIR/empty"
  for scenario in partial missing empty invalid; do
    : > "$TEST_INSTALL_CURL_LOG"
    if [ "$scenario" = partial ]; then
      TEST_INSTALL_PAYLOAD_FAIL=1 runRemoteInstaller --bin-dir "$INSTALL_BIN"
    else
      TEST_INSTALL_PAYLOAD="$TEST_STATE_DIR/$scenario" runRemoteInstaller --bin-dir "$INSTALL_BIN"
    fi
    assertNotEqual 0 "$CLI_STATUS" "$scenario payload status" || return 1
    assertReleaseRequests "$scenario payload requests" || return 1
    assertInstalled "$TEST_STATE_DIR/existing" || return 1
  done
}

function runTest() {
  local name="$1"
  local testFunction="$2"

  # Keep case-specific fixture exports local to the case.
  if ( "$testFunction" ); then
    passed=$((passed + 1))
    echo "PASS $name"
  else
    failed=$((failed + 1))
    echo "FAIL $name"
  fi
}

runTest "unsafe output paths and private root permissions" testOutputPaths
runTest "nested sitemap deduplication" testNestedDeduplication
runTest "five-worker concurrency limit and child results" testConcurrencyLimit
runTest "flat sitemap, failed fetch and snapshot replacement" testSnapshotReplacement
runTest "HTTP and www normalization" testHttpAndWww
runTest "empty sitemap" testEmptySitemap
runTest "UTF-8 byte-order marks" testUtf8Bom
runTest "missing arguments and unsafe URL rejection" testInvalidArguments
runTest "XML namespaces, entities, and gzip" testXmlAndGzip
runTest "large mixed-domain URL ordering and duplicates" testMixedDomainUrls
runTest "unsafe page and document failures preserve snapshots" testRejectedInputsPreserveSnapshot
runTest "parser limits on new output" testParserLimits
runTest "nested destination and redirect boundaries" testDestinationBoundaries
runTest "fetch, gzip and discovery budgets" testResourceLimits
runTest "large log and page path spaces" testLargeLogAndPageSpaces
runTest "release-pinned self-update" testUpdate
runTest "invalid installer and interrupted update preserve the executable" testUpdatePreservesExecutable
runTest "update rejects failed or untrusted release selection" testUpdateRejectsUnresolvedRelease
runTest "local install, installed CLI and reinstall" testLocalInstaller
runTest "default and explicit install directories off PATH" testInstallerPath
runTest "CLI and installer report missing dependencies" testMissingDependencies
runTest "installer downloads the pinned release" testInstallerDownloadsSource
runTest "failed release lookup preserves existing install" testInstallerReleaseFailure
runTest "invalid release tags preserve existing install" testInstallerRejectsInvalidReleaseTag
runTest "failed payloads preserve existing install" testInstallerPayloadFailures

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
