# Event Streams captures

Raw output from real GitHub Event Streams, for parser and decoding fixtures. None of these files holds a token.

- `sse-520.headers`, `sse-520.raw`: the response headers and the raw SSE body of a 24 minute stream on haacked/switchboard#520 (2026-11-24). Keep-alives only.
- `sse-posthog.raw`: a raw SSE stream on PostHog/posthog#141619 (2026-11-24) with four check suite events, the last four in `listen-posthog.jsonl`.
- `listen-posthog.jsonl`: the events that `gh event listen` printed for the same PR, one CloudEvent per line.
- `sse-543.raw`: a raw SSE stream on haacked/switchboard#543 (2026-11-25) with `head.changed`, check suite, and `state.changed` events, ending in `github.stream.end` `subscription_ended` `deleted`.
- `sse-197-deleted.raw`: `curl -i` of a stream on haacked/switchboard#197 (2026-11-25): headers, keep-alives, and the `github.stream.end` that a DELETE of the subscription sent.
