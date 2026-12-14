-module(moirai_mcp_lifetime_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("klotho/include/klotho.hrl").

%% erl_mcp_client is a gen_statem that traps exits, so it terminates
%% when its OTP parent exits for any reason -- `normal' included.
%% Whoever starts a client therefore decides how long it lives, and the
%% shell keeps using the pid long after discovery has finished.

-define(ENDPOINT_URL, <<"http://moirai-test-endpoint.invalid/mcp">>).
-define(ENDPOINT_LABEL, <<"weather">>).

mcp_client_outlives_its_discovery_worker_test() ->
    with_stub_endpoint(fun() ->
        {Tools, Client} = discover_through_a_worker(),
        ?assertEqual(
            [<<"weather_forecast">>],
            [Name || #klotho_tool{name = Name} <- Tools]),
        %% A synchronous round-trip, not is_process_alive/1: the dead
        %% worker's exit signal is already queued ahead of this call,
        %% so a client owned by that worker answers noproc here.
        ?assertMatch(#{state := ready}, erl_mcp_client:status(Client)),
        ?assert(is_process_alive(Client)),
        ok = moirai:safe_stop_client(Client)
    end).

mcp_client_is_supervised_and_released_on_teardown_test() ->
    with_stub_endpoint(fun() ->
        {_Tools, Client} = discover_through_a_worker(),
        ?assert(lists:member(Client, supervised_clients())),
        Monitor = monitor(process, Client),
        ok = moirai:safe_stop_client(Client),
        receive
            {'DOWN', Monitor, process, Client, Reason} ->
                ?assertEqual(normal, Reason)
        after 5000 ->
            error(client_did_not_stop)
        end,
        ?assertNot(lists:member(Client, supervised_clients()))
    end).

failed_endpoint_can_be_rediscovered_test() ->
    with_stub_endpoint(fun() ->
        {[Worker], 1} = moirai:start_failed_resource_discovery(
            self(), [{?ENDPOINT_LABEL, timeout}]),
        Monitor = monitor(process, Worker),
        receive
            {moirai, resource,
                    {endpoint, ?ENDPOINT_LABEL, Tools, Client}} ->
                ?assertEqual(
                    [<<"weather_forecast">>],
                    [Name || #klotho_tool{name = Name} <- Tools]),
                ok = moirai:safe_stop_client(Client)
        after 5000 ->
            error(rediscovery_was_not_reported)
        end,
        receive
            {'DOWN', Monitor, process, Worker, normal} ->
                ok
        after 5000 ->
            error(rediscovery_worker_did_not_exit)
        end
    end).

failed_endpoint_is_named_in_agent_context_test() ->
    with_failed_endpoint(fun() ->
        ok = moirai:discover_endpoint(
            self(), ?ENDPOINT_LABEL, ?ENDPOINT_URL,
            fun moirai_weather:filter_tools/1),
        receive
            {moirai, resource,
                    {endpoint_error, ?ENDPOINT_LABEL, Reason}} ->
                Prompt = moirai:resource_prompt(
                    <<"base">>, [{?ENDPOINT_LABEL, Reason}]),
                ?assertMatch(
                    {_, _}, binary:match(Prompt, <<"weather">>)),
                ?assertMatch(
                    {_, _}, binary:match(Prompt, <<"unavailable">>)),
                ?assertMatch(
                    {_, _}, binary:match(Prompt, <<"status">>))
        after 5000 ->
            error(endpoint_failure_was_not_reported)
        end
    end).

%% The production shape: a throwaway worker discovers an endpoint,
%% hands the client pid to the shell, and exits.
discover_through_a_worker() ->
    Shell = self(),
    {Worker, Monitor} = spawn_monitor(fun() ->
        moirai:discover_endpoint(
            Shell, ?ENDPOINT_LABEL, ?ENDPOINT_URL,
            fun moirai_weather:filter_tools/1)
    end),
    receive
        {'DOWN', Monitor, process, Worker, Reason} ->
            ?assertEqual(normal, Reason)
    after 5000 ->
        error(discovery_worker_did_not_exit)
    end,
    %% The worker sent its result before exiting, so signal ordering
    %% puts that message ahead of the DOWN already consumed above.
    receive
        {moirai, resource, {endpoint, ?ENDPOINT_LABEL, Tools, Client}} ->
            {Tools, Client};
        {moirai, resource, {endpoint_error, ?ENDPOINT_LABEL, Error}} ->
            error({endpoint_discovery_failed, Error})
    after 0 ->
        error(endpoint_was_not_reported)
    end.

supervised_clients() ->
    [Pid || {_Id, Pid, worker, _Modules}
                <- supervisor:which_children(moirai_mcp_sup),
            is_pid(Pid)].

%% Mocks the remote MCP server and nothing else: the client, the
%% supervision tree and the discovery worker are all the real ones.
with_stub_endpoint(Test) ->
    {ok, StartedApps} = application:ensure_all_started(moirai),
    ok = meck:new(erl_mcp_transport_http_streamable),
    ok = meck:expect(
        erl_mcp_transport_http_streamable, connect,
        fun(Config) -> {ok, maps:get(server_url, Config)} end),
    ok = meck:expect(
        erl_mcp_transport_http_streamable, request,
        fun(Handle, Message, _Timeout) ->
            {ok, stub_response(Message), Handle}
        end),
    ok = meck:expect(
        erl_mcp_transport_http_streamable, notify,
        fun(Handle, _Message) -> {ok, Handle} end),
    ok = meck:expect(
        erl_mcp_transport_http_streamable, close,
        fun(_Handle) -> ok end),
    try
        Test()
    after
        ok = meck:unload(erl_mcp_transport_http_streamable),
        stop_started_apps(StartedApps)
    end.

with_failed_endpoint(Test) ->
    {ok, StartedApps} = application:ensure_all_started(moirai),
    ok = meck:new(erl_mcp_transport_http_streamable),
    ok = meck:expect(
        erl_mcp_transport_http_streamable, connect,
        fun(_Config) -> {error, unavailable} end),
    try
        Test()
    after
        ok = meck:unload(erl_mcp_transport_http_streamable),
        stop_started_apps(StartedApps)
    end.

stop_started_apps(Apps) ->
    lists:foreach(
        fun(App) -> ok = application:stop(App) end,
        lists:reverse(Apps)).

stub_response(Message) ->
    Request = json:decode(iolist_to_binary(Message)),
    #{<<"id">> := Id, <<"method">> := Method} = Request,
    Params = maps:get(<<"params">>, Request, #{}),
    iolist_to_binary(json:encode(#{
        <<"jsonrpc">> => <<"2.0">>,
        <<"id">> => Id,
        <<"result">> => stub_result(Method, Params)
    })).

%% Only the two requests discovery makes are answered; a third would
%% be a protocol change and should fail here rather than pass quietly.
stub_result(<<"initialize">>, Params) ->
    #{
        <<"protocolVersion">> => maps:get(<<"protocolVersion">>, Params),
        <<"capabilities">> => #{<<"tools">> => #{}},
        <<"serverInfo">> => #{
            <<"name">> => <<"moirai-test-endpoint">>,
            <<"version">> => <<"0">>
        }
    };
stub_result(<<"tools/list">>, _Params) ->
    #{<<"tools">> => [
        stub_tool(<<"weather_forecast">>, <<"Forecast for a location.">>),
        stub_tool(<<"weather_archive">>, <<"Historical observations.">>)
    ]}.

stub_tool(Name, Description) ->
    #{
        <<"name">> => Name,
        <<"description">> => Description,
        <<"inputSchema">> => #{
            <<"type">> => <<"object">>,
            <<"properties">> => #{},
            <<"required">> => []
        }
    }.
