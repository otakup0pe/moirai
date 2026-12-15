-module(moirai_provider_registration_tests).

-include_lib("eunit/include/eunit.hrl").

application_owns_lachesis_provider_registration_test_() ->
    {setup,
     fun() -> application:ensure_all_started(moirai) end,
     fun(_) -> application:stop(moirai) end,
     fun(_) ->
         [?_assertEqual(
              {ok, openrouter_backend},
              lachesis_backend_registry:resolve(openrouter)),
          ?_assertEqual(
              {ok, anthropic_backend},
              lachesis_backend_registry:resolve(anthropic))]
     end}.
