-module(moirai_provider_contract_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("klotho/include/klotho.hrl").

structured_output_passes_through_provider_blind_agent_test() ->
    Responder = fun() ->
        anthropic_response(<<"msg_structured">>, [
            #{<<"type">> => <<"text">>,
              <<"text">> => <<"{\"ok\":true}">>}
        ], <<"end_turn">>)
    end,
    with_provider_mock(Responder, fun() ->
        ResponseFormat = #{
            <<"type">> => <<"json_schema">>,
            <<"json_schema">> => #{
                <<"schema">> => #{
                    <<"type">> => <<"object">>,
                    <<"properties">> => #{
                        <<"ok">> => #{<<"type">> => <<"boolean">>}
                    },
                    <<"required">> => [<<"ok">>]
                }
            }
        },
        Config = agent_config(
            #{response_format => ResponseFormat}, [], [<<"Return JSON.">>]),
        {ok, Pid} = klotho_agent:start_link(Config),
        try
            {ok, Result} = klotho_agent:run(Pid, 5000),
            ?assertEqual(ok, Result#klotho_result.status),
            ?assertEqual(<<"{\"ok\":true}">>, Result#klotho_result.message),
            Request = receive_request(),
            ?assertEqual("https://anthropic.invalid/v1/messages",
                maps:get(url, Request)),
            ?assert(lists:keymember("x-api-key", 1,
                maps:get(headers, Request))),
            Body = decode(maps:get(body, Request)),
            Output = maps:get(<<"output_config">>, Body),
            ?assertEqual(
                <<"json_schema">>,
                maps:get(<<"type">>, maps:get(<<"format">>, Output)))
        after
            stop_if_alive(Pid)
        end
    end).

degraded_mcp_chat_keeps_local_tools_and_completes_test() ->
    Responder = fun() ->
        anthropic_text_response(<<"msg_degraded">>, <<"Local tools remain.">>)
    end,
    with_provider_mock(Responder, fun() ->
        ok = moirai:install_test_state(<<"anthropic-fast">>),
        self() ! {moirai, resource,
            {endpoint_error, <<"weather">>, unavailable}},
        try
            {ok, Result} = moirai:chat(<<"Inspect the local project.">>),
            ?assertEqual(ok, Result#klotho_result.status),
            ?assertEqual(<<"Local tools remain.">>, Result#klotho_result.message),
            Request = receive_request(),
            Body = decode(maps:get(body, Request)),
            System = maps:get(<<"system">>, Body),
            ?assertMatch({_, _}, binary:match(System, <<"weather">>)),
            ?assertMatch({_, _}, binary:match(System, <<"unavailable">>)),
            ToolNames = [
                maps:get(<<"name">>, Tool)
                || Tool <- maps:get(<<"tools">>, Body)
            ],
            ?assertEqual(
                [<<"list_directory">>, <<"llm_telemetry">>, <<"read_file">>],
                lists:sort(ToolNames))
        after
            ok = moirai:reset(),
            ok = moirai:clear_test_state()
        end
    end).

agent_can_request_llm_telemetry_test() ->
    Counter = counters:new(1, []),
    Responder = fun() ->
        ok = counters:add(Counter, 1, 1),
        case counters:get(Counter, 1) of
            1 -> anthropic_response(<<"msg_observe">>, [
                #{<<"type">> => <<"tool_use">>,
                  <<"id">> => <<"toolu_telemetry">>,
                  <<"name">> => <<"llm_telemetry">>,
                  <<"input">> => #{}}
            ], <<"tool_use">>);
            2 -> anthropic_text_response(<<"msg_observed">>, <<"Observed.">>)
        end
    end,
    with_provider_mock(Responder, fun() ->
        {ok, Result} = moirai:run(#{
            preset => <<"anthropic-fast">>,
            prompt => <<"Show recent LLM telemetry.">>
        }),
        ?assertMatch(#klotho_result{
            status = ok, total_steps = 1, message = <<"Observed.">>
        }, Result),
        First = decode(maps:get(body, receive_request())),
        ?assert(lists:any(fun(#{<<"name">> := Name}) ->
            Name =:= <<"llm_telemetry">>
        end, maps:get(<<"tools">>, First))),
        Second = decode(maps:get(body, receive_request())),
        #{<<"content">> := [ToolResult]} =
            lists:last(maps:get(<<"messages">>, Second)),
        ?assertMatch(#{
            <<"type">> := <<"tool_result">>,
            <<"tool_use_id">> := <<"toolu_telemetry">>
        }, ToolResult),
        History = maps:get(<<"content">>, ToolResult),
        ?assertMatch({_, _}, binary:match(History, <<"anthropic/anthropic chat">>)),
        ?assertMatch({_, _}, binary:match(History, <<"tokens 5 in / 3 out">>)),
        {ok, "~ts", [ShellHistory]} = moirai_shell:telemetry(),
        ?assertMatch({_, _}, binary:match(ShellHistory, History))
    end).

multi_turn_history_uses_the_same_klotho_api_test() ->
    Counter = counters:new(1, []),
    Responder = fun() ->
        ok = counters:add(Counter, 1, 1),
        N = counters:get(Counter, 1),
        case N of
            1 -> anthropic_text_response(<<"msg_turn_1">>, <<"First.">>);
            2 -> anthropic_text_response(<<"msg_turn_2">>, <<"Second.">>)
        end
    end,
    with_provider_mock(Responder, fun() ->
        Config = (agent_config(#{}, [], [<<"First prompt.">>]))#{
            max_turns => 2
        },
        {ok, Pid} = klotho_agent:start_link(Config),
        try
            {ok, First} = klotho_agent:run(Pid, 5000),
            ?assertMatch(#klotho_result{status = ok}, First),
            ?assertEqual(<<"First.">>, First#klotho_result.message),
            {ok, Second} = klotho_agent:resume(Pid, <<"Second prompt.">>),
            ?assertEqual(<<"Second.">>, Second#klotho_result.message),
            _FirstRequest = receive_request(),
            SecondRequest = receive_request(),
            Body = decode(maps:get(body, SecondRequest)),
            Messages = maps:get(<<"messages">>, Body),
            Last = lists:last(Messages),
            ?assertEqual(<<"user">>, maps:get(<<"role">>, Last)),
            ?assertEqual(<<"Second prompt.">>, maps:get(<<"content">>, Last))
        after
            stop_if_alive(Pid)
        end
    end).

tool_result_round_trip_through_moirai_test_() ->
    [{"Anthropic tool round trip", fun() -> tool_round_trip(
        anthropic, <<"anthropic-fast">>) end},
     {"OpenRouter tool round trip", fun() -> tool_round_trip(
        openrouter, <<"openrouter-deterministic">>) end}].

tool_round_trip(Provider, Preset) ->
    Counter = counters:new(1, []),
    Responder = fun() ->
        ok = counters:add(Counter, 1, 1),
        tool_response(Provider, counters:get(Counter, 1))
    end,
    Echo = #klotho_tool{
        name = <<"echo">>,
        description = <<"Echo text">>,
        input_schema = #{
            <<"type">> => <<"object">>,
            <<"properties">> => #{
                <<"text">> => #{<<"type">> => <<"string">>}
            },
            <<"required">> => [<<"text">>]
        },
        handler = fun(Args) ->
            {ok, maps:get(<<"text">>, Args)}
        end
    },
    with_provider_mocks([{Provider, Responder}], fun() ->
        with_request_events(fun() ->
            {ok, Result} = moirai:run(#{
                preset => Preset,
                prompt => <<"Use echo with world.">>,
                tools => [Echo]
            }),
            ?assertMatch(#klotho_result{
                status = ok, message = <<"Done: world">>, total_steps = 1
            }, Result),
            _ = receive_request(),
            Body = decode(maps:get(body, receive_request())),
            [ToolResult, ToolCall | _] =
                lists:reverse(maps:get(<<"messages">>, Body)),
            assert_tool_result(Provider, ToolCall, ToolResult),
            lists:foreach(fun(_) ->
                ?assertMatch(#{
                    status := ok, route := Provider, provider := Provider,
                    operation := chat, attempts := 1,
                    input_tokens := 5, output_tokens := 3, total_tokens := 8
                }, receive_request_stop())
            end, [first, second]),
            ?assertEqual(2, counters:get(Counter, 1))
        end)
    end).

route_policy_is_shared_and_provider_scoped_test() ->
    Fail = fun() -> {ok, 503, [{"retry-after", "0"}], <<"unavailable">>} end,
    Succeed = fun() ->
        anthropic_text_response(<<"msg_ready">>, <<"Available">>)
    end,
    Env = [
        {lachesis, max_retries, 1},
        {lachesis, circuit_breaker_opts, #{
            per_route => #{openrouter => #{
                failure_threshold => 1, reset_timeout => 60000
            }}
        }},
        {lachesis, rate_limiter_opts, #{
            per_route => #{anthropic => #{
                max_tokens => 1, refill_interval => 60000
            }}
        }}
    ],
    with_env(Env, fun() ->
        with_provider_mocks([{openrouter, Fail}, {anthropic, Succeed}], fun() ->
            with_request_events(fun() ->
                Route = <<"openrouter-deterministic">>,
                Other = <<"anthropic-fast">>,
                ?assertMatch({ok, #klotho_result{status = error}}, run_preset(Route)),
                ?assertMatch(#{route := openrouter, error_type := server_error,
                    attempts := 2}, receive_request_stop()),
                await_open_breaker(erlang:monotonic_time(millisecond) + 1000),
                ?assertMatch({ok, #klotho_result{status = ok}}, run_preset(Other)),
                ?assertMatch(#{route := anthropic, status := ok, attempts := 1},
                    receive_request_stop()),
                ?assertMatch({ok, #klotho_result{status = error}}, run_preset(Route)),
                ?assertMatch(#{route := openrouter, error_type := circuit_open,
                    attempts := 0}, receive_request_stop()),
                ?assertMatch({ok, #klotho_result{status = error}}, run_preset(Other)),
                ?assertMatch(#{route := anthropic, error_type := rate_limited,
                    attempts := 0}, receive_request_stop()),
                ?assertEqual(2, meck:num_calls(openrouter_http, post_headers, 4)),
                ?assertEqual(1, meck:num_calls(anthropic_http, post, 4))
            end)
        end)
    end).

run_preset(Preset) ->
    moirai:run(#{preset => Preset, prompt => <<"Are you ready?">>, tools => []}).

await_open_breaker(Deadline) ->
    case lachesis:route_state(openrouter) of
        #{model_breakers := [#{state := open}]} ->
            ok;
        State ->
            ?assert(erlang:monotonic_time(millisecond) < Deadline, State),
            timer:sleep(5),
            await_open_breaker(Deadline)
    end.

assert_tool_result(anthropic, Call, Result) ->
    ?assertMatch(#{<<"content">> := [
        #{<<"type">> := <<"tool_use">>, <<"id">> := <<"toolu_01">>}
    ]}, Call),
    ?assertMatch(#{<<"content">> := [
        #{<<"type">> := <<"tool_result">>, <<"tool_use_id">> := <<"toolu_01">>,
          <<"content">> := <<"world">>}
    ]}, Result);
assert_tool_result(openrouter, Call, Result) ->
    ?assertMatch(#{<<"role">> := <<"assistant">>, <<"tool_calls">> := [
        #{<<"id">> := <<"call_01">>, <<"type">> := <<"function">>}
    ]}, Call),
    ?assertMatch(#{<<"role">> := <<"tool">>, <<"tool_call_id">> := <<"call_01">>,
        <<"content">> := <<"world">>}, Result).

tool_response(anthropic, 1) ->
    anthropic_response(<<"msg_tool">>, [
        #{<<"type">> => <<"tool_use">>,
          <<"id">> => <<"toolu_01">>,
          <<"name">> => <<"echo">>,
          <<"input">> => #{<<"text">> => <<"world">>}}
    ], <<"tool_use">>);
tool_response(anthropic, 2) ->
    anthropic_text_response(<<"msg_done">>, <<"Done: world">>);
tool_response(openrouter, 1) ->
    openrouter_response(<<"chat_tool">>, #{
        <<"content">> => null,
        <<"tool_calls">> => [
            #{<<"id">> => <<"call_01">>,
              <<"type">> => <<"function">>,
              <<"function">> => #{
                  <<"name">> => <<"echo">>,
                  <<"arguments">> => <<"{\"text\":\"world\"}">>
              }}
        ]
    }, <<"tool_calls">>);
tool_response(openrouter, 2) ->
    openrouter_response(<<"chat_done">>,
        #{<<"content">> => <<"Done: world">>}, <<"stop">>).

openrouter_response(Id, Message, FinishReason) ->
    Body = iolist_to_binary(json:encode(#{
        <<"id">> => Id,
        <<"model">> => <<"fixture/model">>,
        <<"choices">> => [
            #{<<"index">> => 0,
              <<"message">> => Message#{<<"role">> => <<"assistant">>},
              <<"finish_reason">> => FinishReason}
        ],
        <<"usage">> => #{
            <<"prompt_tokens">> => 5,
            <<"completion_tokens">> => 3,
            <<"total_tokens">> => 8
        }
    })),
    {ok, 200, [], Body}.

agent_config(ExtraOpts, Tools, UserMessages) ->
    #{
        llm => #{
            orchestrator => lachesis,
            model => <<"claude-haiku-5-5">>,
            %% The endpoint is route-owned: lachesis derives a route from
            %% these opts and re-injects it, so a per-request `base_url'
            %% would be discarded. `base_url' survives only as the
            %% adapter's app-env default.
            opts => maps:merge(#{
                provider => anthropic,
                endpoint => <<"https://anthropic.invalid/v1">>,
                max_tokens => 32,
                max_retries => 0
            }, ExtraOpts)
        },
        tools => Tools,
        user_messages => UserMessages,
        max_steps => 4,
        max_turns => 1,
        max_wall_clock_ms => 5000,
        tool_timeout_ms => 1000
    }.

with_provider_mock(Responder, Test) ->
    with_provider_mocks([{anthropic, Responder}], Test).

with_provider_mocks(Responders, Test) ->
    Env = [
        {erl_anthropic, api_key, <<"sk-ant-contract">>},
        {erl_openrouter, api_key, <<"sk-or-contract">>}
    ],
    with_env(Env, fun() ->
        {ok, StartedApps} = application:ensure_all_started(moirai),
        Routes = [Provider || {Provider, _} <- Responders],
        try
            lists:foreach(fun(Provider) ->
                ok = lachesis:reset_route(Provider)
            end, Routes),
            with_mocked_http(Responders, Test)
        after
            lists:foreach(fun(Provider) ->
                ok = lachesis:reset_route(Provider)
            end, Routes),
            stop_started_apps(StartedApps)
        end
    end).

with_mocked_http([], Test) ->
    Test();
with_mocked_http([{Provider, Respond} | Rest], Test) ->
    TestPid = self(),
    Record = fun(Url, Headers, Body) ->
        TestPid ! {provider_request, #{url => Url, body => Body, headers => Headers}},
        Respond()
    end,
    {Http, Method, Handler} = http_mock(Provider, Record),
    ok = meck:new(Http, [passthrough]),
    try
        ok = meck:expect(Http, Method, Handler),
        with_mocked_http(Rest, Test)
    after
        meck:unload(Http)
    end.

http_mock(anthropic, Respond) ->
    {anthropic_http, post, fun(Url, Headers, Body, _Timeout) ->
        Respond(Url, Headers, Body)
    end};
http_mock(openrouter, Respond) ->
    {openrouter_http, post_headers, fun(Url, Body, Headers, _Timeout) ->
        Respond(Url, Headers, Body)
    end}.

with_request_events(Test) ->
    %% Assert boot loaded telemetry before attaching an event handler.
    ?assertMatch({file, _}, code:is_loaded(telemetry)),
    ?assert(lists:keymember(telemetry, 1, application:which_applications())),
    Id = make_ref(),
    Handler = fun(_Event, _Measurements, Metadata, TestPid) ->
        TestPid ! {lachesis_request_stop, Metadata},
        ok
    end,
    ok = telemetry:attach(Id, [lachesis, request, stop], Handler, self()),
    try
        Test()
    after
        ok = telemetry:detach(Id)
    end.

receive_request_stop() ->
    receive
        {lachesis_request_stop, Metadata} -> Metadata
    after 1000 ->
        error(lachesis_request_stop_not_observed)
    end.

with_env(Env, Test) ->
    Previous = [{App, Key, application:get_env(App, Key)}
        || {App, Key, _} <- Env],
    try
        lists:foreach(fun({App, Key, Value}) ->
            ok = application:set_env(App, Key, Value)
        end, Env),
        Test()
    after
        lists:foreach(fun({App, Key, Value}) ->
            ok = restore_env(App, Key, Value)
        end, Previous)
    end.

stop_started_apps(Apps) ->
    lists:foreach(
        fun(App) -> ok = application:stop(App) end,
        lists:reverse(Apps)).

stop_if_alive(Pid) ->
    case is_process_alive(Pid) of
        true -> klotho_agent:stop(Pid);
        false -> ok
    end.

receive_request() ->
    receive
        {provider_request, Request} ->
            Request
    after 1000 ->
        error(provider_request_not_observed)
    end.

anthropic_text_response(Id, Text) ->
    anthropic_response(Id, [
        #{<<"type">> => <<"text">>, <<"text">> => Text}
    ], <<"end_turn">>).

anthropic_response(Id, Content, StopReason) ->
    Body = iolist_to_binary(json:encode(#{
        <<"id">> => Id,
        <<"type">> => <<"message">>,
        <<"role">> => <<"assistant">>,
        <<"model">> => <<"claude-haiku-5-5">>,
        <<"content">> => Content,
        <<"stop_reason">> => StopReason,
        <<"stop_sequence">> => null,
        <<"usage">> => #{
            <<"input_tokens">> => 5,
            <<"output_tokens">> => 3
        }
    })),
    {ok, 200, [{"request-id", "req_contract"}], Body}.

decode(Body) ->
    json:decode(Body).

restore_env(App, Key, undefined) ->
    application:unset_env(App, Key);
restore_env(App, Key, {ok, Value}) ->
    application:set_env(App, Key, Value).
