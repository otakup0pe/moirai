-module(moirai_jev).

-include_lib("klotho/include/klotho.hrl").

-export([tools/0]).

-define(QUESTION_SET, <<"claim-support-v1">>).
-define(MODEL, <<"jev-1.13.0">>).

-spec tools() -> [#klotho_tool{}].
tools() ->
    case os:getenv("MOIRAI_JEV", "0") of
        "1" -> [tool()];
        _ -> []
    end.

tool() ->
    #klotho_tool{
        name = <<"jev_evaluate">>,
        description = <<"Use Jev for a second opinion on whether evidence supports a specific claim. "
                        "Call it before relying on a consequential or uncertain claim, such as "
                        "an interpretation of a log, report, or retrieved document. Gather the "
                        "evidence first and send only relevant excerpts that can be shared. "
                        "Returns an advisory probability that the evidence supports the claim.">>,
        input_schema = #{
            <<"type">> => <<"object">>,
            <<"properties">> => #{
                <<"claim">> => #{
                    <<"type">> => <<"string">>,
                    <<"minLength">> => 1,
                    <<"description">> => <<"The specific claim to evaluate">>
                },
                <<"evidence">> => #{
                    <<"type">> => <<"string">>,
                    <<"minLength">> => 1,
                    <<"description">> => <<"Shareable evidence about the claim">>
                }
            },
            <<"required">> => [<<"claim">>, <<"evidence">>],
            <<"additionalProperties">> => false
        },
        handler = fun evaluate/1
    }.

evaluate(#{<<"claim">> := Claim, <<"evidence">> := Evidence} = Args)
  when map_size(Args) =:= 2, is_binary(Claim), byte_size(Claim) > 0,
       is_binary(Evidence), byte_size(Evidence) > 0 ->
    case application:ensure_all_started(erl_jev) of
        {ok, _Started} -> evaluate_claim(Args);
        {error, _StartupFailure} -> {error, jev_client_unavailable}
    end;
evaluate(_Args) ->
    {error, invalid_jev_evidence}.

evaluate_claim(State) ->
    {ok, Support} = erl_jev_question:noul(
        <<"Does the supplied evidence directly support the claim about the same subject?">>),
    Questions = #{<<"supports_claim">> => Support},
    case erl_jev:evaluate(State, Questions, #{model => ?MODEL, timeout => 10000}) of
        {ok, #{<<"model">> := Model, <<"answers">> := Answers, <<"usage">> := Usage}} ->
            {ok, iolist_to_binary(json:encode(#{
                <<"advisory">> => true,
                <<"question_set">> => ?QUESTION_SET,
                <<"model">> => Model,
                <<"answers">> => Answers,
                <<"usage">> => Usage
            }))};
        {error, _} = Error ->
            Error
    end.
