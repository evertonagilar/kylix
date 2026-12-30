%%%-------------------------------------------------------------------
%%% Kylix Typed Processes & Mailbox Contracts (#196)
%%% Static contract model and message verifier for pid(MsgType).
%%% Preserves OTP concurrency and explicit unknown boundaries for
%%% untyped pid(), whereis/1, dynamic sends, and external .erl senders.
%%%-------------------------------------------------------------------
-module(kylix_mailbox).
-export([register/3, check_send/3, matches_type/2, boundary/1, analyze/1]).
-export_type([msg_type/0, msg_val/0, mailbox_contract/0, send_result/0, boundary_kind/0]).

-type msg_type() ::
    integer | float | number | boolean | binary | string | atom | pid
  | {lit, atom() | integer() | binary()}
  | {tuple, [msg_type()]}
  | {union, [msg_type()]}
  | untyped.

-type msg_val() :: atom() | integer() | float() | boolean() | binary() | pid() | tuple().

-type mailbox_contract() :: #{
    entrypoint := kylix_semantic:symbol_id(),
    message_type := msg_type(),
    boundary := typed | untyped | unknown
}.

-type boundary_kind() :: typed | untyped | unknown.

-type send_result() ::
    {ok, accepted}
  | {ok, unchecked_boundary}
  | {error, #{code := binary(), expected := msg_type(), actual := msg_val(), message := binary()}}.

-spec register(kylix_semantic:symbol_id(), msg_type(), boundary_kind()) -> mailbox_contract().
register(Entrypoint, MsgType, Boundary) ->
    #{entrypoint => Entrypoint, message_type => MsgType, boundary => Boundary}.

-spec boundary(mailbox_contract() | untyped | unknown) -> boundary_kind().
boundary(untyped) -> untyped;
boundary(unknown) -> unknown;
boundary(#{boundary := B}) -> B.

-spec check_send(mailbox_contract() | untyped | unknown, msg_val(), boolean()) -> send_result().
check_send(untyped, _Msg, _IsExternal) -> {ok, unchecked_boundary};
check_send(unknown, _Msg, _IsExternal) -> {ok, unchecked_boundary};
check_send(#{message_type := untyped}, _Msg, _IsExternal) -> {ok, unchecked_boundary};
check_send(#{message_type := Expected}, Msg, _IsExternal) ->
    case matches_type(Msg, Expected) of
        true -> {ok, accepted};
        false ->
            {error, #{code => <<"KYLIX-MAILBOX-MISMATCH">>,
                      expected => Expected,
                      actual => Msg,
                      message => <<"message does not match typed pid mailbox contract">>}}
    end.

-spec matches_type(msg_val(), msg_type()) -> boolean().
matches_type(_V, untyped) -> true;
matches_type(V, integer) -> is_integer(V);
matches_type(V, float) -> is_float(V);
matches_type(V, number) -> is_number(V);
matches_type(V, boolean) -> is_boolean(V);
matches_type(V, binary) -> is_binary(V);
matches_type(V, string) -> is_binary(V) andalso unicode:characters_to_binary(V) =:= V;
matches_type(V, atom) -> is_atom(V);
matches_type(V, pid) -> is_pid(V);
matches_type(V, {lit, L}) -> V =:= L;
matches_type(V, {tuple, ElemTypes}) when is_tuple(V), tuple_size(V) =:= length(ElemTypes) ->
    lists:all(fun({Val, Ty}) -> matches_type(Val, Ty) end, lists:zip(tuple_to_list(V), ElemTypes));
matches_type(_V, {tuple, _}) -> false;
matches_type(V, {union, Alts}) ->
    lists:any(fun(Ty) -> matches_type(V, Ty) end, Alts);
matches_type(_, _) -> false.

%% Extracts process-related sites (spawn/send) observed in a semantic snapshot.
-spec analyze(kylix_semantic:project_snapshot()) -> #{
    spawns := [kylix_semantic:reference_info()],
    sends := [kylix_semantic:reference_info()]
}.
analyze(Snap) ->
    Spawns = [R || R <- Snap.references, R.target =/= none,
                   element(1, R.target) === erlang,
                   element(2, R.target) in [spawn, spawn_link, spawn_monitor]],
    Sends = [R || R <- Snap.references, R.target =/= none,
                  element(1, R.target) === erlang,
                  element(2, R.target) === send],
    #{spawns => Spawns, sends => Sends}.
