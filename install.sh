#!/bin/sh
set -eu

main() {
  target="$HOME/.local/share/qktrx"

  case "$(uname -s):$(uname -m)" in
    Darwin:arm64|Linux:x86_64) ;;
    *)
      printf '%s\n' "This qktrx companion supports Apple silicon Macs and x86-64 Linux." >&2
      exit 1
      ;;
  esac

  if [ -n "${QKTRX_BUN:-}" ]; then
    bun="$QKTRX_BUN"
  elif [ -x "$HOME/.bun/bin/bun" ]; then
    bun="$HOME/.bun/bin/bun"
  else
    bun="$(command -v bun || true)"
  fi
  if [ -z "$bun" ] || [ ! -x "$bun" ]; then
    printf '%s\n' "The qktrx companion needs Bun. Install it from https://bun.com/docs/installation and rerun this command." >&2
    exit 1
  fi
  case "$bun" in
    /*) ;;
    *) printf '%s\n' "QKTRX_BUN must be an absolute path." >&2; exit 1 ;;
  esac

  version=$("$bun" --no-env-file -e '
    let latest;
    for (let page = 1; ; page++) {
      const url = "https://api.github.com/repos/kelev-games/qktrx-releases/releases?per_page=100&page=" + page;
      const response = await fetch(url, { signal: AbortSignal.timeout(15000) });
      if (!response.ok) throw Error("Could not check qktrx companion releases (HTTP " + response.status + ").");
      const releases = await response.json();
      for (const release of releases) {
        const match = /^companion-v((?:0|[1-9][0-9]{0,8})\.(?:0|[1-9][0-9]{0,8})\.(?:0|[1-9][0-9]{0,8}))$/.exec(release.tag_name);
        if (!match || release.draft) continue;
        const version = match[1];
        const assets = new Set(release.assets.map(asset => asset.name));
        if (!assets.has("qktrx-companion-" + version + "-macos-linux.tar.gz") || !assets.has("SHA256SUMS")) continue;
        const parts = version.split(".").map(Number);
        const difference = latest && parts.map((part, i) => part - latest.parts[i]).find(diff => diff !== 0);
        if (!latest || difference > 0) latest = { version, parts };
      }
      if (!response.headers.get("link")?.includes("rel=\"next\"")) break;
    }
    if (!latest) throw Error("No published qktrx companion package was found.");
    console.log(latest.version);
  ')
  name="qktrx-companion-$version"
  archive="$name-macos-linux.tar.gz"
  release="https://github.com/kelev-games/qktrx-releases/releases/download/companion-v$version"

  mkdir -p "$target"
  work=$(mktemp -d "$target/.download.XXXXXXXX")
  trap 'rm -rf "$work"' 0
  trap 'exit 1' HUP INT TERM
  cd "$work"

  if [ ! -x "$target/$name/qktrx-agent" ]; then
    curl -fsSLO "$release/$archive"
    curl -fsSLO "$release/SHA256SUMS"
    if command -v sha256sum >/dev/null; then
      sha256sum -c SHA256SUMS
    else
      shasum -a 256 -c SHA256SUMS
    fi
    tar -xzf "$archive"
    test -x "$name/qktrx-agent"
    mv -n "$name" "$target/"
    test -x "$target/$name/qktrx-agent"
  fi

  "$bun" --no-env-file -e '
    import { lstatSync, renameSync, symlinkSync } from "node:fs";
    const [version, from, to] = process.argv.slice(1);
    try {
      if (!lstatSync(to).isSymbolicLink()) throw Error("A file or directory already occupies " + to);
    } catch (error) {
      if (error.code !== "ENOENT") throw error;
    }
    symlinkSync(version, from);
    renameSync(from, to);
  ' -- "$name" "$work/current" "$target/current"

  agent="$target/current/qktrx-agent"
  printf '\nqktrx companion %s is ready at:\n  %s\n' "$version" "$agent"
  printf 'Terminal: "%s" sessions\n' "$agent"
  printf 'Manual MCP: use that path as the command and mcp as its argument.\n'
}

main "$@"
