-module(moirai_shell).
-behaviour(shellbeam).

-include_lib("klotho/include/klotho.hrl").

-export([commands/0, chat/1, tools/0, status/0, telemetry/0,
         presets/0, preset/1,
         reset/0, retry/0, quit/0]).

-ifdef(TEST).
-export([format_status/1, format_success/3, format_presets/2]).
-endif.

commands() ->
    [
        {["tools"], "List currently available agent tools",
            fun ?MODULE:tools/0},
        {["status"], "Show preset, model, and discovery status",
            fun ?MODULE:status/0},
        {["telemetry"], "Show recent LLM request telemetry",
            fun ?MODULE:telemetry/0},
        {["preset"],
            "List the provider, model, and options each preset sends",
            fun ?MODULE:presets/0},
        {["preset", {"name", string}],
            "Switch to a named preset before chatting",
            fun ?MODULE:preset/1},
        {["reset"], "Start a fresh agent conversation",
            fun ?MODULE:reset/0},
        {["retry"], "Retry MCP resources that failed to connect",
            fun ?MODULE:retry/0},
        {["quit"], "Summarize the conversation and exit",
            fun ?MODULE:quit/0},
        {[{"message", string}], "Chat with Moirai",
            fun ?MODULE:chat/1}
    ].

chat(Message) ->
    case moirai:chat(Message) of
        {ok, #klotho_result{
            status = ok,
            message = Reply,
            total_steps = Steps,
            elapsed_ms = Elapsed
        }} when is_binary(Reply) ->
            {Format, Args} = format_success(Reply, Steps, Elapsed),
            {ok, Format, Args};
        {ok, #klotho_result{
            status = Status,
            message = Reply,
            error = Reason
        }} ->
            {error, "~ts~n  status: ~p, reason: ~tp",
                [reply_text(Reply), Status, Reason]};
        {error, Reason} ->
            {error, "~tp", [Reason]}
    end.

tools() ->
    Names = moirai:tools(),
    {ok, "~ts", [lists:join("\n", Names)]}.

status() ->
    {ok, "~ts", [format_status(moirai:status())]}.

telemetry() ->
    {ok, "~ts", [moirai_telemetry:format_recent()]}.

presets() ->
    #{preset := Active} = moirai:status(),
    {ok, "~ts", [format_presets(moirai:presets(), Active)]}.

preset(Name) ->
    case moirai:preset(Name) of
        ok ->
            {ok, "Preset changed to ~ts.", [Name]};
        {error, conversation_active} ->
            {error,
                "Reset the active conversation before changing preset."};
        {error, {unknown_preset, Unknown}} ->
            {error, "Unknown preset: ~tp", [Unknown]}
    end.

reset() ->
    ok = moirai:reset(),
    {ok, "Conversation reset."}.

retry() ->
    case moirai:retry_resources() of
        ok ->
            {ok, "Retrying failed resources."};
        {error, conversation_active} ->
            {error,
                "Reset the active conversation before retrying resources."};
        {error, resources_connecting} ->
            {error, "Resource discovery is already in progress."};
        {error, no_failed_resources} ->
            {error, "No failed resources to retry."}
    end.

quit() ->
    case moirai:summarize() of
        {ok, #klotho_result{
            status = ok,
            message = Summary,
            total_steps = Steps,
            elapsed_ms = Elapsed
        }} when is_binary(Summary) ->
            {Format, Args} = format_reply(
                "summary", Summary, Steps, Elapsed),
            {exit, Format, Args};
        {error, no_conversation} ->
            {exit, "Goodbye."};
        {ok, #klotho_result{
            status = Status,
            message = Summary,
            error = Reason
        }} ->
            {exit, "~ts~n  status: ~p, reason: ~tp",
                [reply_text(Summary), Status, Reason]};
        {error, Reason} ->
            {exit, "Unable to summarize: ~tp", [Reason]}
    end.

format_success(Reply, Steps, Elapsed) ->
    format_reply("moirai", Reply, Steps, Elapsed).

format_reply(Label, Reply, Steps, Elapsed) ->
    ColouredLabel = shellbeam:colour(cyan, Label),
    Footer = shellbeam:colour(
        dim,
        lists:flatten(io_lib:format(
            "[~B steps, ~Bms]", [Steps, Elapsed]))),
    {"~n~ts~n~ts~n  ~ts", [ColouredLabel, Reply, Footer]}.

format_status(#{
    preset := Preset,
    provider := Provider,
    provider_route := Route,
    model := Model,
    model_source := ModelSource,
    options := Options,
    tools := Tools,
    discovery_pending := Pending,
    discovery_errors := Errors,
    agent_started := AgentStarted
}) ->
    [
        "Preset: ", Preset,
        "\nProvider: ", atom_to_list(Provider),
        "\nRoute: ", atom_to_list(Route),
        "\nModel: ", Model, " ", model_source_note(ModelSource),
        "\nSends: ", format_options(Options),
        "\nConversation: ", conversation_status(AgentStarted),
        "\nResources: ", resource_status(Pending, Errors),
        "\nTools: ", integer_to_list(length(Tools)), " available",
        "\nWarnings: ", warning_status(Errors)
    ].

model_source_note(preset) ->
    "(from preset)";
model_source_note({environment, Variable}) ->
    ["(overridden by ", Variable, ")"].

format_presets(Presets, Active) ->
    lists:join("\n\n", [format_preset(Preset, Active) || Preset <- Presets]).

format_preset(#{
    name := Name,
    provider := Provider,
    model := Model,
    options := Options,
    note := Note
}, Active) ->
    [
        active_marker(Name, Active), Name,
        "\n    provider: ", atom_to_list(Provider),
        "\n    model:    ", Model,
        "\n    sends:    ", format_options(Options),
        "\n    ", Note
    ].

active_marker(Name, Name) -> "* ";
active_marker(_Name, _Active) -> "  ".

%% Each preset's generation options are rendered as the dotted path the
%% provider API uses, so the listing shows what actually goes on the
%% wire rather than an Erlang term.
format_options(Options) when map_size(Options) =:= 0 ->
    "no generation options";
format_options(Options) ->
    lists:join(", ", option_entries([], Options)).

option_entries(Prefix, Options) ->
    lists:flatmap(
        fun(Key) ->
            option_entry(Prefix ++ [key_text(Key)], maps:get(Key, Options))
        end,
        lists:sort(maps:keys(Options))).

option_entry(Path, Value) when is_map(Value) ->
    option_entries(Path, Value);
option_entry(Path, Value) when is_binary(Value) ->
    [option_text(Path, Value)];
option_entry(Path, Value) when is_atom(Value) ->
    [option_text(Path, atom_to_list(Value))];
option_entry(Path, Value) when is_integer(Value) ->
    [option_text(Path, integer_to_list(Value))];
option_entry(Path, Value) when is_float(Value) ->
    [option_text(Path, io_lib:format("~p", [Value]))].

option_text(Path, Value) ->
    [lists:join(".", Path), "=", Value].

key_text(Key) when is_atom(Key) -> atom_to_list(Key);
key_text(Key) when is_binary(Key) -> Key.

conversation_status(true) -> "active";
conversation_status(false) -> "not started".

resource_status(Pending, _Errors) when Pending > 0 ->
    lists:flatten(io_lib:format(
        "connecting (~B pending)", [Pending]));
resource_status(0, []) ->
    "ready";
resource_status(0, _Errors) ->
    "ready with warnings".

warning_status([]) ->
    "none";
warning_status(Errors) ->
    lists:join(", ", [
        format_warning(Label, Reason) || {Label, Reason} <- Errors
    ]).

format_warning(Label, Reason) ->
    [Label, " (", io_lib:format("~tp", [Reason]), ")"].

reply_text(undefined) -> <<"<no message>">>;
reply_text(Reply) when is_binary(Reply) -> Reply.
