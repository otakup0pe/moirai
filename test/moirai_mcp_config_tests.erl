-module(moirai_mcp_config_tests).
-include_lib("eunit/include/eunit.hrl").

repo_scope_accepts_configured_repos_and_rejects_other_repos_test() ->
    Repos = moirai_mcp_config:allowed_repos(),
    ?assertNotEqual([], Repos),
    lists:foreach(fun(Repo) ->
        ?assertEqual(ok, moirai_mcp_config:validate_repo(Repo)),
        Path = <<"/", Repo/binary>>,
        ?assertMatch(#{scheme := <<"https">>, host := <<"gitmcp.io">>, path := Path},
            uri_string:parse(moirai_mcp_config:gitmcp_url(Repo)))
    end, Repos),
    Other = <<"example/unconfigured-repo">>,
    ?assertEqual({error, {repo_not_allowed, Other}}, moirai_mcp_config:validate_repo(Other)).
