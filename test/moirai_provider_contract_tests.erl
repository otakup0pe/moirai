-module(moirai_provider_contract_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("klotho/include/klotho.hrl").

-export([init/2]).

degraded_mcp_chat_keeps_local_tools_and_completes_test() ->
    Responder = fun() ->
        anthropic_text_response(<<"msg_degraded">>, <<"Local tools remain.">>)
    end,
    with_provider_mock(Responder, fun() ->
        ok = moirai:install_test_state(<<"anthropic-fast">>),
        LocalTools = lists:sort(moirai:tools()),
        Transport = erl_mcp_transport_http_streamable,
        ok = meck:new(Transport, [passthrough]),
        try
            ok = meck:expect(Transport, connect, fun(_Config) ->
                {error, unavailable}
            end),
            ok = moirai:discover_endpoint(
                self(), <<"weather">>, <<"http://moirai-test.invalid/mcp">>,
                fun moirai_weather:filter_tools/1),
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
                LocalTools, lists:sort(ToolNames))
        after
            ok = moirai:reset(),
            ok = moirai:clear_test_state(),
            ok = meck:unload(Transport)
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

jev_registration_is_opt_in_test() ->
    with_jev_setting("0", fun() ->
        ?assertNot(lists:member(<<"jev_evaluate">>, moirai:tools()))
    end),
    with_jev_setting("1", fun() ->
        ?assert(lists:member(<<"jev_evaluate">>, moirai:tools())),
        [#klotho_tool{handler = Handler}] = moirai_jev:tools(),
        ?assertEqual({error, invalid_jev_evidence}, Handler(#{<<"evidence">> => <<"Report">>}))
    end).

jev_returns_native_advice_test_() ->
    {timeout, 20, fun jev_returns_native_advice/0}.

jev_returns_native_advice() ->
    Args = #{
        <<"claim">> => <<"The deployment completed">>,
        <<"evidence">> => <<"Deployment report for build 42 records status completed.">>
    },
    Counter = counters:new(1, []),
    Respond = fun() ->
        counters:add(Counter, 1, 1),
        case counters:get(Counter, 1) of
            1 -> anthropic_response(<<"msg_jev">>, [
                #{<<"type">> => <<"tool_use">>,
                  <<"id">> => <<"toolu_jev">>,
                  <<"name">> => <<"jev_evaluate">>,
                  <<"input">> => Args}
            ], <<"tool_use">>);
            2 -> anthropic_text_response(<<"msg_jev_done">>, <<"Evidence reviewed.">>)
        end
    end,
    with_provider_mock(Respond, fun() ->
        Dispatch = cowboy_router:compile([{'_', [
            {"/v1/systemone", ?MODULE, self()}
        ]}]),
        Transport = #{socket_opts => [{ip, {127, 0, 0, 1}}, {port, 0}]},
        {ok, _} = cowboy:start_clear(?MODULE, Transport, #{env => #{dispatch => Dispatch}}),
        Port = integer_to_binary(ranch:get_port(?MODULE)),
        Env = [
            {erl_jev, base_url, <<"http://127.0.0.1:", Port/binary>>},
            {erl_jev, key_provider, fun() -> <<"jev-fixture">> end}
        ],
        try
            with_jev_client(Env, fun() ->
                with_jev_setting("1", fun() ->
                    assert_jev_round_trip(Args)
                end)
            end)
        after
            ok = cowboy:stop_listener(?MODULE)
        end
    end).

with_jev_client(Env, Run) ->
    Loaded = case application:load(erl_jev) of
        ok -> true;
        {error, {already_loaded, erl_jev}} -> false
    end,
    try
        with_env(Env, fun() ->
            {ok, StartedApps} = application:ensure_all_started(erl_jev),
            try
                Run()
            after
                stop_started_apps(StartedApps)
            end
        end)
    after
        case Loaded of
            true -> ok = application:unload(erl_jev);
            false -> ok
        end
    end.

assert_jev_round_trip(Args) ->
    {ok, #klotho_result{status = ok, total_steps = 1}} = moirai:run(#{
        preset => <<"anthropic-fast">>,
        prompt => <<"Use Jev to review the deployment evidence.">>
    }),
    First = decode(maps:get(body, receive_request())),
    ?assert(lists:any(fun(#{<<"name">> := Name}) -> Name =:= <<"jev_evaluate">> end,
        maps:get(<<"tools">>, First))),
    Second = decode(maps:get(body, receive_request())),
    #{<<"content">> := [#{<<"type">> := <<"tool_result">>,
                          <<"tool_use_id">> := <<"toolu_jev">>,
                          <<"content">> := ToolResult}]} =
        lists:last(maps:get(<<"messages">>, Second)),
    Verdict = decode(ToolResult),
    receive
        {jev_fixture, Evidence, Questions, Reply} ->
            ?assertEqual(Args, Evidence),
            ?assertEqual([<<"supports_claim">>], maps:keys(Questions)),
            ?assertEqual(Reply#{
                <<"advisory">> => true,
                <<"question_set">> => <<"claim-support-v1">>
            }, Verdict)
    end.

init(Req0, Owner) ->
    {ok, Body, Req} = cowboy_req:read_body(Req0),
    #{<<"state">> := Evidence, <<"model">> := Model,
      <<"questions">> := Questions} = decode(Body),
    Reply = #{
        <<"model">> => Model,
        <<"answers">> => #{<<"supports_claim">> => #{<<"type">> => <<"noul">>, <<"noul">> => 0.92}},
        <<"usage">> => #{<<"input_tokens">> => 16, <<"output_tokens">> => 2}
    },
    Owner ! {jev_fixture, Evidence, Questions, Reply},
    Response = cowboy_req:reply(200, #{<<"content-type">> => <<"application/json">>},
        json:encode(Reply), Req),
    {ok, Response, Owner}.

with_jev_setting(Value, Run) ->
    Key = "MOIRAI_JEV",
    Previous = os:getenv(Key),
    true = os:putenv(Key, Value),
    try
        ok = moirai:install_test_state(<<"anthropic-fast">>),
        Run()
    after
        ok = moirai:clear_test_state(),
        case Previous of
            false -> os:unsetenv(Key);
            Previous -> os:putenv(Key, Previous)
        end
    end.

moirai_chat_preserves_conversation_between_turns_test() ->
    FirstPrompt = <<"First prompt.">>,
    FirstReply = <<"First reply.">>,
    SecondPrompt = <<"Follow-up prompt.">>,
    Counter = counters:new(1, []),
    Responder = fun() ->
        ok = counters:add(Counter, 1, 1),
        case counters:get(Counter, 1) of
            1 -> anthropic_text_response(<<"msg_turn_1">>, FirstReply);
            2 -> anthropic_text_response(<<"msg_turn_2">>, <<"Second reply.">>)
        end
    end,
    with_provider_mock(Responder, fun() ->
        ok = moirai:install_test_state(<<"anthropic-fast">>),
        try
            ?assertMatch({ok, #klotho_result{status = ok}}, moirai:chat(FirstPrompt)),
            ?assertEqual(
                {error, conversation_active},
                moirai:preset(<<"openrouter-deterministic">>)),
            ?assertMatch({ok, #klotho_result{status = ok}}, moirai:chat(SecondPrompt)),
            FirstRequest = decode(maps:get(body, receive_request())),
            SecondRequest = decode(maps:get(body, receive_request())),
            FirstMessages = maps:get(<<"messages">>, FirstRequest),
            SecondMessages = maps:get(<<"messages">>, SecondRequest),
            ?assert(lists:prefix(FirstMessages, SecondMessages)),
            [Assistant, FollowUp] = lists:nthtail(length(FirstMessages), SecondMessages),
            ?assertMatch(#{<<"role">> := <<"assistant">>}, Assistant),
            AssistantText = iolist_to_binary(json:encode(Assistant)),
            ?assertMatch({_, _}, binary:match(AssistantText, FirstReply)),
            ?assertMatch(#{<<"role">> := <<"user">>, <<"content">> := SecondPrompt}, FollowUp)
        after
            ok = moirai:reset(),
            ok = moirai:clear_test_state()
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
    Echo = moirai_tools:echo_tool(),
    with_provider_mocks([{Provider, Responder}], fun() ->
        {ok, Result} = moirai:run(#{
            preset => Preset,
            prompt => <<"Use the echo tool to repeat world.">>,
            tools => [Echo]
        }),
        ?assertMatch(#klotho_result{status = ok}, Result),
        First = decode(maps:get(body, receive_request())),
        ToolName = Echo#klotho_tool.name,
        ?assertEqual([ToolName],
            [provider_tool_name(Provider, Tool) || Tool <- maps:get(<<"tools">>, First)]),
        Second = decode(maps:get(body, receive_request())),
        ToolResult = lists:last(maps:get(<<"messages">>, Second)),
        ?assertEqual(<<"world">>, echoed_text(Provider, ToolResult))
    end).

provider_tool_name(anthropic, #{<<"name">> := Name}) -> Name;
provider_tool_name(openrouter, #{<<"function">> := #{<<"name">> := Name}}) -> Name.

echoed_text(anthropic, #{<<"content">> := [
    #{<<"type">> := <<"tool_result">>, <<"content">> := Text}
]}) -> Text;
echoed_text(openrouter, #{<<"role">> := <<"tool">>, <<"content">> := Text}) -> Text.

tool_response(anthropic, 1) ->
    anthropic_response(<<"msg_tool">>, [
        #{<<"type">> => <<"tool_use">>,
          <<"id">> => <<"toolu_01">>,
          <<"name">> => <<"echo_input">>,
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
                  <<"name">> => <<"echo_input">>,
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

receive_request() ->
    receive
        {provider_request, Request} ->
            Request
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
