# sitescrape

`sitescrape` downloads a sitemap and writes its page URLs to a text file. It follows nested sitemap indexes automatically.

## Usage

```bash
sitescrape https://example.com/sitemap.xml
```

Results are written to `/tmp/site/<domain>/`:

```text
/tmp/site/example.com/
├── urls.txt
└── <downloaded sitemap files>.xml
```

`urls.txt` contains one page URL per line. A successful run replaces the previous results for each domain processed by that command.

The output root must be a real directory owned by the current user. It is created or tightened to mode 0700.
Symlinked or foreign-owned output paths are rejected. Run the scraper as your normal user.

You can process more than one sitemap at once:

```bash
sitescrape https://example.com/sitemap.xml https://example.org/sitemap.xml
```

## Installation

Install the latest release to `$HOME/.local/bin`:

```bash
curl -fsSL https://raw.githubusercontent.com/frittlechasm/sitescrape/main/install.sh | bash
```

`$HOME/.local/bin` must be on your `PATH`. If it is not, add it before running the installer:

```bash
export PATH="$HOME/.local/bin:$PATH"
```

Add that line to your shell configuration to keep it available in future shells.

To install somewhere else, pass `--bin-dir`:

```bash
curl -fsSL https://raw.githubusercontent.com/frittlechasm/sitescrape/main/install.sh | sudo bash -s -- --bin-dir /usr/local/bin
```

To check for and install the latest release, run:

```bash
sitescrape update
```

Self-update resolves the latest published release before downloading executable code. Both the installer and CLI come from that same release tag.
It never executes the installer from `main`. Release delivery still trusts the repository owner and GitHub; tag immutability is a repository setting.

To uninstall, remove the installed executable:

```bash
rm "$HOME/.local/bin/sitescrape"
```

## Requirements

- Bash 3.2 or newer
- `awk`. On Alpine, install `gawk`: BusyBox awk ignores write errors, so a full disk could publish incomplete results.
- `curl`
- `gzip`
- `od`
- `xsltproc`
- `xmllint`

macOS normally includes these commands. On Linux, install them with your package manager.
The installer lists missing commands and suggests packages for Debian, Ubuntu, Fedora, RHEL, Arch, and Alpine.

## Behavior

- Accepts HTTP and HTTPS sitemap URLs.
- Fetches new nested sitemaps only on the parent's exact scheme, host, and port spelling.
  URLs already approved by this run, including explicit command arguments, can be referenced by any index without another fetch.
  Specify sitemap URLs on other origins as separate command arguments.
- Rejects redirects, including same-origin redirects. Pass the final sitemap URL directly.
- Disables curl URL globbing and user curl configuration.
- Supports UTF-8 sitemap indexes and URL sets, XML namespaces, gzip responses, and encoded URL characters.
- Does not require sitemap URLs to end in `.xml`.
- Fetches up to five sitemaps concurrently and fetches each exact sitemap URL once per run.
- Removes a leading `www.` from the output directory name.
- Rejects page URLs and other documents that are not valid sitemaps.
- Exits with a non-zero status if any sitemap cannot be fetched, parsed, or written.
- Publishes results only after all nested sitemaps finish successfully.

## Input limits and network trust

Use trusted top-level URLs and DNS. Same-origin checks prevent a sitemap from choosing another origin, but do not filter resolved IP addresses.
For untrusted sites, run in a network sandbox that blocks private, loopback, link-local, and other internal destinations, including through proxies.
This also covers DNS rebinding. The CLI does not implement an IP-address filter.

Each response and decompressed XML file is limited to 10 MiB. Downloads have a 10-second connection timeout, a 60-second total timeout,
and abort after 15 seconds below 1 KiB/s. Each worker and its child processes have a 30-second CPU limit and a 10 MiB per-file write limit.
XML is serialized to UTF-8 without loading external entities or implicitly decompressing another layer.
DTDs are rejected before XSLT processing. The parsers retain their built-in XML limits.
Input size bounds parser memory use; there is no separate memory quota.
The per-file write cap also applies to worker diagnostics; rotate stderr logs before they reach 10 MiB.

A run accepts at most 256 distinct sitemaps, 10 nested levels below each starting sitemap, 50,000 locations per document,
100,000 non-empty locations in total, and 100 MiB of decompressed XML. URLs are limited to 2,048 bytes.
Duplicate locations count toward location limits. Discovery deduplicates exact sitemap URLs before queueing them.
The aggregate byte limit is checked after each batch of up to five workers, so temporary downloads can exceed it by at most one batch.
Any limit failure leaves the previous snapshots in place.
