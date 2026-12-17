# Audit 2026-12-17 remediation

**Source:** `.claude/audit/summaries/consolidated.md` and `.claude/audit/summaries/project-health-2026-12-17.md`
(101 findings: 2 Critical, 9 High, 30 Medium, 60 Low), with the per-track reports in `.claude/audit/reports/`.
Finding ids are the audit's. Three reports reuse letters, so they carry a prefix here: `arch H1`, `deps H1`,
`sec M-1`. `P-nn` (performance) and `T-n` (tests) are unique. Evidence and exploit sketches live in the reports;
this plan does not repeat them.
**Scope (set by the user, 2026-12-17):** one plan, all 101 findings, phased patch → hardening → cleanup.
**Target:** branch `audit/2026-12` from `master` (`f0f1eba`, 0.11.4). Part A ships as 0.11.5, Parts B and C as 0.12.0.
**Baseline to preserve (measured 2026-12-17, Elixir 1.21.0-rc.0 / OTP 29):** `mix compile --warnings-as-errors` ·
`mix credo --strict` 0 issues · `mix hex.audit`, `mix deps.audit`, `mix deps.unlock --check-unused` clean ·
0 compile cycles · coverage 90.4% (floor 86 in `coveralls.json`) · 2490 of 2491 tests.
**Not measured for the baseline:** `mix format --check-formatted`, `mix dialyzer`, `mix docs`, the bare-consumer
check, and the whole suite on the CI toolchain (1.18.3 / 27.2). Task 0.1 records them.
**Baseline to change:** the suite must be 2491 of 2491 on OTP 29 after Phase 2.

## Shape of the work

| Part | Phases | Content | Release |
|---|---|---|---|
| A | 0 to 6 | P-01 denial of service, the failing test, PromEx labels, dependency requirements, CI toolchains | 0.11.5, no API change |
| B | 7 to 10 | remaining High and Medium findings: test gaps, server limits, client call path, structure | 0.12.0 |
| C | 11 to 17 | the 60 Low findings and the breaking changes | 0.12.0 |

**Cut lines.** 0.11.5 can ship after Phase 6 without anything from Parts B or C. Inside 0.12.0, Phase 16 (breaking
changes) can move to a later release without blocking the rest. Moving a cut line is the user's call.

## Decisions

"Proposed" means the plan assumes it and the task says so; change it before the task starts, not after.

| # | Decision | Status |
|---|---|---|
| 1 | P-01: unknown argument keys are reported as the first 20 names plus a count, and their values are no longer echoed | Proposed |
| 2 | T-1: fix the test so the kill is the only way out and keep asserting `:exit`; reword both comments | Taken |
| 3 | P-02: cardinality is bounded in `ConduitMcp.PromEx`, where the labels are chosen; the emit sites only clamp `:method`, `:tool_name` and `:prompt_name` to 200 characters. Replacing names at the emit site would hide what a client asked for from every other handler | Taken (changed during 3.2; see scratchpad) |
| 4 | deps H2: remove the `idna` entry and enforce 8.0.0 inside `OptionalDeps.jsv!/0`, raising only when `validate:` is enabled | Taken; hex.pm confirmed (task 4.2) |
| 5 | deps H3: `{:nimble_options, "~> 1.1"}`; the "pinned to exactly 1.1.1" line in `CLAUDE.md` goes | Taken |
| 6 | `OptionalDeps` direction: callers pass the gated module (arch H2). New checks in this plan (idna, bandit) are written in that shape from the start. Requirement strings stay literals, guarded by a test against `mix.exs` (deps L9), not read from `Mix.Project` at compile time | Taken |
| 7 | arch H1: delete `ConduitMcp.Protocol.methods/0` in 0.12.0, listed under Breaking changes; the replacement is `ConduitMcp.Handler.methods/0` | Proposed |
| 8 | sec M-1: a telemetry event per recorded baseline, a hub-owned baseline table, and `approved_fingerprints: %{...}` documented as the production setting. A pluggable baseline store is not built | Proposed |
| 9 | sec L-1: log once when an unowned task is created on an authenticated transport. The `:tasks_require_owner` default stays `false` | Proposed |
| 10 | sec L-3: keyed HMAC with a host-supplied key (`config :conduit_mcp, :principal_key`), not a per-boot random key: a per-boot key would give one credential a different principal id on each node | Proposed; the cross-node effect is not verified |
| 11 | sec L-7: document the atom bound next to `:finch` in `guides/client.md`. No library-owned shared Finch, because the library starts no client processes | Taken |
| 12 | P-16: a compile-time embed option with `@external_resource`. No `:persistent_term.put` on the request path | Taken |
| 13 | arch M4: one generic `ConduitMcp.Janitor`; `ConduitMcp.Session.Janitor` and `ConduitMcp.Tasks.Janitor` stay as thin `child_spec/1` wrappers because both are documented | Taken |
| 14 | Renames of public modules (arch L7, L8, L9) and hiding plumbing modules (arch M8) happen only in Phase 16, each behind a confirmation | Proposed |

## Sequencing constraints (do not reorder)

1. **1.1 before 1.2, 3.1 before 3.2.** Each is the red test for the fix that follows.
2. **1.2 and 1.3 before 1.4, 1.4 before 1.5.** All four change validation error output that tests pin as prose.
3. **Phase 2 before 5.3.** The OTP 29 matrix entry cannot be blocking while the suite is red there.
4. **5.1 before 5.2.** Tests cannot compile with `--warnings-as-errors` until the five 1.21 warnings are gone.
5. **7.1 before 8.2, 8.4, 10.5 and 12.3.** All four change `transport/response_stream.ex` or `stream_spec.ex`,
   which is 64.1% covered today.
6. **9.1 before 9.2 and 9.3.** The single-encode change lives in the extracted call engine.
7. **10.2 before 16.1.** `OptionalDeps.bandit!` is added to the reshaped module.
8. **12.2 after 1.2.** It precomputes the name map that 1.2 builds per call.
9. **14.12 (file moves) last in Phase 14**, in its own commit with no content edits.
10. **Phases 6 and 17 last in their parts.** The CHANGELOG describes finished behaviour.

## Convention checks for every task

- Optional deps stay gated: `if Code.ensure_loaded?(Dep)` plus an `OptionalDeps` check that raises at init.
- Secrets travel as `%ConduitMcp.Client.Secret{}`; nothing new may `inspect/1` a config or option list.
- Options are validated at `init/1`, `child_spec/1` or boot and raise naming the key. No per-request validation.
- ETS owners stay create-and-idle `ConduitMcp.EtsOwner` with `:public` tables. No `handle_call` gateway.
- The client connection process never runs user code.
- `ConduitMcp.Telemetry.events/0` is the single source of truth: a new event or metadata key goes there first.
- Every reproduced defect gets a regression test that fails before the fix. Run it red first.
- No `Process.sleep` in tests; timeouts of at least 200 ms unless the timeout is what the test exercises.
- Real-socket tests: Bandit on `port: 0`, `ip: :loopback`, tagged `:integration`.
- New public options appear in the module docs and the matching guide. `mix docs` stays warning-free.
- New public modules go in `mix.exs` `groups_for_modules`.

## Verification

- **After every task:** `mix compile --warnings-as-errors`, `mix format`, and `mix test` on the files the task names.
- **At the end of every phase:** `mix credo --strict` and `mix test`, on the local toolchain and on
  Elixir 1.18.3 / OTP 27.2 (`ASDF_ELIXIR_VERSION=1.18.3-otp-27 ASDF_ERLANG_VERSION=27.2`, with its own
  `MIX_BUILD_PATH` inside the repo).
- **At Phases 6 and 17:** also `MIX_ENV=test mix coveralls`, `mix docs`, `mix hex.audit`, `mix deps.audit`,
  `.github/scripts/bare_consumer_check.sh`, and `mix dialyzer` on the CI toolchain.

---

# Part A: 0.11.5

## Phase 0: Branch and baseline

- [x] **0.1: create `audit/2026-12` from `master`.** (baseline in scratchpad: all green, 2491 of 2491 on 1.18.3 / 27.2) Confirm `git status --short` shows only `.claude/audit/` and
  `.claude/plans/audit-2026-12-17/`. Run the unmeasured baseline checks (format, docs, bare-consumer, the suite and
  dialyzer on 1.18.3 / 27.2) and record the results in the scratchpad.
  **Acceptance:** scratchpad holds a result for every baseline item.
- [x] **0.2: ignore the audit directory.** [repo] (deps L11, part) Add `/.claude/audit/` to `.gitignore`.
  **Acceptance:** `git status --short` no longer lists `.claude/audit/`.

## Phase 1: Argument-key normalization and validation errors [security] [perf]

Findings: P-01 (Critical), deps H3 (High). Both change the same error output; see sequencing constraint 2.

- [x] **1.1: red test for P-01.** (`test/conduit_mcp/validation_unknown_keys_test.exs`, 50,000 keys; 6 of 8 cases red before the fix) [test] In `test/conduit_mcp/validation_test.exs` (or a new
  `validation_unknown_keys_test.exs` if the file would pass 1,000 lines): call a validated DSL tool with 40,000
  unknown argument keys inside `Task.async` and assert `Task.yield(task, 1_000)` returns. Today it takes about 3 s;
  the fix should bring it near 10 ms. Add the same case for `prompts/get`.
  **Acceptance:** both tests fail on `master` by timeout.
- [x] **1.2: stop converting keys by exception.** (declared-name map lookup; no visible difference: an undeclared top-level key was already rejected whether or not it interned) [perf] `lib/conduit_mcp/validation.ex:270-284`. Replace
  `existing_atom/1` with a lookup in a `%{"name" => :name}` map built from the schema's declared keys; undeclared
  keys stay strings. Atom keys still pass through.
  - Behaviour to check: today an undeclared key that happens to be an existing atom becomes an atom. After the
    change it stays a string. Follow it through `additional_properties` handling (`validation.ex:344`) and
    `convert_keys_to_strings/1` (`:379-390`) and note any visible difference in the scratchpad.
  **Acceptance:** 1.1 passes; `mix test test/conduit_mcp/validation_test.exs test/conduit_mcp/nested_object_validation_test.exs test/conduit_mcp/object_params_test.exs` green.
- [x] **1.3: cap and reshape unknown-key errors.** (20 named plus a count per object, `"value" => nil`; handlers no longer re-format; three pinned `"value"` assertions updated) [security] (decision 1) `validation.ex:487-497` reports the
  first 20 unknown names plus a count and no values. Format the error list once: it is formatted at
  `validation.ex:227` and again at `handler/tools.ex:58` and `handler/prompts.ex:56`.
  **Acceptance:** a test asserts the response to 10,000 unknown keys is under 4 KB and contains none of the values;
  existing assertions on unknown-key messages are updated, not deleted.
- [x] **1.4: read structured fields instead of message text.** (prefix built from `inspect(key)`; a non-identifier name such as `:"content-type"` is now named, with a test) [deps] (deps H3)
  `lib/conduit_mcp/validation/schema_converter.ex:390-448`: rewrite `format_detailed_errors/2` to use
  `error.key` and `error.keys_path` and strip the known prefix from `error.message`, instead of the regexes at
  `:403`, `:426`, `:443`, `:448`.
  **Acceptance:** the prose assertions at `nested_object_validation_test.exs:169,195,269,337,461` and
  `validation_test.exs:375,412,608` pass unchanged on nimble_options 1.1.1.
- [x] **1.5: relax the pin.** (lock on 1.2.0; suites green on 1.1.1, 1.2.0 and, through the floors job, 1.1.0) [deps] (deps H3, decision 5) `mix.exs:92` becomes `{:nimble_options, "~> 1.1"}`;
  `mix deps.update nimble_options`. Watch two 1.2.0 changes against `validation.ex:211-237,258`: map options
  accepted for list schemas, and the wildcard-key fix. Remove the pin line from `CLAUDE.md` Conventions.
  **Acceptance:** the three validation suites pass on 1.2.0 and, with the lock temporarily at 1.1.1, on 1.1.1;
  `mix hex.outdated nimble_options` reports up to date.

## Phase 2: The OTP 29 test failure [test]

Findings: T-1 (Critical), sec L-5 (Low, same lines).

- [x] **2.1: make the self-kill row deterministic.** (green on OTP 27.2, 28.4.1 and 29; only OTP 29 delivers the signal after the call returns) `test/conduit_mcp/client/pipeline_test.exs:364`: the hook
  becomes `fn _call, _ctx -> Process.exit(self(), :kill); receive do: (:never -> :ok) end`. The expected kind
  stays `:exit`.
  **Acceptance:** `mix test test/conduit_mcp/client/pipeline_test.exs` green on OTP 29 and on 1.18.3 / 27.2.
- [x] **2.2: reword the two promises.** [docs] `lib/conduit_mcp/client/governance/exec.ex:10-11`: a task that
  dies is `:exit`, or `:bad_return` if the function returned first. `lib/conduit_mcp/client/hooks.ex:93`: a hook
  refuses with `{:deny, reason}`; any non-contract outcome fails closed.
  **Acceptance:** `mix docs` warning-free.

## Phase 3: PromEx label cardinality [security] [perf]

Findings: P-02 (High), T-8 (Medium).

- [x] **3.1: contract test for the tag extractors.** (asserts `metric.tags` is a subset of the returned keys: the client extractor returns every client tag present, not only the metric's) [test] Replace the tautology at
  `test/conduit_mcp/prom_ex_test.exs:255-268`. For every metric, build a metadata map from the keys
  `ConduitMcp.Telemetry.events/0` documents for its event, apply `tag_values`, and assert the keys equal
  `metric.tags`. Add a case that feeds 1,000 distinct unknown `method`, `tool_name` and `prompt_name` values and
  asserts at most a fixed number of distinct label values come out.
  **Acceptance:** the cardinality case fails on `master`; the extractors at `prom_ex.ex:1038-1090` are executed.
- [x] **3.2: bound the label values.** (done in `prom_ex.ex`, not at the emit sites: a server with validation schemas is asked through `__validation_schema_for_tool__/1` or `_prompt__/1`; a manual server without them labels a name only on `status: :ok`; emit sites clamp length with the new `ConduitMcp.Reflect.label/1`) (decision 3) Emit sites: `handler/pipeline.ex:43` (`method`),
  `handler/tools.ex:63-70` (`tool_name`), `handler/prompts.ex:61-65` (`prompt_name`),
  `plugs/message_rate_limit.ex:174,184` (`method`). `method` maps through `ConduitMcp.Handler.methods/1`, anything
  else is `"other"`. Tool and prompt names outside the declared set become `"other"`. `prom_ex.ex:1087-1090`
  `normalize_string/1` clamps length.
  - Spike first: where the declared set comes from for manual-mode servers without a listing call per request
    (candidates: `ServerMeta`, the annotation cache in `plugs/header_validation.ex`). Record the choice.
  **Acceptance:** 3.1 passes; `test/conduit_mcp/telemetry_contract_test.exs` green; no listing callback is added to
  the request path.

## Phase 4: Dependency requirements [deps]

Findings: deps H1, deps H2 (High), deps M1 (Medium), deps L1 (Low, same hunk).

- [x] **4.1: `finch ~> 0.22`.** (confirmed: on finch 0.21.0 the three `:public_only` tests fail with `UndefinedFunctionError` for `Finch.Pool.new/2`) (deps H1) `mix.exs:115`, and the copies in `lib/conduit_mcp/optional_deps.ex:34`,
  `README.md:50`, `guides/client.md:576`, `lib/conduit_mcp/client/transport/streamable_http.ex:198`,
  `test/conduit_mcp/optional_deps_test.exs:90-91,107`.
  **Acceptance:** `rg -n '0\.21' mix.exs lib README.md guides test` finds no Finch requirement.
- [x] **4.2: the `idna` entry.** (hex.pm confirmed; hackney takes idna 8 from 4.11.0, not 4.0; the check is `OptionalDeps.idna_floor!/1`, raising `ArgumentError` naming `:validate`) (deps H2, decision 4) First confirm on hex.pm that hackney 1.x to 3.x and Swoosh
  before 1.30.0 require `idna` below 8; the audit did not recheck this. If confirmed: remove `mix.exs:136-140`,
  and check `Application.spec(:idna, :vsn)` in the jsv gate (`optional_deps.ex:98-107`), written in the
  pass-the-module shape (decision 6). Add the note to `guides/client_permissions_and_hooks.md:387`.
  **Acceptance:** the hex.pm result is in the scratchpad; a test covers the idna-too-old branch.
- [x] **4.3: `bandit ~> 1.15`.** (deps M1) `mix.exs:76-83`; name GHSA-j9wq-h5xx-5qx5 in the comment.
- [x] **4.4: `mint ~> 1.12 and >= 1.12.1`.** (deps L1) `mix.exs:127`; 1.12.0 fails HTTPS with the default trust
  store on some hosts.
- [x] **4.5: lock and audits.** (all four exit 0; the lock diff is `nimble_options` only, idna stays through jsv) `mix deps.get`; then `mix hex.audit`, `mix deps.audit`,
  `mix deps.unlock --check-unused`, `.github/scripts/bare_consumer_check.sh`.
  **Acceptance:** all four exit 0; `git diff mix.lock` touches only `nimble_options` (from 1.5) and anything 4.2 frees.

## Phase 5: Toolchains in CI [ci] [test]

Findings: T-2 (High), deps M2, T-11 (Medium).

- [x] **5.1: clear the path for warnings-as-errors.** (`NullStore` left without a behaviour, with a comment: the janitor's contract is `cleanup/1` alone) (T-11) Silence the five Elixir 1.21 type warnings
  (`client/hub_test.exs:295`, `client/logger_metadata_test.exs:67`, `client/structs_test.exs:35`,
  `client/oauth/tokens_test.exs:60`, `dsl_test.exs:1330`). Add `@impl true` to `FlakyStore`
  (`session/janitor_test.exs:120-136`); give `UnscopedStore` (`tasks_test.exs:317-323`) and `NullStore`
  (`telemetry_contract_test.exs:153-155`) a `@behaviour` and the callbacks they stub.
  **Acceptance:** `mix test --warnings-as-errors` compiles clean on both toolchains.
- [x] **5.2: compile tests with `--warnings-as-errors` in CI.** (T-11) `.github/workflows/ci.yml:130`.
- [x] **5.3: test matrix.** (entries 1.19.7 / 28.5.0.10 and 1.20.5 / 29.2 added; not run on those exact versions, the suite is green locally on 1.19.4 / 28.4.1 and 1.21.0-rc.0 / 29. **`.tool-versions` not added:** it would switch this checkout to 1.18.3, whose asdf install has no Hex without `MIX_HOME=~/.mix`; the user's call) (T-2, deps M2) `ci.yml:98-102`: add the latest stable Elixir 1.19 / OTP 28 and
  Elixir 1.20 / OTP 29 pairs for the `test` job only; lint, coverage and Dialyzer stay on 1.18.3 / 27.2. Commit a
  `.tool-versions` matching `ELIXIR_VERSION` / `OTP_VERSION`.
  **Acceptance:** all matrix entries green on the branch.
- [x] **5.4: floors job.** (passes on 1.18.3 / 27.2 and on 1.21.0-rc.0 / 29 with 0 advisories at the floors; fails with finch at 0.21.0) (deps M2, deps M1) New `.github/scripts/floors_check.sh`, modelled on
  `bare_consumer_check.sh`: a scratch project whose requirements are each floor as an `==` version, then
  `mix deps.get`, `mix hex.audit`, `mix deps.audit`, `mix test`. Run it in `ci.yml` and on the schedule in
  `audit.yml`.
  **Acceptance:** the job passes on the Phase 4 floors and fails when `finch` is set back to `0.21.0` locally.

## Phase 6: Release 0.11.5 [docs]

- [x] **6.1: CHANGELOG and version.** (dated 2026-12-17; change the date if the release is cut later) New `## [0.11.5]` section, same structure as 0.11.4. `### Security`: P-01,
  the Bandit and Mint floors. `### Fixed`: the Finch requirement, the idna conflict, PromEx labels. `### Changed`:
  unknown-argument errors are capped and no longer echo values; `nimble_options ~> 1.1`. Bump `@version`.
- [x] **6.2: run the release verification list** (see Verification) and record the results. (all green; results in the scratchpad)

---

# Part B: 0.12.0, High and Medium

## Phase 7: Test gaps that gate later changes [test]

Findings: T-3, T-4 (High), T-5, T-6, T-7, T-9, T-10, T-12, T-13 (Medium).

- [ ] **7.1: `Transport.ResponseStream` deadline paths.** (T-3) In
  `test/conduit_mcp/transport/streamed_response_test.exs`: `max_stream_lifetime: 200` with a tool that honours
  cancellation (expects its result) and one that ignores it (expects `-32603` and `:killed`); a tool returning a
  pid in `structuredContent` after one progress report (encode failure after the stream opened).
  **Acceptance:** `finish({:deadline, ...})` and the `response_frame/2` rescue are covered.
- [ ] **7.2: `Client.Input.Elicitation`.** (T-4) New `test/conduit_mcp/client/input/elicitation_test.exs`: a
  table per schema keyword for `check_content/2`, `fits?/2`, `within?/2`, `member?/3`, `check_schema/1`,
  `check_url/2`; one property (content generated from a generated schema is accepted, one mutated field is rejected).
- [ ] **7.3: `StreamableHTTP.Listener` outcomes.** (T-5) In `client/http_scripted_test.exs`: a scripted GET
  answering 404, 500, then 200; an oversized event; a non-JSON event. Inject the base delay so no test waits 1 s.
- [ ] **7.4: HTTP auth-seam failures.** (T-6) Four cases in `client/token_leak_test.exs` for
  `:invalid_auth_return`, `:auth_function_raised`, `:credentials_unavailable` and a raising token store, each
  asserting kind, reason and that the raised text is absent.
- [ ] **7.5: `Pipeline.Shaping`.** (T-7) New `client/pipeline/shaping_test.exs` calling `Shaping.shape/3` directly,
  one case per clause (`structured/2`, `clean_term/2`, embedded `resource`, audio, unknown block, over-budget
  `resource_link`), plus a property: output bytes at most `max_bytes` plus the marker, and no invisible-class
  character survives.
- [ ] **7.6: `Connection.Authorize` failure branches.** (T-9) Through `OAuthFake` with a failing and a hanging
  token endpoint and `max_queued: 1`: overload in `admit/2`, `task_down/3`, `refused/4`, a 401 on the handshake,
  the transient-versus-fatal split, a raising callback.
- [ ] **7.7: deadlines the test must beat.** (T-10) `client/tasks_test.exs:203`, `client/connection_test.exs:353`,
  `client/hub_wire_test.exs:160,164`: raise to at least 200 ms or gate the server side with a message.
- [ ] **7.8: absence proofs.** (T-12) Add a barrier before each default-window `refute_receive`
  (`client/listen_test.exs:46,96,123,124,136,149,220,332`, `client/cache_test.exs:386`, `client/hub_test.exs:170`,
  `client/oauth/connection_test.exs:183`, `ext/tasks_test.exs:257,258,269,278`); correct the comment at
  `test/test_helper.exs:9-13`.
- [ ] **7.9: stdio fixture on a closed stdout.** (T-13) `test/support/fixtures/stdio_server.exs:176`: route every
  write through `write/1` and `System.halt(0)` on a write error.
  **Acceptance:** a full run logs no `Writer crashed (epipe)`.

## Phase 8: Server limits and per-request work [security] [perf]

Findings: sec M-2, P-03, P-04, P-07, P-08, P-10 (Medium).

- [ ] **8.0: benchmarks for what the audit found.** [perf] A validation case with 10,000 unknown keys; a bench
  server with 200 tools and 300 resources for modern lists and unknown-tool calls; one client `Pipeline.run/3`
  case. Record the numbers before 8.7 and 8.8 as their baseline.
- [ ] **8.1: per-owner quota for ext tasks.** (sec M-2, instance 1) `lib/conduit_mcp/ext/tasks.ex:128`,
  `ext/tasks/ets_store.ex:38-39`: a `max_rows_per_owner` option checked ahead of the global cap, keyed on
  `Principal.rate_limit_key/1`. Take the default ratio from the per-scope quota in `cancellation.ex` ("Bounds").
- [ ] **8.2: per-principal count for streamed responses.** (sec M-2, instance 2)
  `transport/response_stream.ex:171`: over the count, answer with plain JSON instead of a stream.
- [ ] **8.3: per-bucket count for `GET /sse`.** (sec M-2, instance 3) `transport/sse.ex:157,248`.
  The session cap (instance 4, `session/ets_store.ex:102-123`) stays global and documented.
  **Acceptance for 8.1 to 8.3:** for each, a test where one principal at its quota does not stop a second principal.
- [ ] **8.4: bound the stream notification mailbox.** (P-07) `lib/conduit_mcp/stream_spec.ex:102-106`: apply the
  `message_queue_len` bound that `subscriptions.ex:196-207` uses; coalesce progress per token.
- [ ] **8.5: key legacy `tasks/list` by owner.** (P-10) `tasks/ets_store.ex:28,161-185`: an `{owner, task_id}` key
  or index, as `cancellation.ex:142-146` does.
- [ ] **8.6: serve stale JWKS keys during refresh.** (P-08) `oauth/key_provider/jwks.ex:236-267`: inside
  `:stale_max_age`, readers get the cached keys while one refresh runs; only a cold cache blocks. Keep
  single-flight, the 30 s cooldown and fail-closed after 24 h.
  **Acceptance:** a test with a hanging JWKS endpoint shows an authenticated request completing from stale keys.
- [ ] **8.7: precompute modern list cache hints.** (P-03) Generate the merged `{ttl_ms, scope}` per list method in
  `__before_compile__` (`cache_hints.ex:153-199`, `dsl.ex:1485`); hints as a map plus a short template list.
- [ ] **8.8: no annotation rebuild for unknown tools.** (P-04) `plugs/header_validation.ex:246-311`: skip the
  rebuild for static (DSL, Endpoint) lists; remember misses for manual servers.
  **Acceptance for 8.7 and 8.8:** the bench cases from 8.0 show modern within 3x of legacy at 200 tools and 300
  resources.

## Phase 9: Client call path and governance [client] [security] [perf]

Findings: arch M5, P-05, P-06, P-09, sec M-1 (Medium).

- [ ] **9.1: extract the call engine.** (arch M5) Move the internals behind `client.ex:638,654,1097` into a hidden
  `ConduitMcp.Client.Calls`; `client/pipeline.ex`, `client/task_requestor.ex` and `client/hub.ex` call it instead
  of the facade.
  **Acceptance:** `mix xref graph --format cycles` no longer lists `client.ex`, `client/pipeline.ex`,
  `client/task_requestor.ex` together; the public functions of `ConduitMcp.Client` are unchanged.
- [ ] **9.2: encode outside the connection process.** (P-06) Encode in the caller or exchange task and splice the
  envelope (`client/request.ex:368`, `client/connection/data.ex:237-249`); keep the binary for the 401 resend.
- [ ] **9.3: one canonical encoding per governed call.** (P-09) Produce the canonical bytes once
  (`client/tool_call.ex:62`, `client/pipeline.ex:399,430,542,562`) and reuse them for the hash, validation and the wire.
- [ ] **9.4: make baseline recording visible and durable in a hub.** (sec M-1, decision 8) Emit a telemetry event
  with `server_id`, tool name and fingerprint each time a baseline is recorded (`client/governance.ex:153-170`);
  add it to `ConduitMcp.Telemetry.events/0`. Keep hub baselines in a table owned by the hub. Document
  `approved_fingerprints: %{...}` as the production setting in `guides/client_security.md:49`.
  **Acceptance:** a hub test re-adds a server whose tool definition changed and gets `:definition_changed`.
- [ ] **9.5: memoize the hub tool set.** (P-05) `client/hub.ex:402-405,459-481`: cache the `ToolSet` in the hub
  table keyed by cache `version` plus `:assigns` and `:principal`. Design the table with 9.4.

## Phase 10: Structure [arch]

Findings: arch H1, arch H2 (High), arch M1, M2, M3, M4, M6, M7 (Medium).

- [ ] **10.1: cut the 25-file server cycle.** (arch H1, decision 7) Repoint `protocol_test.exs:83,115,142` and
  `protocol_property_test.exs:38` to `ConduitMcp.Handler.methods/0`; delete `protocol.ex:139`.
  **Acceptance:** the largest runtime cycle is 5 files or fewer.
- [ ] **10.2: make `OptionalDeps` a leaf.** (arch H2, decision 6) Callers pass the gated module
  (`optional_deps.ex:24-29` attributes and the zero-arity wrappers go).
  **Acceptance:** `mix xref graph --source lib/conduit_mcp/transport/sse.ex --sink lib/conduit_mcp/client/oauth/pkce.ex`
  finds no path.
- [ ] **10.3: state no longer calls hidden handler modules.** (arch M1) Move `valid_input_requests?/1` to
  `ConduitMcp.MRTR` (`ext/tasks.ex:262`); pass `Subscriptions.Filter` its predicates (`subscriptions/filter.ex:53-54,183-184,203`).
- [ ] **10.4: shared helpers out of server modules.** (arch M2) `traceparent/1` to `ConduitMcp.Headers`; the
  log-level list to `ConduitMcp.Log`; delete the copy at `client/connection/inbound.ex:33`.
- [ ] **10.5: the stream sink carries its encoder.** (arch M3) `stream_spec.ex:84,105`: the sink takes an encode
  function defaulting to `SSEStream.frame/1`; add a public `StreamSpec.run/2`. `Client.Transport.InProcess` stops
  encoding to SSE and parsing it back.
- [ ] **10.6: one janitor.** (arch M4, decision 13) A generic `ConduitMcp.Janitor` with the failure isolation of
  `session/janitor.ex:128-134`; a test with a raising custom tasks store shows the janitor survives.
- [ ] **10.7: transports stop recompiling with the client.** (arch M6) Move the two macros of
  `transport/shared.ex` into an alias-free module that `transport/sse.ex:113` and `transport/streamable_http.ex:204` `use`.
  **Acceptance:** `mix xref graph --label compile-connected` shows neither transport depending on `client/`.
- [ ] **10.8: runtime code out of `dsl.ex`.** (arch M7) Extract `ConduitMcp.UriTemplate` (`dsl.ex:2215-2289`);
  `ConduitMcp.DSL.extract_uri_params/2` stays as a delegate. Match the URI once per templated read instead of up
  to three times (`dsl.ex:1943-1950,2154,2161-2171`), keeping the match order.
  **Acceptance:** no `cache_hints.ex ↔ dsl.ex` cycle; `mix bench uri_template` not slower.

---

# Part C: 0.12.0, Low and breaking

## Phase 11: Security Lows [security]

- [ ] **11.1: unowned tasks on an authenticated transport.** (sec L-1, decision 9) Log once; `tasks.ex:80,248-254`.
- [ ] **11.2: param checks after the message limiter.** (sec L-2) Only the version, method and name checks run
  before `:message_rate_limit` (`transport/shared.ex:125-126`); bound the 1,000 `handle_subscribe_resource/2`
  callbacks per listen (`subscriptions/filter.ex:59,202`).
- [ ] **11.3: static-credential principal id.** (sec L-3, decision 10) Keyed HMAC when `:principal_key` is set
  (`plugs/auth.ex:288-304`); the guide recommends `:principal_id`. Before starting, check whether a principal id
  is compared across nodes (shared session store, distributed rate-limit buckets) and record the answer.
- [ ] **11.4: loopback callback checks `state`.** (sec L-4) `client/oauth/loopback.ex:63-73`: consume the one-shot
  only on a constant-time `state` match; answer anything else 400.
- [ ] **11.5: limit inbound notifications.** (sec L-6, P-22) Apply the existing token bucket to the generic branch
  (`client/connection/inbound.ex:76-79,142-147`) and bound subscriber delivery as the notifier does.
- [ ] **11.6: document the per-client-name atom.** (sec L-7, decision 11) `guides/client.md` next to `:finch`.
- [ ] **11.7: shipped defaults.** (sec L-8) Warn once at `init/2` when `:auth` is unset
  (`transport/shared.ex:560-561`); add an `:allowed_hosts` option to `plugs/origin_validation.ex`; put
  `expected_issuers` in the first example of `guides/client_oauth.md`.

## Phase 12: Performance Lows [perf]

- [ ] **12.1: legacy tasks table.** (P-11) Maximum age for non-terminal rows in `cleanup/1`
  (`tasks/ets_store.ex:121-143`); `write_concurrency: true` at `:245`.
- [ ] **12.2: precompute validation lookups.** (P-12) Per-schema name maps at compile time beside `dual/1`
  (`dsl/schema_builder.ex:539-550`); drop the second atom conversion at `endpoint.ex:539-548`.
- [ ] **12.3: streamed response copies.** (P-13) Encode to iodata inside the task
  (`transport/response_stream.ex:61,118-122`); `JSON.encode_to_iodata!` in `send_json/3` (`transport/shared.ex:851`).
- [ ] **12.4: `write_concurrency: true`, not `:auto`.** (P-14) `session/ets_store.ex:68`, `cancellation.ex:147-153`,
  `transport/sse_stream.ex:359`.
- [ ] **12.5: small repeated work.** (P-15) Resolve the version once in `Shared.init/2`; classify a legacy request
  once; one ETS row per `{jwks_uri, kid}` with a prebuilt signer; build the claims configuration once.
- [ ] **12.6: app views.** (P-16, decision 12) A compile-time embed option with `@external_resource` (`dsl.ex:2200-2210`).
- [ ] **12.7: one task per hook phase.** (P-17) Spike: can all hooks of a phase share one task while each keeps
  its own timeout, its `{:hook_failed, id, kind}` attribution and its telemetry? If not, record why and leave
  `client/hooks.ex:652` as it is.
- [ ] **12.8: `Cache.stale?/2`.** (P-18) `client/pipeline.ex:322-327`.
- [ ] **12.9: encode a published notification once.** (P-19) `subscriptions.ex:170-172`, `subscriptions/stream.ex:280-287`.
- [ ] **12.10: sweep with `:ets.select_delete/2`.** (P-20) The four `cleanup` functions at
  `session/ets_store.ex:160-180`, `cancellation.ex:476-496`, `tasks/ets_store.ex:121-143`, `ext/tasks/ets_store.ex:86-103`.
- [ ] **12.11: `:log` transport option.** (P-21) A level or `false`, resolved in `Shared.init/2` (`transport/shared.ex:109`).

## Phase 13: Test Lows [test]

- [ ] **13.1: `Stdio.PortOwner`.** (T-14) A `sh -c 'sleep 60'` server that never reads stdin, plus a write loop,
  for `:write_queue_full`; a non-normal port exit.
- [ ] **13.2: hook events beyond pre-tool-call.** (T-15) Extend the table at `client/pipeline_test.exs:360-389` to
  the other five events.
- [ ] **13.3: `Cancellation` fall-through clauses.** (T-16) Cover the reachable ones
  (`cancellation.ex:338,366,374,391`); document the missing-table path (`:602`) as unreachable while the owners run.
- [ ] **13.4: `async: false` without a reason.** (T-17) Flip `client/secret_test.exs` and `telemetry_test.exs` to
  `async: true`; move the mutating test at `endpoint_test.exs:558-564` into a small sync module; add the one-line
  reason to the six justified sync files.
- [ ] **13.5: `:integration` tags.** (T-18) `transport/streamed_response_test.exs`, `transport/subscriptions_listen_test.exs`.
- [ ] **13.6: tautological tests.** (T-19) `prom_ex_test.exs:8-14,127-134,271-276`, `session/janitor_test.exs:15-26`:
  delete or replace with behaviour assertions.
- [ ] **13.7: oversized test files.** (T-20) Group `client/http_scripted_test.exs` by HT-n. Split any of the other
  nine files along `describe` seams when a task in this plan adds more than 50 lines to it.
- [ ] **13.8: parkers and wall-clock asserts.** (T-21) Replace `Process.sleep(:infinity)` parkers with
  `receive do end`; revisit `client/transport/stdio_test.exs:385` and `client/handler_runtime_test.exs:309`.
- [ ] **13.9: `FakeTransport` models HTTP too.** (T-22) Implement `set_auth/2`; two connection tests pushing
  `{:unauthorized, ...}` and `{:session_expired, ...}`.
- [ ] **13.10: direct tests for pure modules.** (T-23) `Client.Canonical`, `Client.Wire`, `Client.OAuth.URL`
  (`Shaping` is 7.5); `Subscriptions.Admission` gets one direct test.
- [ ] **13.11: properties.** (T-24) `Era.classify` totality, `Subscriptions.Filter.parse/3`, server SSE framing
  parsed back by `Client.SSE`, the `UriTemplate` round trip (after 10.8), JSON Schema versus NimbleOptions agreement.
- [ ] **13.12: supervised janitors in tests.** (T-25) `start_supervised!` in `session/janitor_test.exs` and
  `tasks/janitor_test.exs:44`.

## Phase 14: Architecture Lows [arch]

- [ ] **14.1: `:persistent_term` key.** (arch L1) `{ConduitMcp.Validation, :config}`; `application.ex:93` calls
  `Validation.update_validation_config/1`.
- [ ] **14.2: helper edges in the client config cluster.** (arch L2) `Config.describe/1` to a leaf;
  `bearer_token?/1` out of the transport; `governance/owner.ex` takes `{name, governance}`; shared validators to
  `Client.Config.Validators`.
- [ ] **14.3: `Data.new/3` receives its sub-states.** (arch L3) `client/connection/data.ex:105,126,135`.
- [ ] **14.4: `child_env/3` beside its caller.** (arch L4) `client/transport/stdio.ex:501`.
- [ ] **14.5: `StreamableHTTP.Options`.** (arch L5) Extract the option schema, checks and validators
  (`client/transport/streamable_http.ex:1-194,295-430,1049-1157`).
- [ ] **14.6: `ConduitMcp.Telemetry.DefaultLogger`.** (arch L6) Move the `handle_event/4` clauses (`telemetry.ex:1178-1591`).
- [ ] **14.7: one `ensure_table` and one session-store lookup.** (arch L10) `EtsOwner.ensure/2` for the six copies;
  one `Session.store/1` for `era.ex:222` and `transport/streamable_http.ex:273,389,432`.
- [ ] **14.8: docs grouping.** (arch L11) `Subscriptions.Admission` into a group in `mix.exs`; `@moduledoc false`
  on the bench task.
- [ ] **14.9: notifier follows the connection rules.** (arch L12) Precompute `notifier?` in `Config.new!/1`; start
  the notifier under the client's task supervisor (`client/connection/notifier.ex:20-25`).
- [ ] **14.10: document the hub manager.** (arch L13) Fourth `handle_call` coordinator, in `CLAUDE.md`.
- [ ] **14.11: supervision tree.** (arch L14) Group the ETS owners under a sub-supervisor with a higher restart
  intensity; add a `config :conduit_mcp, :jwks_owner` switch in the style of the janitor keys; document that slot
  and admission counts under-count after an owner crash.
- [ ] **14.12: folder layout.** (arch L15) Move governance files under `client/governance/` and wire structs under
  `client/types/` without renaming modules; give the 12 nested modules their own files.
- [ ] **14.13: requirement strings agree with `mix.exs`.** (arch L16, deps L9) One test reading
  `Mix.Project.config()[:deps]` and asserting each `OptionalDeps` tuple; fix `guides/rate_limiting.md:12`.

## Phase 15: Dependency and CI Lows [deps] [ci]

- [ ] **15.1: `hammer` scope.** (deps L2) `only: :test`; state "Hammer ~> 7.2 (`hit/3`)" in `guides/rate_limiting.md`.
- [ ] **15.2: declare `:telemetry`.** (deps L3, part) `{:telemetry, "~> 1.0"}`; drop it from `extra_applications`.
- [ ] **15.3: `peep`.** (deps L4) No change here; held by `prom_ex`. Note it in the scratchpad and do not add a requirement.
- [ ] **15.4: Dependabot for Mix.** (deps L5) `mix` ecosystem, weekly, `lockfile-only`, grouped; group the actions too.
- [ ] **15.5: docs gate and README image.** (deps L6) A `docs` job with `mix docs --warnings-as-errors` in
  `publish.needs`; an absolute URL or `assets:` for `images/header.jpeg`.
- [ ] **15.6: Dialyzer PLT cache.** (deps L7) `plt_local_path` and `plt_core_path` under `priv/plts`, ignored; its
  own cache key.
- [ ] **15.7: Sobelow.** (deps L8) `mix sobelow --config --no-router --exit`; `mix.exs:158` to `~> 0.20`.
- [ ] **15.8: formatter.** (deps L10) `export: [locals_without_parens: ...]` for the DSL and Component macros;
  add `{dev,bench}/**/*.{ex,exs}` to `inputs`.
- [ ] **15.9: tracked working notes.** (deps L11, rest) Ask the user whether `.claude/plans/**/reviews/security.md`
  and the other 66 tracked note files stay in the public repository; act on the answer.
- [ ] **15.10: CI hardening.** (deps L12) `persist-credentials: false` on the nine other checkouts; build docs
  without `HEX_API_KEY`, then publish package and docs separately; open an issue when the scheduled audit fails.
  The `hex-release` protection is a GitHub setting only the user can check.

## Phase 16: Breaking changes [breaking]

Confirm each task with the user before starting it (decision 14).

- [ ] **16.1: optional `bandit` and `hpax`.** (deps M3, deps L3 rest) `optional: true` on both; gate
  `Client.OAuth.Loopback` on `Code.ensure_loaded?(Bandit)` with an `OptionalDeps` check from `Loopback.start/1`;
  declare `{:thousand_island, "~> 1.0", optional: true}`; extend `bare_consumer_check.sh:139-168` with `absent!(Bandit)`.
- [ ] **16.2: hide plumbing modules.** (arch M8) `@moduledoc false` on `Client.Connection`, `Client.Registry`,
  `Client.Request`, `Client.Cache`, `Client.Negotiation`, `Transport.Shared`, `EtsOwner` and the `*.Owner`
  modules; move their prose to guides; update `groups_for_modules`.
- [ ] **16.3: tasks vocabulary.** (arch L7) Rename to `ConduitMcp.Tasks.Legacy` and `ConduitMcp.Tasks`, or mirror
  the handler names; the user picks.
- [ ] **16.4: generic module names.** (arch L8) `Transport.Shared`, `Handler.Common`, `Reflect`, `Client.Input`
  versus `Client.Intake`, `Ets` versus `ETS`.
- [ ] **16.5: stream family.** (arch L9) Move `Subscriptions.Stream` to `Transport.ListenStream`.

## Phase 17: Release 0.12.0 [docs]

- [ ] **17.1: CHANGELOG and version.** `### Breaking changes` names each opt-out or says why there is none:
  `Protocol.methods/0` removed, `:telemetry` requirement, and whatever Phase 16 shipped. `### Added`: the
  per-principal quotas, `:log`, `:allowed_hosts`, `:principal_key`, `:jwks_owner`, the baseline telemetry event.
- [ ] **17.2: `CLAUDE.md`.** Test count (about 2,450 is stale), the removed NimbleOptions pin, the hub manager,
  the generic janitor, any moved or renamed modules.
- [ ] **17.3: run the release verification list** and record the results.

---

## Risks

- **1.2 changes which keys become atoms.** An undeclared key that is an existing atom is an atom today and a
  string afterwards. If a host's handler relies on that for `additional_properties` bags, it sees a different key type.
- **1.3 changes error text** that clients may parse. It is listed under `### Changed` in 0.11.5.
- **4.2 rests on unchecked metadata.** If hex.pm does not confirm the hackney and Swoosh requirements, keep the
  `idna` entry and only correct the comment at `mix.exs:139`.
- **4.1 rests on Finch's changelog.** Finch 0.21 was not compiled; 5.4 is what proves the new floor.
- **8.1 to 8.3 add refusals** where there were none. A single-tenant host with one principal hits the
  per-principal quota before the global cap unless the defaults are generous.
- **10.1 removes a public function** in a pre-1.0 minor. Only tests call it in this repository.
- **12.7 may not be possible** without losing per-hook timeouts or attribution; it is a spike with a stated exit.
- **Perf numbers were measured on Elixir 1.21.0-rc.0 / OTP 29**, by calling the handler without a socket. P-01
  was also reproduced on 1.18.3 / 27.2; the others were not.

**Self-check**

- *What would make this plan wrong?* The idna claim (4.2) and the cross-node effect in decision 10; both have a
  check before the edit.
- *What is the riskiest task?* 1.2 and 1.3: they sit on every validated call and change visible output. The red
  test and the three validation suites bound them.
- *What was left out?* Nothing from the audit. Two findings end as "no change" by design: deps L4 (`peep`) and
  the session cap in sec M-2.

## Findings covered

| Track | Finding → task |
|---|---|
| Architecture (26) | H1 10.1 · H2 10.2 · M1 10.3 · M2 10.4 · M3 10.5 · M4 10.6 · M5 9.1 · M6 10.7 · M7 10.8 · M8 16.2 · L1 14.1 · L2 14.2 · L3 14.3 · L4 14.4 · L5 14.5 · L6 14.6 · L7 16.3 · L8 16.4 · L9 16.5 · L10 14.7 · L11 14.8 · L12 14.9 · L13 14.10 · L14 14.11 · L15 14.12 · L16 14.13 |
| Performance (22) | P-01 1.1 to 1.3 · P-02 3.2 · P-03 8.7 · P-04 8.8 · P-05 9.5 · P-06 9.2 · P-07 8.4 · P-08 8.6 · P-09 9.3 · P-10 8.5 · P-11 12.1 · P-12 12.2 · P-13 12.3 · P-14 12.4 · P-15 12.5 · P-16 12.6 · P-17 12.7 · P-18 12.8 · P-19 12.9 · P-20 12.10 · P-21 12.11 · P-22 11.5 |
| Security (10) | M-1 9.4 · M-2 8.1 to 8.3 · L-1 11.1 · L-2 11.2 · L-3 11.3 · L-4 11.4 · L-5 2.2 · L-6 11.5 · L-7 11.6 · L-8 11.7 |
| Tests (25) | T-1 2.1 · T-2 5.3 · T-3 7.1 · T-4 7.2 · T-5 7.3 · T-6 7.4 · T-7 7.5 · T-8 3.1 · T-9 7.6 · T-10 7.7 · T-11 5.1, 5.2 · T-12 7.8 · T-13 7.9 · T-14 13.1 · T-15 13.2 · T-16 13.3 · T-17 13.4 · T-18 13.5 · T-19 13.6 · T-20 13.7 · T-21 13.8 · T-22 13.9 · T-23 13.10 · T-24 13.11 · T-25 13.12 |
| Dependencies (18) | H1 4.1 · H2 4.2 · H3 1.4, 1.5 · M1 4.3, 5.4 · M2 5.3, 5.4 · M3 16.1 · L1 4.4 · L2 15.1 · L3 15.2, 16.1 · L4 15.3 · L5 15.4 · L6 15.5 · L7 15.6 · L8 15.7 · L9 14.13 · L10 15.8 · L11 0.2, 15.9 · L12 15.10 |

Deferred: none.
