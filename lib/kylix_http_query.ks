%% Read-only HTTP/HTTPS REST JSON Query Provider (RFC #181 Stage E).
%%
%% Implements both `kylix_query_provider` and `kylix_stream` behaviours using
%% OTP's `inets`/`httpc` + `ssl` (zero external dependencies).
%%
%% Security and correctness:
%% - Marks `remote => true`: when `policy.allow_local === false`, rejects residual
%%   local operations instead of silently downloading the entire endpoint.
%% - Validates HTTP status codes (200..299 only); non-2xx fails explicitly, never
%%   returning an empty list.
%% - Enforces `timeout`, `max_bytes`, and `max_pages`.
%% - Redacts credentials in URLs and sensitive headers (`Authorization`, `Cookie`,
%%   `Token`, `Api-Key`) in diagnostics and `explain/3`.
%% - Supports envelope expansion (`items_path => <<"items">>`) and pagination via
%%   `Link: <url>; rel="next"` header or a custom `next_page` callback.
-module(kylix_http_query).
-behaviour(kylix_query_provider).
-behaviour(kylix_stream).

-export([
    json/1, json/2,
    get_json/1, get_json/2,
    next_link/1,
    redact_url/1, redact_headers/1,
    %% kylix_query_provider callbacks
    describe/2, capabilities/1, plan/3, execute/3,
    %% kylix_stream callbacks
    open/1, pull/1, message/2, close/1
]).

-export_type([options/0, http_error/0]).

-type json_value() :: kylix_json:json_value().
-type http_error() ::
    {http_limit, binary(), max_bytes | max_pages, pos_integer()}
    | {http_json_decode, binary(), tuple()}
    | {http_status, pos_integer(), binary()}
    | {http_error, binary(), atom() | binary() | tuple()}.

-type options() :: #{
    headers => [{binary() | charlist(), binary() | charlist()}],
    timeout => pos_integer(),
    max_bytes => pos_integer(),
    max_pages => pos_integer(),
    items_path => binary() | [binary()],
    array_as_rows => boolean(),
    next_page => fun((json_value(), [{binary(), binary()}]) -> {ok, binary() | charlist()} | done),
    policy => kylix_query_provider:policy()
}.

-define(DEFAULT_TIMEOUT, 10000).
-define(DEFAULT_MAX_BYTES, 16777216). %% 16 MiB
-define(DEFAULT_MAX_PAGES, 100).

%% --- Query source constructors (lazy; no network I/O until execution) ---

-spec json(binary() | charlist()) -> kylix_query_provider:source_descriptor().
json(Url) -> json(Url, #{}).

-spec json(binary() | charlist(), options()) -> kylix_query_provider:source_descriptor().
json(Url, Opts) when is_map(Opts) ->
    BinUrl = to_bin(Url),
    SafeUrl = redact_url(BinUrl),
    kylix_query_provider:source(?MODULE, {http_json, BinUrl, Opts}, #{
        schema => json,
        bounded => finite,
        replayable => replayable,
        ordering => unknown,
        policy => Opts?.policy ?? #{},
        name => SafeUrl
    }).

%% --- Direct single-request JSON fetch ---

-spec get_json(binary() | charlist()) -> {ok, json_value(), [{binary(), binary()}]} | {error, http_error()}.
get_json(Url) -> get_json(Url, #{}).

-spec get_json(binary() | charlist(), options()) -> {ok, json_value(), [{binary(), binary()}]} | {error, http_error()}.
get_json(Url, Opts) when is_map(Opts) ->
    ensure_httpc(),
    BinUrl = to_bin(Url),
    SafeUrl = redact_url(BinUrl),
    Timeout = Opts?.timeout ?? ?DEFAULT_TIMEOUT,
    MaxBytes = Opts?.max_bytes ?? ?DEFAULT_MAX_BYTES,
    ReqHeaders = [{to_charlist(K), to_charlist(V)} || {K, V} <- (Opts?.headers ?? [])],
    Request = {to_charlist(BinUrl), ReqHeaders},
    HttpOpts = [{timeout, Timeout}, {connect_timeout, Timeout}] ++
        case BinUrl of <<"http://", _/binary>> -> [{ssl, []}]; _ -> [] end,
    case httpc:request(get, Request, HttpOpts, [{body_format, binary}]) of
        {ok, {{_, Status, _}, RespHeaders, Body}} when Status >= 200, Status =< 299 ->
            case byte_size(Body) > MaxBytes of
                true -> {error, {http_limit, SafeUrl, max_bytes, MaxBytes}};
                false ->
                    NormHeaders = [{string:lowercase(to_bin(K)), to_bin(V)} || {K, V} <- RespHeaders],
                    case kylix_json:decode(Body) of
                        {ok, Val} -> {ok, Val, NormHeaders};
                        {error, Reason} -> {error, {http_json_decode, SafeUrl, Reason}}
                    end
            end;
        {ok, {{_, Status, _}, _RespHeaders, _Body}} ->
            {error, {http_status, Status, SafeUrl}};
        {error, Reason} ->
            {error, {http_error, SafeUrl, kylix_query_provider:redact(Reason)}}
    end.

%% --- kylix_query_provider callbacks ---

-spec describe(kylix_query_provider:source_descriptor(), kylix_query_provider:context()) ->
    {ok, kylix_query_provider:source_metadata()}.
describe(Src, _Context) ->
    {ok, #{
        name => Src.name,
        schema => json,
        bounded => finite,
        replayable => replayable,
        ordering => unknown,
        estimated_cardinality => unknown,
        remote => true,
        dialect => http_json
    }}.

-spec capabilities(kylix_query_provider:source_metadata()) -> kylix_query_provider:capabilities().
capabilities(_Meta) ->
    kylix_query_provider:default_capabilities().

-spec plan(kylix_query_provider:source_descriptor(), kylix_query_provider:logical_plan(), kylix_query_provider:context()) ->
    {ok, kylix_query_provider:physical_plan(), kylix_query_provider:logical_plan(), kylix_query_provider:guarantees()}.
plan(Src, LogicalOps, _Context) ->
    {ok, Src, LogicalOps, #{ordered => false, distinct => false, bounded => true}}.

-spec execute(kylix_query_provider:physical_plan(), [P], kylix_query_provider:context()) ->
    {ok, kylix_stream:pipeline()} when P :: term().
execute(Src, _BoundParams, _Context) ->
    {ok, [{?MODULE, kylix_query_provider:args_of(Src)}]}.

%% --- kylix_stream callbacks (fetches pages on demand) ---

-record state {
    next_url: binary | done = done,
    pending: [json_value] = [],
    pages: non_neg_integer = 0,
    max_pages: pos_integer = 100,
    opts: options = #{}
}.

-spec open({'http_json', binary(), options()}) -> {ok, #state{}}.
open({http_json, Url, Opts}) ->
    {ok, #state{
        next_url = Url,
        max_pages = Opts?.max_pages ?? ?DEFAULT_MAX_PAGES,
        opts = Opts
    }}.

-spec pull(#state{}) -> kylix_stream:answer().
pull(#state{pending = [Item | Rest]} = S) ->
    {items, [Item], S#state{pending = Rest}};
pull(#state{next_url = done}) ->
    done;
pull(#state{pages = Pages, max_pages = MaxPages, next_url = Url}) when Pages >= MaxPages ->
    {error, {http_limit, redact_url(Url), max_pages, MaxPages}};
pull(#state{next_url = Url, pages = Pages, opts = Opts} = S) ->
    case get_json(Url, Opts) of
        {ok, Val, Headers} ->
            Rows = extract_rows(Val, Opts),
            Next = next_page_url(Val, Headers, Opts),
            case Rows of
                [] ->
                    pull(S#state{next_url = Next, pages = Pages + 1});
                [First | Tail] ->
                    {items, [First], S#state{next_url = Next, pending = Tail, pages = Pages + 1}}
            end;
        {error, _} = Err ->
            Err
    end.

-spec message(Msg, #state{}) -> ignore when Msg :: term().
message(_, _) -> ignore.

-spec close(#state{}) -> ok.
close(_) -> ok.

%% --- Helpers ---

-spec extract_rows(json_value(), options()) -> [json_value()].
extract_rows(Val, Opts) ->
    case Opts?.items_path ?? none of
        none ->
            case is_list(Val) andalso (Opts?.array_as_rows ?? true) of
                true -> Val;
                false -> [Val]
            end;
        Path when is_binary(Path) ->
            extract_rows_path(Val, [Path]);
        Path when is_list(Path) ->
            extract_rows_path(Val, Path)
    end.

-spec extract_rows_path(json_value(), [binary()]) -> [json_value()].
extract_rows_path(Val, []) ->
    is_list(Val) ? Val : [Val];
extract_rows_path(Val, [Key | Rest]) when is_map(Val) ->
    case maps:find(Key, Val) of
        {ok, Sub} -> extract_rows_path(Sub, Rest);
        error -> []
    end;
extract_rows_path(_, _) ->
    [].

-spec next_page_url(json_value(), [{binary(), binary()}], options()) -> binary() | done.
next_page_url(Val, Headers, Opts) ->
    case Opts?.next_page ?? none of
        Fn when is_function(Fn, 2) ->
            case Fn(Val, Headers) of
                {ok, NextUrl} -> to_bin(NextUrl);
                done -> done
            end;
        _ ->
            case next_link(Headers) of
                {ok, NextUrl} -> NextUrl;
                none -> done
            end
    end.

%% Parse RFC 8288 `Link: <url>; rel="next"` header.
-spec next_link([{binary(), binary()}]) -> {ok, binary()} | none.
next_link(Headers) ->
    Links = [V || {K, V} <- Headers, string:lowercase(to_bin(K)) === <<"link">>],
    find_next_link(Links).

-spec find_next_link([binary()]) -> {ok, binary()} | none.
find_next_link([]) -> none;
find_next_link([Header | Rest]) ->
    Parts = binary:split(Header, <<",">>, [global]),
    case [U || P <- Parts,
               re:run(P, "rel\\s*=\\s*\"?next\"?", [{capture, none}, caseless]) === match,
               {match, [U]} <- [re:run(P, "<([^>]+)>", [{capture, all_but_first, binary}])]] of
        [Next | _] -> {ok, Next};
        [] -> find_next_link(Rest)
    end.

-spec redact_url(binary() | charlist()) -> binary().
redact_url(Url) ->
    kylix_native_deps:redact_url(to_bin(Url)).

-spec redact_headers([{binary() | charlist(), binary() | charlist()}]) -> [{binary(), binary()}].
redact_headers(Headers) ->
    [begin
        KB = to_bin(K),
        KL = string:lowercase(KB),
        Sensitive = lists:any(fun(Sub) -> binary:match(KL, Sub) !== nomatch end,
            [<<"authorization">>, <<"cookie">>, <<"token">>, <<"api-key">>, <<"apikey">>, <<"secret">>]),
        {KB, Sensitive ? <<"[REDACTED]">> : to_bin(V)}
     end || {K, V} <- Headers].

-spec ensure_httpc() -> ok.
ensure_httpc() ->
    _ = application:ensure_all_started(ssl),
    _ = application:ensure_all_started(inets),
    ok.

-spec to_bin(binary() | charlist()) -> binary().
to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).

-spec to_charlist(binary() | charlist()) -> charlist().
to_charlist(L) when is_list(L) -> L;
to_charlist(B) when is_binary(B) -> unicode:characters_to_list(B).
