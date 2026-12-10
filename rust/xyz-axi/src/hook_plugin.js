// xyz-axi managed ambient plugin
import { spawn } from "node:child_process";
const command = __XYZ_AXI_EXECUTABLE__;

function ambient(directory) {
  return new Promise((resolve) => {
    let output = "";
    let settled = false;
    const child = spawn(command, ["--xyz-axi-ambient-context"], {
      cwd: directory, shell: false, stdio: ["ignore", "pipe", "ignore"]
    });
    const finish = (value) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve(value);
    };
    const timer = setTimeout(() => { child.kill(); finish("xyz-axi ambient context timed out"); }, 10000);
    child.stdout.setEncoding("utf8");
    child.stdout.on("data", (chunk) => {
      output += chunk;
      if (output.length > 65536) { child.kill(); finish("xyz-axi ambient context exceeded its limit"); }
    });
    child.on("error", () => finish("xyz-axi ambient context could not start"));
    child.on("close", (code) => finish(code === 0 ? output.trim() : "xyz-axi ambient context failed"));
  });
}

function contextFor(directory) {
  const cache = new Map();
  return async (id) => {
    const key = id ?? "global";
    if (!cache.has(key)) cache.set(key, ambient(directory));
    return await cache.get(key);
  };
}

export default {
  id: "axi-xyz-axi",
  async setup(ctx) {
    const context = contextFor(ctx.location.directory);
    await ctx.session.hook("context", async (event) => {
      const text = await context(event.sessionID);
      if (text) event.system.push({ type: "text", text });
    });
  },
  async server({ directory }) {
    const context = contextFor(directory);
    return { "experimental.chat.system.transform": async (input, output) => {
      const text = await context(input.sessionID);
      if (text) output.system.push(text);
    }};
  },
};
