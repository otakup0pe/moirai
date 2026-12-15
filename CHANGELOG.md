# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- Route OpenRouter and native Anthropic through Lachesis and `erl_llm`.
  Klotho runs the same tool loop on either route.
- Pin the provider-neutral stack to public releases and run the full test
  suite in Docker against `rebar.lock` in CI.
- Use `erl_mcp` 0.3.1 with Cowboy 2.22.0 and `erl_jev` 0.1.0 with Gun 2.9.0.

### Added

- Optional native Jev tool for checking whether supplied evidence supports a
  claim. Enable `jev_evaluate` with `MOIRAI_JEV=1`.
- **Moirai agent application** -- `moirai` assembles erl_openrouter,
  erl_mcp, Klotho, and Magicbeam into one Erlang/OTP learning artifact.
- **Interactive Shellbeam demo** -- Colored conversation boundaries,
  Edlin history and navigation, human-readable status, conversation
  reset, and summarize-on-quit.
- **Local checkout tools** -- `list_directory` and `read_file`
  inspect the real Moirai source tree while blocking traversal and
  paths excluded by `.gitignore`.
- **Asynchronous MCP discovery** -- Open-Meteo weather tools and
  repo-namespaced gitmcp.io tools connect in the background. The
  gitmcp.io guardrail permits erl_openrouter, erl_mcp, and magicbeam.
- **Approximate local weather context** -- Optional GeoIP context feeds
  the isolated Open-Meteo MCP sidecar without requiring a weather API
  key.
- **One-shot API** -- `moirai:run/1` runs a Klotho agent against the
  local project tools and returns its result record.
- **Provider presets** -- `moirai:presets/0` is an ordered table
  bundling a provider, a model, and the generation options that
  provider accepts, so the listing shows that `temperature` exists on
  exactly one route and that Anthropic's `output_config.effort` is a
  different axis. `MOIRAI_PRESET` selects one, `MOIRAI_PROVIDER` falls
  back to the first preset for that provider, and the shell's `preset`
  command lists and switches them.
- **Dependency hygiene** -- Checkout-aware Docker mounts and
  `scripts/purge-zombie-deps` prevent stale compiled dependencies from
  shadowing the active lock or checkout.
- **Consolidated test gate** -- `make test` runs EUnit, runtime startup,
  Dialyzer, coverage, Compose validation, and a real PTY/Edlin shell
  smoke test.
- Docker-based build infrastructure, GitHub Actions CI, and the Avakas
  release workflow.
