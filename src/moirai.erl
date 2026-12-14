-module(moirai).

-include_lib("klotho/include/klotho.hrl").

-export([shell/0, spawn_shell/0, run/1, chat/1, tools/0, status/0,
         presets/0, preset/1, preset_spec/1, reset/0, retry_resources/0,
         summarize/0, banner/0, version/0]).

-ifdef(TEST).
-export([build_config/5, preflight/2, safe_stop/1, safe_stop_client/1,
         namespace_gitmcp_tools/2, default_model/1, resource_prompt/2,
         discover_endpoint/4, start_failed_resource_discovery/2,
         install_test_state/1, clear_test_state/0]).
-endif.

-type provider() :: openrouter | anthropic.
%% `options' names every generation axis moirai knows how to send. It is
%% deliberately closed: adding a preset that sends a new axis must update
%% this type, which is the same "state the contract" discipline the preset
%% consistency test enforces for sampling.
-type preset_options() :: #{
    temperature => float(),
    output_config => map()
}.
-type preset() :: #{
    name := binary(),
    provider := provider(),
    model := binary(),
    options := preset_options(),
    note := binary()
}.
-type model_source() :: preset | {environment, binary()}.
-type preset_error() :: {unknown_preset, binary() | {provider, binary()}}.

-export_type([provider/0, preset/0, preset_options/0, model_source/0,
              preset_error/0]).

-define(STATE_KEY, {?MODULE, shell_state}).
-define(OPENROUTER_MODEL, <<"google/gemma-4-26b-a4b-it">>).
-define(ANTHROPIC_MODEL, <<"claude-sonnet-5-5">>).
-define(ANTHROPIC_FAST_MODEL, <<"claude-haiku-5-5">>).
-define(MAX_TOKENS, 4096).
-define(MAX_STEPS, 10).
-define(MAX_WALL_CLOCK_MS, 120000).
-define(LLM_TIMEOUT_MS, 60000).
-define(TOOL_TIMEOUT_MS, 30000).
-define(MCP_TIMEOUT_MS, 60000).
-define(SUMMARY_PROMPT, <<"Summarize our conversation in a concise closing "
    "note. Include what we learned, any decisions made, and useful next "
    "steps. Do not call tools.">>).

-define(BASE_PROMPT, <<"You are Moirai, an Erlang/OTP agent application "
    "assembled from erl_llm, lachesis, erl_openrouter, erl_anthropic, "
    "erl_mcp, klotho, and magicbeam. "
    "You can inspect the real Moirai source checkout with list_directory "
    "and read_file, and search the public Erlang agent-stack repositories "
    "with MCP tools as they become available. Use llm_telemetry to inspect "
    "recent LLM requests. Use tools before making claims about the project. "
    "Be concise.">>).

-spec spawn_shell() -> pid().
spawn_shell() ->
    spawn(fun shell/0).

-spec shell() -> terminated | {error, preset_error()}.
shell() ->
    case new_shell_state() of
        {error, {unknown_preset, Name}} = Error ->
            io:format(
                standard_error,
                "Unknown preset ~tp. Available presets: ~ts~n",
                [Name, preset_names()]),
            Error;
        {ok, State} ->
            run_shell(State)
    end.

run_shell(State) ->
    PreviousAnsi = application:get_env(magicbeam, shellbeam_ansi),
    ok = application:set_env(magicbeam, shellbeam_ansi, true),
    try
        put(?STATE_KEY, State),
        start_resource_discovery(),
        try
            shellbeam:start_shell(
                [moirai_shell],
                "moirai",
                #{banner => banner()})
        after
            teardown_shell()
        end
    after
        restore_shell_ansi(PreviousAnsi)
    end.

-spec run(map()) -> {ok, #klotho_result{}} | {error, term()}.
run(Opts) when is_map(Opts) ->
    case requested_preset(Opts) of
        {error, _} = Error ->
            Error;
        {ok, Spec} ->
            run_preset(Spec, Opts)
    end.

requested_preset(Opts) ->
    case maps:find(preset, Opts) of
        error -> default_preset();
        {ok, Name} -> preset_spec(Name)
    end.

run_preset(Spec, Opts) ->
    Model = maps:get(model, Opts, resolved_model(Spec)),
    case preflight(Spec, Model) of
        {error, _} = Error ->
            Error;
        {ok, Profile} ->
            Verbose = maps:get(verbose, Opts, false),
            Telemetry = maps:get(telemetry, Opts, Verbose),
            Root = maps:get(project_root, Opts, project_root()),
            Tools = maps:get(tools, Opts, local_tools(Root)),
            Prompt = to_binary(maps:get(prompt, Opts)),
            Config = build_config(
                Profile, Tools, Telemetry, ?BASE_PROMPT, Prompt),
            {ok, Pid} = klotho_agent:start_link(Config),
            unlink(Pid),
            Result = klotho_agent:run(Pid, ?MAX_WALL_CLOCK_MS + 5000),
            safe_stop(Pid),
            Result
    end.

-spec chat(binary() | string()) ->
    {ok, #klotho_result{}} | {error, term()}.
chat(Message0) ->
    State0 = state_for_chat(),
    Message = to_binary(Message0),
    case maps:get(agent, State0) of
        undefined ->
            Spec = maps:get(preset, State0),
            Model = maps:get(model, State0),
            case preflight(Spec, Model) of
                {error, _} = Error ->
                    Error;
                {ok, Profile} ->
                    Config = build_config(
                        Profile,
                        maps:get(tools, State0),
                        true,
                        maps:get(system_prompt, State0),
                        Message),
                    {ok, Pid} = klotho_agent:start_link(Config),
                    put(?STATE_KEY, State0#{agent => Pid}),
                    klotho_agent:run(Pid, ?MAX_WALL_CLOCK_MS + 5000)
            end;
        Pid ->
            klotho_agent:resume(Pid, Message)
    end.

-spec tools() -> [binary()].
tools() ->
    State = refresh_state(),
    [Name || #klotho_tool{name = Name} <- maps:get(tools, State)].

-spec status() -> #{
    preset := binary(),
    provider := provider(),
    provider_route := provider(),
    model := binary(),
    model_source := model_source(),
    options := #{atom() => term()},
    tools := [binary()],
    discovery_pending := non_neg_integer(),
    discovery_errors := [{binary(), term()}],
    agent_started := boolean()
}.
status() ->
    State = refresh_state(),
    #{name := Name, provider := Provider, options := Options} =
        maps:get(preset, State),
    #{
        preset => Name,
        provider => Provider,
        provider_route => maps:get(provider_route, State),
        model => maps:get(model, State),
        model_source => maps:get(model_source, State),
        options => Options,
        tools => [ToolName || #klotho_tool{name = ToolName} <-
            maps:get(tools, State)],
        discovery_pending => maps:get(discovery_pending, State),
        discovery_errors => lists:reverse(maps:get(discovery_errors, State)),
        agent_started => is_pid(maps:get(agent, State))
    }.

%% The preset list is the lesson. Sampling parameters are per-provider,
%% and that asymmetry is the point of the demo rather than an
%% inconvenience: the Anthropic Messages API removed
%% temperature/top_p/top_k and rejects any of them, so the adapter
%% refuses them instead of dropping the request's stated intent.
%% OpenRouter still honours temperature, so only that route asks for
%% determinism; Anthropic's nearest equivalent is a different axis,
%% output_config.effort. Order is meaningful: the first preset for a
%% provider is what MOIRAI_PROVIDER resolves to.
%% underspecs cannot be satisfied here: the body is literal maps, so the
%% success typing carries exact binary widths (<<_:64,_:_*8>>) that no
%% readable spec using binary() can match. The spec is kept for readers;
%% dialyzer still checks every CALLER against the inferred, tighter type.
-dialyzer({no_underspecs, presets/0}).
-spec presets() -> [preset(), ...].
presets() ->
    [
        #{
            name => <<"openrouter-deterministic">>,
            provider => openrouter,
            model => ?OPENROUTER_MODEL,
            options => #{temperature => 0.0},
            note => <<"OpenRouter honours temperature; 0.0 asks for the "
                      "most repeatable sampling this route offers.">>
        },
        #{
            name => <<"anthropic-default">>,
            provider => anthropic,
            model => ?ANTHROPIC_MODEL,
            options => #{},
            note => <<"The Messages API rejects temperature, top_p and "
                      "top_k, so this route sends no sampling options "
                      "at all.">>
        },
        #{
            name => <<"anthropic-fast">>,
            provider => anthropic,
            model => ?ANTHROPIC_FAST_MODEL,
            options => #{},
            note => <<"Same refusal to send sampling options, on the "
                      "smaller model: the cheap route for tool loops.">>
        },
        #{
            name => <<"anthropic-effort-high">>,
            provider => anthropic,
            model => ?ANTHROPIC_MODEL,
            options => #{output_config => #{<<"effort">> => <<"high">>}},
            note => <<"Anthropic's replacement axis for the sampling "
                      "knobs it removed: output_config.effort, one of "
                      "low | medium | high.">>
        }
    ].

-spec preset_spec(atom() | binary() | string()) ->
    {ok, preset()} | {error, {unknown_preset, binary()}}.
preset_spec(Name) when is_atom(Name) ->
    find_preset(atom_to_binary(Name, utf8));
preset_spec(Name) when is_binary(Name); is_list(Name) ->
    find_preset(to_binary(Name)).

-spec preset(atom() | binary() | string()) ->
    ok | {error, conversation_active | {unknown_preset, binary()}}.
preset(Value) ->
    State = refresh_state(),
    case maps:get(agent, State) of
        undefined ->
            case preset_spec(Value) of
                {error, _} = Error ->
                    Error;
                {ok, Spec} ->
                    put(?STATE_KEY, apply_preset(Spec, State)),
                    ok
            end;
        Pid when is_pid(Pid) ->
            {error, conversation_active}
    end.

-spec reset() -> ok.
reset() ->
    State = refresh_state(),
    case maps:get(agent, State) of
        undefined -> ok;
        Pid -> safe_stop(Pid)
    end,
    put(?STATE_KEY, State#{agent => undefined}),
    ok.

-spec retry_resources() ->
    ok |
    {error, conversation_active | resources_connecting |
            no_failed_resources}.
retry_resources() ->
    State = refresh_state(),
    case {
        maps:get(agent, State),
        maps:get(discovery_pending, State),
        maps:get(discovery_errors, State)
    } of
        {Pid, _Pending, _Errors} when is_pid(Pid) ->
            {error, conversation_active};
        {undefined, Pending, _Errors} when Pending > 0 ->
            {error, resources_connecting};
        {undefined, 0, []} ->
            {error, no_failed_resources};
        {undefined, 0, Errors} ->
            case start_failed_resource_discovery(self(), Errors) of
                {[], 0} ->
                    {error, no_failed_resources};
                {Workers, Pending} ->
                    put(?STATE_KEY, State#{
                        workers => maps:get(workers, State) ++ Workers,
                        discovery_pending => Pending,
                        discovery_errors => []
                    }),
                    ok
            end
    end.

-spec summarize() ->
    {ok, #klotho_result{}} | {error, no_conversation | term()}.
summarize() ->
    State = refresh_state(),
    case maps:get(agent, State) of
        undefined ->
            {error, no_conversation};
        Pid ->
            klotho_agent:resume(Pid, ?SUMMARY_PROMPT)
    end.

-spec version() -> binary().
version() ->
    case application:load(moirai) of
        ok -> ok;
        {error, {already_loaded, moirai}} -> ok
    end,
    {ok, Vsn} = application:get_key(moirai, vsn),
    to_binary(Vsn).

-spec banner() -> binary().
banner() ->
    iolist_to_binary([
        "                         _\n",
        " _ __ ___   ___ (_)_ __ __ _(_)\n",
        "| '_  _ \\ / _ \\| | '__/ _  | |\n",
        "| | | | | | (_) | | | | (_| | |\n",
        "|_| |_| |_|\\___/|_|_|  \\__,_|_|\n",
        "\n",
        "erl_llm x lachesis x providers x erl_mcp x klotho x magicbeam\n",
        "The Erlang/OTP agent stack, talking about its own source.\n",
        "Weather and repository tools connect in the background.\n",
        "Type naturally; use help, tools, status, or reset.\n",
        "Use quit for a closing summary, or exit to leave immediately."
    ]).

new_shell_state() ->
    case default_preset() of
        {error, _} = Error ->
            Error;
        {ok, Spec} ->
            {ok, apply_preset(Spec, base_shell_state())}
    end.

base_shell_state() ->
    #{
        tools => local_tools(project_root()),
        clients => [],
        workers => [],
        discovery_pending => 0,
        discovery_errors => [],
        agent => undefined,
        weather => false,
        location_context => <<>>,
        system_prompt => ?BASE_PROMPT
    }.

-ifdef(TEST).
install_test_state(PresetName) ->
    {ok, Spec} = preset_spec(PresetName),
    put(?STATE_KEY, apply_preset(Spec, base_shell_state())),
    ok.

clear_test_state() ->
    erase(?STATE_KEY),
    ok.
-endif.

apply_preset(#{provider := Provider, model := PresetModel} = Spec, State) ->
    {Model, Source} = resolve_model(Provider, PresetModel),
    State#{
        preset => Spec,
        provider_route => Provider,
        model => Model,
        model_source => Source
    }.

local_tools(Root) ->
    [
        moirai_tools:list_directory_tool(Root),
        moirai_tools:read_file_tool(Root),
        moirai_tools:llm_telemetry_tool()
    ].

project_root() ->
    filename:absname(os:getenv("MOIRAI_PROJECT_ROOT", ".")).

start_resource_discovery() ->
    Parent = self(),
    {Workers, Pending} = start_resource_workers(
        Parent, resource_specs(), true),
    State = get(?STATE_KEY),
    put(?STATE_KEY, State#{
        workers => Workers,
        discovery_pending => Pending
    }).

start_failed_resource_discovery(Parent, Errors) ->
    Labels = maps:from_list([{Label, true} || {Label, _Reason} <- Errors]),
    Specs = [
        Spec || {Label, _Url, _Filter} = Spec <- resource_specs(),
                maps:is_key(Label, Labels)
    ],
    start_resource_workers(Parent, Specs, maps:is_key(<<"geoip">>, Labels)).

start_resource_workers(Parent, Specs, IncludeGeo) ->
    EndpointWorkers = [
        spawn(fun() -> discover_endpoint(Parent, Label, Url, Filter) end)
        || {Label, Url, Filter} <- Specs
    ],
    GeoWorkers = case IncludeGeo of
        true -> [spawn(fun() -> discover_location(Parent) end)];
        false -> []
    end,
    Workers = GeoWorkers ++ EndpointWorkers,
    {Workers, length(Workers)}.

resource_specs() ->
    WeatherUrl = to_binary(os:getenv(
        "MOIRAI_WEATHER_MCP_URL", "http://weather:3000/mcp")),
    Weather = {<<"weather">>, WeatherUrl,
        fun moirai_weather:filter_tools/1},
    GitMcp = [
        {Repo, moirai_mcp_config:gitmcp_url(Repo),
            fun(Tools) ->
                namespace_gitmcp_tools(Repo, filter_gitmcp_tools(Tools))
            end}
        || Repo <- moirai_mcp_config:allowed_repos()
    ],
    [Weather | GitMcp].

discover_location(Parent) ->
    Result = case moirai_geoip:lookup() of
        {ok, Location} -> {location, moirai_geoip:context(Location)};
        {error, Reason} -> {location_error, Reason}
    end,
    Parent ! {?MODULE, resource, Result}.

discover_endpoint(Parent, Label, Url, Filter) ->
    Config = #{
        server_url => Url,
        transport => erl_mcp_transport_http_streamable,
        auth => none,
        client_info => #{name => <<"moirai">>, version => version()}
    },
    %% Supervised, never started here: an MCP client traps exits and
    %% would terminate along with this short-lived worker, leaving the
    %% shell holding a dead pid.
    case moirai_mcp_sup:start_client(Config) of
        {ok, Pid} ->
            discover_tools(Parent, Label, Filter, Pid);
        {error, Reason} ->
            Parent ! {?MODULE, resource,
                {endpoint_error, Label, Reason}}
    end.

discover_tools(Parent, Label, Filter, Pid) ->
    case wait_until_ready(Pid, ?MCP_TIMEOUT_MS) of
        ok ->
            case klotho_mcp:tools_from_client(Pid, ?TOOL_TIMEOUT_MS) of
                {ok, Tools} ->
                    Parent ! {?MODULE, resource,
                        {endpoint, Label, Filter(Tools), Pid}},
                    ok;
                {error, Reason} ->
                    safe_stop_client(Pid),
                    Parent ! {?MODULE, resource,
                        {endpoint_error, Label, Reason}},
                    ok
            end;
        {error, Reason} ->
            safe_stop_client(Pid),
            Parent ! {?MODULE, resource,
                {endpoint_error, Label, Reason}},
            ok
    end.

state_for_chat() ->
    State = refresh_state(),
    case {maps:get(agent, State), maps:get(discovery_pending, State)} of
        {undefined, Pending} when Pending > 0 ->
            io:format("Waiting for ~B background resources...~n", [Pending]),
            Deadline = erlang:monotonic_time(millisecond)
                + ?MCP_TIMEOUT_MS + ?TOOL_TIMEOUT_MS + 1000,
            warn_resource_degradation(await_resource_discovery(Deadline));
        {undefined, 0} ->
            warn_resource_degradation(State);
        _ ->
            State
    end.

warn_resource_degradation(State) ->
    case resource_labels(maps:get(discovery_errors, State)) of
        [] ->
            State;
        Labels ->
            io:format(
                standard_error,
                "Resources unavailable: ~ts. Continuing with available tools; "
                "use status for details, then reset and retry.~n",
                [lists:join(", ", Labels)]),
            State
    end.

await_resource_discovery(Deadline) ->
    State = refresh_state(),
    case maps:get(discovery_pending, State) of
        0 ->
            State;
        _Pending ->
            case erlang:monotonic_time(millisecond) >= Deadline of
                true ->
                    State;
                false ->
                    receive
                    after 100 ->
                        await_resource_discovery(Deadline)
                    end
            end
    end.

refresh_state() ->
    case get(?STATE_KEY) of
        undefined ->
            error(shell_not_started);
        State ->
            Refreshed = drain_resources(State),
            put(?STATE_KEY, Refreshed),
            Refreshed
    end.

drain_resources(State) ->
    receive
        {?MODULE, resource, Resource} ->
            drain_resources(apply_resource(Resource, State))
    after 0 ->
        State
    end.

apply_resource({location, Context}, State) ->
    rebuild_prompt(State#{
        location_context => Context,
        discovery_pending => decrement_pending(State)
    });
apply_resource({location_error, Reason}, State) ->
    add_discovery_error(<<"geoip">>, Reason, State);
apply_resource({endpoint, Label, Tools, Pid}, State) ->
    rebuild_prompt(State#{
        tools => dedup_tools(maps:get(tools, State) ++ Tools),
        clients => [Pid | maps:get(clients, State)],
        weather => maps:get(weather, State) orelse Label =:= <<"weather">>,
        discovery_pending => decrement_pending(State)
    });
apply_resource({endpoint_error, Label, Reason}, State) ->
    add_discovery_error(Label, Reason, State).

add_discovery_error(Label, Reason, State) ->
    rebuild_prompt(State#{
        discovery_pending => decrement_pending(State),
        discovery_errors => [{Label, Reason} |
            maps:get(discovery_errors, State)]
    }).

decrement_pending(State) ->
    max(0, maps:get(discovery_pending, State) - 1).

rebuild_prompt(State) ->
    Location = maps:get(location_context, State),
    Base = case maps:get(weather, State) of
        true -> moirai_weather:system_prompt(?BASE_PROMPT, Location);
        false when Location =:= <<>> -> ?BASE_PROMPT;
        false -> <<?BASE_PROMPT/binary, "\n\n", Location/binary>>
    end,
    State#{system_prompt => resource_prompt(
        Base, maps:get(discovery_errors, State))}.

resource_prompt(Base, Errors) ->
    case resource_labels(Errors) of
        [] ->
            Base;
        Labels ->
            LabelText = iolist_to_binary(lists:join(<<", ">>, Labels)),
            <<Base/binary, "\n\nExternal resources unavailable in this ",
              "session: ", LabelText/binary, ". Other tools remain available. ",
              "Shell status has connection details; reset then retry can ",
              "reconnect failed resources.">>
    end.

resource_labels(Errors) ->
    lists:usort([Label || {Label, _Reason} <- Errors]).

teardown_shell() ->
    State = refresh_state(),
    case maps:get(agent, State) of
        undefined -> ok;
        Agent -> safe_stop(Agent)
    end,
    %% The clients outlive discovery under moirai_mcp_sup, so the shell
    %% releases the ones it opened; they are temporary children, and a
    %% normal stop simply drops them from the supervisor.
    lists:foreach(fun safe_stop_client/1, maps:get(clients, State)),
    lists:foreach(fun(Pid) -> exit(Pid, shutdown) end,
        maps:get(workers, State)),
    erase(?STATE_KEY),
    ok.

restore_shell_ansi(undefined) ->
    application:unset_env(magicbeam, shellbeam_ansi);
restore_shell_ansi({ok, Value}) ->
    application:set_env(magicbeam, shellbeam_ansi, Value).

filter_gitmcp_tools(Tools) ->
    [Tool || #klotho_tool{name = Name} = Tool <- Tools,
             Name =/= <<"fetch_generic_url_content">>].

namespace_gitmcp_tools(Repo, Tools) ->
    RepoName = lists:last(binary:split(Repo, <<"/">>, [global])),
    [Tool#klotho_tool{
        name = <<RepoName/binary, "__", Name/binary>>,
        description = <<"GitMCP ", Repo/binary, ": ", Description/binary>>
     } || #klotho_tool{name = Name, description = Description} = Tool <- Tools].

dedup_tools(Tools) ->
    {_Seen, Result} = lists:foldl(
        fun(#klotho_tool{name = Name} = Tool, {Seen, Acc}) ->
            case maps:is_key(Name, Seen) of
                true -> {Seen, Acc};
                false -> {Seen#{Name => true}, [Tool | Acc]}
            end
        end,
        {#{}, []},
        Tools),
    lists:reverse(Result).

wait_until_ready(Pid, Timeout) ->
    Deadline = erlang:monotonic_time(millisecond) + Timeout,
    wait_until_ready_loop(Pid, Deadline).

wait_until_ready_loop(Pid, Deadline) ->
    case erl_mcp_client:status(Pid) of
        #{state := ready} ->
            ok;
        #{state := failed, last_error := Error} ->
            {error, {client_failed, Error}};
        #{state := reconnecting, last_error := Error} ->
            {error, {client_unavailable, Error}};
        #{state := connecting} ->
            wait_until_ready_again(Pid, Deadline);
        #{state := initialising} ->
            wait_until_ready_again(Pid, Deadline)
    end.

wait_until_ready_again(Pid, Deadline) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true ->
            {error, timeout};
        false ->
            timer:sleep(250),
            wait_until_ready_loop(Pid, Deadline)
    end.

preflight(#{name := Name, provider := Provider, options := Options}, Model) ->
    lachesis:profile(#{
        name => Name,
        provider => Provider,
        model => Model,
        options => Options#{max_tokens => ?MAX_TOKENS}
    }).

build_config(Profile, Tools, Telemetry, SystemPrompt, FirstPrompt) ->
    ProviderRoute = lachesis:profile_provider(Profile),
    Model = lachesis:profile_model(Profile),
    Options = lachesis:profile_options(Profile),
    Base = #{
        llm => #{
            orchestrator => lachesis,
            model => Model,
            %% Generation options ride in llm.opts because that is the
            %% map klotho forwards verbatim to lachesis and the
            %% provider adapter reads. Klotho lifts only `temperature'
            %% and `operation' from the top level of llm, so anything
            %% else parked there never reaches the API.
            opts => Options#{
                timeout => ?LLM_TIMEOUT_MS,
                provider => ProviderRoute
            }
        },
        tools => Tools,
        system_messages => [SystemPrompt],
        user_messages => [FirstPrompt],
        max_steps => ?MAX_STEPS,
        max_turns => infinity,
        max_wall_clock_ms => ?MAX_WALL_CLOCK_MS,
        tool_timeout_ms => ?TOOL_TIMEOUT_MS
    },
    case Telemetry of
        true -> Base#{telemetry => fun log_event/1};
        false -> Base;
        Callback when is_function(Callback, 1) ->
            Base#{telemetry => Callback}
    end.

log_event({llm_response, Metadata}) ->
    io:format(
        "  [llm response] request_id=~tp model=~tp tokens=~B/~B~n",
        [maps:get(request_id, Metadata), maps:get(model, Metadata),
         maps:get(input_tokens, Metadata), maps:get(output_tokens, Metadata)]);
log_event({tool_calls, Step, Turn, Calls}) ->
    Names = [erl_llm:tool_call_name(Call) || Call <- Calls],
    io:format("  [turn ~B/step ~B] ~ts~n",
        [Turn, Step, lists:join(", ", Names)]);
log_event({step_complete, #klotho_step{step_number = Step,
                                       duration_ms = Duration}}) ->
    io:format("  [step ~B complete, ~Bms]~n", [Step, Duration]);
log_event({done, _Result}) ->
    ok;
log_event({turn_start, _Turn}) ->
    ok;
log_event({turn_end, _Turn}) ->
    ok;
log_event({finished, _FinishReason, _Result}) ->
    ok;
log_event({turn_limit_hit, _TurnsUsed, _MaxTurns}) ->
    ok;
log_event({tool_timeout, _ToolCallId, _TimeoutMs}) ->
    ok;
log_event({caller_died, _Reason}) ->
    ok;
log_event({circuit_open, _Reason}) ->
    ok;
log_event({error, _Reason}) ->
    ok;
log_event(max_steps_exceeded) ->
    ok.

%% MOIRAI_PRESET names a preset outright. Without it, MOIRAI_PROVIDER
%% selects the first preset carrying that provider, so the older
%% provider-shaped configuration still resolves to a complete route.
default_preset() ->
    case env("MOIRAI_PRESET", undefined) of
        undefined -> default_provider_preset();
        Name -> preset_spec(Name)
    end.

default_provider_preset() ->
    preset_for_provider(env("MOIRAI_PROVIDER", "openrouter")).

%% An empty environment variable means unset. Compose's `${VAR:-}` idiom
%% sets a variable to the empty string rather than omitting it, so
%% treating "" as a value turns an absent override into a hard error.
env(Name, Default) ->
    case os:getenv(Name) of
        false -> Default;
        "" -> Default;
        Value -> Value
    end.

preset_for_provider("openrouter") -> first_preset_for(openrouter);
preset_for_provider("anthropic") -> first_preset_for(anthropic);
preset_for_provider(Value) ->
    {error, {unknown_preset, {provider, to_binary(Value)}}}.

first_preset_for(Provider) ->
    case lists:search(
        fun(#{provider := Candidate}) -> Candidate =:= Provider end,
        presets()) of
        {value, Spec} -> {ok, Spec};
        false -> {error, {unknown_preset, {provider, Provider}}}
    end.

find_preset(Name) ->
    case lists:search(
        fun(#{name := Candidate}) -> Candidate =:= Name end, presets()) of
        {value, Spec} -> {ok, Spec};
        false -> {error, {unknown_preset, Name}}
    end.

preset_names() ->
    lists:join(", ", [Name || #{name := Name} <- presets()]).

resolved_model(#{provider := Provider, model := Model}) ->
    {Resolved, _Source} = resolve_model(Provider, Model),
    Resolved.

%% Model ids rot faster than anything else in the table, so the
%% environment still overrides the preset's choice per provider. The
%% override is reported by status/0 rather than applied silently.
resolve_model(Provider, PresetModel) ->
    Env = provider_model_env(Provider),
    case env(Env, undefined) of
        undefined -> {PresetModel, preset};
        Override -> {to_binary(Override), {environment, to_binary(Env)}}
    end.

provider_model_env(openrouter) -> "MOIRAI_OPENROUTER_MODEL";
provider_model_env(anthropic) -> "MOIRAI_ANTHROPIC_MODEL".

%% Test-only: production resolves a model from the selected preset via
%% resolve_model/2, never from a per-provider default. Defined inside the
%% TEST guard with its export so the default profile does not carry a
%% function nothing calls.
-ifdef(TEST).
default_model(Provider) ->
    {Model, _Source} =
        resolve_model(Provider, provider_default_model(Provider)),
    Model.

provider_default_model(openrouter) -> ?OPENROUTER_MODEL;
provider_default_model(anthropic) -> ?ANTHROPIC_MODEL.
-endif.

safe_stop(Pid) ->
    try klotho_agent:stop(Pid)
    catch
        exit:noproc -> ok;
        exit:{noproc, _} -> ok
    end.

safe_stop_client(Pid) ->
    try erl_mcp_client:stop(Pid)
    catch
        exit:noproc -> ok;
        exit:{noproc, _} -> ok
    end.

to_binary(Value) when is_binary(Value) -> Value;
to_binary(Value) when is_list(Value) -> unicode:characters_to_binary(Value).
