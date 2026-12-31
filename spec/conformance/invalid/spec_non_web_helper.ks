-module(spec_non_web_helper).
-export([f/1]).
-enum kind { user, service }.
-spec f(#{name := string()}) -> binary().
f(R) -> R.header("x").
