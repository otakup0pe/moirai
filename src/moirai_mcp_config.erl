-module(moirai_mcp_config).

%% @doc Repository scope for the demo's gitmcp.io tools.

-export([allowed_repos/0, gitmcp_url/1, validate_repo/1]).

%% Public specs abstract over the literal return values.
-dialyzer({no_underspecs, [allowed_repos/0, gitmcp_url/1]}).

%% @doc Return the list of allowed GitHub repos for gitmcp.io access.
-spec allowed_repos() -> [binary()].
allowed_repos() ->
    [<<"otakup0pe/erl_openrouter">>,
     <<"otakup0pe/erl_mcp">>,
     <<"otakup0pe/magicbeam">>].

%% @doc Build the gitmcp.io MCP endpoint URL for a repo.
%% Repo must be in "owner/name" format.
-spec gitmcp_url(binary()) -> binary().
gitmcp_url(Repo) ->
    <<"https://gitmcp.io/", Repo/binary>>.

%% @doc Validate that a repo is in the allow-list.
-spec validate_repo(binary()) -> ok | {error, {repo_not_allowed, binary()}}.
validate_repo(Repo) ->
    case lists:member(Repo, allowed_repos()) of
        true -> ok;
        false -> {error, {repo_not_allowed, Repo}}
    end.
