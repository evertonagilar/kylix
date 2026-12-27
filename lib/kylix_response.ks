%% What an answer of kylix_flash does: Req.render(page, #{}).status(503).add_header("Cache-Control", "no-store").
%% Each function gives another answer; the one before stays as it was. See docs/FLASH.md.
-module(kylix_response).
-type_helper(response).
-export([new/1, status/2, add_header/3, set_cookie/3, set_cookie/4, delete_cookie/2, set_session/2]).

-type reply() :: kylix_flash:reply().

%% From anything that a function of a route may give
-spec new(kylix_flash:response()) -> reply().
new(Response) ->
    {Status, Headers, Body} = kylix_flash:response(Response, 200),
    #{'__type__' => response, status => Status, headers => Headers, body => Body}.

-spec status(reply(), kylix_flash:status()) -> reply().
status(Self, Status) ->
    case kylix_flash:no_body(Status) of
        true ->
            Rest = [H || {N, _} = H <- Self.headers, string:lowercase(N) not in [~"content-type", ~"content-length", ~"x-content-type-options"]],
            Self#{status := Status, headers := Rest, body := []};
        false -> Self#{status := Status}
    end.

-spec add_header(reply(), iodata(), unicode:chardata()) -> reply().
add_header(Self, Name, Value) -> new(kylix_flash:add_header(Self, Name, Value)).

-spec set_cookie(reply(), iodata(), iodata(), kylix_flash:cookie_options()) -> reply().
set_cookie(Self, Name, Value, Options ?= #{}) -> new(kylix_flash:set_cookie(Self, Name, Value, Options)).

-spec delete_cookie(reply(), iodata()) -> reply().
delete_cookie(Self, Name) -> new(kylix_flash:delete_cookie(Self, Name)).

%% The session goes signed to the browser: who has it can read it, but not change it.
-spec set_session(reply(), kylix_flash:session()) -> reply().
set_session(Self, Session) -> new(kylix_flash:set_session(Self, Session)).
