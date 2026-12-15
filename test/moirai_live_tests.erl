-module(moirai_live_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("klotho/include/klotho.hrl").

-define(PROMPT, <<"Call echo_input exactly once with text moirai-live-proof. "
                  "After the tool returns, reply with exactly: moirai-live-proof">>).

live_test_() ->
    live_tests(os:getenv("MOIRAI_LIVE") =:= "1").

live_tests(true) ->
    {timeout, 300, fun dual_provider_tool_flow/0};
live_tests(false) ->
    [].

dual_provider_tool_flow() ->
    {ok, StartedApps} = application:ensure_all_started(moirai),
    try
        run_preset(<<"openrouter-deterministic">>),
        run_preset(<<"anthropic-fast">>)
    after
        lists:foreach(
            fun(App) -> ok = application:stop(App) end,
            lists:reverse(StartedApps))
    end.

run_preset(Preset) ->
    Self = self(),
    Telemetry = fun(Event) ->
        Self ! {live_telemetry, Preset, Event}
    end,
    {ok, Result} = moirai:run(#{
        preset => Preset,
        prompt => ?PROMPT,
        tools => [moirai_tools:echo_tool()],
        telemetry => Telemetry
    }),
    ?assertEqual(ok, Result#klotho_result.status),
    ?assert(Result#klotho_result.total_steps >= 1),
    ?assert(is_binary(Result#klotho_result.message)),
    RequestIds = collect_events(Preset, []),
    ?assert(length(RequestIds) >= 2),
    lists:foreach(
        fun(RequestId) ->
            io:format(
                user,
                "live provider preset=~ts request_id=~ts~n",
                [Preset, RequestId])
        end,
        RequestIds).

collect_events(Preset, RequestIds) ->
    receive
        {live_telemetry, Preset,
         {llm_response, #{request_id := RequestId}}}
          when is_binary(RequestId) ->
            collect_events(Preset, [RequestId | RequestIds]);
        {live_telemetry, Preset, _Event} ->
            collect_events(Preset, RequestIds)
    after 0 ->
        lists:reverse(RequestIds)
    end.
