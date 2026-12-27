%% Erlang only: a type and a record that the .ks take from here.
-define(SMALL, 3).
-type small() :: 0..?SMALL | none.
-record(limits, {low = 0 :: integer(), high = 10 :: pos_integer()}).
