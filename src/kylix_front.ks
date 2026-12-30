%%%-------------------------------------------------------------------
%%% Kylix Compiler - File 1 of 3: Front-End (Lexer, Preprocessor, Parser)
%%% Full Erlang/OTP 29 syntax support, self-contained.
%%%-------------------------------------------------------------------
-module(kylix_front).
-export([parse_file/2, parse_string/3, parse_abs_forms/2, lint_forms/1, scan/1, infix_info/1]).
-export_type([line/0, fa/0, expr/0, clause/0, map_field/0, bin_elem/0, qualifier/0, record_module/0, field_defs/0, module_ast/0]).

%% ===================================================================
%% Types: what goes from one step to the next
%% ===================================================================

-type line() :: non_neg_integer().
-type fa() :: {Function :: atom(), arity()}.

-type compile_opt() :: atom() | {atom(), atom() | integer() | boolean() | binary() | charlist() | [atom() | tuple()] | tuple()}.
-type literal_val() :: atom() | number() | bitstring() | [literal_val()] | tuple() | #{literal_val() => literal_val()}.
-type error_reason() :: atom() | binary() | charlist() | tuple().
-type token_val() :: atom() | integer() | float() | charlist() | binary().
-type macro_name() :: atom() | charlist().

%% From the scanner. Those without a value are the symbols and the reserved words: {'(', 3}.
-type token() :: {atom(), line()} | {atom | var | int | float | str | bin_lit, line(), token_val()}.
-type tokens() :: [token()].
-type scan_error() :: {error, {lex, line(), Reason :: error_reason()}}.

%% The syntax tree. A pattern is written as an expression, so it is one here too.
-type expr() :: {atom, line(), atom()} | {int, line(), integer()} | {float, line(), float()} | {str, line(), charlist()}
    | {bin_lit, line(), binary()} | {nil, line()} | {var, line(), atom()} | {tuple, line(), [expr()]} | {cons, line(), expr(), expr()}
    | {map, line(), none | expr(), [map_field()]} | {bin, line(), [bin_elem()]}
    | {rec_make, line(), record_module(), atom(), [{atom(), expr()}]} | {rec_upd, line(), expr(), record_module(), atom(), [{atom(), expr()}]}
    | {rec_get, line(), expr(), record_module(), Record :: atom(), Field :: atom()} | {rec_idx, line(), Record :: atom(), Field :: atom()}
    | {unop, line(), atom(), expr()} | {binop, line(), atom(), expr(), expr()} | {match, line(), expr(), expr()} | {maybe_match, line(), expr(), expr()}
    | {call, line(), {local, atom()} | {remote, expr(), expr()} | {expr, expr()}, [expr()]}
    | {block, line(), [expr()]} | {case_e, line(), expr(), [clause()]} | {if_e, line(), [clause()]}
    | {receive_e, line(), [clause()], none | {Timeout :: expr(), [expr()]}}
    | {try_e, line(), Body :: [expr()], Of :: [clause()], Catch :: [clause()], After :: [expr()]} | {catch_e, line(), expr()}
    | {catch_pat, line(), Class :: expr(), Reason :: expr(), Stack :: expr()} | {maybe_e, line(), [expr()], Else :: [clause()]}
    | {fun_ref, line(), atom(), arity()} | {fun_ext, line(), expr(), expr(), expr()} | {fun_e, line(), Name :: none | atom(), [clause()]}
    | {comp, line(), list | bin, [expr()], [qualifier()]} | {comp, line(), map, [map_field()], [qualifier()]}.
-type clause() :: {clause, line(), Patterns :: [expr()], guards(), Body :: [expr()]}.
-type guards() :: [[expr()]].
-type map_field() :: {assoc | exact, expr(), expr()}.
-type bin_elem() :: {bin_elem, line(), expr(), Size :: default | expr(), Types :: default | [atom() | {unit, pos_integer()}]}.
-type qualifier() :: {gen, list | bin, relaxed | strict, expr(), expr()} | {gen, map, relaxed | strict, {map_kv, expr(), expr()}, expr()}
    | {filter, expr()} | {zip, [qualifier()]}.
%% local: a record of this module, or a native one that it names without its module.
-type record_module() :: local | wildcard | {remote, module()}.
-type field_defs() :: [{Field :: atom(), Default :: none | expr()}].
-type function_ast() :: {func, line(), atom(), arity(), [clause()]}.

%% The module: what its attributes say and its functions.
-type module_ast() :: #{file := file:filename(), module := undefined | module(), exports := [fa()], imports := [{module(), [fa()]}],
    records := #{atom() => field_defs()}, native_records := [{atom(), Exported :: boolean(), field_defs()}], export_records := [atom()],
    attrs := [{atom(), literal_val()}], raw_attrs := [{atom(), literal_val()}], compile_opts := [compile_opt()], on_load := undefined | fa(), nifs := [fa()], unsafe := [atom() | tuple()],
    functions := [function_ast()], callbacks => [fa()], optional_callbacks => [fa()],
    now => file:filename(), files => #{fa() => file:filename()}}.   % -file(...): the file of what comes now, and the functions that are of another one

-type parsed() :: {ok, module_ast()} | {error, Reason :: error_reason()}.

%% The preprocessor. A macro without parameters has the arity none, and only the tokens in its value.
-type macros() :: #{{Name :: macro_name(), none | arity()} => tokens() | {Params :: [atom()], tokens()}}.
-type pp() :: #{macros := macros(), file := file:filename(), includes := [file:filename()], cond_stack := [{Active :: boolean(), Taken :: boolean()}],
    module := undefined | module()}.
-type pp_error() :: {error, {pp, Reason :: error_reason()} | {pp, Reason :: error_reason(), token()} | {lex, line(), Reason :: error_reason()} | error_reason()}.

%% The format of the OTP, in erl_parse, for the parse transforms.
-type abs() :: tuple().

%% ===================================================================
%% Public API
%% ===================================================================

-spec parse_file(file:filename(), Opts :: [compile_opt()]) -> parsed().
parse_file(File, Opts) ->
    case file:read_file(File) of
        {ok, Bin} ->
            Src = unicode:characters_to_list(Bin),
            parse_string(Src, File, Opts);
        {error, Reason} ->
            {error, {file_read, File, Reason}}
    end.

-spec parse_string(charlist(), file:filename(), Opts :: [compile_opt()]) -> parsed().
parse_string(Src, File, Opts) ->
    case scan(Src) of
        {ok, Tokens} ->
            case preprocess(Tokens, File, Opts) of
                {ok, Forms} ->
                    parse_module(Forms, File, Opts);
                Err -> Err
            end;
        Err -> Err
    end.

-spec parse_abs_forms([abs()], Opts :: [compile_opt()]) -> parsed().
parse_abs_forms(AbsForms, Opts) ->
    %% A -file after the -module is only for what comes after it.
    Before = lists:takewhile(F -> not is_tuple(F) orelse element(1, F) =:= attribute andalso element(3, F) =/= module, AbsForms),
    File = case [F || {attribute, _, file, {F, _}} <- Before] of
        [F0 | _] -> F0;
        [] -> binary_to_list("nofile")
    end,
    BaseMod = #{
        file => File,
        module => undefined,
        exports => [],
        imports => [],
        records => #{},
        native_records => [],
        export_records => [],
        attrs => [],
        raw_attrs => [],
        compile_opts => Opts,
        on_load => undefined,
        nifs => [],
        unsafe => [],
        functions => []
    },
    try
        Mod1 = abs_to_mod(AbsForms, BaseMod),
        Mod2 = apply_parse_transforms(Mod1, Opts),
        {ok, Mod2}
    catch
        throw:{parse_error, Err} -> {error, Err}
    end.

%% ===================================================================
%% 1. Lexer / Scanner
%% ===================================================================

-spec scan(charlist()) -> {ok, tokens()} | scan_error().
scan(Src) ->
    scan_loop(Src, 1, []).

-spec scan_loop(charlist(), line(), tokens()) -> {ok, tokens()} | scan_error().
scan_loop([], Line, Acc) ->
    {ok, lists:reverse([{eof, Line} | Acc])};
scan_loop([$\n | T], Line, Acc) ->
    scan_loop(T, Line + 1, Acc);
scan_loop([$\r, $\n | T], Line, Acc) ->
    scan_loop(T, Line + 1, Acc);
scan_loop([$\r | T], Line, Acc) ->
    scan_loop(T, Line + 1, Acc);
scan_loop([C | T], Line, Acc) when C in [$\s, $\t, $\v, $\f, 160] ->
    scan_loop(T, Line, Acc);
scan_loop([$% | T], Line, Acc) ->
    {Rest, Line2} = skip_comment(T, Line),
    scan_loop(Rest, Line2, Acc);
%% Character literal $x
scan_loop([$$ | T], Line, Acc) ->
    case scan_char(T, Line) of
        {ok, Ch, Rest, Line2} ->
            scan_loop(Rest, Line2, [{int, Line, Ch} | Acc]);
        Err -> Err
    end;
%% Sigils ~"..." ~b"..." ~B"..." ~s"..." ~S"..." ~"""...""" etc.
scan_loop([$~ | T], Line, Acc) ->
    case scan_sigil(T, Line) of
        {ok, Tok, Rest, Line2} ->
            scan_loop(Rest, Line2, [Tok | Acc]);
        Err -> Err
    end;
%% Triple-quoted (or N>=3 quoted) strings """..."""
scan_loop([$", $", $" | T], Line, Acc) ->
    case scan_tq_string(T, 3, Line) of
        {ok, Str, Rest, Line2} ->
            scan_loop(Rest, Line2, [{str, Line, Str} | Acc]);
        Err -> Err
    end;
%% Normal string "..."
scan_loop([$" | T], Line, Acc) ->
    case scan_string(T, $", Line, []) of
        {ok, Str, Rest, Line2} ->
            scan_loop(Rest, Line2, [{str, Line, Str} | Acc]);
        Err -> Err
    end;
%% Quoted atom '...'
scan_loop([$' | T], Line, Acc) ->
    case scan_string(T, $', Line, []) of
        {ok, Str, Rest, Line2} ->
            scan_loop(Rest, Line2, [{atom, Line, list_to_atom(Str)} | Acc]);
        Err -> Err
    end;
%% Numbers
scan_loop([C | _] = S, Line, Acc) when C in $0..$9 ->
    case scan_number(S, Line) of
        {ok, Tok, Rest} ->
            scan_loop(Rest, Line, [Tok | Acc]);
        Err -> Err
    end;
%% Unquoted atoms & keywords
scan_loop([C | T], Line, Acc) when C in $a..$z; C in 223..255, C !== 247 ->
    {Word, Rest} = take_ident(T, [C]),
    Tok = case is_keyword(Word) of
        true -> {list_to_atom(Word), Line};
        false -> {atom, Line, list_to_atom(Word)}
    end,
    scan_loop(Rest, Line, [Tok | Acc]);
%% Variables
scan_loop([C | T], Line, Acc) when C in $A..$Z; C === $_; C in 192..222, C !== 215 ->
    {Word, Rest} = take_ident(T, [C]),
    scan_loop(Rest, Line, [{var, Line, list_to_atom(Word)} | Acc]);
%% Multi-character operators & punctuation
scan_loop([$., $., $. | T], Line, Acc) -> scan_loop(T, Line, [{'...', Line} | Acc]);
scan_loop([$., $. | T], Line, Acc) -> scan_loop(T, Line, [{'..', Line} | Acc]);
scan_loop([$<, $=, $:, $- | T], Line, Acc) -> scan_loop(T, Line, [{'<=:-', Line} | Acc]);
scan_loop([$<, $:, $- | T], Line, Acc) -> scan_loop(T, Line, [{'<:-', Line} | Acc]);
scan_loop([$<, $:, $= | T], Line, Acc) -> scan_loop(T, Line, [{'<:=', Line} | Acc]);
scan_loop([$= , $:, $= | T], Line, Acc) -> scan_loop(T, Line, [{'=:=', Line} | Acc]);
scan_loop([$= , $/, $= | T], Line, Acc) -> scan_loop(T, Line, [{'=/=', Line} | Acc]);
scan_loop([$:, $: | T], Line, Acc) -> scan_loop(T, Line, [{'::', Line} | Acc]);
scan_loop([$:, $= | T], Line, Acc) -> scan_loop(T, Line, [{':=', Line} | Acc]);
scan_loop([$= , $> | T], Line, Acc) -> scan_loop(T, Line, [{'=>', Line} | Acc]);
scan_loop([$- , $> | T], Line, Acc) -> scan_loop(T, Line, [{'->', Line} | Acc]);
scan_loop([$< , $- | T], Line, Acc) -> scan_loop(T, Line, [{'<-', Line} | Acc]);
scan_loop([$< , $= | T], Line, Acc) -> scan_loop(T, Line, [{'<=', Line} | Acc]);
scan_loop([$< , $< | T], Line, Acc) -> scan_loop(T, Line, [{'<<', Line} | Acc]);
scan_loop([$> , $> | T], Line, Acc) -> scan_loop(T, Line, [{'>>', Line} | Acc]);
scan_loop([$+ , $+ | T], Line, Acc) -> scan_loop(T, Line, [{'++', Line} | Acc]);
scan_loop([$- , $- | T], Line, Acc) -> scan_loop(T, Line, [{'--', Line} | Acc]);
scan_loop([$= , $= | T], Line, Acc) -> scan_loop(T, Line, [{'==', Line} | Acc]);
scan_loop([$/ , $= | T], Line, Acc) -> scan_loop(T, Line, [{'/=', Line} | Acc]);
scan_loop([$= , $< | T], Line, Acc) -> scan_loop(T, Line, [{'=<', Line} | Acc]);
scan_loop([$> , $= | T], Line, Acc) -> scan_loop(T, Line, [{'>=', Line} | Acc]);
scan_loop([$| , $| | T], Line, Acc) -> scan_loop(T, Line, [{'||', Line} | Acc]);
scan_loop([$& , $& | T], Line, Acc) -> scan_loop(T, Line, [{'&&', Line} | Acc]);
scan_loop([$? , $= | T], Line, Acc) -> scan_loop(T, Line, [{'?=', Line} | Acc]);
scan_loop([$? , $? | T], Line, Acc) -> scan_loop(T, Line, [{'??', Line} | Acc]);
%% Dot: distinguish form-ending dot vs record/field dot
scan_loop([$. | T], Line, Acc) ->
    case is_dot_end(T) of
        true -> scan_loop(T, Line, [{dot, Line} | Acc]);
        false -> scan_loop(T, Line, [{'.', Line} | Acc])
    end;
%% Single-character tokens
scan_loop([C | T], Line, Acc) ->
    case single_tok(C) of
        {ok, Sym} -> scan_loop(T, Line, [{Sym, Line} | Acc]);
        error -> {error, {lex, Line, {unexpected_char, C}}}
    end.

-spec is_dot_end(charlist()) -> boolean().
is_dot_end([]) -> true;
is_dot_end([C | _]) when C in [$\s, $\t, $\n, $\r, $\v, $\f, 160, $%] -> true;
is_dot_end(_) -> false.

-spec single_tok(char()) -> {ok, atom()} | error.
single_tok($() -> {ok, '('};
single_tok($)) -> {ok, ')'};
single_tok($[) -> {ok, '['};
single_tok($]) -> {ok, ']'};
single_tok(${) -> {ok, '{'};
single_tok($}) -> {ok, '}'};
single_tok($,) -> {ok, ','};
single_tok($;) -> {ok, ';'};
single_tok($:) -> {ok, ':'};
single_tok($|) -> {ok, '|'};
single_tok($#) -> {ok, '#'};
single_tok($?) -> {ok, '?'};
single_tok($!) -> {ok, '!'};
single_tok($=) -> {ok, '='};
single_tok($<) -> {ok, '<'};
single_tok($>) -> {ok, '>'};
single_tok($+) -> {ok, '+'};
single_tok($-) -> {ok, '-'};
single_tok($*) -> {ok, '*'};
single_tok($/) -> {ok, '/'};
single_tok(_) -> error.

-spec is_keyword(charlist()) -> boolean().
is_keyword(S) ->
    case unicode:characters_to_binary(S) of
        "after" -> true;
        "and" -> true;
        "andalso" -> true;
        "band" -> true;
        "begin" -> true;
        "bnot" -> true;
        "bor" -> true;
        "bsl" -> true;
        "bsr" -> true;
        "bxor" -> true;
        "case" -> true;
        "catch" -> true;
        "cond" -> true;
        "div" -> true;
        "else" -> true;
        "end" -> true;
        "fun" -> true;
        "if" -> true;
        "let" -> true;
        "maybe" -> true;
        "not" -> true;
        "of" -> true;
        "or" -> true;
        "orelse" -> true;
        "receive" -> true;
        "rem" -> true;
        "try" -> true;
        "when" -> true;
        "xor" -> true;
        _ -> false
    end.

-spec skip_comment(charlist(), line()) -> {charlist(), line()}.
skip_comment([], Line) -> {[], Line};
skip_comment([$\n | T], Line) -> {T, Line + 1};
skip_comment([$\r, $\n | T], Line) -> {T, Line + 1};
skip_comment([_ | T], Line) -> skip_comment(T, Line).

-spec take_ident(charlist(), charlist()) -> {charlist(), Rest :: charlist()}.
take_ident([C | T], Acc) when (C in $a..$z);
                               (C in $A..$Z);
                               (C in $0..$9);
                               C === $_; C === $@;
                               C in 192..255, C !== 215, C !== 247 ->
    take_ident(T, [C | Acc]);
take_ident(Rest, Acc) ->
    {Acc.reverse(), Rest}.

-spec scan_char(charlist(), line()) -> {ok, char(), Rest :: charlist(), line()} | scan_error().
scan_char([$\\ | T], Line) ->
    scan_escape(T, Line);
scan_char([$\n | T], Line) ->
    {ok, $\n, T, Line + 1};
scan_char([C | T], Line) ->
    {ok, C, T, Line};
scan_char([], Line) ->
    {error, {lex, Line, eof_in_char}}.

-spec scan_escape(charlist(), line()) -> {ok, char(), Rest :: charlist(), line()} | scan_error().
scan_escape([$b | T], Line) -> {ok, $\b, T, Line};
scan_escape([$d | T], Line) -> {ok, $\d, T, Line};
scan_escape([$e | T], Line) -> {ok, $\e, T, Line};
scan_escape([$f | T], Line) -> {ok, $\f, T, Line};
scan_escape([$n | T], Line) -> {ok, $\n, T, Line};
scan_escape([$r | T], Line) -> {ok, $\r, T, Line};
scan_escape([$s | T], Line) -> {ok, $\s, T, Line};
scan_escape([$t | T], Line) -> {ok, $\t, T, Line};
scan_escape([$v | T], Line) -> {ok, $\v, T, Line};
scan_escape([$\\ | T], Line) -> {ok, $\\, T, Line};
scan_escape([$' | T], Line) -> {ok, $', T, Line};
scan_escape([$" | T], Line) -> {ok, $", T, Line};
scan_escape([$^, $? | T], Line) -> {ok, 127, T, Line};
scan_escape([$^, C | T], Line) -> {ok, C band 31, T, Line};
scan_escape([$x, ${ | T], Line) ->
    {Hex, Rest} = take_hex(T, []),
    case Rest of
        [$} | Rest2] when Hex !== [] ->
            {ok, list_to_integer(Hex, 16), Rest2, Line};
        _ -> {error, {lex, Line, bad_hex_escape}}
    end;
scan_escape([$x, H1, H2 | T], Line) ->
    {ok, list_to_integer([H1, H2], 16), T, Line};
scan_escape([C | T], Line) when C in $0..$7 ->
    {Oct, Rest} = take_octal(T, [C], 2),
    {ok, list_to_integer(Oct, 8), Rest, Line};
scan_escape([$\n | T], Line) -> {ok, $\n, T, Line + 1};
scan_escape([C | T], Line) -> {ok, C, T, Line};
scan_escape([], Line) -> {error, {lex, Line, eof_in_escape}}.

-spec take_hex(charlist(), charlist()) -> {charlist(), Rest :: charlist()}.
take_hex([C | T], Acc) when (C in $0..$9);
                             (C in $a..$f);
                             (C in $A..$F) ->
    take_hex(T, [C | Acc]);
take_hex(Rest, Acc) ->
    {Acc.reverse(), Rest}.

-spec take_octal(charlist(), charlist(), Left :: 0..2) -> {charlist(), Rest :: charlist()}.
take_octal([C | T], Acc, N) when N > 0, C in $0..$7 ->
    take_octal(T, [C | Acc], N - 1);
take_octal(Rest, Acc, _) ->
    {Acc.reverse(), Rest}.

-spec scan_string(charlist(), Quote :: char(), line(), charlist()) -> {ok, charlist(), Rest :: charlist(), line()} | scan_error().
scan_string([], _Quote, Line, _Acc) ->
    {error, {lex, Line, unterminated_string}};
scan_string([Q | T], Q, Line, Acc) ->
    {ok, Acc.reverse(), T, Line};
scan_string([$\\ | T], Q, Line, Acc) ->
    case scan_escape(T, Line) of
        {ok, Ch, Rest, Line2} -> scan_string(Rest, Q, Line2, [Ch | Acc]);
        Err -> Err
    end;
scan_string([$\n | T], Q, Line, Acc) ->
    scan_string(T, Q, Line + 1, [$\n | Acc]);
scan_string([$\r, $\n | T], Q, Line, Acc) ->
    scan_string(T, Q, Line + 1, [$\n | Acc]);
scan_string([C | T], Q, Line, Acc) ->
    scan_string(T, Q, Line, [C | Acc]).

-spec scan_raw_string(charlist(), Quote :: char(), line(), charlist()) -> {ok, charlist(), Rest :: charlist(), line()} | scan_error().
scan_raw_string([], _EndQ, Line, _Acc) ->
    {error, {lex, Line, unterminated_sigil}};
scan_raw_string([Q | T], Q, Line, Acc) ->
    {ok, Acc.reverse(), T, Line};
scan_raw_string([$\n | T], Q, Line, Acc) ->
    scan_raw_string(T, Q, Line + 1, [$\n | Acc]);
scan_raw_string([$\r, $\n | T], Q, Line, Acc) ->
    scan_raw_string(T, Q, Line + 1, [$\n | Acc]);
scan_raw_string([C | T], Q, Line, Acc) ->
    scan_raw_string(T, Q, Line, [C | Acc]).

%% Triple-quoted strings (EEP-64)
-spec scan_tq_string(charlist(), Quotes :: pos_integer(), line()) -> {ok, charlist(), Rest :: charlist(), line()} | scan_error().
scan_tq_string([$" | T], N, Line) ->
    scan_tq_string(T, N + 1, Line);
scan_tq_string(T, N, Line) ->
    {T2, Line2} = skip_ws_to_nl(T, Line),
    scan_tq_lines(T2, N, Line2, [], []).

-spec skip_ws_to_nl(charlist(), line()) -> {charlist(), line()}.
skip_ws_to_nl([C | T], Line) when C in [$\s, $\t] ->
    skip_ws_to_nl(T, Line);
skip_ws_to_nl([$\r, $\n | T], Line) -> {T, Line + 1};
skip_ws_to_nl([$\n | T], Line) -> {T, Line + 1};
skip_ws_to_nl(T, Line) -> {T, Line}.

-spec scan_tq_lines(charlist(), Quotes :: pos_integer(), line(), Current :: charlist(), Lines :: [charlist()]) -> {ok, charlist(), Rest :: charlist(), line()} | scan_error().
scan_tq_lines([], _N, Line, _Cur, _Lines) ->
    {error, {lex, Line, unterminated_triple_quoted}};
scan_tq_lines([$\r, $\n | T], N, Line, Cur, Lines) ->
    scan_tq_lines(T, N, Line + 1, [], [Cur.reverse() | Lines]);
scan_tq_lines([$\n | T], N, Line, Cur, Lines) ->
    scan_tq_lines(T, N, Line + 1, [], [Cur.reverse() | Lines]);
scan_tq_lines([C | T] = All, N, Line, Cur, Lines) ->
    case check_tq_close(All, N, Cur) of
        {closed, Indent, Rest} ->
            RawLines = Lines.reverse(),
            Stripped = [strip_indent(L, Indent) || L <- RawLines],
            Joined = join_lines(Stripped),
            {ok, Joined, Rest, Line};
        no ->
            scan_tq_lines(T, N, Line, [C | Cur], Lines)
    end.

-spec check_tq_close(charlist(), Quotes :: pos_integer(), Current :: charlist()) -> {closed, Indent :: non_neg_integer(), Rest :: charlist()} | no.
check_tq_close(All, N, Cur) ->
    case all_ws(Cur) of
        true ->
            case take_n_quotes(All, N) of
                {ok, Rest} -> {closed, length(Cur), Rest};
                no -> no
            end;
        false -> no
    end.

-spec all_ws(charlist()) -> boolean().
all_ws([]) -> true;
all_ws([C | T]) when C in [$\s, $\t] -> all_ws(T);
all_ws(_) -> false.

-spec take_n_quotes(charlist(), non_neg_integer()) -> {ok, Rest :: charlist()} | no.
take_n_quotes(Rest, 0) -> {ok, Rest};
take_n_quotes([$" | T], N) when N > 0 -> take_n_quotes(T, N - 1);
take_n_quotes(_, _) -> no.

-spec strip_indent(charlist(), non_neg_integer()) -> charlist().
strip_indent([], _) -> [];
strip_indent(L, 0) -> L;
strip_indent([C | T], N) when C in [$\s, $\t] -> strip_indent(T, N - 1);
strip_indent(L, _) -> L.

-spec join_lines([charlist()]) -> charlist().
join_lines([]) -> [];
join_lines([L]) -> L;
join_lines([H | T]) -> H ++ [$\n | join_lines(T)].

%% Sigils (EEP-66): ~"...", ~b"...", ~B"...", ~s"...", ~S"..."
-spec scan_sigil(charlist(), line()) -> {ok, token(), Rest :: charlist(), line()} | scan_error().
scan_sigil(T, Line) ->
    {Type, Rest1} = case T of
        [$b | R] -> {bin_esc, R};
        [$B | R] -> {bin_raw, R};
        [$s | R] -> {str_esc, R};
        [$S | R] -> {str_raw, R};
        _ -> {bin_esc, T}
    end,
    case Rest1 of
        [$", $", $" | R2] ->
            case scan_tq_string(R2, 3, Line) of
                {ok, Str, Rest2, Line2} ->
                    make_sigil_tok(Type, Str, Line, Rest2, Line2);
                Err -> Err
            end;
        [Delim | R2] ->
            EndDelim = sigil_close(Delim),
            Res = case Type of
                bin_raw -> scan_raw_string(R2, EndDelim, Line, []);
                str_raw -> scan_raw_string(R2, EndDelim, Line, []);
                _ -> scan_string(R2, EndDelim, Line, [])
            end,
            case Res of
                {ok, Str, Rest2, Line2} ->
                    make_sigil_tok(Type, Str, Line, Rest2, Line2);
                Err -> Err
            end;
        [] -> {error, {lex, Line, eof_in_sigil}}
    end.

-spec sigil_close(char()) -> char().
sigil_close($() -> $);
sigil_close($[) -> $];
sigil_close(${) -> $};
sigil_close($<) -> $>;
sigil_close(C) -> C.

-spec make_sigil_tok(Kind :: atom(), charlist(), line(), Rest :: charlist(), line()) -> {ok, token(), Rest :: charlist(), line()}.
make_sigil_tok(str_esc, Str, Line, Rest, Line2) -> {ok, {str, Line, Str}, Rest, Line2};
make_sigil_tok(str_raw, Str, Line, Rest, Line2) -> {ok, {str, Line, Str}, Rest, Line2};
make_sigil_tok(_, Str, Line, Rest, Line2) ->
    {ok, {bin_lit, Line, unicode:characters_to_binary(Str)}, Rest, Line2}.

%% Numbers: int, Base#Digits, float
-spec scan_number(charlist(), line()) -> {ok, token(), Rest :: charlist()} | scan_error().
scan_number(S, Line) ->
    {IntPart, Rest1} = take_digits(S, []),
    case Rest1 of
        [$# | Rest2] ->
            Base = list_to_integer(IntPart),
            {BaseDigits, Rest3} = take_base_digits(Rest2, Base, []),
            case BaseDigits of
                [] -> {error, {lex, Line, bad_based_int}};
                _ ->
                    case Rest3 of
                        [$., C | Rest4] ->
                            case is_base_digit(C, Base) of
                                true ->
                                    {FracDigits, Rest5} = take_base_digits([C | Rest4], Base, []),
                                    {Exp, Rest6} = take_based_exp(Rest5),
                                    IntVal = list_to_integer(BaseDigits, Base),
                                    FracVal = list_to_integer(FracDigits, Base),
                                    FVal = (IntVal + FracVal / math:pow(Base, length(FracDigits))) * math:pow(Base, Exp),
                                    {ok, {float, Line, FVal}, Rest6};
                                false ->
                                    {ok, {int, Line, list_to_integer(BaseDigits, Base)}, Rest3}
                            end;
                        _ ->
                            {ok, {int, Line, list_to_integer(BaseDigits, Base)}, Rest3}
                    end
            end;
        [$., C | Rest2] when C in $0..$9 ->
            {FracPart, Rest3} = take_digits([C | Rest2], []),
            {ExpPart, Rest4} = take_exponent(Rest3),
            FloatStr = IntPart ++ [$.] ++ FracPart ++ ExpPart,
            {ok, {float, Line, list_to_float(FloatStr)}, Rest4};
        _ ->
            {ok, {int, Line, list_to_integer(IntPart)}, Rest1}
    end.

-spec take_digits(charlist(), charlist()) -> {charlist(), Rest :: charlist()}.
take_digits([C | T], Acc) when C in $0..$9 ->
    take_digits(T, [C | Acc]);
take_digits([$_, C | T], Acc) when C in $0..$9 ->
    take_digits(T, [C | Acc]);
take_digits(Rest, Acc) ->
    {Acc.reverse(), Rest}.

-spec take_base_digits(charlist(), Base :: integer(), charlist()) -> {charlist(), Rest :: charlist()}.
take_base_digits([C | T], Base, Acc) ->
    case is_base_digit(C, Base) of
        true -> take_base_digits(T, Base, [C | Acc]);
        false ->
            case {C, T} of
                {$_, [C2 | T2]} ->
                    case is_base_digit(C2, Base) of
                        true -> take_base_digits(T2, Base, [C2 | Acc]);
                        false -> {Acc.reverse(), [C | T]}
                    end;
                _ -> {Acc.reverse(), [C | T]}
            end
    end;
take_base_digits([], _Base, Acc) ->
    {Acc.reverse(), []}.

-spec is_base_digit(char(), Base :: integer()) -> boolean().
is_base_digit(C, Base) when C in $0..$9 -> (C - $0) < Base;
is_base_digit(C, Base) when C in $a..$z -> (C - $a + 10) < Base;
is_base_digit(C, Base) when C in $A..$Z -> (C - $A + 10) < Base;
is_base_digit(_, _) -> false.

-spec take_exponent(charlist()) -> {charlist(), Rest :: charlist()}.
take_exponent([E | T]) when E in [$e, $E] ->
    {Sign, T2} = case T of
        [$+ | R] -> {[$+], R};
        [$- | R] -> {[$-], R};
        R -> {[], R}
    end,
    {Digs, Rest} = take_digits(T2, []),
    {[E | Sign] ++ Digs, Rest};
take_exponent(Rest) ->
    {[], Rest}.

-spec take_based_exp(charlist()) -> {integer(), Rest :: charlist()}.
take_based_exp([$#, E | T]) when E in [$e, $E] ->
    {Sign, T2} = case T of
        [$+ | R] -> {1, R};
        [$- | R] -> {-1, R};
        R -> {1, R}
    end,
    {Digs, Rest} = take_digits(T2, []),
    {Sign * list_to_integer(Digs), Rest};
take_based_exp(Rest) ->
    {0, Rest}.

%% ===================================================================
%% 2. Preprocessor (Macros, Includes, Conditionals)
%% ===================================================================

-spec preprocess(tokens(), file:filename(), Opts :: [compile_opt()]) -> {ok, [tokens()]} | pp_error().
preprocess(Tokens, File, Opts) ->
    Includes = [P || {i, P} <- Opts],
    PreDefs = init_macros(File, Opts),
    State = #{
        macros => PreDefs,
        file => File,
        includes => [filename:dirname(File) | Includes],
        cond_stack => [],
        module => undefined
    },
    RawForms = split_forms(Tokens, [], []),
    pp_forms(RawForms, State, []).

-spec init_macros(file:filename(), Opts :: [compile_opt()]) -> macros().
init_macros(File, Opts) ->
    OtpRel = try list_to_integer(erlang:system_info(otp_release)) catch _:_ -> 29 end,
    Base = #{
        {'FILE', none} => [{str, 1, File}],
        {'OTP_RELEASE', none} => [{int, 1, OtpRel}],
        {'MACHINE', none} => [{atom, 1, 'BEAM'}]
    },
    lists:foldl(fun
        ({d, Name}, M) -> M#{{Name, none} => [{atom, 1, true}]};
        ({d, Name, Val}, M) -> M#{{Name, none} => term_to_tokens(Val, 1)};
        (_, M) -> M
    end, Base, Opts).

-spec term_to_tokens(literal_val(), line()) -> tokens().
term_to_tokens(A, L) when is_atom(A) -> [{atom, L, A}];
term_to_tokens(N, L) when is_integer(N) -> [{int, L, N}];
term_to_tokens(F, L) when is_float(F) -> [{float, L, F}];
term_to_tokens(S, L) when is_list(S) -> [{str, L, S}];
term_to_tokens(_, L) -> [{atom, L, true}].

-spec split_forms(tokens(), Current :: tokens(), [tokens()]) -> [tokens()].
split_forms([{eof, _}], [], Acc) ->
    Acc.reverse();
split_forms([{eof, _}], Cur, Acc) ->
    lists:reverse([Cur.reverse() | Acc]);
split_forms([{dot, L} | T], Cur, Acc) ->
    split_forms(T, [], [lists:reverse([{dot, L} | Cur]) | Acc]);
split_forms([Tok | T], Cur, Acc) ->
    split_forms(T, [Tok | Cur], Acc);
split_forms([], [], Acc) ->
    Acc.reverse();
split_forms([], Cur, Acc) ->
    lists:reverse([Cur.reverse() | Acc]).

-spec is_active(pp()) -> boolean().
is_active(#{cond_stack := Stack}) ->
    Stack.all(({Active, _}) -> Active).

-spec pp_forms([tokens()], pp(), [tokens()]) -> {ok, [tokens()]} | pp_error().
pp_forms([], _St, Acc) ->
    {ok, Acc.reverse()};
pp_forms([Form | Rest], St, Acc) ->
    case Form of
        [{'-', _}, {atom, _, ifdef}, {'(', _}, NameTok, {')', _}, {dot, _}] ->
            Name = macro_name_tok(NameTok),
            Def = is_macro_defined(Name, St),
            Cur = is_active(St),
            St2 = St#{cond_stack => [{Cur andalso Def, Def} | St.cond_stack]},
            pp_forms(Rest, St2, Acc);
        [{'-', _}, {atom, _, ifndef}, {'(', _}, NameTok, {')', _}, {dot, _}] ->
            Name = macro_name_tok(NameTok),
            Def = not is_macro_defined(Name, St),
            Cur = is_active(St),
            St2 = St#{cond_stack => [{Cur andalso Def, Def} | St.cond_stack]},
            pp_forms(Rest, St2, Acc);
        [{'-', _}, {'if', _}, {'(', _} | CondRest] ->
            CondToks = strip_closing_paren_dot(CondRest),
            Cur = is_active(St),
            Val = case Cur of
                true -> eval_pp_cond(CondToks, St);
                false -> false
            end,
            St2 = St#{cond_stack => [{Cur andalso Val, Val} | St.cond_stack]},
            pp_forms(Rest, St2, Acc);
        [{'-', _}, {atom, _, elif}, {'(', _} | CondRest] ->
            [{_Act, Matched} | Tail] = St.cond_stack,
            ParentAct = Tail.all(({A, _}) -> A),
            CondToks = strip_closing_paren_dot(CondRest),
            Val = case ParentAct andalso (not Matched) of
                true -> eval_pp_cond(CondToks, St);
                false -> false
            end,
            St2 = St#{cond_stack => [{ParentAct andalso (not Matched) andalso Val, Matched orelse Val} | Tail]},
            pp_forms(Rest, St2, Acc);
        [{'-', _}, {'else', _}, {dot, _}] ->
            [{_Act, Matched} | Tail] = St.cond_stack,
            ParentAct = Tail.all(({A, _}) -> A),
            St2 = St#{cond_stack => [{ParentAct andalso (not Matched), true} | Tail]},
            pp_forms(Rest, St2, Acc);
        [{'-', _}, {atom, _, endif}, {dot, _}] ->
            [_ | Tail] = St.cond_stack,
            pp_forms(Rest, St#{cond_stack => Tail}, Acc);
        _ ->
            case is_active(St) of
                false -> pp_forms(Rest, St, Acc);
                true -> pp_active_form(Form, Rest, St, Acc)
            end
    end.

-spec pp_active_form(tokens(), Rest :: [tokens()], pp(), [tokens()]) -> {ok, [tokens()]} | pp_error().
pp_active_form([{'-', _}, {atom, _, define}, {'(', _} | BodyRest], Rest, St, Acc) ->
    BodyToks = strip_closing_paren_dot(BodyRest),
    case parse_define(BodyToks) of
        {ok, Key, Repl} ->
            Macros = St.macros,
            pp_forms(Rest, St#{macros => Macros#{Key => Repl}}, Acc);
        Err -> Err
    end;
pp_active_form([{'-', _}, {atom, _, undef}, {'(', _}, NameTok, {')', _}, {dot, _}], Rest, St, Acc) ->
    Name = macro_name_tok(NameTok),
    Macros = St.macros.filter(({N, _}, _) -> N !== Name),
    pp_forms(Rest, St#{macros => Macros}, Acc);
pp_active_form([{'-', _}, {atom, _, include}, {'(', _}, {str, L, IncFile}, {')', _}, {dot, _}], Rest, St, Acc) ->
    case find_include(IncFile, St.includes) of
        {ok, Path} -> pp_include(include, IncFile, Path, L, Rest, St, Acc);
        error -> {error, {include_not_found, L, IncFile}}
    end;
pp_active_form([{'-', _}, {atom, _, include_lib}, {'(', _}, {str, L, LibPath}, {')', _}, {dot, _}], Rest, St, Acc) ->
    case resolve_include_lib(LibPath, St.includes) of
        {ok, Path} -> pp_include(include_lib, LibPath, Path, L, Rest, St, Acc);
        error -> {error, {include_lib_not_found, L, LibPath}}
    end;
pp_active_form([{'-', _}, {atom, _, file}, {'(', _}, {str, _, NewFile}, {',', _}, {int, L, N}, {')', _}, {dot, _}] = Form, Rest, St, Acc) ->
    Macros = St.macros,
    pp_forms(renumber(Rest, N - L), St#{file => NewFile, macros => Macros#{{'FILE', none} => [{str, 1, NewFile}]}}, [Form | Acc]);
pp_active_form(Form, Rest, St, Acc) ->
    case expand_macros(Form, St) of
        {ok, ExpForm} ->
            St2 = maybe_update_module_macro(ExpForm, St),
            pp_forms(Rest, St2, [ExpForm | Acc]);
        Err -> Err
    end.

%% The forms of a header, between the -file of the header and the one of who includes it.
-spec pp_include(include | include_lib, file:filename(), file:filename(), line(), [tokens()], pp(), [tokens()]) -> {ok, [tokens()]} | {error, error_reason()}.
pp_include(Kind, Name, Path, L, Rest, St, Acc) ->
    maybe
        {ok, Bin} ?= file:read_file(Path),
        {ok, Toks} ?= scan(unicode:characters_to_list(Bin)),
        pp_forms([file_form(Path) | split_forms(Toks, [], [])] ++ [file_form(St.file) | Rest], St, Acc)
    else
        {error, R} when is_atom(R) -> {error, {Kind, L, Name, R}};
        Err -> Err
    end.

%% The lines after a -file count from its number, until the header ends (line 0: the -file of pp_include).
-spec renumber([tokens()], integer()) -> [tokens()].
renumber(Forms, 0) -> Forms;
renumber(Forms, By) ->
    {Own, Others} = lists:splitwith(fun([First | _]) -> element(2, First) > 0 end, Forms),
    [[setelement(2, T, max(1, element(2, T) + By)) || T <- Form] || Form <- Own] ++ Others.

-spec file_form(file:filename()) -> tokens().
file_form(File) -> [{'-', 0}, {atom, 0, file}, {'(', 0}, {str, 0, File}, {',', 0}, {int, 0, 0}, {')', 0}, {dot, 0}].

-spec maybe_update_module_macro(tokens(), pp()) -> pp().
maybe_update_module_macro([{'-', _}, {atom, _, module}, {'(', _}, {atom, L, Mod}, {')', _}, {dot, _}], St) ->
    Macros = St.macros,
    M2 = Macros#{{'MODULE', none} => [{atom, L, Mod}],
                 {'MODULE_STRING', none} => [{str, L, atom_to_list(Mod)}]},
    St#{module => Mod, macros => M2};
maybe_update_module_macro(_, St) -> St.

-spec macro_name_tok(token()) -> macro_name().
macro_name_tok({atom, _, A}) -> A;
macro_name_tok({var, _, V}) -> V;
macro_name_tok({Kw, _}) when is_atom(Kw) -> Kw.

-spec is_macro_defined(Name :: macro_name(), pp()) -> boolean().
is_macro_defined(Name, #{macros := Macros}) ->
    Macros.keys().any(({N, _}) -> N === Name).

-spec strip_closing_paren_dot(tokens()) -> tokens().
strip_closing_paren_dot(Toks) ->
    case Toks.reverse() of
        [{dot, _}, {')', _} | Rev] -> Rev.reverse();
        [{')', _} | Rev] -> Rev.reverse();
        _ -> Toks
    end.

-spec parse_define(tokens()) -> {ok, {Name :: macro_name(), none | arity()}, tokens() | {[atom()], tokens()}} | pp_error().
parse_define([NameTok, {',', _} | Repl]) ->
    {ok, {macro_name_tok(NameTok), none}, Repl};
parse_define([NameTok, {'(', _} | Rest]) ->
    {Params, Rest2} = take_macro_params(Rest, []),
    case Rest2 of
        [{',', _} | Repl] ->
            {ok, {macro_name_tok(NameTok), length(Params)}, {Params, Repl}};
        _ -> {error, {pp, bad_define}}
    end;
parse_define(_) ->
    {error, {pp, bad_define}}.

-spec take_macro_params(tokens(), [atom()]) -> {[atom()], Rest :: tokens()}.
take_macro_params([{')', _} | Rest], Acc) ->
    {Acc.reverse(), Rest};
take_macro_params([{var, _, V}, {',', _} | Rest], Acc) ->
    take_macro_params(Rest, [V | Acc]);
take_macro_params([{var, _, V}, {')', _} | Rest], Acc) ->
    {lists:reverse([V | Acc]), Rest}.

-spec find_include(file:filename(), [file:filename()]) -> {ok, file:filename()} | error.
find_include(File, []) ->
    case filelib:is_regular(File) of
        true -> {ok, File};
        false -> error
    end;
find_include(File, [Dir | Rest]) ->
    Path = case Dir === [$.] orelse Dir === "." of
        true -> File;
        false -> filename:join(Dir, File)
    end,
    case filelib:is_regular(Path) of
        true -> {ok, Path};
        false -> find_include(File, Rest)
    end.

-spec resolve_include_lib(file:filename(), [file:filename()]) -> {ok, file:filename()} | error.
resolve_include_lib(LibPath, Includes) ->
    case string:split(LibPath, "/") of
        [AppStr, RelPath] ->
            case code:lib_dir(list_to_atom(AppStr)) of
                {error, _} -> find_include(LibPath, Includes);
                AppDir ->
                    Full = filename:join(AppDir, RelPath),
                    case filelib:is_regular(Full) of
                        true -> {ok, Full};
                        false -> find_include(LibPath, Includes)
                    end
            end;
        _ -> find_include(LibPath, Includes)
    end.

-spec expand_macros(tokens(), pp()) -> {ok, tokens()} | pp_error().
expand_macros(Toks, St) ->
    expand_toks(Toks, St, detect_func_info(Toks), 0, []).

-spec detect_func_info(tokens()) -> fa() | undefined.
detect_func_info([{atom, _, Name}, {'(', _} | Rest]) ->
    case count_call_arity(Rest) of
        {ok, Arity} -> {Name, Arity};
        error -> undefined
    end;
detect_func_info(_) -> undefined.

-spec count_call_arity(tokens()) -> {ok, arity()} | error.
count_call_arity([{')', _} | _]) -> {ok, 0};
count_call_arity(Toks) -> count_call_arity(Toks, 0, 1).

-spec count_call_arity(tokens(), Depth :: non_neg_integer(), pos_integer()) -> {ok, arity()} | error.
count_call_arity([], _, _) -> error;
count_call_arity([{')', _} | _], 0, N) -> {ok, N};
count_call_arity([{',', _} | T], 0, N) -> count_call_arity(T, 0, N + 1);
count_call_arity([{Open, _} | T], D, N) when Open in ['(', '[', '{', '<<'] ->
    count_call_arity(T, D + 1, N);
count_call_arity([{Close, _} | T], D, N)
  when (Close === ')' orelse Close === ']' orelse Close === '}' orelse Close === '>>'), D > 0 ->
    count_call_arity(T, D - 1, N);
count_call_arity([_ | T], D, N) ->
    count_call_arity(T, D, N).

-spec expand_toks(tokens(), pp(), Function :: undefined | fa(), Depth :: non_neg_integer(), tokens()) -> {ok, tokens()} | pp_error().
expand_toks([], _St, _FnInfo, _Depth, Acc) ->
    {ok, Acc.reverse()};
expand_toks([{'?', L}, NameTok | _], _, _, Depth, _) when Depth > 200 ->
    {error, {pp, L, {circular_macro, macro_name_tok(NameTok)}}};
expand_toks([{'?', L}, NameTok | Rest], St, FnInfo, Depth, Acc) ->
    Name = macro_name_tok(NameTok),
    case Name of
        'LINE' ->
            expand_toks(Rest, St, FnInfo, Depth, [{int, L, L} | Acc]);
        'FUNCTION_NAME' ->
            FName = case FnInfo of {F, _} -> F; undefined -> undefined end,
            expand_toks(Rest, St, FnInfo, Depth, [{atom, L, FName} | Acc]);
        'FUNCTION_ARITY' ->
            FAr = case FnInfo of {_, A} -> A; undefined -> 0 end,
            expand_toks(Rest, St, FnInfo, Depth, [{int, L, FAr} | Acc]);
        _ ->
            Macros = St.macros,
            case Rest of
                [{'(', _} | ArgRest] ->
                    case take_macro_args(ArgRest) of
                        {ok, Args, After} ->
                            Arity = length(Args),
                            case maps:find({Name, Arity}, Macros) of
                                {ok, {Params, Body}} ->
                                    Subst = subst_macro(Body, Params.zip(Args).to_map(), L),
                                    case expand_toks(Subst, St, FnInfo, Depth + 1, []) of
                                        {ok, Exp} -> expand_toks(After, St, FnInfo, Depth, Exp.reverse() ++ Acc);
                                        Err -> Err
                                    end;
                                error ->
                                    %% Maybe 0-arg macro followed by '('
                                    case maps:find({Name, none}, Macros) of
                                        {ok, Body} ->
                                            Body2 = reline_toks(Body, L),
                                            case expand_toks(Body2, St, FnInfo, Depth + 1, []) of
                                                {ok, Exp} -> expand_toks(Rest, St, FnInfo, Depth, Exp.reverse() ++ Acc);
                                                Err -> Err
                                            end;
                                        error -> {error, {pp, L, {undefined_macro, Name, Arity}}}
                                    end
                            end;
                        error -> {error, {pp, L, {bad_macro_call, Name}}}
                    end;
                _ ->
                    case maps:find({Name, none}, Macros) of
                        {ok, Body} ->
                            Body2 = reline_toks(Body, L),
                            case expand_toks(Body2, St, FnInfo, Depth + 1, []) of
                                {ok, Exp} -> expand_toks(Rest, St, FnInfo, Depth, Exp.reverse() ++ Acc);
                                Err -> Err
                            end;
                        error -> {error, {pp, L, {undefined_macro, Name}}}
                    end
            end
    end;
expand_toks([Tok | Rest], St, FnInfo, Depth, Acc) ->
    expand_toks(Rest, St, FnInfo, Depth, [Tok | Acc]).

-spec reline_toks(tokens(), line()) -> tokens().
reline_toks([], _L) -> [];
reline_toks([Tok | T], L) -> [setelement(2, Tok, L) | reline_toks(T, L)].

-spec take_macro_args(tokens()) -> {ok, [tokens()], Rest :: tokens()} | error.
take_macro_args([{')', _} | Rest]) ->
    {ok, [], Rest};
take_macro_args(Toks) ->
    take_macro_args(Toks, 0, [], []).

-spec take_macro_args(tokens(), Depth :: non_neg_integer(), Current :: tokens(), [tokens()]) -> {ok, [tokens()], Rest :: tokens()} | error.
take_macro_args([], _, _, _) -> error;
take_macro_args([{')', _} | Rest], 0, Cur, Acc) ->
    {ok, lists:reverse([Cur.reverse() | Acc]), Rest};
take_macro_args([{',', _} | Rest], 0, Cur, Acc) ->
    take_macro_args(Rest, 0, [], [Cur.reverse() | Acc]);
take_macro_args([{'fun', _} = Tok, {'(', _} = Tok2 | Rest], D, Cur, Acc) ->
    take_macro_args(Rest, D + 2, [Tok2, Tok | Cur], Acc);
take_macro_args([{'fun', _} = Tok, {var, _, _} = V, {'(', _} = Tok2 | Rest], D, Cur, Acc) ->
    take_macro_args(Rest, D + 2, [Tok2, V, Tok | Cur], Acc);
take_macro_args([{Open, _} = Tok | Rest], D, Cur, Acc)
  when Open in ['(', '[', '{', '<<', 'begin', 'case', 'if', 'try', 'receive', 'maybe'] ->
    take_macro_args(Rest, D + 1, [Tok | Cur], Acc);
take_macro_args([{Close, _} = Tok | Rest], D, Cur, Acc)
  when (Close === ')' orelse Close === ']' orelse Close === '}' orelse Close === '>>' orelse Close === 'end'), D > 0 ->
    take_macro_args(Rest, D - 1, [Tok | Cur], Acc);
take_macro_args([Tok | Rest], D, Cur, Acc) ->
    take_macro_args(Rest, D, [Tok | Cur], Acc).

-spec subst_macro(tokens(), #{atom() => tokens()}, line()) -> tokens().
subst_macro([], _Map, _L) -> [];
subst_macro([{'??', _}, {var, _, V} | T], Map, L) ->
    case maps:find(V, Map) of
        {ok, ArgToks} ->
            [{str, L, tokens_to_string(ArgToks)} | subst_macro(T, Map, L)];
        error ->
            [{'??', L}, {var, L, V} | subst_macro(T, Map, L)]
    end;
subst_macro([{var, _, V} | T], Map, L) ->
    case maps:find(V, Map) of
        {ok, ArgToks} -> reline_toks(ArgToks, L) ++ subst_macro(T, Map, L);
        error -> [{var, L, V} | subst_macro(T, Map, L)]
    end;
subst_macro([Tok | T], Map, L) ->
    [setelement(2, Tok, L) | subst_macro(T, Map, L)].

-spec tokens_to_string(tokens()) -> charlist().
tokens_to_string(Toks) ->
    unicode:characters_to_list(lists:join(" ", [tok_str(T) || T <- Toks])).

-spec tok_str(token()) -> charlist().
tok_str({atom, _, A}) -> atom_to_list(A);
tok_str({var, _, V}) -> atom_to_list(V);
tok_str({int, _, N}) -> integer_to_list(N);
tok_str({float, _, F}) -> float_to_list(F);
tok_str({str, _, S}) -> [$"] ++ S ++ [$"];
tok_str({Sym, _}) -> atom_to_list(Sym).

-spec eval_pp_cond(tokens(), pp()) -> boolean().
eval_pp_cond(Toks, St) ->
    case expand_macros(Toks, St) of
        {ok, Exp} ->
            try
                {Expr, _} = parse_expr(Exp),
                eval_const_guard(Expr, St) === true
            catch _:_ -> false
            end;
        _ -> false
    end.

-spec eval_const_guard(expr(), pp()) -> literal_val().
eval_const_guard({atom, _, A}, _) -> A;
eval_const_guard({int, _, N}, _) -> N;
eval_const_guard({float, _, F}, _) -> F;
eval_const_guard({str, _, S}, _) -> S;
eval_const_guard({unop, _, 'not', E}, St) -> not eval_const_guard(E, St);
eval_const_guard({unop, _, '-', E}, St) -> -eval_const_guard(E, St);
eval_const_guard({unop, _, '+', E}, St) -> +eval_const_guard(E, St);
eval_const_guard({binop, _, 'andalso', A, B}, St) ->
    eval_const_guard(A, St) andalso eval_const_guard(B, St);
eval_const_guard({binop, _, 'orelse', A, B}, St) ->
    eval_const_guard(A, St) orelse eval_const_guard(B, St);
eval_const_guard({binop, _, 'and', A, B}, St) ->
    eval_const_guard(A, St) and eval_const_guard(B, St);
eval_const_guard({binop, _, 'or', A, B}, St) ->
    eval_const_guard(A, St) or eval_const_guard(B, St);
eval_const_guard({binop, _, Op, A, B}, St) ->
    erlang:Op(eval_const_guard(A, St), eval_const_guard(B, St));
eval_const_guard({call, _, {local, defined}, [{var, _, Name}]}, St) ->
    is_macro_defined(Name, St);
eval_const_guard({call, _, {local, defined}, [{atom, _, Name}]}, St) ->
    is_macro_defined(Name, St);
eval_const_guard(_, _) -> false.

%% ===================================================================
%% 3. Parser (Recursive Descent + Pratt Expression Parser)
%% ===================================================================

-spec parse_module([tokens()], file:filename(), Opts :: [compile_opt()]) -> parsed().
parse_module(Forms, File, Opts) ->
    Mod0 = #{
        file => File,
        module => undefined,
        exports => [],
        imports => [],
        records => #{},
        native_records => [],
        export_records => [],
        attrs => [],
        raw_attrs => [],
        compile_opts => Opts,
        on_load => undefined,
        nifs => [],
        unsafe => [],
        functions => []
    },
    try
        Mod1 = Forms.fold(Mod0, fun parse_form/2),
        Mod2 = finalize_module(Mod1),
        Mod3 = apply_parse_transforms(Mod2, Opts),
        {ok, Mod3}
    catch
        throw:{parse_error, Err} -> {error, Err}
    end.

%% Notes the file of a function that is not of the file of the module.
-spec of_file(atom(), arity(), module_ast()) -> module_ast().
of_file(Name, Arity, #{now := Now, file := File} = Mod) when Now =/= File -> Mod#{files => (maps:get(files, Mod, #{}))#{{Name, Arity} => Now}};
of_file(_, _, Mod) -> Mod.

-spec finalize_module(module_ast()) -> module_ast().
finalize_module(Mod0) ->
    Mod = add_behaviour_info(Mod0),
    ExpRecs = Mod.export_records,
    NRecs = [{N, N in ExpRecs, Fs}
             || {N, _, Fs} <- Mod.native_records.reverse()],
    Mod#{
        exports => Mod.exports.reverse(),
        imports => Mod.imports.reverse(),
        native_records => NRecs,
        attrs => Mod.attrs.reverse(),
        raw_attrs => Mod.raw_attrs.reverse(),
        functions => Mod.functions.reverse()
    }.

%% The compiler generates this API for behaviours that declare callbacks.
-spec add_behaviour_info(module_ast()) -> module_ast().
add_behaviour_info(#{callbacks := Callbacks} = Mod) ->
    Optional = maps:get(optional_callbacks, Mod, []),
    Clauses = [{clause, 0, [{atom, 0, Key}], [],
                [build_cons_list([{tuple, 0, [{atom, 0, F}, {int, 0, A}]} || {F,A} <- FAs],
                                 {nil, 0}, 0)]}
               || {Key, FAs} <- [{callbacks, Callbacks.reverse()}, {optional_callbacks, Optional}]],
    Mod#{functions => [{func, 0, behaviour_info, 1, Clauses} | Mod.functions],
         exports => [{behaviour_info, 1} | Mod.exports]};
add_behaviour_info(Mod) -> Mod.

%% Count only commas at the outer level of the callback's argument types.
-spec callback_arity(tokens(), Depth :: non_neg_integer(), arity()) -> arity().
callback_arity([{')', _} | _], 0, N) -> N;
callback_arity([{',', _} | T], 0, N) -> callback_arity(T, 0, N + 1);
callback_arity([{K, _} | T], D, N) when K in ['(', '{', '[', '<<'] ->
    callback_arity(T, D + 1, N);
callback_arity([{K, _} | T], D, N) when K in [')', '}', ']', '>>'] ->
    callback_arity(T, D - 1, N);
callback_arity([_ | T], D, N) -> callback_arity(T, D, N);
callback_arity([], _, _) -> parse_error(0, bad_callback).

-spec parse_error(line(), Reason :: error_reason()) -> no_return().
parse_error(L, Reason) ->
    throw({parse_error, {parse, L, Reason}}).

-spec parse_form(tokens(), module_ast()) -> module_ast().
parse_form([], Mod) -> Mod;
%% Module attributes
parse_form([{'-', _}, {atom, _, module}, {'(', _}, {atom, _, Name}, {')', _}, {dot, _}], Mod) ->
    Mod#{module => Name};
parse_form([{'-', _}, {atom, _, export}, {'(', _} | Rest], Mod) ->
    {FAs, _} = parse_fa_list(Rest),
    Mod#{exports => FAs.reverse() ++ Mod.exports};
parse_form([{'-', _}, {atom, _, import}, {'(', _}, {atom, _, FromMod}, {',', _} | Rest], Mod) ->
    {FAs, _} = parse_fa_list(Rest),
    Mod#{imports => [{FromMod, FAs} | Mod.imports]};
parse_form([{'-', _}, {atom, _, compile}, {'(', _} | Rest], Mod) ->
    {Expr, _} = parse_expr(Rest),
    Val = ast_to_term(Expr),
    COpts = is_list(Val) ? Val : [Val],
    Mod#{compile_opts => Mod.compile_opts ++ COpts};
parse_form([{'-', _}, {atom, _, on_load}, {'(', _}, {atom, _, F}, {'/', _}, {int, _, 0}, {')', _}, {dot, _}], Mod) ->
    Mod#{on_load => {F, 0}};
parse_form([{'-', _}, {atom, _, nifs}, {'(', _} | Rest], Mod) ->
    {FAs, _} = parse_fa_list(Rest),
    Mod#{nifs => Mod.nifs ++ FAs};
parse_form([{'-', _}, {atom, _, unsafe}, {'(', _} | Rest], Mod) ->
    {Expr, _} = parse_expr(Rest),
    FAs = ast_to_term(Expr),
    Mod#{unsafe => Mod.unsafe ++ FAs};
parse_form([{'-', _}, {atom, _, callback}, {atom, _, F}, {'(', _} | Rest], Mod) ->
    A = case Rest of [{')', _} | _] -> 0; _ -> callback_arity(Rest, 0, 1) end,
    Mod#{callbacks => [{F, A} | maps:get(callbacks, Mod, [])]};
parse_form([{'-', _}, {atom, _, optional_callbacks}, {'(', _} | Rest], Mod) ->
    {FAs, _} = parse_fa_list(Rest),
    Mod#{optional_callbacks => maps:get(optional_callbacks, Mod, []) ++ FAs};
%% OTP 29 Native Record: -record #name{f1 = def1, f2}.
parse_form([{'-', _}, {atom, _, record}, {'#', _}, {atom, _, Name}, {'{', _} | Rest], Mod) ->
    {Fields, _} = parse_record_fields(Rest, []),
    NRecs = Mod.native_records,
    Mod#{native_records => [{Name, false, Fields} | NRecs]};
parse_form([{'-', _}, {atom, _, export_record}, {'(', _} | Rest], Mod) ->
    {Expr, _} = parse_expr(Rest),
    Names = ast_to_term(Expr),
    Mod#{export_records => Mod.export_records ++ Names};
%% Traditional Record: -record(name, {f1 = def1, f2}).
parse_form([{'-', _}, {atom, _, record}, {'(', _}, {atom, _, Name}, {',', _}, {'{', _} | Rest], Mod) ->
    {Fields, _} = parse_record_fields(Rest, []),
    Recs = Mod.records,
    Mod#{records => Recs#{Name => Fields}};
%% Type/Spec/Callback/Doc attributes (ignore syntax details, valid Erlang 29)
parse_form([{'-', _}, {atom, _, Attr} | _], Mod)
  when Attr in [type, opaque, nominal, spec, callback, optional_callbacks, export_type, dialyzer, doc, moduledoc, feature, deprecated, removed, nowarn_unused_function] ->
    Mod;
parse_form([{'-', _}, {atom, _, file}, {'(', _}, {str, _, File} | _], Mod) -> Mod#{now => File};
%% Generic attribute -attr(Term).
parse_form([{'-', _}, {atom, _, Attr}, {'(', _} | Rest], Mod) ->
    {Expr, _} = parse_expr(Rest),
    add_attribute(Attr, ast_to_term(Expr), Mod);
%% Function definition
parse_form([{atom, L, Name} | _] = Toks, Mod) ->
    {Clauses, Arity} = parse_func_clauses(Toks, Name, none, []),
    Fns = Mod.functions,
    of_file(Name, Arity, Mod#{functions => [{func, L, Name, Arity, Clauses} | Fns]});
parse_form([Tok | _], _Mod) ->
    parse_error(element(2, Tok), {unexpected_form_start, Tok}).

-spec parse_fa_list(tokens()) -> {[fa()], Rest :: tokens()}.
parse_fa_list([{'[', _} | Rest]) ->
    parse_fa_elems(Rest, []).

-spec parse_fa_elems(tokens(), [fa()]) -> {[fa()], Rest :: tokens()}.
parse_fa_elems([{']', _} | Rest], Acc) ->
    {Acc.reverse(), Rest};
parse_fa_elems([{atom, _, F}, {'/', _}, {int, _, A}, {',', _} | Rest], Acc) ->
    parse_fa_elems(Rest, [{F, A} | Acc]);
parse_fa_elems([{atom, _, F}, {'/', _}, {int, _, A}, {']', _} | Rest], Acc) ->
    {lists:reverse([{F, A} | Acc]), Rest};
parse_fa_elems([Tok | _], _) ->
    parse_error(element(2, Tok), {bad_fa_list, Tok}).

-spec parse_record_fields(tokens(), field_defs()) -> {field_defs(), Rest :: tokens()}.
parse_record_fields([{'}', _} | Rest], Acc) ->
    {Acc.reverse(), Rest};
parse_record_fields([{atom, L, Field} | Rest], Acc) ->
    {Def, Rest2} = case Rest of
        [{'=', _} | R1] ->
            {E, R2} = parse_expr(R1),
            {E, skip_type_ann(R2)};
        [{'::', _} | R1] ->
            {none, skip_type_ann([{'::', L} | R1])};
        _ ->
            {none, Rest}
    end,
    case Rest2 of
        [{',', _} | R3] -> parse_record_fields(R3, [{Field, Def} | Acc]);
        [{'}', _} | R3] -> {lists:reverse([{Field, Def} | Acc]), R3};
        [Tok | _] -> parse_error(element(2, Tok), {bad_record_field, Tok})
    end;
parse_record_fields([Tok | _], _) ->
    parse_error(element(2, Tok), {expected_record_field, Tok}).

-spec skip_type_ann(tokens()) -> tokens().
skip_type_ann([{'::', _} | Rest]) ->
    skip_type_tokens(Rest, 0);
skip_type_ann(Rest) -> Rest.

-spec skip_type_tokens(tokens(), Depth :: non_neg_integer()) -> tokens().
skip_type_tokens([{',', _} | _] = R, 0) -> R;
skip_type_tokens([{'}', _} | _] = R, 0) -> R;
skip_type_tokens([{Open, _} | T], D) when Open in ['(', '[', '{', '<<'] ->
    skip_type_tokens(T, D + 1);
skip_type_tokens([{Close, _} | T], D)
  when (Close === ')' orelse Close === ']' orelse Close === '}' orelse Close === '>>'), D > 0 ->
    skip_type_tokens(T, D - 1);
skip_type_tokens([_ | T], D) ->
    skip_type_tokens(T, D);
skip_type_tokens([], _) -> [].

%% Function clauses: name(P1, P2) [when G] -> Body ; name(...) -> ... .
-spec parse_func_clauses(tokens(), Name :: atom(), Arity :: none | arity(), [clause()]) -> {[clause()], arity()}.
parse_func_clauses([{atom, L, Name}, {'(', _} | Rest], Name, Arity0, Acc) ->
    {Pats, Rest1} = parse_paren_exprs(Rest),
    Arity = length(Pats),
    case Arity0 of
        none -> ok;
        Arity -> ok;
        _ -> parse_error(L, {arity_mismatch, Name, Arity0, Arity})
    end,
    {Guards, Rest2} = parse_opt_guards(Rest1),
    Rest3 = expect('->', Rest2),
    {Body, Rest4} = parse_expr_seq(Rest3),
    Clause = {clause, L, Pats, Guards, Body},
    case Rest4 of
        [{';', _} | Rest5] -> parse_func_clauses(Rest5, Name, Arity, [Clause | Acc]);
        [{dot, _}] -> {lists:reverse([Clause | Acc]), Arity};
        [Tok | _] -> parse_error(element(2, Tok), {expected_semi_or_dot, Tok})
    end;
parse_func_clauses([Tok | _], Name, _, _) ->
    parse_error(element(2, Tok), {expected_clause_for, Name, Tok}).

-spec parse_paren_exprs(tokens()) -> {[expr()], Rest :: tokens()}.
parse_paren_exprs([{')', _} | Rest]) ->
    {[], Rest};
parse_paren_exprs(Toks) ->
    parse_comma_list(Toks, ')', []).

-spec parse_comma_list(tokens(), Close :: atom(), [expr()]) -> {[expr()], Rest :: tokens()}.
parse_comma_list(Toks, EndSym, Acc) ->
    {E, Rest} = parse_expr(Toks),
    case Rest of
        [{',', _} | Rest2] -> parse_comma_list(Rest2, EndSym, [E | Acc]);
        [{EndSym, _} | Rest2] -> {lists:reverse([E | Acc]), Rest2};
        [Tok | _] -> parse_error(element(2, Tok), {expected, EndSym, Tok})
    end.

-spec parse_opt_guards(tokens()) -> {guards(), Rest :: tokens()}.
parse_opt_guards([{'when', _} | Rest]) ->
    parse_guard_seq(Rest, []);
parse_opt_guards(Rest) ->
    {[], Rest}.

-spec parse_guard_seq(tokens(), guards()) -> {guards(), Rest :: tokens()}.
parse_guard_seq(Toks, Acc) ->
    {Conj, Rest} = parse_guard_conj(Toks, []),
    case Rest of
        [{';', _} | Rest2] -> parse_guard_seq(Rest2, [Conj | Acc]);
        _ -> {lists:reverse([Conj | Acc]), Rest}
    end.

-spec parse_guard_conj(tokens(), [expr()]) -> {[expr()], Rest :: tokens()}.
parse_guard_conj(Toks, Acc) ->
    {E, Rest} = parse_expr(Toks),
    case Rest of
        [{',', _} | Rest2] -> parse_guard_conj(Rest2, [E | Acc]);
        _ -> {lists:reverse([E | Acc]), Rest}
    end.

-spec parse_expr_seq(tokens()) -> {[expr()], Rest :: tokens()}.
parse_expr_seq(Toks) ->
    parse_expr_seq(Toks, []).

-spec parse_expr_seq(tokens(), [expr()]) -> {[expr()], Rest :: tokens()}.
parse_expr_seq(Toks, Acc) ->
    {E, Rest} = parse_expr(Toks),
    case Rest of
        [{',', _} | Rest2] -> parse_expr_seq(Rest2, [E | Acc]);
        _ -> {lists:reverse([E | Acc]), Rest}
    end.

-spec expect(Symbol :: atom(), tokens()) -> tokens().
expect(Sym, [{Sym, _} | Rest]) -> Rest;
expect(Sym, [Tok | _]) -> parse_error(element(2, Tok), {expected, Sym, got, Tok});
expect(Sym, []) -> parse_error(0, {expected, Sym, got, eof}).

%% ===================================================================
%% Expression Parser (Pratt Precedence Climbing)
%% Exact Erlang/OTP 29 operator precedence & associativity
%% ===================================================================
%% Precedence levels (lowest to highest):
%%   10: catch (prefix)
%%   20: =, !, ?= (right-assoc)
%%   30: orelse (left)
%%   40: andalso (left)
%%   50: == /= =< < >= > =:= =/= (non-assoc/left)
%%   60: ++ -- (right-assoc)
%%   70: + - bor bxor bsl bsr or xor (left)
%%   80: * / div rem band and (left)
%%   90: unary + - bnot not
%%  100: postfix: #rec{...}, #rec.field, (Args) [OTP 29 left-assoc!], : (remote)

-spec parse_expr(tokens()) -> {expr(), Rest :: tokens()}.
parse_expr(Toks) ->
    parse_prec(Toks, 10).

-spec parse_prec(tokens(), Lowest :: non_neg_integer()) -> {expr(), Rest :: tokens()}.
parse_prec([{'catch', L} | Rest], MinPrec) when MinPrec =< 20 ->
    {E, Rest2} = parse_prec(Rest, 10),
    {{catch_e, L, E}, Rest2};
parse_prec(Toks, MinPrec) ->
    {LHS, Rest} = parse_prefix(Toks),
    parse_infix(LHS, Rest, MinPrec).

-spec parse_prefix(tokens()) -> {expr(), Rest :: tokens()}.
parse_prefix([{Op, L} | Rest]) when Op in ['+', '-', 'bnot', 'not'] ->
    {E, Rest2} = parse_prec(Rest, 90),
    {{unop, L, Op, E}, Rest2};
parse_prefix(Toks) ->
    {Atom, Rest} = parse_primary(Toks),
    parse_postfix(Atom, Rest).

-spec parse_infix(Left :: expr(), tokens(), Lowest :: non_neg_integer()) -> {expr(), Rest :: tokens()}.
parse_infix(LHS, [{Op, L} | Rest] = All, MinPrec) ->
    case infix_info(Op) of
        {Prec, Assoc} when Prec >= MinPrec ->
            NextMin = case Assoc of left -> Prec + 1; right -> Prec end,
            {RHS, Rest2} = parse_prec(Rest, NextMin),
            Node = case Op of
                '=' -> {match, L, LHS, RHS};
                '?=' -> {maybe_match, L, LHS, RHS};
                _ -> {binop, L, Op, LHS, RHS}
            end,
            parse_infix(Node, Rest2, MinPrec);
        _ ->
            {LHS, All}
    end;
parse_infix(LHS, Rest, _MinPrec) ->
    {LHS, Rest}.

-spec infix_info(atom()) -> {Precedence :: pos_integer(), left | right} | none.
infix_info('?=')      -> {18, right};
infix_info('=')       -> {20, right};
infix_info('!')       -> {20, right};
infix_info('orelse')  -> {30, left};
infix_info('andalso') -> {40, left};
infix_info('==')      -> {50, left};
infix_info('/=')      -> {50, left};
infix_info('=<')      -> {50, left};
infix_info('<')       -> {50, left};
infix_info('>=')      -> {50, left};
infix_info('>')       -> {50, left};
infix_info('=:=')     -> {50, left};
infix_info('=/=')     -> {50, left};
infix_info('++')      -> {60, right};
infix_info('--')      -> {60, right};
infix_info('+')       -> {70, left};
infix_info('-')       -> {70, left};
infix_info('bor')     -> {70, left};
infix_info('bxor')    -> {70, left};
infix_info('bsl')     -> {70, left};
infix_info('bsr')     -> {70, left};
infix_info('or')      -> {70, left};
infix_info('xor')     -> {70, left};
infix_info('*')       -> {80, left};
infix_info('/')       -> {80, left};
infix_info('div')     -> {80, left};
infix_info('rem')     -> {80, left};
infix_info('band')    -> {80, left};
infix_info('and')     -> {80, left};
infix_info(_)         -> none.

%% Postfix: M:F(Args), F(Args), f(X)(Y) (OTP 29!), M#{...}, R#r{...}, R#r.f
-spec parse_postfix(expr(), tokens()) -> {expr(), Rest :: tokens()}.
parse_postfix(LHS, [{':', L} | Rest] = All) ->
    case try_remote_call(Rest) of
        {ok, FunE, Args, Rest3} ->
            parse_postfix({call, L, {remote, LHS, FunE}, Args}, Rest3);
        no ->
            {LHS, All}
    end;
parse_postfix(LHS, [{'(', L} | Rest]) ->
    {Args, Rest1} = parse_paren_exprs(Rest),
    Callee = case LHS of
        {atom, _, F} -> {local, F};
        _ -> {expr, LHS}
    end,
    parse_postfix({call, L, Callee, Args}, Rest1);
parse_postfix(LHS, [{'#', L}, {'{', _} | Rest]) ->
    %% Map update: M#{k => v, k2 := v2}
    {Assocs, Rest1} = parse_map_fields(Rest, []),
    parse_postfix({map, L, LHS, Assocs}, Rest1);
parse_postfix(LHS, [{'#', L} | Rest]) ->
    %% Record update or field access: R#r{...}, R#m:r{...}, R#r.f, R#m:r.f, R#_{...}
    {ModOrLoc, Name, Rest1} = parse_rec_name(Rest, L),
    case Rest1 of
        [{'{', _} | Rest2] ->
            {Fields, Rest3} = parse_rec_expr_fields(Rest2, []),
            parse_postfix({rec_upd, L, LHS, ModOrLoc, Name, Fields}, Rest3);
        [{'.', _}, {atom, _, Field} | Rest2] ->
            parse_postfix({rec_get, L, LHS, ModOrLoc, Name, Field}, Rest2);
        [Tok | _] ->
            parse_error(element(2, Tok), {bad_record_postfix, Tok})
    end;
parse_postfix(LHS, Rest) ->
    {LHS, Rest}.

-spec try_remote_call(tokens()) -> {ok, expr(), Args :: [expr()], Rest :: tokens()} | no.
try_remote_call([{atom, L, F}, {'(', _} | Rest]) ->
    {Args, Rest2} = parse_paren_exprs(Rest),
    {ok, {atom, L, F}, Args, Rest2};
try_remote_call([{'[', L}, {']', _}, {'(', _} | Rest]) ->
    {Args, Rest2} = parse_paren_exprs(Rest),
    {ok, {nil, L}, Args, Rest2};
try_remote_call([{var, L, V}, {'(', _} | Rest]) ->
    {Args, Rest2} = parse_paren_exprs(Rest),
    {ok, {var, L, V}, Args, Rest2};
try_remote_call([{'(', _} | _] = Toks) ->
    try
        {FunE, Rest1} = parse_primary(Toks),
        case Rest1 of
            [{'(', _} | Rest2] ->
                {Args, Rest3} = parse_paren_exprs(Rest2),
                {ok, FunE, Args, Rest3};
            _ -> no
        end
    catch throw:{parse_error, _} -> no
    end;
try_remote_call(_) -> no.

-spec parse_rec_name(tokens(), line()) -> {record_module(), atom(), Rest :: tokens()}.
parse_rec_name([{atom, _, Mod}, {':', _}, {atom, _, Name} | Rest], _L) ->
    {{remote, Mod}, Name, Rest};
parse_rec_name([{atom, _, Name} | Rest], _L) ->
    {local, Name, Rest};
parse_rec_name([{var, _, '_'} | Rest], _L) ->
    {wildcard, '_', Rest};
parse_rec_name([Tok | _], L) ->
    parse_error(L, {expected_record_name, Tok}).

-spec parse_rec_expr_fields(tokens(), [{atom(), expr()}]) -> {[{atom(), expr()}], Rest :: tokens()}.
parse_rec_expr_fields([{'}', _} | Rest], Acc) ->
    {Acc.reverse(), Rest};
parse_rec_expr_fields([FieldTok, {'=', _} | Rest], Acc) ->
    Field = case FieldTok of
        {atom, _, F} -> F;
        {var, _, '_'} -> '_';
        _ -> parse_error(element(2, FieldTok), {bad_rec_field, FieldTok})
    end,
    {Val, Rest1} = parse_expr(Rest),
    case Rest1 of
        [{',', _} | Rest2] -> parse_rec_expr_fields(Rest2, [{Field, Val} | Acc]);
        [{'}', _} | Rest2] -> {lists:reverse([{Field, Val} | Acc]), Rest2};
        [Tok | _] -> parse_error(element(2, Tok), {expected_comma_or_rbrace, Tok})
    end;
parse_rec_expr_fields([Tok | _], _) ->
    parse_error(element(2, Tok), {bad_rec_expr_field, Tok}).

%% Primary expressions
-spec parse_primary(tokens()) -> {expr(), Rest :: tokens()}.
parse_primary([{int, L, N} | Rest]) -> {{int, L, N}, Rest};
parse_primary([{float, L, F} | Rest]) -> {{float, L, F}, Rest};
parse_primary([{atom, L, A} | Rest]) -> {{atom, L, A}, Rest};
parse_primary([{var, L, V} | Rest]) -> {{var, L, V}, Rest};
parse_primary([{bin_lit, L, B} | Rest]) -> {{bin_lit, L, B}, Rest};
parse_primary([{str, L, S} | Rest]) ->
    %% Adjacent string literal concatenation: "a" "b" -> "ab"
    {S2, Rest2} = concat_strings(Rest, S),
    {{str, L, S2}, Rest2};
parse_primary([{'(', _} | Rest]) ->
    {E, Rest1} = parse_expr(Rest),
    Rest2 = expect(')', Rest1),
    {E, Rest2};
parse_primary([{'{', L} | Rest]) ->
    case Rest of
        [{'}', _} | Rest1] -> {{tuple, L, []}, Rest1};
        _ ->
            {Elems, Rest1} = parse_comma_list(Rest, '}', []),
            {{tuple, L, Elems}, Rest1}
    end;
parse_primary([{'[', L} | Rest]) ->
    parse_list_or_comp(Rest, L);
parse_primary([{'<<', L} | Rest]) ->
    parse_bin_or_comp(Rest, L);
parse_primary([{'#', L}, {'{', _} | Rest]) ->
    parse_map_or_comp(Rest, L);
parse_primary([{'#', L} | Rest]) ->
    {ModOrLoc, Name, Rest1} = parse_rec_name(Rest, L),
    case Rest1 of
        [{'{', _} | Rest2] ->
            {Fields, Rest3} = parse_rec_expr_fields(Rest2, []),
            {{rec_make, L, ModOrLoc, Name, Fields}, Rest3};
        [{'.', _}, {atom, _, Field} | Rest2] ->
            {{rec_idx, L, Name, Field}, Rest2};
        [Tok | _] ->
            parse_error(element(2, Tok), {bad_record_expr, Tok})
    end;
parse_primary([{'begin', L} | Rest]) ->
    {Body, Rest1} = parse_expr_seq(Rest),
    Rest2 = expect('end', Rest1),
    {{block, L, Body}, Rest2};
parse_primary([{'case', L} | Rest]) ->
    {E, Rest1} = parse_expr(Rest),
    Rest2 = expect('of', Rest1),
    {Clauses, Rest3} = parse_case_clauses(Rest2, []),
    Rest4 = expect('end', Rest3),
    {{case_e, L, E, Clauses}, Rest4};
parse_primary([{'if', L} | Rest]) ->
    {Clauses, Rest1} = parse_if_clauses(Rest, []),
    Rest2 = expect('end', Rest1),
    {{if_e, L, Clauses}, Rest2};
parse_primary([{'receive', L} | Rest]) ->
    case Rest of
        [{'after', _} | Rest1] ->
            {TimeoutE, Rest2} = parse_expr(Rest1),
            Rest3 = expect('->', Rest2),
            {AfterBody, Rest4} = parse_expr_seq(Rest3),
            Rest5 = expect('end', Rest4),
            {{receive_e, L, [], {TimeoutE, AfterBody}}, Rest5};
        _ ->
            {Clauses, Rest1} = parse_case_clauses(Rest, []),
            case Rest1 of
                [{'after', _} | Rest2] ->
                    {TimeoutE, Rest3} = parse_expr(Rest2),
                    Rest4 = expect('->', Rest3),
                    {AfterBody, Rest5} = parse_expr_seq(Rest4),
                    Rest6 = expect('end', Rest5),
                    {{receive_e, L, Clauses, {TimeoutE, AfterBody}}, Rest6};
                _ ->
                    Rest2 = expect('end', Rest1),
                    {{receive_e, L, Clauses, none}, Rest2}
            end
    end;
parse_primary([{'try', L} | Rest]) ->
    {Body, Rest1} = parse_expr_seq(Rest),
    {OfClauses, Rest2} = case Rest1 of
        [{'of', _} | R1] -> parse_case_clauses(R1, []);
        _ -> {[], Rest1}
    end,
    {CatchClauses, Rest3} = case Rest2 of
        [{'catch', _} | R2] -> parse_catch_clauses(R2, []);
        _ -> {[], Rest2}
    end,
    {AfterBody, Rest4} = case Rest3 of
        [{'after', _} | R3] -> parse_expr_seq(R3);
        _ -> {[], Rest3}
    end,
    Rest5 = expect('end', Rest4),
    {{try_e, L, Body, OfClauses, CatchClauses, AfterBody}, Rest5};
parse_primary([{'maybe', L} | Rest]) ->
    {Body, Rest1} = parse_expr_seq(Rest),
    {ElseClauses, Rest2} = case Rest1 of
        [{'else', _} | R1] -> parse_case_clauses(R1, []);
        _ -> {[], Rest1}
    end,
    Rest3 = expect('end', Rest2),
    {{maybe_e, L, Body, ElseClauses}, Rest3};
parse_primary([{'fun', L} | Rest]) ->
    parse_fun(Rest, L);
parse_primary([Tok | _]) ->
    parse_error(element(2, Tok), {unexpected_token, Tok});
parse_primary([]) ->
    parse_error(0, unexpected_eof).

-spec concat_strings(tokens(), charlist()) -> {charlist(), Rest :: tokens()}.
concat_strings([{str, _, S2} | Rest], S) ->
    {S3, Rest1} = concat_strings(Rest, S2),
    {S ++ S3, Rest1};
concat_strings(Rest, S) ->
    {S, Rest}.

%% Lists and List Comprehensions (including OTP 29 multi-valued [E1, E2 || Qs])
-spec parse_list_or_comp(tokens(), line()) -> {expr(), Rest :: tokens()}.
parse_list_or_comp([{']', _} | Rest], L) ->
    {{nil, L}, Rest};
parse_list_or_comp(Toks, L) ->
    {First, Rest} = parse_expr(Toks),
    case Rest of
        [{'||', _} | QRest] ->
            {Quals, Rest2} = parse_comp_quals(QRest, ']'),
            {{comp, L, list, [First], Quals}, Rest2};
        [{']', _} | Rest2] ->
            {{cons, L, First, {nil, L}}, Rest2};
        [{'|', _} | TailRest] ->
            {Tail, Rest2} = parse_expr(TailRest),
            Rest3 = expect(']', Rest2),
            {{cons, L, First, Tail}, Rest3};
        [{',', _} | MoreRest] ->
            parse_list_more(MoreRest, L, [First]);
        [Tok | _] ->
            parse_error(element(2, Tok), {bad_list, Tok})
    end.

-spec parse_list_more(tokens(), line(), [expr()]) -> {expr(), Rest :: tokens()}.
parse_list_more(Toks, L, Acc) ->
    {E, Rest} = parse_expr(Toks),
    Acc2 = [E | Acc],
    case Rest of
        [{'||', _} | QRest] ->
            %% OTP 29 EEP-78 multi-valued list comprehension!
            {Quals, Rest2} = parse_comp_quals(QRest, ']'),
            {{comp, L, list, Acc2.reverse(), Quals}, Rest2};
        [{',', _} | Rest2] ->
            parse_list_more(Rest2, L, Acc2);
        [{'|', _} | TailRest] ->
            {Tail, Rest2} = parse_expr(TailRest),
            Rest3 = expect(']', Rest2),
            {build_cons_list(Acc2.reverse(), Tail, L), Rest3};
        [{']', _} | Rest2] ->
            {build_cons_list(Acc2.reverse(), {nil, L}, L), Rest2};
        [Tok | _] ->
            parse_error(element(2, Tok), {bad_list_elem, Tok})
    end.

-spec build_cons_list([expr()], Tail :: expr(), line()) -> expr().
build_cons_list([], Tail, _L) -> Tail;
build_cons_list([H | T], Tail, L) -> {cons, L, H, build_cons_list(T, Tail, L)}.

%% Maps and Map Comprehensions (including multi-valued #{K1 => V1, K2 => V2 || Qs})
-spec parse_map_or_comp(tokens(), line()) -> {expr(), Rest :: tokens()}.
parse_map_or_comp([{'}', _} | Rest], L) ->
    {{map, L, none, []}, Rest};
parse_map_or_comp(Toks, L) ->
    {K, Rest1} = parse_expr(Toks),
    {Op, Rest2} = case Rest1 of
        [{'=>', _} | R] -> {assoc, R};
        [{':=', _} | R] -> {exact, R};
        [Tok | _] -> parse_error(element(2, Tok), {expected_map_arrow, Tok})
    end,
    {V, Rest3} = parse_expr(Rest2),
    First = {Op, K, V},
    case Rest3 of
        [{'||', _} | QRest] ->
            {Quals, Rest4} = parse_comp_quals(QRest, '}'),
            {{comp, L, map, [First], Quals}, Rest4};
        [{'}', _} | Rest4] ->
            {{map, L, none, [First]}, Rest4};
        [{',', _} | Rest4] ->
            parse_map_or_comp_more(Rest4, L, [First]);
        [Tok2 | _] ->
            parse_error(element(2, Tok2), {bad_map, Tok2})
    end.

-spec parse_map_or_comp_more(tokens(), line(), [map_field()]) -> {expr(), Rest :: tokens()}.
parse_map_or_comp_more(Toks, L, Acc) ->
    {K, Rest1} = parse_expr(Toks),
    {Op, Rest2} = case Rest1 of
        [{'=>', _} | R] -> {assoc, R};
        [{':=', _} | R] -> {exact, R};
        [Tok | _] -> parse_error(element(2, Tok), {expected_map_arrow, Tok})
    end,
    {V, Rest3} = parse_expr(Rest2),
    Acc2 = [{Op, K, V} | Acc],
    case Rest3 of
        [{'||', _} | QRest] ->
            {Quals, Rest4} = parse_comp_quals(QRest, '}'),
            {{comp, L, map, Acc2.reverse(), Quals}, Rest4};
        [{',', _} | Rest4] ->
            parse_map_or_comp_more(Rest4, L, Acc2);
        [{'}', _} | Rest4] ->
            {{map, L, none, Acc2.reverse()}, Rest4};
        [Tok2 | _] ->
            parse_error(element(2, Tok2), {bad_map_more, Tok2})
    end.

-spec parse_map_fields(tokens(), [map_field()]) -> {[map_field()], Rest :: tokens()}.
parse_map_fields([{'}', _} | Rest], Acc) ->
    {Acc.reverse(), Rest};
parse_map_fields(Toks, Acc) ->
    {K, Rest1} = parse_expr(Toks),
    {Op, Rest2} = case Rest1 of
        [{'=>', _} | R] -> {assoc, R};
        [{':=', _} | R] -> {exact, R};
        [Tok | _] -> parse_error(element(2, Tok), {expected_map_arrow, Tok})
    end,
    {V, Rest3} = parse_expr(Rest2),
    case Rest3 of
        [{',', _} | Rest4] -> parse_map_fields(Rest4, [{Op, K, V} | Acc]);
        [{'}', _} | Rest4] -> {lists:reverse([{Op, K, V} | Acc]), Rest4};
        [Tok2 | _] -> parse_error(element(2, Tok2), {bad_map_field, Tok2})
    end.

%% Binaries / Bitstrings and Binary Comprehensions
-spec parse_bin_or_comp(tokens(), line()) -> {expr(), Rest :: tokens()}.
parse_bin_or_comp([{'>>', _} | Rest], L) ->
    {{bin, L, []}, Rest};
parse_bin_or_comp(Toks, L) ->
    %% Check if first expression is followed by '||' (binary comprehension)
    case try_parse_bin_comp(Toks, L) of
        {ok, Node, Rest} -> {Node, Rest};
        no ->
            {Elems, Rest} = parse_bin_elems(Toks, []),
            {{bin, L, Elems}, Rest}
    end.

-spec try_parse_bin_comp(tokens(), line()) -> {ok, expr(), Rest :: tokens()} | no.
try_parse_bin_comp(Toks, L) ->
    case has_top_level_comp_bar(Toks, 0) of
        true ->
            {Exprs, QRest} = parse_bin_comp_heads(Toks, []),
            {Quals, Rest} = parse_comp_quals(QRest, '>>'),
            {ok, {comp, L, bin, Exprs, Quals}, Rest};
        false -> no
    end.

-spec has_top_level_comp_bar(tokens(), Depth :: non_neg_integer()) -> boolean().
has_top_level_comp_bar([], _) -> false;
has_top_level_comp_bar([{'||', _} | _], 0) -> true;
has_top_level_comp_bar([{'>>', _} | _], 0) -> false;
has_top_level_comp_bar([{Open, _} | T], D) when Open in ['(', '[', '{', '<<'] ->
    has_top_level_comp_bar(T, D + 1);
has_top_level_comp_bar([{Close, _} | T], D)
  when (Close === ')' orelse Close === ']' orelse Close === '}' orelse Close === '>>'), D > 0 ->
    has_top_level_comp_bar(T, D - 1);
has_top_level_comp_bar([_ | T], D) ->
    has_top_level_comp_bar(T, D).

-spec parse_bin_comp_heads(tokens(), [expr()]) -> {[expr()], Rest :: tokens()}.
parse_bin_comp_heads(Toks, Acc) ->
    {E, Rest} = parse_expr(Toks),
    case Rest of
        [{'||', _} | QRest] -> {lists:reverse([E | Acc]), QRest};
        [{',', _} | More] -> parse_bin_comp_heads(More, [E | Acc]);
        [Tok | _] -> parse_error(element(2, Tok), {bad_bin_comp_head, Tok})
    end.

-spec parse_bin_elems(tokens(), [bin_elem()]) -> {[bin_elem()], Rest :: tokens()}.
parse_bin_elems(Toks, Acc) ->
    {Elem, Rest} = parse_bin_elem(Toks),
    case Rest of
        [{',', _} | Rest2] -> parse_bin_elems(Rest2, [Elem | Acc]);
        [{'>>', _} | Rest2] -> {lists:reverse([Elem | Acc]), Rest2};
        [Tok | _] -> parse_error(element(2, Tok), {bad_bin_elem, Tok})
    end.

-spec parse_bin_elem(tokens()) -> {bin_elem(), Rest :: tokens()}.
parse_bin_elem(Toks) ->
    L = element(2, hd(Toks)),
    {Val, Rest1} = parse_prec(Toks, 81), % stop before '/' and ':'
    %% Wait: allow full arithmetic expressions as binary element value except top-level '/'!
    %% Actually in Erlang, binary value can be any expr except '/' unless parenthesized,
    %% because '/' starts type specifiers. Let's parse_bin_val cleanly!
    {Val2, Rest2} = finish_bin_val(Val, Rest1),
    {Size, Rest3} = case Rest2 of
        [{':', _} | R1] -> parse_prec(R1, 90);
        _ -> {default, Rest2}
    end,
    {Types, Rest4} = case Rest3 of
        [{'/', _} | R2] -> parse_bin_types(R2, []);
        _ -> {default, Rest3}
    end,
    {{bin_elem, L, Val2, Size, Types}, Rest4}.

-spec finish_bin_val(expr(), tokens()) -> {expr(), Rest :: tokens()}.
finish_bin_val(LHS, [{Op, L} | Rest] = All) when Op !== '/' ->
    case infix_info(Op) of
        {Prec, Assoc} when Prec >= 20 ->
            NextMin = case Assoc of left -> Prec + 1; right -> Prec end,
            {RHS, Rest2} = parse_bin_val_prec(Rest, NextMin),
            Node = case Op of
                '=' -> {match, L, LHS, RHS};
                _ -> {binop, L, Op, LHS, RHS}
            end,
            finish_bin_val(Node, Rest2);
        _ -> {LHS, All}
    end;
finish_bin_val(LHS, Rest) -> {LHS, Rest}.

-spec parse_bin_val_prec(tokens(), Lowest :: non_neg_integer()) -> {expr(), Rest :: tokens()}.
parse_bin_val_prec(Toks, MinPrec) ->
    {LHS, Rest} = parse_prefix(Toks),
    parse_bin_val_infix(LHS, Rest, MinPrec).

-spec parse_bin_val_infix(Left :: expr(), tokens(), Lowest :: non_neg_integer()) -> {expr(), Rest :: tokens()}.
parse_bin_val_infix(LHS, [{Op, L} | Rest] = All, MinPrec) when Op !== '/' ->
    case infix_info(Op) of
        {Prec, Assoc} when Prec >= MinPrec ->
            NextMin = case Assoc of left -> Prec + 1; right -> Prec end,
            {RHS, Rest2} = parse_bin_val_prec(Rest, NextMin),
            Node = case Op of
                '=' -> {match, L, LHS, RHS};
                _ -> {binop, L, Op, LHS, RHS}
            end,
            parse_bin_val_infix(Node, Rest2, MinPrec);
        _ -> {LHS, All}
    end;
parse_bin_val_infix(LHS, Rest, _) -> {LHS, Rest}.

-spec parse_bin_types(tokens(), [atom() | {unit, pos_integer()}]) -> {[atom() | {unit, pos_integer()}], Rest :: tokens()}.
parse_bin_types([{atom, _, T}, {':', _}, {int, _, N} | Rest], Acc) ->
    parse_bin_types_more(Rest, [{T, N} | Acc]);
parse_bin_types([{atom, _, T} | Rest], Acc) ->
    parse_bin_types_more(Rest, [T | Acc]);
parse_bin_types([Tok | _], _) ->
    parse_error(element(2, Tok), {bad_bin_type, Tok}).

-spec parse_bin_types_more(tokens(), [atom() | {unit, pos_integer()}]) -> {[atom() | {unit, pos_integer()}], Rest :: tokens()}.
parse_bin_types_more([{'-', _} | Rest], Acc) ->
    parse_bin_types(Rest, Acc);
parse_bin_types_more(Rest, Acc) ->
    {Acc.reverse(), Rest}.

%% Comprehension qualifiers (including zip &&, strict <:- / <=:-, map K := V <- M, compr_assign P = E)
-spec parse_comp_quals(tokens(), Close :: atom()) -> {[qualifier()], Rest :: tokens()}.
parse_comp_quals(Toks, EndSym) ->
    parse_comp_quals(Toks, EndSym, []).

-spec parse_comp_quals(tokens(), Close :: atom(), [qualifier()]) -> {[qualifier()], Rest :: tokens()}.
parse_comp_quals(Toks, EndSym, Acc) ->
    {Q, Rest} = parse_comp_qual(Toks),
    case Rest of
        [{',', _} | Rest2] -> parse_comp_quals(Rest2, EndSym, [Q | Acc]);
        [{EndSym, _} | Rest2] -> {lists:reverse([Q | Acc]), Rest2};
        [Tok | _] -> parse_error(element(2, Tok), {bad_comp_qual, Tok})
    end.

-spec parse_comp_qual(tokens()) -> {qualifier(), Rest :: tokens()}.
parse_comp_qual(Toks) ->
    {Q1, Rest} = parse_single_qual(Toks),
    case Rest of
        [{'&&', _} | Rest2] ->
            {Qs, Rest3} = parse_zip_quals(Rest2, [Q1]),
            {{zip, Qs}, Rest3};
        _ -> {Q1, Rest}
    end.

-spec parse_zip_quals(tokens(), [qualifier()]) -> {[qualifier()], Rest :: tokens()}.
parse_zip_quals(Toks, Acc) ->
    {Q, Rest} = parse_single_qual(Toks),
    case Rest of
        [{'&&', _} | Rest2] -> parse_zip_quals(Rest2, [Q | Acc]);
        _ -> {lists:reverse([Q | Acc]), Rest}
    end.

-spec parse_single_qual(tokens()) -> {qualifier(), Rest :: tokens()}.
parse_single_qual(Toks) ->
    {E1, Rest} = parse_expr(Toks),
    case Rest of
        [{'<-', _} | R] ->
            {Src, Rest2} = parse_expr(R),
            {{gen, list, relaxed, E1, Src}, Rest2};
        [{'<:-', _} | R] ->
            {Src, Rest2} = parse_expr(R),
            {{gen, list, strict, E1, Src}, Rest2};
        [{'<=', _} | R] ->
            {Src, Rest2} = parse_expr(R),
            {{gen, bin, relaxed, E1, Src}, Rest2};
        [{Op, _} | R] when Op in ['<:=', '<=:-'] ->
            {Src, Rest2} = parse_expr(R),
            {{gen, bin, strict, E1, Src}, Rest2};
        [{':=', _} | R] ->
            {VPat, R2} = parse_expr(R),
            case R2 of
                [{'<-', _} | R3] ->
                    {Src, Rest2} = parse_expr(R3),
                    {{gen, map, relaxed, {map_kv, E1, VPat}, Src}, Rest2};
                [{'<:-', _} | R3] ->
                    {Src, Rest2} = parse_expr(R3),
                    {{gen, map, strict, {map_kv, E1, VPat}, Src}, Rest2};
                [Tok | _] -> parse_error(element(2, Tok), {expected_map_gen_arrow, Tok})
            end;
        _ ->
            {{filter, E1}, Rest}
    end.

%% Case / Receive / Try-of / Maybe-else clauses
-spec parse_case_clauses(tokens(), [clause()]) -> {[clause()], Rest :: tokens()}.
parse_case_clauses(Toks, Acc) ->
    L = element(2, hd(Toks)),
    {Pat, Rest1} = parse_expr(Toks),
    {Guards, Rest2} = parse_opt_guards(Rest1),
    Rest3 = expect('->', Rest2),
    {Body, Rest4} = parse_expr_seq(Rest3),
    Clause = {clause, L, [Pat], Guards, Body},
    case Rest4 of
        [{';', _} | Rest5] -> parse_case_clauses(Rest5, [Clause | Acc]);
        _ -> {lists:reverse([Clause | Acc]), Rest4}
    end.

-spec parse_if_clauses(tokens(), [clause()]) -> {[clause()], Rest :: tokens()}.
parse_if_clauses(Toks, Acc) ->
    L = element(2, hd(Toks)),
    {Guards, Rest1} = parse_guard_seq(Toks, []),
    Rest2 = expect('->', Rest1),
    {Body, Rest3} = parse_expr_seq(Rest2),
    Clause = {clause, L, [], Guards, Body},
    case Rest3 of
        [{';', _} | Rest4] -> parse_if_clauses(Rest4, [Clause | Acc]);
        _ -> {lists:reverse([Clause | Acc]), Rest3}
    end.

-spec parse_catch_clauses(tokens(), [clause()]) -> {[clause()], Rest :: tokens()}.
parse_catch_clauses(Toks, Acc) ->
    L = element(2, hd(Toks)),
    {P1, Rest1} = parse_expr(Toks),
    {ClassPat, ReasonPat, StackPat, Rest2} = case Rest1 of
        [{':', _} | R1] ->
            {P2, R2} = parse_expr(R1),
            case R2 of
                [{':', _} | R3] ->
                    case R3 of
                        [{var, VL, VName} | R4] -> {P1, P2, {var, VL, VName}, R4};
                        [Tok | _] -> parse_error(element(2, Tok), {expected, variable, got, Tok});
                        [] -> parse_error(L, {expected, variable, got, eof})
                    end;
                _ ->
                    {P1, P2, {var, L, '_'}, R2}
            end;
        _ ->
            {{atom, L, throw}, P1, {var, L, '_'}, Rest1}
    end,
    {Guards, Rest3} = parse_opt_guards(Rest2),
    Rest4 = expect('->', Rest3),
    {Body, Rest5} = parse_expr_seq(Rest4),
    Clause = {clause, L, [{catch_pat, L, ClassPat, ReasonPat, StackPat}], Guards, Body},
    case Rest5 of
        [{';', _} | Rest6] -> parse_catch_clauses(Rest6, [Clause | Acc]);
        _ -> {lists:reverse([Clause | Acc]), Rest5}
    end.

%% Funs: fun f/2, fun M:F/A, fun(...) -> ... end, fun Name(...) -> ... end
-spec parse_fun(tokens(), line()) -> {expr(), Rest :: tokens()}.
parse_fun([{atom, _, F}, {'/', _}, {int, _, A} | Rest], L) ->
    {{fun_ref, L, F, A}, Rest};
parse_fun([{'(', _} | _] = Toks, L) ->
    {Clauses, Rest} = parse_fun_clauses(Toks, none, []),
    Rest2 = expect('end', Rest),
    {{fun_e, L, none, Clauses}, Rest2};
parse_fun([{var, _, Name}, {'(', _} | _] = Toks, L) ->
    {Clauses, Rest} = parse_fun_clauses(Toks, Name, []),
    Rest2 = expect('end', Rest),
    {{fun_e, L, Name, Clauses}, Rest2};
parse_fun(Toks, L) ->
    %% fun Mod:Fun/Arity
    {ModE, Rest1} = parse_primary(Toks),
    Rest2 = expect(':', Rest1),
    {FunE, Rest3} = parse_primary(Rest2),
    Rest4 = expect('/', Rest3),
    {ArityE, Rest5} = parse_primary(Rest4),
    {{fun_ext, L, ModE, FunE, ArityE}, Rest5}.

-spec parse_fun_clauses(tokens(), Name :: none | atom(), [clause()]) -> {[clause()], Rest :: tokens()}.
parse_fun_clauses(Toks, ExpectedName, Acc) ->
    L = element(2, hd(Toks)),
    Rest0 = case ExpectedName of
        none -> expect('(', Toks);
        Name ->
            case Toks of
                [{var, _, Name}, {'(', _} | R] -> R;
                [Tok | _] -> parse_error(element(2, Tok), {expected_fun_name, Name, Tok})
            end
    end,
    {Pats, Rest1} = parse_paren_exprs(Rest0),
    {Guards, Rest2} = parse_opt_guards(Rest1),
    Rest3 = expect('->', Rest2),
    {Body, Rest4} = parse_expr_seq(Rest3),
    Clause = {clause, L, Pats, Guards, Body},
    case Rest4 of
        [{';', _} | Rest5] -> parse_fun_clauses(Rest5, ExpectedName, [Clause | Acc]);
        _ -> {lists:reverse([Clause | Acc]), Rest4}
    end.

%% Convert constant AST expression to Erlang term (for module attributes)
-spec ast_to_term(expr()) -> literal_val().
ast_to_term({atom, _, A}) -> A;
ast_to_term({int, _, N}) -> N;
ast_to_term({float, _, F}) -> F;
ast_to_term({str, _, S}) -> S;
ast_to_term({bin_lit, _, B}) -> B;
ast_to_term({nil, _}) -> [];
ast_to_term({unop, _, '-', E}) -> -ast_to_term(E);
ast_to_term({unop, _, '+', E}) -> +ast_to_term(E);
ast_to_term({tuple, _, Es}) -> list_to_tuple([ast_to_term(E) || E <- Es]);
ast_to_term({cons, _, H, T}) -> [ast_to_term(H) | ast_to_term(T)];
ast_to_term({map, _, none, Fs}) ->
    maps:from_list([{ast_to_term(K), ast_to_term(V)} || {_, K, V} <- Fs]);
ast_to_term({binop, _, '/', {atom, _, F}, {int, _, A}}) -> {F, A};
ast_to_term(Other) -> Other.

%% ===================================================================
%% 4. Standard Erlang Parse Transform Bridge (ast_to_abs / abs_to_ast)
%% Supports exprecs, qlc_pt, ms_transform, eunit, etc.
%% ===================================================================

-spec apply_parse_transforms(module_ast(), Opts :: [compile_opt()]) -> module_ast().
apply_parse_transforms(ModAST, Opts) ->
    AllOpts = ModAST.compile_opts ++ Opts,
    PTs = [PT || {parse_transform, PT} <- AllOpts],
    case PTs of
        [] -> ModAST;
        _ ->
            PTOpts = [O || O <- AllOpts, not (is_tuple(O) andalso tuple_size(O) === 2 andalso element(1, O) === parse_transform)],
            Abs0 = mod_to_abs(ModAST),
            Abs1 = lists:foldl(fun(PT, Forms) ->
                case code:ensure_loaded(PT) of
                    {module, PT} ->
                        case PT:parse_transform(Forms, PTOpts) of
                            {error, [{_, [{L, M, Why} | _]} | _], _} ->
                                throw({parse_error, {parse, abs_line(L), lists:flatten(M:format_error(Why))}});
                            {warning, Changed, _} -> Changed;
                            Changed -> Changed
                        end;
                    _ -> Forms
                end
            end, Abs0, PTs),
            abs_to_mod(Abs1, ModAST)
    end.

-spec mod_to_abs(module_ast()) -> [abs()].
mod_to_abs(ModAST) ->
    File = ModAST.file,
    Mod = ModAST.module,
    Exps = ModAST.exports,
    Imps = ModAST.imports,
    Recs = ModAST.records,
    RawAttrs = ModAST.raw_attrs,
    Fns = ModAST.functions,
    RecForms = [{attribute, 1, record, {RName, [rec_field_to_abs(F, D) || {F, D} <- Fs]}}
                || {RName, Fs} <- Recs.to_list().sort()],
    AttrForms = [{attribute, 1, K, V} || {K, V} <- RawAttrs],
    ExpForm = case Exps of [] -> []; _ -> [{attribute, 1, export, Exps}] end,
    ImpForms = [{attribute, 1, import, {M, FAs}} || {M, FAs} <- Imps],
    Files = maps:get(files, ModAST, #{}),
    FnForms = lists:append([[{attribute, 1, file, {maps:get({N, A}, Files, File), 1}} || map_size(Files) > 0]
        ++ [{function, L, N, A, [clause_to_abs(C) || C <- Cs]}] || {func, L, N, A, Cs} <- Fns]),
    [{attribute, 1, file, {File, 1}}, {attribute, 1, module, Mod}]
        ++ ExpForm ++ ImpForms ++ RecForms ++ AttrForms ++ FnForms ++ [{eof, 1}].

-spec rec_field_to_abs(atom(), none | expr()) -> abs().
rec_field_to_abs(F, none) -> {record_field, 1, {atom, 1, F}};
rec_field_to_abs(F, Def) -> {record_field, 1, {atom, 1, F}, expr_to_abs(Def)}.

-spec clause_to_abs(clause()) -> abs().
clause_to_abs({clause, L, Pats, Guards, Body}) ->
    {clause, L,
     [expr_to_abs(P) || P <- Pats],
     [[expr_to_abs(G) || G <- Conj] || Conj <- Guards],
     [expr_to_abs(E) || E <- Body]}.

-spec expr_to_abs(expr()) -> abs().
expr_to_abs({atom, L, A}) -> {atom, L, A};
expr_to_abs({int, L, N}) -> {integer, L, N};
expr_to_abs({float, L, F}) -> {float, L, F};
expr_to_abs({str, L, S}) -> {string, L, S};
expr_to_abs({bin_lit, L, B}) ->
    {bin, L, [{bin_element, L, {string, L, binary_to_list(B)}, default, default}]};
expr_to_abs({nil, L}) -> {nil, L};
expr_to_abs({var, L, V}) -> {var, L, V};
expr_to_abs({tuple, L, Es}) -> {tuple, L, [expr_to_abs(E) || E <- Es]};
expr_to_abs({cons, L, H, T}) -> {cons, L, expr_to_abs(H), expr_to_abs(T)};
expr_to_abs({map, L, none, Fs}) -> {map, L, [map_field_to_abs(L, F) || F <- Fs]};
expr_to_abs({map, L, Base, Fs}) -> {map, L, expr_to_abs(Base), [map_field_to_abs(L, F) || F <- Fs]};
expr_to_abs({bin, L, Elems}) ->
    {bin, L, [{bin_element, BL, expr_to_abs(V),
               case Sz of default -> default; _ -> expr_to_abs(Sz) end,
               Ts} || {bin_elem, BL, V, Sz, Ts} <- Elems]};
expr_to_abs({rec_make, L, Mod, Name, Fs}) ->
    {record, L, rec_name_to_abs(Mod, Name), [{record_field, L, rec_fname_abs(L, F), expr_to_abs(V)} || {F, V} <- Fs]};
expr_to_abs({rec_upd, L, E, Mod, Name, Fs}) ->
    {record, L, expr_to_abs(E), rec_name_to_abs(Mod, Name), [{record_field, L, rec_fname_abs(L, F), expr_to_abs(V)} || {F, V} <- Fs]};
expr_to_abs({rec_get, L, E, Mod, Name, Field}) ->
    {record_field, L, expr_to_abs(E), rec_name_to_abs(Mod, Name), {atom, L, Field}};
expr_to_abs({rec_idx, L, Name, Field}) ->
    {record_index, L, Name, {atom, L, Field}};
expr_to_abs({unop, L, Op, E}) -> {op, L, Op, expr_to_abs(E)};
expr_to_abs({binop, L, Op, A, B}) -> {op, L, Op, expr_to_abs(A), expr_to_abs(B)};
expr_to_abs({match, L, P, E}) -> {match, L, expr_to_abs(P), expr_to_abs(E)};
expr_to_abs({maybe_match, L, P, E}) -> {maybe_match, L, expr_to_abs(P), expr_to_abs(E)};
expr_to_abs({call, L, {local, F}, Args}) -> {call, L, {atom, L, F}, [expr_to_abs(A) || A <- Args]};
expr_to_abs({call, L, {remote, M, F}, Args}) ->
    {call, L, {remote, L, expr_to_abs(M), expr_to_abs(F)}, [expr_to_abs(A) || A <- Args]};
expr_to_abs({call, L, {expr, E}, Args}) -> {call, L, expr_to_abs(E), [expr_to_abs(A) || A <- Args]};
expr_to_abs({block, L, Es}) -> {block, L, [expr_to_abs(E) || E <- Es]};
expr_to_abs({case_e, L, E, Cs}) -> {'case', L, expr_to_abs(E), [clause_to_abs(C) || C <- Cs]};
expr_to_abs({if_e, L, Cs}) -> {'if', L, [clause_to_abs(C) || C <- Cs]};
expr_to_abs({receive_e, L, Cs, none}) -> {'receive', L, [clause_to_abs(C) || C <- Cs]};
expr_to_abs({receive_e, L, Cs, {T, AB}}) ->
    {'receive', L, [clause_to_abs(C) || C <- Cs], expr_to_abs(T), [expr_to_abs(E) || E <- AB]};
expr_to_abs({try_e, L, B, Of, Ca, Af}) ->
    {'try', L, [expr_to_abs(E) || E <- B], [clause_to_abs(C) || C <- Of],
     [catch_clause_to_abs(C) || C <- Ca], [expr_to_abs(E) || E <- Af]};
expr_to_abs({catch_e, L, E}) -> {'catch', L, expr_to_abs(E)};
expr_to_abs({maybe_e, L, B, []}) -> {'maybe', L, [expr_to_abs(E) || E <- B]};
expr_to_abs({maybe_e, L, B, El}) ->
    {'maybe', L, [expr_to_abs(E) || E <- B], {'else', L, [clause_to_abs(C) || C <- El]}};
expr_to_abs({fun_ref, L, F, A}) -> {'fun', L, {function, F, A}};
expr_to_abs({fun_ext, L, M, F, A}) ->
    {'fun', L, {function, expr_to_abs(M), expr_to_abs(F), expr_to_abs(A)}};
expr_to_abs({fun_e, L, none, Cs}) -> {'fun', L, {clauses, [clause_to_abs(C) || C <- Cs]}};
expr_to_abs({fun_e, L, Name, Cs}) -> {named_fun, L, Name, [clause_to_abs(C) || C <- Cs]};
%% With more than one value, what is there is a list of them.
expr_to_abs({comp, L, list, [_, _ | _] = Es, Qs}) -> {lc, L, [expr_to_abs(E) || E <- Es], [qual_to_abs(L, Q) || Q <- Qs]};
expr_to_abs({comp, L, map, [_, _ | _] = Fs, Qs}) -> {mc, L, [map_field_to_abs(L, F) || F <- Fs], [qual_to_abs(L, Q) || Q <- Qs]};
expr_to_abs({comp, L, list, [E], Qs}) -> {lc, L, expr_to_abs(E), [qual_to_abs(L, Q) || Q <- Qs]};
expr_to_abs({comp, L, bin, [E], Qs}) -> {bc, L, expr_to_abs(E), [qual_to_abs(L, Q) || Q <- Qs]};
expr_to_abs({comp, L, map, [F], Qs}) -> {mc, L, map_field_to_abs(L, F), [qual_to_abs(L, Q) || Q <- Qs]};
expr_to_abs({catch_pat, L, C, R, S}) -> {tuple, L, [expr_to_abs(C), expr_to_abs(R), expr_to_abs(S)]};
expr_to_abs(Other) -> Other.

-spec rec_fname_abs(line(), atom()) -> abs().
rec_fname_abs(L, '_') -> {var, L, '_'};
rec_fname_abs(L, F) -> {atom, L, F}.

-spec map_field_to_abs(line(), map_field()) -> abs().
map_field_to_abs(L, {assoc, K, V}) -> {map_field_assoc, L, expr_to_abs(K), expr_to_abs(V)};
map_field_to_abs(L, {exact, K, V}) -> {map_field_exact, L, expr_to_abs(K), expr_to_abs(V)}.

-spec catch_clause_to_abs(clause()) -> abs().
catch_clause_to_abs({clause, L, [{catch_pat, PL, C, R, S}], Guards, Body}) ->
    {clause, L,
     [{tuple, PL, [expr_to_abs(C), expr_to_abs(R), expr_to_abs(S)]}],
     [[expr_to_abs(G) || G <- Conj] || Conj <- Guards],
     [expr_to_abs(E) || E <- Body]}.

-spec qual_to_abs(line(), qualifier()) -> abs().
qual_to_abs(L, {gen, list, relaxed, P, E}) -> {generate, L, expr_to_abs(P), expr_to_abs(E)};
qual_to_abs(L, {gen, list, strict, P, E}) -> {generate_strict, L, expr_to_abs(P), expr_to_abs(E)};
qual_to_abs(L, {gen, bin, relaxed, P, E}) -> {b_generate, L, expr_to_abs(P), expr_to_abs(E)};
qual_to_abs(L, {gen, bin, strict, P, E}) -> {b_generate_strict, L, expr_to_abs(P), expr_to_abs(E)};
qual_to_abs(L, {gen, map, relaxed, {map_kv, K, V}, E}) ->
    {m_generate, L, {map_field_exact, L, expr_to_abs(K), expr_to_abs(V)}, expr_to_abs(E)};
qual_to_abs(L, {gen, map, strict, {map_kv, K, V}, E}) ->
    {m_generate_strict, L, {map_field_exact, L, expr_to_abs(K), expr_to_abs(V)}, expr_to_abs(E)};
qual_to_abs(L, {zip, Qs}) -> {zip, L, [qual_to_abs(L, Q) || Q <- Qs]};
qual_to_abs(_L, {filter, E}) -> expr_to_abs(E).

-spec abs_to_mod([abs()], module_ast()) -> module_ast().
abs_to_mod(Forms, BaseMod) ->
    %% mod_to_abs gives no native records, and behaviour_info/1 as a function.
    Mod0 = (BaseMod.without([callbacks, optional_callbacks]))#{
        exports => [], imports => [], records => #{}, functions => [], attrs => [], raw_attrs => [],
        native_records => BaseMod.native_records.reverse()},
    finalize_module(Forms.fold(Mod0, fun abs_form_to_mod/2)).

-spec abs_form_to_mod(abs(), module_ast()) -> module_ast().
abs_form_to_mod({attribute, _, module, M}, Mod) -> Mod#{module => M};
abs_form_to_mod({attribute, _, file, {File, _}}, Mod) -> Mod#{now => File};
abs_form_to_mod({attribute, _, export, FAs}, Mod) ->
    Mod#{exports => FAs.reverse() ++ Mod.exports};
abs_form_to_mod({attribute, _, import, {M, FAs}}, Mod) ->
    Mod#{imports => [{M, FAs} | Mod.imports]};
abs_form_to_mod({attribute, _, record, {Name, Fields}}, Mod) ->
    Fs = [abs_rec_field(F) || F <- Fields],
    Recs = Mod.records,
    Mod#{records => Recs#{Name => Fs}};
abs_form_to_mod({attribute, _, compile, Val}, Mod) ->
    COpts = is_list(Val) ? Val : [Val],
    Mod#{compile_opts => Mod.compile_opts ++ COpts};
abs_form_to_mod({function, L, Name, Arity, Clauses}, Mod) ->
    Cs = [abs_to_clause(C) || C <- Clauses],
    of_file(Name, Arity, Mod#{functions => [{func, abs_line(L), Name, Arity, Cs} | Mod.functions]});
abs_form_to_mod({attribute, _, on_load, FA}, Mod) -> Mod#{on_load => FA};
abs_form_to_mod({attribute, _, nifs, FAs}, Mod) ->
    Mod#{nifs => Mod.nifs ++ FAs};
abs_form_to_mod({attribute, _, callback, {FA, _}}, Mod) ->
    Mod#{callbacks => [FA | maps:get(callbacks, Mod, [])]};
abs_form_to_mod({attribute, _, optional_callbacks, FAs}, Mod) ->
    Mod#{optional_callbacks => maps:get(optional_callbacks, Mod, []) ++ FAs};
abs_form_to_mod({attribute, _, native_record, {Name, Fields}}, Mod) ->
    Mod#{native_records => [{Name, false, [abs_rec_field(F) || F <- Fields]} | Mod.native_records]};
abs_form_to_mod({attribute, _, export_record, Names}, Mod) ->
    Mod#{export_records => Mod.export_records ++ Names};
abs_form_to_mod({attribute, _, Attr, _}, Mod)
  when Attr in [type, opaque, nominal, spec, export_type, doc, moduledoc, feature, import_type, import_record] ->
    Mod;
abs_form_to_mod({attribute, _, Attr, Val}, Mod) -> add_attribute(Attr, Val, Mod);
abs_form_to_mod(_, Mod) -> Mod.

%% An attribute of the user, for module_info(attributes).
-spec add_attribute(atom(), literal_val(), module_ast()) -> module_ast().
add_attribute(behavior, Val, Mod) -> add_attribute(behaviour, Val, Mod);
add_attribute(Attr, Val, Mod) ->
    Vals = if is_list(Val) -> Val; true -> [Val] end,
    Mod#{attrs => [{Attr, Vals} | Mod.attrs], raw_attrs => [{Attr, Val} | Mod.raw_attrs]}.

%% erl_lint does not know the calls that a helper makes to what it replaces.
-spec lint_forms([abs()]) -> [abs()].
lint_forms(Forms) ->
    case lists:keymember(helper, 3, [F || F <- Forms, tuple_size(F) === 4]) of
        true -> hide_inherited(Forms);
        false -> Forms
    end.

-spec hide_inherited(T) -> T when T :: term().
hide_inherited({call, L, {atom, A, inherited}, Args}) ->
    {call, L, {remote, A, {atom, A, inherited}, {atom, A, inherited}}, hide_inherited(Args)};
hide_inherited(T) when is_tuple(T) -> list_to_tuple(hide_inherited(tuple_to_list(T)));
hide_inherited([H | T]) -> [hide_inherited(H) | hide_inherited(T)];
hide_inherited(T) -> T.

-spec abs_line(erl_anno:anno() | integer() | {integer(), integer()}) -> line().
abs_line(L) when is_integer(L) -> L;
abs_line({L, _}) when is_integer(L) -> L;
abs_line(_) -> 1.

%% The name of a record, as erl_parse has it: r, {m, r} of #m:r{} and [] of #_{}.
-spec rec_name_to_abs(record_module(), atom()) -> atom() | {module(), atom()} | [].
rec_name_to_abs(local, Name) -> Name;
rec_name_to_abs({remote, Mod}, Name) -> {Mod, Name};
rec_name_to_abs(wildcard, _) -> [].

-spec abs_rec_name(atom() | {module(), atom()} | []) -> {record_module(), atom()}.
abs_rec_name([]) -> {wildcard, '_'};
abs_rec_name({Mod, Name}) -> {{remote, Mod}, Name};
abs_rec_name(Name) -> {local, Name}.

-spec abs_rec_field(abs()) -> {atom(), none | expr()}.
abs_rec_field({record_field, _, {atom, _, F}}) -> {F, none};
abs_rec_field({record_field, _, {atom, _, F}, Def}) -> {F, abs_to_expr(Def)};
abs_rec_field({typed_record_field, RF, _}) -> abs_rec_field(RF).

-spec abs_to_clause(abs()) -> clause().
abs_to_clause({clause, L, Pats, Guards, Body}) ->
    {clause, abs_line(L),
     [abs_to_expr(P) || P <- Pats],
     [[abs_to_expr(G) || G <- Conj] || Conj <- Guards],
     [abs_to_expr(E) || E <- Body]}.

-spec abs_to_catch_clause(abs()) -> clause().
abs_to_catch_clause({clause, L, [{tuple, PL, [C, R, S]}], Guards, Body}) ->
    {clause, abs_line(L),
     [{catch_pat, abs_line(PL), abs_to_expr(C), abs_to_expr(R), abs_to_expr(S)}],
     [[abs_to_expr(G) || G <- Conj] || Conj <- Guards],
     [abs_to_expr(E) || E <- Body]};
abs_to_catch_clause(C) -> abs_to_clause(C).

-spec abs_to_expr(abs()) -> expr().
abs_to_expr({atom, L, A}) -> {atom, abs_line(L), A};
abs_to_expr({integer, L, N}) -> {int, abs_line(L), N};
abs_to_expr({char, L, C}) -> {int, abs_line(L), C};
abs_to_expr({float, L, F}) -> {float, abs_line(L), F};
abs_to_expr({string, L, S}) -> {str, abs_line(L), S};
abs_to_expr({nil, L}) -> {nil, abs_line(L)};
abs_to_expr({var, L, V}) -> {var, abs_line(L), V};
abs_to_expr({tuple, L, Es}) -> {tuple, abs_line(L), [abs_to_expr(E) || E <- Es]};
abs_to_expr({cons, L, H, T}) -> {cons, abs_line(L), abs_to_expr(H), abs_to_expr(T)};
abs_to_expr({map, L, Fs}) -> {map, abs_line(L), none, [abs_to_map_field(F) || F <- Fs]};
abs_to_expr({map, L, Base, Fs}) -> {map, abs_line(L), abs_to_expr(Base), [abs_to_map_field(F) || F <- Fs]};
abs_to_expr({bin, L, Elems}) ->
    {bin, abs_line(L), [{bin_elem, abs_line(BL), abs_to_expr(V),
                         case Sz of default -> default; _ -> abs_to_expr(Sz) end,
                         Ts} || {bin_element, BL, V, Sz, Ts} <- Elems]};
abs_to_expr({record, L, Name, Fs}) ->
    {Mod, Rec} = abs_rec_name(Name),
    {rec_make, abs_line(L), Mod, Rec, [abs_to_rec_kv(F) || F <- Fs]};
abs_to_expr({record, L, E, Name, Fs}) ->
    {Mod, Rec} = abs_rec_name(Name),
    {rec_upd, abs_line(L), abs_to_expr(E), Mod, Rec, [abs_to_rec_kv(F) || F <- Fs]};
abs_to_expr({record_field, L, E, Name, {atom, _, Field}}) ->
    {Mod, Rec} = abs_rec_name(Name),
    {rec_get, abs_line(L), abs_to_expr(E), Mod, Rec, Field};
abs_to_expr({record_index, L, Name, {atom, _, Field}}) ->
    {rec_idx, abs_line(L), Name, Field};
abs_to_expr({op, L, Op, E}) -> {unop, abs_line(L), Op, abs_to_expr(E)};
abs_to_expr({op, L, Op, A, B}) -> {binop, abs_line(L), Op, abs_to_expr(A), abs_to_expr(B)};
abs_to_expr({match, L, P, E}) -> {match, abs_line(L), abs_to_expr(P), abs_to_expr(E)};
abs_to_expr({maybe_match, L, P, E}) -> {maybe_match, abs_line(L), abs_to_expr(P), abs_to_expr(E)};
abs_to_expr({call, L, {atom, _, F}, Args}) ->
    {call, abs_line(L), {local, F}, [abs_to_expr(A) || A <- Args]};
abs_to_expr({call, L, {remote, _, M, F}, Args}) ->
    {call, abs_line(L), {remote, abs_to_expr(M), abs_to_expr(F)}, [abs_to_expr(A) || A <- Args]};
abs_to_expr({call, L, E, Args}) ->
    {call, abs_line(L), {expr, abs_to_expr(E)}, [abs_to_expr(A) || A <- Args]};
abs_to_expr({block, L, Es}) -> {block, abs_line(L), [abs_to_expr(E) || E <- Es]};
abs_to_expr({'case', L, E, Cs}) -> {case_e, abs_line(L), abs_to_expr(E), [abs_to_clause(C) || C <- Cs]};
abs_to_expr({'if', L, Cs}) -> {if_e, abs_line(L), [abs_to_clause(C) || C <- Cs]};
abs_to_expr({'receive', L, Cs}) -> {receive_e, abs_line(L), [abs_to_clause(C) || C <- Cs], none};
abs_to_expr({'receive', L, Cs, T, AB}) ->
    {receive_e, abs_line(L), [abs_to_clause(C) || C <- Cs], {abs_to_expr(T), [abs_to_expr(E) || E <- AB]}};
abs_to_expr({'try', L, B, Of, Ca, Af}) ->
    {try_e, abs_line(L), [abs_to_expr(E) || E <- B], [abs_to_clause(C) || C <- Of],
     [abs_to_catch_clause(C) || C <- Ca], [abs_to_expr(E) || E <- Af]};
abs_to_expr({'catch', L, E}) -> {catch_e, abs_line(L), abs_to_expr(E)};
abs_to_expr({'maybe', L, B}) -> {maybe_e, abs_line(L), [abs_to_expr(E) || E <- B], []};
abs_to_expr({'maybe', L, B, {'else', _, Cs}}) ->
    {maybe_e, abs_line(L), [abs_to_expr(E) || E <- B], [abs_to_clause(C) || C <- Cs]};
abs_to_expr({'fun', L, {function, F, A}}) -> {fun_ref, abs_line(L), F, A};
abs_to_expr({'fun', L, {function, M, F, A}}) when is_atom(M), is_atom(F), is_integer(A) ->
    {fun_ext, abs_line(L), {atom, abs_line(L), M}, {atom, abs_line(L), F}, {int, abs_line(L), A}};
abs_to_expr({'fun', L, {function, M, F, A}}) ->
    {fun_ext, abs_line(L), abs_to_expr(M), abs_to_expr(F), abs_to_expr(A)};
abs_to_expr({'fun', L, {clauses, Cs}}) -> {fun_e, abs_line(L), none, [abs_to_clause(C) || C <- Cs]};
abs_to_expr({named_fun, L, Name, Cs}) -> {fun_e, abs_line(L), Name, [abs_to_clause(C) || C <- Cs]};
abs_to_expr({lc, L, Es, Qs}) when is_list(Es) -> {comp, abs_line(L), list, [abs_to_expr(E) || E <- Es], [abs_to_qual(Q) || Q <- Qs]};
abs_to_expr({mc, L, Fs, Qs}) when is_list(Fs) -> {comp, abs_line(L), map, [abs_to_map_field(F) || F <- Fs], [abs_to_qual(Q) || Q <- Qs]};
abs_to_expr({lc, L, E, Qs}) -> {comp, abs_line(L), list, [abs_to_expr(E)], [abs_to_qual(Q) || Q <- Qs]};
abs_to_expr({bc, L, E, Qs}) -> {comp, abs_line(L), bin, [abs_to_expr(E)], [abs_to_qual(Q) || Q <- Qs]};
abs_to_expr({mc, L, F, Qs}) -> {comp, abs_line(L), map, [abs_to_map_field(F)], [abs_to_qual(Q) || Q <- Qs]};
abs_to_expr(Other) -> Other.

-spec abs_to_map_field(abs()) -> map_field().
abs_to_map_field({map_field_assoc, _, K, V}) -> {assoc, abs_to_expr(K), abs_to_expr(V)};
abs_to_map_field({map_field_exact, _, K, V}) -> {exact, abs_to_expr(K), abs_to_expr(V)}.

-spec abs_to_rec_kv(abs()) -> {atom(), expr()}.
abs_to_rec_kv({record_field, _, {atom, _, F}, V}) -> {F, abs_to_expr(V)};
abs_to_rec_kv({record_field, _, {var, _, '_'}, V}) -> {'_', abs_to_expr(V)}.

-spec abs_to_qual(abs()) -> qualifier().
abs_to_qual({generate, _, P, E}) -> {gen, list, relaxed, abs_to_expr(P), abs_to_expr(E)};
abs_to_qual({generate_strict, _, P, E}) -> {gen, list, strict, abs_to_expr(P), abs_to_expr(E)};
abs_to_qual({b_generate, _, P, E}) -> {gen, bin, relaxed, abs_to_expr(P), abs_to_expr(E)};
abs_to_qual({b_generate_strict, _, P, E}) -> {gen, bin, strict, abs_to_expr(P), abs_to_expr(E)};
abs_to_qual({m_generate, _, {map_field_exact, _, K, V}, E}) ->
    {gen, map, relaxed, {map_kv, abs_to_expr(K), abs_to_expr(V)}, abs_to_expr(E)};
abs_to_qual({m_generate_strict, _, {map_field_exact, _, K, V}, E}) ->
    {gen, map, strict, {map_kv, abs_to_expr(K), abs_to_expr(V)}, abs_to_expr(E)};
abs_to_qual({zip, _, Qs}) -> {zip, [abs_to_qual(Q) || Q <- Qs]};
abs_to_qual(E) -> {filter, abs_to_expr(E)}.
