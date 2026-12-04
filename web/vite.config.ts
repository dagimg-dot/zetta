import { defineConfig, loadEnv } from "vite";
import { viteSingleFile } from "vite-plugin-singlefile";
import solid from "vite-plugin-solid";

/** The session cookie for a token, as `sessionFor` in src/server/auth.zig computes it. */
async function sessionFor(token: string): Promise<string> {
	const bytes = (text: string) => new TextEncoder().encode(text);
	const hmac = { name: "HMAC", hash: "SHA-256" };
	const key = await crypto.subtle.importKey("raw", bytes(token), hmac, false, ["sign"]);
	const mac = new Uint8Array(await crypto.subtle.sign("HMAC", key, bytes("zetta session")));
	return Array.from(mac, (b) => b.toString(16).padStart(2, "0")).join("");
}

export default defineConfig(async ({ mode }) => {
	const env = loadEnv(mode, ".", "ZETTA_");
	// The zetta to proxy to; its session cookie is named after its port.
	const port = env.ZETTA_PORT || "1993";
	const session = env.ZETTA_TOKEN ? await sessionFor(env.ZETTA_TOKEN) : undefined;
	return {
		plugins: [solid(), viteSingleFile()],
		build: {
			target: "es2022",
			assetsInlineLimit: Number.MAX_SAFE_INTEGER,
			cssCodeSplit: false,
		},
		server: {
			proxy: {
				"/api": {
					target: `http://127.0.0.1:${port}`,
					changeOrigin: true,
					// Host is rewritten to the target above, so Origin has to follow or zetta refuses the call.
					headers: {
						origin: `http://127.0.0.1:${port}`,
						...(session ? { cookie: `zetta_${port}=${session}` } : {}),
					},
				},
			},
		},
	};
});
