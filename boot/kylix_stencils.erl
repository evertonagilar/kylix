%%% The machine code for the JIT, from what rustc makes of the module `stencils` of the VM.
%%%   kylix_stencils:main([Object, Out])
%%% Each function there is a piece of code with holes: places where the linker would write the address of something
%%% that does not exist. This takes the code and the list of its holes, and the VM fills them each time it copies one.
%%% It refuses a piece that the VM could not copy: one that calls what comes next instead of jumping to it, or that
%%% uses something else of the object, as a constant or another function.
-module(kylix_stencils).
-export([main/1]).

%% Where a piece can go. The others that it does not have (helpers of the VM) are called.
-define(NEXT, [<<"kx_next">>, <<"kx_fail">>, <<"kx_slow">>]).

main([Object, Out]) ->
    {ok, Elf} = file:read_file(Object),
    <<16#7f, "ELF", 2, 1, _:10/binary, _:16, 62:16/little, _:32, _:64, _:64, Sections:64/little, _:32, _:16, _:16, _:16,
      Size:16/little, Count:16/little, _/binary>> = Elf,
    Heads = list_to_tuple([begin
        <<_:(Sections + I * Size)/binary, Name:32/little, Type:32/little, _:64, _:64, Off:64/little, Len:64/little, Link:32/little, Info:32/little, _/binary>> = Elf,
        {Name, Type, case Type of 8 -> <<>>; _ -> binary:part(Elf, Off, Len) end, Link, Info}
    end || I <- lists:seq(0, Count - 1)]),
    [{_, _, Table, Link, _}] = [H || {_, 2, _, _, _} = H <- tuple_to_list(Heads)],
    {_, _, Names, _, _} = element(Link + 1, Heads),
    Symbols = list_to_tuple([{string(Names, N), S, V} || <<N:32/little, _:8, _:8, S:16/little, V:64/little, _:64>> <= Table]),
    Fixes = maps:from_list([{Info, lists:sort([{O, T, element(S + 1, Symbols), A} || <<O:64/little, T:32/little, S:32/little, A:64/little-signed>> <= D])}
        || {_, 4, D, _, Info} <- tuple_to_list(Heads)]),
    Families = lists:sort([{F, [S || {_, 1, {_, S, V}, A} <- maps:get(In, Fixes), V + A =:= 0]} || {<<"kx_f_", F/binary>>, In, _} <- tuple_to_list(Symbols)]),
    Used = lists:usort(lists:append([L || {_, L} <- Families])),
    Pieces = maps:from_list([{S, piece(S, Heads, maps:get(S, Fixes, []))} || S <- Used]),
    Distinct = lists:usort(maps:values(Pieces)),
    Ids = maps:from_list(lists:enumerate(0, Distinct)),
    Id = maps:from_list([{P, I} || I := P <- Ids]),
    Targets = lists:usort([N || {_, Holes} <- Distinct, {_, _, N, _} <- Holes]),
    At = maps:from_list([{N, I} || {I, N} <- lists:enumerate(0, Targets)]),
    Blob = [<<(length(Targets)):16/little>>, [[byte_size(N), N] || N <- Targets],
        <<(length(Families)):16/little>>, [[byte_size(F), F, <<(length(L)):16/little>>, [<<(maps:get(maps:get(S, Pieces), Id)):16/little>> || S <- L]] || {F, L} <- Families],
        <<(length(Distinct)):16/little>>,
        [[<<(byte_size(Code)):16/little, (length(Holes)):16/little>>, [<<O:16/little, K, (maps:get(N, At)), A:32/little-signed>> || {O, K, N, A} <- Holes], Code]
            || {Code, Holes} <- Distinct]],
    ok = file:write_file(Out, Blob),
    io:format("~p pieces of machine code (~p different) in ~p families, ~p bytes~n", [length(Used), length(Distinct), length(Families), iolist_size(Blob)]).

piece(S, Heads, Fixes) ->
    {_, _, Code, _, _} = element(S + 1, Heads),
    {Code, [hole(Code, F) || F <- Fixes]}.

%% Kinds: 0 is a number of 32 bits, 1 one of 64 and 2 a distance.
hole(_, {_, _, {Name, In, _}, _}) when In =/= 0 -> error({not_alone, Name, In});
hole(_, {O, 1, {Name, _, _}, A}) -> {O, 1, Name, A};
hole(_, {O, T, {Name, _, _}, A}) when T =:= 10; T =:= 11 -> {O, 0, Name, A};
hole(Code, {O, T, {Name, _, _}, A}) when T =:= 2; T =:= 4 ->
    <<_:(O - 2)/binary, X, Y, _/binary>> = Code,
    Jump = Y =:= 16#e9 orelse X =:= 16#0f andalso Y band 16#f0 =:= 16#80,
    case lists:member(Name, ?NEXT) of
        true when Jump -> ok;
        false when Y =:= 16#e8 -> ok;
        _ -> error({not_a_jump, Name})
    end,
    {O, 2, Name, A};
hole(_, {_, T, {Name, _, _}, _}) -> error({unknown_hole, T, Name}).

string(Names, At) -> <<_:At/binary, Rest/binary>> = Names, hd(binary:split(Rest, <<0>>)).
