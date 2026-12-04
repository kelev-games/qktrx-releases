#!/bin/sh
set -eu

main() {
  target="$HOME/.local/share/qktrx"

  case "$(uname -s):$(uname -m)" in
    Darwin:arm64|Linux:x86_64) ;;
    *)
      printf '%s\n' "The qktrx Agent Tools support Apple silicon Macs and x86-64 Linux." >&2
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
    printf '%s\n' "The qktrx Agent Tools need Bun. Install it from https://bun.com/docs/installation and rerun this command." >&2
    exit 1
  fi
  case "$bun" in
    /*) ;;
    *) printf '%s\n' "QKTRX_BUN must be an absolute path." >&2; exit 1 ;;
  esac

  version=$("$bun" --no-env-file - <<'QKTRX_RELEASE_QUERY'
// @bun
// tools/map-editor/core/guards.mjs
function isRecord(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}
function inspectArray(value) {
  return Array.isArray(value) ? value : [];
}

// tools/map-editor/core/companion-compatibility.mjs
function readCompanionVersion(value) {
  return typeof value === "string" && /^(?:0|[1-9][0-9]{0,8})\.(?:0|[1-9][0-9]{0,8})\.(?:0|[1-9][0-9]{0,8})$/.test(value) ? value : null;
}
function compareAgentToolsVersions(a, b) {
  const right = b.split(".").map(Number);
  return a.split(".").map((part, i) => Number(part) - (right[i] ?? 0)).find((diff) => diff !== 0) ?? 0;
}

// desktop/updates/public-agent-tools.mts
async function latestAgentToolsVersion(request = fetch, deadline) {
  let latest = null;
  for (let page = 1;; page++) {
    const response = await request(`https://api.github.com/repos/kelev-games/qktrx-releases/releases?per_page=100&page=${page}`, { signal: deadline ?? AbortSignal.timeout(15000) });
    if (!response.ok)
      throw Error(`Could not check Agent Tools releases (HTTP ${response.status}).`);
    const data = await response.json();
    if (!Array.isArray(data))
      throw Error("Invalid release list.");
    for (const item of inspectArray(data)) {
      if (!isRecord(item) || item.draft !== false || typeof item.tag_name !== "string" || !item.tag_name.startsWith("companion-v"))
        continue;
      const version = readCompanionVersion(item.tag_name.slice("companion-v".length));
      if (!version)
        continue;
      const files = new Set(inspectArray(item.assets).filter(isRecord).filter((asset) => asset.state === "uploaded").map((asset) => asset.name));
      if (files.has("SHA256SUMS") && files.has(`qktrx-companion-${version}-macos-linux.tar.gz`) && (!latest || compareAgentToolsVersions(version, latest) > 0))
        latest = version;
    }
    if (!response.headers.get("link")?.includes('rel="next"'))
      break;
  }
  if (!latest)
    throw Error("No installable public Agent Tools release found.");
  return latest;
}

// scripts/releases/latest-agent-tools.mts
console.log(await latestAgentToolsVersion());
QKTRX_RELEASE_QUERY
  )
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
  printf '\nqktrx Agent Tools %s are ready at:\n  %s\n' "$version" "$agent"
  cat > "$work/qktrx-migration.mts" <<'QKTRX_MIGRATION'
import {
  lstatSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import path from "node:path";
import { isDeepStrictEqual } from "node:util";

function record(value: unknown): Record<string, unknown> | undefined {
  if (value && typeof value === "object" && !Array.isArray(value))
    return value as Record<string, unknown>;
  return undefined;
}

function servers(value: unknown): Record<string, unknown> {
  return record(value) ?? {};
}

function replaceServers(value: unknown, launcher: string) {
  const original = servers(value);
  const next = { ...original };
  const replaced = new Set<string>();
  for (const [name, value] of Object.entries(original)) {
    const entry = record(value);
    const command = entry?.command;
    if (
      !entry ||
      typeof command !== "string" ||
      command === launcher ||
      path.basename(command) !== "qktrx-agent" ||
      !Array.isArray(entry.args) ||
      !entry.args.includes("mcp")
    )
      continue;
    replaced.add(name);
    next[name] = { ...entry, command: launcher };
  }
  return { next, replaced };
}

export function migrateCodex(text: string, launcher: string) {
  const parsed: unknown = Bun.TOML.parse(text);
  const document = servers(parsed);
  const { next, replaced } = replaceServers(document.mcp_servers, launcher);
  if (!replaced.size) return text;

  // Preserve the original file, including comments, source ordering and all
  // per-server options. Validate the result against the complete parsed config.
  let active: string | undefined;
  const updated = text.replace(/[^\r\n]+/g, (line) => {
    if (/^\s*\[/.test(line)) {
      active = undefined;
      if (/^\s*\[\s*mcp_servers\s*\./.test(line)) {
        try {
          const header: unknown = Bun.TOML.parse(line);
          const tables = servers(servers(header).mcp_servers);
          const [name] = Object.keys(tables);
          if (
            name &&
            replaced.has(name) &&
            !Object.keys(servers(tables[name])).length
          )
            active = name;
        } catch {
          // Only ordinary top-level MCP tables have a command we can edit.
        }
      }
    }
    if (!active) return line;
    return line.replace(
      /^([ \t]*(?:command|"command"|'command')[ \t]*=[ \t]*)(?:"(?:[^"\\]|\\.)*"|'[^']*')([ \t]*(?:#.*)?)$/,
      (_match, prefix: string, suffix: string) =>
        prefix + JSON.stringify(launcher) + suffix,
    );
  });
  const checked: unknown = Bun.TOML.parse(updated);
  if (!isDeepStrictEqual(checked, { ...document, mcp_servers: next }))
    throw Error("Could not safely update this Codex MCP configuration.");
  return updated;
}

export function migrateClaude(text: string, launcher: string) {
  const parsed: unknown = JSON.parse(text);
  const root = record(parsed);
  if (!root) return text;
  let changed = false;
  const update = (value: Record<string, unknown>) => {
    const { next, replaced } = replaceServers(value.mcpServers, launcher);
    if (!replaced.size) return value;
    changed = true;
    return { ...value, mcpServers: next };
  };
  const next = update(root);
  const projects = record(next.projects);
  if (projects) {
    next.projects = Object.fromEntries(
      Object.entries(projects).map(([name, value]) => {
        const project = record(value);
        return [name, project ? update(project) : value];
      }),
    );
  }
  if (!changed) return text;
  const indent = /\r?\n(\t| {1,8})"/.exec(text)?.[1] ?? 2;
  const newline = text.includes("\r\n") ? "\r\n" : "\n";
  return JSON.stringify(next, null, indent).replaceAll("\n", newline) + newline;
}

function updateFile(
  file: string,
  migrate: (text: string, launcher: string) => string,
  launcher: string,
) {
  let actual: string;
  try {
    actual = realpathSync(file);
  } catch (error) {
    if (error instanceof Error && "code" in error && error.code === "ENOENT")
      return false;
    throw error;
  }
  const stat = lstatSync(actual);
  if (
    !stat.isFile() ||
    stat.uid !== process.getuid?.() ||
    stat.size > 4_000_000
  )
    throw Error("Config is not an owned, bounded file.");
  const before = readFileSync(actual, "utf8");
  const after = migrate(before, launcher);
  if (before === after) return false;
  const directory = mkdtempSync(
    path.join(path.dirname(actual), ".qktrx-update-"),
  );
  try {
    const staged = path.join(directory, "config");
    writeFileSync(staged, after, { mode: stat.mode & 0o777, flag: "wx" });
    if (readFileSync(actual, "utf8") !== before)
      throw Error("Config changed while applying the update.");
    renameSync(staged, actual);
    return true;
  } finally {
    rmSync(directory, { recursive: true, force: true });
  }
}

if (import.meta.main) {
  const launcher = process.argv[2];
  const home = process.env.HOME;
  if (!launcher || !home)
    throw Error("Agent Tools install location is missing.");
  const bin = path.join(home, ".local/bin");
  mkdirSync(bin, { recursive: true });
  const command = path.join(bin, "qktrx-agent");
  // Older packages use a script that finds agent.js beside itself, so a link
  // directly to qktrx-agent would resolve its resources from ~/.local/bin.
  const shim =
    '#!/bin/sh\nexec "$HOME/.local/share/qktrx/current/qktrx-agent" "$@"\n';
  try {
    writeFileSync(command, shim, { mode: 0o755, flag: "wx" });
  } catch (error) {
    if (!(error instanceof Error && "code" in error && error.code === "EEXIST"))
      throw error;
    const stat = lstatSync(command);
    if (
      !stat.isFile() ||
      stat.size !== shim.length ||
      readFileSync(command, "utf8") !== shim
    )
      console.log(
        "A separate qktrx-agent command is already installed. Use Copy agent instructions in qktrx to update that command.",
      );
  }
  let failed = false;
  for (const [name, file, migrate] of [
    [
      "Codex",
      path.join(
        process.env.CODEX_HOME || path.join(home, ".codex"),
        "config.toml",
      ),
      migrateCodex,
    ],
    ["Claude Code", path.join(home, ".claude.json"), migrateClaude],
    [
      "Claude Desktop",
      path.join(
        home,
        "Library/Application Support/Claude/claude_desktop_config.json",
      ),
      migrateClaude,
    ],
  ] as const) {
    try {
      if (updateFile(file, migrate, launcher))
        console.log(`Updated ${name} qktrx MCP.`);
    } catch {
      console.error(
        `Could not safely update the ${name} MCP configuration. Use Copy agent instructions in qktrx to finish this setup.`,
      );
      failed = true;
    }
  }
  if (failed) process.exitCode = 1;
}
QKTRX_MIGRATION
  "$bun" --no-env-file "$work/qktrx-migration.mts" "$agent"
  printf '%s\n' "Direct MCP setups updated here will use the updated Agent Tools the next time the host starts the server."
}

main "$@"
