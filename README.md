# moirai

[![CI](https://github.com/otakup0pe/moirai/actions/workflows/ci.yml/badge.svg)](https://github.com/otakup0pe/moirai/actions/workflows/ci.yml)
[![Maintenance](https://img.shields.io/maintenance/yes/2026.svg)](https://github.com/otakup0pe/moirai)
[![Release](https://img.shields.io/github/v/release/otakup0pe/moirai)](https://github.com/otakup0pe/moirai/releases/latest)
[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

Moirai assembles an Erlang/OTP agent from
[erl_llm](https://github.com/otakup0pe/erl_llm),
[lachesis](https://github.com/otakup0pe/lachesis),
[erl_openrouter](https://github.com/otakup0pe/erl_openrouter),
[erl_anthropic](https://github.com/otakup0pe/erl_anthropic),
[erl_mcp](https://github.com/otakup0pe/erl_mcp),
[klotho](https://github.com/otakup0pe/klotho), and
[Magicbeam](https://github.com/otakup0pe/magicbeam).

Named after the Greek Fates collectively: Klotho spins the thread;
the Moirai are the assembled whole.

## What it demonstrates

Moirai is a learning artifact, not a production application. The
application itself is the demo:

- erl_llm provides neutral messages, tools, results, and the backend contract
- lachesis provides route selection, resilience policy, and the backend registry
- erl_openrouter and erl_anthropic provide independent one-attempt backends
- Klotho owns the provider-blind multi-turn tool-use loop
- erl_mcp discovers weather and repository tools asynchronously
- Shellbeam provides the interactive command shell
- local tools inspect the real Moirai checkout, not a fixture project

The weather MCP is an isolated
[Open-Meteo](https://open-meteo.com/) sidecar and needs no API key.
A GeoIP lookup contributes an approximate location to the initial
agent context. Both are optional: startup and local chat tools remain
available if either endpoint is slow or unavailable. Before the
first degraded chat, the shell names unavailable resources and the
agent context records the same fact, so the model does not mistake a
connection failure for a missing integration. `status` reports the
reason; after `reset`, `retry` rediscovers only failed resources.

## Requirements

Docker and a key for the selected provider:

```bash
# OpenRouter (default preset)
export OPENROUTER_API_KEY=sk-or-v1-...
make demo

# Native Anthropic Messages API
export MOIRAI_PRESET=anthropic-default
export ANTHROPIC_API_KEY=sk-ant-...
make demo
```



The custom Shellbeam prompt accepts natural language directly. Its
built-in commands are:

- `tools` — show tools discovered so far
- `status` — show the preset, route, model, generation options, and discovery state
- `telemetry` — show recent LLM requests with latency, attempts, errors, and tokens
- `preset` — list every preset with the options it sends
- `preset anthropic-effort-high` — switch presets before chatting
- `reset` — discard the current conversation (required before switching presets)
- `retry` — retry failed MCP resources after resetting an active conversation
- `help` — show shell help
- `quit` — summarize the conversation and leave the shell
- `exit` — leave immediately without a summary

Moirai starts the shell immediately with `list_directory`, `read_file`, and
`llm_telemetry`. Ask Moirai “Show me the last LLM request” to use the tool.
The tool and the `telemetry` command read the same in-memory history of the
last 20 completed Lachesis requests in this Moirai instance, newest first.
The history contains request summaries and clears when Moirai stops.

If background MCP discovery is still running, the first
chat waits for it before creating the Klotho agent so that weather and
repo-namespaced gitmcp.io tools remain available for the conversation.

For a regular Erlang shell:

```bash
make shell
```

One-shot use returns Klotho's result record:

```erlang
moirai:run(#{
    preset => <<"anthropic-effort-high">>,
    prompt => <<"Inspect this checkout and explain its OTP structure.">>,
    verbose => true
}).
```

`MOIRAI_PRESET` names the preset to start from. Without it,
`MOIRAI_PROVIDER` (`openrouter` or `anthropic`, default `openrouter`)
selects the first preset for that provider. A value either variable
does not name is reported as `{error, {unknown_preset, _}}` instead of
crashing the shell.

`MOIRAI_OPENROUTER_MODEL` and `MOIRAI_ANTHROPIC_MODEL` still override
the preset's model for that provider, because model ids rot faster
than anything else here. An override is not silent: `status` reports
whether the model came from the preset or from the environment. Set
`MOIRAI_PROJECT_ROOT`,
`MOIRAI_GEOIP_URL`, or `MOIRAI_WEATHER_MCP_URL` to override their
defaults. Provider credentials remain in `OPENROUTER_API_KEY` or
`ANTHROPIC_API_KEY`; they are validated before an agent starts and are
never part of the Moirai run options.

## Presets

A preset bundles a provider, a model, and the generation options that
provider actually accepts. The asymmetry is the lesson, so the list
shows it rather than hiding it behind a uniform interface:

| Preset | Provider | Model | Sends |
|--------|----------|-------|-------|
| `openrouter-deterministic` | openrouter | `google/gemma-4-26b-a4b-it` | `temperature=0.0` |
| `anthropic-default` | anthropic | `claude-sonnet-5-5` | no generation options |
| `anthropic-fast` | anthropic | `claude-haiku-5-5` | no generation options |
| `anthropic-effort-high` | anthropic | `claude-sonnet-5-5` | `output_config.effort=high` |

Moirai owns this curated table; Lachesis owns the opaque profile
constructor behind it. Selecting a preset constructs and validates the
resolved provider/model/options profile before Klotho starts.

The Anthropic Messages API removed `temperature`, `top_p`, and
`top_k`; sending any of them is a 400, and the adapter refuses them
locally rather than quietly dropping the request's stated intent.
`output_config.effort` (`low`, `medium`, `high`) is Anthropic's
replacement axis, and it is not the same knob. OpenRouter still
honours `temperature`, so only that route asks for determinism.

`moirai:presets()` returns the same table, and `preset` in the shell
prints it with a note per entry.

## Dependency tree

```text
moirai
├── erl_llm          neutral contract and standalone execution
├── lachesis         route policy, resilience, and backend registry
├── erl_openrouter   OpenRouter backend
├── erl_anthropic    native Anthropic Messages backend
├── erl_mcp          MCP client
├── klotho           provider-blind agent/tool-use loop
└── magicbeam
    ├── shellbeam    interactive shell
    ├── hotbeam      optional development reloads
    └── thunderbeam  optional supervision testing
```

Hotbeam and Thunderbeam ship with the dependency but remain disabled
by default.

## Testing

All standard targets run in Docker. The `local-*` variants require
OTP 27+ and rebar3. When Lachesis, the two provider adapters, and Klotho
are available as sibling checkouts, standard targets use them with the
published `erl_llm` version. `make test-provider-seam` requires those four
checkouts. `make test` runs EUnit, runtime smoke, Dialyzer, coverage, Compose
validation, and the PTY/Edlin demo smoke test. The provider contract tests
run Moirai's echo-tool flow through both presets using HTTP fixtures. They
also check Lachesis retry, circuit breaker, rate limiter, and telemetry
behavior without making provider calls.

CI runs `make test-locked`, which runs the same checks against `rebar.lock`
with fresh Docker volumes and no local checkouts or provider keys. Use
`make dev-upgrade` after changing a dependency tag, then review the lockfile
and run `make test-locked` before committing both files.

```bash
make compile
make test-locked
make dialyzer
make shell
```

`make test-live` is the opt-in application proof. It requires both provider
keys, runs the same echo-tool scenario through `openrouter-deterministic` and
`anthropic-fast`, and prints each upstream request ID. It makes paid API calls
and is not part of the default gate.

## Public-endpoint posture

The demo publishes no local ports. The weather container is read-only,
drops Linux capabilities, runs with `no-new-privileges`, and limits the
single private-network client to 30 requests per minute. Remote
weather, GeoIP, gitmcp.io, and OpenRouter services still receive the
minimum request metadata needed to answer; do not use the demo for
sensitive prompts or private source trees.

## Note on AI usage

This project has been developed with AI assistance. AI-assisted
contributions are welcome when they are human-reviewed, explicitly
declared, and the contributor can explain and defend them.

## License

Apache-2.0. See [LICENSE](LICENSE).
