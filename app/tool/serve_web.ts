// 把 Flutter 的 web 构建目录用 bun 本地起出来，方便直接打开看。
//
//   bun run tool/serve_web.ts [端口]
//
// 只服务 app/build/web 里的静态文件；找不到的路径回 index.html，
// 这样 Flutter 的路由不出问题。
import { join, normalize } from "node:path";

const root = join(import.meta.dir, "..", "build", "web");
const port = Number(process.argv[2] ?? 8788);

const types: Record<string, string> = {
  ".html": "text/html; charset=utf-8",
  ".js": "application/javascript; charset=utf-8",
  ".mjs": "application/javascript; charset=utf-8",
  ".json": "application/json; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".wasm": "application/wasm",
  ".png": "image/png",
  ".svg": "image/svg+xml",
  ".ttf": "font/ttf",
  ".otf": "font/otf",
  ".ico": "image/x-icon",
};

const server = Bun.serve({
  port,
  async fetch(request) {
    const url = new URL(request.url);
    let path = decodeURIComponent(url.pathname);
    if (path === "/") path = "/index.html";

    // 防目录穿越：规范化后必须仍在 root 之内。
    const file = normalize(join(root, path));
    if (!file.startsWith(normalize(root))) {
      return new Response("forbidden", { status: 403 });
    }

    const handle = Bun.file(file);
    if (!(await handle.exists())) {
      // Flutter 的入口都是 index.html；找不到就回退。
      const index = Bun.file(join(root, "index.html"));
      if (await index.exists()) {
        return new Response(index, {
          headers: { "content-type": "text/html; charset=utf-8" },
        });
      }
      return new Response("not found", { status: 404 });
    }

    const ext = file.slice(file.lastIndexOf("."));
    return new Response(handle, {
      headers: { "content-type": types[ext] ?? "application/octet-stream" },
    });
  },
});

console.log(`Serving ${root}`);
console.log(`  http://localhost:${server.port}`);
