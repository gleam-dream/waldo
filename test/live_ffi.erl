-module(live_ffi).
-export([sh/1, write_file/2]).

sh(Command) ->
    unicode:characters_to_binary(os:cmd(binary_to_list(Command))).

write_file(Path, Data) ->
    ok = file:write_file(Path, Data),
    nil.
