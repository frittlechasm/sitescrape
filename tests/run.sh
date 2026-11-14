#!/bin/bash

set -u

repoDir="$(cd "$(dirname "$0")/.." && pwd)"
fixtureDir="$repoDir/tests/fixtures"
fakeBin="$repoDir/tests/fake-bin"
testRoot="$(mktemp -d /tmp/sitescrape-tests.XXXXXX)" || exit 1
runId="$$-$RANDOM"
passed=0
failed=0

function cleanupTests() {
  local outputDir

  if [ -f "$testRoot/output-dirs" ]; then
    while IFS= read -r outputDir; do
      case "$outputDir" in
        /tmp/site/sitescrape-test-"$runId"-*.example.test)
          [ ! -d "$outputDir" ] || find "$outputDir" -depth -delete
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
  mkdir -p "$TEST_STATE_DIR/active" "$TEST_STATE_DIR/home"
  : > "$TEST_STATE_DIR/calls"
  printf "0\n" > "$TEST_STATE_DIR/max-active"
  printf "%s\n" "$TEST_OUTPUT_DIR" >> "$testRoot/output-dirs"
  export TEST_BASE_URL TEST_FIXTURE_DIR TEST_STATE_DIR
}

function runCli() {
  if HOME="$TEST_STATE_DIR/home" PATH="$fakeBin:$PATH" "$TEST_CLI" "$@" \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi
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

function assertFile() {
  local file="$1"

  if [ ! -f "$file" ]; then
    echo "    missing file: $file" >&2
    return 1
  fi
}

function assertExecutable() {
  local file="$1"

  if [ ! -x "$file" ]; then
    echo "    file is not executable: $file" >&2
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

function checksum() {
  cksum "$1" | sed 's/ .*//'
}

function testMissingArguments() {
  beginCase missing-arguments
  runCli
  assertNotEqual 0 "$CLI_STATUS" "missing arguments status" || return 1
  assertContains "Pass a Site Map URL" "$TEST_STATE_DIR/stderr"
}

function testFlatSitemap() {
  beginCase flat
  runCli "$TEST_BASE_URL/flat"
  assertEqual 0 "$CLI_STATUS" "flat sitemap status" || return 1
  assertFile "$TEST_OUTPUT_DIR/urls.txt" || return 1
  assertEqual "$TEST_BASE_URL/one" "$(sed -n '1p' "$TEST_OUTPUT_DIR/urls.txt")" "first URL" || return 1
  assertEqual "$TEST_BASE_URL/two?a=1&b=2" "$(sed -n '2p' "$TEST_OUTPUT_DIR/urls.txt")" "decoded URL" || return 1
  assertEqual 1 "$(fileCount "$TEST_OUTPUT_DIR" '*.xml')" "saved sitemap count"
}

function testUnsafeOutputRoot() {
  local outputRoot
  local safeTarget
  local isolatedCli
  local mode

  beginCase unsafe-output-root
  outputRoot="$TEST_STATE_DIR/output"
  safeTarget="$TEST_STATE_DIR/keep"
  isolatedCli="$TEST_STATE_DIR/sitescrape"
  mkdir "$safeTarget"
  printf 'keep me\n' > "$safeTarget/marker"
  # Relocate only the fixed output root so the test never replaces the real /tmp/site.
  sed "s#/tmp/site#$outputRoot#g" "$repoDir/sitescrape" > "$isolatedCli"
  ln -s "$safeTarget" "$outputRoot"
  if PATH="$fakeBin:$PATH" bash "$isolatedCli" "$TEST_BASE_URL/flat" \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    echo "    symlinked output root unexpectedly accepted" >&2
    return 1
  fi
  assertContains "Refusing unsafe output directory" "$TEST_STATE_DIR/stderr" || return 1
  assertContains "keep me" "$safeTarget/marker" || return 1
  assertEqual 0 "$(wc -l < "$TEST_STATE_DIR/calls" | tr -d ' ')" "unsafe root fetch count" || return 1
  rm "$outputRoot"
  printf 'keep me\n' > "$outputRoot"
  if PATH="$fakeBin:$PATH" bash "$isolatedCli" "$TEST_BASE_URL/flat" \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    echo "    non-directory output root unexpectedly accepted" >&2
    return 1
  fi
  assertContains "keep me" "$outputRoot" || return 1
  rm "$outputRoot"
  mkdir -m 755 "$outputRoot"
  PATH="$fakeBin:$PATH" bash "$isolatedCli" "$TEST_BASE_URL/flat" \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr" || return 1
  mode="$(stat -f '%Lp' "$outputRoot" 2>/dev/null)" || mode="$(stat -c '%a' "$outputRoot")"
  assertEqual 700 "$mode" "private output root mode"
}

function testSymlinkedDomainOutput() {
  beginCase symlinked-domain
  mkdir -p /tmp/site "$TEST_STATE_DIR/keep"
  printf 'keep me\n' > "$TEST_STATE_DIR/keep/marker"
  ln -s "$TEST_STATE_DIR/keep" "$TEST_OUTPUT_DIR"
  runCli "$TEST_BASE_URL/flat"
  assertNotEqual 0 "$CLI_STATUS" "symlinked domain status" || return 1
  assertContains "Refusing to replace unsafe output path" "$TEST_STATE_DIR/stderr" || return 1
  assertContains "keep me" "$TEST_STATE_DIR/keep/marker" || return 1
  assertNoFile "$TEST_STATE_DIR/keep/urls.txt"
}

function testNestedDeduplication() {
  beginCase nested
  runCli "$TEST_BASE_URL/index"
  assertEqual 0 "$CLI_STATUS" "nested sitemap status" || return 1
  assertEqual "$TEST_BASE_URL/article.xml" "$(sed -n '1p' "$TEST_OUTPUT_DIR/urls.txt")" "nested page URL" || return 1
  assertEqual 1 "$(grep -Fxc "$TEST_BASE_URL/child" "$TEST_STATE_DIR/calls")" "child fetch count" || return 1
  assertEqual 2 "$(fileCount "$TEST_OUTPUT_DIR" '*.xml')" "nested sitemap file count"
}

function testSnapshotReplacementAndFailure() {
  local previousChecksum

  beginCase snapshots
  runCli "$TEST_BASE_URL/flat"
  assertEqual 0 "$CLI_STATUS" "seed snapshot status" || return 1
  previousChecksum="$(checksum "$TEST_OUTPUT_DIR/urls.txt")"

  runCli "$TEST_BASE_URL/failure"
  assertNotEqual 0 "$CLI_STATUS" "failed fetch status" || return 1
  assertEqual "$previousChecksum" "$(checksum "$TEST_OUTPUT_DIR/urls.txt")" "snapshot after failed fetch" || return 1

  runCli "$TEST_BASE_URL/child"
  assertEqual 0 "$CLI_STATUS" "replacement status" || return 1
  assertEqual "$TEST_BASE_URL/article.xml" "$(sed -n '1p' "$TEST_OUTPUT_DIR/urls.txt")" "replacement URL" || return 1
  assertEqual 1 "$(wc -l < "$TEST_OUTPUT_DIR/urls.txt" | tr -d ' ')" "replacement line count"
}

function testHttpAndWww() {
  beginCase http-www
  TEST_BASE_URL="http://www.$TEST_DOMAIN"
  export TEST_BASE_URL
  runCli "$TEST_BASE_URL/flat"
  assertEqual 0 "$CLI_STATUS" "HTTP sitemap status" || return 1
  assertFile "$TEST_OUTPUT_DIR/urls.txt" || return 1
  assertEqual "$TEST_BASE_URL/one" "$(sed -n '1p' "$TEST_OUTPUT_DIR/urls.txt")" "HTTP page URL"
}

function testUnsafeUrls() {
  beginCase unsafe-urls

  runCli "ftp://$TEST_DOMAIN/flat"
  assertNotEqual 0 "$CLI_STATUS" "unsupported scheme status" || return 1

  runCli "https://fixture-user@$TEST_DOMAIN/flat"
  assertNotEqual 0 "$CLI_STATUS" "credential URL status" || return 1

  assertEqual 0 "$(wc -l < "$TEST_STATE_DIR/calls" | tr -d ' ')" "unsafe URL fetch count" || return 1
  assertNoFile "$TEST_OUTPUT_DIR/urls.txt"
}

function testXmlAndGzip() {
  local xmlFile
  local header

  beginCase xml-gzip
  runCli "$TEST_BASE_URL/namespace-gzip"
  assertEqual 0 "$CLI_STATUS" "gzip sitemap status" || return 1
  assertEqual "$TEST_BASE_URL/page?a=1&b=2" "$(sed -n '1p' "$TEST_OUTPUT_DIR/urls.txt")" "namespace URL" || return 1
  if grep -Fq "$TEST_BASE_URL/image.jpg" "$TEST_OUTPUT_DIR/urls.txt"; then
    echo "    image URL unexpectedly found in $TEST_OUTPUT_DIR/urls.txt" >&2
    return 1
  fi
  xmlFile="$(find "$TEST_OUTPUT_DIR" -type f -name '*.xml' -print -quit)"
  header="$(LC_ALL=C od -An -t x1 -N 2 "$xmlFile")"
  header="${header//[[:space:]]/}"
  assertNotEqual 1f8b "$header" "saved XML compression"
}

function testLargeMixedDomainUrls() {
  local expectedPrimary
  local expectedSecondary
  local number=1
  local secondaryOutputDir

  beginCase large
  expectedPrimary="$TEST_STATE_DIR/expected-primary"
  expectedSecondary="$TEST_STATE_DIR/expected-secondary"
  TEST_SECONDARY_DOMAIN="sitescrape-test-$runId-large-secondary.example.test"
  secondaryOutputDir="/tmp/site/$TEST_SECONDARY_DOMAIN"
  export TEST_SECONDARY_DOMAIN
  printf "%s\n" "$secondaryOutputDir" >> "$testRoot/output-dirs"
  while [ "$number" -le 600 ]; do
    printf '%s/primary-%s\n' "$TEST_BASE_URL" "$number" >> "$expectedPrimary"
    printf 'https://%s/secondary-%s\n' "$TEST_SECONDARY_DOMAIN" "$number" >> "$expectedSecondary"
    number=$((number + 1))
  done
  printf '%s/primary-1\n' "$TEST_BASE_URL" >> "$expectedPrimary"
  printf 'https://%s/secondary-1\n' "$TEST_SECONDARY_DOMAIN" >> "$expectedSecondary"

  runCli "$TEST_BASE_URL/large-mixed"
  assertEqual 0 "$CLI_STATUS" "large sitemap status" || return 1
  if ! cmp -s "$expectedPrimary" "$TEST_OUTPUT_DIR/urls.txt"; then
    echo "    primary-domain URL order or duplicates changed" >&2
    return 1
  fi
  if ! cmp -s "$expectedSecondary" "$secondaryOutputDir/urls.txt"; then
    echo "    secondary-domain URL order or duplicates changed" >&2
    return 1
  fi
}

function testUnsafePageUrlPreservesSnapshot() {
  local previousChecksum

  beginCase unsafe-page
  runCli "$TEST_BASE_URL/flat"
  assertEqual 0 "$CLI_STATUS" "unsafe page seed status" || return 1
  previousChecksum="$(checksum "$TEST_OUTPUT_DIR/urls.txt")"

  runCli "$TEST_BASE_URL/unsafe-page"
  assertNotEqual 0 "$CLI_STATUS" "unsafe page URL status" || return 1
  assertEqual "$previousChecksum" "$(checksum "$TEST_OUTPUT_DIR/urls.txt")" "snapshot after unsafe page URL"
}

function testUnsafeDocumentsPreserveSnapshot() {
  local previousChecksum
  local path

  beginCase unsafe
  runCli "$TEST_BASE_URL/flat"
  assertEqual 0 "$CLI_STATUS" "unsafe test seed status" || return 1
  previousChecksum="$(checksum "$TEST_OUTPUT_DIR/urls.txt")"

  for path in corrupt-gzip doctype ebcdic-doctype utf7-doctype utf7-padded-doctype utf16 malformed html; do
    runCli "$TEST_BASE_URL/$path"
    assertNotEqual 0 "$CLI_STATUS" "$path status" || return 1
    assertEqual "$previousChecksum" "$(checksum "$TEST_OUTPUT_DIR/urls.txt")" "snapshot after $path" || return 1
  done
}

function testEmptySitemap() {
  beginCase empty
  runCli "$TEST_BASE_URL/empty"
  assertEqual 0 "$CLI_STATUS" "empty sitemap status" || return 1
  assertEqual 1 "$(fileCount "$TEST_OUTPUT_DIR" '*.xml')" "empty sitemap file count" || return 1
  assertNoFile "$TEST_OUTPUT_DIR/urls.txt"
}

function testUtf8Bom() {
  beginCase bom
  runCli "$TEST_BASE_URL/bom"
  assertEqual 0 "$CLI_STATUS" "UTF-8 BOM with declaration status" || return 1
  assertEqual "$TEST_BASE_URL/one" "$(sed -n '1p' "$TEST_OUTPUT_DIR/urls.txt")" "BOM sitemap URL" || return 1
  runCli "$TEST_BASE_URL/bom-no-declaration"
  assertEqual 0 "$CLI_STATUS" "UTF-8 BOM without declaration status" || return 1
  assertNoFile "$TEST_OUTPUT_DIR/urls.txt"
}

function testConcurrencyLimit() {
  local maxActive

  beginCase concurrency
  runCli "$TEST_BASE_URL/batch-index"
  assertEqual 0 "$CLI_STATUS" "concurrency sitemap status" || return 1
  assertEqual 6 "$(wc -l < "$TEST_OUTPUT_DIR/urls.txt" | tr -d ' ')" "concurrency URL count" || return 1
  maxActive="$(sed -n '1p' "$TEST_STATE_DIR/max-active")"
  assertEqual 5 "$maxActive" "maximum concurrent fetches"
}

function testMissingDependency() {
  local dependencyBin

  beginCase missing-dependency
  dependencyBin="$TEST_STATE_DIR/bin"
  mkdir "$dependencyBin"
  ln -s "$fakeBin/curl" "$dependencyBin/curl"
  ln -s "$(command -v gzip)" "$dependencyBin/gzip"
  ln -s "$(command -v od)" "$dependencyBin/od"

  if PATH="$dependencyBin" "$repoDir/sitescrape" "$TEST_BASE_URL/flat" \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi
  assertNotEqual 0 "$CLI_STATUS" "missing dependency status" || return 1
  assertContains "Missing required command: xsltproc" "$TEST_STATE_DIR/stderr" || return 1
  ln -s "$(command -v xsltproc)" "$dependencyBin/xsltproc"
  if PATH="$dependencyBin" "$repoDir/sitescrape" "$TEST_BASE_URL/flat" \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi
  assertNotEqual 0 "$CLI_STATUS" "missing XML normalizer status" || return 1
  assertContains "Missing required command: xmllint" "$TEST_STATE_DIR/stderr"
}

function testDestinationBoundaries() {
  local destination
  local previousChecksum

  beginCase destinations
  runCli "$TEST_BASE_URL/flat"
  assertEqual 0 "$CLI_STATUS" "boundary seed status" || return 1
  previousChecksum="$(checksum "$TEST_OUTPUT_DIR/urls.txt")"
  for destination in 'http://127.0.0.1:65532/empty' 'https://other.example.test/empty' \
    "http://$TEST_DOMAIN/empty" "https://$TEST_DOMAIN:443/empty" \
    "https://$TEST_DOMAIN.evil.example.test/empty" 'ftp://other.example.test/empty'; do
    : > "$TEST_STATE_DIR/calls"
    export TEST_NESTED_URL="$destination"
    runCli "$TEST_BASE_URL/nested-destination"
    assertNotEqual 0 "$CLI_STATUS" "cross-origin child status" || return 1
    assertEqual 1 "$(wc -l < "$TEST_STATE_DIR/calls" | tr -d ' ')" "boundary request count" || return 1
    assertEqual "$previousChecksum" "$(checksum "$TEST_OUTPUT_DIR/urls.txt")" "boundary snapshot" || return 1
  done
  : > "$TEST_STATE_DIR/calls"
  runCli "$TEST_BASE_URL/redirect"
  assertNotEqual 0 "$CLI_STATUS" "redirect with XML body status" || return 1
  assertEqual 1 "$(wc -l < "$TEST_STATE_DIR/calls" | tr -d ' ')" "redirect request count" || return 1
  assertEqual "$previousChecksum" "$(checksum "$TEST_OUTPUT_DIR/urls.txt")" "redirect snapshot" || return 1
  # Check the transport contract as well as the fake responses.
  if grep -E -- '\-fsSL|^--location$|^-L$' "$TEST_STATE_DIR"/curl-arguments-* >/dev/null; then
    echo "    sitemap transport follows redirects" >&2
    return 1
  fi
  assertContains '=http,https' "$(find "$TEST_STATE_DIR" -name 'curl-arguments-*' -print -quit)"
}

function testResourceLimits() {
  local path
  local previousChecksum

  beginCase limits
  # Exercise the real controls with small budgets instead of creating large artifacts.
  TEST_CLI="$TEST_STATE_DIR/sitescrape"
  sed -e 's/^maxFileKiB=10240$/maxFileKiB=4/' \
    -e 's/^maxSitemaps=256$/maxSitemaps=8/' -e 's/^maxDepth=10$/maxDepth=3/' \
    -e 's/^maxTotalBytes=104857600$/maxTotalBytes=1500/' \
    "${SITESCRAPE_TEST_CLI:-$repoDir/sitescrape}" > "$TEST_CLI"
  chmod +x "$TEST_CLI"
  runCli "$TEST_BASE_URL/flat"
  assertEqual 0 "$CLI_STATUS" "limit seed status" || return 1
  previousChecksum="$(checksum "$TEST_OUTPUT_DIR/urls.txt")"
  for path in too-large gzip-bomb nested-gzip wide deep-0; do
    runCli "$TEST_BASE_URL/$path"
    assertNotEqual 0 "$CLI_STATUS" "$path limit status" || return 1
    case "$path" in
      gzip-bomb) assertContains 'Unable to decompress sitemap' "$TEST_STATE_DIR/stderr" || return 1 ;;
      nested-gzip) assertContains 'Unsupported sitemap document' "$TEST_STATE_DIR/stderr" || return 1 ;;
      wide|deep-0) assertContains 'Sitemap discovery limit exceeded' "$TEST_STATE_DIR/stderr" || return 1 ;;
    esac
    assertEqual "$previousChecksum" "$(checksum "$TEST_OUTPUT_DIR/urls.txt")" "$path snapshot" || return 1
  done
  runCli "$TEST_BASE_URL/padded" "$TEST_BASE_URL/padded?second"
  assertNotEqual 0 "$CLI_STATUS" "aggregate byte status" || return 1
  assertContains 'Total sitemap byte limit exceeded' "$TEST_STATE_DIR/stderr" || return 1
  sed 's/^maxLocations=100000$/maxLocations=3/' "$TEST_CLI" > "$TEST_CLI.next"
  mv "$TEST_CLI.next" "$TEST_CLI"
  chmod +x "$TEST_CLI"
  runCli "$TEST_BASE_URL/flat" "$TEST_BASE_URL/flat?second"
  assertNotEqual 0 "$CLI_STATUS" "aggregate location status" || return 1
  assertContains 'Total location limit exceeded' "$TEST_STATE_DIR/stderr" || return 1
  assertEqual "$previousChecksum" "$(checksum "$TEST_OUTPUT_DIR/urls.txt")" "aggregate limit snapshot"
}

function testExplicitCrossOriginInput() {
  beginCase explicit-origin
  export TEST_NESTED_URL="https://www.$TEST_DOMAIN/empty"
  runCli "$TEST_BASE_URL/nested-destination" "$TEST_NESTED_URL"
  assertEqual 0 "$CLI_STATUS" "explicit cross-origin input status" || return 1
  assertEqual 2 "$(wc -l < "$TEST_STATE_DIR/calls" | tr -d ' ')" "explicit input fetch count"
}

function testLargeLogAndPageSpaces() {
  beginCase large-log
  # Sparse test-owned log: exceeding the worker file cap must not prevent logging.
  dd if=/dev/zero of="$TEST_STATE_DIR/stdout" bs=1024 count=0 seek=11264 2>/dev/null || return 1
  if HOME="$TEST_STATE_DIR/home" PATH="$fakeBin:$PATH" "$TEST_CLI" "$TEST_BASE_URL/spaced-page" \
    >> "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi
  assertEqual 0 "$CLI_STATUS" "large log status" || return 1
  assertEqual "$TEST_BASE_URL/page name" "$(cat "$TEST_OUTPUT_DIR/urls.txt")" "unfetched page path space"
}

function testParserLimits() {
  local path
  beginCase parser-limits
  for path in many-locations long-location; do
    runCli "$TEST_BASE_URL/$path"
    assertNotEqual 0 "$CLI_STATUS" "$path status" || return 1
    assertNoFile "$TEST_OUTPUT_DIR/urls.txt" || return 1
  done
}

function testUpdate() {
  local dependencyBin
  local installBin
  local replacement

  beginCase update
  dependencyBin="$TEST_STATE_DIR/dependencies"
  installBin="$TEST_STATE_DIR/bin"
  replacement="$TEST_STATE_DIR/replacement"
  mkdir "$dependencyBin" "$installBin"
  ln -s "$fakeBin/install-curl" "$dependencyBin/curl"
  cp "$repoDir/sitescrape" "$installBin/sitescrape"
  chmod +x "$installBin/sitescrape"
  cat > "$replacement" <<'REPLACEMENT'
#!/bin/bash
echo "updated sitescrape"
REPLACEMENT

  if TEST_INSTALL_SOURCE="$repoDir/install.sh" \
    TEST_INSTALL_PAYLOAD="$replacement" \
    TEST_INSTALL_CURL_LOG="$TEST_STATE_DIR/download-url" \
    SITESCRAPE_INSTALL_SOURCE="$replacement" \
    HOME="$TEST_STATE_DIR/home" \
    PATH="$dependencyBin:$installBin:$PATH" \
    "$installBin/sitescrape" update \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi

  assertEqual 0 "$CLI_STATUS" "update status" || return 1
  if ! cmp -s "$replacement" "$installBin/sitescrape"; then
    echo "    updated CLI differs from the latest release" >&2
    return 1
  fi
  assertExecutable "$installBin/sitescrape" || return 1
  assertEqual "https://github.com/frittlechasm/sitescrape/releases/latest" \
    "$(sed -n '1p' "$TEST_STATE_DIR/download-url")" "update release lookup" || return 1
  assertEqual "https://raw.githubusercontent.com/frittlechasm/sitescrape/v9.8.7/install.sh" \
    "$(sed -n '2p' "$TEST_STATE_DIR/download-url")" "pinned update installer URL" || return 1
  assertEqual "https://raw.githubusercontent.com/frittlechasm/sitescrape/v9.8.7/sitescrape" \
    "$(sed -n '3p' "$TEST_STATE_DIR/download-url")" "pinned update payload URL" || return 1
  assertEqual 3 "$(wc -l < "$TEST_STATE_DIR/download-url" | tr -d ' ')" "update request count" || return 1
  assertContains "sitescrape is up to date." "$TEST_STATE_DIR/stdout"
}

function testUpdateRejectsInvalidInstaller() {
  local dependencyBin
  local installBin
  local invalidInstaller
  local previousChecksum

  beginCase update-invalid
  dependencyBin="$TEST_STATE_DIR/dependencies"
  installBin="$TEST_STATE_DIR/bin"
  invalidInstaller="$TEST_STATE_DIR/invalid-installer"
  mkdir "$dependencyBin" "$installBin"
  ln -s "$fakeBin/install-curl" "$dependencyBin/curl"
  cp "$repoDir/sitescrape" "$installBin/sitescrape"
  chmod +x "$installBin/sitescrape"
  printf '%s\n' '#!/bin/bash' 'if then' > "$invalidInstaller"
  previousChecksum="$(checksum "$installBin/sitescrape")"

  if TEST_INSTALL_SOURCE="$invalidInstaller" \
    HOME="$TEST_STATE_DIR/home" \
    PATH="$dependencyBin:$installBin:$PATH" \
    "$installBin/sitescrape" update \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi

  assertNotEqual 0 "$CLI_STATUS" "invalid update status" || return 1
  assertEqual "$previousChecksum" "$(checksum "$installBin/sitescrape")" "CLI after invalid update" || return 1
  assertContains "Downloaded sitescrape installer failed validation" "$TEST_STATE_DIR/stderr"
}

function testUpdateRejectsUnresolvedRelease() {
  local installBin
  local dependencyBin
  local previousChecksum
  local scenario
  local TEST_INSTALL_RELEASE_API_FAIL
  local TEST_INSTALL_RELEASE_TAG
  local TEST_INSTALL_RELEASE_PREFIX

  beginCase update-release-failure
  dependencyBin="$TEST_STATE_DIR/dependencies"
  installBin="$TEST_STATE_DIR/bin"
  mkdir "$dependencyBin" "$installBin"
  ln -s "$fakeBin/install-curl" "$dependencyBin/curl"
  cp "$repoDir/sitescrape" "$installBin/sitescrape"
  chmod +x "$installBin/sitescrape"
  previousChecksum="$(checksum "$installBin/sitescrape")"
  for scenario in lookup-failure invalid-tag foreign-release; do
    TEST_INSTALL_RELEASE_API_FAIL=0
    TEST_INSTALL_RELEASE_TAG=v9.8.7
    TEST_INSTALL_RELEASE_PREFIX=https://github.com/frittlechasm/sitescrape/releases/tag/
    case "$scenario" in
      lookup-failure) TEST_INSTALL_RELEASE_API_FAIL=1 ;;
      invalid-tag) TEST_INSTALL_RELEASE_TAG=main ;;
      foreign-release) TEST_INSTALL_RELEASE_PREFIX=https://other.example.test/releases/tag/ ;;
    esac
    : > "$TEST_STATE_DIR/download-url"
    if TEST_INSTALL_RELEASE_API_FAIL="$TEST_INSTALL_RELEASE_API_FAIL" \
      TEST_INSTALL_RELEASE_TAG="$TEST_INSTALL_RELEASE_TAG" \
      TEST_INSTALL_RELEASE_PREFIX="$TEST_INSTALL_RELEASE_PREFIX" \
      TEST_INSTALL_CURL_LOG="$TEST_STATE_DIR/download-url" \
      HOME="$TEST_STATE_DIR/home" PATH="$dependencyBin:$installBin:$PATH" \
      "$installBin/sitescrape" update > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
      echo "    update unexpectedly accepted $scenario" >&2
      return 1
    fi
    assertEqual "$previousChecksum" "$(checksum "$installBin/sitescrape")" "$scenario executable" || return 1
    assertEqual 1 "$(wc -l < "$TEST_STATE_DIR/download-url" | tr -d ' ')" "$scenario request count" || return 1
  done
}

function testInstaller() {
  local installBin

  beginCase installer
  installBin="$TEST_STATE_DIR/bin"
  mkdir "$installBin"

  if HOME="$TEST_STATE_DIR/home" PATH="$installBin:$PATH" "$repoDir/install.sh" --source "$repoDir/sitescrape" --bin-dir "$installBin" \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi

  assertEqual 0 "$CLI_STATUS" "installer status" || return 1
  assertFile "$installBin/sitescrape" || return 1
  assertExecutable "$installBin/sitescrape" || return 1
  if ! cmp -s "$repoDir/sitescrape" "$installBin/sitescrape"; then
    echo "    installed CLI differs from its source" >&2
    return 1
  fi
  assertContains "Installed sitescrape at: $installBin/sitescrape" "$TEST_STATE_DIR/stdout" || return 1
  assertContains "Uninstall with:" "$TEST_STATE_DIR/stdout" || return 1

  if PATH="$fakeBin:$PATH" "$installBin/sitescrape" "$TEST_BASE_URL/flat" \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi
  assertEqual 0 "$CLI_STATUS" "installed CLI status" || return 1
  assertEqual "$TEST_BASE_URL/one" "$(sed -n '1p' "$TEST_OUTPUT_DIR/urls.txt")" "installed CLI output" || return 1

  if HOME="$TEST_STATE_DIR/home" PATH="$installBin:$PATH" "$repoDir/install.sh" --source "$repoDir/sitescrape" --bin-dir "$installBin" \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi
  assertEqual 0 "$CLI_STATUS" "installer update status"
}

function testInstallerRequiresPath() {
  local installHome

  beginCase installer-path
  installHome="$TEST_STATE_DIR/home"
  mkdir -p "$installHome"

  if HOME="$installHome" "$repoDir/install.sh" --source "$repoDir/sitescrape" \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi

  assertNotEqual 0 "$CLI_STATUS" "installer PATH status" || return 1
  assertContains "Install directory is not on PATH: $installHome/.local/bin" "$TEST_STATE_DIR/stderr" || return 1
  assertNoFile "$installHome/.local/bin/sitescrape"
}

function testInstallerHonorsExplicitDirectory() {
  local installBin

  beginCase installer-explicit
  installBin="$TEST_STATE_DIR/bin"

  if HOME="$TEST_STATE_DIR/home" "$repoDir/install.sh" --source "$repoDir/sitescrape" --bin-dir "$installBin" \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi

  assertEqual 0 "$CLI_STATUS" "explicit install directory status" || return 1
  assertExecutable "$installBin/sitescrape" || return 1
  assertContains "Warning: install directory is not on the current PATH" "$TEST_STATE_DIR/stderr"
}

function testInstallerMissingDependencies() {
  local dependency
  local dependencyBin
  local installBin

  beginCase installer-dependencies
  dependencyBin="$TEST_STATE_DIR/dependencies"
  installBin="$TEST_STATE_DIR/install-bin"
  mkdir "$dependencyBin"

  for dependency in gzip od uname; do
    ln -s "$(command -v "$dependency")" "$dependencyBin/$dependency"
  done

  if HOME="$TEST_STATE_DIR/home" PATH="$dependencyBin:$installBin" /bin/bash "$repoDir/install.sh" --source "$repoDir/sitescrape" --bin-dir "$installBin" \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi

  assertNotEqual 0 "$CLI_STATUS" "installer dependency status" || return 1
  assertContains "Missing required commands: curl xsltproc xmllint" "$TEST_STATE_DIR/stderr" || return 1
  assertContains "Install the missing dependencies" "$TEST_STATE_DIR/stderr" || return 1
  assertNoFile "$installBin/sitescrape"
}

function testInstallerDownloadsSource() {
  local dependencyBin
  local expectedApiUrl
  local expectedUrl
  local installHome
  local installBin

  beginCase installer-download
  dependencyBin="$TEST_STATE_DIR/dependencies"
  installHome="$TEST_STATE_DIR/home"
  installBin="$installHome/.local/bin"
  expectedApiUrl="https://api.github.com/repos/frittlechasm/sitescrape/releases/latest"
  expectedUrl="https://raw.githubusercontent.com/frittlechasm/sitescrape/v9.8.7/sitescrape"
  mkdir -p "$dependencyBin" "$installBin"
  ln -s "$fakeBin/install-curl" "$dependencyBin/curl"

  if env -u SITESCRAPE_INSTALL_SOURCE -u SITESCRAPE_INSTALL_URL \
    -u SITESCRAPE_RELEASE_API_URL -u SITESCRAPE_RAW_BASE_URL \
    TEST_INSTALL_SOURCE="$repoDir/sitescrape" \
    TEST_INSTALL_CURL_LOG="$TEST_STATE_DIR/download-url" \
    TEST_INSTALL_RELEASE_API_URL="$expectedApiUrl" \
    TEST_INSTALL_RELEASE_TAG="v9.8.7" \
    HOME="$installHome" \
    PATH="$dependencyBin:$installBin:$PATH" \
    /bin/bash < "$repoDir/install.sh" \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi

  assertEqual 0 "$CLI_STATUS" "remote installer status" || return 1
  assertExecutable "$installBin/sitescrape" || return 1
  assertEqual "$expectedApiUrl" "$(sed -n '1p' "$TEST_STATE_DIR/download-url")" "release API URL" || return 1
  assertEqual "$expectedUrl" "$(sed -n '2p' "$TEST_STATE_DIR/download-url")" "download URL"
}

function testInstallerPreservesExistingOnReleaseApiFailure() {
  local dependencyBin
  local expectedApiUrl
  local installBin
  local previousChecksum

  beginCase installer-release-api-failure
  dependencyBin="$TEST_STATE_DIR/dependencies"
  expectedApiUrl="https://api.github.com/repos/frittlechasm/sitescrape/releases/latest"
  installBin="$TEST_STATE_DIR/bin"
  mkdir -p "$dependencyBin" "$installBin"
  ln -s "$fakeBin/install-curl" "$dependencyBin/curl"
  printf '%s\n' '#!/bin/bash' 'echo existing' > "$installBin/sitescrape"
  chmod +x "$installBin/sitescrape"
  previousChecksum="$(checksum "$installBin/sitescrape")"

  if env -u SITESCRAPE_INSTALL_SOURCE -u SITESCRAPE_INSTALL_URL \
    -u SITESCRAPE_RELEASE_API_URL -u SITESCRAPE_RAW_BASE_URL \
    TEST_INSTALL_CURL_LOG="$TEST_STATE_DIR/download-url" \
    TEST_INSTALL_RELEASE_API_URL="$expectedApiUrl" \
    TEST_INSTALL_RELEASE_API_FAIL=1 \
    HOME="$TEST_STATE_DIR/home" \
    PATH="$dependencyBin:$installBin:$PATH" \
    /bin/bash -s -- --bin-dir "$installBin" < "$repoDir/install.sh" \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi

  assertNotEqual 0 "$CLI_STATUS" "release API failure status" || return 1
  assertEqual "$previousChecksum" "$(checksum "$installBin/sitescrape")" "existing install after API failure" || return 1
  assertEqual 1 "$(wc -l < "$TEST_STATE_DIR/download-url" | tr -d ' ')" "release API request count" || return 1
  assertContains "Unable to determine the latest sitescrape release" "$TEST_STATE_DIR/stderr"
}

function testInstallerRejectsInvalidReleaseTag() {
  local dependencyBin
  local expectedApiUrl
  local installBin
  local previousChecksum

  beginCase installer-invalid-release-tag
  dependencyBin="$TEST_STATE_DIR/dependencies"
  expectedApiUrl="https://api.github.com/repos/frittlechasm/sitescrape/releases/latest"
  installBin="$TEST_STATE_DIR/bin"
  mkdir -p "$dependencyBin" "$installBin"
  ln -s "$fakeBin/install-curl" "$dependencyBin/curl"
  printf '%s\n' '#!/bin/bash' 'echo existing' > "$installBin/sitescrape"
  chmod +x "$installBin/sitescrape"
  previousChecksum="$(checksum "$installBin/sitescrape")"

  if env -u SITESCRAPE_INSTALL_SOURCE -u SITESCRAPE_INSTALL_URL \
    -u SITESCRAPE_RELEASE_API_URL -u SITESCRAPE_RAW_BASE_URL \
    TEST_INSTALL_CURL_LOG="$TEST_STATE_DIR/download-url" \
    TEST_INSTALL_RELEASE_API_URL="$expectedApiUrl" \
    TEST_INSTALL_RELEASE_TAG="not-a-version" \
    HOME="$TEST_STATE_DIR/home" \
    PATH="$dependencyBin:$installBin:$PATH" \
    /bin/bash -s -- --bin-dir "$installBin" < "$repoDir/install.sh" \
    > "$TEST_STATE_DIR/stdout" 2> "$TEST_STATE_DIR/stderr"; then
    CLI_STATUS=0
  else
    CLI_STATUS=$?
  fi

  assertNotEqual 0 "$CLI_STATUS" "invalid release tag status" || return 1
  assertEqual "$previousChecksum" "$(checksum "$installBin/sitescrape")" "existing install after invalid tag" || return 1
  assertEqual 1 "$(wc -l < "$TEST_STATE_DIR/download-url" | tr -d ' ')" "release API request count" || return 1
  assertContains "Latest sitescrape release has an invalid or missing tag" "$TEST_STATE_DIR/stderr"
}

function runTest() {
  local name="$1"
  local testFunction="$2"

  if "$testFunction"; then
    passed=$((passed + 1))
    echo "PASS $name"
  else
    failed=$((failed + 1))
    echo "FAIL $name"
  fi
}

runTest "missing arguments" testMissingArguments
runTest "flat sitemap" testFlatSitemap
runTest "unsafe output root and private permissions" testUnsafeOutputRoot
runTest "symlinked domain output is preserved" testSymlinkedDomainOutput
runTest "nested sitemap deduplication" testNestedDeduplication
runTest "snapshot replacement and failure" testSnapshotReplacementAndFailure
runTest "HTTP and www normalization" testHttpAndWww
runTest "unsafe URL rejection" testUnsafeUrls
runTest "XML namespaces, entities, and gzip" testXmlAndGzip
runTest "large mixed-domain URL ordering and duplicates" testLargeMixedDomainUrls
runTest "unsafe page URL preserves snapshot" testUnsafePageUrlPreservesSnapshot
runTest "unsafe document rejection" testUnsafeDocumentsPreserveSnapshot
runTest "empty sitemap" testEmptySitemap
runTest "UTF-8 byte-order marks" testUtf8Bom
runTest "five-worker concurrency limit" testConcurrencyLimit
runTest "missing dependency" testMissingDependency
runTest "nested destination and redirect boundaries" testDestinationBoundaries
runTest "fetch, gzip and discovery budgets" testResourceLimits
runTest "explicit cross-origin sitemap input" testExplicitCrossOriginInput
runTest "large log and page path spaces" testLargeLogAndPageSpaces
runTest "parser location limits" testParserLimits
runTest "self-update" testUpdate
runTest "invalid update installer" testUpdateRejectsInvalidInstaller
runTest "update rejects failed or untrusted release selection" testUpdateRejectsUnresolvedRelease
runTest "installer" testInstaller
runTest "installer requires a PATH directory" testInstallerRequiresPath
runTest "installer honors an explicit directory" testInstallerHonorsExplicitDirectory
runTest "installer reports missing dependencies" testInstallerMissingDependencies
runTest "installer downloads its source" testInstallerDownloadsSource
runTest "installer preserves existing install after release API failure" testInstallerPreservesExistingOnReleaseApiFailure
runTest "installer rejects an invalid latest release tag" testInstallerRejectsInvalidReleaseTag

echo
echo "$passed passed, $failed failed"
[ "$failed" -eq 0 ]
