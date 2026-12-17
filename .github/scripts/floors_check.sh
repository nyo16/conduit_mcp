#!/usr/bin/env bash
#
# Resolves every runtime dependency at the lowest version mix.exs admits, then
# runs the advisory audits and the test suite on that resolution.
#
# Every other job resolves from mix.lock, which holds the newest versions. A
# requirement whose floor lacks a function the code calls, or carries an
# advisory published after the floor was written, passes all of them: a
# consumer whose own lock sits on that floor is the first to find out.
#
# Two stages, because Hex has no "lowest version" resolution:
#
#   1. A scratch project depends on each floor as an `==` requirement, plus the
#      checkout as a path dependency. Resolving it yields a lock on the floors,
#      and the audits run against that lock.
#   2. The lock is copied into a scratch copy of the checkout, whose own
#      requirements it satisfies, and the suite runs there.
#
# The floors are derived from mix.exs, so a raised floor needs no edit here.
#
# Usage: .github/scripts/floors_check.sh [path-to-conduit-mcp-checkout]

set -euo pipefail

REPO_ROOT="$(cd "${1:-$(dirname "${BASH_SOURCE[0]}")/../..}" && pwd)"
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

echo "conduit_mcp checkout: $REPO_ROOT"
echo "scratch directory:    $WORKDIR"

# --- a copy of the checkout, without deps, builds or the lock ---------------

mkdir "$WORKDIR/repo" "$WORKDIR/floors"

(cd "$REPO_ROOT" && git ls-files -co --exclude-standard -z) |
  (cd "$REPO_ROOT" && tar --null -T - -cf -) |
  tar -xf - -C "$WORKDIR/repo"

rm -f "$WORKDIR/repo/mix.lock"

# --- the floors, read from mix.exs ------------------------------------------

# Prints one `{:name, "== x.y.z"},` line per runtime dependency: every entry
# of deps/0 with a requirement and no `:only`. The floor of a requirement is
# the highest lower bound among its `and` parts; `~> 1.20` starts at 1.20.0.
cat > "$WORKDIR/floors.exs" <<'EOF'
Mix.start()
Code.require_file("mix.exs")

lower_bound = fn part ->
  case String.split(String.trim(part), ~r/\s+/, parts: 2) do
    [op, version] when op in ["~>", ">=", "=="] ->
      case String.split(version, ".") do
        [_major, _minor] -> Version.parse!(version <> ".0")
        _ -> Version.parse!(version)
      end

    _ ->
      raise "floors_check.sh cannot read the requirement part #{inspect(part)}"
  end
end

floor = fn requirement ->
  if requirement =~ " or ", do: raise("floors_check.sh cannot read #{inspect(requirement)}")

  requirement
  |> String.split(" and ")
  |> Enum.map(lower_bound)
  |> Enum.max(Version)
end

for dep <- ConduitMcp.MixProject.project()[:deps] do
  case dep do
    {name, requirement} when is_binary(requirement) ->
      IO.puts(~s(      {#{inspect(name)}, "== #{floor.(requirement)}"},))

    {name, requirement, opts} when is_binary(requirement) ->
      unless Keyword.has_key?(opts, :only) do
        IO.puts(~s(      {#{inspect(name)}, "== #{floor.(requirement)}"},))
      end
  end
end
EOF

FLOORS="$(cd "$WORKDIR/repo" && elixir "$WORKDIR/floors.exs")"

echo "floors:"
echo "$FLOORS"

# --- stage 1: resolve the floors and audit them -----------------------------

# Quoted heredocs: nothing interpolates. The path dependency is relative, so
# no checkout path reaches the generated file; the floors between the two
# halves are names and versions printed by floors.exs.
{
  cat <<'EOF'
defmodule Floors.MixProject do
  use Mix.Project

  def project do
    [
      app: :floors,
      version: "0.1.0",
      elixir: "~> 1.18",
      deps:
        [
          {:conduit_mcp, path: "../repo"},
          {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false}
        ] ++ floors()
    ]
  end

  defp floors do
    [
EOF
  printf '%s\n' "$FLOORS"
  cat <<'EOF'
    ]
  end
end
EOF
} > "$WORKDIR/floors/mix.exs"

(
  cd "$WORKDIR/floors"
  export MIX_ENV=dev
  mix deps.get
  echo "--- mix hex.audit (floors)"
  mix hex.audit
  echo "--- mix deps.audit (floors)"
  mix deps.audit
)

# --- stage 2: the suite on the floors ---------------------------------------

cp "$WORKDIR/floors/mix.lock" "$WORKDIR/repo/mix.lock"

(
  cd "$WORKDIR/repo"
  export MIX_ENV=test

  # Adds what only this project needs (its dev and test tooling); every
  # package already in the lock keeps its version.
  mix deps.get

  # Fail if resolution moved a floor: the suite would then prove nothing.
  echo "$FLOORS" | sed -n 's/^ *{:\([a-z_0-9]*\), "== \(.*\)"},$/\1 \2/p' |
    while read -r name version; do
      if ! grep -q "^  \"$name\": {:hex, :$name, \"$version\"," mix.lock; then
        echo "floors check: $name is not locked at its floor $version" >&2
        exit 1
      fi
    done

  echo "--- mix test (floors)"
  mix test
)

echo
echo "floors check: OK"
