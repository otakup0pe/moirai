# moirai

[![CI](https://github.com/otakup0pe/moirai/actions/workflows/ci.yml/badge.svg)](https://github.com/otakup0pe/moirai/actions/workflows/ci.yml)
[![Maintenance](https://img.shields.io/maintenance/yes/2026.svg)](https://github.com/otakup0pe/moirai)
[![Release](https://img.shields.io/github/v/release/otakup0pe/moirai)](https://github.com/otakup0pe/moirai/releases/latest)
[![License](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)

Moirai is an interactive Erlang/OTP reference harness. It uses
[Klotho](https://github.com/otakup0pe/klotho) for the multi-turn tool loop,
[Lachesis](https://github.com/otakup0pe/lachesis) for provider routing and retries,
and [erl_llm](https://github.com/otakup0pe/erl_llm) for the shared message and
tool types. Requests go through the
[OpenRouter](https://github.com/otakup0pe/erl_openrouter) or
[Anthropic](https://github.com/otakup0pe/erl_anthropic) adapter.
[Shellbeam](https://github.com/otakup0pe/magicbeam) supplies the terminal shell,
and [erl_mcp](https://github.com/otakup0pe/erl_mcp) discovers remote tools.

## Run the demo

Install Docker with Compose and set the API key for the provider you want to use.

```bash
# OpenRouter
export OPENROUTER_API_KEY=...
make demo

# Anthropic
export ANTHROPIC_API_KEY=...
MOIRAI_PRESET=anthropic-default make demo
```

Ask “Where does Moirai assemble its tool list?” Then follow up with
“Which of those tools are available when MCP discovery fails?” Follow-up
prompts reuse the conversation until you run `reset` or exit.

| Command | What it does |
| --- | --- |
| `tools` | List available tools |
| `status` | Show the active model, generation options, and resource status |
| `telemetry` | Show recent model requests, including latency, retries, errors, and token counts |
| `preset` | List the available presets |
| `preset anthropic-effort-high` | Change presets before chatting |
| `reset` | Start a new conversation |
| `retry` | Retry failed discovery after resetting an active conversation |
| `help` | List shell commands |
| `quit` | Request a closing summary and exit |
| `exit` | Exit immediately |

The built-in tools list and read files in the checkout mounted at `/app`
and expose recent LLM request summaries. Weather and tools from selected
public GitHub repositories connect over MCP in the background. The demo
repository list is defined in [`moirai_mcp_config.erl`](src/moirai_mcp_config.erl).
The first prompt waits up to the discovery deadline. If a resource fails, the shell
reports it and the agent continues with the tools it has.

## Native Jev demo

Set `TYPESAFE_API_KEY` alongside the key for your chat provider. Run
`MOIRAI_JEV=1 make demo`, then enter `tools` to see `jev_evaluate`.

> Use `jev_evaluate` to check the claim “build 42 deployed successfully”
> against this evidence: “The deployment report for build 42 says
> status=completed.” Show the advisory answer, model version, and usage.

Moirai calls `erl_jev` directly with the `claim-support-v1` question set.
The call sends the claim and evidence to TypeSafe System One and can incur
usage charges. Use the sample above or evidence you can share.

## Choose a provider and model

`MOIRAI_PRESET` selects a named preset. In its absence, `MOIRAI_PROVIDER`
selects the first preset for `openrouter` or `anthropic`. OpenRouter is the
default. Set `MOIRAI_OPENROUTER_MODEL` or `MOIRAI_ANTHROPIC_MODEL` to override
the model in your chosen provider's preset. The `status` command shows where
the active model came from. Run `reset` before switching presets in the shell.

| Preset | Model | Generation options |
| --- | --- | --- |
| `openrouter-deterministic` | `google/gemma-4-26b-a4b-it` | `temperature=0.0` |
| `anthropic-default` | `claude-sonnet-5-5` | Provider defaults |
| `anthropic-fast` | `claude-haiku-5-5` | Provider defaults |
| `anthropic-effort-high` | `claude-sonnet-5-5` | `output_config.effort=high` |

Lachesis builds a provider-specific profile from the model and generation
options before the agent starts. `moirai:presets/0` returns the built-in definitions.

## Run a single prompt from Erlang

Start the regular Erlang shell with `make shell`, then start Moirai and call
`moirai:run/1`. It returns a Klotho result record and uses the local tools by
default. The optional `model` field
overrides the preset's model for this call.

```erlang
application:ensure_all_started(moirai).
moirai:run(#{
    preset => <<"anthropic-effort-high">>,
    prompt => <<"Inspect this checkout and explain its OTP structure.">>
}).
```

When launching Moirai directly, use `MOIRAI_PROJECT_ROOT` for the local
read tools, `MOIRAI_GEOIP_URL` for the optional location lookup, and
`MOIRAI_WEATHER_MCP_URL` for the weather endpoint. Provider keys come from
`OPENROUTER_API_KEY` and `ANTHROPIC_API_KEY`.

## Testing

All standard targets run in Docker. The `local-*` variants require
OTP 27+ and rebar3. When Lachesis, the two provider adapters, and Klotho
are available as sibling checkouts, standard targets use them with the
published `erl_llm` version. `make test-provider-seam` requires those four
checkouts. `make test` runs EUnit, runtime smoke, Dialyzer, coverage, Compose
validation, and the PTY/Edlin demo smoke test. HTTP fixtures exercise Moirai's
tool wiring through both chat providers, including the native Jev round trip.
The suite also covers conversation continuity and local telemetry.

CI runs `make test-locked`, which runs the same checks against `rebar.lock`
with fresh Docker volumes and no local checkouts or provider keys. Use
`make dev-upgrade` after changing a dependency tag, then review the lockfile
and run `make test-locked` before committing both files. Checkout-based
builds can omit overridden dependencies from `rebar.lock`. Refresh the
release lock with `make dev-upgrade` if the locked gate reports missing refs.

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

## Network access

The demo exposes no host ports. It sends prompts and tool results to the selected
LLM provider. The shell also contacts gitmcp.io for public repository tools and
can use GeoIP to add approximate location context for the Open-Meteo sidecar.
Use a checkout and prompts you can share with the selected provider.

## Note on AI usage

This project has been developed with AI assistance. AI-assisted
contributions are welcome when they are human-reviewed, explicitly
declared, and the contributor can explain and defend them.

## License

Apache-2.0. See [LICENSE](LICENSE).
