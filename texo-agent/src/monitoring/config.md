The bundled collector requires Python 3 standard library only:

    python3 collector.py --config monitor.json --output samples --rounds 1

Configuration example (replace URLs, names and commands using actual project evidence):

```json
{
  "roles": {
    "api": [{"name":"health","type":"http","url":"http://127.0.0.1:4680/health","expected_status":200}],
    "track": [{"name":"health","type":"http","url":"http://127.0.0.1:9090/ping","expected_status":200}]
  },
  "targets": [{"name":"api002","role":"api"}],
  "heartbeat_seconds": 60
}
```

Each target selects exactly its role's probes or supplies an explicit probes array. HTTP is GET only, timeout_seconds defaults to 5 (maximum 60), response bodies are hashed rather than printed. HTTP status is an observation; adjust expected_status to the actual endpoint contract.

A command probe uses an argv array, never a shell string. It must emit JSON. Use result_path (an array of object keys or array indices, such as ["results",0]) for a remote wrapper. Nonzero wrapper exit_code, an empty result, fatal/error fields, invalid JSON or a timeout make collection_status=failed and health=unknown. If a service is deliberately absent on a role, use type=not_applicable instead of running an inapplicable command.

Commands can explicitly emit collection_status (ok/failed/not_applicable), health (healthy/unhealthy/unknown/not_applicable), and measurements. Without an explicit health result or assertions, a successful collection remains health=unknown. Optional assertions are objects {path:["measurements","memory_pct"], op:"lt", expected:85}; supported ops: eq, ne, lt, le, gt, ge. A missing assertion field fails collection rather than inventing a measurement. Expectations must come from the real service contract or an agreed operational threshold. Stage-specific expected stopped containers belong in project configuration.

Use kind to label observations (for example instantaneous_connections, configured_weight, window_requests), and source to identify the observation system. Include window bounds in the command's measurements for window counts. The collector never infers a configured weight or request count from connections.

Raw samples append to samples.jsonl (0600) in a private output directory, with collection and target timestamps. Summary changes compare health, collection status and an explicit stage; ordinary resource fluctuations do not create repeated alerts. summary.json stores the current summary; stdout emits TEXO_MONITOR_EVENT JSON changes or heartbeat summaries, not all raw samples. With shell monitor_output=true these lines wake the model before the command finishes; other output does not trigger model polling. Optional --rounds (1–1000) and --interval (1–3600 seconds) are bounded; long runs should use shell yielding. Exit 2 means at least one collection failed, exit 1 means an observed unhealthy service, exit 0 only means neither occurred (unknown health can still exist). Explicit TEXO_CHECK_RESULT output checks collection success; it does not certify all service health.
