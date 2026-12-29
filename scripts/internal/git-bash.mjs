import { existsSync } from "node:fs";
import { win32 } from "node:path";

// Windows searches the working directory before PATH. Resolve a Git for
// Windows installation explicitly instead of launching the WSL bash stub.
export function resolveBash({ platform = process.platform, env = process.env, exists = existsSync } = {}) {
  if (platform !== "win32") return "bash";

  const path = Object.entries(env).find(([name]) => name.toLowerCase() === "path")?.[1] ?? "";
  const roots = [
    env.ProgramW6432 && win32.join(env.ProgramW6432, "Git"),
    env.ProgramFiles && win32.join(env.ProgramFiles, "Git"),
    env["ProgramFiles(x86)"] && win32.join(env["ProgramFiles(x86)"], "Git"),
    env.LOCALAPPDATA && win32.join(env.LOCALAPPDATA, "Programs", "Git"),
    ...path.split(";").map(entry => {
      const directory = entry.trim().replace(/^"(.*)"$/, "$1");
      if (!/^[a-z]:[\\/]/i.test(directory)) return undefined;
      if (/[\\/]usr[\\/]bin$/i.test(directory)) return win32.dirname(win32.dirname(directory));
      if (/[\\/](?:cmd|bin)$/i.test(directory)) return win32.dirname(directory);
      return undefined;
    }),
  ];

  for (const root of roots) {
    if (!root || !/^[a-z]:[\\/]/i.test(root)) continue;
    const bash = win32.join(root, "bin", "bash.exe");
    if (exists(bash) && exists(win32.join(root, "cmd", "git.exe"))) return bash;
  }
  throw new Error("Git Bash was not found; install Git for Windows or put its cmd directory on PATH");
}
