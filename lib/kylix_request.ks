%% What a request of kylix_flash does: Req.form(), Req.reply(201, ~"made"). See docs/FLASH.md.
%% A module with routes has these methods; another one asks for them: -use_helper([kylix_request, kylix_response]).
-module(kylix_request).
-type_helper(request).
-export([new/2, new/3, header/2, cookie/2, body/1, form/1, json/1, json/2, session/1, principal/1, incoming/1, protocols/1]).
-export([reply/2, reply/3, render/2, render/3, redirect/2, redirect/3, abort/2, abort/3, url_for/2, url_for/3]).

-type request() :: kylix_flash:request().
-type reply() :: kylix_flash:reply().
-type arg_value() :: binary() | integer() | float() | atom() | charlist().
-type option_value() :: binary() | integer() | float() | boolean() | atom() | list() | map() | tuple() | function() | pid() | reference().
-type options() :: #{module => module(), form => #{binary() => binary()}, json => json:encode_value(), body => binary(), headers => [{iodata(), iodata()}],
    session => kylix_flash:session(), args => #{atom() => arg_value()}, atom() => option_value()}.

%% A request for a test, without a server: vote:index(kylix_request:new(post, "/", #{form => #{~"vote" => ~"a"}})).
%% With module, url_for knows its routes; the other options are those of kylix_flash:run/2.
-spec new(Method :: atom(), Target :: iodata(), options()) -> request().
new(Method, Target, Options ?= #{}) ->
    App0 = case Options of #{module := M} -> kylix_flash:app(M, Options.without([module])); _ -> Options#{routes => [], keys => [], error_handlers => #{}, before => [], 'after' => [], events => #{}} end,
    App = App0.keys === [] ? App0#{keys := [crypto:strong_rand_bytes(32)]} : App0,
    {Type, Body} = case Options of
        #{form := Form} -> {[{"content-type", "application/x-www-form-urlencoded"}], iolist_to_binary(uri_string:compose_query(Form.to_list()))};
        #{json := Value} -> {[{"content-type", "application/json"}], Value.to_json()};
        _ -> {[], Options?.body ?? ""}
    end,
    Session = case Options of
        #{session := Data} -> [{"cookie", ["session=", kylix_flash:sign(App.keys, "session", Data.to_json())]}];
        _ -> []
    end,
    Environ = kylix_flash:environ(atom_to_binary(Method).upper(), Target, Type ++ Session ++ (Options?.headers ?? []), Body),
    Req = kylix_flash:received(App, Environ),
    Req#{args := Options?.args ?? #{}, query := kylix_flash:query(Environ."QUERY_STRING")}.

-spec header(request(), iodata()) -> undefined | binary().
header(Self, Name) -> kylix_flash:header(Name, Self).

-spec cookie(request(), iodata()) -> undefined | binary().
cookie(Self, Name) -> kylix_flash:cookie(Name, Self).

-spec body(request()) -> binary().
body(Self) -> kylix_flash:body(Self).

%% The protocols that a WebSocket offers. The one that f.before chooses goes back: {ok, Req#{protocol => P}}.
-spec protocols(request()) -> [binary()].
protocols(Self) -> [P.trim() || P <- (Self.header("sec-websocket-protocol") ?? "").split(","), P !== ""].

%% The source of a kylix_stream: kylix_stream:each(Req.incoming(), F).
-spec incoming(request()) -> kylix_stream:pipeline().
incoming(Self) -> kylix_flash:incoming(Self).

-spec form(request()) -> #{binary() => binary()}.
form(Self) -> kylix_flash:form(Self).

%% The value of the JSON of the body. What is no JSON is answered with 400.
-spec json(request()) -> json:decode_value().
json(Self) -> kylix_flash:json_body(Self).

%% Req.json(vote()), with a type, is this one.
-spec json(request(), (json:decode_value) -> {ok, T} | {[E], #{}}) -> T when T :: term(), E :: term().
json(Self, To) -> kylix_flash:json_body(Self, To).

-spec session(request()) -> #{binary() => json:decode_value()}.
session(Self) -> kylix_flash:session(Self).

-spec principal(request()) -> kylix_security:principal().
principal(Self) ->
    case kylix_security:principal_of(Self) of
        {ok, P} -> P;
        {error, unauthenticated} -> error(unauthenticated)
    end.

-spec reply(request(), kylix_flash:response()) -> reply().
reply(_, Response) -> kylix_response:new(Response).

-spec reply(request(), kylix_flash:status(), kylix_flash:response()) -> reply().
reply(_, Status, Body) -> kylix_response:new({Status, Body}).

-spec render(request(), Template :: atom() | unicode:chardata(), kylix_template:values()) -> reply().
render(_, Name, Values ?= #{}) -> kylix_response:new(kylix_flash:render(Name, Values)).

-spec redirect(request(), unicode:chardata(), kylix_flash:status()) -> reply().
redirect(_, Location, Status ?= 302) -> kylix_response:new(kylix_flash:redirect(Location, Status)).

%% Leaves the function, with this status or this answer.
-spec abort(request(), kylix_flash:status()) -> no_return().
abort(_, Status) -> kylix_flash:abort(Status).

-spec abort(request(), kylix_flash:status(), kylix_flash:response()) -> no_return().
abort(_, Status, Response) -> kylix_flash:abort(Status, Response).

-spec url_for(request(), Function :: atom() | {module(), atom()}, #{atom() => arg_value()}) -> binary().
url_for(_, Function, Args ?= #{}) -> kylix_flash:url_for(Function, Args).
