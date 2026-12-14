-module(moirai_app).
-behaviour(application).

-export([start/2, stop/1]).

start(_StartType, _StartArgs) ->
    %% Lachesis probes the telemetry API when it first emits an event.
    {module, telemetry} = code:ensure_loaded(telemetry),
    ok = register_backends(),
    case moirai_sup:start_link() of
        {ok, _Pid} = Started ->
            Started;
        {error, _Reason} = Error ->
            unregister_backends(),
            Error
    end.

stop(_State) ->
    unregister_backends().

register_backends() ->
    ok = lachesis:register_backend(openrouter, openrouter_backend),
    ok = lachesis:register_backend(anthropic, anthropic_backend).

unregister_backends() ->
    ok = lachesis:unregister_backend(openrouter),
    ok = lachesis:unregister_backend(anthropic).
