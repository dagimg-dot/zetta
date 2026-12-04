import { signInCsp } from "./csp";

/** Where the server writes a notice; see `notice_slot` in src/server/handlers.zig. */
export const noticeSlot = "<!--notice-->";

const stylesheet = '<link rel="stylesheet" href="./signin.css" />';

/** The page as served: `css` inlined, comments other than the notice slot dropped. */
export function assemble(html: string, css: string): string {
	if (!html.includes(stylesheet)) throw new Error("signin/index.html no longer links signin.css");
	const slots = html.split(noticeSlot).length - 1;
	if (slots !== 1) throw new Error(`signin/index.html needs one notice slot, found ${slots}`);
	if (/\sstyle\s*=/i.test(html))
		throw new Error("the sign-in page's policy allows no style attributes; use a class");
	return html
		.replace(stylesheet, `<style>${css}</style>`)
		.replace(/<!--(?!notice-->)[\s\S]*?-->\s*/g, "")
		.replace(/\n\s*/g, "\n");
}

/** Bun resolves a font's path but leaves it a file, and the binary serves only the page. */
async function inlineFonts(css: string): Promise<string> {
	let out = css;
	for (const [whole, path] of css.matchAll(/url\(\s*["']?([^)"']+\.woff2)["']?\s*\)/g)) {
		const font = Buffer.from(await Bun.file(path ?? "").arrayBuffer()).toString("base64");
		out = out.replace(whole, `url(data:font/woff2;base64,${font})`);
	}
	return out;
}

if (import.meta.main) {
	const built = await Bun.build({ entrypoints: ["signin/signin.css"], minify: true });
	if (!built.success) throw new AggregateError(built.logs, "signin.css did not build");
	const css = await inlineFonts((await built.outputs[0]?.text()) ?? "");
	const unresolved = css.match(/url\(\s*["']?(?!data:|#)[^)"']+/g);
	if (unresolved)
		throw new Error(`signin.css links files that are not inlined: ${unresolved.join(", ")}`);

	const page = assemble(await Bun.file("signin/index.html").text(), css);
	await Bun.write("dist/signin.html", page);
	await Bun.write("dist/signin-csp.txt", signInCsp(page));
	console.log(`dist/signin.html  ${(page.length / 1024).toFixed(1)} kB`);
}
