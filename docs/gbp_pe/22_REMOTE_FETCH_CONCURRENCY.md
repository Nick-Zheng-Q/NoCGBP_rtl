# Remote Fetch Concurrency

## Change Target

Problem: the fetch scoreboard admitted at most one request per remote source
and held all completion processing behind one remote-message notification.

Goal: permit two in-flight requests per remote source and absorb four staged
completion notifications without stalling request issue. Node readiness still
requires all of its remote requests to complete.

Scope: `scoreboard_prefetcher`, its fetch-subsystem and PE SPM integration, and
its Verilator unit and 4x4 system tests. Packet formats and the response
collector are unchanged.

Constraints: all state updates occur on the rising edge of `clk_i`; `rst_n_i`
is active-low synchronous reset. No request is duplicated, a completion is
retired once, and notification payload remains stable until accepted.

Validation: lint the production top and run the scoreboard unit test with
same-source parallel issue and notification-backpressure cases.

## Module Contract

`scoreboard_prefetcher` accepts adjacency records and tracks every remote
request until its completion. `MAX_PER_SOURCE_OUTSTANDING` bounds in-flight
requests sharing `(target_x,target_y)`. `REMOTE_MESSAGE_FIFO_DEPTH` buffers
completion notifications after staging writes.

A fetch request transfers when `fetch_req_valid_o && fetch_req_ready_i`.
A remote-message notification transfers when
`remote_message_valid_o && remote_message_ready_i`. Its payload remains
stable while valid is asserted and ready is low. Reset clears queued fetches,
in-flight state, and pending notifications.

The PE memory client assigned to `pull_server` must be driven only by the
server. A remote request is accepted from the NoC request FIFO when
`req_valid_i && req_ready_o`; the server then reads the target header and state
through memory client 4 before emitting one ordered META/DATA/DONE response.

## Verification Result

On 2026-07-23 the 12-case scoreboard suite and 9-case pull-server suite passed.
The optimized four-thread 4x4 model also completed the persistent Region
sequence `0 -> 1 -> 2 -> 0` with zero common-core failures and zero stream
errors. Region 0 completed in 135,601 cycles with scoreboard occupancy peaking
at eight and same-source occupancy peaking at two, so the regression exercised
the new concurrency rather than falling back to serialized issue.
