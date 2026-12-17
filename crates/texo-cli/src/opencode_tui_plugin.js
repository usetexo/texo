// texo opencode status plugin
// Runs in each V2 terminal client: shared servers must never own TEXO_SESSION.
export default {
  id: "texo.terminal-status",
  setup(api) {
    if (!process.env.TEXO_SESSION || process.env.TEXO_OPENCODE_PANEL) return;
    const texo = __TEXO_BINARY__;
    let chain = Promise.resolve();
    const tools = new Map();
    let active;
    let stopped = false;
    const current = () => {
      const route = api.ui.router.current();
      return route.type === "session" ? route.sessionID : undefined;
    };
    const report = (id, hook_event_name, extra = {}) => {
      chain = chain.then(async () => {
        if (stopped || !id || current() !== id) return;
        const info = await api.client.session.get({ sessionID: id });
        if (stopped || current() !== id || !info || info.parentID) return;
        const child = Bun.spawn([texo, "hook", "--metadata-only", "--agent", "opencode"], {
          stdin: new Blob([JSON.stringify({ hook_event_name, session_id: id,
            cwd: info.location?.directory, session_title: info.title, ...extra })]),
          stdout: "ignore", stderr: "ignore"
        });
        const timer = setTimeout(() => child.kill(), 2000);
        try { await child.exited; } finally { clearTimeout(timer); }
      }).catch(() => {});
      return chain;
    };
    const sync = () => {
      const id = current();
      if (active === id) return;
      active = id;
      tools.clear();
      if (id) void report(id, "SessionStart");
    };
    const unlisten = api.data.listen(({ details: event }) => {
      sync();
      const p = event.data || {};
      const id = p.sessionID || p.form?.sessionID;
      if (!id || current() !== id) return;
      switch (event.type) {
        case "session.tool.input.started":
          if (tools.size >= 256) tools.delete(tools.keys().next().value);
          tools.set(p.id, { tool_name: p.name }); break;
        case "session.inbox.enqueued": void report(id, "UserPromptSubmit"); break;
        case "session.tool.called":
          if (tools.has(p.id)) tools.get(p.id).tool_input = p.input;
          break;
        case "session.tool.success": {
          const tool = tools.get(p.id);
          tools.delete(p.id);
          if (tool) void report(id, "PostToolUse", tool);
          break;
        }
        case "session.tool.failed": tools.delete(p.id); break;
        case "session.execution.succeeded": case "session.execution.interrupted":
          tools.clear(); void report(id, "Stop"); break;

      }
    });
    // Route changes aren't server events (including resuming an idle conversation).
    const timer = setInterval(sync, 500);
    sync();
    return () => { stopped = true; clearInterval(timer); unlisten(); };
  }
};
