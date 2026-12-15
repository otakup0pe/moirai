-module(moirai_mcp_sup).
-behaviour(supervisor).

%% @doc Owner of every MCP client process in the node.
%%
%% erl_mcp_client is a gen_statem that traps exits, so it terminates
%% when its OTP parent exits for any reason -- `normal' included. A
%% client must therefore be started here and never from a short-lived
%% caller such as a resource discovery worker, whose exit would
%% otherwise take the client with it.

-export([start_link/0, start_client/1]).
-export([init/1]).

-spec start_link() -> supervisor:startlink_ret().
start_link() ->
    supervisor:start_link({local, ?MODULE}, ?MODULE, []).

%% @doc Start a supervised MCP client; the caller may exit freely.
-spec start_client(map()) -> {ok, pid()} | {error, term()}.
start_client(Config) ->
    case supervisor:start_child(?MODULE, [Config]) of
        {ok, Pid} when is_pid(Pid) ->
            {ok, Pid};
        {error, Reason} ->
            {error, Reason}
    end.

init([]) ->
    SupFlags = #{
        strategy => simple_one_for_one,
        intensity => 0,
        period => 1
    },
    %% `temporary': the shell stores each client pid and calls tools on
    %% it directly, so a restart would produce a live client nothing
    %% holds a reference to. A lost endpoint is rediscovered instead.
    Client = #{
        id => erl_mcp_client,
        start => {erl_mcp_client, start_link, []},
        restart => temporary,
        shutdown => 5000,
        type => worker,
        modules => [erl_mcp_client]
    },
    {ok, {SupFlags, [Client]}}.
