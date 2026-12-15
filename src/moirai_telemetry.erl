-module(moirai_telemetry).
-behaviour(gen_server).

-export([start_link/0, format_recent/0, handle_event/4]).
-export([init/1, handle_call/3, handle_cast/2, terminate/2]).

-define(HISTORY_SIZE, 20).

start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

-spec format_recent() -> binary().
format_recent() ->
    case gen_server:call(?MODULE, recent) of
        [] ->
            <<"No LLM requests recorded yet.">>;
        Events ->
            iolist_to_binary(lists:join("\n", [format_event(E) || E <- Events]))
    end.

init([]) ->
    process_flag(trap_exit, true),
    %% A killed collector cannot detach its handler in terminate/2.
    _ = telemetry:detach(?MODULE),
    ok = telemetry:attach(?MODULE, [lachesis, request, stop],
        fun ?MODULE:handle_event/4, self()),
    {ok, []}.

handle_event([lachesis, request, stop], #{duration := Duration}, Metadata, Pid) ->
    Event = maps:with([
        provider, route, operation, status, attempts,
        input_tokens, output_tokens, error_type, status_code
    ], Metadata),
    DurationMs = erlang:convert_time_unit(Duration, native, millisecond),
    gen_server:cast(Pid, {request, Event#{duration_ms => DurationMs}}).

handle_call(recent, _From, Events) ->
    {reply, Events, Events}.

handle_cast({request, Event}, Events) ->
    {noreply, lists:sublist([Event | Events], ?HISTORY_SIZE)}.

terminate(_Reason, _Events) ->
    _ = telemetry:detach(?MODULE),
    ok.

format_event(#{provider := Provider, route := Route, operation := Operation,
               attempts := Attempts, duration_ms := Duration} = Event) ->
    [
        io_lib:format("~p/~p ~p | ~B ms | attempts ~B | ",
            [Provider, Route, Operation, Duration, Attempts]),
        format_status(Event)
    ].

format_status(#{status := ok, input_tokens := In, output_tokens := Out}) ->
    io_lib:format("ok | tokens ~B in / ~B out", [In, Out]);
format_status(#{status := ok}) ->
    "ok";
format_status(#{status := error, error_type := Type, status_code := Code})
  when is_integer(Code) ->
    io_lib:format("error ~p (HTTP ~B)", [Type, Code]);
format_status(#{status := error, error_type := Type}) ->
    io_lib:format("error ~p", [Type]).
