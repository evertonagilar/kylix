%%%-------------------------------------------------------------------
%%% Kylix Structured Diagnostics (#190)
%%% Single source of truth for compiler and semantic diagnostics:
%%% stable KYLIX-* codes, UTF-8 1-based ranges, expected/actual evidence,
%%% secret redaction, human rendering, and deterministic JSON encoding.
%%%-------------------------------------------------------------------
-module(kylix_diag).
-export([
    new/1, from_semantic_diag/2, from_ks_error/2,
    render_human/1, to_map/1, to_json/1,
    filter/2, catalog/0, redact_text/1,
    content_hash/1, make_fix/4
]).
-export_type([
    severity/0, phase/0, certainty/0, range/0,
    related_span/0, fix_kind/0, fix_action/0,
    diagnostic/0, diag_filter/0, catalog_entry/0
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
    summary := string()
}.
-type json_val() :: binary() | integer() | boolean() | null | [json_val()] | #{binary() => json_val()}.

%% -------------------------------------------------------------------
%% Catalog of stable diagnostic codes
%% -------------------------------------------------------------------

-spec catalog() -> [catalog_entry()].
catalog() ->
    [
        #{code => "KYLIX-SPEC-MISSING", phase => type, severity => error,
          summary => "Function is missing a mandatory -spec annotation (#165)"},
        #{code => "KYLIX-TYPE-FORBIDDEN", phase => type, severity => error,
          summary => "Direct any() or term() is forbidden in .ks contracts (#165)"},
        #{code => "KYLIX-TYPE-ARG", phase => type, severity => error,
          summary => "Argument type does not match callee contract"},
        #{code => "KYLIX-TYPE-STRING-BOUNDARY", phase => type, severity => error,
          summary => "UTF-8 string() passed where OTP charlist() is required"},
        #{code => "KYLIX-TYPE-RETURN", phase => type, severity => error,
          summary => "Function return value does not match declared -spec"},
        #{code => "KYLIX-ROUTE-INLINE", phase => parse, severity => error,
          summary => "Inline route syntax removed; declare -route in module header (#187)"},
        #{code => "KYLIX-ROUTE-INVALID", phase => resolve, severity => error,
          summary => "Malformed or duplicate -route attribute or missing handler"},
        #{code => "KYLIX-PARSE-ERROR", phase => parse, severity => error,
          summary => "Syntax error while scanning or parsing source"},
        #{code => "KYLIX-E0401", phase => build, severity => error,
          summary => "Dynamic database URL or missing native driver dependency (#166)"},
        #{code => "KYLIX-SQL-REMOVED-API", phase => resolve, severity => error,
          summary => "Textual SQL API removed; use -sql, Kylix Query, kylix_db_migration or the typed admin API (#239)"},
        #{code => "KYLIX-REF-UNKNOWN", phase => resolve, severity => warning,
          summary => "Dynamic or unresolved reference cannot be verified statically"},
        #{code => "KYLIX-EFFECT-MISMATCH", phase => effect, severity => error,
          summary => "Declared effect does not cover observed or transitive effects (#194)"},
        #{code => "KYLIX-CONTRACT-FALSE", phase => contract, severity => error,
          summary => "Precondition or postcondition is provably false (#195)"},
        #{code => "KYLIX-MAILBOX-MISMATCH", phase => mailbox, severity => error,
          summary => "Message sent to typed pid does not match mailbox contract (#196)"},
        #{code => "KYLIX-DIAG-GENERAL", phase => lint, severity => warning,
          summary => "General compiler or semantic diagnostic"}
    ].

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
    snapshot_id => string() | none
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

-spec from_semantic_diag(#{file := erlang:string(), line := pos_integer(), column := pos_integer(), message := erlang:string()}, string() | none) -> diagnostic().
from_semantic_diag(D, SnapId) ->
    Msg = unicode:characters_to_binary(D.message),
    File = unicode:characters_to_binary(D.file),
    {Code, Phase, Sev, Fixes} = classify_message(Msg),
    new(#{
        code => Code,
        severity => Sev,
        phase => Phase,
        message => Msg,
        file => File,
        line => D.line,
        column => D.column,
        certainty => inferred,
        fixes => Fixes,
        snapshot_id => SnapId
    }).

-spec from_ks_error({pos_integer(), pos_integer(), erlang:string()}, string() | erlang:string()) -> diagnostic().
from_ks_error({Line, Col, MsgChars}, File0) ->
    Msg = unicode:characters_to_binary(MsgChars),
    File = unicode:characters_to_binary(File0),
    {Code, Phase, Sev, Fixes} = classify_message(Msg),
    new(#{
        code => Code,
        severity => Sev,
        phase => Phase,
        message => Msg,
        file => File,
        line => Line,
        column => Col,
        certainty => proven,
        fixes => Fixes
    }).

-spec classify_message(string()) -> {string(), phase(), severity(), [fix_action()]}.
classify_message(Msg) ->
    case has(Msg, "query_sql/3 was removed") orelse has(Msg, "exec_sql/3 was removed") of
        true -> {"KYLIX-SQL-REMOVED-API", resolve, error,
                 [manual_fix("Declare the statement with -sql and call kylix_db:query/2,3 or kylix_db:exec/2,3")]};
        false -> classify_other(Msg)
    end.

-spec classify_other(string()) -> {string(), phase(), severity(), [fix_action()]}.
classify_other(Msg) ->
    case true of
        _ when Msg =:= <<>> ->
            {"KYLIX-DIAG-GENERAL", lint, warning, []};
        _ ->
            case has(Msg, "missing -spec") orelse has(Msg, "must have a -spec") of
                true ->
                    {"KYLIX-SPEC-MISSING", type, error,
                     [manual_fix("Add a concrete -spec annotation (avoid direct any()/term())")]};
                false ->
                    case has(Msg, "not allowed in .ks") of
                        true ->
                            {"KYLIX-TYPE-FORBIDDEN", type, error,
                             [manual_fix("Replace direct any()/term() with a concrete type or polymorphic 'when T :: term()'")]};
                        false ->
                            case has(Msg, "inline route syntax") of
                                true ->
                                    {"KYLIX-ROUTE-INLINE", parse, error,
                                     [manual_fix("Move the route declaration to -route({\"/path\", [method], handler}). in the module header")]};
                                false ->
                                    case has(Msg, "requires an explicit policy") of
                                        true -> {"KYLIX-SEC-MISSING-POLICY", resolve, error,
                                                 [manual_fix("Add an explicit policy => public | deny | <policy_name> to -route")]};
                                        false ->
                                            case has(Msg, "unknown -policy") of
                                                true -> {"KYLIX-SEC-UNKNOWN-POLICY", resolve, error, []};
                                                false ->
                                                    case has(Msg, "invalid principal_kind") of
                                                        true -> {"KYLIX-SEC-INVALID-PRINCIPAL", resolve, error,
                                                                 [manual_fix("Use a valid principal_kind: user, service, agent, or service_account")]};
                                                        false ->
                                                            case has(Msg, "-auth") orelse has(Msg, "-policy") of
                                                                true -> {"KYLIX-SEC-INVALID-ATTR", parse, error, []};
                                                                false ->
                                                                    case has(Msg, "-route") of
                                                                        true -> {"KYLIX-ROUTE-INVALID", resolve, error, []};
                                                                        false ->
                                                                            case has(Msg, "E0401") of
                                                                                true -> {"KYLIX-E0401", build, error, []};
                                                                                false ->
                                                                                    case has(Msg, "charlist") of
                                                                                        true ->
                                                                                            {"KYLIX-TYPE-STRING-BOUNDARY", type, error,
                                                                                             [manual_fix("Convert UTF-8 string() with .to_charlist() when calling OTP APIs expecting charlist()")]};
                                                                                        false ->
                                                                                            case has(Msg, "syntax error") of
                                                                                                true -> {"KYLIX-PARSE-ERROR", parse, error, []};
                                                                                                false -> {"KYLIX-DIAG-GENERAL", lint, error, []}
                                                                                            end
                                                                                    end
                                                                            end
                                                                    end
                                                            end
                                                    end
                                            end
                                    end
                            end
                    end
            end
    end.

-spec has(string(), string()) -> boolean().
has(Haystack, Needle) ->
    binary:match(Haystack, Needle) =/= nomatch.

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
