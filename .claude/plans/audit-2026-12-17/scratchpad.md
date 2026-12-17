# Scratchpad: audit 2026-12-17 remediation

Decisions, measurements and dead ends for `plan.md`. Append; do not rewrite history.

## Checked while planning (2026-12-17)

- **P-01 reproduced through `ConduitMcp.Handler.handle_request/2`** with `Bench.DSLServer` `echo`, Elixir
  1.21.0-rc.0 / OTP 29: 10,000 unknown keys 211 ms (207 KB body, 906 KB response); 20,000 keys 801 ms.
- **P-01 mechanism in isolation** (`Map.new/2` over a map, `String.to_existing_atom/1` with `rescue` per key):

  | Unknown keys | 1.21.0-rc.0 / OTP 29 | 1.18.3 / OTP 27 |
  |---|---|---|
  | 10,000 | 198 ms | 197 ms |
  | 20,000 | 784 ms | 776 ms |
  | 40,000 | 3,106 ms | 3,074 ms |

  The same conversion in `:maps.fold/3` (tail position): 2, 5 and 10 ms.
- **T-1 cause.** `Process.exit(self(), :kill)` in a spawned process: on OTP 29 it returns `true`, the process can
  send a message and exits `:normal` unless it yields first; with a `receive after 0` after the call the process
  dies `:killed`. On 1.18.3 / OTP 27 the process dies `:killed` inside the call and never returns.
- **arch H1.** `protocol.ex:139` is `defdelegate methods, to: ConduitMcp.Handler`; `rg 'Protocol\.methods'` finds
  callers only in `test/conduit_mcp/protocol_test.exs` and `protocol_property_test.exs`.
- **deps H1.** `deps/finch/CHANGELOG.md:73` lists `Finch.start_pool/3` under `## v0.22.0`.
- **P-02.** `prom_ex.ex:1088`: `defp normalize_string(value) when is_binary(value), do: value`.

## Not checked

- deps H2: the hackney and Swoosh `idna` requirements on hex.pm (task 4.2 checks first).
- deps H1: Finch 0.21 was not compiled.
- The whole suite on Elixir 1.18.3 / OTP 27.2; `mix dialyzer`; `mix docs`; `mix format --check-formatted`.
- Every performance number except P-01 is the auditor's, taken on the local toolchain without a socket.
- Decision 10: whether a principal id is compared across nodes.

## Open questions for the user

- Decisions marked "Proposed" in `plan.md` (1, 3, 4, 7, 8, 9, 10, 14).
- 15.9: do the tracked `.claude/plans/**` review notes stay in the public repository?
- 16.3: which tasks naming.

## Notes for whoever executes

- Local asdf has `elixir 1.18.3-otp-27` and `erlang 27.2`; select them with `ASDF_ELIXIR_VERSION` /
  `ASDF_ERLANG_VERSION` and give that toolchain its own `MIX_BUILD_PATH` inside the repo (not `/tmp`).
- Older plans mention `hardening-p2-structural` and `hardening-p3-performance`; look under `.claude/plans/hardening/`
  for tasks that overlap Parts B and C before starting them. Their line numbers predate this audit.
- The audit reports' `lib/` line numbers can be off by a few lines; the function named next to each is authoritative.

## Part A results (2026-12-17)

**Baseline before any edit (0.1):** `mix format --check-formatted` ok; `mix docs` no warnings; bare-consumer
check ok; Elixir 1.18.3 / OTP 27.2: 2491 of 2491 passed, Dialyzer 0 errors.

**Toolchain recipe that works here:** `MIX_HOME=$HOME/.mix ASDF_ELIXIR_VERSION=1.18.3-otp-27 ASDF_ERLANG_VERSION=27.2`
(the asdf install's own Mix home has no Hex or rebar3; `~/.mix` has both for OTP 27). The Hex there is 2.2.1,
whose `mix hex.audit` reports retired packages only, not advisories. The persistent shell keeps exported
variables between commands: set these inline, never with `export`.

**P-01 after the fix,** `Handler.handle_request/2`, `Bench.DSLServer` `echo`, 1.21.0-rc.0 / OTP 29:

| Undeclared keys | Before | After | Response after |
|---|---|---|---|
| 10,000 | 211 ms | 20 ms (first call) | 2.0 KB |
| 20,000 | 801 ms | 5.8 ms | 2.0 KB |
| 80,000 | not run here (auditor: 13.1 s at 82,000) | 28 ms | 2.0 KB |

**Self-sent kill signal:** OTP 27.2 and OTP 28.4.1 kill the process inside `Process.exit(self(), :kill)`;
OTP 29 returns `true` first. The audit's "OTP 28+" guess was wrong: it is OTP 29 only.

**deps H2 on hex.pm:** hackney 1.20.1 and 1.25.0 require idna `~>6.1.0`; 2.0.1, 3.2.1 and 4.0.0 `~>7.1.0`;
4.11.0 is the first on `~>8.0.0`. Swoosh 1.29.3 requires `>= 6.0.0 and < 8.0.0`, 1.30.0 `< 9.0.0`.
jsv 0.28.0 and 0.28.3 admit `~> 6.0 or ~> 7.0 or ~> 8.0`.

**deps H1 confirmed by running it:** with `finch == 0.21.0` the suite has 3 failures, all
`UndefinedFunctionError: Finch.Pool.new/2` in `ConduitMcp.Client.Transport.TLSTest` (`:public_only`).

**Floors resolved by `.github/scripts/floors_check.sh`:** plug 1.20.5, plug_crypto 2.2.1, bandit 1.15.0,
hpax 1.1.1, nimble_options 1.1.0, hammer 7.2.0, prom_ex 1.11.0, ssl_verify_fun 1.1.8, req 0.6.1, finch 0.22.0,
mint 1.12.1, jsv 0.28.0, joken 2.6.0, jose 1.11.13. Suite on them: 2510 passed (before one later test was added).

**Release verification (6.2):**

| Check | Result |
|---|---|
| `mix format --check-formatted` | ok |
| `mix compile --warnings-as-errors` (dev, test; also 1.18.3 / 27.2) | ok |
| `mix credo --strict` | no issues |
| `MIX_ENV=test mix coveralls --warnings-as-errors --include integration --include stdio` (1.21.0-rc.0 / 29) | 2511 passed, 90.5% |
| `mix test --warnings-as-errors` on 1.18.3 / 27.2 | 2511, 0 failures |
| `mix test --warnings-as-errors` on 1.19.4 / 28.4.1 | 2511, 0 failures |
| `mix dialyzer` on 1.18.3 / 27.2 | 0 errors |
| `mix docs` | no warnings |
| `mix hex.audit`, `mix deps.audit`, `mix deps.unlock --check-unused` | clean |
| bare-consumer check | ok |
| floors check (1.18.3 / 27.2 and 1.21.0-rc.0 / 29) | ok |
| workflow YAML parses; `bash -n floors_check.sh` | ok |

Not run: the two new CI matrix entries on their exact versions (1.19.7 / 28.5.0.10, 1.20.5 / 29.2), and the
workflows themselves.

## Decisions changed while working

- **Decision 3 (P-02).** Planned: replace undeclared names at the emit sites. Done instead: cardinality in
  `ConduitMcp.PromEx`, length at the emit sites. The emit site cannot tell a manual server's declared names
  either, and rewriting the metadata would hide the requested name from logs and other handlers. For a manual
  server without validation schemas the plugin labels a name only when the call returned `status: :ok`; its
  failed calls are counted under `"other"`. That loses per-tool error counts for such servers. The alternative
  is a bounded set of seen names, which needs a table and an owner; not built.
- **5.3:** `.tool-versions` not committed (see the task note).
- **5.1:** `NullStore` keeps no behaviour (see the task note).

## Dead ends

- `apply/3` to hide a literal from the 1.21 type checker: credo's `Refactor.Apply` rejects it. A fn argument
  does not hide it either (the checker infers the fn's type). `Process.get(:no_such_key, literal)` does.
- `awk -v name="$MULTILINE"` fails on BSD awk ("newline in string"); the floors script concatenates heredocs.
