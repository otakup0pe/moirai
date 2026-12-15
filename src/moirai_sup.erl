-module(moirai_sup).
-behaviour(supervisor).

-export([start_link/0]).
-export([init/1]).

start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

init([]) ->
    SupFlags = #{
        strategy => one_for_one,
        intensity => 5,
        period => 60
    },
    Children = [
        #{
            id => moirai_telemetry,
            start => {moirai_telemetry, start_link, []}
        },
        #{
            id => moirai_mcp_sup,
            start => {moirai_mcp_sup, start_link, []},
            restart => permanent,
            shutdown => infinity,
            type => supervisor,
            modules => [moirai_mcp_sup]
        }
    ],
    {ok, {SupFlags, Children}}.
