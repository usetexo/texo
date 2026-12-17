// texo opencode status plugin
// No shell interpolation; no events outside a Texo terminal or from ACP panels.
const TexoStatus = async ({ client, directory }) => {
  if (!process.env.TEXO_SESSION || process.env.TEXO_OPENCODE_PANEL) return {};
  const texo = __TEXO_BINARY__;
  let chain = Promise.resolve();
  let active;
  const tools = new Map();
  const report = (id, hook_event_name, extra = {}) => {
    chain = chain.then(async () => {
      if (!id) return;
      const response = await client.session.get({ path: { id } });
      const info = response.data;
      if (!info || info.parentID) return; // Subagents must never replace the root handle.
      if (hook_event_name === "SessionStart" || hook_event_name === "UserPromptSubmit") active = id;
      if (active && active !== id) return;
      active = id;
      const payload = { hook_event_name, session_id: id, cwd: info.directory || directory,
        session_title: info.title, ...extra };
      const child = Bun.spawn([texo, "hook", "--metadata-only", "--agent", "opencode"], {
        stdin: new Blob([JSON.stringify(payload)]), stdout: "ignore", stderr: "ignore"
      });
      const timer = setTimeout(() => child.kill(), 2000);
      try { await child.exited; } finally { clearTimeout(timer); }
    }).catch(() => {}); // Status reporting must never break an agent turn.
    return chain;
  };
  return {
    "chat.message": async (input) => { await report(input.sessionID, "UserPromptSubmit"); },
    "tool.execute.before": async (input, output) => {
      // Keep only the Agent's tool metadata until completion; never read or copy files.
      if (!input.callID) return;
      if (tools.size >= 256) tools.delete(tools.keys().next().value);
      tools.set(`${input.sessionID}\0${input.callID}`, { tool_name: input.tool, tool_input: output.args });
    },
    "tool.execute.after": async (input) => {
      const key = `${input.sessionID}\0${input.callID}`;
      const tool = tools.get(key) || { tool_name: input.tool, tool_input: input.args };
      tools.delete(key);
      await report(input.sessionID, "PostToolUse", tool);
    },
    event: async ({ event }) => {
      const p = event.properties || {};
      switch (event.type) {
        case "session.created":
          if (!p.info?.parentID) await report(p.info?.id, "SessionStart");
          break;
        case "session.updated":
          if (!p.info?.parentID && (!active || active === p.info?.id)) await report(p.info?.id, "SessionStart");
          break;
        case "session.idle":
          for (const key of tools.keys()) if (key.startsWith(`${p.sessionID}\0`)) tools.delete(key);
          await report(p.sessionID, "Stop"); break;

      }
    }
  };
};

// V2 terminal reporting runs in the client, never in its shared background server.
export default { id: "texo.status", setup() {}, server: TexoStatus };
