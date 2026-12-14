-module(moirai_demo_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("klotho/include/klotho.hrl").

version_matches_application_metadata_test() ->
    Version = moirai:version(),
    {ok, Vsn} = application:get_key(moirai, vsn),
    ?assertEqual(unicode:characters_to_binary(Vsn), Version).

safe_stop_dead_process_test() ->
    {Pid, Ref} = spawn_monitor(fun() -> ok end),
    receive
        {'DOWN', Ref, process, Pid, normal} -> ok
    after 1000 ->
        error(process_did_not_stop)
    end,
    ?assertEqual(ok, moirai:safe_stop(Pid)).

llm_request_timeout_stays_below_client_deadline_test() ->
    LlmOpts = preset_opts(<<"anthropic-default">>),
    ?assertEqual(60000, maps:get(timeout, LlmOpts)),
    ?assertEqual(anthropic, maps:get(provider, LlmOpts)),
    ?assertEqual(4096, maps:get(max_tokens, LlmOpts)).

%% The divergence is the demo's whole point, so pin both directions:
%% a silent regression either way would make the harness lie about
%% what each provider accepts. Asserted on llm.opts because that is
%% the map klotho forwards to lachesis -- an option parked at the top
%% level of llm is dropped before any provider sees it.
sampling_params_are_per_provider_test() ->
    Anthropic = preset_opts(<<"anthropic-default">>),
    OpenRouter = preset_opts(<<"openrouter-deterministic">>),
    Effort = preset_opts(<<"anthropic-effort-high">>),
    ?assertNot(maps:is_key(temperature, Anthropic)),
    ?assertEqual(0.0, maps:get(temperature, OpenRouter)),
    ?assertNot(maps:is_key(temperature, Effort)),
    ?assertEqual(
        #{<<"effort">> => <<"high">>},
        maps:get(output_config, Effort)).

%% Derived from the shipped table rather than a second copy of it, so a
%% preset nobody remembered to check is still covered.
preset_table_is_internally_consistent_test() ->
    Presets = moirai:presets(),
    ?assertNotEqual([], Presets),
    lists:foreach(fun assert_preset_consistent/1, Presets),
    Names = [Name || #{name := Name} <- Presets],
    ?assertEqual(lists:usort(Names), lists:sort(Names)).

assert_preset_consistent(#{
    name := Name,
    provider := Provider,
    model := Model,
    options := Options,
    note := Note
}) ->
    ?assert(is_binary(Name)),
    ?assertNotEqual(<<>>, Name),
    ?assert(is_binary(Model)),
    ?assertNotEqual(<<>>, Model),
    ?assert(is_binary(Note)),
    ?assertNotEqual(<<>>, Note),
    %% default_model/1 has one clause per provider moirai supports, so
    %% a preset naming an unsupported provider fails here.
    ?assert(is_binary(moirai:default_model(Provider))),
    assert_sampling_is_legal(Provider, Options).

%% A new provider must state its own sampling contract here rather than
%% inherit someone else's by default.
assert_sampling_is_legal(anthropic, Options) ->
    ?assertNot(maps:is_key(temperature, Options)),
    ?assertNot(maps:is_key(top_p, Options)),
    ?assertNot(maps:is_key(top_k, Options));
assert_sampling_is_legal(openrouter, Options) ->
    case maps:find(temperature, Options) of
        error ->
            ok;
        {ok, Temperature} ->
            ?assert(is_float(Temperature)),
            ?assert(Temperature >= 0.0 andalso Temperature =< 2.0)
    end.

preset_opts(Name) ->
    PreviousOpenRouter = application:get_env(erl_openrouter, api_key),
    PreviousAnthropic = application:get_env(erl_anthropic, api_key),
    ok = application:set_env(
        erl_openrouter, api_key, <<"sk-or-test">>),
    ok = application:set_env(
        erl_anthropic, api_key, <<"sk-ant-test">>),
    {ok, StartedApps} = application:ensure_all_started(moirai),
    try
        {ok, Spec} = moirai:preset_spec(Name),
        {ok, Profile} = moirai:preflight(Spec, <<"test/model">>),
        Config = moirai:build_config(
            Profile, [], false, <<"system">>, <<"user">>),
        maps:get(opts, maps:get(llm, Config))
    after
        lists:foreach(
            fun(App) -> ok = application:stop(App) end,
            lists:reverse(StartedApps)),
        restore_env(erl_openrouter, api_key, PreviousOpenRouter),
        restore_env(erl_anthropic, api_key, PreviousAnthropic)
    end.

custom_telemetry_callback_is_preserved_test() ->
    Previous = application:get_env(erl_openrouter, api_key),
    ok = application:set_env(erl_openrouter, api_key, <<"sk-or-test">>),
    {ok, StartedApps} = application:ensure_all_started(moirai),
    try
        Callback = fun(_Event) -> ok end,
        {ok, Spec} = moirai:preset_spec(<<"openrouter-deterministic">>),
        {ok, Profile} = moirai:preflight(Spec, <<"test/model">>),
        Config = moirai:build_config(
            Profile, [], Callback, <<"system">>, <<"user">>),
        ?assertEqual(Callback, maps:get(telemetry, Config))
    after
        lists:foreach(
            fun(App) -> ok = application:stop(App) end,
            lists:reverse(StartedApps)),
        restore_env(erl_openrouter, api_key, Previous)
    end.

banner_names_the_assembled_stack_test() ->
    Banner = moirai:banner(),
    ?assertMatch({_, _}, binary:match(Banner, <<"erl_llm">>)),
    ?assertMatch({_, _}, binary:match(Banner, <<"lachesis">>)),
    ?assertMatch({_, _}, binary:match(Banner, <<"providers">>)),
    ?assertMatch({_, _}, binary:match(Banner, <<"erl_mcp">>)),
    ?assertMatch({_, _}, binary:match(Banner, <<"klotho">>)),
    ?assertMatch({_, _}, binary:match(Banner, <<"magicbeam">>)).

shellbeam_supports_custom_banner_test() ->
    {module, shellbeam} = code:ensure_loaded(shellbeam),
    ?assert(erlang:function_exported(shellbeam, start_shell, 3)).

quit_is_a_shell_command_test() ->
    Commands = moirai_shell:commands(),
    ?assertMatch({["quit"], _, _}, lists:keyfind(["quit"], 1, Commands)),
    ?assertMatch({["retry"], _, _}, lists:keyfind(["retry"], 1, Commands)),
    %% The bare form lists the presets, so it has to be matched before
    %% the form that takes a name.
    ?assertMatch({["preset"], _, _}, lists:keyfind(["preset"], 1, Commands)),
    ?assertMatch(
        {["preset", {"name", string}], _, _},
        lists:keyfind(["preset", {"name", string}], 1, Commands)),
    ?assert(
        command_position(["preset"], Commands) <
            command_position(["preset", {"name", string}], Commands)).

command_position(Tokens, Commands) ->
    [Position | _] = [
        Index || {Index, {Match, _, _}} <- lists:enumerate(Commands),
                 Match =:= Tokens
    ],
    Position.

request_telemetry_is_bounded_and_excludes_payloads_test() ->
    {ok, StartedApps} = application:ensure_all_started(moirai),
    try
        Event = #{
            provider => openrouter, route => openrouter, operation => chat,
            status => ok, attempts => 1, output_tokens => 3,
            prompt => <<"private prompt">>, response => <<"private response">>
        },
        lists:foreach(fun(In) ->
            ok = telemetry:execute([lachesis, request, stop], #{duration => 0},
                Event#{input_tokens => In})
        end, lists:seq(1, 22)),
        {ok, "~ts", [History]} = moirai_shell:telemetry(),
        Lines = binary:split(History, <<"\n">>, [global]),
        ?assertEqual(20, length(Lines)),
        ?assertMatch({_, _}, binary:match(hd(Lines), <<"22 in / 3 out">>)),
        ?assertMatch({_, _}, binary:match(lists:last(Lines), <<"3 in / 3 out">>)),
        ?assertEqual(nomatch, binary:match(History, <<"private">>)),
        ok = telemetry:execute([lachesis, request, stop], #{duration => 0},
            Event#{status => error, attempts => 0,
                   error_type => circuit_open, status_code => undefined}),
        {ok, "~ts", [Errors]} = moirai_shell:telemetry(),
        ?assertMatch({_, _}, binary:match(Errors, <<"attempts 0 | error circuit_open">>))
    after
        lists:foreach(
            fun(App) -> ok = application:stop(App) end,
            lists:reverse(StartedApps))
    end.

shell_status_is_human_readable_test() ->
    {ok, Spec} = moirai:preset_spec(<<"anthropic-effort-high">>),
    Text = iolist_to_binary(moirai_shell:format_status(#{
        preset => maps:get(name, Spec),
        provider => anthropic,
        provider_route => anthropic,
        model => <<"test/model">>,
        model_source => {environment, <<"MOIRAI_ANTHROPIC_MODEL">>},
        options => maps:get(options, Spec),
        tools => [<<"one">>, <<"two">>],
        discovery_pending => 2,
        discovery_errors => [
            {<<"geoip">>, timeout},
            {<<"weather">>, unavailable}
        ],
        agent_started => true
    })),
    ?assertMatch(
        {_, _}, binary:match(Text, <<"Preset: anthropic-effort-high">>)),
    ?assertMatch({_, _}, binary:match(Text, <<"Provider: anthropic">>)),
    ?assertMatch({_, _}, binary:match(Text, <<"Route: anthropic">>)),
    ?assertMatch({_, _}, binary:match(Text, <<"Model: test/model">>)),
    ?assertMatch(
        {_, _},
        binary:match(Text, <<"(overridden by MOIRAI_ANTHROPIC_MODEL)">>)),
    ?assertMatch(
        {_, _}, binary:match(Text, <<"Sends: output_config.effort=high">>)),
    ?assertMatch({_, _}, binary:match(Text, <<"Conversation: active">>)),
    ?assertMatch({_, _}, binary:match(Text, <<"Resources: connecting (2 pending)">>)),
    ?assertMatch({_, _}, binary:match(Text, <<"Tools: 2 available">>)),
    ?assertMatch(
        {_, _},
        binary:match(
            Text,
            <<"Warnings: geoip (timeout), weather (unavailable)">>)),
    ?assertEqual(nomatch, binary:match(Text, <<"#{">>)).

shell_status_names_the_preset_model_source_test() ->
    {ok, Spec} = moirai:preset_spec(<<"openrouter-deterministic">>),
    Text = iolist_to_binary(moirai_shell:format_status(#{
        preset => maps:get(name, Spec),
        provider => openrouter,
        provider_route => openrouter,
        model => maps:get(model, Spec),
        model_source => preset,
        options => maps:get(options, Spec),
        tools => [],
        discovery_pending => 0,
        discovery_errors => [],
        agent_started => false
    })),
    ?assertMatch({_, _}, binary:match(Text, <<"(from preset)">>)),
    ?assertMatch({_, _}, binary:match(Text, <<"Sends: temperature=0.0">>)).

%% The listing is the pedagogy: every preset has to appear, with the
%% options it actually sends, in Erlang-free text.
preset_listing_shows_every_preset_test() ->
    Presets = moirai:presets(),
    Text = iolist_to_binary(
        moirai_shell:format_presets(Presets, <<"anthropic-default">>)),
    lists:foreach(
        fun(#{name := Name, model := Model, note := Note}) ->
            ?assertMatch({_, _}, binary:match(Text, Name)),
            ?assertMatch({_, _}, binary:match(Text, Model)),
            ?assertMatch({_, _}, binary:match(Text, Note))
        end,
        Presets),
    ?assertMatch({_, _}, binary:match(Text, <<"temperature=0.0">>)),
    ?assertMatch(
        {_, _}, binary:match(Text, <<"output_config.effort=high">>)),
    ?assertMatch(
        {_, _}, binary:match(Text, <<"* anthropic-default">>)),
    ?assertMatch(
        {_, _}, binary:match(Text, <<"no generation options">>)),
    ?assertEqual(nomatch, binary:match(Text, <<"#{">>)).

assistant_reply_has_conversation_boundaries_test() ->
    {ok, _} = application:ensure_all_started(magicbeam),
    {Format, Args} = moirai_shell:format_success(<<"hello">>, 2, 31),
    Text = iolist_to_binary(io_lib:format(Format, Args)),
    ?assertEqual(<<"\n">>, binary:part(Text, 0, 1)),
    ?assertMatch({_, _}, binary:match(Text, <<"moirai">>)),
    ?assertMatch({_, _}, binary:match(Text, <<"\nhello\n">>)),
    ?assertMatch({_, _}, binary:match(Text, <<"[2 steps, 31ms]">>)).

ignored_paths_are_hidden_without_git_metadata_test() ->
    with_filesystem_tool_tree(fun(Root) ->
        ?assertNot(filelib:is_dir(filename:join(Root, ".git"))),
        #klotho_tool{handler = ListDirectory} =
            moirai_tools:list_directory_tool(Root),
        {ok, Entries} = ListDirectory(#{<<"path">> => <<".">>}),
        ?assertEqual(nomatch, binary:match(Entries, <<"_build/">>)),
        ?assertMatch({_, _}, binary:match(Entries, <<"visible.txt">>)),
        #klotho_tool{handler = ReadFile} =
            moirai_tools:read_file_tool(Root),
        {error, Error} =
            ReadFile(#{<<"path">> => <<"_build/hidden.txt">>}),
        ?assertMatch(
            {_, _},
            binary:match(Error, <<"excluded by .gitignore">>)),
        {ok, <<"visible">>} =
            ReadFile(#{<<"path">> => <<"visible.txt">>}),
        {error, TraversalError} =
            ReadFile(#{<<"path">> => <<"../etc/passwd">>}),
        ?assertMatch(
            {_, _},
            binary:match(TraversalError, <<"traversal blocked">>))
    end).

with_filesystem_tool_tree(Fun) ->
    Root = filename:join(
        "/tmp",
        "moirai_tools_" ++
            integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Root, "_build/placeholder")),
    ok = file:write_file(
        filename:join(Root, ".gitignore"),
        <<"_build/\n">>),
    ok = file:write_file(
        filename:join(Root, "_build/hidden.txt"),
        <<"hidden">>),
    ok = file:write_file(
        filename:join(Root, "visible.txt"),
        <<"visible">>),
    try
        Fun(Root)
    after
        ok = file:del_dir_r(Root)
    end.

gitmcp_tools_are_repo_namespaced_test() ->
    Tool = moirai_tools:read_file_tool("."),
    [Namespaced] = moirai:namespace_gitmcp_tools(
        <<"otakup0pe/erl_mcp">>, [Tool]),
    ?assertEqual(<<"erl_mcp__read_file">>, Namespaced#klotho_tool.name),
    ?assertMatch(
        {_, _},
        binary:match(
            Namespaced#klotho_tool.description,
            <<"GitMCP otakup0pe/erl_mcp">>)).

weather_tool_filter_test() ->
    Tools = [
        #klotho_tool{name = <<"weather_forecast">>},
        #klotho_tool{name = <<"air_quality">>},
        #klotho_tool{name = <<"weather_archive">>}
    ],
    Filtered = moirai_weather:filter_tools(Tools),
    ?assertEqual(
        [<<"weather_forecast">>, <<"air_quality">>],
        [Tool#klotho_tool.name || Tool <- Filtered]).

weather_system_prompt_includes_location_test() ->
    Prompt = moirai_weather:system_prompt(
        <<"Base prompt.">>, <<"Approximate location: Oakland.">>),
    ?assertMatch({_, _}, binary:match(Prompt, <<"weather_forecast">>)),
    ?assertMatch({_, _}, binary:match(Prompt, <<"Approximate location: Oakland.">>)).


anthropic_preflight_validates_the_shipped_preset_test() ->
    Previous = application:get_env(erl_anthropic, api_key),
    ok = application:set_env(
        erl_anthropic, api_key, <<"sk-ant-test">>),
    {ok, StartedApps} = application:ensure_all_started(moirai),
    {ok, Spec} = moirai:preset_spec(<<"anthropic-effort-high">>),
    try
        {ok, Profile} = moirai:preflight(Spec, maps:get(model, Spec)),
        ?assertEqual(
            maps:get(options, Spec),
            maps:without(
                [max_tokens],
                lachesis:profile_options(Profile)))
    after
        lists:foreach(
            fun(App) -> ok = application:stop(App) end,
            lists:reverse(StartedApps)),
        restore_env(erl_anthropic, api_key, Previous)
    end.

unknown_preset_fails_before_run_configuration_test() ->
    ?assertEqual(
        {error, {unknown_preset, <<"local">>}},
        moirai:run(#{preset => <<"local">>})).

preset_selection_rejects_unknown_preset_without_changing_state_test() ->
    Key = {moirai, shell_state},
    State = idle_state(<<"openrouter-deterministic">>),
    put(Key, State),
    try
        ?assertEqual(
            {error, {unknown_preset, <<"local">>}},
            moirai:preset(<<"local">>)),
        ?assertEqual(State, get(Key))
    after
        erase(Key)
    end.

preset_switch_requires_an_idle_conversation_test() ->
    Key = {moirai, shell_state},
    {ok, Fast} = moirai:preset_spec(<<"anthropic-fast">>),
    with_env([{"MOIRAI_ANTHROPIC_MODEL", false}], fun() ->
        put(Key, idle_state(<<"openrouter-deterministic">>)),
        try
            ?assertEqual(ok, moirai:preset(<<"anthropic-fast">>)),
            State = get(Key),
            ?assertEqual(Fast, maps:get(preset, State)),
            ?assertEqual(anthropic, maps:get(provider_route, State)),
            ?assertEqual(maps:get(model, Fast), maps:get(model, State)),
            ?assertEqual(preset, maps:get(model_source, State)),
            put(Key, State#{agent => self()}),
            ?assertEqual(
                {error, conversation_active},
                moirai:preset(<<"openrouter-deterministic">>))
        after
            erase(Key)
        end
    end).

%% Model ids rot, so the environment still wins over the preset -- but
%% only where status/0 can say so.
environment_model_override_is_recorded_as_such_test() ->
    Key = {moirai, shell_state},
    Override = "claude-from-the-environment",
    with_env([{"MOIRAI_ANTHROPIC_MODEL", Override}], fun() ->
        put(Key, idle_state(<<"openrouter-deterministic">>)),
        try
            ?assertEqual(ok, moirai:preset(<<"anthropic-default">>)),
            State = get(Key),
            ?assertEqual(
                unicode:characters_to_binary(Override),
                maps:get(model, State)),
            ?assertEqual(
                {environment, <<"MOIRAI_ANTHROPIC_MODEL">>},
                maps:get(model_source, State))
        after
            erase(Key)
        end
    end).

idle_state(PresetName) ->
    {ok, Spec} = moirai:preset_spec(PresetName),
    #{
        preset => Spec,
        provider_route => maps:get(provider, Spec),
        model => maps:get(model, Spec),
        model_source => preset,
        agent => undefined
    }.

with_env(Settings, Fun) ->
    Previous = [{Variable, os:getenv(Variable)}
                || {Variable, _Value} <- Settings],
    apply_env(Settings),
    try
        Fun()
    after
        apply_env(Previous)
    end.

apply_env([]) ->
    ok;
apply_env([{Variable, false} | Rest]) ->
    os:unsetenv(Variable),
    apply_env(Rest);
apply_env([{Variable, Value} | Rest]) when is_list(Value) ->
    os:putenv(Variable, Value),
    apply_env(Rest).

restore_env(App, Key, undefined) ->
    application:unset_env(App, Key);
restore_env(App, Key, {ok, Value}) ->
    application:set_env(App, Key, Value).
