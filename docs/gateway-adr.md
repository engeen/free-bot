# ADR 001 — Bridge gateway-aware CLI sessions

Accepted for implementation · 2026-12-29

The host supplies gateway settings and a short-lived signed authorization through the session resolver. The runner forwards authorization only through the child environment. Keep the gateway home independent of per-conversation FREE_AGENT_HOME. The host or standalone launcher owns daemon startup. The bot never stops a shared daemon.

Forward gateway_waiting and gateway_started as structured progress. Translate rate_limited, quota_exceeded and unavailable into localized terminal responses. Keep waiting time separate from the active CLI timeout and enforce a finite overall turn budget. A retry must not duplicate streamed output or tool execution. Preserve the original provider endpoint and usage in the audit import. Existing direct sessions keep their current transport.

Verify resumed sessions, pending questions, progress delivery, timeouts and cleanup on exceptions. The gateway ledger is authoritative for admission. Bot audit records support diagnostics and historical reporting.
