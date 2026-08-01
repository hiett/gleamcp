%% OTP introspection helpers for the gleamcp test suite.
-module(gleamcp_test_ffi).

-export([sys_get_status/1, sys_suspend/1, sys_resume/1, count_children/1,
         process_info_message_queue/1]).

%% True when the process answers the OTP system message protocol.
sys_get_status(Pid) ->
    try sys:get_status(Pid, 500) of
        _ -> true
    catch
        _:_ -> false
    end.

sys_suspend(Pid) ->
    try
        sys:suspend(Pid, 500),
        true
    catch
        _:_ -> false
    end.

sys_resume(Pid) ->
    try
        sys:resume(Pid, 500),
        true
    catch
        _:_ -> false
    end.

%% Number of worker children currently under an OTP supervisor.
count_children(Pid) ->
    proplists:get_value(workers, supervisor:count_children(Pid), 0).

process_info_message_queue(Pid) ->
    {message_queue_len, N} = erlang:process_info(Pid, message_queue_len),
    N.
