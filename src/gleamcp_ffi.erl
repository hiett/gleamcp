-module(gleamcp_ffi).
-export([read_line/0]).

%% Read one line from stdin for the stdio transport.
read_line() ->
    case io:get_line("") of
        eof -> {error, nil};
        {error, _} -> {error, nil};
        Data when is_binary(Data) -> {ok, Data};
        Data when is_list(Data) -> {ok, unicode:characters_to_binary(Data)}
    end.
