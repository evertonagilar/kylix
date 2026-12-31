%%%-------------------------------------------------------------------
%%% Kylix Structured Diagnostics (#190)
%%% Single source of truth for compiler and semantic diagnostics:
%%% stable KYLIX-* codes, UTF-8 1-based ranges, expected/actual evidence,
%%% secret redaction, human rendering, and deterministic JSON encoding.
%%%-------------------------------------------------------------------
-module(kylix_diag).
-export([
    new/1, from_error/3, from_compiler/2, with_range/3,
    render_human/1, to_map/1, to_json/1,
    filter/2, catalog/0, redact_text/1,
    content_hash/1, make_fix/4, apply_fix/2
]).
-export_type([
    severity/0, phase/0, certainty/0, range/0,
    related_span/0, fix_kind/0, fix_action/0,
    diagnostic/0, diag_filter/0, catalog_entry/0, error_fact/0, extra/0
]).

-define(SCHEMA_VERSION, 1).

-type severity() :: error | warning | info.
-type phase() :: parse | resolve | type | refinement | lint | build | provider | contract | effect | mailbox.
-type certainty() :: declared | proven | inferred | unknown.
-type pos() :: #{line := pos_integer(), column := pos_integer()}.
-type range() :: #{start := pos(), 'end' := pos()}.
-type related_span() :: #{
    symbol := string(),
    kind := string(),
    file := string(),
    line := pos_integer(),
    column := pos_integer()
}.
-type fix_kind() :: applicable | suggested | manual.
-type fix_action() :: #{
    kind := fix_kind(),
    message := string(),
    file := string(),
    range := range() | none,
    replacement := string() | none,
    content_hash := string() | none
}.
-type diagnostic() :: #{
    schema_version := pos_integer(),
    code := string(),
    severity := severity(),
    phase := phase(),
    message := string(),
    file := string(),
    range := range(),
    symbol := string() | none,
    expected := string() | none,
    actual := string() | none,
    certainty := certainty(),
    related := [related_span()],
    fixes := [fix_action()],
    snapshot_id := string() | none
}.
-type diag_filter() :: #{
    severity => severity(),
    phase => phase(),
    code => string(),
    file => string()
}.
-type catalog_entry() :: #{
    code := string(),
    phase := phase(),
    severity := severity(),
    summary := string(),
    help := string() | none
}.
%% The error of kylix_ks. The message may be a list of characters.
-type error_fact() :: #{code := string(), line := pos_integer(), column := pos_integer(), message := unicode:chardata()}.
-type extra() :: #{symbol => string() | none, expected => string() | none, actual => string() | none, certainty => certainty(),
    related => [related_span()], fixes => [fix_action()], snapshot_id => string() | none, callee => mfa() | {atom(), arity()} | none}.
-type reason() :: atom() | tuple() | unicode:chardata().
-type json_val() :: binary() | integer() | boolean() | null | [json_val()] | #{binary() => json_val()}.

%% -------------------------------------------------------------------
%% Catalog of stable diagnostic codes
%% -------------------------------------------------------------------

-spec catalog() -> [catalog_entry()].
catalog() ->
    [#{code => Code, phase => Phase, severity => Severity, summary => Summary, help => Help}
     || {Code, Phase, Severity, Summary, Help} <- [
        {"KYLIX-SPEC-MISSING", type, error, "Function is missing a mandatory -spec annotation (#165)", "Add a concrete -spec annotation (avoid direct any()/term())"},
        {"KYLIX-TYPE-FORBIDDEN", type, error, "Direct any() or term() is forbidden in .ks contracts (#165)", "Replace direct any()/term() with a concrete type or polymorphic 'when T :: term()'"},
        {"KYLIX-TYPE-UNKNOWN", type, error, "A type that is not declared, or with the wrong number of arguments", "Declare it with -type or -enum, or correct its name"},
        {"KYLIX-TYPE-ARG", type, error, "Argument type does not match callee contract", "Validate or convert the value before the call"},
        {"KYLIX-TYPE-STRING-BOUNDARY", type, error, "UTF-8 string() passed where OTP charlist() is required", "Convert UTF-8 string() with .to_charlist() when calling OTP APIs expecting charlist()"},
        {"KYLIX-TYPE-RETURN", type, error, "Function return value does not match declared -spec", none},
        {"KYLIX-TYPE-FIELD", type, error, "Value does not match the type of a record field", none},
        {"KYLIX-TYPE-OPERATOR", type, error, "Operand does not have the type that an operator or construction expects", none},
        {"KYLIX-TYPE-PATTERN", type, error, "Pattern that never matches the value", none},
        {"KYLIX-TYPE-REFINED", refinement, error, "Value or predicate that does not agree with a refined type (where)", none},
        {"KYLIX-TYPE-MISSING-CLAUSE", type, warning, "No clause for a value that the type allows", none},
        {"KYLIX-REF-UNDEFINED", resolve, error, "Call of a function that does not exist", none},
        {"KYLIX-ENUM-INVALID", parse, error, "Malformed -enum declaration", none},
        {"KYLIX-CONTEXT-INVALID", resolve, error, "Malformed -configfile, or a context used where it cannot be (#251, #252)", "Declare it once, in the module with main/1 or start/2, and write 'name' for the atom"},
        {"KYLIX-SESSION-INVALID", resolve, error, "Malformed -session, or a field that the session does not have (#255)", "Declare it once in the application, with a map whose keys are all optional; change it with kylix_session:update(#{key => Value})"},
        {"KYLIX-KV-INVALID", resolve, error, "Malformed -kv, or a store used where it cannot be (#253)", "Declare it once in the application, with types that have a name; read it with kylix_kv:get(name, Key), and write 'name' for the atom"},
        {"KYLIX-PROPERTY-INVALID", parse, error, "Malformed or misused property of a type or record (#185)", none},
        {"KYLIX-ROUTE-INLINE", parse, error, "Inline route syntax removed; declare -route in module header (#187)", "Move the route declaration to -route({\"/path\", [method], handler}). in the module header"},
        {"KYLIX-ROUTE-INVALID", resolve, error, "Malformed or duplicate -route attribute or missing handler", none},
        {"KYLIX-SEC-MISSING-POLICY", resolve, error, "Route without a policy in a protected module (#200)", "Add an explicit policy => public | deny | <policy_name> to -route"},
        {"KYLIX-SEC-UNKNOWN-POLICY", resolve, error, "Route with a policy that the module does not declare (#200)", none},
        {"KYLIX-SEC-INVALID-PRINCIPAL", resolve, error, "Unknown kind of principal in -policy (#200)", "Use a valid principal_kind: user, service, agent, or service_account"},
        {"KYLIX-SEC-INVALID-ATTR", parse, error, "Malformed -auth or -policy attribute (#200)", none},
        {"KYLIX-SQL-REMOVED-API", resolve, error, "Textual SQL API removed; use -sql, Kylix Query, kylix_db_migration or the typed admin API (#239)", "Declare the statement with -sql and call kylix_db:query/2,3 or kylix_db:exec/2,3"},
        {"KYLIX-SQL-INVALID", parse, error, "Invalid -sql declaration", none},
        {"KYLIX-SYNTAX", parse, error, "Construction of Kylix written in a way that has no meaning", none},
        {"KYLIX-PARSE-ERROR", parse, error, "Syntax error while scanning or parsing source", none},
        {"KYLIX-FILE", build, error, "A source or module that cannot be read", none},
        {"KYLIX-INCLUDE", build, warning, "Include file that is not here: the types of the module were not checked", "Bring the dependencies of the project, or give the folder of the file"},
        {"KYLIX-LINT", lint, error, "Error of the Erlang rules: variable, function or record that is not defined, and others", none},
        {"KYLIX-LINT-WARNING", lint, warning, "Warning of the Erlang compiler", none},
        {"KYLIX-PERF-LOOP", lint, warning, "Construction that goes through all of a value in each turn of a loop", none},
        {"KYLIX-E0401", build, error, "Dynamic database URL or missing native driver dependency (#166)", none},
        {"KYLIX-REF-UNKNOWN", resolve, warning, "Dynamic or unresolved reference cannot be verified statically", none},
        {"KYLIX-EFFECT-MISMATCH", effect, error, "Declared effect does not cover observed or transitive effects (#194)", none},
        {"KYLIX-CONTRACT-FALSE", contract, error, "Precondition or postcondition is provably false (#195)", none},
        {"KYLIX-MAILBOX-MISMATCH", mailbox, error, "Message sent to typed pid does not match mailbox contract (#196)", none},
        {"KYLIX-DIAG-GENERAL", lint, warning, "General compiler or semantic diagnostic", none}
    ]].

%% The entry of a code. One that is not in the catalog is a defect here.
-spec entry(string()) -> catalog_entry().
entry(Code) ->
    [Entry] = [E || E <- catalog(), E.code === Code],
    Entry.

%% -------------------------------------------------------------------
%% Constructors
%% -------------------------------------------------------------------

-spec new(#{
    code := string(),
    severity := severity(),
    phase := phase(),
    message := string(),
    file := string(),
    line := pos_integer(),
    column := pos_integer(),
    end_line => pos_integer(),
    end_column => pos_integer(),
    symbol => string() | none,
    expected => string() | none,
    actual => string() | none,
    certainty => certainty(),
    related => [related_span()],
    fixes => [fix_action()],
    snapshot_id => string() | none,
    callee => mfa() | {atom(), arity()} | none
}) -> diagnostic().
new(Spec) ->
    Line = Spec.line,
    Col = Spec.column,
    EndLine = maps:get(end_line, Spec, Line),
    EndCol = maps:get(end_column, Spec, Col),
    #{
        schema_version => ?SCHEMA_VERSION,
        code => Spec.code,
        severity => Spec.severity,
        phase => Spec.phase,
        message => redact_text(Spec.message),
        file => Spec.file,
        range => #{
            start => #{line => Line, column => Col},
            'end' => #{line => EndLine, column => EndCol}
        },
        symbol => maps:get(symbol, Spec, none),
        expected => redact_opt(maps:get(expected, Spec, none)),
        actual => redact_opt(maps:get(actual, Spec, none)),
        certainty => maps:get(certainty, Spec, inferred),
        related => maps:get(related, Spec, []),
        fixes => maps:get(fixes, Spec, []),
        snapshot_id => maps:get(snapshot_id, Spec, none)
    }.

%% From an error that has its code: of kylix_ks:translate/3, of the facts of a module or of describe/2.
-spec from_error(error_fact(), File :: string() | erlang:string(), extra()) -> diagnostic().
from_error(#{code := Code, line := Line, column := Col, message := Message}, File, Extra) ->
    Entry = entry(Code),
    new(maps:merge(Extra, #{
        code => Code,
        severity => Entry.severity,
        phase => Entry.phase,
        message => unicode:characters_to_binary(Message),
        file => unicode:characters_to_binary(File),
        line => Line,
        column => Col,
        fixes => case Entry.help of none -> []; Help -> [manual_fix(Help)] end ++ maps:get(fixes, Extra, [])
    })).

%% What the compiler returns, {Location, Module, Reason}, with the two types when it is about them. Is it an error there?
-spec from_compiler({erl_anno:location() | none, module(), reason()}, error | warning) -> {error_fact(), extra()}.
from_compiler({At, Module, Reason}, Level) ->
    {Line, Col} = case At of {L, C} -> {L, C}; L when is_integer(L), L > 0 -> {L, 1}; _ -> {1, 1} end,
    About = case {Module, Reason} of
        {kylix_mid, _} -> kylix_mid:describe_error(Reason);
        {epp, {include, _, _}} -> #{code => "KYLIX-INCLUDE"};
        {epp, _} -> #{code => "KYLIX-PARSE-ERROR"};
        {erl_parse, _} -> #{code => "KYLIX-PARSE-ERROR"};
        {erl_scan, _} -> #{code => "KYLIX-PARSE-ERROR"};
        _ -> #{code => Level === error ? "KYLIX-LINT" : "KYLIX-LINT-WARNING"}
    end,
    {#{code => About.code, line => Line, column => Col, message => lists:flatten(io_lib:format("~ts", [Module:format_error(Reason)]))},
     #{certainty => proven,
       expected => text_of(expected, About),
       actual => text_of(actual, About),
       callee => maps:get(function, About, none)}}.

-spec text_of(expected | actual, #{atom() => T}) -> string() | none when T :: term().
text_of(Key, About) ->
    case About of #{Key := Text} -> unicode:characters_to_binary(Text); _ -> none end.

%% Until where the diagnostic goes, by the text of its file: the word or the text that starts there. In a line without a
%% known column it is all of the line.
-spec with_range(diagnostic(), Source :: binary(), exact | line) -> diagnostic().
with_range(D, Source, Precision) ->
    Start = D.range.start,
    Lines = binary:split(Source, "\n", [global]),
    case Start.line =< length(Lines) of
        false -> D;
        true ->
            Text = string:trim(lists:nth(Start.line, Lines), trailing),
            {From, Length} = case Precision of
                line -> Indent = string:length(Text) - string:length(string:trim(Text, leading)), {Indent + 1, string:length(Text) - Indent};
                exact -> {Start.column, word_length(string:slice(Text, Start.column - 1))}
            end,
            D#{range => #{start => #{line => Start.line, column => From}, 'end' => #{line => Start.line, column => From + Length}}}
    end.

-spec word_length(string()) -> non_neg_integer().
word_length(Text) ->
    case re:run(Text, "^(?:\"(?:[^\"\\\\]|\\\\.)*\"|[\\w@]+|\\S)", [unicode, {capture, first, binary}]) of
        {match, [Word]} -> string:length(Word);
        nomatch -> 0
    end.

-spec manual_fix(string()) -> fix_action().
manual_fix(Msg) ->
    #{kind => manual, message => Msg, file => "", range => none, replacement => none, content_hash => none}.

-spec make_fix(fix_kind(), string(), string(), #{range := range(), replacement := string(), content := binary()}) -> fix_action().
make_fix(Kind, Msg, File, Opts) ->
    #{
        kind => Kind,
        message => redact_text(Msg),
        file => File,
        range => Opts.range,
        replacement => redact_text(Opts.replacement),
        content_hash => content_hash(Opts.content)
    }.

%% The text with the change made. Nothing is written: who asks decides that. A text that is not the one that the fix saw, or
%% a range that it does not have, is refused.
-spec apply_fix(fix_action(), binary()) -> {ok, binary()} | {error, manual | stale | bad_range}.
apply_fix(#{range := Range, replacement := New, content_hash := Hash}, Content) when is_map(Range), is_binary(New), is_binary(Hash) ->
    case content_hash(Content) === Hash of
        false -> {error, stale};
        true ->
            maybe
                {ok, From} ?= offset(Content, Range.start),
                {ok, To} ?= offset(Content, Range.'end'),
                true ?= From =< To,
                {ok, <<(binary:part(Content, 0, From))/binary, New/binary, (binary:part(Content, To, byte_size(Content) - To))/binary>>}
            else
                _ -> {error, bad_range}
            end
    end;
apply_fix(_, _) -> {error, manual}.

%% The byte where a position is. The columns count characters, as the ones of the compiler.
-spec offset(binary(), pos()) -> {ok, non_neg_integer()} | error.
offset(Content, #{line := Line, column := Col}) ->
    Lines = binary:split(Content, "\n", [global]),
    case Line =< length(Lines) of
        false -> error;
        true ->
            {Before, [Text | _]} = lists:split(Line - 1, Lines),
            case unicode:characters_to_list(Text) of
                Chars when is_list(Chars), Col - 1 =< length(Chars) ->
                    {ok, lists:sum([byte_size(B) + 1 || B <- Before]) + byte_size(unicode:characters_to_binary(lists:sublist(Chars, Col - 1)))};
                _ -> error
            end
    end.

-spec content_hash(binary()) -> string().
content_hash(Bin) ->
    Digest = crypto:hash(sha256, Bin),
    iolist_to_binary([io_lib:format("~2.16.0b", [B]) || <<B:8>> <= Digest]).

%% -------------------------------------------------------------------
%% Redaction (never leak credentials, URLs with passwords, or tokens)
%% -------------------------------------------------------------------

-spec redact_opt(string() | none) -> string() | none.
redact_opt(none) -> none;
redact_opt(S) -> redact_text(S).

-spec redact_text(string()) -> string().
redact_text(Bin) ->
    R1 = re:replace(Bin, "([a-zA-Z][a-zA-Z0-9+.-]*://[^:/@\\s]+:)[^@\\s]+(@)", "\\1<redacted>\\2", [global, {return, binary}]),
    R2 = re:replace(R1, "(?i)(password|passwd|secret|token|api_key)\\s*[:=]\\s*[^\\s,;'\"]+", "\\1=<redacted>", [global, {return, binary}]),
    R3 = re:replace(R2, "(?i)(Bearer\\s+)[^\\s,;'\"]+", "\\1<redacted>", [global, {return, binary}]),
    R3.

%% -------------------------------------------------------------------
%% Filtering, rendering, and JSON serialization
%% -------------------------------------------------------------------

-spec filter([diagnostic()], diag_filter()) -> [diagnostic()].
filter(Diags, Flt) ->
    [from D in Diags
     where match_opt(severity, D.severity, Flt),
           match_opt(phase, D.phase, Flt),
           match_opt(code, D.code, Flt),
           match_opt(file, D.file, Flt)
     select D].

-spec match_opt(atom(), severity() | phase() | string(), diag_filter()) -> boolean().
match_opt(Key, Val, Flt) ->
    case maps:find(Key, Flt) of
        error -> true;
        {ok, Expected} -> Val === Expected
    end.

-spec render_human(diagnostic()) -> string().
render_human(D) ->
    Start = D.range.start,
    iolist_to_binary([
        D.file, <<":">>, integer_to_binary(Start.line), <<":">>, integer_to_binary(Start.column),
        <<": ">>, atom_to_binary(D.severity), <<" [">>, D.code, <<"] ">>, D.message
    ]).

-spec to_map(diagnostic()) -> #{binary() => json_val()}.
to_map(D) ->
    Start = D.range.start,
    End = D.range.'end',
    #{
        <<"schema_version">> => D.schema_version,
        <<"code">> => D.code,
        <<"severity">> => atom_to_binary(D.severity),
        <<"phase">> => atom_to_binary(D.phase),
        <<"message">> => D.message,
        <<"file">> => D.file,
        <<"range">> => #{
            <<"start">> => #{<<"line">> => Start.line, <<"column">> => Start.column},
            <<"end">> => #{<<"line">> => End.line, <<"column">> => End.column}
        },
        <<"symbol">> => opt_to_json(D.symbol),
        <<"expected">> => opt_to_json(D.expected),
        <<"actual">> => opt_to_json(D.actual),
        <<"certainty">> => atom_to_binary(D.certainty),
        <<"related">> => [related_to_map(R) || R <- D.related],
        <<"fixes">> => [fix_to_map(F) || F <- D.fixes],
        <<"snapshot_id">> => opt_to_json(D.snapshot_id)
    }.

-spec opt_to_json(string() | none) -> binary() | null.
opt_to_json(none) -> null;
opt_to_json(B) -> B.

-spec related_to_map(related_span()) -> #{binary() => json_val()}.
related_to_map(R) ->
    #{
        <<"symbol">> => R.symbol,
        <<"kind">> => R.kind,
        <<"file">> => R.file,
        <<"line">> => R.line,
        <<"column">> => R.column
    }.

-spec fix_to_map(fix_action()) -> #{binary() => json_val()}.
fix_to_map(F) ->
    RangeJson = case F.range of
        none -> null;
        R ->
            S = R.start,
            E = R.'end',
            #{
                <<"start">> => #{<<"line">> => S.line, <<"column">> => S.column},
                <<"end">> => #{<<"line">> => E.line, <<"column">> => E.column}
            }
    end,
    #{
        <<"kind">> => atom_to_binary(F.kind),
        <<"message">> => F.message,
        <<"file">> => F.file,
        <<"range">> => RangeJson,
        <<"replacement">> => opt_to_json(F.replacement),
        <<"content_hash">> => opt_to_json(F.content_hash)
    }.

-spec to_json(diagnostic()) -> binary().
to_json(D) ->
    iolist_to_binary(json:encode(to_map(D))).
